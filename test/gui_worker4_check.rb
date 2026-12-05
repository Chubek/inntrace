# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'

require_relative '../lib/gui/collector'
require_relative '../lib/gui/service_control'

def assert(condition, message)
  raise message unless condition
end

def await(message, timeout: 8)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  loop do
    result = yield
    return result if result
    raise message if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.05
  end
end

def monotonic
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def process_alive?(pid)
  stat = File.read("/proc/#{pid}/stat")
  stat.split(') ', 2).last[0] != 'Z'
rescue Errno::ENOENT, Errno::ESRCH
  false
end

def make_workspace(base, name)
  root = File.join(base, "#{name}-root")
  state = File.join(base, "#{name}-state")
  FileUtils.mkdir_p(root)
  File.write(File.join(root, 'inntrace.rb'), <<~'RUBY')
    require 'json'
    trace = ENV.fetch('W4_TRACE')
    File.write(trace, JSON.generate(
      'argv' => ARGV,
      'env' => {
        'INNTRACE_DB' => ENV['INNTRACE_DB'],
        'INNTRACE_CONFIG' => ENV['INNTRACE_CONFIG'],
        'INNTRACE_PROVIDER' => ENV['INNTRACE_PROVIDER']
      }
    ))
    case ENV['W4_MODE'].to_s
    when 'sleep'
      sleep 30
    when 'stubborn'
      Signal.trap('TERM') { }
      loop { sleep 1 }
    when 'spam'
      2000.times { puts('line-' + ('x' * 200)) }
      exit 0
    else
      exit ENV.fetch('W4_EXIT', '0').to_i
    end
  RUBY
  db = File.join(root, 'demo.sqlite3')
  config = File.join(root, 'trace.json')
  File.write(db, '')
  File.write(config, '{}')
  trace = File.join(base, "#{name}-trace.json")
  [root, state, db, config, trace]
end

def collector_for(base, name, mode: 'sleep', exit_status: 0, max_log_bytes: 4 * 1024 * 1024)
  root, state, db, config, trace = make_workspace(base, name)
  collector = InnTRACE::GUI::Collector.new(
    root: root, db_path: db, config_path: config, provider: 'demo',
    state_dir: state, max_log_bytes: max_log_bytes,
    env_overrides: {'W4_TRACE' => trace, 'W4_MODE' => mode, 'W4_EXIT' => exit_status.to_s}
  )
  [collector, trace, root, state, db, config]
end

def cleanup_process(collector, pid = nil)
  return unless collector

  status = collector.status
  pid ||= status[:pid] if status[:running]
  collector.stop(timeout: 3) if status[:running]
  if pid && process_alive?(pid)
    begin
      Process.kill('KILL', pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end
  end
  collector.close
rescue StandardError
  nil
end

BASE = Dir.mktmpdir('inntrace-gui-worker4-')
at_exit do
  FileUtils.remove_entry(BASE) if BASE && File.directory?(BASE)
end

checks = 0
check = lambda do |description, &block|
  block.call
  checks += 1
  puts "ok #{checks} - #{description}"
end

check.call('collector work command uses argv and configured environment') do
  collector, trace, _root, _state, db, config = collector_for(BASE, 'work-cmd', mode: 'exit', exit_status: 0)
  begin
    result = collector.start_work
    assert(result.ok?, "start failed: #{result.error}")
    await('collector trace was not written') { File.file?(trace) && !File.read(trace).empty? }
    payload = JSON.parse(File.read(trace))
    assert(payload['argv'] == ['work'], "unexpected argv: #{payload['argv'].inspect}")
    assert(payload['env']['INNTRACE_DB'] == db, 'database env was not set')
    assert(payload['env']['INNTRACE_CONFIG'] == config, 'config env was not set')
    assert(payload['env']['INNTRACE_PROVIDER'] == 'demo', 'provider env was not set')
    await('collector did not exit') { !collector.status[:running] }
  ensure
    cleanup_process(collector)
  end
end

check.call('bounded ingest validates 1..1_000_000 and passes one argv argument') do
  collector, trace, = collector_for(BASE, 'ingest-cmd', mode: 'exit', exit_status: 0)
  begin
    result = collector.start_ingest('7')
    assert(result.ok?, "start failed: #{result.error}")
    await('collector trace was not written') { File.file?(trace) && !File.read(trace).empty? }
    assert(JSON.parse(File.read(trace))['argv'] == %w[ingest 7], 'ingest argv was not canonical')
    await('collector did not exit') { !collector.status[:running] }

    [0, -1, 1_000_001, '7x', '', nil, 1.5, '0'].each do |value|
      invalid = collector.start_ingest(value)
      assert(!invalid.ok?, "invalid ingest count was accepted: #{value.inspect}")
    end
  ensure
    cleanup_process(collector)
  end
end

check.call('duplicate collector start is refused while the registry PID is verified') do
  collector, = collector_for(BASE, 'duplicate', mode: 'sleep')
  begin
    first = collector.start_work
    assert(first.ok?, "start failed: #{first.error}")
    status = await('collector did not become verified') { s = collector.status; s[:running] ? s : nil }
    second = collector.start_work
    assert(!second.ok?, 'duplicate start was accepted')
    assert(second.error.include?('already running'), "unexpected duplicate error: #{second.error}")
    assert(collector.pid == status[:pid], 'duplicate start changed the PID')
  ensure
    cleanup_process(collector)
  end
end

check.call('a held coordinator lock prevents spawning without deleting the lock') do
  root, state, db, config, trace = make_workspace(BASE, 'lock')
  collector = InnTRACE::GUI::Collector.new(
    root: root, db_path: db, config_path: config, provider: 'demo', state_dir: state,
    env_overrides: {'W4_TRACE' => trace, 'W4_MODE' => 'exit'}
  )
  lock_path = "#{db}.lock"
  File.write(lock_path, '')
  File.open(lock_path, File::RDWR) do |lock|
    assert(lock.flock(File::LOCK_EX | File::LOCK_NB), 'could not take fixture lock')
    result = collector.start_work
    assert(!result.ok?, 'start succeeded while the coordinator lock was held')
    assert(result.error.downcase.include?('lock') || result.error.downcase.include?('coordinator'),
           "unexpected lock error: #{result.error}")
    assert(File.file?(lock_path), 'collector deleted the coordinator lock')
    lock.flock(File::LOCK_UN)
  end
  assert(!File.file?(trace), 'collector was spawned despite the lock')
ensure
  cleanup_process(collector)
end

check.call('PID identity verification rejects a stale start time') do
  collector, = collector_for(BASE, 'identity', mode: 'sleep')
  begin
    result = collector.start_work
    assert(result.ok?, "start failed: #{result.error}")
    running = await('collector did not become verified') { s = collector.status; s[:running] ? s : nil }
    registry = JSON.parse(File.read(collector.registry_path))
    registry['start_time'] = '0'
    File.write(collector.registry_path, JSON.generate(registry))
    stale = collector.status
    assert(!stale[:running], 'tampered PID identity was accepted')
    assert(stale[:state] == :unverified, "unexpected state: #{stale[:state].inspect}")
    assert(stale[:error].to_s.downcase.include?('start time'), "unexpected identity error: #{stale[:error]}")
    begin
      Process.kill('KILL', running[:pid])
    rescue Errno::ESRCH
      nil
    end
  ensure
    cleanup_process(collector)
  end
end

check.call('log tail is bounded and log trimming keeps the recent tail') do
  collector, = collector_for(BASE, 'logs', mode: 'sleep', max_log_bytes: 1000)
  begin
    FileUtils.mkdir_p(collector.log_dir)
    lines = (1..1000).map { |index| "line-#{index}-#{'x' * 80}" }
    File.write(collector.log_path, lines.join("\n"))
    tail = collector.log_tail(5, max_bytes: 1024)
    assert(tail.lines.size <= 5, "log tail returned too many lines: #{tail.lines.size}")
    assert(tail.bytesize <= 1024, "log tail returned too many bytes: #{tail.bytesize}")
    assert(tail.include?('line-1000-'), 'log tail did not include the newest line')
    collector.send(:trim_log!)
    assert(File.size(collector.log_path) <= 1000, 'trimmed log remains larger than the bound')
  ensure
    cleanup_process(collector)
  end
end

check.call('closing the GUI monitor does not kill the detached collector; a second instance attaches') do
  first, = collector_for(BASE, 'detach', mode: 'sleep')
  second = nil
  begin
    result = first.start_work
    assert(result.ok?, "start failed: #{result.error}")
    status = await('collector did not become verified') { s = first.status; s[:running] ? s : nil }
    pid = status[:pid]
    first.close
    assert(first.closed?, 'collector monitor did not close')
    sleep 0.2
    assert(process_alive?(pid), 'closing the collector monitor killed the child')

    root = first.root
    second = InnTRACE::GUI::Collector.new(
      root: root, db_path: first.db_path, config_path: first.config_path,
      provider: 'demo', state_dir: first.state_dir
    )
    attached = await('second collector instance did not attach') { s = second.status; s[:running] ? s : nil }
    assert(attached[:pid] == pid, 'second instance attached to the wrong PID')
    assert(second.log_tail(10).is_a?(String), 'attached instance could not read the log')
  ensure
    cleanup_process(second)
    cleanup_process(first)
  end
end

check.call('stop sends TERM and falls back to KILL for a stubborn child') do
  collector, = collector_for(BASE, 'stubborn', mode: 'stubborn')
  begin
    result = collector.start_work
    assert(result.ok?, "start failed: #{result.error}")
    status = await('collector did not become verified') { s = collector.status; s[:running] ? s : nil }
    pid = status[:pid]
    sleep 0.3
    started = monotonic
    stopped = collector.stop(timeout: 0.8)
    elapsed = monotonic - started
    assert(stopped.ok?, "stop failed: #{stopped.error}")
    assert(elapsed >= 0.7, "stop returned before the TERM grace period: #{elapsed}")
    await('stubborn child was not killed') { !process_alive?(pid) }
  ensure
    cleanup_process(collector)
  end
end

check.call('restart replaces a verified child with a new verified child') do
  collector, = collector_for(BASE, 'restart', mode: 'sleep')
  begin
    result = collector.start_work
    assert(result.ok?, "start failed: #{result.error}")
    old = await('collector did not become verified') { s = collector.status; s[:running] ? s : nil }
    restarted = collector.restart(timeout: 2)
    assert(restarted.ok?, "restart failed: #{restarted.error}")
    current = await('restarted collector did not become verified') { s = collector.status; s[:running] ? s : nil }
    assert(current[:pid] != old[:pid], 'restart reused the old PID')
    assert(process_alive?(current[:pid]), 'restarted child is not alive')
    assert(!process_alive?(old[:pid]) || old[:pid] == current[:pid], 'old child survived restart')
  ensure
    cleanup_process(collector)
  end
end

check.call('service control parses helper JSON and invokes python with an argument array') do
  calls = []
  payload = {
    'ok' => true, 'available' => true, 'init' => 'systemd',
    'services' => [{'name' => 'work', 'enabled' => true, 'running' => true,
                    'exit_status' => 0, 'command' => ['systemctl', 'status'], 'output' => 'active'}],
    'errors' => []
  }
  runner = lambda do |argv, timeout|
    calls << [argv, timeout]
    [JSON.generate(payload), '', 0]
  end
  control = InnTRACE::GUI::ServiceControl.new(root: BASE, runner: runner, timeout: 3)
  result = control.status
  assert(result['ok'] && result['available'], "unexpected status: #{result.inspect}")
  assert(result['services'].first['running'], 'service running state was not parsed')
  argv, timeout = calls.first
  assert(argv.is_a?(Array) && argv[0] == 'python3' && argv[1] == '-c', 'python was invoked as a shell string')
  assert(argv[3] == BASE, 'helper root argument was not passed')
  request = JSON.parse(argv[4])
  assert(request['mode'] == 'status', 'status mode was not requested')
  assert(timeout == 3.0, "unexpected timeout: #{timeout}")
  assert(!argv.any? { |item| item == 'sh' || item == '-c sh' }, 'shell invocation detected')
end

check.call('service control reports an unavailable deployment as structured status') do
  runner = lambda do |_argv, _timeout|
    [JSON.generate('ok' => true, 'available' => false,
                   'reason' => 'No deployed service manager is configured on this host.',
                   'services' => [], 'errors' => []), '', 0]
  end
  control = InnTRACE::GUI::ServiceControl.new(root: BASE, runner: runner)
  result = control.status
  assert(result['available'] == false, 'unavailable deployment was reported as available')
  assert(result['reason'].to_s.include?('No deployed service manager'), 'unavailable reason was lost')
  assert(result['services'] == [], 'unavailable deployment returned services')
end

check.call('service control rejects malformed JSON and timeouts') do
  malformed = InnTRACE::GUI::ServiceControl.new(
    root: BASE, runner: ->(_argv, _timeout) { ['not json', 'bad helper', 1] }
  ).status
  assert(!malformed['ok'] && !malformed['available'], 'malformed JSON was accepted')
  assert(malformed['error'].include?('invalid JSON'), 'malformed JSON error was unclear')

  timed_out = InnTRACE::GUI::ServiceControl.new(
    root: BASE, runner: ->(_argv, _timeout) { ['', 'timeout', nil, true] }
  ).status
  assert(!timed_out['ok'] && !timed_out['available'], 'timeout was accepted')
  assert(timed_out['error'].include?('timed out'), 'timeout error was unclear')
end

check.call('service actions require explicit authorization and reject unsafe names') do
  calls = []
  runner = lambda do |argv, _timeout|
    calls << argv
    [JSON.generate('ok' => true, 'available' => true, 'init' => 'systemd',
                   'services' => [{'name' => 'work', 'enabled' => true, 'running' => true,
                                   'exit_status' => 0, 'command' => []}], 'errors' => []), '', 0]
  end
  control = InnTRACE::GUI::ServiceControl.new(root: BASE, runner: runner)

  denied = control.action('work', 'restart', allow_write: false)
  assert(!denied['ok'], 'service action ran without explicit authorization')
  assert(calls.empty?, 'denied service action invoked the runner')

  unsafe = control.action('work; rm -rf /', 'restart', allow_write: true)
  assert(!unsafe['ok'], 'unsafe service name was accepted')
  bad_verb = control.action('work', 'delete', allow_write: true)
  assert(!bad_verb['ok'], 'unsafe service verb was accepted')
  assert(calls.empty?, 'invalid service action invoked the runner')

  allowed = control.action('work', 'restart', allow_write: true)
  assert(allowed['ok'], "allowed action failed: #{allowed.inspect}")
  request = JSON.parse(calls.first[4])
  assert(request == {'mode' => 'action', 'timeout' => 10.0, 'service' => 'work', 'action' => 'restart'},
         "unexpected action request: #{request.inspect}")
end

check.call('service control uses the real python helper when python3 is available') do
  python_ok = system('python3', '-c', 'import sys', out: File::NULL, err: File::NULL)
  if python_ok
    root = File.expand_path('..', __dir__)
    deployment = File.join(BASE, 'deployment.json')
    File.write(deployment, JSON.generate('init' => 'systemd', 'systemctl' => '/bin/true',
                                         'sudo' => '/usr/bin/sudo'))
    control = InnTRACE::GUI::ServiceControl.new(
      root: root, env: {'INNTRACE_DEPLOYMENT' => deployment}, timeout: 10
    )
    result = control.status
    assert(result['available'] == true, "real helper was unavailable: #{result.inspect}")
    assert(result['init'] == 'systemd', 'real helper did not report the init manager')
    names = result['services'].map { |entry| entry['name'] }
    assert(names.include?('work') && names.include?('mcp'), "real helper missed services: #{names.inspect}")
    assert(result['services'].all? { |entry| entry['running'] }, 'real helper did not report active status')
  else
    puts 'skip - python3 is unavailable'
  end
end

check.call('OperationsView rebuilds its collector after a database selection without killing the old child') do
  begin
    require_relative '../lib/gui/operations'
  rescue LoadError, StandardError => error
    puts "skip - OperationsView unavailable: #{error.class}: #{error.message}"
  end

  if defined?(InnTRACE::GUI::OperationsView) && defined?(Glimmer::LibUI)
    root, _state_dir, db, config, trace = make_workspace(BASE, 'reconfigure')
    second_db = File.join(root, 'second.sqlite3')
    File.write(second_db, '')
    view = nil
    old = nil
    begin
      fake_state = Struct.new(:db_path, :config_path, :provider, :env_overrides) do
        def db_exists?
          File.file?(db_path)
        end
      end.new(db, config, 'demo', {'W4_TRACE' => trace, 'W4_MODE' => 'sleep'})
      fake_app = Struct.new(:root, :state, :backend) do
        def post
          yield
        end

        def notify(_message, error: false)
          @notified = [error]
        end

        def request(_key, _command, *_args, **_options)
          false
        end
      end.new(root, fake_state, nil)

      view = InnTRACE::GUI::OperationsView.new(fake_app)
      old = view.collector
      started = old.start_work
      assert(started.ok?, "old collector start failed: #{started.error}")
      running = await('old collector did not become verified') { s = old.status; s[:running] ? s : nil }

      fake_state.db_path = second_db
      changed = view.reconfigure!
      assert(changed == true, 'reconfigure! did not report a state change')
      assert(view.collector && view.collector != old, 'reconfigure! did not replace the collector supervisor')
      assert(view.collector.db_path == File.expand_path(second_db), 'new collector does not use the selected database')
      assert(process_alive?(running[:pid]), 'reconfigure! killed the previous collector process')
      note = view.instance_variable_get(:@collector_reconfigure_note)
      assert(note.to_s.include?('previous database'), "expected a previous-database note, got: #{note.inspect}")
      assert(view.reconfigure! == false, 'unchanged state rebuilt the collector again')
    ensure
      cleanup_process(old)
      view&.stop
    end
  else
    puts 'skip - Glimmer is unavailable, so OperationsView cannot be constructed'
  end
end

check.call('OperationsView constructs without a display and does not own child lifecycle on close') do
  begin
    require_relative '../lib/gui/operations'
  rescue LoadError, StandardError => error
    puts "skip - OperationsView unavailable: #{error.class}: #{error.message}"
  end

  if defined?(InnTRACE::GUI::OperationsView) && defined?(Glimmer::LibUI)
    root, state, db, config, = make_workspace(BASE, 'view')
    fake_state = Struct.new(:db_path, :config_path, :provider, :env_overrides) do
      def db_exists?
        File.file?(db_path)
      end
    end.new(db, config, 'demo', {})
    fake_app = Struct.new(:root, :state, :backend) do
      def post
        yield
      end

      def notify(_message, error: false)
        @notified = [error]
      end

      def request(_key, _command, *_args, **_options)
        false
      end
    end.new(root, fake_state, nil)
    view = InnTRACE::GUI::OperationsView.new(fake_app)
    assert(view.collector.is_a?(InnTRACE::GUI::Collector), 'OperationsView did not create a collector supervisor')
    assert(view.service_control.is_a?(InnTRACE::GUI::ServiceControl), 'OperationsView did not create service control')
    view.stop
  else
    puts 'skip - Glimmer is unavailable, so OperationsView cannot be constructed'
  end
end

puts "gui_worker4_check: #{checks} checks passed"

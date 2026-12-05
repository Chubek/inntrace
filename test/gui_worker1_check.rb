# Self-contained Worker 1 checks.  Runs with no display and without Glimmer:
#   ruby test/gui_worker1_check.rb
require 'tmpdir'
require 'json'
require 'rbconfig'
require 'open3'
require_relative '../lib/gui'

ROOT = File.expand_path('..', __dir__)

def check(condition, message)
  raise message unless condition
end

def check_equal(expected, actual, message)
  check(expected == actual, "#{message}: expected #{expected.inspect}, got #{actual.inspect}")
end

def check_includes(text, needle, message)
  check(text.to_s.include?(needle), "#{message}: #{text.inspect} does not include #{needle.inspect}")
end

def fake_sleep_script(path)
  File.write(path, <<~'SCRIPT')
    require 'json'
    require 'rbconfig'
    command = ARGV.first
    case command
    when 'status'
      puts JSON.generate({
        'argv' => ARGV,
        'provider' => ENV['INNTRACE_PROVIDER'],
        'db' => ENV['INNTRACE_DB'],
        'config' => ENV['INNTRACE_CONFIG'],
        'report_provider' => ENV['INNTRACE_REPORT_PROVIDER'],
        'report_profile' => ENV['INNTRACE_REPORT_PROFILE'],
        'parent' => ENV['GUI_W1_PARENT'],
        'custom' => ENV['GUI_W1_CUSTOM']
      })
    when 'capacity'
      sleep 30
      puts JSON.generate({})
    when 'attempts'
      $stdout.write('x' * 2_000_000)
      puts ''
    when 'audit'
      puts 'this is not JSON'
    when 'presets'
      warn 'preset failure'
      exit 3
    when 'changes'
      $stderr.write('e' * 10_000)
      puts JSON.generate({})
    when 'validate'
      puts 'Valid survey configuration'
    when 'providers'
      puts JSON.generate(%w[demo google])
    when 'competitors-resume'
      puts JSON.generate({'resumed' => true})
    when 'query'
      pid = Process.spawn(RbConfig.ruby, '-e', 'sleep 30')
      File.write(ENV.fetch('GUI_W1_CHILD_PID_FILE'), pid.to_s)
      sleep 30
      puts JSON.generate({})
    else
      File.write(ENV.fetch('GUI_W1_MARKER', '/nonexistent'), 'called')
      puts JSON.generate({'command' => command})
    end
  SCRIPT
end

def wait_until_pid_gone(pid, seconds: 5.0)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  loop do
    return true unless process_alive?(pid)
    return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.05
  end
end

def process_alive?(pid)
  # A killed child can remain a zombie until init reaps it.  Treat a zombie as
  # stopped; it is no longer executing.
  stat = "/proc/#{pid}/stat"
  if File.file?(stat)
    begin
      return false if File.read(stat).split(' ')[2] == 'Z'
    rescue SystemCallError
      # Fall through to the portable check.
    end
  end
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
rescue Errno::EPERM
  true
end

# ---------------------------------------------------------------------------
# Launcher parsing and root resolution
# ---------------------------------------------------------------------------
check_equal(ROOT, InnTRACE::GUI.default_root, 'default GUI root')
check([true, false].include?(InnTRACE::GUI.available?), 'available? must be boolean')
parsed = InnTRACE::GUI.parse_arguments(
  ['--db', '/tmp/a.sqlite3', '--config', '/tmp/survey.json', '--provider', 'google',
   '--report-provider', 'google', '--report-profile', 'nl/EUR', '--refresh', '45', '--no-refresh'],
  root: ROOT
)
check_equal(ROOT, parsed[:root], 'parsed root')
check_equal('/tmp/a.sqlite3', parsed[:db], 'parsed database')
check_equal('/tmp/survey.json', parsed[:config], 'parsed config')
check_equal('google', parsed[:provider], 'parsed provider')
check_equal('google', parsed[:report_provider], 'parsed report provider')
check_equal('nl/EUR', parsed[:report_profile], 'parsed report profile')
check_equal(45, parsed[:refresh_seconds], 'parsed refresh')
check_equal(true, parsed[:no_refresh], 'parsed no-refresh')
begin
  InnTRACE::GUI.parse_arguments(['--refresh', '4'])
  raise 'parse_arguments must reject refresh below 5'
rescue ArgumentError
  true
end
begin
  InnTRACE::GUI.parse_arguments(['--unknown'])
  raise 'parse_arguments must reject unknown options'
rescue ArgumentError
  true
end

# ---------------------------------------------------------------------------
# State defaults, environment precedence, setters and diagnostics
# ---------------------------------------------------------------------------
Dir.mktmpdir do |dir|
  root = File.expand_path(dir)
  state = InnTRACE::GUI::State.new(root: root, env: {}, options: {})
  check_equal(root, state.root, 'state root')
  check_equal('demo', state.provider, 'default provider')
  check_equal(File.join(root, 'demo.sqlite3'), state.db_path, 'default database')
  check_equal(state.db_path, state.database_path, 'database_path alias')
  check_equal(nil, state.config_path, 'default config path')
  check_equal(30, state.refresh_seconds, 'default refresh interval')
  check_equal(true, state.auto_refresh, 'default auto-refresh')
  check_equal('Ready', state.status_message, 'default status message')
  check_equal(nil, state.last_error, 'default last error')
  check_equal(false, state.db_exists?, 'default database must not exist')
  check(state.banner.any? { |line| line.include?('Database not found') }, 'missing DB banner')

  overrides = state.env_overrides
  %w[INNTRACE_DB INNTRACE_PROVIDER INNTRACE_CONFIG INNTRACE_REPORT_PROVIDER INNTRACE_REPORT_PROFILE]
    .each { |key| check(overrides.key?(key), "env_overrides missing #{key}") }
  check_equal(state.db_path, overrides['INNTRACE_DB'], 'env_overrides database')
  check_equal('demo', overrides['INNTRACE_PROVIDER'], 'env_overrides provider')
  check_equal(nil, overrides['INNTRACE_CONFIG'], 'env_overrides nil config')

  env = {
    'INNTRACE_DB' => File.join(root, 'explicit.sqlite3'),
    'INNTRACE_CONFIG' => File.join(root, 'survey.json'),
    'INNTRACE_PROVIDER' => 'google',
    'INNTRACE_REPORT_PROVIDER' => 'google',
    'INNTRACE_REPORT_PROFILE' => 'nl/EUR',
    'INNTRACE_UNRELATED' => 'kept'
  }
  state = InnTRACE::GUI::State.new(root: root, env: env, options: {})
  check_equal('google', state.provider, 'env provider precedence')
  check_equal(env['INNTRACE_DB'], state.db_path, 'env database precedence')
  check_equal(env['INNTRACE_CONFIG'], state.config_path, 'env config precedence')
  check_equal('google', state.report_provider, 'env report provider')
  check_equal('nl/EUR', state.report_profile, 'env report profile')
  check(state.banner.any? { |line| line.include?('Survey configuration not found') },
        'missing config banner')
  check(!state.env_overrides.key?('INNTRACE_UNRELATED'),
        'env_overrides must contain only the GUI-owned variables')

  # No explicit DB but a config selects trace.sqlite3, matching inntrace.rb.
  state = InnTRACE::GUI::State.new(root: root, env: {'INNTRACE_CONFIG' => '/config.json'}, options: {})
  check_equal(File.join(root, 'trace.sqlite3'), state.db_path, 'config default database')
  # No config uses <provider>.sqlite3 under root.
  state = InnTRACE::GUI::State.new(root: root, env: {'INNTRACE_PROVIDER' => 'google'}, options: {})
  check_equal(File.join(root, 'google.sqlite3'), state.db_path, 'provider default database')

  explicit = File.join(root, 'option.sqlite3')
  state = InnTRACE::GUI::State.new(
    root: root,
    env: env,
    options: {
      'db' => explicit, 'provider' => 'booking', 'config' => nil,
      'report_provider' => 'booking', 'report_profile' => 'gb/GBP',
      'refresh_seconds' => 5, 'no_refresh' => true
    }
  )
  check_equal(explicit, state.db_path, 'option database precedence')
  check_equal('booking', state.provider, 'option provider precedence')
  check_equal(nil, state.config_path, 'option clears config')
  check_equal('booking', state.report_provider, 'option report provider')
  check_equal('gb/GBP', state.report_profile, 'option report profile')
  check_equal(5, state.refresh_seconds, 'option refresh seconds')
  check_equal(false, state.auto_refresh, 'no-refresh option')

  relative = 'relative.sqlite3'
  state.db_path = relative
  check_equal(File.expand_path(relative), state.db_path, 'relative DB path normalisation')
  state.refresh_seconds = 60
  check_equal(60, state.refresh_seconds, 'refresh setter')
  begin
    state.refresh_seconds = 4
    raise 'refresh setter must reject values below 5'
  rescue ArgumentError
    true
  end
  begin
    state.refresh_seconds = 3601
    raise 'refresh setter must reject values above 3600'
  rescue ArgumentError
    true
  end
  begin
    state.provider = ' '
    raise 'provider setter must reject an empty name'
  rescue ArgumentError
    true
  end

  returned = state.select_stream('demo', 'demo/nl')
  check(returned.equal?(state), 'select_stream must return self')
  check_equal('demo', state.report_provider, 'select_stream provider')
  check_equal('demo/nl', state.report_profile, 'select_stream profile')
  check_equal('demo', state.env_overrides['INNTRACE_REPORT_PROVIDER'], 'select_stream env')
  state.select_stream(nil, nil)
  check_equal(nil, state.report_provider, 'select_stream clears provider')
  check_equal(nil, state.report_profile, 'select_stream clears profile')

  bad = InnTRACE::GUI::State.new(root: root, env: {}, options: {refresh_seconds: 1})
  check_equal(30, bad.refresh_seconds, 'invalid option refresh falls back')
  check(bad.banner.any? { |line| line.include?('Refresh interval') },
        'invalid refresh option banner')

  diagnostic = state.to_h
  %w[root db_path database_path config_path provider report_provider report_profile
     refresh_seconds auto_refresh status_message last_error db_exists banner]
    .each { |key| check(diagnostic.key?(key), "state.to_h missing #{key}") }

  paths = InnTRACE::GUI::State.new(
    root: root, env: {'XDG_STATE_HOME' => File.join(root, 'xdg'), 'HOME' => root}, options: {}
  ).paths
  check_equal(File.join(root, 'xdg', 'inntrace'), paths.state_dir, 'Paths state dir')
  check_equal(File.join(root, 'xdg', 'inntrace', 'logs'), paths.log_dir, 'Paths log dir')
  check_equal(File.join(root, 'xdg', 'inntrace', 'backups'), paths.backup_dir, 'Paths backup dir')
  paths.ensure!
  [paths.state_dir, paths.log_dir, paths.backup_dir].each do |directory|
    check(File.directory?(directory), "Paths.ensure! must create #{directory}")
    check_equal(0o700, File.stat(directory).mode & 0o777, "Paths.ensure! mode for #{directory}")
  end
end

# Stale schema banner
Dir.mktmpdir do |dir|
  require_relative '../lib/store'
  path = File.join(dir, 'legacy.sqlite3')
  Store.new(path)
  state = InnTRACE::GUI::State.new(root: dir, env: {}, options: {db: path})
  check_equal(true, state.db_exists?, 'legacy database exists')
  check(state.banner.any? { |line| line.include?('older than supported version') },
        'stale schema banner')
end

# ---------------------------------------------------------------------------
# Backend invocation, environment, whitelist, bounds, timeout and async
# ---------------------------------------------------------------------------
Dir.mktmpdir do |dir|
  root = File.expand_path(dir)
  fake_sleep_script(File.join(root, 'inntrace.rb'))
  marker = File.join(root, 'called.marker')
  child_pid_file = File.join(root, 'child.pid')
  state = InnTRACE::GUI::State.new(
    root: root, env: {'INNTRACE_PROVIDER' => 'demo'}, options: {no_refresh: true}
  )
  backend = InnTRACE::GUI::Backend.new(root: root, state: state, timeout: 2)

  ENV['GUI_W1_PARENT'] = 'inherit-me'
  ENV['GUI_W1_CUSTOM'] = 'old'
  ENV['GUI_W1_MARKER'] = marker
  ENV['GUI_W1_CHILD_PID_FILE'] = child_pid_file
  ENV['INNTRACE_CONFIG'] = '/should/be/removed.json'
  begin
    result = backend.run('status', 'two words', '--flag', '', env: {'GUI_W1_CUSTOM' => 'new'})
    check_equal(true, result.ok?, 'status result ok')
    check_equal('status', result.command, 'result command')
    check_equal(RbConfig.ruby, result.argv[0], 'backend must use RbConfig.ruby')
    check_equal(File.join(root, 'inntrace.rb'), result.argv[1], 'backend must use root/inntrace.rb')
    check_equal(['status', 'two words', '--flag', ''],
                result.argv[2, 4], 'backend must pass separate argument elements')
    check_equal(['status', 'two words', '--flag', ''], result.data['argv'], 'child argv')
    check_equal('demo', result.data['provider'], 'child provider environment')
    check_equal(state.db_path, result.data['db'], 'child database environment')
    check_equal(nil, result.data['config'], 'state nil overrides inherited config')
    check_equal('inherit-me', result.data['parent'], 'parent environment preserved')
    check_equal('new', result.data['custom'], 'caller environment wins')
    check_equal('', result.stderr, 'successful stderr')
    check_equal(false, result.truncated, 'successful result not truncated')
    check(result.duration.is_a?(Float) && result.duration >= 0, 'duration is a float')
    check_equal(0, result.exit_status, 'successful exit status')

    denied = backend.run('work')
    check_equal(false, denied.ok?, 'non-whitelisted command rejected')
    check_includes(denied.error, 'not allowed', 'non-whitelisted error')
    check_equal(false, File.exist?(marker), 'non-whitelisted command must not execute')

    denied = backend.run('competitors-resume')
    check_equal(false, denied.ok?, 'competitors-resume needs allow_write')
    check_equal(false, File.exist?(marker), 'read-only resume must not execute')
    allowed = backend.run('competitors-resume', allow_write: true)
    check_equal(true, allowed.ok?, 'competitors-resume with allow_write')
    check_equal(true, allowed.data['resumed'], 'competitors-resume JSON')

    textual = backend.run('validate', parse: false)
    check_equal(true, textual.ok?, 'validate parse:false ok')
    check_includes(textual.data, 'Valid survey configuration', 'validate raw data')
    parsed_text = backend.run('validate')
    check_equal(false, parsed_text.ok?, 'validate parse:true requires JSON')
    check_includes(parsed_text.error, 'Invalid JSON', 'validate parse:true error')

    bad_json = backend.run('audit')
    check_equal(false, bad_json.ok?, 'malformed JSON fails')
    check_includes(bad_json.error, 'Invalid JSON', 'malformed JSON error')

    failed = backend.run('presets')
    check_equal(false, failed.ok?, 'nonzero exit fails')
    check_equal(3, failed.exit_status, 'nonzero exit status')
    check_includes(failed.stderr, 'preset failure', 'nonzero stderr')
    check_includes(failed.error, 'preset failure', 'nonzero error')

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    timed_out = backend.run('capacity', timeout: 0.3)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    check_equal(false, timed_out.ok?, 'timeout fails')
    check_includes(timed_out.error, 'timed out', 'timeout error')
    check(elapsed < 5, "timeout must be bounded (took #{elapsed}s)")

    bounded = InnTRACE::GUI::Backend.new(root: root, state: state, timeout: 2, max_output: 1024)
    huge = bounded.run('attempts')
    check_equal(false, huge.ok?, 'output overflow fails')
    check_equal(true, huge.truncated, 'output overflow marks truncated')
    check(huge.raw.bytesize <= 1024, 'bounded raw output')
    check_includes(huge.error, 'exceeded', 'output overflow error')

    small_error = InnTRACE::GUI::Backend.new(
      root: root, state: state, timeout: 2, max_error: 1024
    )
    noisy = small_error.run('changes')
    check_equal(false, noisy.ok?, 'stderr overflow fails')
    check_equal(true, noisy.truncated, 'stderr overflow marks truncated')
    check_includes(noisy.error, 'error output exceeded', 'stderr overflow error')

    provider_rows = backend.providers
    check_equal([{'name' => 'demo', 'provider' => 'demo'},
                 {'name' => 'google', 'provider' => 'google'}],
                provider_rows, 'providers helper normalises strings to hashes')
    check_equal(true, backend.status.ok?, 'status convenience helper')
    check_equal('status', backend.status.command, 'convenience helper command name')

    check_equal(false, backend.db_exists?, 'fake database does not exist')
    check_equal([], backend.streams, 'streams with missing database')
    check_equal([], backend.property_keys, 'property keys with missing database')
    check_equal(true, backend.refresh_metadata, 'refresh_metadata with missing database')
    check_equal(true, backend.command_available?('status'), 'known command available')
    check_equal(false, backend.command_available?('not-a-command'), 'unknown command unavailable')

    # Process-group timeout: the child sleep must not survive the backend.
    group = backend.run('query', timeout: 0.4)
    check_equal(false, group.ok?, 'group timeout fails')
    check(File.file?(child_pid_file), 'group test child must start')
    child_pid = File.read(child_pid_file).to_i
    check(wait_until_pid_gone(child_pid), 'timeout must terminate the whole process group')
  ensure
    ENV.delete('GUI_W1_PARENT')
    ENV.delete('GUI_W1_CUSTOM')
    ENV.delete('GUI_W1_MARKER')
    ENV.delete('GUI_W1_CHILD_PID_FILE')
    ENV.delete('INNTRACE_CONFIG')
  end

  # async invokes the callback exactly once, including on failure and when the
  # callback itself raises.
  counter = 0
  mutex = Mutex.new
  thread = backend.async('status') do |result|
    mutex.synchronize { counter += 1 }
    check_equal(true, result.ok?, 'async status ok')
  end
  check(thread.join(5), 'async status thread must finish')
  check_equal(1, counter, 'async callback exactly once')

  counter = 0
  thread = backend.async('capacity', timeout: 0.2) do |result|
    mutex.synchronize { counter += 1 }
    check_equal(false, result.ok?, 'async timeout fails')
  end
  check(thread.join(5), 'async timeout thread must finish')
  check_equal(1, counter, 'async timeout callback exactly once')

  thread = backend.async('status') { |_result| raise 'callback failure' }
  check(thread.join(5), 'raising callback must not escape the async thread')
end

# ---------------------------------------------------------------------------
# Lazy loading: requiring lib/gui must not load Glimmer or LibUI.
# ---------------------------------------------------------------------------
script = <<~'RUBY'
  require File.expand_path('lib/gui', Dir.pwd)
  abort 'Glimmer was loaded' if defined?(Glimmer)
  abort 'LibUI was loaded' if defined?(LibUI)
  loaded = $LOADED_FEATURES.select { |path| path.include?('glimmer') || path.match?(%r{/libui(/|\.rb)}) }
  abort "GUI stack was loaded: #{loaded.inspect}" unless loaded.empty?
  abort 'State is not available' unless InnTRACE::GUI::State
  abort 'Backend is not available' unless InnTRACE::GUI::Backend
  print 'lazy-ok'
RUBY
out, err, status = Open3.capture3(RbConfig.ruby, '-e', script, chdir: ROOT)
check_equal(0, status.exitstatus, "lazy require child failed: #{err}")
check_equal('lazy-ok', out, 'lazy require output')

puts 'GUI Worker 1 checks passed'

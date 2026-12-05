# Integration checks for the GUI launcher and, when a real display is
# available, the native window lifecycle.  Runs without loading Glimmer in the
# test process itself:
#   ruby test/gui_integration_check.rb
require 'tmpdir'
require 'json'
require 'rbconfig'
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

# Spawn a child with its own process group, output files and a hard timeout.
# Returns [stdout, stderr, Process::Status or nil, timed_out, signaled].
def run_process(argv, timeout: 40, env: {})
  Dir.mktmpdir do |dir|
    out_path = File.join(dir, 'stdout')
    err_path = File.join(dir, 'stderr')
    pid = Process.spawn(env, *argv, chdir: ROOT, pgroup: true,
                        in: File::NULL, out: out_path, err: err_path)
    waiter = Process.detach(pid)
    if waiter.join(timeout).nil?
      begin
        Process.kill('KILL', -pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill('KILL', pid)
        rescue Errno::ESRCH, Errno::EPERM
          # Gone.
        end
      end
      waiter.join(2)
      return [File.read(out_path), File.read(err_path), nil, true, false]
    end
    status = waiter.value
    [File.read(out_path), File.read(err_path), status, false, status.signaled?]
  end
end

def ruby_cli(*args, prelude: nil, env: {}, timeout: 40)
  argv = [RbConfig.ruby]
  argv += ['-r', prelude] if prelude
  argv += [File.join(ROOT, 'inntrace.rb'), *args]
  run_process(argv, timeout: timeout, env: env)
end

def glimmer_prelude(dir, marker:, block:)
  path = File.join(dir, 'glimmer_prelude.rb')
  File.write(path, <<~RUBY)
    module Kernel
      alias_method :__inn_integration_require, :require
      def require(path)
        if path.to_s == 'glimmer-dsl-libui'
          File.write(#{marker.inspect}, 'glimmer loaded') if #{!marker.nil?}
          if #{block}
            raise LoadError, 'cannot load such file -- glimmer-dsl-libui (simulated)'
          end
        end
        __inn_integration_require(path)
      end
    end
  RUBY
  path
end

# ---------------------------------------------------------------------------
# Help and dispatch must not require a database, configuration or Glimmer.
# ---------------------------------------------------------------------------
out, err, status, timed_out = ruby_cli('gui', '--help')
check_equal(false, timed_out, 'gui --help timed out')
check_equal(0, status.exitstatus, "gui --help failed: #{err}")
check_includes(out, 'Usage: ruby inntrace.rb gui [--db FILE]', 'gui usage')
check_includes(out, '[--no-refresh]', 'gui usage no-refresh')
check_includes(out, 'docs/gui-install.md', 'gui help install link')

out, err, status, = ruby_cli('help', 'gui')
check_equal(0, status.exitstatus, "help gui failed: #{err}")
check_includes(out, 'Usage: ruby inntrace.rb gui', 'help gui usage')

out, err, status, = ruby_cli('help', 'interface')
check_equal(0, status.exitstatus, "help interface failed: #{err}")
check_includes(out, 'gui [--db FILE]', 'interface group lists gui')

out, err, status, = ruby_cli('gui', '--bogus')
check_equal(1, status.exitstatus, 'unknown gui option exit status')
check_includes(err, 'Unknown gui option', 'unknown gui option error')
check(!out.include?('Glimmer'), 'unknown option must not attempt to load Glimmer')

Dir.mktmpdir do |dir|
  marker = File.join(dir, 'glimmer-loaded.marker')
  prelude = glimmer_prelude(dir, marker: marker, block: false)
  out, err, status, = ruby_cli('gui', '--help', prelude: prelude,
                                              env: {'GUI_INTEGRATION_MARKER' => marker})
  check_equal(0, status.exitstatus, "lazy gui --help failed: #{err}")
  check(!File.exist?(marker), 'gui --help must not load Glimmer')

  # Missing optional dependency must print the exact prefix and exit 1.
  blocker = glimmer_prelude(dir, marker: nil, block: true)
  out, err, status, = ruby_cli('gui', '--no-refresh', prelude: blocker,
                                                   env: {'DISPLAY' => ENV['DISPLAY']})
  check_equal(1, status.exitstatus, 'missing Glimmer dependency exit status')
  check_includes(err, 'InnTRACE GUI unavailable:', 'missing dependency prefix')
  check(!out.include?('Segmentation fault'), 'missing dependency must not crash')
end

# ---------------------------------------------------------------------------
# Native window lifecycle: only when gems and a real display are usable.
# ---------------------------------------------------------------------------
def probe_display
  script = <<~'RUBY'
    require 'glimmer-dsl-libui'
    include Glimmer
    window('InnTRACE display probe', 120, 80) do
      label('probe')
    end.destroy
    puts 'display-ok'
  RUBY
  Dir.mktmpdir do |dir|
    path = File.join(dir, 'probe.rb')
    File.write(path, script)
    out, err, status, timed_out, signaled = run_process(
      [RbConfig.ruby, path], timeout: 25, env: {'DISPLAY' => ENV['DISPLAY']}
    )
    return [false, out, err, timed_out, signaled] unless status && status.exitstatus == 0 && out.include?('display-ok')
    [true, out, err, timed_out, signaled]
  end
end

if InnTRACE::GUI.available?
  probe_ok, probe_out, probe_err, probe_timed_out, probe_signaled = probe_display
  if probe_ok
    script = <<~RUBY
      require File.expand_path('lib/gui', Dir.pwd)
      require File.expand_path('lib/gui/application', Dir.pwd)

      root = Dir.pwd
      state = InnTRACE::GUI::State.new(root: root, env: ENV, options: {no_refresh: true})
      backend = InnTRACE::GUI::Backend.new(root: root, state: state)
      app = InnTRACE::GUI::Application.new(root: root, state: state, backend: backend)
      app.build

      expected = %w[Overview Rates History Properties Operations Settings]
      raise "tab order mismatch: \#{app.tab_titles.inspect}" unless app.tab_titles == expected
      raise 'status label missing' unless app.status_label && app.status_label.respond_to?(:text)
      raise 'main window missing' unless app.main_window
      raise 'application started running before show' if app.running?
      raise "menu count: \#{Glimmer::LibUI::ControlProxy.menu_proxies.size}" if Glimmer::LibUI::ControlProxy.menu_proxies.size < 3
      expected_views = %i[overview rates history properties operations settings]
      raise "view errors present: \#{app.view_errors.inspect}" unless app.view_errors.empty?
      raise "views missing or misordered: \#{app.views.keys.inspect}" unless app.views.keys == expected_views
      puts "view-errors: \#{app.view_errors.inspect}"

      # Overlapping request keys: the second call is refused and the flag is
      # cleared exactly once when the first callback arrives.
      seen = Queue.new
      first = app.request(:integration_overlap, 'status') { |_result| seen << :first }
      second = app.request(:integration_overlap, 'status') { |_result| seen << :second }
      raise 'first request was refused' unless first
      raise 'duplicate request was accepted' if second
      raise 'overlapping flag was not set' unless app.in_flight?(:integration_overlap)
      raise 'first callback did not run' unless seen.pop == :first
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      sleep 0.05 while app.in_flight?(:integration_overlap) &&
                       Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      raise 'overlapping flag was not cleared' if app.in_flight?(:integration_overlap)

      collector = Process.spawn(RbConfig.ruby, '-e', 'sleep 30')
      cleanup = false
      app.add_cleanup { cleanup = true }
      app.notify('integration')
      app.main_window.destroy
      app.shutdown
      raise 'cleanup did not run' unless cleanup
      raise 'application did not close' unless app.closed?
      begin
        Process.kill(0, collector)
      rescue Errno::ESRCH
        raise 'closing the GUI terminated an unrelated collector process'
      ensure
        begin
          Process.kill('KILL', collector)
        rescue Errno::ESRCH
        end
        begin
          Process.wait(collector)
        rescue Errno::ECHILD
        end
      end
      puts 'window-ok'
    RUBY
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'window_check.rb')
      File.write(path, script)
      out, err, status, timed_out, signaled = run_process(
        [RbConfig.ruby, path], timeout: 40, env: {'DISPLAY' => ENV['DISPLAY']}
      )
      check_equal(false, timed_out, 'window lifecycle timed out')
      check_equal(false, signaled, "window lifecycle crashed: #{err}")
      check_equal(0, status.exitstatus, "window lifecycle failed: #{err}")
      check_includes(out, 'window-ok', 'window lifecycle output')
      out.each_line do |line|
        puts line if line.start_with?('view-errors:', 'view-warnings:')
      end
    end
  else
    puts "Skipping native window lifecycle (display probe unavailable: " \
         "#{probe_timed_out ? 'timeout' : probe_signaled ? 'signal' : probe_err.strip})"
  end
else
  puts 'Skipping native window lifecycle (Glimmer or display unavailable)'
end

puts 'GUI integration checks passed'

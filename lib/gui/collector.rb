# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'

module InnTRACE
  module GUI
    # Supervises one local `inntrace.rb work` / `inntrace.rb ingest N` process.
    #
    # Pure Ruby: this file must remain loadable and testable without Glimmer or
    # a display. The child deliberately outlives the GUI; closing the collector
    # object only stops the in-process monitor.
    class Collector
      DEFAULT_MAX_LOG_BYTES = 4 * 1024 * 1024
      DEFAULT_READ_BYTES = 256 * 1024
      DEFAULT_STOP_TIMEOUT = 20
      KILL_GRACE_SECONDS = 5
      MONITOR_INTERVAL = 0.4
      MAX_INGEST = 1_000_000
      COMMANDS = %w[work ingest].freeze

      Result = Struct.new(:ok, :status, :error, keyword_init: true) do
        def ok?
          !!ok
        end
      end

      attr_reader :root, :db_path, :config_path, :provider, :ruby, :state_dir,
                  :log_dir, :registry_path, :log_path, :guard_path

      def initialize(root:, db_path:, config_path: nil, provider: 'demo',
                     ruby: RbConfig.ruby, state_dir: nil, log_dir: nil, env: ENV,
                     env_overrides: {}, on_change: nil,
                     max_log_bytes: DEFAULT_MAX_LOG_BYTES,
                     monitor_interval: MONITOR_INTERVAL)
        @root = File.expand_path(root.to_s)
        @db_path = File.expand_path(db_path.to_s)
        @config_path = config_path && !config_path.to_s.empty? ? File.expand_path(config_path.to_s) : nil
        @provider = (provider || 'demo').to_s
        @ruby = ruby.to_s
        @env = env || ENV
        @env_overrides = stringify_hash(env_overrides || {})
        @on_change = on_change
        @max_log_bytes = Integer(max_log_bytes)
        raise ArgumentError, 'max_log_bytes must be positive' unless @max_log_bytes.positive?

        @monitor_interval = Float(monitor_interval)
        raise ArgumentError, 'monitor_interval must be positive' unless @monitor_interval.positive?

        state_candidates = [
          (state_dir unless state_dir.to_s.empty?),
          self.class.default_state_dir(@env),
          File.join(Dir.tmpdir, "inntrace-gui-#{Process.uid}")
        ].compact.map { |path| File.expand_path(path.to_s) }
        @state_dir = state_candidates.find { |path| outside_root?(path) } ||
                     raise(ArgumentError, "No state directory outside the repository root: #{@root}")

        log_candidates = [
          (log_dir unless log_dir.to_s.empty?),
          File.join(@state_dir, 'log'),
          File.join(Dir.tmpdir, "inntrace-gui-#{Process.uid}", 'log')
        ].compact.map { |path| File.expand_path(path.to_s) }
        @log_dir = log_candidates.find { |path| outside_root?(path) } ||
                   raise(ArgumentError, "No log directory outside the repository root: #{@root}")
        key = Digest::SHA256.hexdigest("#{@root}\0#{@db_path}")[0, 16]
        @registry_path = File.join(@state_dir, "collector-#{key}.json")
        @log_path = File.join(@log_dir, "collector-#{key}.log")
        @guard_path = File.join(@state_dir, "collector-#{key}.guard")

        @mutex = Mutex.new
        @pid = nil
        @waiter = nil
        @waiter_pid = nil
        @monitor = nil
        @stopping = false
        @closed = false
        @last_exit = nil
        @last_command = ['work', []]
      end

      def self.default_state_dir(env = ENV)
        explicit = env['INNTRACE_GUI_STATE'] || env['INNTRACE_STATE_DIR']
        return File.expand_path(explicit) if explicit && !explicit.to_s.empty?

        xdg = env['XDG_STATE_HOME']
        base = if xdg && !xdg.to_s.empty?
                 File.join(xdg.to_s, 'inntrace')
               else
                 home = env['HOME']
                 home && !home.to_s.empty? ? File.join(home.to_s, '.local', 'state', 'inntrace') : nil
               end
        base ||= File.join(Dir.tmpdir, "inntrace-gui-#{Process.uid}")
        File.expand_path(base)
      end

      def on_change=(callable)
        @on_change = callable
      end

      def command_script
        File.join(@root, 'inntrace.rb')
      end

      def start_work
        start_command('work', [])
      end

      def start_ingest(count)
        number = normalize_ingest(count)
        unless number
          return failure("Ingestion count must be an integer between 1 and #{MAX_INGEST}")
        end

        start_command('ingest', [number.to_s])
      end

      # Starts `work` or `ingest N`. Arguments are passed as separate argv
      # entries; no shell string is ever constructed.
      def start_command(command, args = [])
        command = command.to_s
        args = Array(args).map(&:to_s)
        unless COMMANDS.include?(command)
          return failure("Unsupported collector command: #{command}")
        end
        if command == 'ingest'
          number = normalize_ingest(args.first)
          return failure("Ingestion count must be an integer between 1 and #{MAX_INGEST}") unless number
          args = [number.to_s]
        elsif !args.empty?
          return failure("#{command} does not accept arguments")
        end

        with_guard do
          current = status
          if current[:running]
            return failure("A collector is already running (PID #{current[:pid]}).")
          end
          if current[:unverified]
            return failure(current[:error] || 'A collector PID is registered but could not be verified; refusing to start another.')
          end
          if current[:lock_held]
            return failure('The database coordinator lock is held by another process; refusing to bypass it.')
          end

          problem = validate_start
          return failure(problem) if problem

          begin
            ensure_directories!
            prepare_log!
            argv = [@ruby, command_script, command, *args]
            started = Time.now.to_i
            log = File.open(@log_path, File::WRONLY | File::CREAT | File::APPEND, 0o600)
            pid = nil
            begin
              pid = Process.spawn(build_env, *argv,
                                  chdir: @root, pgroup: true, in: File::NULL,
                                  out: log, err: log, close_others: true)
            ensure
              log.close
            end

            start_time = wait_for_start_time(pid)
            registry = {
              'version' => 1,
              'pid' => pid,
              'start_time' => start_time.to_s,
              'db_path' => @db_path,
              'provider' => @provider,
              'command' => command,
              'args' => args,
              'argv' => argv,
              'root' => @root,
              'spawned_at' => started,
              'log_path' => @log_path
            }
            begin
              write_registry(registry)
            rescue StandardError => error
              terminate_pid(pid, 'KILL', nil)
              return failure("Could not write the collector PID registry: #{error.message}")
            end

            waiter = Process.detach(pid)
            install_monitor(pid, start_time.to_s, waiter: waiter, command: command, args: args)
            emit_change
            Result.new(ok: true, status: status, error: nil)
          rescue StandardError => error
            terminate_pid(pid, 'KILL', nil) if pid
            failure("Could not start collector: #{error.class}: #{error.message}")
          end
        end
      rescue StandardError => error
        failure("Could not start collector: #{error.class}: #{error.message}")
      end

      def stop(timeout: DEFAULT_STOP_TIMEOUT)
        state = status
        unless state[:running]
          if state[:unverified]
            return failure(state[:error] || 'The collector process cannot be verified; refusing to signal it.')
          end
          return Result.new(ok: true, status: state, error: nil)
        end

        timeout = Float(timeout)
        timeout = 1.0 unless timeout.positive?
        pid = state[:pid]
        start_time = state[:start_time]
        @mutex.synchronize { @stopping = true }
        emit_change

        begin
          signal_process(pid, 'TERM')
          unless wait_for_exit(pid, start_time, timeout)
            signal_process(pid, 'KILL')
            wait_for_exit(pid, start_time, KILL_GRACE_SECONDS)
          end
        ensure
          @mutex.synchronize { @stopping = false }
        end

        current = status
        if current[:running]
          return failure("Collector PID #{pid} did not exit after SIGTERM and SIGKILL.")
        end

        record_manual_stop(pid, 'TERM')
        collect_waiter(pid)
        emit_change
        Result.new(ok: true, status: status, error: nil)
      rescue StandardError => error
        failure("Could not stop collector: #{error.class}: #{error.message}")
      ensure
        @mutex.synchronize { @stopping = false } if @mutex.owned?
      end

      def restart(timeout: DEFAULT_STOP_TIMEOUT)
        state = status
        if state[:unverified]
          return failure(state[:error] || 'The collector process cannot be verified; refusing to restart.')
        end
        return failure('The database coordinator lock is held by another process; refusing to restart.') if state[:lock_held] && !state[:running]

        command, args = last_command
        if state[:running]
          stopped = stop(timeout: timeout)
          return stopped unless stopped.ok?
        end

        start_command(command, args)
      end

      def running?
        status[:running]
      end

      def pid
        state = status
        state[:running] ? state[:pid] : nil
      end

      def state
        status[:state]
      end

      def status
        registry, registry_error = read_registry
        held = coordinator_lock_held?
        info = nil
        verified = false
        pid = registry && integer(registry['pid'])
        start_time = registry && registry['start_time'].to_s

        if pid && pid.positive?
          info = process_info(pid)
          verified = info && info[:state] != 'Z' &&
                     !start_time.empty? && info[:start_time].to_s == start_time &&
                     command_matches?(registry, info[:cmdline])
        end

        if verified
          ensure_monitor(pid, start_time)
          @mutex.synchronize do
            @last_command = [registry['command'].to_s, Array(registry['args']).map(&:to_s)]
          end
          state = @stopping ? :stopping : :running
          return status_hash(state: state, running: true, verified: true, pid: pid,
                             registry: registry, lock_held: held, error: nil)
        end

        if info && info[:state] != 'Z'
          reason = if registry_error
                     registry_error
                   elsif start_time.empty? || info[:start_time].to_s != start_time
                     'The registered PID does not match the process start time (possible PID reuse).'
                   else
                     'The registered PID does not match the expected inntrace.rb command line.'
                   end
          return status_hash(state: :unverified, running: false, verified: false, pid: nil,
                             registered_pid: pid, registry: registry, lock_held: held, error: reason)
        end

        return status_hash(state: :unverified, running: false, verified: false, pid: nil,
                           registry: registry, lock_held: held, error: registry_error) if registry_error

        last = @mutex.synchronize { @last_exit }
        merged = registry ? registry.merge(last || {}) : (last || {})
        if held && merged.empty?
          return status_hash(state: :unverified, running: false, verified: false, pid: nil,
                             registry: registry, lock_held: true,
                             error: 'The database coordinator lock is held by a process not registered by this GUI.')
        end

        exit_state = exit_state_for(merged)
        error = if exit_state == :failed
                  "Collector exited with #{exit_description(merged)}."
                elsif registry_error
                  registry_error
                end
        status_hash(state: exit_state, running: false, verified: false, pid: nil,
                    registry: merged.empty? ? nil : merged, lock_held: held, error: error)
      rescue StandardError => error
        status_hash(state: :unverified, running: false, verified: false, pid: nil,
                    registry: nil, lock_held: false,
                    error: "Could not inspect collector status: #{error.class}: #{error.message}")
      end

      # Returns at most +limit+ recent lines from the bounded tail of the log.
      def log_tail(limit = 200, max_bytes: DEFAULT_READ_BYTES)
        limit = Integer(limit)
        limit = 1 if limit < 1
        limit = 10_000 if limit > 10_000
        max_bytes = Integer(max_bytes)
        max_bytes = 1024 if max_bytes < 1024
        return '' unless File.file?(@log_path)

        size = File.size(@log_path)
        offset = [size - max_bytes, 0].max
        data = File.open(@log_path, 'rb') do |file|
          file.seek(offset)
          file.read([size - offset, max_bytes].min) || ''
        end
        data = data.byteslice(0, max_bytes).to_s.force_encoding(Encoding::UTF_8).scrub('')
        lines = data.lines
        lines.shift if offset.positive? && lines.size > 1
        lines = lines.last(limit)
        lines.map { |line| clip_line(line.chomp) }.join("\n")
      rescue StandardError
        ''
      end
      alias tail log_tail

      # Stops only the monitor. It never signals the collector process.
      def close
        monitor = nil
        @mutex.synchronize do
          @closed = true
          monitor = @monitor
          @monitor = nil
        end
        if monitor && monitor != Thread.current
          monitor.kill
          monitor.join(0.5)
        end
        true
      end

      def closed?
        @mutex.synchronize { @closed }
      end

      def last_command
        registry, = read_registry
        if registry && COMMANDS.include?(registry['command'].to_s)
          return [registry['command'].to_s, Array(registry['args']).map(&:to_s)]
        end

        @mutex.synchronize do
          command, args = @last_command
          [command, Array(args).dup]
        end
      end

      def coordinator_lock_held?(path = @db_path)
        lock_path = "#{path}.lock"
        return false unless File.exist?(lock_path) || File.symlink?(lock_path)

        File.open(lock_path, File::RDWR | File::NOFOLLOW) do |lock|
          if lock.flock(File::LOCK_EX | File::LOCK_NB)
            lock.flock(File::LOCK_UN)
            false
          else
            true
          end
        end
      rescue Errno::ENOENT
        false
      rescue Errno::ELOOP, Errno::EACCES, Errno::EPERM
        true
      end

      private

      def status_hash(state:, running:, verified:, pid: nil, registered_pid: nil,
                      registry: nil, lock_held: false, error: nil)
        command = registry && registry['command']
        args = registry && Array(registry['args'])
        start_time = registry && registry['start_time']
        exit_status = registry && registry['exit_status']
        exit_signal = registry && (registry.key?('exit_signal') ? registry['exit_signal'] : registry['signal'])
        {
          state: state,
          running: !!running,
          verified: !!verified,
          pid: pid,
          registered_pid: registered_pid || (registry && integer(registry['pid'])),
          command: command ? [command, *args].join(' ') : nil,
          command_name: command,
          args: args,
          start_time: start_time,
          db_path: @db_path,
          root: @root,
          provider: @provider,
          registry_path: @registry_path,
          registry_present: !registry.nil?,
          log_path: @log_path,
          lock_held: !!lock_held,
          exit_status: exit_status,
          exit_signal: exit_signal,
          started_at: registry && registry['spawned_at'],
          exited_at: registry && registry['exited_at'],
          last_lines: registry && registry['last_lines'],
          error: error
        }
      end

      def failure(message)
        Result.new(ok: false, status: status, error: message.to_s)
      end

      def with_guard
        ensure_directories!
        File.open(@guard_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |guard|
          unless guard.flock(File::LOCK_EX | File::LOCK_NB)
            return failure('Another GUI instance is starting or stopping a collector for this database.')
          end
          begin
            yield
          ensure
            guard.flock(File::LOCK_UN)
          end
        end
      end

      def validate_start
        return "Collector script is missing: #{command_script}" unless File.file?(command_script)
        return "Ruby executable is missing: #{@ruby}" unless File.file?(@ruby) && File.executable?(@ruby)
        return "Database does not exist: #{@db_path}" unless File.file?(@db_path)
        if @config_path && !File.file?(@config_path)
          return "Survey configuration does not exist: #{@config_path}"
        end
        unless File.directory?(File.dirname(@db_path))
          return "Database directory does not exist: #{File.dirname(@db_path)}"
        end

        nil
      end

      def ensure_directories!
        [@state_dir, @log_dir].each do |dir|
          FileUtils.mkdir_p(dir, mode: 0o700)
          target = File.lstat(dir)
          raise "State path must not be a symlink: #{dir}" if target.symlink?
          raise "State path is not a directory: #{dir}" unless target.directory?
          File.chmod(0o700, dir)
        end
        true
      end

      def outside_root?(path)
        root = @root.end_with?(File::SEPARATOR) ? @root : "#{@root}#{File::SEPARATOR}"
        !(path == @root || path.start_with?(root))
      end

      def prepare_log!
        return unless File.file?(@log_path)
        return if File.size(@log_path) <= @max_log_bytes

        rotated = "#{@log_path}.1"
        begin
          File.rename(@log_path, rotated)
        rescue StandardError
          File.truncate(@log_path, 0)
        end
        File.chmod(0o600, rotated) if File.file?(rotated)
      end

      def trim_log!
        return unless File.file?(@log_path)
        return if File.size(@log_path) <= @max_log_bytes

        keep = [@max_log_bytes / 2, 1].max
        size = File.size(@log_path)
        offset = [size - keep, 0].max
        tail = File.open(@log_path, 'rb') { |file| file.seek(offset); file.read(keep) || '' }
        File.open(@log_path, File::RDWR) do |file|
          file.truncate(0)
          file.write(tail)
          file.flush
          file.fsync
        end
        File.chmod(0o600, @log_path)
      rescue StandardError
        nil
      end

      def build_env
        base = {}
        source = @env.respond_to?(:to_h) ? @env.to_h : {}
        source.each { |key, value| base[key.to_s] = value.to_s unless value.nil? }
        @env_overrides.each do |key, value|
          value.nil? ? base.delete(key) : base[key] = value.to_s
        end
        base['INNTRACE_DB'] = @db_path
        base['INNTRACE_PROVIDER'] = @provider
        if @config_path
          base['INNTRACE_CONFIG'] = @config_path
        else
          base.delete('INNTRACE_CONFIG')
        end
        base
      end

      def wait_for_start_time(pid)
        deadline = monotonic + 2.0
        loop do
          info = process_info(pid)
          return info[:start_time].to_s if info
          break if monotonic >= deadline
          sleep 0.02
        end
        ''
      end

      def install_monitor(pid, start_time, waiter: nil, command: nil, args: nil)
        @mutex.synchronize do
          @pid = pid
          @waiter = waiter
          @waiter_pid = waiter ? pid : nil
          @last_command = [command, Array(args)] if command
        end
        @closed = false
        monitor = Thread.new { monitor_loop(pid, start_time, waiter) }
        monitor.abort_on_exception = false
        monitor.report_on_exception = false
        @mutex.synchronize do
          @monitor = monitor
        end
      end

      def ensure_monitor(pid, start_time)
        @mutex.synchronize do
          return if @closed
          return if @monitor&.alive?
          @pid = pid
          waiter = @waiter_pid == pid ? @waiter : nil
          monitor = Thread.new { monitor_loop(pid, start_time, waiter) }
          monitor.abort_on_exception = false
          monitor.report_on_exception = false
          @monitor = monitor
        end
      end

      def monitor_loop(pid, start_time, waiter)
        loop do
          break if @mutex.synchronize { @closed }
          if waiter
            if waiter.join(@monitor_interval)
              record_exit(pid, waiter.value)
              break
            end
          else
            sleep @monitor_interval
            break if @mutex.synchronize { @closed }
            info = process_info(pid)
            unless info && info[:state] != 'Z' && info[:start_time].to_s == start_time.to_s
              record_exit(pid, nil)
              break
            end
          end
          trim_log!
        end
      rescue StandardError => error
        record_exit(pid, nil, error: "#{error.class}: #{error.message}")
      end

      def record_exit(pid, process_status, error: nil)
        exit_status = process_status&.exitstatus
        exit_signal = process_status&.termsig
        lines = log_tail(20, max_bytes: 4096)
        entry = {
          'exit_status' => exit_status,
          'exit_signal' => exit_signal,
          'exited_at' => Time.now.to_i,
          'last_lines' => lines
        }
        entry['exit_error'] = error if error
        update_registry_if_pid(pid, entry)
        @mutex.synchronize do
          @last_exit = entry
          @pid = nil if @pid == pid
          if @pid.nil?
            @waiter = nil
            @waiter_pid = nil
          end
          @monitor = nil if @monitor == Thread.current
        end
        emit_change
      rescue StandardError
        nil
      end

      def record_manual_stop(pid, signal)
        existing, = read_registry
        return if existing && (existing.key?('exit_status') || existing.key?('exit_signal') || existing.key?('exited_at'))

        lines = log_tail(20, max_bytes: 4096)
        entry = {
          'exit_status' => nil,
          'exit_signal' => signal,
          'exited_at' => Time.now.to_i,
          'stopped_at' => Time.now.to_i,
          'last_lines' => lines
        }
        update_registry_if_pid(pid, entry)
        @mutex.synchronize { @last_exit = entry if @last_exit.nil? }
      rescue StandardError
        nil
      end

      def collect_waiter(pid)
        waiter = @mutex.synchronize { @waiter }
        return unless waiter
        return unless waiter.join(1.0)

        record_exit(pid, waiter.value)
      rescue StandardError
        nil
      end

      def update_registry_if_pid(pid, fields)
        registry, = read_registry
        return unless registry && integer(registry['pid']) == pid.to_i

        write_registry(registry.merge(fields))
      rescue StandardError
        nil
      end

      def read_registry
        return [nil, nil] unless File.exist?(@registry_path) || File.symlink?(@registry_path)
        return [nil, 'The collector PID registry is a symlink; refusing to trust it.'] if File.symlink?(@registry_path)

        raw = File.read(@registry_path, 64 * 1024)
        data = JSON.parse(raw)
        return [nil, 'The collector PID registry is not a JSON object.'] unless data.is_a?(Hash)

        [data, nil]
      rescue Errno::ENOENT
        [nil, nil]
      rescue JSON::ParserError
        [nil, "The collector PID registry is unreadable: #{@registry_path}"]
      rescue StandardError => error
        [nil, "The collector PID registry is unreadable: #{error.class}: #{error.message}"]
      end

      def write_registry(data)
        ensure_directories!
        temp = File.join(@state_dir, ".#{File.basename(@registry_path)}.#{Process.pid}.#{rand(1 << 32)}")
        begin
          File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write(JSON.generate(data))
            file.flush
            file.fsync
          end
          File.chmod(0o600, temp)
          File.rename(temp, @registry_path)
          begin
            File.open(@state_dir, File::RDONLY) { |dir| dir.fsync }
          rescue StandardError
            nil
          end
        ensure
          File.unlink(temp) if File.exist?(temp)
        end
      end

      def process_info(pid)
        pid = Integer(pid)
        return nil unless pid.positive?

        stat = File.read("/proc/#{pid}/stat")
        closing = stat.rindex(')')
        return nil unless closing

        fields = stat[(closing + 2)..].to_s.split(' ')
        state = fields[0]
        start_time = fields[19]
        return nil unless start_time

        cmdline = File.binread("/proc/#{pid}/cmdline").split("\0")
        cmdline.pop if cmdline.last == '' || cmdline.last.nil?
        { state: state, start_time: start_time.to_s, cmdline: cmdline }
      rescue Errno::ENOENT, Errno::ESRCH, Errno::EACCES
        nil
      rescue ArgumentError, TypeError
        nil
      end

      def command_matches?(registry, cmdline)
        return false if cmdline.nil? || cmdline.empty?

        expected = Array(registry['argv']).map(&:to_s)
        if expected.empty?
          ruby = registry['ruby'].to_s
          script = registry['root'] && File.join(registry['root'].to_s, 'inntrace.rb')
          command = registry['command'].to_s
          return false if script.nil? || command.empty?

          expected = [ruby, script, command, *Array(registry['args']).map(&:to_s)]
        end
        return true if cmdline == expected

        # Tolerate a Ruby launcher symlink difference, but require every script
        # and collector argument to match exactly.
        ruby_name = File.basename(cmdline.first.to_s)
        ruby_name.match?(/\Aruby(?:\d+(?:\.\d+)*)?\z/) &&
          cmdline.length == expected.length && cmdline[1..] == expected[1..]
      end

      def integer(value)
        Integer(value, exception: false)
      end

      def normalize_ingest(value)
        number = case value
                 when Integer
                   value
                 when String
                   value.match?(/\A\d+\z/) ? value.to_i : nil
                 end
        number if number && number.between?(1, MAX_INGEST)
      end

      def signal_process(pid, signal)
        delivered = false
        begin
          Process.kill(signal, -pid)
          delivered = true
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        unless delivered
          begin
            Process.kill(signal, pid)
          rescue Errno::ESRCH, Errno::EPERM
            nil
          end
        end
      end

      def terminate_pid(pid, signal, start_time)
        return unless pid

        if start_time && !alive_with_start?(pid, start_time)
          return
        end
        signal_process(pid, signal)
      end

      def wait_for_exit(pid, start_time, timeout)
        deadline = monotonic + timeout
        loop do
          return true unless alive_with_start?(pid, start_time)
          return false if monotonic >= deadline
          sleep 0.05
        end
      end

      def alive_with_start?(pid, start_time)
        info = process_info(pid)
        return false unless info && info[:state] != 'Z'
        return false if start_time && !start_time.to_s.empty? && info[:start_time].to_s != start_time.to_s

        true
      end

      def exit_state_for(registry)
        return :stopped if registry.nil? || registry.empty?

        status = registry.key?('exit_status') ? registry['exit_status'] : nil
        signal = registry.key?('exit_signal') ? registry['exit_signal'] : registry['signal']
        return :stopped if status.nil? && signal.nil?
        return :stopped if status && status.to_i.zero?
        return :stopped if signal && %w[TERM INT].include?(signal.to_s)

        :failed
      end

      def exit_description(registry)
        status = registry['exit_status']
        signal = registry['exit_signal'] || registry['signal']
        return "signal #{signal}" if signal && status.nil?

        "status #{status}"
      end

      def emit_change
        return if @closed

        callback = @on_change
        return unless callback

        callback.call(status)
      rescue StandardError
        nil
      end

      def stringify_hash(hash)
        hash.each_with_object({}) do |(key, value), result|
          result[key.to_s] = value.nil? ? nil : value.to_s
        end
      end

      def clip_line(line)
        return line if line.bytesize <= 8192

        "#{line.byteslice(0, 8192).to_s.force_encoding(Encoding::UTF_8).scrub('')}…"
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

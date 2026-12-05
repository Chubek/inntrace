# Pure-Ruby GUI backend.  It invokes the existing CLI with Open3 and never
# requires Glimmer/LibUI, so it can be exercised on a headless machine.
require 'json'
require 'open3'
require 'rbconfig'
require_relative 'state'

module InnTRACE
  module GUI
    class Backend
      # Commands the GUI may invoke.  Everything here is read-only; the one
      # deliberate write command requires the explicit allow_write: true flag.
      READ_ONLY_COMMANDS = %w[
        status capacity attempts audit presets query nightly history changes
        observations providers validate competitors-status competitors-validate
      ].freeze
      WRITE_COMMANDS = %w[competitors-resume].freeze

      DEFAULT_TIMEOUT = 30
      DEFAULT_MAX_OUTPUT = 4 * 1024 * 1024
      DEFAULT_MAX_ERROR = 512 * 1024

      Result = Struct.new(
        :ok, :command, :argv, :data, :error, :stderr, :duration, :exit_status,
        :truncated, :raw, keyword_init: true
      ) do
        def ok?
          !!ok
        end
        alias success? ok?

        def to_h
          {
            ok: ok?, command: command, argv: argv, data: data, error: error,
            stderr: stderr, duration: duration, exit_status: exit_status,
            truncated: truncated, raw: raw
          }
        end
      end

      attr_reader :root, :state, :ruby, :timeout, :max_output

      def initialize(root:, state:, timeout: DEFAULT_TIMEOUT,
                     max_output: DEFAULT_MAX_OUTPUT, ruby: RbConfig.ruby,
                     max_error: DEFAULT_MAX_ERROR, runner: nil)
        @root = File.expand_path(root.to_s)
        @state = state
        @timeout = Float(timeout)
        @max_output = Integer(max_output)
        @max_error = Integer(max_error)
        @ruby = ruby.to_s.empty? ? RbConfig.ruby : ruby.to_s
        @runner = runner
        @metadata_mutex = Mutex.new
        @streams = nil
        @streams_loaded = false
        @streams_db_path = nil
        @property_keys = nil
        @property_keys_loaded = false
        @property_keys_db_path = nil
      end

      # Synchronous command invocation.
      #
      # parse: false returns the bounded stdout as Result#data for the CLI
      # commands that intentionally print plain text (validate and
      # competitors-validate).  JSON remains the default.
      def run(command, *args, parse: true, timeout: nil, env: {}, allow_write: false)
        name = command.to_s
        argv = [@ruby, File.join(@root, 'inntrace.rb'), name, *args.map { |arg| arg.to_s }]
        unless allowed_command?(name, allow_write: allow_write)
          return failure_result(
            name, argv,
            "Command not allowed: #{name} (read-only whitelist; competitors-resume requires allow_write: true)"
          )
        end
        if argv.any? { |part| part.include?("\0") }
          return failure_result(name, argv, 'Command arguments must not contain NUL bytes')
        end

        seconds = timeout.nil? ? @timeout : Float(timeout)
        raise ArgumentError, 'Timeout must be a finite positive number' unless seconds.positive? && seconds.finite?
      rescue ArgumentError, TypeError => e
        return failure_result(name, argv, "Invalid command arguments: #{e.message}")
      else
        captured = capture(argv, build_env(env), seconds)
        result_from_capture(name, argv, captured, parse: parse, timeout: seconds)
      end

      # Runs the command on a background thread.  The callback is invoked
      # exactly once, even if the command fails; callback exceptions are
      # deliberately swallowed so they cannot escape the thread.
      def async(command, *args, timeout: nil, env: {}, allow_write: false, &callback)
        callback ||= proc {}
        Thread.new do
          Thread.current.report_on_exception = false
          result = begin
            run(command, *args, timeout: timeout, env: env, allow_write: allow_write)
          rescue StandardError => e
            failure_result(command.to_s, [], "Backend error: #{e.class}: #{e.message}")
          end
          begin
            callback.call(result)
          rescue StandardError
            # Async boundary: never leak an exception or stack trace.
          end
          result
        end
      end

      # Thin convenience helpers.  They all return Result and delegate to #run
      # so the whitelist, argument-array, timeout and output rules are identical.
      def status(**options)
        run('status', **options)
      end

      def capacity(**options)
        run('capacity', **options)
      end

      def attempts(limit = 50, **options)
        run('attempts', limit, **options)
      end

      def audit(**options)
        run('audit', **options)
      end

      def presets(**options)
        run('presets', **options)
      end

      def query(from, through, guests, nights, *properties, **options)
        run('query', from, through, guests, nights, *properties, **options)
      end

      def nightly(from, through, guests, *properties, **options)
        run('nightly', from, through, guests, *properties, **options)
      end

      def history(property, arrival, guests, nights, **options)
        run('history', property, arrival, guests, nights, **options)
      end

      def changes(property, arrival, guests, nights, **options)
        run('changes', property, arrival, guests, nights, **options)
      end

      def observations(property, arrival, guests, nights, **options)
        run('observations', property, arrival, guests, nights, **options)
      end

      def command_available?(name)
        command = name.to_s
        return false if command.empty?
        return false unless File.file?(File.join(@root, 'inntrace.rb'))
        require_relative '../cli_help'
        CLIHelp::COMMANDS.key?(command)
      rescue StandardError, LoadError
        READ_ONLY_COMMANDS.include?(command) || WRITE_COMMANDS.include?(command)
      end

      def db_exists?
        @state.db_exists?
      end

      # Provider/profile rows for report filters.  Uses a read-only TraceStore
      # connection when available and falls back to the read-only `presets`
      # CLI output for old or unavailable schemas.
      def streams
        @metadata_mutex.synchronize do
          if !@streams_loaded || @streams_db_path != @state.db_path
            @streams = load_streams
            @streams_loaded = true
            @streams_db_path = @state.db_path
          end
          @streams
        end
      end

      def property_keys
        @metadata_mutex.synchronize do
          if !@property_keys_loaded || @property_keys_db_path != @state.db_path
            @property_keys = load_property_keys
            @property_keys_loaded = true
            @property_keys_db_path = @state.db_path
          end
          @property_keys
        end
      end

      def providers
        result = run('providers')
        rows = result.ok? && result.data.is_a?(Array) ? result.data : []
        rows.filter_map do |row|
          case row
          when Hash
            row
          when String
            {'name' => row, 'provider' => row}
          when nil
            nil
          else
            {'name' => row.to_s, 'provider' => row.to_s}
          end
        end
      rescue StandardError
        []
      end

      def refresh_metadata
        @metadata_mutex.synchronize do
          @streams = load_streams
          @streams_loaded = true
          @streams_db_path = @state.db_path
          @property_keys = load_property_keys
          @property_keys_loaded = true
          @property_keys_db_path = @state.db_path
        end
        true
      end

      private

      def allowed_command?(name, allow_write:)
        READ_ONLY_COMMANDS.include?(name) ||
          (allow_write && WRITE_COMMANDS.include?(name))
      end

      # Process.spawn merges this delta with the parent environment.  A nil
      # value explicitly removes an inherited variable (for example a stale
      # INNTRACE_CONFIG), while every variable not named here is preserved.
      def build_env(extra)
        env = {}
        apply_env(env, @state.env_overrides)
        apply_env(env, extra)
        env
      end

      def apply_env(env, values)
        return unless values.respond_to?(:each_pair)
        values.each_pair do |key, value|
          name = key.to_s
          env[name] = value.nil? ? nil : value.to_s
        end
      end

      def capture(argv, env, timeout)
        return run_fake_runner(argv, env, timeout) if @runner

        started = monotonic
        stdout = String.new(encoding: Encoding::BINARY)
        stderr = String.new(encoding: Encoding::BINARY)
        timed_out = false
        exit_status = nil
        spawn_error = nil
        out_truncated = false
        err_truncated = false

        begin
          Open3.popen3(env, *argv, chdir: @root, pgroup: true) do |stdin, out_io, err_io, wait_thread|
            pid = wait_thread.pid
            close_quietly(stdin)
            [out_io, err_io].each do |io|
              io.binmode
              begin
                io.nonblock = true
              rescue StandardError
                # Some Ruby/platform combinations do not support nonblocking
                # pipe IO.  The select loop still works without it.
              end
            end

            streams = {out_io => [:out, @max_output], err_io => [:err, @max_error]}
            deadline = started + timeout
            pump = pump_streams(streams, stdout, stderr, deadline) do
              terminate_group(pid)
            end
            timed_out = pump[:timed_out]
            out_truncated = pump[:out_truncated]
            err_truncated = pump[:err_truncated]
            # Kill and close any pipes left after a timeout; do not let a child
            # hold the GUI thread hostage by keeping a pipe open.
            unless streams.empty?
              terminate_group(pid)
              timed_out = true
              streams.each_key { |io| close_quietly(io) }
              streams.clear
            end

            remaining = deadline - monotonic
            if timed_out
              wait_thread.join(1.0)
            elsif remaining <= 0
              terminate_group(pid)
              timed_out = true
              wait_thread.join(1.0)
            elsif wait_thread.join(remaining).nil?
              terminate_group(pid)
              timed_out = true
              wait_thread.join(1.0)
            end
            exit_status = wait_thread.value.exitstatus
          end
        rescue Errno::ENOENT => e
          spawn_error = "Cannot execute #{argv.first.inspect}: #{e.message}"
        rescue SystemCallError, ArgumentError, IOError => e
          spawn_error = "Cannot run command: #{e.class}: #{e.message}"
        end

        {
          stdout: stdout, stderr: stderr, exit_status: exit_status,
          duration: monotonic - started, truncated: out_truncated || err_truncated,
          out_truncated: out_truncated, err_truncated: err_truncated,
          timed_out: timed_out, spawn_error: spawn_error
        }
      end

      # Read both pipes with a bounded buffer and one deadline.  Returns the
      # timeout/truncation state; the submitted block terminates the group.
      def pump_streams(streams, stdout, stderr, deadline, &on_timeout)
        out_truncated = false
        err_truncated = false
        timed_out = false
        until streams.empty?
          remaining = deadline - monotonic
          if remaining <= 0
            timed_out = true
            on_timeout.call
            break
          end

          ready = IO.select(streams.keys, nil, nil, [remaining, 0.05].min)
          next unless ready

          ready.first.each do |io|
            spec = streams[io]
            next unless spec
            kind, limit = spec
            begin
              chunk = io.read_nonblock(65_536)
            rescue IO::WaitReadable
              next
            rescue EOFError, IOError, Errno::EBADF
              streams.delete(io)
              close_quietly(io)
              next
            end

            buffer = kind == :out ? stdout : stderr
            truncated = kind == :out ? out_truncated : err_truncated
            room = limit - buffer.bytesize
            if room <= 0
              truncated = true
            elsif chunk.bytesize > room
              buffer << chunk.byteslice(0, room)
              truncated = true
            else
              buffer << chunk
            end
            if kind == :out
              out_truncated = truncated
            else
              err_truncated = truncated
            end
          end
        end
        {timed_out: timed_out, out_truncated: out_truncated, err_truncated: err_truncated}
      end

      def terminate_group(pid)
        return unless pid
        signal_group('TERM', pid)
        stop_at = monotonic + 0.12
        sleep(0.01) while monotonic < stop_at
        signal_group('KILL', pid)
      rescue StandardError
        # Best effort: the process may already have exited.
      end

      def signal_group(signal, pid)
        Process.kill(signal, -pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill(signal, pid)
        rescue Errno::ESRCH, Errno::EPERM
          # Gone.
        end
      end

      def close_quietly(io)
        io.close unless io.closed?
      rescue IOError, SystemCallError
        # Already closed.
      end

      def result_from_capture(name, argv, captured, parse:, timeout:)
        duration = captured[:duration].to_f
        raw_bytes = captured[:stdout] || ''.b
        err_bytes = captured[:stderr] || ''.b
        raw = utf8(raw_bytes)
        stderr = utf8(err_bytes)

        if captured[:spawn_error]
          return failure_result(name, argv, captured[:spawn_error],
                                duration: duration, truncated: captured[:truncated],
                                raw: bounded(raw_bytes, @max_output))
        end
        if captured[:timed_out]
          return failure_result(name, argv, "Command timed out after #{format_seconds(timeout)}s",
                                duration: duration, exit_status: captured[:exit_status],
                                truncated: captured[:truncated],
                                raw: bounded(raw_bytes, @max_output))
        end
        if captured[:out_truncated]
          return failure_result(name, argv,
                                "Command output exceeded the #{@max_output}-byte limit (truncated)",
                                duration: duration, exit_status: captured[:exit_status],
                                truncated: true, raw: bounded(raw_bytes, @max_output))
        end
        if captured[:err_truncated]
          return failure_result(name, argv,
                                "Command error output exceeded the #{@max_error}-byte limit (truncated)",
                                duration: duration, exit_status: captured[:exit_status],
                                truncated: true, raw: bounded(raw_bytes, @max_output))
        end
        if raw.nil? || stderr.nil?
          return failure_result(name, argv, 'Command output was not valid UTF-8',
                                duration: duration, exit_status: captured[:exit_status],
                                truncated: captured[:truncated],
                                raw: bounded(raw_bytes, @max_output))
        end

        status = captured[:exit_status]
        unless status == 0
          message = stderr.strip
          message = "Command failed with exit status #{status.nil? ? 'unknown' : status}" if message.empty?
          return failure_result(name, argv, message,
                                stderr: stderr, duration: duration, exit_status: status,
                                truncated: captured[:truncated], raw: raw)
        end

        unless parse
          return Result.new(
            ok: true, command: name, argv: argv, data: raw, error: nil,
            stderr: stderr, duration: duration, exit_status: status,
            truncated: false, raw: raw
          )
        end

        if raw.strip.empty?
          return failure_result(name, argv, 'Command produced no JSON output',
                                stderr: stderr, duration: duration, exit_status: status,
                                truncated: false, raw: raw)
        end

        data = JSON.parse(raw)
        Result.new(
          ok: true, command: name, argv: argv, data: data, error: nil,
          stderr: stderr, duration: duration, exit_status: status,
          truncated: false, raw: raw
        )
      rescue JSON::ParserError, EncodingError, ArgumentError => e
        failure_result(name, argv, "Invalid JSON from #{name}: #{short_error(e.message)}",
                       stderr: stderr.to_s, duration: duration, exit_status: captured[:exit_status],
                       truncated: false, raw: raw.to_s)
      end

      def failure_result(name, argv, error, stderr: '', duration: 0.0,
                         exit_status: nil, truncated: false, raw: '')
        Result.new(
          ok: false, command: name.to_s, argv: Array(argv), data: nil,
          error: short_error(error), stderr: stderr.to_s, duration: duration.to_f,
          exit_status: exit_status, truncated: !!truncated, raw: raw.to_s
        )
      end

      def load_streams
        return [] unless db_exists?
        begin
          require_relative '../trace_store'
          db = TraceStore.new(@state.db_path, readonly: true)
          rows = db.sql(<<~SQL)
            SELECT s.provider, s.profile_id, p.currency, p.market, p.market_language
            FROM survey_stream s JOIN survey_profile p ON p.id = s.profile_id
            ORDER BY s.provider, s.profile_id;
          SQL
          return rows.map do |row|
            {
              'provider' => row['provider'],
              'profile' => row['profile_id'],
              'profile_id' => row['profile_id'],
              'currency' => row['currency'],
              'market' => row['market'],
              'market_language' => row['market_language'],
              'label' => "#{row['provider']} / #{row['profile_id']}"
            }
          end
        rescue StandardError, LoadError
          # Fall back to the read-only CLI below.
        end
        presets_streams
      end

      def load_property_keys
        return [] unless db_exists?
        begin
          require_relative '../trace_store'
          db = TraceStore.new(@state.db_path, readonly: true)
          return db.sql('SELECT DISTINCT property_id AS id FROM provider_listing ORDER BY property_id;')
                   .map { |row| row['id'] }.compact
        rescue StandardError, LoadError
          # Fall back to the read-only CLI below.
        end
        presets_property_keys
      end

      def presets_metadata
        result = run('presets')
        result.ok? && result.data.is_a?(Array) ? result.data : []
      rescue StandardError
        []
      end

      def presets_streams
        groups = {}
        presets_metadata.each do |row|
          provider = row['provider']
          profile = row['profile_id']
          next if provider.nil? || profile.nil?
          key = [provider, profile]
          entry = groups[key] ||= {
            'provider' => provider, 'profile' => profile, 'profile_id' => profile,
            'currency' => nil, 'market' => nil, 'market_language' => nil,
            'label' => "#{provider} / #{profile}", 'planned' => 0, 'observed' => 0
          }
          entry['planned'] += row['planned'].to_i
          entry['observed'] += row['observed'].to_i
          entry['active'] = true if row['active']
        end
        groups.values.sort_by { |row| [row['provider'], row['profile']] }
      end

      def presets_property_keys
        presets_metadata.map { |row| row['id'] }.compact.uniq.sort
      end

      def run_fake_runner(argv, env, timeout)
        started = monotonic
        value = @runner.call(
          argv, env, chdir: @root, timeout: timeout,
          max_output: @max_output, max_error: @max_error
        )
        value = value.transform_keys(&:to_sym) if value.respond_to?(:transform_keys)
        {
          stdout: (value[:stdout] || '').to_s.b,
          stderr: (value[:stderr] || '').to_s.b,
          exit_status: value[:exit_status],
          duration: value.fetch(:duration, monotonic - started),
          truncated: !!value[:truncated],
          out_truncated: !!value[:out_truncated],
          err_truncated: !!value[:err_truncated],
          timed_out: !!value[:timed_out],
          spawn_error: value[:spawn_error]
        }
      rescue StandardError => e
        {
          stdout: ''.b, stderr: ''.b, exit_status: nil,
          duration: monotonic - started, truncated: false,
          out_truncated: false, err_truncated: false, timed_out: false,
          spawn_error: "Fake runner failed: #{e.class}: #{e.message}"
        }
      end

      def utf8(bytes)
        text = bytes.dup.force_encoding(Encoding::UTF_8)
        text.valid_encoding? ? text : nil
      end

      def bounded(bytes, limit)
        bytes.byteslice(0, limit).to_s.dup.force_encoding(Encoding::UTF_8)
      end

      def short_error(message)
        text = message.to_s
        text = text.byteslice(0, 2000).to_s + '…' if text.bytesize > 2000
        text
      end

      def format_seconds(value)
        rounded = value.to_f.round(3)
        rounded == rounded.to_i ? rounded.to_i : rounded
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

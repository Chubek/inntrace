# Pure-Ruby GUI state.  This file must not require Glimmer or LibUI.
require 'fileutils'

module InnTRACE
  module GUI
    # Small helper for files the GUI may legitimately create (logs, backups).
    # Nothing is created until #ensure! is called by the owner.
    class Paths
      attr_reader :root

      def initialize(root: nil, env: ENV)
        @root = root && File.expand_path(root.to_s)
        @env = env || {}
      end

      def state_dir
        base = @env['XDG_STATE_HOME'].to_s
        base = nil unless !base.empty? && absolute?(base)
        unless base
          home = @env['HOME'].to_s
          if home.empty?
            home = begin
              Dir.home
            rescue StandardError
              '.'
            end
          end
          base = File.join(home, '.local', 'state')
        end
        File.expand_path(File.join(base, 'inntrace'))
      end

      def log_dir
        File.join(state_dir, 'logs')
      end

      def backup_dir
        File.join(state_dir, 'backups')
      end

      # Create the private state tree.  Returns the state directory.
      def ensure!
        [state_dir, log_dir, backup_dir].each do |directory|
          FileUtils.mkdir_p(directory, mode: 0o700)
          begin
            File.chmod(0o700, directory)
          rescue SystemCallError
            # Best effort; the owner may not be allowed to chmod a directory
            # supplied by the environment.
          end
        end
        state_dir
      end

      private

      def absolute?(path)
        File.absolute_path?(path)
      end
    end

    # Mutable, testable application state shared by every tab.  The backend
    # receives defaults from this object through #env_overrides.
    class State
      DEFAULT_PROVIDER = 'demo'.freeze
      DEFAULT_REFRESH_SECONDS = 30
      MIN_REFRESH_SECONDS = 5
      MAX_REFRESH_SECONDS = 3600

      attr_reader :root, :paths
      attr_accessor :status_message, :last_error

      def initialize(root:, env: ENV, options: {})
        @root = File.expand_path(root.to_s)
        @env = env || {}
        @option_warnings = []
        @provider = DEFAULT_PROVIDER
        @db_path = nil
        @config_path = nil
        @report_provider = nil
        @report_profile = nil
        @refresh_seconds = DEFAULT_REFRESH_SECONDS
        @auto_refresh = true
        @status_message = 'Ready'
        @last_error = nil
        @paths = Paths.new(root: @root, env: @env)

        apply_options(normalize_options(options))
        @db_path ||= default_db_path
      end

      def db_path
        @db_path
      end
      alias database_path db_path

      def db_path=(value)
        unless value.is_a?(String) && !value.strip.empty?
          raise ArgumentError, 'Database path must be a nonempty string'
        end
        @db_path = File.expand_path(value.strip)
      end

      def config_path
        @config_path
      end

      def config_path=(value)
        if value.nil? || value.to_s.strip.empty?
          @config_path = nil
        else
          @config_path = File.expand_path(value.to_s.strip)
        end
      end

      def provider
        @provider
      end

      def provider=(value)
        text = value.to_s.strip
        raise ArgumentError, 'Provider name must be a nonempty string' if text.empty?
        @provider = text
      end

      def report_provider
        @report_provider
      end

      def report_provider=(value)
        @report_provider = optional_name(value, 'Report provider')
      end

      def report_profile
        @report_profile
      end

      def report_profile=(value)
        @report_profile = optional_name(value, 'Report profile')
      end

      def refresh_seconds
        @refresh_seconds
      end

      def refresh_seconds=(value)
        number = Integer(value)
        unless number.between?(MIN_REFRESH_SECONDS, MAX_REFRESH_SECONDS)
          raise ArgumentError,
                "Refresh interval must be between #{MIN_REFRESH_SECONDS} and #{MAX_REFRESH_SECONDS} seconds"
        end
        @refresh_seconds = number
      rescue ArgumentError, TypeError
        raise ArgumentError,
              "Refresh interval must be an integer between #{MIN_REFRESH_SECONDS} and #{MAX_REFRESH_SECONDS}"
      end

      def auto_refresh
        @auto_refresh
      end

      def auto_refresh=(value)
        @auto_refresh = !!value
      end

      def banner
        warnings = @option_warnings.dup
        if db_exists?
          version = db_schema_version
          expected = expected_schema_version
          if version.nil?
            warnings << "Cannot read the database schema at #{@db_path}; " \
                        'check file permissions or run `ruby inntrace.rb migrate`.'
          elsif version < expected
            warnings << "Database schema version #{version} is older than supported version #{expected}; " \
                        'run `ruby inntrace.rb migrate` (stop the collector and back it up first).'
          elsif version > expected
            warnings << "Database schema version #{version} is newer than supported version #{expected}; " \
                        'upgrade InnTRACE before writing to it.'
          end
        elsif File.exist?(@db_path)
          warnings << "Database path is not a regular file: #{@db_path}."
        else
          warnings << "Database not found: #{@db_path}. Start a survey or select another database."
        end

        if @config_path && !File.file?(@config_path)
          warnings << "Survey configuration not found: #{@config_path}."
        end

        warnings
      end

      def db_exists?
        File.file?(@db_path)
      end

      def to_h
        {
          'root' => @root,
          'db_path' => @db_path,
          'database_path' => @db_path,
          'config_path' => @config_path,
          'provider' => @provider,
          'report_provider' => @report_provider,
          'report_profile' => @report_profile,
          'refresh_seconds' => @refresh_seconds,
          'auto_refresh' => @auto_refresh,
          'status_message' => @status_message,
          'last_error' => @last_error,
          'db_exists' => db_exists?,
          'banner' => banner
        }
      end

      # Environment values that must be applied to every CLI subprocess.  A nil
      # value means "remove this key from the inherited environment".
      def env_overrides
        {
          'INNTRACE_DB' => @db_path,
          'INNTRACE_PROVIDER' => @provider,
          'INNTRACE_CONFIG' => @config_path,
          'INNTRACE_REPORT_PROVIDER' => @report_provider,
          'INNTRACE_REPORT_PROFILE' => @report_profile
        }
      end

      def select_stream(provider, profile)
        self.report_provider = provider
        self.report_profile = profile
        self
      end

      private

      def normalize_options(options)
        return {} if options.nil?
        unless options.respond_to?(:each_pair)
          raise ArgumentError, 'GUI options must be a hash'
        end
        options.each_pair.to_h do |key, value|
          [key.is_a?(String) ? key.to_sym : key, value]
        end
      end

      def apply_options(options)
        if options.key?(:provider)
          begin
            self.provider = options[:provider]
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        elsif @env['INNTRACE_PROVIDER'] && !@env['INNTRACE_PROVIDER'].to_s.strip.empty?
          begin
            self.provider = @env['INNTRACE_PROVIDER']
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        end

        if options.key?(:config)
          begin
            self.config_path = options[:config]
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        elsif @env['INNTRACE_CONFIG'] && !@env['INNTRACE_CONFIG'].to_s.strip.empty?
          self.config_path = @env['INNTRACE_CONFIG']
        end

        if options.key?(:db)
          begin
            self.db_path = options[:db]
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        elsif @env['INNTRACE_DB'] && !@env['INNTRACE_DB'].to_s.strip.empty?
          begin
            self.db_path = @env['INNTRACE_DB']
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        end

        if options.key?(:report_provider)
          begin
            self.report_provider = options[:report_provider]
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        elsif @env['INNTRACE_REPORT_PROVIDER']
          self.report_provider = @env['INNTRACE_REPORT_PROVIDER']
        end

        if options.key?(:report_profile)
          begin
            self.report_profile = options[:report_profile]
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        elsif @env['INNTRACE_REPORT_PROFILE']
          self.report_profile = @env['INNTRACE_REPORT_PROFILE']
        end

        if options.key?(:refresh_seconds) && !options[:refresh_seconds].nil?
          begin
            self.refresh_seconds = options[:refresh_seconds]
          rescue ArgumentError => e
            @option_warnings << e.message
          end
        end

        self.auto_refresh = !options[:no_refresh] if options.key?(:no_refresh)
      end

      def default_db_path
        return File.expand_path(@env['INNTRACE_DB']) if @env['INNTRACE_DB'] && !@env['INNTRACE_DB'].to_s.strip.empty?
        name = @config_path ? 'trace' : @provider
        File.join(@root, "#{name}.sqlite3")
      end

      def optional_name(value, label)
        return nil if value.nil?
        text = value.to_s.strip
        return nil if text.empty?
        if text.match?(/[[:cntrl:]]/)
          raise ArgumentError, "#{label} must not contain control characters"
        end
        text
      end

      def db_schema_version
        stat = begin
          File.stat(@db_path)
        rescue StandardError
          nil
        end
        key = stat && [@db_path, stat.mtime.to_f, stat.size]
        return @schema_cache_version if key && @schema_cache_key == key

        version = begin
          require_relative '../store'
          Store.new(@db_path, readonly: true).sql('PRAGMA user_version').first&.fetch('user_version', nil)
        rescue StandardError, LoadError
          nil
        end
        if version && key
          @schema_cache_key = key
          @schema_cache_version = version
        end
        version
      end

      def expected_schema_version
        require_relative '../trace_store'
        TraceStore::VERSION
      rescue StandardError, LoadError
        3
      end
    end
  end
end

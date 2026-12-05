# Lazy entry point for the native InnTRACE desktop client.
#
# Requiring this file must NOT load glimmer-dsl-libui or the native libui
# library.  Only InnTRACE::GUI.launch loads the GUI stack.
require 'rbconfig'
require_relative 'gui/state'
require_relative 'gui/backend'

module InnTRACE
  module GUI
    class Error < StandardError; end
    class DependencyError < Error; end

    USAGE = 'gui [--db FILE] [--config FILE] [--provider NAME] ' \
            '[--report-provider NAME] [--report-profile NAME] ' \
            '[--refresh SECONDS] [--no-refresh]'.freeze

    KNOWN_OPTIONS = %i[
      db config provider report_provider report_profile refresh_seconds
      no_refresh root
    ].freeze

    INSTALL_HINT = 'Install the optional GUI gems and native LibUI library ' \
                   '(see docs/gui-install.md, or run `sh install.sh --gui`).'.freeze

    class << self
      # Resolve the application root from either the repository or the
      # installed launcher.  __dir__ is <root>/lib in both layouts.
      def default_root
        @default_root ||= begin
          root = File.expand_path('..', __dir__)
          begin
            File.realpath(root)
          rescue StandardError
            root
          end
        end
      end

      # True when the GUI stack and a graphical session appear to be present.
      # This method must never raise.
      def available?
        return @available unless @available.nil?
        @available = begin
          display_available? && gem_installed?('glimmer-dsl-libui') && gem_installed?('libui')
        rescue StandardError, LoadError
          false
        end
      end

      def display_available?
        host = RbConfig::CONFIG['host_os'].to_s
        return true unless host.match?(/linux|bsd/i)
        !ENV['DISPLAY'].to_s.empty? || !ENV['WAYLAND_DISPLAY'].to_s.empty?
      end

      # Parse the arguments after `inntrace gui`.  Returns a symbol-keyed hash
      # suitable for launch.  Raises ArgumentError with a short message.
      def parse_arguments(args, root: nil)
        options = {}
        options[:root] = File.expand_path(root) if root
        remaining = Array(args).dup
        until remaining.empty?
          argument = remaining.shift
          case argument
          when '--db'
            options[:db] = option_value!(remaining, '--db')
          when /\A--db=(.+)\z/
            options[:db] = Regexp.last_match(1)
          when '--config'
            options[:config] = option_value!(remaining, '--config')
          when /\A--config=(.+)\z/
            options[:config] = Regexp.last_match(1)
          when '--provider'
            options[:provider] = option_value!(remaining, '--provider')
          when /\A--provider=(.+)\z/
            options[:provider] = Regexp.last_match(1)
          when '--report-provider'
            options[:report_provider] = option_value!(remaining, '--report-provider')
          when /\A--report-provider=(.+)\z/
            options[:report_provider] = Regexp.last_match(1)
          when '--report-profile'
            options[:report_profile] = option_value!(remaining, '--report-profile')
          when /\A--report-profile=(.+)\z/
            options[:report_profile] = Regexp.last_match(1)
          when '--refresh'
            options[:refresh_seconds] = refresh_value!(option_value!(remaining, '--refresh'))
          when /\A--refresh=(.+)\z/
            options[:refresh_seconds] = refresh_value!(Regexp.last_match(1))
          when '--no-refresh'
            options[:no_refresh] = true
          when '--help', '-h'
            raise ArgumentError, "Usage: ruby inntrace.rb #{USAGE}"
          else
            raise ArgumentError,
                  "Unknown gui option: #{argument}. Usage: ruby inntrace.rb #{USAGE}"
          end
        end
        options
      end

      # Parse, validate and run the GUI.  Blocks until the window closes.
      # Raises DependencyError when the GUI stack or display is unavailable.
      def launch(options = {})
        opts = normalize_options(options)
        root = File.expand_path(opts[:root] || default_root)
        ensure_dependencies!

        begin
          require_relative 'gui/application'
        rescue LoadError, StandardError => e
          raise DependencyError, "The desktop application could not be loaded: #{e.message}. #{INSTALL_HINT}"
        end

        state = State.new(root: root, env: ENV, options: opts)
        backend = Backend.new(root: root, state: state)
        application = Application.new(root: root, state: state, backend: backend)
        application.run
        nil
      rescue DependencyError, Error
        raise
      rescue StandardError => e
        raise Error, "Could not start the InnTRACE GUI: #{e.class}: #{e.message}"
      end

      private

      def gem_installed?(name)
        require 'rubygems'
        !Gem::Specification.find_by_name(name).nil?
      rescue StandardError, LoadError
        false
      end

      def option_value!(args, option)
        value = args.shift
        if value.nil? || value.start_with?('--')
          raise ArgumentError, "#{option} requires a value. Usage: ruby inntrace.rb #{USAGE}"
        end
        value
      end

      def refresh_value!(value)
        number = Integer(value, 10)
        unless number.between?(State::MIN_REFRESH_SECONDS, State::MAX_REFRESH_SECONDS)
          raise ArgumentError,
                "--refresh must be between #{State::MIN_REFRESH_SECONDS} and " \
                "#{State::MAX_REFRESH_SECONDS} seconds"
        end
        number
      rescue ArgumentError, TypeError
        raise ArgumentError,
              "--refresh must be an integer between #{State::MIN_REFRESH_SECONDS} and " \
              "#{State::MAX_REFRESH_SECONDS} seconds"
      end

      def normalize_options(options)
        unless options.nil? || options.respond_to?(:each_pair)
          raise Error, 'GUI options must be a hash'
        end
        normalized = {}
        (options || {}).each_pair do |key, value|
          symbol = key.is_a?(String) ? key.to_sym : key
          if KNOWN_OPTIONS.include?(symbol)
            normalized[symbol] = value
          else
            warn "InnTRACE GUI: ignoring unknown option #{key.inspect}"
          end
        end
        normalized
      end

      def ensure_dependencies!
        begin
          require 'glimmer-dsl-libui'
        rescue LoadError, StandardError => e
          raise DependencyError,
                "Glimmer DSL for LibUI is not available (#{e.class}: #{e.message}). #{INSTALL_HINT}"
        end
        unless display_available?
          raise DependencyError,
                "no graphical display was detected (set DISPLAY or WAYLAND_DISPLAY). #{INSTALL_HINT}"
        end
        true
      end
    end
  end
end

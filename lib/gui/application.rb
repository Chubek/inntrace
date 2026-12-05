# The only GUI file allowed to load Glimmer DSL for LibUI.
require 'timeout'
require 'logger'
require_relative '../gui'
require 'glimmer-dsl-libui'

# Glimmer's default logger prints inspected objects for invalid-keyword
# errors.  Those objects can contain the full process environment, including
# credentials, so keep the GUI's native logger quiet.  Application rescues and
# reports sanitised messages itself.
begin
  Glimmer::Config.logger = Logger.new(IO::NULL)
  Glimmer::Config.logger.level = Logger::FATAL
rescue StandardError
  # Logging suppression is best effort.
end

module InnTRACE
  module GUI
    class Application
      include Glimmer

      TAB_SPECS = [
        [:overview, 'Overview', 'OverviewView', 'overview'],
        [:rates, 'Rates', 'RatesView', 'rates'],
        [:history, 'History', 'HistoryView', 'history'],
        [:properties, 'Properties', 'PropertiesView', 'properties'],
        [:operations, 'Operations', 'OperationsView', 'operations'],
        [:settings, 'Settings', 'SettingsView', 'settings']
      ].freeze

      CLEANUP_BUDGET_SECONDS = 3.0
      SENSITIVE_ENV_KEY = /(KEY|TOKEN|SECRET|PASS|AUTH|COOKIE|CREDENTIAL|PRIVATE|CERT)/i

      attr_reader :root, :state, :backend, :main_window, :status_label, :views,
                  :tab_titles, :view_errors

      def initialize(root:, state:, backend:)
        @root = File.expand_path(root.to_s)
        @state = state
        @backend = backend
        @views = {}
        @view_errors = {}
        @tab_titles = []
        @cleanups = []
        @stream_listeners = []
        @in_flight = {}
        @in_flight_mutex = Mutex.new
        @running = false
        @built = false
        @closed = false
        @shutdown_started = false
        @shutdown_mutex = Mutex.new
        @timer_generation = 0
      end

      # Builds the window (if needed), runs the LibUI main loop and returns
      # after the window closes.  Never terminates a collector process.
      def run
        # Mark the GUI loop as the marshalling target before views render so
        # early async results are queued to the main loop rather than touching
        # LibUI widgets from a worker thread.
        @running = true
        build unless @built
        restart_refresh_timer
        @main_window.show
        nil
      ensure
        @running = false
        shutdown
      end

      # Constructs the window and all six tabs without entering the LibUI main
      # loop.  Used by run and by headless lifecycle tests that call destroy.
      def build
        return @main_window if @built
        begin
          create_menus
          @main_window = window('InnTRACE', 1200, 800) do
            margined true
            resizable true

            on_closing do
              shutdown
              nil
            end

            on_destroy do
              shutdown
            end

            vertical_box do
              tab do
                TAB_SPECS.each do |key, title, constant, file|
                  build_tab(key, title, constant, file)
                end
              end
              horizontal_separator { stretchy false }
              @status_label = label(@state.status_message) { stretchy false }
            end
          end
          @built = true
          @main_window
        rescue StandardError, LoadError, SyntaxError => e
          message = safe_error(e)
          warn "InnTRACE GUI construction failed: #{message}"
          begin
            # Only show a native dialog once LibUI has a real window.  Calling
            # uiMsgBoxError while GTK has no usable display can crash libui.
            if Glimmer::LibUI::ControlProxy.main_window_proxy
              msg_box_error('InnTRACE', "Cannot build the InnTRACE window:\n#{safe_error(e, limit: 300)}")
            end
          rescue StandardError
            # The dialog is optional; the logged error above is enough.
          end
          raise InnTRACE::GUI::Error, "Cannot build the desktop window: #{message}"
        end
      end

      def view(name)
        @views[name.to_sym]
      end

      # Queue a block on the LibUI main loop.  When the loop is not running the
      # block is executed inline (tests and construction-time callbacks).
      def post(&block)
        return false unless block
        if @running
          Glimmer::LibUI.queue_main do
            begin
              block.call
            rescue StandardError => e
              report_internal_error(e)
            end
          end
        else
          begin
            block.call
          rescue StandardError => e
            report_internal_error(e)
          end
        end
        true
      end

      # Standard non-overlapping background request.  A second request with
      # the same key is ignored while the first is in flight.  The callback is
      # always marshalled through #post.
      def request(key, command, *args, timeout: 30, env: {}, allow_write: false, &block)
        key = key.to_sym
        @in_flight_mutex.synchronize do
          return false if @in_flight[key]
          @in_flight[key] = true
        end
        begin
          backend.async(command, *args, timeout: timeout, env: env, allow_write: allow_write) do |result|
            if @closed
              @in_flight_mutex.synchronize { @in_flight.delete(key) }
              next
            end
            post do
              begin
                block.call(result) if block
              rescue StandardError => e
                report_internal_error(e)
              ensure
                @in_flight_mutex.synchronize { @in_flight.delete(key) }
              end
            end
          end
          true
        rescue StandardError => e
          @in_flight_mutex.synchronize { @in_flight.delete(key) }
          notify("Could not start #{command}: #{safe_error(e, limit: 300)}", error: true)
          false
        end
      end

      def in_flight?(key)
        symbol = key.to_sym
        @in_flight_mutex.synchronize { !!@in_flight[symbol] }
      rescue StandardError
        false
      end

      # Update the status bar.  Errors are recorded in state.last_error so the
      # Settings/Overview tabs and diagnostics can show them; dialogs are kept
      # for construction failures so routine refresh errors do not block the UI.
      def notify(message, error: false)
        text = message.to_s
        text = redact_text(text) if error
        @state.status_message = text
        if error
          @state.last_error = text
        else
          @state.last_error = nil
        end
        update_status_label
        text
      end

      def select_stream(provider, profile)
        @state.select_stream(provider, profile)
        notify("Report stream: #{[provider, profile].compact.join(' / ')}")
        listeners = @stream_listeners.dup
        listeners.each do |listener|
          begin
            listener.call(provider, profile)
          rescue StandardError => e
            report_internal_error(e)
          end
        end
        self
      end

      def streams
        backend.streams
      rescue StandardError => e
        report_internal_error(e)
        []
      end

      def on_stream_change(&block)
        @stream_listeners << block if block
        block
      end

      def add_cleanup(&block)
        @cleanups << block if block
        block
      end

      # Ask every loaded view to schedule its own refresh.  Views use
      # app.request with distinct keys, so this never starts duplicate work.
      def refresh_all
        return false if @closed
        @last_refresh_at = monotonic
        @views.each do |key, view|
          next unless view.respond_to?(:refresh!)
          begin
            view.refresh!
          rescue StandardError => e
            warn "InnTRACE GUI: #{key} refresh failed: #{safe_error(e)}"
            notify("#{key.to_s.capitalize} refresh failed: #{safe_error(e, limit: 300)}", error: true)
          end
        end
        true
      end

      # Stop timers, notify views and run registered cleanups.  Idempotent and
      # bounded; it deliberately never sends a signal to a collector process.
      def shutdown
        first = @shutdown_mutex.synchronize do
          next false if @shutdown_started
          @shutdown_started = true
          true
        end
        return false unless first

        @closed = true
        @running = false
        @timer_generation += 1

        @views.each do |key, view|
          next unless view.respond_to?(:stop)
          begin
            Timeout.timeout(1.0) { view.stop }
          rescue Timeout::Error
            warn "InnTRACE GUI: #{key} stop exceeded 1s"
          rescue StandardError => e
            warn "InnTRACE GUI: #{key} stop failed: #{safe_error(e)}"
          end
        end

        deadline = monotonic + CLEANUP_BUDGET_SECONDS
        @cleanups.reverse_each do |cleanup|
          remaining = deadline - monotonic
          break if remaining <= 0
          begin
            Timeout.timeout(remaining) { cleanup.call }
          rescue Timeout::Error
            warn 'InnTRACE GUI: a cleanup callback exceeded the shutdown budget'
          rescue StandardError => e
            warn "InnTRACE GUI: cleanup failed: #{safe_error(e)}"
          end
        end
        @cleanups.clear
        true
      end

      def closed?
        @closed
      end

      def running?
        @running
      end

      # A single one-second tick lets Settings change the interval or toggle
      # auto-refresh at runtime without recreating timers.  The tick itself
      # does no work until the configured interval has elapsed.  On close the
      # generation changes and the next tick returns false, stopping it.
      def restart_refresh_timer
        @timer_generation += 1
        generation = @timer_generation
        return false if @closed

        @last_refresh_at = monotonic
        Glimmer::LibUI.timer(1) do
          if @closed || generation != @timer_generation
            false
          else
            if @state.auto_refresh &&
               monotonic - @last_refresh_at.to_f >= @state.refresh_seconds
              refresh_all
            end
            true
          end
        end
        true
      rescue StandardError => e
        warn "InnTRACE GUI: could not start the refresh timer: #{safe_error(e)}"
        false
      end

      private

      def create_menus
        # LibUI finalizes menus before the first window is created.  The menus
        # must therefore be built outside and before the window body.
        menu('File') do
          menu_item('Refresh') do
            on_clicked { refresh_all }
          end
          separator_menu_item
          menu_item('Open Database…') do
            on_clicked { choose_database }
          end
          menu_item('Open Configuration…') do
            on_clicked { choose_configuration }
          end
          separator_menu_item
          quit_menu_item
        end

        menu('View') do
          check_menu_item('Auto-refresh') do
            checked @state.auto_refresh
            on_clicked do |item|
              @state.auto_refresh = item.checked?
              restart_refresh_timer
              notify("Auto-refresh #{@state.auto_refresh ? 'enabled' : 'disabled'}")
            end
          end
          menu_item('Refresh Now') do
            on_clicked { refresh_all }
          end
        end

        menu('Help') do
          menu_item('Shortcuts') do
            on_clicked { show_shortcuts }
          end
          menu_item('About InnTRACE') do
            on_clicked { show_about }
          end
        end
      end

      def build_tab(key, title, constant, file)
        @tab_titles << title
        tab_item(title) do
          begin
            require_relative file
            klass = InnTRACE::GUI.const_get(constant, false)
            view = klass.new(self)
            @views[key] = view
            view.render
          rescue LoadError, NameError => e
            @view_errors[key] = e
            label("#{title} view is unavailable: #{safe_error(e, limit: 300)}") { stretchy false }
          rescue SyntaxError, StandardError => e
            @view_errors[key] = e
            warn "InnTRACE GUI: #{title} view failed: #{safe_error(e)}"
            label("#{title} view failed to load: #{safe_error(e, limit: 300)}") { stretchy false }
          end
        end
      end

      def choose_database
        path = open_file
        return if path.nil? || path.to_s.empty?
        @state.db_path = path
        backend.refresh_metadata
        notify("Database selected: #{@state.db_path}")
        refresh_all
      rescue StandardError => e
        notify("Could not use that database: #{safe_error(e, limit: 300)}", error: true)
      end

      def choose_configuration
        path = open_file
        return if path.nil? || path.to_s.empty?
        @state.config_path = path
        backend.refresh_metadata
        notify("Configuration selected: #{@state.config_path}")
        refresh_all
      rescue StandardError => e
        notify("Could not use that configuration: #{safe_error(e, limit: 300)}", error: true)
      end

      def show_shortcuts
        msg_box('InnTRACE shortcuts',
                "Ctrl-C in the terminal: quit\n" \
                "File > Refresh: refresh all tabs\n" \
                "File > Open Database: switch SQLite database\n" \
                "File > Open Configuration: switch survey JSON\n" \
                "View > Auto-refresh: enable or disable periodic refresh\n" \
                'Help > About InnTRACE: version and data semantics')
      rescue StandardError
        # A message box is optional; the menus still work without one.
      end

      def show_about
        msg_box('About InnTRACE',
                "InnTRACE native desktop client\n\n" \
                "Root: #{@root}\n" \
                "Database: #{@state.db_path}\n" \
                "Provider: #{@state.provider}\n\n" \
                'Reports call the existing read-only CLI and retain currency, ' \
                'provider and profile boundaries. A missing observation is not a '\
                'confirmed no-offer. Closing the GUI does not stop a collector.')
      rescue StandardError
        # Optional.
      end

      def update_status_label
        return unless @status_label
        @status_label.text = @state.status_message
        @status_label
      rescue StandardError
        nil
      end

      def report_internal_error(error)
        message = safe_error(error)
        @state.last_error = message
        @state.status_message = "Error: #{safe_error(error, limit: 200)}"
        update_status_label
        warn "InnTRACE GUI: #{message}"
      rescue StandardError
        nil
      end

      # Keep GUI logs and status text free of process credentials and giant
      # object inspect dumps.  Truncate before redacting so a hostile error
      # message cannot make redaction expensive.
      def safe_error(error, limit: 500)
        text = error.respond_to?(:message) ? error.message.to_s : error.to_s
        # Ruby/Glimmer error messages sometimes append a full object inspect.
        # Those objects can hold the environment, so retain only the useful
        # prefix and discard the inspected instance variables.
        if (object_start = text.index('#<'))
          text = "#{text[0, object_start]}[object details redacted]"
        end
        text = redact_text(text.byteslice(0, 4000).to_s)
        text = text.scrub('?') unless text.valid_encoding?
        text = text.byteslice(0, limit).to_s + '…' if text.bytesize > limit
        "#{error.class}: #{text}"
      rescue StandardError
        error.class.to_s
      end

      def redact_text(text)
        result = text.to_s
        ENV.each do |key, value|
          next unless key.to_s.match?(SENSITIVE_ENV_KEY)
          next unless value.is_a?(String) && value.bytesize >= 4
          result = result.gsub(value, '[REDACTED]')
        end
        result.gsub(/\b(?:sk|hf|aa)-[A-Za-z0-9_\-]{8,}/, '[REDACTED]')
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

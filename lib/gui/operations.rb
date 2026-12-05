# frozen_string_literal: true

require_relative 'collector'
require_relative 'service_control'

begin
  require 'glimmer-dsl-libui'
rescue LoadError, StandardError
  nil
end

module InnTRACE
  module GUI
    class OperationsView
      include Glimmer if defined?(Glimmer)

      LOCAL_REFRESH_SECONDS = 3
      COMPETITOR_REFRESH_SECONDS = 15
      RESUME_CONFIRM_SECONDS = 20
      RESUME_BUTTON_TEXT = 'Resume competitor access...'
      RESUME_CONFIRM_TEXT = 'Confirm competitor resume now'

      def initialize(app)
        @app = app
        @closed = false
        @collector_action_in_flight = false
        @service_in_flight = false
        @service_action_in_flight = false
        @competitor_in_flight = false
        @competitor_resume_in_flight = false
        @selected_service = nil
        @service_rows = []
        @service_available = false
        @competitor_paused_reason = nil
        @resume_armed = false
        @resume_armed_at = nil
        @timer = nil
        @timer_active = false
        @collector_error = nil
        @collector_reconfigure_note = nil
        @collector_state = collector_state_values
        @collector = build_collector

        begin
          @service_control = ServiceControl.new(root: @app.root, env: ENV)
        rescue StandardError => error
          @service_control = nil
          @service_error = "#{error.class}: #{error.message}"
        end
      end

      attr_reader :collector, :service_control

      def render
        @root_box = vertical_box {
          horizontal_box {
            stretchy false
            button('Refresh status') {
              on_clicked { refresh! }
            }
            @summary_label = label('Local operations and deployed services.') { stretchy true }
          }

          group('Local collector') {
            stretchy false
            vertical_box {
              @collector_status_label = label('Collector: checking...') { stretchy false }
              @collector_warning_label = label('') { stretchy false }

              horizontal_box {
                stretchy false
                @start_work_button = button('Start work') {
                  on_clicked { start_local('work') }
                }
                @ingest_spinbox = spinbox(1, 1_000_000) {
                  value 100
                  stretchy false
                }
                @start_ingest_button = button('Start bounded ingest') {
                  on_clicked { start_local_ingest }
                }
                @stop_button = button('Stop') {
                  on_clicked { stop_local }
                }
                @restart_button = button('Restart') {
                  on_clicked { restart_local }
                }
                @log_button = button('Refresh log') {
                  on_clicked { refresh_log }
                }
              }

              @collector_error_label = label('') { stretchy false }
              @log_text = multiline_entry {
                read_only true
                stretchy false
              }
            }
          }

          group('Deployed services') {
            stretchy false
            vertical_box {
              @service_status_label = label('Service manager: checking...') { stretchy false }
              @services_table = table {
                stretchy false
                selection_mode :zero_or_one
                text_column('Service')
                text_column('Enabled')
                text_column('Status')
                text_column('Detail')
                cell_rows []
                on_selection_changed do |_table, selection|
                  @selected_service = selection.is_a?(Integer) ? selection : nil
                  update_service_buttons(@service_available)
                end
              }

              horizontal_box {
                stretchy false
                @service_refresh_button = button('Refresh services') {
                  on_clicked { refresh_services }
                }
                @service_start_button = button('Start service') {
                  on_clicked { service_action('start') }
                }
                @service_stop_button = button('Stop service') {
                  on_clicked { service_action('stop') }
                }
                @service_restart_button = button('Restart service') {
                  on_clicked { service_action('restart') }
                }
              }
              @service_error_label = label('') { stretchy false }
            }
          }

          group('Lightpanda competitor browser') {
            stretchy false
            vertical_box {
              @competitor_status_label = label('Competitor status: not loaded') { stretchy false }
              @competitor_text = non_wrapping_multiline_entry {
                read_only true
                stretchy false
              }

              horizontal_box {
                stretchy false
                @competitor_refresh_button = button('Refresh competitor status') {
                  on_clicked { refresh_competitors }
                }
                @competitor_resume_button = button(RESUME_BUTTON_TEXT) {
                  on_clicked { confirm_competitor_resume }
                }
                @competitor_cancel_button = button('Cancel confirmation') {
                  on_clicked { cancel_competitor_resume }
                }
              }
              @competitor_error_label = label('') { stretchy false }
            }
          }
        }

        set_enabled(@service_start_button, false)
        set_enabled(@service_stop_button, false)
        set_enabled(@service_restart_button, false)
        set_enabled(@competitor_resume_button, false)
        set_enabled(@competitor_cancel_button, false)
        start_timer
        refresh_collector
        refresh_log
        schedule_initial_remote_refresh
        nil
      end

      def schedule_initial_remote_refresh
        if defined?(Glimmer::LibUI) && Glimmer::LibUI.respond_to?(:timer)
          Glimmer::LibUI.timer(0.2, repeat: false) do
            next false if @closed

            refresh_services
            refresh_competitors
            false
          end
        else
          refresh_services
          refresh_competitors
        end
      rescue StandardError
        nil
      end

      def refresh!
        refresh_collector
        refresh_services
        refresh_competitors
        nil
      end

      def stop
        @closed = true
        @timer_active = false
        @timer = nil
        reset_resume_confirmation if @resume_armed
        @collector&.close
        nil
      end

      # Rebuilds the local supervisor after File > Open Database / Open
      # Configuration or a Settings change updates app.state. The previous
      # collector process is never signalled; only its in-process monitor is
      # closed.
      def reconfigure!
        desired = collector_state_values
        return false if desired == @collector_state

        previous = @collector
        previous_status = begin
          previous&.status
        rescue StandardError
          nil
        end
        previous_db = previous&.db_path

        previous&.close
        @collector_state = desired
        @collector = build_collector
        if previous_status && previous_status[:running]
          @collector_reconfigure_note =
            "A collector for the previous database is still running " \
            "(PID #{previous_status[:pid]}, #{previous_db}) and was not stopped. " \
            'Manage it from the GUI or CLI for that database.'
        else
          @collector_reconfigure_note = nil
        end
        true
      rescue StandardError => error
        @collector = nil
        @collector_error = "Could not reconfigure the collector supervisor: #{error.class}: #{error.message}"
        true
      end

      private

      def start_timer
        return unless defined?(Glimmer::LibUI) && Glimmer::LibUI.respond_to?(:timer)

        @timer_active = true
        @timer = Glimmer::LibUI.timer(LOCAL_REFRESH_SECONDS) do
          next false unless @timer_active && !@closed

          refresh_collector
          refresh_log
          true
        end
      rescue StandardError
        @timer_active = false
        @timer = nil
      end

      def refresh_collector
        reconfigure!
        return unless @collector

        status = @collector.status
        apply_collector_status(status)
      rescue StandardError => error
        set_label(@collector_error_label, "Collector status failed: #{error.class}: #{error.message}")
      end

      def build_collector
        @collector_error = nil
        Collector.new(
          root: @app.root,
          db_path: state_value(:db_path),
          config_path: state_value(:config_path),
          provider: state_value(:provider) || 'demo',
          state_dir: state_dir,
          log_dir: log_dir,
          env: ENV,
          env_overrides: state_env_overrides,
          on_change: ->(status) { post_collector_update(status) }
        )
      rescue StandardError => error
        @collector_error = "#{error.class}: #{error.message}"
        nil
      end

      def collector_state_values
        {
          db_path: state_value(:db_path).to_s,
          config_path: state_value(:config_path)&.to_s,
          provider: (state_value(:provider) || 'demo').to_s
        }
      rescue StandardError
        { db_path: '', config_path: nil, provider: 'demo' }
      end

      def refresh_log
        return unless @collector

        @log_text.text = @collector.log_tail(200) if @log_text
      rescue StandardError
        nil
      end

      def post_collector_update(status)
        @app.post do
          next if @closed

          apply_collector_status(status)
          refresh_log
        end
      rescue StandardError
        nil
      end

      def apply_collector_status(status)
        return unless status.is_a?(Hash)

        state = status[:state]
        pid = status[:pid] || status[:registered_pid]
        set_label(@collector_status_label,
                  "Collector: #{state} (lock #{status[:lock_held] ? 'held' : 'free'})  " \
                  "PID: #{pid || '-'}  command: #{status[:command] || '-'}  " \
                  "verification: #{status[:verified] ? 'verified' : 'not verified'}  " \
                  "registry: #{status[:registry_present] ? 'present' : 'absent'}  " \
                  "db: #{status[:db_path]}")
        set_label(@collector_error_label, status[:error].to_s)
        update_collector_controls(status)
        warning = [@collector_reconfigure_note, collector_warning(status)].compact.reject(&:empty?).join(' ')
        set_label(@collector_warning_label, warning)
        @log_text.text = @collector.log_tail(200) if @log_text && @collector
      rescue StandardError => error
        set_label(@collector_error_label, "Could not render collector status: #{error.class}: #{error.message}")
      end

      def collector_warning(status)
        return @collector_error if @collector_error
        unless database_available?
          return 'Database is missing. Create or migrate the database before starting a collector.'
        end
        unless config_available?
          return 'Survey configuration is missing or unreadable. Fix the configuration before starting.'
        end
        return 'A coordinator lock is held. Do not bypass or delete the .lock file.' if status[:lock_held] && !status[:running]
        if status[:unverified] || status[:state] == :unverified
          return 'The registered collector could not be verified; controls are disabled to guard against PID reuse.'
        end

        ''
      end

      def update_collector_controls(status)
        running = status[:running] == true
        unverified = status[:unverified] == true || status[:state] == :unverified
        lock_held = status[:lock_held] == true
        base_ok = database_available? && config_available? && @collector
        start_ok = base_ok && !running && !unverified && !lock_held && !@collector_action_in_flight

        set_enabled(@start_work_button, start_ok)
        set_enabled(@start_ingest_button, start_ok)
        set_enabled(@ingest_spinbox, start_ok)
        set_enabled(@stop_button, running && !@collector_action_in_flight)
        set_enabled(@restart_button, base_ok && !unverified && !lock_held && !@collector_action_in_flight)
        set_enabled(@log_button, !@collector.nil?)
      end

      def start_local_ingest
        count = @ingest_spinbox&.value
        start_local('ingest', count)
      end

      def start_local(command, count = nil)
        return if @collector_action_in_flight || @closed
        return unless @collector

        @collector_action_in_flight = true
        update_collector_controls(@collector.status)
        run_background(error_handler: method(:collector_background_error)) do
          result = if command == 'ingest'
                     @collector.start_ingest(count)
                   else
                     @collector.start_work
                   end
          finish_collector_action(result)
        end
      end

      def stop_local
        return if @collector_action_in_flight || @closed
        return unless @collector

        @collector_action_in_flight = true
        update_collector_controls(@collector.status)
        run_background(error_handler: method(:collector_background_error)) do
          finish_collector_action(@collector.stop)
        end
      end

      def restart_local
        return if @collector_action_in_flight || @closed
        return unless @collector

        @collector_action_in_flight = true
        update_collector_controls(@collector.status)
        run_background(error_handler: method(:collector_background_error)) do
          finish_collector_action(@collector.restart)
        end
      end

      def finish_collector_action(result)
        @app.post do
          @collector_action_in_flight = false
          next if @closed

          apply_collector_status(result.status)
          refresh_log
          unless result.ok?
            @app.notify(result.error, error: true) if @app.respond_to?(:notify)
            set_label(@collector_error_label, result.error.to_s)
          end
        end
      end

      def run_background(error_handler: nil)
        Thread.new do
          yield
        rescue StandardError => error
          @app.post do
            next if @closed

            error_handler&.call(error)
            if @app.respond_to?(:notify)
              @app.notify("Operation failed: #{error.class}: #{error.message}", error: true)
            end
          end
        end
      end

      def collector_background_error(_error)
        @collector_action_in_flight = false
        if @collector
          apply_collector_status(@collector.status)
        end
      rescue StandardError
        nil
      end

      def refresh_services
        return if @service_in_flight || @closed
        unless @service_control
          set_label(@service_status_label, "Service manager unavailable: #{@service_error || 'helper not loaded'}")
          return
        end

        @service_in_flight = true
        set_enabled(@service_refresh_button, false)
        run_background(error_handler: method(:service_background_error)) do
          data = @service_control.status
          @app.post do
            @service_in_flight = false
            next if @closed

            apply_service_status(data)
          end
        end
      end

      def service_background_error(_error)
        @service_in_flight = false
        @service_action_in_flight = false
        set_enabled(@service_refresh_button, true)
        set_label(@service_error_label, 'Service helper failed.')
      rescue StandardError
        nil
      end

      def apply_service_status(data)
        services = Array(data['services'])
        rows = services.map do |service|
          [service['name'].to_s,
           service['enabled'] ? 'yes' : 'no',
           service['running'] ? 'running' : 'stopped',
           service_detail(service)]
        end
        if services.any? { |service| service['action'] } && !@service_rows.empty?
          rows.each do |row|
            index = @service_rows.index { |existing| existing[0] == row[0] }
            index ? @service_rows[index] = row : @service_rows << row
          end
        else
          @service_rows = rows
        end
        @services_table.cell_rows = @service_rows if @services_table
        @service_available = data['available'] == true
        if @service_available
          set_label(@service_status_label, "Service manager: #{data['init'] || 'deployed'} (read-only status)")
        else
          set_label(@service_status_label, "Service manager unavailable: #{data['reason'] || data['error']}")
        end
        set_label(@service_error_label, data['error'].to_s)
        set_enabled(@service_refresh_button, true)
        update_service_buttons(@service_available)
      rescue StandardError => error
        @service_in_flight = false
        set_label(@service_error_label, "Could not render service status: #{error.class}: #{error.message}")
      end

      def service_detail(service)
        return service['error'].to_s if service['error'] && !service['error'].to_s.empty?
        return 'timed out' if service['timed_out']
        return "exit #{service['exit_status']}" unless service['exit_status'].nil?

        'no status'
      end

      def service_action(verb)
        return if @service_action_in_flight || @closed
        unless @service_control
          set_label(@service_error_label, 'Service manager is unavailable on this host.')
          return
        end
        row = @selected_service && @service_rows[@selected_service]
        unless row && row[1] == 'yes'
          set_label(@service_error_label, 'Select an enabled deployed service first.')
          return
        end

        service = row[0]
        @service_action_in_flight = true
        update_service_buttons(true)
        run_background(error_handler: method(:service_background_error)) do
          data = @service_control.action(service, verb, allow_write: true)
          @app.post do
            @service_action_in_flight = false
            next if @closed

            apply_service_status(data)
            if !data['ok'] && @app.respond_to?(:notify)
              @app.notify(data['error'] || 'Service action failed.', error: true)
            end
          end
        end
      end

      def update_service_buttons(available)
        enabled = available && !@service_action_in_flight && @selected_service && @service_rows[@selected_service]&.at(1) == 'yes'
        set_enabled(@service_start_button, enabled)
        set_enabled(@service_stop_button, enabled)
        set_enabled(@service_restart_button, enabled)
      end

      def refresh_competitors
        return if @competitor_in_flight || @closed

        reset_resume_confirmation if @resume_armed
        unless database_available?
          set_label(@competitor_status_label, 'Competitor status unavailable: database is missing.')
          set_label(@competitor_error_label, 'Create or migrate the database before reading competitor status.')
          set_enabled(@competitor_resume_button, false)
          return
        end

        if @app.respond_to?(:request)
          @competitor_in_flight = true
          accepted = @app.request(:operations_competitors_status, 'competitors-status') do |result|
            @competitor_in_flight = false
            next if @closed

            apply_competitor_result(result)
          end
          @competitor_in_flight = false unless accepted
        else
          run_competitor_status_direct
        end
      end

      def run_competitor_status_direct
        return unless @app.respond_to?(:backend)

        @competitor_in_flight = true
        run_background(error_handler: method(:competitor_background_error)) do
          result = @app.backend.run('competitors-status')
          @app.post do
            @competitor_in_flight = false
            next if @closed

            apply_competitor_result(result)
          end
        end
      end

      def competitor_background_error(_error)
        @competitor_in_flight = false
        @competitor_resume_in_flight = false
        set_label(@competitor_error_label, 'Competitor status request failed.')
      rescue StandardError
        nil
      end

      def apply_competitor_result(result)
        unless result.ok?
          set_label(@competitor_status_label, 'Competitor status unavailable.')
          set_label(@competitor_error_label, result.error.to_s)
          set_enabled(@competitor_resume_button, false)
          return
        end

        data = result.data || {}
        control = data['control'] || {}
        targets = Array(data['targets'])
        attempts = Array(data['recent_attempts'])
        stale = targets.count { |row| row['stale'] }
        paused = control['paused']
        @competitor_paused_reason = paused
        set_label(@competitor_status_label,
                  "Competitor status: #{targets.size} targets, #{stale} stale, " \
                  "control #{paused ? "paused (#{paused})" : 'active'}")
        @competitor_text.text = competitor_summary(control, targets, attempts) if @competitor_text
        set_label(@competitor_error_label, '')
        set_enabled(@competitor_resume_button, !!paused && !@competitor_resume_in_flight)
      rescue StandardError => error
        set_label(@competitor_error_label, "Could not render competitor status: #{error.class}: #{error.message}")
      end

      def competitor_summary(control, targets, attempts)
        lines = []
        lines << "Mode: #{control['mode'] || 'unknown'}"
        lines << "Paused: #{control['paused'] || 'no'}"
        lines << "Last attempt: #{control['last_attempt_at'] || '-'}"
        lines << ''
        lines << 'Targets:'
        targets.first(12).each do |target|
          freshness = target['stale'] ? 'stale' : (target['fetched_at'] ? "fetched #{target['fetched_at']}" : 'never fetched')
          lines << "  #{target['property_id']} #{target['active'] ? 'active' : 'inactive'} #{freshness}"
        end
        lines << "  ... #{targets.size - 12} more" if targets.size > 12
        lines << ''
        lines << 'Recent attempts:'
        attempts.first(8).each do |attempt|
          lines << "  #{attempt['property_id']} #{attempt['outcome']} #{attempt['finished_at'] || 'open'}"
        end
        lines.join("\n")
      rescue StandardError
        'Competitor status data could not be formatted.'
      end

      def resume_warning
        cause = @competitor_paused_reason.to_s
        cause_text = cause.empty? ? '' : "\nPersisted pause reason: #{cause}"
        'Resuming competitor access clears the persisted pause and allows live browser ' \
          'collection again within the configured daily cap and request spacing. ' \
          'Only continue after resolving the cause of the pause and confirming that your ' \
          'agreement authorizes competitive collection and historical retention.' + cause_text
      end

      def confirm_competitor_resume
        return if @competitor_resume_in_flight || @closed

        if @resume_armed
          elapsed = monotonic - @resume_armed_at.to_f
          if elapsed <= RESUME_CONFIRM_SECONDS
            reset_resume_confirmation
            set_label(@competitor_error_label, '')
            perform_competitor_resume
          else
            reset_resume_confirmation
            set_label(@competitor_error_label,
                      "Competitor resume confirmation expired after #{RESUME_CONFIRM_SECONDS}s. Click the resume button again.")
            @app.notify('Competitor resume confirmation expired; no action was taken.', error: true) if @app.respond_to?(:notify)
          end
          return
        end

        @resume_armed = true
        @resume_armed_at = monotonic
        set_label(@competitor_status_label,
                  "Competitor resume is armed for #{RESUME_CONFIRM_SECONDS}s: click again to confirm.")
        set_label(@competitor_error_label, resume_warning)
        @competitor_resume_button.text = RESUME_CONFIRM_TEXT if @competitor_resume_button
        set_enabled(@competitor_cancel_button, true)
      end

      def cancel_competitor_resume
        return unless @resume_armed

        reset_resume_confirmation
        set_label(@competitor_error_label, 'Competitor resume cancelled; no action was taken.')
      end

      def reset_resume_confirmation
        @resume_armed = false
        @resume_armed_at = nil
        @competitor_resume_button.text = RESUME_BUTTON_TEXT if @competitor_resume_button
        set_enabled(@competitor_cancel_button, false)
      end

      def perform_competitor_resume
        return if @competitor_resume_in_flight || @closed

        unless @app.respond_to?(:request)
          set_label(@competitor_error_label, 'Backend request interface is unavailable; competitor resume was not performed.')
          return
        end

        @competitor_resume_in_flight = true
        accepted = @app.request(:operations_competitors_resume, 'competitors-resume', allow_write: true) do |result|
          @competitor_resume_in_flight = false
          next if @closed

          if result.ok?
            @app.notify('Competitor access pause was cleared by explicit confirmation.') if @app.respond_to?(:notify)
            refresh_competitors
          else
            set_label(@competitor_error_label, result.error.to_s)
            @app.notify(result.error, error: true) if @app.respond_to?(:notify)
          end
        end
        unless accepted
          @competitor_resume_in_flight = false
          set_label(@competitor_error_label, 'A competitor operation is already in flight.')
        end
      end

      def database_available?
        if @app.state.respond_to?(:db_exists?)
          @app.state.db_exists?
        elsif @app.state.respond_to?(:db_path)
          File.file?(@app.state.db_path.to_s)
        else
          false
        end
      rescue StandardError
        false
      end

      def config_available?
        path = state_value(:config_path)
        return true if path.nil? || path.to_s.empty?

        File.file?(path.to_s) && File.readable?(path.to_s)
      rescue StandardError
        false
      end

      def state_value(name)
        return nil unless @app.respond_to?(:state) && @app.state
        return nil unless @app.state.respond_to?(name)

        @app.state.public_send(name)
      rescue StandardError
        nil
      end

      def state_env_overrides
        if @app.state.respond_to?(:env_overrides)
          value = @app.state.env_overrides
          return value if value.is_a?(Hash)
        end
        {}
      rescue StandardError
        {}
      end

      def state_dir
        %i[gui_state_dir state_dir data_dir].each do |name|
          next unless @app.state.respond_to?(name)

          value = @app.state.public_send(name)
          return value if value && !value.to_s.empty?
        end
        if @app.state.respond_to?(:paths)
          paths = @app.state.paths
          return paths.state_dir if paths.respond_to?(:state_dir)
        end
        nil
      rescue StandardError
        nil
      end

      def log_dir
        %i[gui_log_dir log_dir].each do |name|
          next unless @app.state.respond_to?(name)

          value = @app.state.public_send(name)
          return value if value && !value.to_s.empty?
        end
        if @app.state.respond_to?(:paths)
          paths = @app.state.paths
          return paths.log_dir if paths.respond_to?(:log_dir)
        end
        nil
      rescue StandardError
        nil
      end

      def set_label(widget, text)
        widget.text = text.to_s if widget
      rescue StandardError
        nil
      end

      def set_enabled(widget, enabled)
        widget.enabled = !!enabled if widget
      rescue StandardError
        nil
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

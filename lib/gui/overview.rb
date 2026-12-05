# Glimmer DSL for LibUI Overview dashboard.
#
# The view only creates widgets; all data shaping and formatting lives in
# overview_components.rb so it can be tested without a display.
require 'glimmer-dsl-libui'
require_relative 'overview_components'

module InnTRACE
  module GUI
    class OverviewView
      include Glimmer

      def initialize(app)
        @app = app
        @data = {}
        @errors = {}
        @last_updated = nil
        @banner = []
        @stopped = false
        @timer_started = false
        @timer_generation = 0
        @cleanup_registered = false
      end

      def render
        @stopped = false
        build_view
        register_cleanup
        refresh!
        start_timer
        nil
      end

      # Ask the shared application to refresh each report. app.request() owns the
      # per-key in-flight flag, so a timer tick can never overlap a manual refresh.
      def refresh!
        return if @stopped

        unless database_exists?
          @data = {}
          @errors = {}
          @banner = []
          update_display
          return
        end

        @banner = safe_banner
        request(:status, :overview_status, 'status')
        request(:capacity, :overview_capacity, 'capacity')
        request(:attempts, :overview_attempts, 'attempts', '50')
        request(:audit, :overview_audit, 'audit')
      end

      # Stops the periodic callback. Glimmer::LibUI.timer cannot be cancelled
      # directly, so the generation token makes the old callback return false.
      def stop
        @stopped = true
        @timer_started = false
        @timer_generation += 1
      end

      private

      def build_view
        vertical_box do
          horizontal_box do
            stretchy false
            @refresh_button = button('Refresh') do
              stretchy false
              on_clicked { refresh! }
            end
            @status_label = label('Loading overview...') do
              stretchy true
            end
          end

          horizontal_box do
            stretchy false
            @updated_label = label('Last updated: never') do
              stretchy true
            end
          end

          @guidance_label = label('') do
            stretchy false
          end

          horizontal_box do
            stretchy false
            @planned_label = label('Planned jobs: -') { stretchy false }
            @observed_label = label('Observed itineraries: -') { stretchy false }
            @coverage_metric_label = label('Coverage: -') { stretchy false }
            @stale_label = label('Stale observations: -') { stretchy false }
          end

          horizontal_box do
            stretchy false
            @queued_label = label('Queue depth: -') { stretchy false }
            @leased_label = label('Leased jobs: -') { stretchy false }
            @failed_label = label('Failed jobs: -') { stretchy false }
          end

          horizontal_box do
            stretchy false
            @run_label = label('Last run: -') { stretchy true }
          end

          tab do
            tab_item('Summary') do
              vertical_box do
                @last_observed_label = label('Last observation: never') do
                  stretchy false
                end

                group('Provider quotas, circuit and throughput') do
                  @provider_table = table do
                    text_column('Provider')
                    text_column('Daily quota')
                    text_column('Monthly quota')
                    text_column('Circuit')
                    text_column('In-flight')
                    text_column('Last 24h attempts')
                    cell_rows []
                  end
                end

                group('Capacity estimates') do
                  vertical_box do
                    @capacity_table = table do
                      text_column('Provider')
                      text_column('Target/day')
                      text_column('Sustainable/day')
                      text_column('Shortfall/day')
                      text_column('Initial requests')
                      text_column('Initial days')
                      text_column('Refresh multiplier')
                      cell_rows []
                    end
                    @worker_capacity_label = label('Worker pool: not loaded') do
                      stretchy false
                    end
                  end
                end
              end
            end

            tab_item('Coverage') do
              vertical_box do
                label(OverviewData::NON_ADDITIVE_WARNING) do
                  stretchy false
                end
                horizontal_box do
                  stretchy false
                  @coverage_progress = progress_bar do
                    stretchy true
                  end
                  @coverage_progress_label = label('Coverage: -') do
                    stretchy false
                  end
                end
                label('Within each dimension the planned/observed counts describe the same jobs. ' \
                      'A missing observation is not a confirmed unavailability.') do
                  stretchy false
                end
                @coverage_table = table do
                  text_column('Dimension')
                  text_column('Stream')
                  text_column('Bucket')
                  text_column('Planned')
                  text_column('Observed')
                  text_column('Coverage')
                  text_column('Stale')
                  text_column('Failed')
                  text_column('Queued')
                  text_column('Leased')
                  cell_rows []
                end
              end
            end

            tab_item('Workers') do
              vertical_box do
                @worker_summary_label = label('Worker slots: not loaded') do
                  stretchy false
                end
                label('Exactly eight slots are shown. Missing rows are explicit; a recent heartbeat ' \
                      "means fresh while an age over #{OverviewData::HEARTBEAT_STALE_SECONDS}s means stale.") do
                  stretchy false
                end
                @workers_table = table do
                  text_column('Slot')
                  text_column('State')
                  text_column('Marker')
                  text_column('Worker ID')
                  text_column('PID')
                  text_column('Heartbeat (UTC)')
                  text_column('Age')
                  text_column('Freshness')
                  text_column('Restarts')
                  cell_rows []
                end
              end
            end

            tab_item('Diagnostics') do
              vertical_box do
                group('Recent attempts') do
                  vertical_box do
                    @attempts_summary_label = label('Attempts: not loaded') do
                      stretchy false
                    end
                    @attempts_table = table do
                      text_column('Reserved (UTC)')
                      text_column('Provider')
                      text_column('Profile')
                      text_column('Kind')
                      text_column('Result')
                      text_column('Failure')
                      text_column('HTTP')
                      text_column('Itineraries')
                      text_column('Observations')
                      text_column('Duration')
                      text_column('Worker')
                      cell_rows []
                    end
                  end
                end
                group('Audit') do
                  vertical_box do
                    @audit_label = label('Audit: not loaded') do
                      stretchy false
                    end
                    @audit_table = table do
                      text_column('Severity')
                      text_column('Issue')
                      cell_rows []
                    end
                  end
                end
              end
            end
          end
        end
      end

      def register_cleanup
        return if @cleanup_registered
        return unless @app.respond_to?(:add_cleanup)

        @cleanup_registered = true
        @app.add_cleanup { stop }
      end

      def start_timer
        return if @timer_started && !@stopped
        # The shared Application owns a global refresh timer that calls
        # refresh_all, which invokes this view's refresh!. Avoid a second tick
        # while still supporting small hosts that only expose refresh!.
        return if @app.respond_to?(:refresh_all)

        @timer_started = true
        @timer_generation += 1
        generation = @timer_generation
        Glimmer::LibUI.timer(refresh_interval) do
          if @stopped || generation != @timer_generation
            @timer_started = false if generation == @timer_generation
            false
          else
            refresh! if auto_refresh?
            true
          end
        end
      rescue StandardError
        @timer_started = false
      end

      def request(kind, key, command, *args)
        return unless @app.respond_to?(:request)

        @app.request(key, command, *args) do |result|
          handle_result(kind, result)
        end
      rescue StandardError => e
        @errors[kind] = "#{e.class}: #{e.message}"
        update_display
      end

      def handle_result(kind, result)
        return if @stopped

        ok = result.respond_to?(:ok?) && result.ok?
        if ok
          @data[kind] = result.respond_to?(:data) ? result.data : nil
          @errors.delete(kind)
          @last_updated = Time.now.utc if kind == :status
        else
          error = if result.respond_to?(:error)
                    result.error
                  else
                    'request failed'
                  end
          @errors[kind] = error.nil? || error.to_s.empty? ? 'request failed' : error.to_s
        end
        update_display
      end

      def update_display
        return unless @status_label

        status = @data[:status].is_a?(Hash) ? @data[:status] : nil
        summary = OverviewData.coverage_summary(status)
        run = OverviewData.run_summary(status)
        slots = OverviewData.worker_slots(status, now: Time.now.to_i)
        capacity_summary = OverviewData.capacity_summary(capacity_data)

        set_label(@planned_label, "Planned jobs: #{OverviewData.format_count(summary[:planned])}")
        set_label(@observed_label, "Observed itineraries: #{OverviewData.format_count(summary[:observed])}")
        set_label(@coverage_metric_label,
                  "Coverage: #{OverviewData.format_percent(summary[:observed], summary[:planned])}")
        set_label(@stale_label, "Stale observations: #{OverviewData.format_count(summary[:stale])}")
        set_label(@queued_label, "Queue depth: #{OverviewData.format_count(summary[:queued])}")
        set_label(@leased_label, "Leased jobs: #{OverviewData.format_count(summary[:leased])}")
        set_label(@failed_label, "Failed jobs: #{OverviewData.format_count(summary[:failed])}")
        set_label(@run_label, "Last run: #{run[:text]}")
        set_label(@last_observed_label,
                  "Last observation: #{OverviewData.format_utc(summary[:last_observed_at], fallback: 'never')}")

        provider_rows = OverviewData.provider_table_rows(status, now: Time.now.to_i)
        table_rows(@provider_table, provider_rows)
        table_rows(@capacity_table, OverviewData.capacity_table_rows(capacity_data))
        set_label(@worker_capacity_label, OverviewData.worker_capacity_text(capacity_summary))

        if @coverage_progress
          @coverage_progress.value = OverviewData.coverage_progress(status)
        end
        set_label(@coverage_progress_label,
                  "Coverage: #{OverviewData.format_percent(summary[:observed], summary[:planned])} " \
                  "(#{OverviewData.format_count(summary[:observed])} / " \
                  "#{OverviewData.format_count(summary[:planned])} planned)")
        table_rows(@coverage_table, OverviewData.coverage_table_rows(status))

        fresh = slots.count { |slot| slot[:freshness] == 'fresh' }
        stale = slots.count { |slot| slot[:freshness] == 'stale' }
        stopped = slots.count { |slot| slot[:freshness] == 'stopped' }
        missing = slots.count { |slot| !slot[:present] }
        set_label(@worker_summary_label,
                  "Worker slots: #{OverviewData::WORKER_SLOTS.size} shown; #{fresh} fresh, #{stale} stale, " \
                  "#{stopped} stopped, #{missing} missing")
        table_rows(@workers_table, OverviewData.worker_table_rows(status, now: Time.now.to_i))

        attempts = OverviewData.attempt_rows(@data[:attempts])
        set_label(@attempts_summary_label, "Attempts: #{OverviewData.format_count(attempts.size)} shown")
        table_rows(@attempts_table, OverviewData.attempt_table_rows(@data[:attempts]))

        audit = OverviewData.audit_summary(@data[:audit])
        schema = audit[:schema_version].nil? ? 'unknown' : audit[:schema_version].to_s
        set_label(@audit_label,
                  "Audit: #{audit[:status]}; schema #{schema} (expected #{audit[:expected_schema_version]})")
        table_rows(@audit_table, OverviewData.audit_issue_rows(@data[:audit]))

        update_guidance(status)
        update_status_line
      end

      def capacity_data
        capacity = @data[:capacity]
        if capacity.is_a?(Hash) && !capacity.empty?
          capacity
        elsif @data[:status].is_a?(Hash)
          status = @data[:status]
          {
            'providers' => status['capacity'],
            'worker_pool' => status['worker_capacity']
          }
        else
          capacity
        end
      end

      def update_guidance(status)
        messages = OverviewData.guidance(
          db_exists: database_exists?,
          status_data: status,
          audit_data: @data[:audit],
          status_error: error_text(:status)
        )
        %i[capacity attempts audit].each do |kind|
          next if kind == :audit && !@data[:audit].is_a?(Hash)

          error = error_text(kind)
          next if error.nil?

          messages << "#{kind.to_s.capitalize} request failed: #{error}"
        end
        if database_exists?
          Array(@banner).each do |line|
            text = line.to_s
            messages << text unless text.empty? || messages.include?(text)
          end
        end
        set_label(@guidance_label, messages.uniq.join("\n"))
      end

      def update_status_line
        if database_exists?
          if @last_updated
            set_label(@status_label, 'Overview loaded.')
            set_label(@updated_label,
                      "Last updated: #{@last_updated.strftime('%Y-%m-%d %H:%M:%S UTC')}")
          else
            set_label(@status_label, 'Loading overview...')
          end
        else
          set_label(@status_label, 'Database not found - see guidance below.')
          set_label(@updated_label, 'Last updated: never')
        end
      end

      def table_rows(table, rows)
        table.cell_rows = rows if table && table.respond_to?(:cell_rows=)
      end

      def set_label(label, text)
        label.text = text if label && label.respond_to?(:text=)
      end

      def error_text(kind)
        value = @errors[kind]
        return nil if value.nil?

        value.to_s
      end

      def database_exists?
        return true unless @app.respond_to?(:state)
        return true unless @app.state.respond_to?(:db_exists?)

        @app.state.db_exists? == true
      rescue StandardError
        false
      end

      def safe_banner
        return [] unless @app.respond_to?(:state)
        return [] unless @app.state.respond_to?(:banner)

        Array(@app.state.banner).map(&:to_s).reject(&:empty?)
      rescue StandardError
        []
      end

      def refresh_interval
        seconds = if @app.respond_to?(:state) && @app.state.respond_to?(:refresh_seconds)
                    @app.state.refresh_seconds.to_i
                  else
                    30
                  end
        [[seconds, 5].max, 3600].min
      rescue StandardError
        30
      end

      def auto_refresh?
        return true unless @app.respond_to?(:state)
        return true unless @app.state.respond_to?(:auto_refresh)

        @app.state.auto_refresh != false
      rescue StandardError
        true
      end
    end
  end
end

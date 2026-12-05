# frozen_string_literal: true

# Historical observations for one itinerary.
#
# `history` groups consecutive equal checks, `changes` lists the initial and
# changed observations, and `observations` is the raw append-only check log.
# The view keeps whole-stay totals distinct from one-night prices, preserves
# currency/tax and cache provenance, and draws individual price and change
# charts with the custom LibUI area renderer in charts.rb.

require 'date'
require 'json'
require 'time'

require 'glimmer-dsl-libui'

require_relative 'charts'
require_relative 'report_export'

module InnTRACE
  module GUI
    class HistoryView
      include Glimmer

      HISTORY_KEY = :history_history
      CHANGES_KEY = :history_changes
      OBSERVATIONS_KEY = :history_observations
      ALL_PROVIDERS = 'All providers'
      ALL_PROFILES = 'All profiles'

      HISTORY_HEADERS = [
        'Provider', 'Profile', 'Listing', 'Availability', 'Amount', 'Currency',
        'Tax', 'Checks', 'First seen (UTC)', 'Last confirmed (UTC)', 'Cache', 'State'
      ].freeze
      CHANGES_HEADERS = [
        'Observed (UTC)', 'Prior', 'Total', 'Change', 'Currency', 'Tax',
        'Availability', 'Cache', 'Provenance', 'State'
      ].freeze
      OBSERVATIONS_HEADERS = [
        'Observed (UTC)', 'Upstream (UTC)', 'Availability', 'Amount', 'Currency',
        'Tax', 'Cache', 'Provenance', 'Source', 'State'
      ].freeze

      def self.history_arguments(*args)
        ReportRequest.history_arguments(*args)
      end

      def self.changes_arguments(*args)
        ReportRequest.changes_arguments(*args)
      end

      def self.observations_arguments(*args)
        ReportRequest.observations_arguments(*args)
      end

      def initialize(app)
        @app = app
        today = Time.now.utc.to_date
        @arrival_text = today.iso8601
        @guests = 2
        @nights = 1
        @available_properties = []
        @selected_provider = safe_state(:report_provider)
        @selected_profile = safe_state(:report_profile)
        @stopped = false
        @last_nights = @nights
        @history_status_text = 'No history query has run yet.'
        @changes_status_text = 'No changes query has run yet.'
        @observations_status_text = 'No observations query has run yet.'
      end

      def render
        register_app_hooks
        @available_properties = load_property_keys
        banners = safe_banner

        vertical_box {
          label('Historical observations') { stretchy false }
          unless banners.empty?
            label("Environment: #{banners.join(' | ')}") { stretchy false }
          end
          if db_missing?
            label('Database not found. Reports will show a failed request until it is created.') { stretchy false }
          end

          horizontal_box {
            stretchy false
            label('Property') { stretchy false }
            @property_combo = editable_combobox {
              stretchy false
              items @available_properties
              text @available_properties.first.to_s
            }
            label('Arrival') { stretchy false }
            @arrival_entry = entry { text @arrival_text; stretchy false }
            label('Adults') { stretchy false }
            @guests_spin = spinbox(1, 50) { value @guests; stretchy false }
            label('Nights') { stretchy false }
            @nights_spin = spinbox(1, 90) { value @nights; stretchy false }
          }

          horizontal_box {
            stretchy false
            label('Provider') { stretchy false }
            @provider_combo = combobox {
              stretchy false
              items [ALL_PROVIDERS]
              selected ALL_PROVIDERS
              on_selected do
                @selected_provider = selected_provider
                @selected_profile = nil
                @selected_currency = nil
                refresh_profile_items(preserve: nil)
              end
            }
            label('Profile') { stretchy false }
            @profile_combo = combobox {
              stretchy false
              items [ALL_PROFILES]
              selected ALL_PROFILES
              on_selected do
                @selected_profile = selected_profile
                @selected_currency = nil
              end
            }
            button('Reload choices') {
              stretchy false
              on_clicked { reload_choices }
            }
          }

          horizontal_box {
            stretchy false
            button('Load all reports') {
              stretchy false
              on_clicked { load_all }
            }
            button('History') {
              stretchy false
              on_clicked { run_history }
            }
            button('Changes') {
              stretchy false
              on_clicked { run_changes }
            }
            button('Observations') {
              stretchy false
              on_clicked { run_observations }
            }
            @dvi_checkbox = checkbox('Compile .dvi with TeX82') { stretchy false; checked false }
          }

          horizontal_box {
            stretchy false
            button('Export history CSV') {
              stretchy false
              on_clicked { export_csv(:history) }
            }
            button('Export changes CSV') {
              stretchy false
              on_clicked { export_csv(:changes) }
            }
            button('Export observations CSV') {
              stretchy false
              on_clicked { export_csv(:observations) }
            }
            button('Export history TeX') {
              stretchy false
              on_clicked { export_tex(:history) }
            }
            button('Export observations TeX') {
              stretchy false
              on_clicked { export_tex(:observations) }
            }
          }

          @property_hint = label('') { stretchy false }
          label(
            'A multi-night amount is the whole-stay total. A one-night amount is a nightly price. ' \
            'A missing check is not a confirmed no-offer.'
          ) { stretchy false }

          tab {
            tab_item('History groups') {
              vertical_box {
                @history_status = label(@history_status_text) { stretchy false }
                @history_table = table {
                  HISTORY_HEADERS.each { |header| text_column(header) }
                  sortable true
                  cell_rows []
                }
              }
            }
            tab_item('Changes') {
              vertical_box {
                @changes_status = label(@changes_status_text) { stretchy false }
                @changes_table = table {
                  CHANGES_HEADERS.each { |header| text_column(header) }
                  sortable true
                  cell_rows []
                }
              }
            }
            tab_item('Observations') {
              vertical_box {
                @observations_status = label(@observations_status_text) { stretchy false }
                @observations_table = table {
                  OBSERVATIONS_HEADERS.each { |header| text_column(header) }
                  sortable true
                  cell_rows []
                }
              }
            }
            tab_item('Charts') {
              vertical_box {
                label('Individual price history') { stretchy false }
                @price_chart = Charts::LineChart.new(nil, height: 190)
                @price_chart.render
                label('Recorded price changes') { stretchy false }
                @change_chart = Charts::LineChart.new(nil, height: 190)
                @change_chart.render
              }
            }
          }
        }

        populate_selectors
        update_property_hint
        nil
      end

      def refresh!
        @available_properties = load_property_keys
        populate_selectors
        update_property_hint
        @price_chart&.redraw!
        @change_chart&.redraw!
      end

      def stop
        @stopped = true
        @price_chart&.stop
        @change_chart&.stop
      end

      private

      def register_app_hooks
        @app.add_cleanup { stop } if @app.respond_to?(:add_cleanup)
        return unless @app.respond_to?(:on_stream_change)

        @app.on_stream_change do |*_args|
          if @app.respond_to?(:post)
            @app.post { populate_selectors }
          else
            populate_selectors
          end
        end
      end

      def safe_state(attribute)
        @app.state.public_send(attribute) if @app.respond_to?(:state) && @app.state.respond_to?(attribute)
      rescue StandardError
        nil
      end

      def safe_banner
        return [] unless @app.respond_to?(:state) && @app.state.respond_to?(:banner)

        Array(@app.state.banner).map(&:to_s).reject(&:empty?)
      rescue StandardError
        []
      end

      def db_missing?
        @app.respond_to?(:state) && @app.state.respond_to?(:db_exists?) && !@app.state.db_exists?
      rescue StandardError
        false
      end

      def safe_streams
        @app.respond_to?(:streams) ? Array(@app.streams) : []
      rescue StandardError
        []
      end

      def load_property_keys
        return [] unless @app.respond_to?(:backend) && @app.backend.respond_to?(:property_keys)

        Array(@app.backend.property_keys).map(&:to_s).reject(&:empty?).uniq
      rescue StandardError => error
        @property_hint&.text = "Could not load property keys: #{error.message}"
        []
      end

      def populate_selectors
        rows = safe_streams
        providers = ReportRequest.provider_options(rows)
        providers |= [@selected_provider].compact
        providers |= [safe_state(:report_provider)].compact

        if @provider_combo
          current = selected_provider
          @provider_combo.items = [ALL_PROVIDERS] + providers
          @provider_combo.selected = current && providers.include?(current) ? current : ALL_PROVIDERS
        end
        refresh_profile_items(preserve: @selected_profile)

        if @property_combo
          current = @property_combo.text.to_s
          @property_combo.items = @available_properties unless @available_properties.empty?
          if current.empty? && !@available_properties.empty?
            @property_combo.text = @available_properties.first
          end
        end
      end

      def refresh_profile_items(preserve: nil)
        return unless @profile_combo

        provider = selected_provider
        profiles = ReportRequest.profile_options(safe_streams, provider)
        profiles |= [preserve].compact
        profiles |= [safe_state(:report_profile)].compact
        @profile_combo.items = [ALL_PROFILES] + profiles
        @profile_combo.selected = preserve && profiles.include?(preserve) ? preserve : ALL_PROFILES
      end

      def selected_provider
        value = @provider_combo&.selected_item
        value.nil? || value == ALL_PROVIDERS || value.empty? ? nil : value
      end

      def selected_profile
        value = @profile_combo&.selected_item
        value.nil? || value == ALL_PROFILES || value.empty? ? nil : value
      end

      def apply_stream_filters
        provider = selected_provider
        profile = selected_profile
        @selected_provider = provider
        @selected_profile = profile
        @selected_currency = nil
        if @app.respond_to?(:select_stream)
          @app.select_stream(provider, profile)
        elsif @app.respond_to?(:state)
          @app.state.report_provider = provider
          @app.state.report_profile = profile
        end
      rescue StandardError => error
        alert("Could not apply the provider/profile filter: #{error.message}", error: true)
      end

      def update_property_hint
        return unless @property_hint

        if @available_properties.empty?
          @property_hint.text = 'No property keys found; type a property key in the selector.'
        else
          text = "Available properties: #{@available_properties.join(', ')}"
          text = "#{text[0, 236]}…" if text.length > 240
          @property_hint.text = text
        end
      end

      def reload_choices
        if @app.respond_to?(:backend) && @app.backend.respond_to?(:refresh_metadata)
          Thread.new do
            begin
              @app.backend.refresh_metadata
              @app.post do
                next if @stopped

                @available_properties = load_property_keys
                populate_selectors
                update_property_hint
                alert('Stream and property choices refreshed.')
              end
            rescue StandardError => error
              @app.post do
                alert("Could not refresh choices: #{error.message}", error: true) unless @stopped
              end
            end
          end
        else
          refresh!
          alert('Reloaded the choices currently provided by the application.')
        end
      end

      # ----------------------------------------------------------------
      # Requests
      # ----------------------------------------------------------------

      def load_all
        args = validated_arguments
        return unless args

        apply_stream_filters
        start_history(args)
        start_changes(args)
        start_observations(args)
      end

      def run_history
        args = validated_arguments
        return unless args

        apply_stream_filters
        start_history(args)
      end

      def run_changes
        args = validated_arguments
        return unless args

        apply_stream_filters
        start_changes(args)
      end

      def run_observations
        args = validated_arguments
        return unless args

        apply_stream_filters
        start_observations(args)
      end

      def validated_arguments
        @last_nights = @nights_spin.value
        ReportRequest.history_arguments(
          @property_combo.text,
          @arrival_entry.text,
          @guests_spin.value,
          @nights_spin.value
        )
      rescue ArgumentError => error
        alert(error.message, error: true)
        nil
      end

      def start_history(args)
        set_history_status('History running...')
        started = @app.request(HISTORY_KEY, 'history', *args, timeout: 30) do |result|
          handle_result(:history, result)
        end
        set_history_status('A history request is already running.') unless started
      end

      def start_changes(args)
        set_changes_status('Changes running...')
        started = @app.request(CHANGES_KEY, 'changes', *args, timeout: 30) do |result|
          handle_result(:changes, result)
        end
        set_changes_status('A changes request is already running.') unless started
      end

      def start_observations(args)
        set_observations_status('Observations running...')
        started = @app.request(OBSERVATIONS_KEY, 'observations', *args, timeout: 30) do |result|
          handle_result(:observations, result)
        end
        set_observations_status('An observations request is already running.') unless started
      end

      def handle_result(kind, result)
        return if @stopped

        unless result.respond_to?(:ok?) && result.ok?
          detail = result.respond_to?(:error) ? result.error : nil
          detail = 'the request did not complete' if detail.nil? || detail.to_s.empty?
          message = "Request failed: #{detail}"
          set_kind_status(kind, message)
          alert(message, error: true)
          return
        end

        data = result.data
        unless data.is_a?(Array)
          message = 'Request failed: the report did not return a JSON array'
          set_kind_status(kind, message)
          alert(message, error: true)
          return
        end

        rows = data.select { |row| row.is_a?(Hash) }
        case kind
        when :history then apply_history_rows(rows)
        when :changes then apply_changes_rows(rows)
        when :observations then apply_observation_rows(rows)
        end
      rescue StandardError => error
        message = "Request failed while rendering the result: #{error.message}"
        set_kind_status(kind, message)
        alert(message, error: true)
      end

      def apply_history_rows(rows)
        currency = report_currency(rows)
        @history_table.cell_rows = rows.map { |row| history_cell_row(row, currency) }
        @price_chart.data = Charts.history_chart(rows, currency: currency)
        set_history_status(history_summary(rows, currency))
      end

      def apply_changes_rows(rows)
        currency = report_currency(rows)
        @changes_table.cell_rows = rows.map { |row| changes_cell_row(row, currency) }
        @change_chart.data = Charts.changes_chart(rows, currency: currency)
        set_changes_status(changes_summary(rows))
      end

      def apply_observation_rows(rows)
        currency = report_currency(rows)
        @observations_table.cell_rows = rows.map { |row| observations_cell_row(row, currency) }
        @price_chart.data = Charts.observations_chart(
          rows, nights: @last_nights, currency: currency
        )
        set_observations_status(observations_summary(rows))
      end

      def report_currency(rows)
        currencies = rows.filter_map { |row| ReportRequest.row_value(row, 'currency') }
                          .map { |value| value.to_s.upcase }
                          .reject(&:empty?).uniq
        return currencies.first if currencies.length == 1
        return 'MIXED' if currencies.length > 1

        @selected_currency ||= ReportRequest.currency_for(
          safe_streams, selected_provider, selected_profile
        )
        @selected_currency || 'EUR'
      end

      def history_cell_row(row, currency)
        row_currency = (ReportRequest.row_value(row, 'currency') || currency).to_s.upcase
        availability = availability_label(ReportRequest.row_value(row, 'availability') ||
                                          ReportRequest.row_value(row, 'state'))
        amount = first_minor(row, %w[amount_minor total_eur])
        [
          cell(ReportRequest.row_value(row, 'provider')),
          cell(ReportRequest.row_value(row, 'profile_id')),
          cell(ReportRequest.row_value(row, 'listing')),
          availability,
          Charts.format_money(amount, row_currency),
          row_currency,
          cell(ReportRequest.row_value(row, 'tax') || 'not reported'),
          cell(ReportRequest.row_value(row, 'checks')),
          cell(ReportRequest.row_value(row, 'first_seen_utc') || '—'),
          cell(ReportRequest.row_value(row, 'last_confirmed_utc') || '—'),
          cell(ReportRequest.row_value(row, 'last_cache_state') || 'not reported'),
          history_state(row)
        ]
      end

      def changes_cell_row(row, currency)
        row_currency = (ReportRequest.row_value(row, 'currency') || currency).to_s.upcase
        prior = first_minor(row, %w[prior_amount prior_cents])
        total = first_minor(row, %w[amount_minor total_cents])
        change = first_minor(row, %w[change_minor change_cents])
        [
          observed_label(row),
          Charts.format_money(prior, row_currency),
          Charts.format_money(total, row_currency),
          Charts.format_money(change, row_currency),
          row_currency,
          cell(ReportRequest.row_value(row, 'tax') || 'not reported'),
          availability_label(ReportRequest.row_value(row, 'availability')),
          cell(ReportRequest.row_value(row, 'cache_state') || 'not reported'),
          cell(ReportRequest.row_value(row, 'provenance') || 'not reported'),
          change_state(row)
        ]
      end

      def observations_cell_row(row, currency)
        row_currency = (ReportRequest.row_value(row, 'currency') || currency).to_s.upcase
        availability = ReportRequest.row_value(row, 'availability')
        amount = first_minor(row, %w[amount_minor total_cents])
        [
          observed_label(row),
          upstream_label(row),
          availability_label(availability),
          Charts.format_money(amount, row_currency),
          row_currency,
          cell(ReportRequest.row_value(row, 'tax') || 'not reported'),
          cell(ReportRequest.row_value(row, 'cache_state') || 'not reported'),
          cell(ReportRequest.row_value(row, 'provenance') || 'not reported'),
          source_label(row),
          observation_state(row, availability, amount)
        ]
      end

      def first_minor(row, keys)
        keys.each do |key|
          value = ReportRequest.row_value(row, key)
          next if value.nil? || value.to_s.strip.empty?

          return key.end_with?('_eur') ? (value.to_f * 100).round : value.to_i
        end
        nil
      end

      def availability_label(value)
        case value.to_s
        when 'priced', 'available'
          'Priced'
        when 'no_offer', 'unavailable'
          'Confirmed no offer'
        when 'unsupported'
          'Unsupported'
        when ''
          'not reported'
        else
          value.to_s
        end
      end

      def observed_label(row)
        formatted = ReportRequest.row_value(row, 'observed_utc')
        return formatted.to_s unless formatted.nil? || formatted.to_s.empty?

        timestamp(ReportRequest.row_value(row, 'observed_at'))
      end

      def upstream_label(row)
        formatted = ReportRequest.row_value(row, 'upstream_utc')
        return formatted.to_s unless formatted.nil? || formatted.to_s.empty?

        timestamp(ReportRequest.row_value(row, 'upstream_at'))
      end

      def timestamp(value)
        return '—' if value.nil? || value.to_s.strip.empty?
        return value.to_s unless value.to_s.match?(/\A-?\d+\z/)

        Time.at(value.to_i).utc.strftime('%Y-%m-%d %H:%M:%S')
      rescue StandardError
        value.to_s
      end

      def source_label(row)
        upstream = ReportRequest.row_value(row, 'upstream_at')
        cache = ReportRequest.row_value(row, 'cache_state').to_s
        return 'Cached sample' if cache == 'cached'
        return 'Upstream source time' if upstream

        'Observed at collection time'
      end

      def history_state(row)
        availability = ReportRequest.row_value(row, 'availability').to_s
        return 'Confirmed unavailable' if %w[no_offer unavailable].include?(availability)

        cache = ReportRequest.row_value(row, 'last_cache_state').to_s
        return 'Cached quote' if cache == 'cached'
        return 'Stale confirmation' if stale_time?(ReportRequest.row_value(row, 'last_confirmed_utc'))

        'Grouped price'
      end

      def change_state(row)
        availability = ReportRequest.row_value(row, 'availability').to_s
        return 'Confirmed unavailable' if %w[no_offer unavailable].include?(availability)

        cache = ReportRequest.row_value(row, 'cache_state').to_s
        return 'Cached quote' if cache == 'cached'
        return 'Stale source timestamp' if stale_time?(observed_label(row))

        'Recorded change'
      end

      def observation_state(row, availability, amount)
        return 'Confirmed unavailable' if %w[no_offer unavailable].include?(availability.to_s)
        return 'Missing amount' if availability.to_s == 'available' && amount.nil?

        cache = ReportRequest.row_value(row, 'cache_state').to_s
        return 'Cached sample' if cache == 'cached'
        return 'Fresh sample' if cache == 'fresh'
        return 'Stale source timestamp' if stale_time?(observed_label(row))

        'Recorded observation'
      end

      def stale_time?(value)
        return false if value.nil? || value.to_s.strip.empty?

        time = Time.strptime("#{value} UTC", '%Y-%m-%d %H:%M:%S %Z').utc
        Time.now.utc - time > 48 * 60 * 60
      rescue StandardError
        false
      end

      def history_summary(rows, currency)
        return 'No grouped history. This is missing data, not a confirmed no-offer.' if rows.empty?

        mixed = currency == 'MIXED' ? ' Multiple currencies are present; select one stream.' : ''
        "#{rows.length} grouped period(s).#{mixed} First and last times are check times, not continuous proof." \
          "#{stream_warning(rows)}"
      end

      def changes_summary(rows)
        return 'No changes returned. This may mean no stored checks or only an initial observation.' if rows.empty?

        "#{rows.length} initial/changed observation(s). A null change is the initial observation or a missing prior price." \
          "#{stream_warning(rows)}"
      end

      def observations_summary(rows)
        return 'No observations. This is missing data, not a confirmed no-offer.' if rows.empty?

        unavailable = rows.count { |row| %w[unavailable no_offer].include?(ReportRequest.row_value(row, 'availability').to_s) }
        "#{rows.length} observation(s); #{unavailable} confirmed no-offer check(s).#{stream_warning(rows)}"
      end

      def stream_warning(rows)
        pairs = rows.filter_map do |row|
          provider = ReportRequest.row_value(row, 'provider')
          profile = ReportRequest.row_value(row, 'profile_id') || ReportRequest.row_value(row, 'profile')
          next if provider.nil? && profile.nil?

          [provider.to_s, profile.to_s]
        end.uniq
        return '' unless pairs.length > 1

        ' Multiple provider/profile streams are present; charting is disabled until one stream is selected.'
      end

      def set_kind_status(kind, text)
        case kind
        when :history then set_history_status(text)
        when :changes then set_changes_status(text)
        when :observations then set_observations_status(text)
        end
      end

      def set_history_status(text)
        @history_status_text = text
        @history_status.text = text if @history_status
      end

      def set_changes_status(text)
        @changes_status_text = text
        @changes_status.text = text if @changes_status
      end

      def set_observations_status(text)
        @observations_status_text = text
        @observations_status.text = text if @observations_status
      end

      def cell(value)
        value.nil? ? '—' : value.to_s
      end

      def alert(message, error: false)
        @app.notify(message, error: error) if @app.respond_to?(:notify)
      end

      # ----------------------------------------------------------------
      # Export
      # ----------------------------------------------------------------

      def export_csv(kind)
        table, headers = export_target(kind)
        rows = table ? Array(table.cell_rows) : []
        if rows.empty?
          alert('There are no displayed rows to export.')
          return
        end

        path = choose_save_path
        if path.nil? || path.empty?
          alert('Export canceled.')
          return
        end
        path = with_extension(path, '.csv')
        ReportExport.write_csv(path, headers, rows)
        alert("Wrote #{rows.length} rows to #{path}")
      rescue StandardError => error
        alert("CSV export failed: #{error.message}", error: true)
      end

      def export_tex(kind)
        table, headers = export_target(kind)
        rows = table ? Array(table.cell_rows) : []
        if rows.empty?
          alert('There are no displayed rows to export.')
          return
        end

        path = choose_save_path
        if path.nil? || path.empty?
          alert('Export canceled.')
          return
        end
        path = with_extension(path, '.tex')
        title = kind == :history ? 'History groups' : kind == :changes ? 'Price changes' : 'Observations'
        source = ReportExport.tex_source_from_rows("History: #{title}", headers, rows)
        compile = @dvi_checkbox && @dvi_checkbox.checked?
        result = ReportExport.export_tex(
          path, source, compile_dvi: compile, root: @app.respond_to?(:root) ? @app.root : nil
        )
        if result[:dvi]
          alert("Wrote #{result[:tex]} and #{result[:dvi]}")
        else
          alert("Wrote #{result[:tex]}")
        end
      rescue ReportExport::TeXError => error
        alert(error.message, error: true)
      rescue StandardError => error
        alert("TeX export failed: #{error.message}", error: true)
      end

      def export_target(kind)
        case kind
        when :history
          [@history_table, HISTORY_HEADERS]
        when :changes
          [@changes_table, CHANGES_HEADERS]
        else
          [@observations_table, OBSERVATIONS_HEADERS]
        end
      end

      def choose_save_path
        save_file
      rescue StandardError
        nil
      end

      def with_extension(path, extension)
        File.extname(path).empty? ? "#{path}#{extension}" : path
      end
    end
  end
end

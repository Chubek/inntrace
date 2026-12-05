# frozen_string_literal: true

# Rate analysis: whole-stay percentiles (`query`) and one-night totals
# (`nightly`).
#
# The view only builds argument arrays and hands them to app.request, which
# runs the existing CLI through Backend.  It never opens SQLite, formats a
# shell command, divides a whole-stay total into nightly prices, or mixes
# provider/profile streams or currencies.

require 'date'
require 'json'
require 'time'

require 'glimmer-dsl-libui'

require_relative 'charts'
require_relative 'report_export'

module InnTRACE
  module GUI
    class RatesView
      include Glimmer

      QUERY_KEY = :rates_query
      NIGHTLY_KEY = :rates_nightly
      ALL_PROVIDERS = 'All providers'
      ALL_PROFILES = 'All profiles'

      # Compact table shapes.  Travel scope moves to a single label above the
      # query table; sample/availability collapse into Quotes; currency/tax
      # collapse into one cell.  The surrounding legends retain the full
      # semantics and never invent a missing tax or cache value.
      QUERY_HEADERS = [
        'Arrival', 'P40', 'P50', 'Selected', 'Quotes', 'Cur/Tax',
        'Oldest UTC', 'State'
      ].freeze
      NIGHTLY_HEADERS = [
        'Property', 'Arrival', 'Nightly', 'Cur', 'Tax', 'Observed', 'Cache', 'State'
      ].freeze

      # Pure class-level helpers used by tests and by the widgets below.
      def self.query_arguments(*args)
        ReportRequest.query_arguments(*args)
      end

      def self.nightly_arguments(*args)
        ReportRequest.nightly_arguments(*args)
      end

      def self.properties(value)
        ReportRequest.properties(value)
      end

      def self.date_range(from, through)
        ReportRequest.date_range(from, through)
      end

      def initialize(app)
        @app = app
        today = Time.now.utc.to_date
        @from_text = today.iso8601
        @through_text = (today + 13).iso8601
        @guests = 2
        @nights = 1
        @properties_text = ''
        @query_rows = []
        @nightly_rows = []
        @available_properties = []
        @stopped = false
        @selected_provider = safe_state(:report_provider)
        @selected_profile = safe_state(:report_profile)
        @query_scope_text = 'Scope: not run'
        @query_status_text = 'No query yet.'
        @nightly_status_text = 'No nightly run yet.'
      end

      def render
        register_app_hooks
        @available_properties = load_property_keys
        @properties_text = @available_properties.join(', ') if @properties_text.empty?
        banners = safe_banner

        vertical_box {
          label('Rate analysis') { stretchy false }
          unless banners.empty?
            label("Environment: #{banners.join(' | ')}") { stretchy false }
          end
          if db_missing?
            label('Database not found. Reports will show a failed request until it is created.') { stretchy false }
          end

          horizontal_box {
            stretchy false
            label('Arrival from') { stretchy false }
            @from_entry = entry { text @from_text; stretchy false }
            label('through') { stretchy false }
            @through_entry = entry { text @through_text; stretchy false }
            label('Adults') { stretchy false }
            @guests_spin = spinbox(1, 50) { value @guests; stretchy false }
            label('Nights') { stretchy false }
            @nights_spin = spinbox(1, 90) { value @nights; stretchy false }
          }

          horizontal_box {
            stretchy false
            label('Properties') { stretchy false }
            @properties_entry = entry { text @properties_text }
            button('Use all') {
              stretchy false
              on_clicked do
                @properties_entry.text = @available_properties.join(', ')
              end
            }
            @property_hint = label('') { stretchy false }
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
            button('Run query') {
              stretchy false
              on_clicked { run_query }
            }
            button('Run nightly') {
              stretchy false
              on_clicked { run_nightly }
            }
            @dvi_checkbox = checkbox('Compile DVI') { stretchy false; checked false }
          }

          horizontal_box {
            stretchy false
            button('CSV query') {
              stretchy false
              on_clicked { export_csv(:query) }
            }
            button('CSV nightly') {
              stretchy false
              on_clicked { export_csv(:nightly) }
            }
            button('TeX query') {
              stretchy false
              on_clicked { export_tex(:query) }
            }
            button('TeX nightly') {
              stretchy false
              on_clicked { export_tex(:nightly) }
            }
          }

          @query_status = label(@query_status_text) { stretchy false }
          @nightly_status = label(@nightly_status_text) { stretchy false }
          label('States: no quotes = missing data, not no-offer; no-offer = confirmed unavailable.') {
            stretchy false
          }
          label('stale = old source; cached = cached quote; Cur/Tax n/a = not reported by the report.') {
            stretchy false
          }
          label('Missing rows are not no-offers. Whole-stay totals are never divided into nightly prices.') {
            stretchy false
          }

          tab {
            tab_item('Whole-stay percentiles') {
              vertical_box {
                @query_scope = label(@query_scope_text) { stretchy false }
                @query_chart = Charts::LineChart.new(nil, height: 180)
                @query_chart.render
                @query_table = table {
                  QUERY_HEADERS.each { |header| text_column(header) }
                  sortable true
                  cell_rows []
                }
              }
            }
            tab_item('Nightly prices') {
              vertical_box {
                @nightly_chart = Charts::LineChart.new(nil, height: 180)
                @nightly_chart.render
                @nightly_table = table {
                  NIGHTLY_HEADERS.each { |header| text_column(header) }
                  sortable true
                  cell_rows []
                }
              }
            }
          }
        }

        populate_selectors
        update_property_hint
        nil
      end

      # Refresh only picker choices and chart canvases.  It intentionally does
      # not start a report on its own.
      def refresh!
        @available_properties = load_property_keys
        populate_selectors
        update_property_hint
        @query_chart&.redraw!
        @nightly_chart&.redraw!
      end

      def stop
        @stopped = true
        @query_chart&.stop
        @nightly_chart&.stop
      end

      private

      def register_app_hooks
        if @app.respond_to?(:add_cleanup)
          @app.add_cleanup { stop }
        end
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
          chosen = current && providers.include?(current) ? current : ALL_PROVIDERS
          @provider_combo.selected = chosen
        end
        refresh_profile_items(preserve: @selected_profile)
      end

      def refresh_profile_items(preserve: nil)
        return unless @profile_combo

        provider = selected_provider
        profiles = ReportRequest.profile_options(safe_streams, provider)
        profiles |= [preserve].compact
        profiles |= [safe_state(:report_profile)].compact
        @profile_combo.items = [ALL_PROFILES] + profiles
        chosen = preserve && profiles.include?(preserve) ? preserve : ALL_PROFILES
        @profile_combo.selected = chosen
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
          @property_hint.text = 'No keys; enter comma-separated keys.'
        else
          @property_hint.text = "#{@available_properties.length} keys available"
        end
      end

      def update_query_scope
        return unless @query_scope

        if @last_query_properties.nil? || @last_query_properties.empty?
          @query_scope.text = 'Scope: not run'
          return
        end
        count = @last_query_properties.length
        scope = if count <= 2
                  @last_query_properties.join(', ')
                else
                  "#{count} properties"
                end
        @query_scope.text = "Scope: #{scope}, #{@last_query_guests} adults, #{@last_query_nights} nights"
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

      def run_query
        return if @stopped

        args = begin
          ReportRequest.query_arguments(
            @from_entry.text, @through_entry.text, @guests_spin.value,
            @nights_spin.value, @properties_entry.text
          )
        rescue ArgumentError => error
          alert(error.message, error: true)
          return
        end

        @last_query_properties = args.drop(4)
        @last_query_guests = args[2]
        @last_query_nights = args[3]
        update_query_scope
        apply_stream_filters
        set_query_status('Query running...')
        started = @app.request(QUERY_KEY, 'query', *args, timeout: 45) do |result|
          handle_result(:query, result)
        end
        set_query_status('A whole-stay query is already running.') unless started
      end

      def run_nightly
        return if @stopped

        args = begin
          ReportRequest.nightly_arguments(
            @from_entry.text, @through_entry.text, @guests_spin.value,
            @properties_entry.text
          )
        rescue ArgumentError => error
          alert(error.message, error: true)
          return
        end

        apply_stream_filters
        set_nightly_status('Nightly running...')
        started = @app.request(NIGHTLY_KEY, 'nightly', *args, timeout: 45) do |result|
          handle_result(:nightly, result)
        end
        set_nightly_status('A nightly query is already running.') unless started
      end

      def handle_result(kind, result)
        return if @stopped

        unless result.respond_to?(:ok?) && result.ok?
          detail = result.respond_to?(:error) ? result.error : nil
          detail = 'the request did not complete' if detail.nil? || detail.to_s.empty?
          message = "Request failed: #{detail}"
          kind == :query ? set_query_status(message) : set_nightly_status(message)
          alert(message, error: true)
          return
        end

        data = result.data
        unless data.is_a?(Array)
          message = 'Request failed: the report did not return a JSON array'
          kind == :query ? set_query_status(message) : set_nightly_status(message)
          alert(message, error: true)
          return
        end

        rows = data.select { |row| row.is_a?(Hash) }
        kind == :query ? apply_query_rows(rows) : apply_nightly_rows(rows)
      rescue StandardError => error
        message = "Request failed while rendering the result: #{error.message}"
        kind == :query ? set_query_status(message) : set_nightly_status(message)
        alert(message, error: true)
      end

      def apply_query_rows(rows)
        @query_rows = rows
        currency = report_currency(rows)
        @query_cells = rows.map { |row| query_cell_row(row, currency) }
        @query_table.cell_rows = @query_cells
        @query_chart.data = Charts.query_chart(rows, currency: currency)
        update_query_scope
        set_query_status(query_summary(rows, currency))
      end

      def apply_nightly_rows(rows)
        @nightly_rows = rows
        currency = report_currency(rows)
        @nightly_cells = rows.map { |row| nightly_cell_row(row, currency) }
        @nightly_table.cell_rows = @nightly_cells
        @nightly_chart.data = Charts.nightly_chart(rows, currency: currency)
        set_nightly_status(nightly_summary(rows))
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

      def query_cell_row(row, currency)
        row_currency = (ReportRequest.row_value(row, 'currency') || currency).to_s.upcase
        p40 = ReportRequest.row_value(row, 'p40_eur')
        p50 = ReportRequest.row_value(row, 'p50_eur')
        selected = ReportRequest.row_value(row, 'selected_eur')
        available = ReportRequest.row_value(row, 'available_properties')
        [
          cell(ReportRequest.row_value(row, 'arrival')),
          Charts.format_money(minor(p40), row_currency),
          Charts.format_money(minor(p50), row_currency),
          Charts.format_money(minor(selected), row_currency),
          cell(available),
          currency_tax_label(row_currency, row),
          cell(ReportRequest.row_value(row, 'oldest_quote_utc') || '—'),
          query_row_state(row)
        ]
      end

      def nightly_cell_row(row, currency)
        row_currency = (ReportRequest.row_value(row, 'currency') || currency).to_s.upcase
        total = ReportRequest.row_value(row, 'total_cents')
        total = total.to_i unless total.nil?
        [
          cell(ReportRequest.row_value(row, 'property_id')),
          cell(ReportRequest.row_value(row, 'arrival')),
          Charts.format_money(total, row_currency),
          row_currency,
          cell(ReportRequest.row_value(row, 'tax') || 'n/a'),
          cell(ReportRequest.row_value(row, 'observed_utc') || '—'),
          cell(ReportRequest.row_value(row, 'cache_state') || 'n/a'),
          nightly_row_state(row)
        ]
      end

      def currency_tax_label(row_currency, row)
        tax = ReportRequest.row_value(row, 'tax')
        tax = 'n/a' if tax.nil? || tax.to_s.strip.empty?
        "#{row_currency}/#{tax}"
      end

      def query_row_state(row)
        count = ReportRequest.row_value(row, 'available_properties').to_i
        cache = ReportRequest.row_value(row, 'cache_state').to_s
        return 'no-offer' if ReportRequest.row_value(row, 'availability').to_s == 'unavailable'
        return 'no quotes' if count <= 0
        return 'cached' if cache == 'cached'
        return 'stale' if stale_time?(ReportRequest.row_value(row, 'oldest_quote_utc'))

        'priced'
      end

      def nightly_row_state(row)
        return 'no-offer' if ReportRequest.row_value(row, 'availability').to_s == 'unavailable'
        return 'stale' if stale_time?(ReportRequest.row_value(row, 'observed_utc'))

        'priced'
      end

      def stale_time?(value)
        return false if value.nil? || value.to_s.strip.empty?

        time = Time.strptime("#{value} UTC", '%Y-%m-%d %H:%M:%S %Z').utc
        Time.now.utc - time > 48 * 60 * 60
      rescue StandardError
        false
      end

      def query_summary(rows, currency)
        return 'No rows: no priced observations (not a no-offer).' if rows.empty?

        mixed = currency == 'MIXED' ? ' Mixed currencies; select one stream.' : ''
        "#{rows.length} arrival(s). Quotes = priced properties used for percentiles.#{mixed}"
      end

      def nightly_summary(rows)
        return 'No one-night prices: missing data, not a no-offer.' if rows.empty?

        "#{rows.length} nightly price(s); omitted properties have no priced observation (not a no-offer)."
      end

      def minor(value)
        return nil if value.nil? || value.to_s.strip.empty?

        (value.to_f * 100).round
      end

      def cell(value)
        value.nil? ? '—' : value.to_s
      end

      def set_query_status(text)
        @query_status_text = text
        @query_status.text = text if @query_status
      end

      def set_nightly_status(text)
        @nightly_status_text = text
        @nightly_status.text = text if @nightly_status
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
        title = kind == :query ? 'Rates: whole-stay percentiles' : 'Rates: nightly prices'
        source = ReportExport.tex_source_from_rows(title, headers, rows)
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
        if kind == :query
          [@query_table, QUERY_HEADERS]
        else
          [@nightly_table, NIGHTLY_HEADERS]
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

# frozen_string_literal: true

# Custom, dependency-free line charts for the InnTRACE desktop GUI.
#
# The data/scaling/formatting helpers in this file are plain Ruby and are
# exercised by test/gui_worker3_check.rb without a display.  When
# glimmer-dsl-libui is available, LineChart adds a reusable LibUI `area`
# control that paints vector paths, grid lines, rectangles, and text inside
# `on_draw`.  No image files, browser, or web view are used.
#
# Public pure API:
#   Charts.build_plot(series:, width:, height:, ...) -> Charts::Plot
#   Charts.nice_step / nice_bounds / tick_values
#   Charts.format_money / format_axis_value
#   Charts.rate_series / nightly_series / observation_series / change_series
#   Charts.query_chart / nightly_chart / observations_chart / changes_chart
#
# Public widget API (when Glimmer is installed):
#   chart = Charts::LineChart.new(data, height: 220)
#   chart.render             # call inside the view's active Glimmer container
#   chart.data = another_chart_data
#   chart.redraw!

begin
  require 'glimmer-dsl-libui'
  GLIMMER_AVAILABLE = true
rescue LoadError, StandardError
  # Headless installations and the pure test suite still load this file.
  GLIMMER_AVAILABLE = false
end

module InnTRACE
  module GUI
    module Charts
      # One plotted line.  points is an Array of [x, y] pairs; a nil y value
      # is a deliberate gap (missing observation or confirmed no-offer) and is
      # never converted to zero.
      Series = Struct.new(:name, :color, :points, :style, keyword_init: true)

      # Everything a LineChart needs.  x_labels are display strings aligned
      # with the x values (normally integer row indices).
      ChartData = Struct.new(
        :series, :x_labels, :currency, :title, :subtitle,
        :empty_message, :include_zero,
        keyword_init: true
      )

      DEFAULT_PADDING = { left: 66, right: 18, top: 38, bottom: 42 }.freeze
      SERIES_COLORS = [0x1D4ED8, 0x047857, 0xB45309, 0x7C3AED, 0xBE123C, 0x0F766E].freeze
      CURRENCY_SYMBOLS = {
        'EUR' => '€',
        'USD' => '$',
        'GBP' => '£',
        'JPY' => '¥',
        'CHF' => 'CHF ',
        'CAD' => 'CA$',
        'AUD' => 'A$'
      }.freeze

      module_function

      # True when the optional Glimmer/LibUI widget can be constructed in this
      # process.  Pure chart helpers work even when this is false.
      def glimmer_available?
        GLIMMER_AVAILABLE ? true : false
      end

      # Convenience factory for views that prefer a function-style API.
      def line_chart(data = nil, **options)
        LineChart.new(data, **options)
      end

      # ------------------------------------------------------------------
      # Scaling and ticks
      # ------------------------------------------------------------------

      # Choose a human-friendly 1/2/5 * 10^n step for approximately
      # `target` ticks across `span`.  Always positive, even for zero span.
      def nice_step(span, target = 5)
        span = span.to_f.abs
        return 1.0 if span <= 0.0

        target = [target.to_i, 1].max
        raw = span / target
        magnitude = 10.0**Math.log10(raw).floor
        residual = raw / magnitude
        multiple = if residual <= 1.0
                     1
                   elsif residual <= 2.0
                     2
                   elsif residual <= 5.0
                     5
                   else
                     10
                   end
        step = multiple * magnitude
        if step >= 1.0 && (step - step.round).abs < 1e-9
          step.round
        else
          step
        end
      end

      # Snap a data range outward to whole ticks.  Identical values are
      # expanded by at least one unit so no chart ever divides by zero.
      def nice_bounds(minimum, maximum, target = 5)
        low, high = [minimum.to_f, maximum.to_f].minmax
        if low == high
          delta = [low.abs * 0.1, 1.0].max
          low -= delta
          high += delta
        end
        step = nice_step(high - low, target)
        low_tick = (low / step).floor * step
        high_tick = (high / step).ceil * step
        high_tick = low_tick + step if high_tick <= low_tick
        [normalise_number(low_tick), normalise_number(high_tick), step]
      end

      def tick_values(minimum, maximum, count: 5, step: nil)
        low = minimum.to_f
        high = maximum.to_f
        step ||= nice_step(high - low, count)
        return [low, high] if step.to_f <= 0.0

        first = (low / step).ceil * step
        values = []
        value = first
        limit = count.to_i.abs * 8 + 16
        while value <= high + (step * 1e-9) && values.length < limit
          values << normalise_number(value)
          value += step
        end
        values = [normalise_number(low), normalise_number(high)] if values.empty?
        values
      end

      def normalise_number(value)
        rounded = value.round(9)
        if rounded >= 1.0 && (rounded - rounded.round).abs < 1e-9
          rounded.round
        else
          rounded
        end
      end

      # ------------------------------------------------------------------
      # Currency formatting
      # ------------------------------------------------------------------

      # Prices are integer minor units (18500 EUR -> €185.00).
      def format_money(minor, currency = 'EUR', placeholder: '—', decimals: 2)
        return placeholder if minor.nil?

        amount = minor.to_f / 100.0
        sign = amount.negative? ? '-' : ''
        absolute = amount.abs
        code = currency.to_s.upcase
        number = format("%.#{decimals}f", absolute)
        symbol = CURRENCY_SYMBOLS[code]
        if symbol
          "#{sign}#{symbol}#{number}"
        elsif code.empty?
          "#{sign}#{number}"
        else
          "#{sign}#{code} #{number}"
        end
      end

      # Compact value for a crowded y-axis; still uses the report currency.
      def format_axis_value(minor, currency = 'EUR')
        return '—' if minor.nil?

        amount = minor.to_f / 100.0
        sign = amount.negative? ? '-' : ''
        absolute = amount.abs
        code = currency.to_s.upcase
        prefix = CURRENCY_SYMBOLS[code] || (code.empty? ? '' : "#{code} ")
        number = if absolute >= 1_000_000
                   "#{(absolute / 1_000_000.0).round(1)}M"
                 elsif absolute >= 1_000
                   "#{(absolute / 1_000.0).round(1)}k"
                 elsif (absolute - absolute.round).abs < 1e-9
                   absolute.round.to_s
                 else
                   format('%.2f', absolute).sub(/0+\z/, '').sub(/\.\z/, '')
                 end
        "#{sign}#{prefix}#{number}"
      end

      # ------------------------------------------------------------------
      # Plot geometry
      # ------------------------------------------------------------------

      # Build a projected plot.  Raises nothing for empty input, a single
      # point, identical values, all-nil series, or null gaps.
      def build_plot(series:, width:, height:, padding: nil, x_labels: nil,
                     currency: 'EUR', include_zero: false,
                     target_y_ticks: 5, target_x_ticks: 7)
        width = [width.to_f, 40.0].max
        height = [height.to_f, 40.0].max
        pad = DEFAULT_PADDING.merge(padding || {})
        pad = pad.transform_values(&:to_f)
        # Keep the drawing rectangle positive even in a tiny embedded area.
        pad[:left] = [[pad[:left], width * 0.45].min, 8.0].max
        pad[:right] = [[pad[:right], width * 0.25].min, 4.0].max
        pad[:top] = [[pad[:top], height * 0.4].min, 4.0].max
        pad[:bottom] = [[pad[:bottom], height * 0.4].min, 4.0].max
        right = width - pad[:right]
        bottom = height - pad[:bottom]
        if right <= pad[:left] + 1
          pad[:left] = [width * 0.3, 4.0].max
          right = width - pad[:right]
        end
        if bottom <= pad[:top] + 1
          pad[:top] = [height * 0.25, 4.0].max
          bottom = height - pad[:bottom]
        end

        normalised = normalise_series(series)
        points = normalised.flat_map { |item| item.points }
        x_values = points.map { |point| point[0] }.compact.map(&:to_f)
        data_values = points.map { |point| point[1] }.compact.map(&:to_f)

        if data_values.empty? || x_values.empty?
          return Plot.new(
            series: normalised, width: width, height: height, padding: pad,
            x_min: 0, x_max: 0, y_min: 0, y_max: 1,
            x_ticks: [], y_ticks: [], x_labels: Array(x_labels),
            currency: currency, empty: true
          )
        end

        y_values = data_values.dup
        y_values << 0.0 if include_zero
        y_min, y_max, = nice_bounds(y_values.min, y_values.max, target_y_ticks)
        y_ticks = tick_values(y_min, y_max, count: target_y_ticks)
        x_min = x_values.min
        x_max = x_values.max
        x_ticks = x_tick_values(x_min, x_max, target_x_ticks)

        Plot.new(
          series: normalised, width: width, height: height, padding: pad,
          x_min: x_min, x_max: x_max, y_min: y_min, y_max: y_max,
          x_ticks: x_ticks, y_ticks: y_ticks, x_labels: Array(x_labels),
          currency: currency, empty: false
        )
      end

      def x_tick_values(x_min, x_max, target)
        return [x_min] if x_max.to_f == x_min.to_f

        count = [target.to_i, 2].max
        span = x_max.to_f - x_min.to_f
        values = (0...count).map do |index|
          (x_min.to_f + (span * index / (count - 1.0))).round
        end
        values.uniq
      end

      def normalise_series(series)
        case series
        when nil
          []
        when Series
          [series]
        when Hash
          series.each_with_index.map do |(name, spec), index|
            make_series(name, spec, index)
          end
        else
          Array(series).each_with_index.map do |spec, index|
            make_series(nil, spec, index)
          end
        end
      end

      def make_series(name, spec, index)
        case spec
        when Series
          spec
        when Hash
          Series.new(
            name: spec[:name] || spec['name'] || name || "Series #{index + 1}",
            color: spec[:color] || spec['color'] || SERIES_COLORS[index % SERIES_COLORS.length],
            points: Array(spec[:points] || spec['points'] || spec[:values] || spec['values']),
            style: spec[:style] || spec['style']
          )
        else
          Series.new(
            name: name || "Series #{index + 1}",
            color: SERIES_COLORS[index % SERIES_COLORS.length],
            points: Array(spec),
            style: nil
          )
        end
      end

      # Immutable view of a projected chart.
      class Plot
        attr_reader :series, :width, :height, :padding, :x_min, :x_max,
                    :y_min, :y_max, :x_ticks, :y_ticks, :x_labels, :currency

        def initialize(series:, width:, height:, padding:, x_min:, x_max:,
                       y_min:, y_max:, x_ticks:, y_ticks:, x_labels:,
                       currency:, empty:)
          @series = series
          @width = width
          @height = height
          @padding = padding
          @x_min = x_min
          @x_max = x_max
          @y_min = y_min
          @y_max = y_max
          @x_ticks = x_ticks
          @y_ticks = y_ticks
          @x_labels = x_labels
          @currency = currency
          @empty = empty
        end

        def empty?
          @empty
        end

        def left
          @padding[:left]
        end

        def right
          @width - @padding[:right]
        end

        def top
          @padding[:top]
        end

        def bottom
          @height - @padding[:bottom]
        end

        def plot_width
          [right - left, 1.0].max
        end

        def plot_height
          [bottom - top, 1.0].max
        end

        def point_count
          @series.map { |item| item.points.length }.max.to_i
        end

        def single_x?
          @x_max.to_f == @x_min.to_f
        end

        def project(x, y)
          px = if single_x?
                 left + (plot_width / 2.0)
               else
                 left + ((x.to_f - @x_min) / (@x_max.to_f - @x_min)) * plot_width
               end
          py = bottom - ((y.to_f - @y_min) / (@y_max.to_f - @y_min)) * plot_height
          [px, py]
        end

        def project_x(value)
          project(value, @y_min).first
        end

        def project_y(value)
          project(@x_min, value).last
        end

        # Split a line at nil y values so a missing observation or confirmed
        # no-offer is a visible gap rather than a line through zero.
        def segments(series)
          result = []
          current = []
          series.points.each do |point|
            x, y = point
            if y.nil?
              result << current unless current.empty?
              current = []
            else
              current << project(x, y)
            end
          end
          result << current unless current.empty?
          result
        end

        def x_tick_positions
          @x_ticks.map { |value| [value, project_x(value)] }
        end

        def y_tick_positions
          @y_ticks.map { |value| [value, project_y(value)] }
        end

        def label_for_x(value)
          index = value.round
          if index >= 0 && index < @x_labels.length
            @x_labels[index].to_s
          elsif @x_labels.empty?
            value.to_s
          else
            @x_labels.last.to_s
          end
        end

        def x_tick_labels
          @x_ticks.map { |value| label_for_x(value) }
        end
      end

      # ------------------------------------------------------------------
      # Series builders for the rate and history views
      # ------------------------------------------------------------------

      def rate_series(rows, currency: 'EUR')
        rows = Array(rows)
        [
          Series.new(
            name: 'P40', color: 0x047857,
            points: rows.each_with_index.map { |row, index| [index, minor_from(row, 'p40_eur')] }
          ),
          Series.new(
            name: 'P50', color: 0x1D4ED8,
            points: rows.each_with_index.map { |row, index| [index, minor_from(row, 'p50_eur')] }
          ),
          Series.new(
            name: 'Selected', color: 0xB45309,
            points: rows.each_with_index.map { |row, index| [index, minor_from(row, 'selected_eur')] }
          )
        ]
      end

      def nightly_series(rows, currency: 'EUR')
        rows = Array(rows)
        Series.new(
          name: 'Nightly total (1 night)', color: 0x1D4ED8,
          points: rows.each_with_index.map do |row, index|
            [index, minor_from(row, 'total_cents')]
          end
        )
      end

      def observation_series(rows, nights: 1)
        rows = Array(rows)
        name = nights.to_i > 1 ? "Whole-stay total (#{nights.to_i} nights)" : 'Nightly price (1 night)'
        Series.new(
          name: name, color: 0x1D4ED8,
          points: rows.each_with_index.map do |row, index|
            availability = row_value(row, 'availability').to_s
            amount = minor_from(row, 'amount_minor')
            amount = nil if !availability.empty? && availability != 'available'
            [index, amount]
          end
        )
      end

      def change_series(rows)
        rows = Array(rows)
        Series.new(
          name: 'Price change', color: 0xB45309,
          points: rows.each_with_index.map do |row, index|
            [index, change_minor_from(row)]
          end
        )
      end

      def history_series(rows)
        rows = Array(rows)
        Series.new(
          name: 'Grouped price', color: 0x1D4ED8,
          points: rows.each_with_index.map do |row, index|
            [index, minor_from(row, 'amount_minor') || minor_from(row, 'total_eur')]
          end
        )
      end

      # ------------------------------------------------------------------
      # ChartData helpers
      # ------------------------------------------------------------------

      def query_chart(rows, currency: nil)
        rows = Array(rows)
        return empty_chart('No whole-stay query rows to chart') if rows.empty?

        selected_currency, problem = common_currency(rows, currency)
        if problem
          return empty_chart(problem)
        end

        ChartData.new(
          series: rate_series(rows, currency: selected_currency),
          x_labels: rows.map { |row| row_value(row, 'arrival').to_s },
          currency: selected_currency,
          title: 'Whole-stay percentiles',
          subtitle: 'Selected uses P40 when the unrounded P50-P40 gap is under EUR 5.',
          empty_message: 'No percentile values to chart for this range.',
          include_zero: false
        )
      end

      def nightly_chart(rows, currency: nil)
        rows = Array(rows)
        return empty_chart('No one-night prices to chart') if rows.empty?

        selected_currency, problem = common_currency(rows, currency)
        return empty_chart(problem) if problem

        ChartData.new(
          series: [nightly_series(rows, currency: selected_currency)],
          x_labels: rows.map do |row|
            property = row_value(row, 'property_id').to_s
            arrival = row_value(row, 'arrival').to_s
            [property, arrival].reject(&:empty?).join(' / ')
          end,
          currency: selected_currency,
          title: 'Nightly one-night totals',
          subtitle: 'Latest recorded priced observation per property and arrival.',
          empty_message: 'No priced one-night observations to chart.',
          include_zero: false
        )
      end

      def observations_chart(rows, nights: 1, currency: nil)
        rows = Array(rows)
        return empty_chart('No observations to chart') if rows.empty?

        selected_currency, problem = chart_context(rows, currency)
        return empty_chart(problem) if problem

        ChartData.new(
          series: [observation_series(rows, nights: nights)],
          x_labels: rows.map { |row| observed_label(row) },
          currency: selected_currency,
          title: nights.to_i > 1 ? 'Whole-stay price history' : 'Nightly price history',
          subtitle: 'Confirmed no-offer checks are gaps, not zero-priced nights.',
          empty_message: 'No priced observations to chart.',
          include_zero: false
        )
      end

      def changes_chart(rows, currency: nil)
        rows = Array(rows)
        return empty_chart('No price changes to chart') if rows.empty?

        selected_currency, problem = chart_context(rows, currency)
        return empty_chart(problem) if problem

        ChartData.new(
          series: [change_series(rows)],
          x_labels: rows.map { |row| observed_label(row) },
          currency: selected_currency,
          title: 'Historical price changes',
          subtitle: 'Each point is a recorded change; the initial observation has no delta.',
          empty_message: 'Only an initial observation is present; no price changes yet.',
          include_zero: true
        )
      end

      def history_chart(rows, currency: nil)
        rows = Array(rows)
        return empty_chart('No grouped history to chart') if rows.empty?

        selected_currency, problem = chart_context(rows, currency)
        return empty_chart(problem) if problem

        ChartData.new(
          series: [history_series(rows)],
          x_labels: rows.map do |row|
            row_value(row, 'first_seen_utc') || observed_label(row)
          end,
          currency: selected_currency,
          title: 'Grouped historical prices',
          subtitle: 'Consecutive equal observations are grouped; times are check times.',
          empty_message: 'No grouped history to chart.',
          include_zero: false
        )
      end

      def empty_chart(message)
        ChartData.new(
          series: [], x_labels: [], currency: 'EUR',
          title: nil, subtitle: nil, empty_message: message, include_zero: false
        )
      end

      def observed_label(row)
        formatted = row_value(row, 'observed_utc')
        return formatted.to_s unless formatted.nil? || formatted.to_s.empty?

        observed_at = row_value(row, 'observed_at')
        return observed_at.to_s unless observed_at

        Time.at(observed_at.to_i).utc.strftime('%m-%d %H:%M')
      rescue StandardError
        ''
      end

      # Rows in one chart must all be in the same currency and come from one
      # provider/profile stream.  Returns [currency, problem_message].
      def chart_context(rows, fallback)
        currency, problem = common_currency(rows, fallback)
        return [currency, problem] if problem

        pairs = Array(rows).filter_map do |row|
          provider = row_value(row, 'provider')
          profile = row_value(row, 'profile_id') || row_value(row, 'profile')
          next if provider.nil? && profile.nil?

          [provider.to_s, profile.to_s]
        end.uniq
        if pairs.length > 1
          return [currency,
                  'Multiple provider/profile streams are present; select one stream to chart them.']
        end

        [currency, nil]
      end

      def common_currency(rows, fallback)
        currencies = Array(rows).filter_map do |row|
          value = row_value(row, 'currency')
          value.to_s.upcase unless value.nil? || value.to_s.empty?
        end.uniq
        return [fallback.to_s.upcase.empty? ? 'EUR' : fallback.to_s.upcase, nil] if currencies.empty?
        return [currencies.first, nil] if currencies.length == 1

        [currencies.first, 'Multiple currencies are present; select one provider/profile stream.']
      end

      def row_value(row, key)
        ReportRequest.row_value(row, key)
      end

      # Convert a row's major/minor price field to integer minor units.
      def minor_from(row, key)
        value = row_value(row, key)
        return nil if value.nil? || value.to_s.strip.empty?

        text = key.to_s
        amount = if text.end_with?('_eur')
                   value.to_f * 100.0
                 elsif text.end_with?('_cents') || text.end_with?('_minor')
                   value.to_f
                 else
                   value.to_f
                 end
        amount.round
      rescue StandardError
        nil
      end

      def change_minor_from(row)
        value = row_value(row, 'change_minor')
        return value.to_i unless value.nil?

        value = row_value(row, 'change_cents')
        return value.to_i unless value.nil?

        value = row_value(row, 'change_eur')
        return (value.to_f * 100.0).round unless value.nil?

        nil
      end

      # Plot a readable, currency-aware line chart in a LibUI area.
      # Only loaded when glimmer-dsl-libui (and the native libui library) can
      # be loaded; the rest of this file remains usable headlessly.
      if GLIMMER_AVAILABLE
        class LineChart
          include Glimmer

          BACKGROUND = 0xFFFFFF
          GRID = 0xE5E7EB
          AXIS = 0x6B7280
          TEXT_COLOR = 0x374151
          MUTED = 0x6B7280

          attr_reader :height
          attr_accessor :title_override

          def initialize(data = nil, height: 220, empty_message: nil)
            @series = []
            @x_labels = []
            @currency = 'EUR'
            @title = nil
            @subtitle = nil
            @include_zero = false
            @empty_message = empty_message || 'No data to chart'
            @height = height
            @stopped = false
            self.data = data if data
          end

          def data=(value)
            apply_data(value)
            redraw!
          end

          def data
            ChartData.new(
              series: @series, x_labels: @x_labels, currency: @currency,
              title: @title, subtitle: @subtitle,
              empty_message: @empty_message, include_zero: @include_zero
            )
          end

          def update!(value)
            self.data = value
          end

          def render
            @area = area {
              on_draw do |area_draw_params|
                draw_chart(area_draw_params)
              end
            }
            self
          end

          def redraw!
            @area&.queue_redraw_all
          end

          def stop
            @stopped = true
          end

          private

          def apply_data(value)
            case value
            when ChartData
              @series = Array(value.series)
              @x_labels = Array(value.x_labels)
              @currency = value.currency.to_s.empty? ? 'EUR' : value.currency.to_s
              @title = value.title
              @subtitle = value.subtitle
              @include_zero = value.include_zero ? true : false
              @empty_message = value.empty_message if value.empty_message && !value.empty_message.empty?
            when Hash
              apply_data(ChartData.new(**value.transform_keys(&:to_sym)))
            else
              @series = Charts.normalise_series(value)
            end
          end

          def draw_chart(params)
            return if @stopped

            width = params[:area_width].to_f
            height = params[:area_height].to_f
            return if width < 2 || height < 2

            rectangle(0, 0, width, height) { fill BACKGROUND }

            if @title && !@title.to_s.empty?
              draw_text(8, 2, width - 16, @title, color: TEXT_COLOR, size: 11)
            end
            if @subtitle && !@subtitle.to_s.empty?
              draw_text(8, 17, width - 16, @subtitle, color: MUTED, size: 9)
            end

            plot = Charts.build_plot(
              series: @series, width: width, height: height,
              padding: { top: 56 },
              x_labels: @x_labels, currency: @currency,
              include_zero: @include_zero
            )

            if plot.empty?
              draw_text(12, [height / 2.0 - 10, 34].max, width - 24,
                        @empty_message, color: MUTED, size: 11)
              draw_axes(plot)
              return
            end

            draw_grid(plot)
            draw_axes(plot)
            draw_series(plot)
            draw_x_labels(plot)
            draw_y_labels(plot)
            draw_legend(plot)
          end

          def draw_grid(plot)
            plot.y_tick_positions.each do |_value, py|
              path {
                line(plot.left, py, plot.right, py) {
                  stroke GRID, thickness: 1
                }
              }
            end
            if @include_zero && plot.y_min <= 0 && plot.y_max >= 0
              zero_y = plot.project_y(0)
              path {
                line(plot.left, zero_y, plot.right, zero_y) {
                  stroke AXIS, thickness: 1
                }
              }
            end
            plot.x_tick_positions.each do |_value, px|
              path {
                line(px, plot.top, px, plot.bottom) {
                  stroke GRID, thickness: 1
                }
              }
            end
          end

          def draw_axes(plot)
            path {
              line(plot.left, plot.top, plot.left, plot.bottom) {
                stroke AXIS, thickness: 1
              }
              line(plot.left, plot.bottom, plot.right, plot.bottom) {
                stroke AXIS, thickness: 1
              }
            }
          end

          def draw_series(plot)
            plot.series.each do |series|
              plot.segments(series).each do |segment|
                next if segment.empty?

                if segment.length >= 2
                  path {
                    polyline(segment.flatten) {
                      stroke series.color, thickness: 2
                    }
                  }
                end
                # Markers make a single-point series and identical values
                # visible instead of an apparently blank chart.
                segment.each do |px, py|
                  rectangle(px - 2.25, py - 2.25, 4.5, 4.5) {
                    fill series.color
                  }
                end
              end
            end
          end

          def draw_x_labels(plot)
            positions = plot.x_tick_positions
            return if positions.empty?

            label_width = [plot.plot_width / [positions.length, 1].max, 46.0].max
            positions.each do |value, px|
              label = plot.label_for_x(value)
              next if label.empty?

              draw_text(px - (label_width / 2.0), plot.bottom + 8, label_width,
                        label, color: MUTED, size: 9, align: :center)
            end
          end

          def draw_y_labels(plot)
            plot.y_tick_positions.each do |value, py|
              draw_text(2, py - 6, plot.left - 8,
                        Charts.format_axis_value(value, plot.currency),
                        color: MUTED, size: 9, align: :right)
            end
          end

          def draw_legend(plot)
            x = plot.left
            y = [plot.top - 17, 4].max
            plot.series.each do |series|
              break if x > plot.right - 30

              path {
                line(x, y + 6, x + 14, y + 6) {
                  stroke series.color, thickness: 2
                }
              }
              draw_text(x + 18, y, 120, series.name, color: TEXT_COLOR, size: 9)
              x += 26 + [series.name.to_s.length * 5.2, 46].max
            end
          end

          def draw_text(x, y, width, value, color: TEXT_COLOR, size: 10, align: :left)
            text(x, y, width) {
              default_font family: 'Helvetica', size: size, weight: :normal,
                           italic: :normal, stretch: :normal
              align align
              string {
                color color
                value.to_s
              }
            }
          end
        end
      else
        # A clear error if a view tries to use the widget without the optional
        # GUI gems; pure helpers above still work.
        class LineChart
          def initialize(*)
            raise LoadError,
                  'glimmer-dsl-libui is required for InnTRACE charts; install the GUI dependencies'
          end
        end
      end
    end
  end
end

# Chart helpers use ReportRequest.row_value from report_export.rb.  Requiring
# here keeps the file standalone for tests while avoiding a circular load.
require_relative 'report_export' unless defined?(InnTRACE::GUI::ReportRequest)

module InnTRACE
  module GUI
    LineChart = Charts::LineChart unless const_defined?(:LineChart, false)
  end
end

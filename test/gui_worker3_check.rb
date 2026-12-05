#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-contained checks for Worker 3: charts, report request construction,
# CSV/TeX export, and (when the optional GUI stack is available) the view
# argument helpers.  No network, database, or display is required.

require 'csv'
require 'date'
require 'fileutils'
require 'json'
require 'tmpdir'

require_relative '../lib/gui/report_export'
require_relative '../lib/gui/charts'

$check_count = 0

def check(condition, message)
  raise message unless condition

  $check_count += 1
end

def section(name)
  yield
rescue StandardError => error
  warn "FAILED: #{name}"
  warn "#{error.class}: #{error.message}"
  warn error.backtrace.first(8).join("\n")
  exit 1
end

Charts = InnTRACE::GUI::Charts
Request = InnTRACE::GUI::ReportRequest
Export = InnTRACE::GUI::ReportExport

section 'chart scaling and empty states' do
  check(Charts.nice_step(0, 5).positive?, 'zero span must still yield a positive step')
  check(Charts.nice_step(20, 5) == 5, '20 over 5 ticks should use a step of 5')
  check(Charts.nice_step(1, 5).positive?, 'fractional spans need a positive step')
  low, high, = Charts.nice_bounds(10, 10)
  check(low < high, 'identical values must expand to a non-zero range')
  check(Charts.tick_values(low, high).length >= 2, 'there must be at least two y ticks')

  empty_plot = Charts.build_plot(series: [], width: 500, height: 240)
  check(empty_plot.empty?, 'empty series should produce an empty plot')
  all_nil = Charts.build_plot(
    series: [{ name: 'none', points: [[0, nil], [1, nil]] }],
    width: 500, height: 240
  )
  check(all_nil.empty?, 'all-nil series should produce an empty plot')
  all_nil_zero = Charts.build_plot(
    series: [{ name: 'none', points: [[0, nil], [1, nil]] }],
    width: 500, height: 240, include_zero: true
  )
  check(all_nil_zero.empty?, 'include_zero must not turn an all-nil chart into data')

  single = Charts::Series.new(name: 'one', color: 1, points: [[0, 1250]])
  single_plot = Charts.build_plot(series: [single], width: 500, height: 240)
  direct_series_plot = Charts.build_plot(series: single, width: 500, height: 240)
  check(!direct_series_plot.empty?, 'a single Series object is accepted directly')
  check(!single_plot.empty?, 'a single point must not be empty')
  check(single_plot.single_x?, 'a single x value should be centred')
  check(single_plot.segments(single).length == 1, 'a single point forms one segment')
  check(single_plot.segments(single).first.length == 1, 'single segment has one point')
end

section 'chart null gaps and labels' do
  series = Charts::Series.new(
    name: 'gappy', color: 1, points: [[0, 100], [1, nil], [2, 120], [3, nil]]
  )
  plot = Charts.build_plot(
    series: [series], width: 600, height: 260, x_labels: ['a', 'b', 'c', 'd']
  )
  check(!plot.empty?, 'some valid points should be plotted')
  check(plot.segments(series).map(&:length) == [1, 1], 'nil values split the polyline')
  check(plot.x_tick_labels.first == 'a', 'first x tick should use the first label')
  check(plot.x_tick_labels.last == 'd', 'last x tick should use the last label')
  check(plot.project(0, 100).all? { |coordinate| coordinate.is_a?(Float) }, 'projection must be numeric')
end

section 'currency formatting' do
  check(Charts.format_money(18_500, 'EUR') == '€185.00', 'EUR minor units')
  check(Charts.format_money(-500, 'EUR') == '-€5.00', 'negative EUR')
  check(Charts.format_money(12_345, 'USD') == '$123.45', 'USD symbol')
  check(Charts.format_money(1_000, 'XYZ') == 'XYZ 10.00', 'unknown currency code')
  check(Charts.format_money(nil) == '—', 'missing amount placeholder')
  check(Charts.format_axis_value(9_600, 'EUR') == '€96', 'compact whole-euro axis value')
  check(Charts.format_axis_value(1_250_000, 'EUR').include?('k'), 'large axis values are compact')
end

section 'series builders' do
  query_rows = [
    { 'arrival' => '2026-01-01', 'p40_eur' => 96.0, 'p50_eur' => 105.0,
      'selected_eur' => 96.0, 'available_properties' => 4 },
    { 'arrival' => '2026-01-02', 'p40_eur' => 100.0, 'p50_eur' => 103.0,
      'selected_eur' => 100.0, 'available_properties' => 3 }
  ]
  chart = Charts.query_chart(query_rows, currency: 'EUR')
  check(chart.series.map(&:name) == %w[P40 P50 Selected], 'rate series names')
  check(chart.series.first.points == [[0, 9600], [1, 10_000]], 'P40 minor units')
  check(chart.x_labels == %w[2026-01-01 2026-01-02], 'arrival labels')
  check(chart.currency == 'EUR', 'query currency')

  nightly = Charts.nightly_chart(
    [{ 'property_id' => 'demo-alder', 'arrival' => '2026-01-01', 'total_cents' => 18_500 }],
    currency: 'EUR'
  )
  check(nightly.series.first.points == [[0, 18_500]], 'nightly cents are not rescaled')
  check(nightly.x_labels.first.include?('demo-alder'), 'nightly label includes property')

  observations = Charts.observations_chart(
    [
      { 'observed_at' => 1_767_225_600, 'availability' => 'available', 'amount_minor' => 12_500,
        'currency' => 'EUR' },
      { 'observed_at' => 1_767_312_000, 'availability' => 'unavailable', 'amount_minor' => nil,
        'currency' => 'EUR' },
      { 'observed_at' => 1_767_398_400, 'availability' => 'available', 'amount_minor' => 13_000,
        'currency' => 'EUR' }
    ],
    nights: 2
  )
  check(observations.series.first.name.include?('Whole-stay'), 'multi-night label is whole-stay')
  check(observations.series.first.points.map(&:last) == [12_500, nil, 13_000],
        'confirmed no-offer is a gap, not zero')
  check(observations.title.include?('Whole-stay'), 'multi-night chart title')

  changes = Charts.changes_chart(
    [
      { 'change_cents' => nil, 'currency' => 'EUR' },
      { 'change_cents' => -500, 'currency' => 'EUR' }
    ],
    currency: 'EUR'
  )
  check(changes.include_zero, 'change charts include a zero baseline')
  check(changes.series.first.points.map(&:last) == [nil, -500], 'change deltas')

  mixed = Charts.query_chart(
    [
      { 'arrival' => 'a', 'p40_eur' => 1, 'currency' => 'EUR' },
      { 'arrival' => 'b', 'p40_eur' => 1, 'currency' => 'USD' }
    ]
  )
  check(mixed.series.empty?, 'mixed currencies must not be charted together')
  check(mixed.empty_message.include?('Multiple currencies'), 'mixed currency message')

  mixed_streams = Charts.observations_chart(
    [
      { 'provider' => 'demo', 'profile_id' => 'nl/EUR', 'availability' => 'available',
        'amount_minor' => 100, 'currency' => 'EUR' },
      { 'provider' => 'google', 'profile_id' => 'nl/EUR', 'availability' => 'available',
        'amount_minor' => 200, 'currency' => 'EUR' }
    ],
    nights: 1
  )
  check(mixed_streams.series.empty?, 'mixed provider streams must not share a chart')
  check(mixed_streams.empty_message.include?('provider/profile streams'), 'mixed stream message')
end

section 'report argument validation' do
  check(Request.date_range('2026-01-01', '2026-01-01').map(&:iso8601) ==
        %w[2026-01-01 2026-01-01], 'a same-day inclusive range is valid')
  check(Request.query_arguments('2026-01-01', '2026-01-03', 2, 1, 'a, b, a') ==
        %w[2026-01-01 2026-01-03 2 1 a b], 'query argument array')
  check(Request.nightly_arguments('2026-01-01', '2026-01-03', 4, ['a', 'b']) ==
        %w[2026-01-01 2026-01-03 4 a b], 'nightly argument array has no nights')
  check(Request.history_arguments('demo-alder', '2026-01-03', 2, 1) ==
        %w[demo-alder 2026-01-03 2 1], 'history argument array')
  check(Request.observations_arguments('demo-alder', '2026-01-03', 2, 2) ==
        %w[demo-alder 2026-01-03 2 2], 'observations argument array')
  check(Request.changes_arguments('demo-alder', '2026-01-03', 2, 2) ==
        %w[demo-alder 2026-01-03 2 2], 'changes argument array')

  [
    -> { Request.date_range('2026-02-30', '2026-03-01') },
    -> { Request.date_range('2026-01-03', '2026-01-01') },
    -> { Request.guests(0) },
    -> { Request.guests(51) },
    -> { Request.nights(0) },
    -> { Request.nights(91) },
    -> { Request.properties(' , , ') },
    -> { Request.properties("a\0b") }
  ].each_with_index do |call, index|
    begin
      call.call
      raise "invalid argument case #{index} was accepted"
    rescue ArgumentError
      $check_count += 1
    end
  end

  streams = [
    { 'provider' => 'demo', 'profile_id' => 'nl/EUR', 'policy' => '{"currency":"EUR"}' },
    { provider: :demo, profile: :'nl/EUR', currency: 'EUR' },
    { 'provider' => 'demo', 'profile_id' => 'de/EUR',
      'policy' => JSON.generate('currency' => 'EUR') }
  ]
  check(Request.provider_options(streams) == ['demo'], 'provider options deduplicate')
  check(Request.profile_options(streams, 'demo').sort == ['de/EUR', 'nl/EUR'], 'profile options')
  check(Request.currency_for(streams, 'demo', 'nl/EUR') == 'EUR', 'stream currency')
  check(Request.row_value({ 'a' => 1 }, 'a') == 1, 'string row key')
  check(Request.row_value({ a: 2 }, :a) == 2, 'symbol row key')
end

section 'CSV escaping and exact rows' do
  headers = ['Name', 'Note', 'Count']
  rows = [
    ['a,b', 'say "hi"', 2],
    ["line\nbreak", nil, 3]
  ]
  text = Export.csv_string(headers, rows)
  parsed = CSV.parse(text, headers: true)
  check(parsed.headers == headers, 'CSV header order')
  check(parsed.length == rows.length, 'CSV contains exactly the displayed rows')
  check(parsed[0]['Name'] == 'a,b', 'CSV comma escaped')
  check(parsed[0]['Note'] == 'say "hi"', 'CSV quote escaped')
  check(parsed[1]['Name'] == "line\nbreak", 'CSV newline escaped')
  check(parsed[1]['Note'] == '', 'nil becomes an empty cell')

  hash_text = Export.csv_string(headers, [{ 'Name' => 'x', 'Note' => 'y', 'Count' => 1 }])
  check(CSV.parse(hash_text, headers: true).first['Note'] == 'y', 'hash rows use header order')
end

section 'atomic CSV write and permissions' do
  Dir.mktmpdir('inntrace-worker3-') do |directory|
    path = File.join(directory, 'rates.csv')
    File.write(path, "old\n")
    File.chmod(0o600, path)
    result = Export.write_csv(path, ['A'], [['1']])
    check(result == path, 'atomic write returns the target path')
    check((File.stat(path).mode & 0o777) == 0o600, 'existing permissions are preserved')
    check(File.read(path).start_with?("A\n1\n"), 'written CSV content')
    check(Dir.children(directory) == ['rates.csv'], 'no temporary file is left behind')

    missing = File.join(directory, 'missing', 'x.csv')
    begin
      Export.write_csv(missing, ['A'], [])
      raise 'missing directory was accepted'
    rescue ArgumentError
      $check_count += 1
    end
  end
end

section 'TeX escaping and bounded source' do
  escaped = Export.tex_escape_line("a\\b{c}$d&e#f^g_h%i~j")
  check(escaped.include?('\\char92{}'), 'backslash is escaped')
  check(escaped.include?('\\char37{}'), 'percent is escaped')
  check(!escaped.include?('\\b{'), 'raw TeX command was not emitted')

  source = Export.tex_source_from_rows('Rates', ['A', 'B'], [['x,y', 'q"z']])
  check(source.include?('InnTRACE\\ report'), 'TeX title is escaped')
  check(source.include?('x,y'), 'TeX contains row data')
  check(source.include?('\\end'), 'TeX source is complete')

  many_rows = Array.new(2_000) { |index| ["property-#{index}", 'value'] }
  bounded = Export.tex_source_from_rows('Many', ['Property', 'Value'], many_rows)
  check(bounded.include?('truncated'), 'large TeX reports are truncated')
  check(bounded.bytesize < 200_000, 'large TeX reports stay bounded')
  check(bounded.lines.length < 1_000, 'TeX physical lines stay bounded')
end

section 'TeX82 engine integration and clear failures' do
  Dir.mktmpdir('inntrace-tex-worker3-') do |directory|
    bin = File.join(directory, 'bin')
    fonts = File.join(directory, 'fonts')
    FileUtils.mkdir_p([bin, fonts])
    engine = File.join(bin, 'tex82')
    File.write(engine, "#!/bin/sh\nprintf DVI! > report.dvi\n")
    File.chmod(0o755, engine)
    File.write(File.join(fonts, 'cmtt10.tfm'), 'fixture')

    result = Export.export_tex(
      File.join(directory, 'report.tex'),
      Export.tex_source('Compile', 'ok'),
      compile_dvi: true,
      root: directory,
      env: {},
      engine: engine,
      fonts: fonts
    )
    check(File.file?(result[:tex]), 'TeX source written')
    check(File.file?(result[:dvi]), 'DVI written')
    check(File.binread(result[:dvi]) == 'DVI!', 'DVI contents passed through')
    check(result[:dvi].end_with?('.dvi'), 'DVI path has .dvi extension')

    failing = File.join(bin, 'bad-tex82')
    File.write(failing, "#!/bin/sh\necho boom >&2\nexit 3\n")
    File.chmod(0o755, failing)
    begin
      Export.compile_dvi(
        Export.tex_source('Compile', 'ok'),
        directory: directory, engine: failing, fonts: fonts
      )
      raise 'failing TeX engine was accepted'
    rescue Export::TeXError => error
      check(error.message.include?('TeX82 failed'), 'failing engine reports a clear error')
      check(error.message.include?('boom'), 'failing engine includes diagnostics')
    end

    begin
      Export.compile_dvi('x', directory: directory, engine: nil, fonts: fonts)
      raise 'missing engine was accepted'
    rescue Export::TeXError => error
      check(error.message.downcase.include?('engine'), 'missing engine message')
    end

    begin
      Export.compile_dvi('x', directory: directory, engine: engine, fonts: directory)
      raise 'missing font was accepted'
    rescue Export::TeXError => error
      check(error.message.include?('cmtt10.tfm'), 'missing font message')
    end

    missing_tex = File.join(directory, 'missing.tex')
    begin
      Export.export_tex(
        missing_tex, Export.tex_source('Missing', 'x'), compile_dvi: true,
        root: directory, env: {}, engine: File.join(directory, 'no-such-tex82'), fonts: fonts
      )
      raise 'missing engine export was accepted'
    rescue Export::TeXError => error
      check(error.message.include?('TeX source saved'), 'export keeps the .tex and reports the failure')
    end
    check(File.file?(missing_tex), 'TeX source is preserved after a DVI failure')
  end
end

section 'optional view helpers' do
  if Charts.glimmer_available?
    begin
      require_relative '../lib/gui/rates'
      require_relative '../lib/gui/history'
    rescue LoadError, StandardError => error
      warn "View helper checks skipped: #{error.class}: #{error.message}"
    else
      check(InnTRACE::GUI::RatesView.query_arguments('2026-01-01', '2026-01-02', 2, 1, 'a') ==
            %w[2026-01-01 2026-01-02 2 1 a], 'RatesView query helper')
      check(InnTRACE::GUI::RatesView.nightly_arguments('2026-01-01', '2026-01-02', 2, 'a') ==
            %w[2026-01-01 2026-01-02 2 a], 'RatesView nightly helper')
      check(InnTRACE::GUI::HistoryView.history_arguments('a', '2026-01-02', 2, 1) ==
            %w[a 2026-01-02 2 1], 'HistoryView history helper')
      check(InnTRACE::GUI::HistoryView.observations_arguments('a', '2026-01-02', 2, 2) ==
            %w[a 2026-01-02 2 2], 'HistoryView observations helper')
      check(InnTRACE::GUI::HistoryView.changes_arguments('a', '2026-01-02', 2, 2) ==
            %w[a 2026-01-02 2 2], 'HistoryView changes helper')

      # Compact table rows must match their headers exactly.  Query no longer
      # repeats the property scope per row, and sample/availability plus
      # currency/tax are merged.
      compact_view = InnTRACE::GUI::RatesView.allocate
      query_row = compact_view.send(
        :query_cell_row,
        {
          'arrival' => '2026-01-01', 'p40_eur' => 96.0, 'p50_eur' => 105.0,
          'selected_eur' => 96.0, 'available_properties' => 4,
          'oldest_quote_utc' => '2999-01-01 10:00:00'
        },
        'EUR'
      )
      check(query_row.size == InnTRACE::GUI::RatesView::QUERY_HEADERS.size,
            'query table cells must match the compact headers')
      check(query_row == ['2026-01-01', '€96.00', '€105.00', '€96.00', '4',
                          'EUR/n/a', '2999-01-01 10:00:00', 'priced'],
            'query compact cell values')
      check(!query_row.include?('demo-alder'), 'query scope is not repeated in every row')

      nightly_row = compact_view.send(
        :nightly_cell_row,
        {
          'property_id' => 'demo-alder', 'arrival' => '2026-01-01',
          'total_cents' => 18_500, 'observed_utc' => '2999-01-01 10:00:00'
        },
        'EUR'
      )
      check(nightly_row.size == InnTRACE::GUI::RatesView::NIGHTLY_HEADERS.size,
            'nightly table cells must match the compact headers')
      check(nightly_row == ['demo-alder', '2026-01-01', '€185.00', 'EUR',
                            'n/a', '2999-01-01 10:00:00', 'n/a', 'priced'],
            'nightly compact cell values')
    end
  else
    warn 'View helper checks skipped: glimmer-dsl-libui/libui is unavailable.'
  end
end

puts "Worker 3 GUI checks passed (#{$check_count} assertions)."

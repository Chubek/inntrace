#!/usr/bin/env ruby
require_relative 'lib/store'
require_relative 'lib/provider'
require_relative 'lib/trace_engine'
require_relative 'lib/trace_reports'
require_relative 'lib/cli_help'
require 'open3'

ROOT = __dir__
def bounded(value, range)
  number = Integer(value)
  raise ArgumentError, "Expected integer in #{range}" unless range.cover?(number)
  number
end

# Legacy library entry point for v1 databases. The CLI writes through TraceEngine.
def ingest(db, provider, limit, spacing, budget, planned_day: nil)
  limit.times do |index|
    time = Time.now.utc
    now = time.to_i
    today = time.to_date
    planned_day ||= today
    break if today != planned_day
    state = db.sql('SELECT * FROM quota CROSS JOIN rotation').first
    used = state['day'] == today.iso8601 ? state['used'] : 0
    midnight = Time.utc(time.year, time.month, time.day).to_i + 86_400
    if used >= budget
      yield midnight, 'daily request budget reached' if block_given?
      break
    end
    if now < state['resume_at']
      yield [state['resume_at'], midnight].min, 'provider cooldown or request spacing' if block_given?
      break
    end
    batch = db.batch(today, now, provider.name == 'google' ? 1 : 10, prefer_refresh: state['turn'] == 3)
    if batch.empty?
      if block_given?
        due = db.next_due(today)
        yield [due, midnight].compact.min, 'no stays due'
      end
      break
    end
    start = Time.now.utc
    break if start.to_date != planned_day

    # Reserve the request before network I/O so a crash still consumes quota.
    # Round up the persisted deadline so a partial second cannot shorten spacing.
    resume_at = spacing.positive? ? (start + spacing).ceil.to_i : start.to_i
    db.sql("BEGIN IMMEDIATE; UPDATE quota SET day=#{db.literal(today)},used=#{used+1},resume_at=#{resume_at};
            UPDATE rotation SET turn=(turn+1)%4; COMMIT;")
    begin
      prices = provider.fetch(batch)
      db.record(batch, prices, Time.now.to_i)
    rescue StandardError => e
      retry_after = e.is_a?(Provider::HTTPError) ? e.delay.to_i : 0
      delay = db.retry_batch(batch, Time.now.to_i, shared: Provider.shared_failure?(e), retry_after: retry_after)
      warn "Quote failed (#{e.class}#{": HTTP #{e.code}" if e.is_a?(Provider::HTTPError)}), retry after #{delay}s"
      return false
    end
    puts "Observed #{batch.size} stays for #{batch.first['arrival']}, #{batch.first['guests']} guests, #{batch.first['nights']} nights"
    if spacing.positive? && index + 1 < limit && used + 1 < budget
      remaining = Time.at([resume_at, midnight].min) - Time.now
      sleep remaining if remaining.positive?
    end
  end
  true
end

def warn_capacity(db)
  reports = TraceReports.new(db)
  estimates = reports.capacity
  estimates.each do |estimate|
    next unless estimate['coverage_exceeds_capacity']
    warn "#{estimate['provider']}: target #{estimate['target_requests_per_day']} requests/day exceeds " \
         "estimated capacity #{estimate['sustainable_requests_per_day_upper_bound']}; see `capacity`"
  end
  if reports.worker_capacity(estimates)['coverage_exceeds_capacity']
    warn 'Target coverage exceeds the eight-worker budget across providers; see `capacity`'
  end
end

def run(args)
  command = args.shift
  return CLIHelp.show([]) if command.nil?
  return CLIHelp.show(args) if CLIHelp::FLAGS.include?(command)
  return CLIHelp.show([command]) if args.size == 1 && CLIHelp::FLAGS.include?(args.first)
  return CLIHelp.show(args) if command == 'help'
  unless CLIHelp::COMMANDS.key?(command)
    raise ArgumentError, "Unknown command: #{command}. Use `ruby inntrace.rb help`."
  end
  if command == 'init'
    raise ArgumentError, 'Usage: ruby inntrace.rb init [FILE]' if args.size > 1
    path = File.expand_path(args.first || ENV.fetch('INNTRACE_TOML', File.join(ROOT, 'InnTRACE.toml')))
    template = File.read(File.join(ROOT, 'InnTRACE.toml.example'))
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0600) { |file| file.write(template) }
    puts "Created #{path}"
    return
  end
  unless %w[providers tripadvisor].include?(command)
    begin
      path = ENV.fetch('INNTRACE_TOML', File.join(ROOT, 'InnTRACE.toml'))
      if ENV.key?('INNTRACE_TOML') || File.exist?(path)
        json, error, result = Open3.capture3('python3', File.join(ROOT, 'lib/inntrace_config.py'), path)
        raise error.strip unless result.success?
        ENV.update(JSON.parse(json))
      end
    rescue StandardError => e
      # The GUI is useful even when optional TOML defaults are broken; launch
      # it with the environment defaults instead. Every other command keeps
      # the original hard-failure behaviour.
      raise unless command == 'gui'
      detail = e.message.to_s.lines.first.to_s.strip
      detail = detail.byteslice(0, 300).to_s
      detail = e.class.to_s if detail.empty?
      warn "InnTRACE GUI: #{detail}"
    end
  end
  if command == 'gui'
    require_relative 'lib/gui'
    begin
      options = InnTRACE::GUI.parse_arguments(args, root: ROOT)
    rescue ArgumentError => e
      abort e.message
    end
    begin
      InnTRACE::GUI.launch(options)
    rescue InnTRACE::GUI::DependencyError => e
      warn "InnTRACE GUI unavailable: #{e.message}"
      exit 1
    rescue InnTRACE::GUI::Error => e
      warn "InnTRACE GUI error: #{e.message}"
      exit 1
    end
    return
  end
  if command == 'competitors-agent'
    require_relative 'lib/agent_worker'
    return AgentWorker.run(args, ROOT)
  end
  if CLIHelp::GROUPS['competitors'].last.key?(command)
    require_relative 'lib/competitor_survey'
    return CompetitorSurvey.run(command, args, ROOT)
  end
  if command == 'validate'
    raise ArgumentError, 'Usage: ruby inntrace.rb validate' unless args.empty?
    config = TraceConfig.load(ROOT)
    puts "Valid survey configuration (#{config.properties.size} properties, #{config.profiles.size} profiles)"
    return
  end
  if command == 'providers'
    puts JSON.pretty_generate(Provider.supported)
    return
  end
  if command == 'tripadvisor'
    raise 'Usage: tripadvisor LOCATION_ID' unless args.size >= 1
    id = bounded(args.fetch(0), 1..2**63)
    uri = URI("https://api.content.tripadvisor.com/api/v1/location/#{id}/details")
    uri.query = URI.encode_www_form(key: ENV.fetch('TRIPADVISOR_KEY'), language: 'en')
    data = Provider.new('demo','nl').request(uri, Net::HTTP::Get.new(uri))
    puts JSON.pretty_generate(data.slice('location_id','name','web_url','address_obj'))
    return
  end
  name = ENV['INNTRACE_CONFIG'] ? 'trace' : ENV.fetch('INNTRACE_PROVIDER','demo')
  path = File.expand_path(ENV.fetch('INNTRACE_DB', File.join(ROOT,"#{name}.sqlite3")))
  if %w[query status capacity attempts history observations nightly changes presets audit].include?(command)
    raise 'Database does not exist' unless File.file?(path)
    db = TraceStore.new(path, readonly: true)
    reports = TraceReports.new(db) if db.schema_version >= 2
  end
  if command == 'status'
    time = Time.now.utc
    puts JSON.pretty_generate(reports ? reports.status : db.coverage(time.to_date, time.to_i))
    return
  end
  if %w[capacity attempts].include?(command)
    raise "Run migrate and plan before using #{command}" unless reports
    rows = if command == 'capacity'
             estimates = reports.capacity
             {'providers' => estimates, 'worker_pool' => reports.worker_capacity(estimates)}
           else
             reports.attempts(bounded(args.fetch(0, '50'), 1..10_000))
           end
    puts JSON.pretty_generate(rows)
    return
  end
  if command == 'audit'
    time = Time.now.utc
    puts JSON.pretty_generate(reports ? reports.audit : db.audit(time.to_date, time.to_i))
    return
  end
  if %w[history changes observations].include?(command)
    raise "Usage: #{command} PROPERTY ARRIVAL GUESTS NIGHTS" unless args.size == 4
    property, arrival, guests, nights = args
    arrival = Date.iso8601(arrival)
    guests = bounded(guests, 1..50)
    nights = bounded(nights, 1..90)
    rows = if reports
             reports.history(property, arrival, guests, nights, command)
           else
             raise 'Run migrate to use observations' if command == 'observations'
             db.sql(File.read(File.join(ROOT,"sql/#{command}.sql")) % {
               property: db.literal(property), arrival: db.literal(arrival), guests: guests, nights: nights
             })
           end
    puts JSON.pretty_generate(rows)
    return
  end
  if command == 'query'
    start, finish = args.shift(2).map { |s| Date.iso8601(s) }
    raise 'Supply an inclusive date range' unless start && finish && start <= finish
    guests = bounded(args.shift, 1..50)
    nights = bounded(args.shift, 1..90)
    raise 'Supply at least one property key' if args.empty?
    sql = File.read(File.join(ROOT,'sql/query.sql')) % {start: db.literal(start), finish: db.literal(finish),
      guests: guests, nights: nights, properties: args.map { |id| db.literal(id) }.join(',')}
    puts JSON.pretty_generate(reports ? reports.eur_report(sql) : db.sql(sql))
    return
  end
  if command == 'nightly'
    start, finish = args.shift(2).map { |s| Date.iso8601(s) }
    raise 'Supply an inclusive date range' unless start && finish && start <= finish
    guests = bounded(args.shift, 1..50)
    raise 'Supply at least one property key' if args.empty?
    sql = File.read(File.join(ROOT,'sql/nightly.sql')) % {start: db.literal(start), finish: db.literal(finish),
      guests: guests, properties: args.map { |id| db.literal(id) }.join(',')}
    puts JSON.pretty_generate(reports ? reports.eur_report(sql) : db.sql(sql))
    return
  end
  if command == 'presets'
    puts JSON.pretty_generate(reports ? reports.presets : db.presets(Time.now.utc.to_date))
    return
  end
  limit = bounded(args.fetch(0, '1'), 1..1_000_000) if command == 'ingest'
  config = TraceConfig.load(ROOT) unless command == 'migrate'
  config.validate_live! if %w[work ingest].include?(command)
  TraceStore.with_coordinator_lock(path) do |db|
    case command
    when 'migrate'
      puts "Schema version #{db.schema_version}"
    when 'plan'
      time = Time.now.utc
      db.plan_survey(config, time.to_date, time.to_i)
      puts "Planned through #{time.to_date + TraceStore::DAYS - 1} UTC"
      warn_capacity(db)
    else
      engine = TraceEngine.new(db, config)
      engine.run(limit: limit) { warn_capacity(db) }
      if command == 'ingest'
        totals = engine.request_totals
        puts JSON.generate(totals)
        exit 1 if totals.any? { |row| row['outcome'] != 'success' }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0077)
  begin
    run(ARGV)
  rescue Interrupt
    # Ctrl-C — exit cleanly without an error message.
    exit 0
  rescue StandardError => e
    abort "#{e.class}: #{e.message}"
  end
end

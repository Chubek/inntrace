#!/usr/bin/env ruby
require_relative 'lib/store'
require_relative 'lib/provider'

ROOT = __dir__
def bounded(value, range)
  number = Integer(value)
  raise ArgumentError, "Expected integer in #{range}" unless range.cover?(number)
  number
end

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

def run(args)
  command = args.shift
  unless %w[plan ingest work status history query nightly changes presets audit providers tripadvisor].include?(command)
    abort 'Usage: ruby inntrace.rb plan | ingest [requests] | work | status | history PROPERTY ARRIVAL GUESTS NIGHTS | query FROM THROUGH GUESTS NIGHTS PROPERTY... | nightly FROM THROUGH GUESTS PROPERTY... | changes PROPERTY ARRIVAL GUESTS NIGHTS | presets | audit | providers | tripadvisor LOCATION_ID'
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
  name = ENV.fetch('INNTRACE_PROVIDER','demo')
  path = File.expand_path(ENV.fetch('INNTRACE_DB', File.join(ROOT,"#{name}.sqlite3")))
  if %w[query status history nightly changes presets audit].include?(command)
    raise 'Database does not exist' unless File.file?(path)
    db = Store.new(path, readonly: true)
  end
  if command == 'status'
    time = Time.now.utc
    puts JSON.pretty_generate(db.coverage(time.to_date, time.to_i))
    return
  end
  if command == 'audit'
    time = Time.now.utc
    puts JSON.pretty_generate(db.audit(time.to_date, time.to_i))
    return
  end
  if command == 'history'
    raise 'Usage: history PROPERTY ARRIVAL GUESTS NIGHTS' unless args.size == 4
    property, arrival, guests, nights = args
    sql = File.read(File.join(ROOT,'sql/history.sql')) % {
      property: db.literal(property), arrival: db.literal(Date.iso8601(arrival)),
      guests: bounded(guests,1..8), nights: bounded(nights,1..7)
    }
    puts JSON.pretty_generate(db.sql(sql))
    return
  end
  if command == 'query'
    start, finish = args.shift(2).map { |s| Date.iso8601(s) }
    raise 'Supply an inclusive date range' unless start && finish && start <= finish
    guests = bounded(args.shift, 1..8)
    nights = bounded(args.shift, 1..7)
    raise 'Supply at least one property key' if args.empty?
    sql = File.read(File.join(ROOT,'sql/query.sql')) % {start: db.literal(start), finish: db.literal(finish),
      guests: guests, nights: nights, properties: args.map { |id| db.literal(id) }.join(',')}
    puts JSON.pretty_generate(db.sql(sql))
    return
  end
  if command == 'nightly'
    start, finish = args.shift(2).map { |s| Date.iso8601(s) }
    raise 'Supply an inclusive date range' unless start && finish && start <= finish
    guests = bounded(args.shift, 1..8)
    raise 'Supply at least one property key' if args.empty?
    puts JSON.pretty_generate(db.nightly(args, start, finish, guests))
    return
  end
  if command == 'changes'
    raise 'Usage: changes PROPERTY ARRIVAL GUESTS NIGHTS' unless args.size == 4
    property, arrival, guests, nights = args
    puts JSON.pretty_generate(db.changes(property, Date.iso8601(arrival),
      bounded(guests, 1..8), bounded(nights, 1..7)))
    return
  end
  if command == 'presets'
    puts JSON.pretty_generate(db.presets(Time.now.utc.to_date))
    return
  end
  limit = bounded(args.fetch(0,'1'),1..1_000_000)
  spacing = bounded(ENV.fetch('INNTRACE_SPACING',name == 'demo' ? '0' : '5'),0..86400)
  budget = bounded(ENV.fetch('INNTRACE_DAILY_REQUESTS','1000'),1..10_000_000)
  market = ENV.fetch('INNTRACE_MARKET','nl')
  provider = Provider.new(name, market) unless command == 'plan'
  file = ENV.fetch('INNTRACE_PROPERTIES',File.join(ROOT,name == 'demo' ? 'properties.example.json' : 'properties.json'))
  File.open(path+'.lock',File::RDWR|File::CREAT,0600) do |lock|
    abort 'Another Ingester owns this database' unless lock.flock(File::LOCK_EX|File::LOCK_NB)
    db = Store.new(path)
    planned = nil
    loop do
      time = Time.now.utc
      if planned != time.to_date
        properties = JSON.parse(File.read(file))
        if name.start_with?('booking') && !properties.values.all? { |s| s.is_a?(String) && s.match?(/\A[1-9]\d*\z/) }
          raise 'Booking.com listing IDs must be positive decimal strings'
        end
        added = db.plan(properties, "#{name}/#{market}/desktop/EUR/one-room", time.to_date, time.to_i)
        planned = time.to_date
        puts "Added #{added} stays. Survey covers #{properties.size * 365 * 8 * 7} stays through #{planned+364}."
      end
      break if command == 'plan'
      if command == 'work'
        # Return to the planner between requests, including when a request spans midnight.
        ingest(db, provider, 1, spacing, budget, planned_day: planned) do |wake_at, reason|
          next if Time.now.utc.to_date != planned
          delay = Time.at(wake_at) - Time.now
          if delay.positive?
            puts "Waiting until #{Time.at(wake_at).utc.iso8601} (#{reason})." if delay >= 60
            sleep delay
          end
        end
      else
        exit 1 unless ingest(db, provider, limit, spacing, budget, planned_day: planned)
        break
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    run(ARGV)
  rescue Interrupt
    # Ctrl-C — exit cleanly without an error message.
    exit 0
  rescue StandardError => e
    abort "#{e.class}: #{e.message}"
  end
end

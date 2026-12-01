#!/usr/bin/env ruby
require_relative 'lib/store'
require_relative 'lib/provider'

ROOT = __dir__
def bounded(value, range)
  number = Integer(value)
  raise ArgumentError, "Expected integer in #{range}" unless range.cover?(number)
  number
end

def ingest(db, provider, limit, spacing, budget)
  limit.times do |index|
    time = Time.now.utc
    now = time.to_i
    today = time.to_date
    state = db.sql('SELECT * FROM quota').first
    used = state['day'] == today.iso8601 ? state['used'] : 0
    break if used >= budget || now < state['resume_at']
    batch = db.batch(today, now, provider.name == 'google' ? 1 : 10)
    break if batch.empty?
    # Reserve the request before network I/O so a crash still consumes quota.
    db.sql("UPDATE quota SET day='#{today}',used=#{used+1},resume_at=#{now+spacing}")
    begin
      prices = provider.fetch(batch)
    rescue StandardError => e
      delay = [60 * 2**[batch.map { |r| r['failures'] }.max, 10].min, 86_400].min
      global = e.is_a?(Provider::HTTPError) && [401,403,429,503].include?(e.code)
      delay = [delay,e.delay.to_i].max if e.is_a?(Provider::HTTPError)
      retry_at = Time.now.to_i + delay
      ids = batch.map { |r| r.fetch('id') }.join(',')
      cooldown = global ? "UPDATE quota SET resume_at=max(resume_at,#{retry_at});" : ''
      db.sql("BEGIN; UPDATE stay SET failures=failures+1,due=#{retry_at} WHERE id IN (#{ids}); #{cooldown} COMMIT;")
      warn "Quote failed (#{e.class}#{": HTTP #{e.code}" if e.is_a?(Provider::HTTPError)}), retry after #{delay}s"
      return false
    end
    db.record(batch, prices, Time.now.to_i)
    puts "Observed #{batch.size} stays for #{batch.first['arrival']}, #{batch.first['guests']} guests, #{batch.first['nights']} nights"
    sleep spacing if spacing.positive? && index + 1 < limit && used+1 < budget
  end
  true
end

def run(args)
  command = args.shift
  unless %w[plan ingest work query tripadvisor].include?(command)
    abort 'Usage: ruby inntrace.rb plan | ingest [requests] | work | query FROM THROUGH GUESTS NIGHTS PROPERTY... | tripadvisor LOCATION_ID'
  end
  if command == 'tripadvisor'
    id = bounded(args.fetch(0), 1..2**63)
    uri = URI("https://api.content.tripadvisor.com/api/v1/location/#{id}/details")
    uri.query = URI.encode_www_form(key: ENV.fetch('TRIPADVISOR_KEY'), language: 'en')
    data = Provider.new('demo','nl').request(uri, Net::HTTP::Get.new(uri))
    puts JSON.pretty_generate(data.slice('location_id','name','web_url','address_obj'))
    return
  end
  name = ENV.fetch('INNTRACE_PROVIDER','demo')
  path = File.expand_path(ENV.fetch('INNTRACE_DB', File.join(ROOT,"#{name}.sqlite3")))
  if command == 'query'
    start, finish = args.shift(2).map { |s| Date.iso8601(s) }
    raise 'Supply an inclusive date range' unless start && finish && start <= finish
    guests = bounded(args.shift, 1..8)
    nights = bounded(args.shift, 1..7)
    raise 'Supply at least one property key' if args.empty?
    raise 'Database does not exist' unless File.file?(path)
    db = Store.new(path)
    sql = File.read(File.join(ROOT,'sql/query.sql')) % {start: db.literal(start), finish: db.literal(finish),
      guests: guests, nights: nights, properties: args.map { |id| db.literal(id) }.join(',')}
    puts JSON.pretty_generate(db.sql(sql))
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
        db.plan(properties, "#{name}/#{market}/desktop/EUR/one-room", time.to_date, time.to_i)
        planned = time.to_date
        puts "Planned #{properties.size * 365 * 8 * 7} stays through #{planned+364}"
      end
      break if command == 'plan'
      ok = ingest(db, provider, limit, spacing, budget)
      if command != 'work'
        exit 1 unless ok
        break
      end
      sleep [spacing,1].max
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    run(ARGV)
  rescue StandardError => e
    abort "#{e.class}: #{e.message}"
  end
end

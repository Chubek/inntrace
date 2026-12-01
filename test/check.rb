require 'tmpdir'
require_relative '../inntrace'

def check(condition, message)
  raise message unless condition
end

Dir.mktmpdir do |dir|
  example = JSON.parse(File.read(File.join(ROOT,'properties.example.json')))
  check(example.is_a?(Hash) && example.size == 10 &&
        example.keys.all? { |key| key.start_with?('demo-') } &&
        example.values.all? { |id| id.is_a?(String) && id.match?(/\A[1-9]\d*\z/) } &&
        example.values.uniq.size == 10,
        'demo preset must contain ten distinct synthetic listing IDs')
  db = Store.new(File.join(dir,'example.sqlite3'))
  date = Date.new(2027,1,1)
  now = Time.utc(2027,1,1).to_i
  check(db.plan(example,'demo/nl/desktop/EUR/one-room',date,now) ==
        10 * Store::WINDOW_DAYS * Store::COMBINATIONS, 'expanded demo preset planning')
  jobs = db.batch(date,now,10)
  check(jobs.size == 10 && jobs.map { |job| job.values_at('arrival','guests','nights') }.uniq.size == 1,
        'expanded demo preset should share one itinerary per request')
end

Dir.mktmpdir do |dir|
  path = File.join(dir,'trace.sqlite3')
  db = Store.new(path)
  date = Date.new(2026,12,1)
  now = Time.utc(2026,12,1).to_i
  keys = {'alder'=>'1','birch'=>'2'}
  db.plan(keys,'demo',date,now)
  db.plan(keys,'demo',date,now)
  check(db.sql('SELECT count(*) AS n FROM stay').first['n'] == 40880,'duplicate or missing scenarios')
  jobs = db.batch(date,now,10)
  check(jobs.size == 2 && jobs.first.values_at('guests','nights') == [4,2],'batch selection')
  q = File.read(File.join(ROOT,'sql/query.sql')) % {start: db.literal(date), finish: db.literal(date),
    guests: 4, nights: 2, properties: "'alder','birch'"}
  [15000,14000].each_with_index do |second,i|
    # Starting at EUR 60, ranges 60..150 and 60..140 give P40 96/92 and P50 105/100.
    db.record(jobs,{'1'=>6000,'2'=>second},now+i)
    row = db.sql(q).first
    check(row['p40_eur'] == [96,92][i] && row['p50_eur'] == [105,100][i], 'interpolation')
  end
  db.record(jobs,{'1'=>10000,'2'=>15000},now+2)
  check(db.sql(q).first['selected_eur'] == 125,'exact EUR 5 threshold')
  db.record(jobs,{'1'=>10000,'2'=>14000},now+3)
  check(db.sql(q).first['selected_eur'] == 116,'strictly below EUR 5')
  db.record(jobs,{'1'=>10000,'2'=>nil},now+4)
  check(db.sql(q).first.values_at('available_properties','selected_eur') == [1,100],'sold-out supersession')
  check(db.sql('SELECT count(*) AS n FROM price_changes').first['n'] == 7,'change history')
  db.plan(keys,'demo',date+1,now+86400)
  check(db.sql('SELECT max(arrival) AS d FROM stay').first['d'] == (date+365).iso8601,'rolling horizon')
  demo = Provider.new('demo','nl')
  prices = demo.booking_prices({'data'=>[{'id'=>1,'currency'=>'EUR','price'=>{'total'=>123.45}}]},%w[1 2])
  check(prices == {'1'=>12345,'2'=>nil},'Booking mapping')
  begin
    demo.booking_prices({'data'=>[], 'next_page'=>'token'},%w[1])
    raise 'Partial response accepted'
  rescue RuntimeError => e
    raise unless e.message == 'Incomplete Booking.com result'
  end
  # Run both live quote adapters through their normal request builders with fixture replies.
  ENV['SERPAPI_KEY'] = ENV['BOOKING_TOKEN'] = ENV['BOOKING_AFFILIATE_ID'] = 'fixture'
  google = Provider.new('google','nl')
  google.define_singleton_method(:request) do |uri,_|
    params = URI.decode_www_form(uri.query).to_h
    check(params.values_at('check_in_date','check_out_date','adults','currency','gl','property_token') ==
      [date.iso8601,(date+2).iso8601,'4','EUR','nl',jobs.first['listing']],'Google Hotels itinerary')
    {'property_token'=>params.fetch('property_token'),'total_rate'=>{'extracted_after_taxes_fees'=>125.50}}
  end
  check(google.fetch([jobs.first]) == {jobs.first['listing']=>12550},'Google stay total')
  booking = Provider.new('booking-sandbox','nl')
  booking.define_singleton_method(:request) do |uri,req|
    body = JSON.parse(req.body)
    check(uri.host == 'demandapi-sandbox.booking.com' && body['accommodations'].sort == [1,2] &&
      body['guests'] == {'number_of_adults'=>4,'number_of_rooms'=>1} &&
      body.values_at('checkin','checkout','currency','booker') ==
        [date.iso8601,(date+2).iso8601,'EUR',{'country'=>'nl','platform'=>'desktop'}],'Booking search')
    {'data'=>[{'id'=>2,'currency'=>'EUR','price'=>{'total'=>91.50}}]}
  end
  check(booking.fetch(jobs) == {'1'=>nil,'2'=>9150},'Booking fixture')
  # Exercise the worker against a throttled provider and a fresh store connection.
  error_response = Net::HTTPTooManyRequests.new('1.1','429','rate limited')
  error_response['Retry-After'] = '300'
  demo.define_singleton_method(:fetch) { |_| raise Provider::HTTPError.new(error_response) }
  db.plan(keys,'demo',Time.now.utc.to_date,Time.now.to_i)
  before = db.sql('SELECT count(*) AS n FROM observation')
  check(!ingest(db,demo,1,0,1),'expected a failed attempt')
  restarted = Store.new(path)
  quota = restarted.sql('SELECT * FROM quota').first
  check(quota['used'] == 1 && quota['resume_at'] >= Time.now.to_i+299,'lost persisted cooldown')
  ingest(restarted,demo,1,0,1)
  check(restarted.sql('SELECT count(*) AS n FROM observation') == before,'error produced an observation')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'incomplete.sqlite3')
  db = Store.new(path)
  time = Time.now.utc
  db.plan({'alder'=>'1'},'google/nl/desktop/EUR/one-room',time.to_date,time.to_i)
  jobs = db.batch(time.to_date,time.to_i,1)
  db.record(jobs,{'1'=>12345},time.to_i-3600)
  id = jobs.first.fetch('id')
  db.sql("UPDATE stay SET due=0 WHERE id=#{id}")
  google = Provider.new('google','nl')
  google.define_singleton_method(:request) do |uri,_|
    {'property_token'=>URI.decode_www_form(uri.query).to_h.fetch('property_token'),
     'prices'=>[], 'featured_prices'=>{}}
  end
  check(!ingest(db,google,1,0,10),'malformed Google response accepted as no offer')
  reopened = Store.new(path)
  quotes = reopened.sql("SELECT total_cents FROM observation WHERE stay_id=#{id}")
  check(quotes == [{'total_cents'=>12345}],'incomplete response changed the last quote')
  check(reopened.sql('SELECT used FROM quota').first['used'] == 1,'incomplete response did not consume quota')
  check(reopened.sql("SELECT failures FROM stay WHERE id=#{id}").first['failures'] == 1,'incomplete response did not schedule retry')

  google.define_singleton_method(:request) do |uri,_|
    {'property_token'=>URI.decode_www_form(uri.query).to_h.fetch('property_token'),
     'search_metadata'=>{'status'=>'Success'}, 'prices'=>[], 'featured_prices'=>[]}
  end
  check(google.fetch(jobs) == {'1'=>nil},'confirmed no-offer response was rejected')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'coverage.sqlite3')
  db = Store.new(path)
  date = Time.now.utc.to_date
  now = Time.now.to_i
  keys = {'alder'=>'1','birch'=>'2'}
  db.plan(keys,'demo',date,now-7200)
  first = db.batch(date,now,1,prefer_refresh: true)
  check(first.size == 1, 'reserved turn must fall back when all stays are unseen')
  peers = db.batch(date,now,10)
  db.record(peers,peers.to_h { |job| [job['listing'],job['id'] == first.first['id'] ? nil : 12000] },now-3600)
  target = first.first.fetch('id')
  db.sql("UPDATE stay SET due=#{now-1} WHERE id=#{target}")
  check(db.batch(date,now,1).first['id'] != target,'expected initial survey backlog')
  check(db.batch(date,now,1,prefer_refresh: true).first['id'] == target,'overdue refresh starved')
  before = Store.new(path, readonly: true).coverage(date,now)
  check(before.sum { |r| r['planned'] } == 40880 && before.sum { |r| r['observed'] } == 2 &&
    before.sum { |r| r['no_offer'] } == 1,'incorrect initial coverage')
  demo = Provider.new('demo','nl')
  3.times { ingest(Store.new(path),demo,1,0,4) }
  check(db.sql("SELECT count(*) AS n FROM observation WHERE stay_id=#{target}").first['n'] == 1,
    'refresh ran before its reserved turn')
  ingest(Store.new(path),demo,1,0,4)
  check(db.sql("SELECT count(*) AS n FROM observation WHERE stay_id=#{target}").first['n'] == 2,
    'reserved turn lost across restarts')
  ingest(db,demo,1,0,4)
  check(db.sql('SELECT used FROM quota').first['used'] == 4,'rotation bypassed budget')
  # Remove a preset and roll forward. History outside the active window stays in the database.
  db.plan({'alder'=>'1'},'demo',date+1,now+86400)
  after = db.coverage(date+1,now+86400)
  check(after.size == 1 && after.first.values_at('property_id','planned','observed') ==
    ['alder',20440,0],'inactive or expired stays leaked into coverage')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'cadence.sqlite3')
  db = Store.new(path)
  date = Date.new(2027,1,1)
  noon = Time.utc(2027,1,1,12).to_i
  keys = {'alder'=>'1'}
  db.plan(keys,'demo',date,noon)

  # Check each boundary from noon UTC, including a no-offer, fractional-hour
  # one-night factors, and a long interval that crosses two boundaries.
  cases = [
    [180, 4, 2, 14*86400],
    [91, 4, 2, 7*86400],
    [31, 4, 2, 3*86400],
    [8, 4, 2, 86400],
    [7, 4, 2, 86400],
    [91, 7, 7, 61*86400 - 43200],
    [8, 1, 1, 198_720],
    [180, 1, 1, 198_720 * 14],
    [8, 2, 1, 124_200]
  ]
  cases.each do |lead, guests, nights, elapsed|
    job = db.sql("SELECT id,arrival,'1' AS listing FROM stay WHERE arrival='#{date+lead}'
                  AND guests=#{guests} AND nights=#{nights}").fetch(0)
    db.record([job],{'1'=>nil},noon)
    actual = db.sql("SELECT due FROM stay WHERE id=#{job['id']}").first['due']
    check(actual == noon+elapsed,"incorrect refresh for #{lead} days, #{guests} adults, #{nights} nights")
  end

  # Simulate previously persisted deadlines, including a provider retry.
  due = noon+100*86400
  db.sql("UPDATE stay SET due=#{due} WHERE arrival='#{date+8}' AND guests=4 AND nights=2;
          UPDATE stay SET due=#{due},failures=1 WHERE arrival='#{date+7}' AND guests=4 AND nights=2")
  restarted = Store.new(path)
  restarted.plan(keys,'demo',date+1,noon+43200)
  rows = restarted.sql("SELECT due,failures FROM stay WHERE arrival BETWEEN '#{date+7}' AND '#{date+8}'
                        AND guests=4 AND nights=2 ORDER BY arrival")
  check(rows.map { |r| r.values_at('due','failures') } == [[due,1],[noon+86400,0]],
    'rollover failed to repair legacy deadlines or disturbed retry backoff')

  # A populated database may carry an older view; reopening must reinstall the
  # current whole-second cadence. This stay uses a fractional-hour factor.
  db.sql("DROP VIEW refresh_schedule; CREATE VIEW refresh_schedule AS
          SELECT id AS stay_id, 0 AS due FROM stay;")
  fixed = Store.new(path)
  job = fixed.sql("SELECT id,arrival,'1' AS listing FROM stay WHERE arrival='#{date+8}'
                   AND guests=3 AND nights=1").fetch(0)
  fixed.record([job],{'1'=>nil},noon)
  actual = fixed.sql("SELECT due FROM stay WHERE id=#{job['id']}").first['due']
  check(actual == noon+173_880,'stale refresh view survived a writable reopen')
end
Dir.mktmpdir do |dir|
  db = Store.new(File.join(dir,'planning.sqlite3'))
  date = Date.new(2028,2,28)
  now = Time.utc(2028,2,28).to_i
  keys = {'alder'=>'1'}
  check(db.plan(keys,'demo',date,now) == 20440, 'initial planning count')
  # A fully planned arrival must never enter the insert path again.
  db.sql("CREATE TRIGGER protect_complete_day BEFORE INSERT ON stay
          WHEN NEW.arrival='#{date}' AND NEW.property_id='alder'
          BEGIN SELECT RAISE(ABORT,'attempted to recreate a complete day'); END;")
  check(db.plan(keys,'demo',date,now) == 0, 'same-day restart count')

  # Restore an interior gap in a leap-day schedule alongside a previously observed stay.
  tomorrow = date+1
  job = db.sql("SELECT id,arrival,'1' AS listing FROM stay WHERE arrival='#{tomorrow}'
                AND guests=4 AND nights=2").first
  db.record([job],{'1'=>12345},now)
  retry_at = now+3600
  db.sql("UPDATE stay SET due=#{retry_at}, failures=1 WHERE id=#{job['id']};
          DELETE FROM stay WHERE arrival='#{tomorrow}' AND guests=8 AND nights=7;")
  check(db.plan(keys,'demo',date,now) == 1, 'interior gap repair')
  saved = db.sql("SELECT due,failures,total_cents FROM stay JOIN observation ON stay.id=stay_id
                  WHERE stay.id=#{job['id']}").first
  check(saved.values_at('due','failures','total_cents') == [retry_at,1,12345], 'gap repair disturbed history or retry')
  both = keys.merge('birch'=>'2')
  check(db.plan(both,'demo',date+3,now+3*86400) == 3*56 + 20440, 'downtime and new property')
  check(db.plan(keys,'demo',date+4,now+4*86400) == 56, 'inactive listing extended')
  check(db.plan(both,'demo',date+4,now+4*86400) == 56, 'reactivation missed a date')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'idle.sqlite3')
  db = Store.new(path)
  start = Time.utc(2027,1,1,23,50)
  midnight = Time.utc(2027,1,2).to_i
  keys = {'alder'=>'1'}
  file = File.join(dir,'properties.json')
  File.write(file,JSON.generate(keys))
  db.plan(keys,'demo/nl/desktop/EUR/one-room',start.to_date,start.to_i)
  # Exhausted today; a persisted cooldown also extends five minutes into tomorrow.
  db.sql("UPDATE quota SET day='2027-01-01', used=1, resume_at=#{midnight+300}")
  # Run the continuous command with a process-local clock so an overnight wait is instantaneous.
  worker = <<~'RUBY'
    require_relative 'inntrace'
    clock = Time.utc(2027,1,1,23,50)
    sleeps = 0
    Time.define_singleton_method(:now) { clock }
    define_singleton_method(:sleep) do |seconds|
      sleeps += 1
      raise 'Unexpected repeated polling' if sleeps > 3
      clock += seconds
      puts "test wake #{clock.to_i}"
      exit if clock >= Time.utc(2027,1,3)
    end
    run(['work'])
  RUBY
  env = {'INNTRACE_DB'=>path,'INNTRACE_PROVIDER'=>'demo','INNTRACE_PROPERTIES'=>file,
         'INNTRACE_MARKET'=>'nl','INNTRACE_DAILY_REQUESTS'=>'1','INNTRACE_SPACING'=>'0'}
  out, err, status = Open3.capture3(env,RbConfig.ruby,'-e',worker,chdir: ROOT)
  check(status.success?,err)
  wakes = out.scan(/^test wake (\d+)$/).flatten.map(&:to_i)
  check(wakes == [midnight,midnight+300,midnight+86400],'worker polled during quota or cooldown wait')
  check(db.sql('SELECT DISTINCT observed FROM observation') == [{'observed'=>midnight+300}],
    'worker did not resume at the cooldown deadline')
  check(db.sql('SELECT count(*) AS n FROM stay').first['n'] == 20440+56,'missed midnight planning')

  # With spare quota, wait for the nearest active in-window stay.
  today = Time.now.utc.to_date
  now = Time.now.to_i
  db.plan(keys,'demo/nl/desktop/EUR/one-room',today,now)
  db.sql("UPDATE quota SET day='',used=0,resume_at=0; UPDATE stay SET due=#{now+172800};")
  expected = [now+120,Time.utc(today.year,today.month,today.day).to_i+86400].min
  db.sql("UPDATE stay SET due=#{now+120} WHERE arrival='#{today}' AND guests=4 AND nights=2")
  wake = nil
  ingest(db,Provider.new('demo','nl'),1,0,10) { |at,reason| wake=[at,reason] }
  check(wake == [expected,'no stays due'],'idle worker missed the nearest stay or planning boundary')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'outage.sqlite3')
  db = Store.new(path)
  start = Time.utc(2027,1,1,12)
  db.plan({'alder'=>'1'},'demo',start.to_date,start.to_i)
  # Retry each time with a fresh itinerary and store connection.
  now = start.to_i
  [60,120,240,480,960,1920,3600,3600].each do |expected|
    db = Store.new(path)
    batch = db.batch(start.to_date,now,1)
    check(batch.first['failures'].zero?, 'expected a different itinerary')
    delay = db.retry_batch(batch,now,shared: true,retry_after: 0)
    check(delay == expected && db.sql('SELECT resume_at FROM quota').first['resume_at'] == now+expected,
      'provider backoff lost across batches or restarts')
    now += delay
  end
  batch = db.batch(start.to_date,now,1)
  check(db.retry_batch(batch,now,shared: true,retry_after: 7200) == 7200,'Retry-After truncated to local cap')
  now += 7200
  db.record(db.batch(start.to_date,now,1),{'1'=>nil},now)
  check(db.sql('SELECT * FROM provider_backoff').empty?, 'successful no-offer response did not reset backoff')
  batch = db.batch(start.to_date,now,1)
  delay = db.retry_batch(batch,now,shared: false,retry_after: 0)
  check(delay == 60 && db.sql('SELECT resume_at FROM quota').first['resume_at'] == now,
    'itinerary failure blocked other stays')
  check(db.retry_batch(db.batch(start.to_date,now,1),now,shared: true,retry_after: 0) == 60,
    'next outage inherited old backoff')
end
check(Provider.shared_failure?(Net::OpenTimeout.new), 'connection timeout should trigger a provider wait')
check(Provider.shared_failure?(Provider::HTTPError.new(Net::HTTPBadGateway.new('1.1','502','bad gateway'))),
  'upstream server failure should trigger a provider wait')
check(!Provider.shared_failure?(Provider::HTTPError.new(Net::HTTPBadRequest.new('1.1','400','bad request'))),
  'bad itinerary incorrectly classified as an outage')
Dir.mktmpdir do |dir|
  path = File.join(dir,'spacing.sqlite3')
  worker = <<~'RUBY'
    require_relative 'inntrace'
    overnight = ARGV.first == 'overnight'
    clock = overnight ? Time.utc(2027,1,1,23,59,58) : Time.utc(2027,1,1,12) + 0.75
    expected_sleeps = overnight ? [2] : [5.25, 5]
    Time.define_singleton_method(:now) { clock }
    define_singleton_method(:sleep) do |seconds|
      raise "Unexpected spacing delay: #{seconds}" unless seconds == expected_sleeps.shift
      clock += seconds
    end
    run(['ingest','3'])
    run(['ingest','3']) unless overnight # A new run must respect persisted spacing.
    raise 'A spacing wait was skipped' unless expected_sleeps.empty?
  RUBY
  env = {'INNTRACE_DB'=>path,'INNTRACE_PROVIDER'=>'demo','INNTRACE_MARKET'=>'nl',
         'INNTRACE_PROPERTIES'=>File.join(ROOT,'properties.example.json'),
         'INNTRACE_DAILY_REQUESTS'=>'10','INNTRACE_SPACING'=>'5'}
  out, err, status = Open3.capture3(env,RbConfig.ruby,'-e',worker,chdir: ROOT)
  check(status.success?,err)
  check(out.scan(/^Observed /).size == 3,'bounded ingest did not honor the request limit or persisted spacing')
  db = Store.new(path, readonly: true)
  check(db.sql('SELECT used, resume_at FROM quota').first.values_at('used','resume_at') ==
    [3,Time.utc(2027,1,1,12).to_i+16],'spacing deadline or reserved quota lost')

  overnight_path = File.join(dir,'overnight.sqlite3')
  out, err, status = Open3.capture3(env.merge('INNTRACE_DB'=>overnight_path),
    RbConfig.ruby,'-e',worker,'overnight',chdir: ROOT)
  check(status.success?,err)
  check(out.scan(/^Observed /).size == 1,'bounded ingest continued beyond its planned UTC day')
  overnight_db = Store.new(overnight_path, readonly: true)
  check(overnight_db.sql('SELECT day, used, resume_at FROM quota').first.values_at('day','used','resume_at') ==
    ['2027-01-01',1,Time.utc(2027,1,2).to_i+3],'midnight changed a persisted spacing deadline or quota')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'percentiles.sqlite3')
  db = Store.new(path)
  date = Date.new(2027,1,1)
  now = Time.utc(2027,1,1).to_i
  db.plan({'alder'=>'1','birch'=>'2','cedar'=>'3','dogwood'=>'4'},'demo',date,now)
  [12499,12500,12501].each_with_index do |middle, offset|
    jobs = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                   WHERE s.arrival=#{db.literal(date+offset)} AND s.guests=4 AND s.nights=2")
    db.record(jobs,{'1'=>10000,'2'=>middle,'3'=>13000,'4'=>99000},now)
    unavailable = jobs.find { |job| job['listing'] == '4' }
    db.record([unavailable],{'4'=>nil},now+1)
  end
  env = {'INNTRACE_DB'=>path,'INNTRACE_PROVIDER'=>'booking','BOOKING_TOKEN'=>nil,'BOOKING_AFFILIATE_ID'=>nil}
  out, err, status = Open3.capture3(env,RbConfig.ruby,File.join(ROOT,'inntrace.rb'),'query',
    date.iso8601,(date+2).iso8601,'4','2','alder','birch','cedar','dogwood')
  check(status.success?,err)
  check(JSON.parse(out).map { |r| r.values_at('available_properties','p40_eur','p50_eur','selected_eur') } ==
    [[3,119.99,124.99,119.99],[3,120,125,125],[3,120.01,125.01,125.01]],
    'odd-sample percentile selection rounded the threshold or included an unavailable property')

  arrival = date+3
  jobs = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                 WHERE s.arrival=#{db.literal(arrival)} AND s.guests=4 AND s.nights=2 AND p.listing IN ('1','2')")
  base = 2**53
  db.record(jobs,{'1'=>base,'2'=>base+4999},now)
  out, err, status = Open3.capture3(env,RbConfig.ruby,File.join(ROOT,'inntrace.rb'),'query',
    arrival.iso8601,arrival.iso8601,'4','2','alder','birch')
  check(status.success?,err)
  row = JSON.parse(out).fetch(0)
  check(row['selected_eur'] == row['p40_eur'] && row['p40_eur'] < row['p50_eur'],
    'floating-point cancellation changed the percentile selection')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'history.sqlite3')
  db = Store.new(path)
  date = Date.new(2026,1,1)
  start = Time.utc(2026,1,1).to_i
  key = "Ada's Inn"
  db.plan({key=>'1','birch'=>'2'},'demo',date,start)
  batch = db.batch(date,start,10)
  [nil,nil,20000,20000,19525,nil,19525,19525].each_with_index do |cents,i|
    db.record(batch,{'1'=>cents,'2'=>55500},start+i)
  end
  db.plan({'birch'=>'2'},'demo',date+1,start+86400)
  env = {'INNTRACE_DB'=>path}
  cli = [RbConfig.ruby,File.join(ROOT,'inntrace.rb'),'history',key,date.iso8601]
  out, err, status = Open3.capture3(env,*cli,'4','2')
  check(status.success?,err)
  rows = JSON.parse(out)
  expected = [
    ['no_offer',nil,nil,2], ['priced',200.0,nil,2], ['priced',195.25,-4.75,1],
    ['no_offer',nil,nil,1], ['priced',195.25,nil,2]
  ]
  check(rows.map { |r| r.values_at('availability','total_eur','change_eur','checks') } == expected,
    'history mixed stays, lost an availability transition, or counted repeated quotes incorrectly')
  check(rows.last.values_at('first_seen_utc','last_confirmed_utc') ==
    ['2026-01-01 00:00:06','2026-01-01 00:00:07'],'incorrect confirmation times')
  out, err, status = Open3.capture3(env,*cli,'3','2')
  check(status.success? && JSON.parse(out) == [],"unobserved stay history: #{err}")
end
Dir.mktmpdir do |dir|
  db = Store.new(File.join(dir,'nightly.sqlite3'))
  date = Date.new(2026,12,1)
  now = Time.utc(2026,12,1).to_i
  db.plan({'alder'=>'1','birch'=>'2'},'demo',date,now)
  arrivals = [date.iso8601,(date+1).iso8601]
  stays = db.sql("SELECT s.id,s.arrival,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                  WHERE s.arrival IN ('#{arrivals.join("','")}') AND s.guests=2 AND s.nights=1")
  job = ->(arrival,listing) { stays.find { |r| r['arrival']==arrival && r['listing']==listing } }
  # Successive timestamps: the latest one-night observation wins, and a later
  # no-offer supersedes an earlier price so that property drops out of that arrival.
  db.record([job.call(date.iso8601,'1')],{'1'=>9000},now)
  db.record([job.call(date.iso8601,'2')],{'2'=>8000},now)
  db.record([job.call(date.iso8601,'2')],{'2'=>8500},now+1)
  db.record([job.call(date.iso8601,'1')],{'1'=>nil},now+2)
  db.record([job.call((date+1).iso8601,'1')],{'1'=>7000},now)
  db.record([job.call((date+1).iso8601,'2')],{'2'=>6000},now)
  db.record([job.call((date+1).iso8601,'2')],{'2'=>nil},now+1)
  db.record([job.call((date+1).iso8601,'2')],{'2'=>6100},now+2)
  # A multi-night stay for the same arrival/guests must not leak into nightly.
  multi = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                  WHERE s.arrival='#{date.iso8601}' AND s.guests=2 AND s.nights=2 AND p.listing='1'").first
  db.record([multi],{'1'=>18000},now)
  fmt = ->(ts) { Time.at(ts).utc.strftime('%Y-%m-%d %H:%M:%S') }
  rows = db.nightly(['alder','birch'],date,date+1,2).sort_by { |r| [r['arrival'],r['property_id']] }
  expected = [
    ['birch',date.iso8601,8500,fmt.call(now+1)],
    ['alder',(date+1).iso8601,7000,fmt.call(now)],
    ['birch',(date+1).iso8601,6100,fmt.call(now+2)]
  ]
  check(rows.map { |r| [r['property_id'],r['arrival'],r['total_cents'],r['observed_utc']] } == expected,
    'nightly did not select the latest priced one-night total, kept a no-offer, or included a multi-night stay')
end
Dir.mktmpdir do |dir|
  db = Store.new(File.join(dir,'changes.sqlite3'))
  date = Date.new(2026,12,1)
  now = Time.utc(2026,12,1).to_i
  db.plan({'alder'=>'1'},'demo',date,now)
  job = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                WHERE s.arrival='#{date.iso8601}' AND s.guests=4 AND s.nights=2 AND p.listing='1'").first
  [20000,20000,20000,19525,nil,nil,19525,19525].each_with_index do |cents,i|
    db.record([job],{'1'=>cents},now+i)
  end
  fmt = ->(ts) { Time.at(ts).utc.strftime('%Y-%m-%d %H:%M:%S') }
  rows = db.changes('alder',date,4,2)
  expected = [
    [fmt.call(now),nil,20000,nil],
    [fmt.call(now+3),20000,19525,-475],
    [fmt.call(now+4),19525,nil,nil],
    [fmt.call(now+6),nil,19525,nil]
  ]
  check(rows.map { |r| [r['observed_utc'],r['prior_cents'],r['total_cents'],r['change_cents']] } == expected,
    'changes lost a transition, repeated a duplicate price, or miscomputed change_cents')
  check(db.changes('alder',date,3,2) == [],'changes returned rows for an unobserved stay')
end
Dir.mktmpdir do |dir|
  db = Store.new(File.join(dir,'presets.sqlite3'))
  # The report uses the caller's UTC window, not SQLite's own clock.
  date = Date.new(2026,12,1)
  now = Time.utc(2026,12,1).to_i
  db.plan({'alder'=>'1','birch'=>'2'},'demo',date,now)
  by_id = db.presets(date).to_h { |r| [r['id'],r] }
  check(by_id['alder'].values_at('listing','active','planned','observed') == ['1',1,20440,0] &&
        by_id['birch'].values_at('listing','active','planned','observed') == ['2',1,20440,0],
    'presets did not list configured properties with their full plans')
  check(db.presets(date+365).all? { |r| r['planned'] == 0 && r['observed'] == 0 },
    'presets used SQLite now instead of the supplied UTC window')
  job = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                WHERE s.arrival='#{date.iso8601}' AND s.guests=1 AND s.nights=1 AND p.listing='1'").first
  db.record([job],{'1'=>9500},now)
  by_id = db.presets(date).to_h { |r| [r['id'],r] }
  check(by_id['alder'].values_at('planned','observed') == [20440,1] &&
        by_id['birch'].values_at('planned','observed') == [20440,0],
    'presets observed count did not track a recorded observation')
  db.plan({'birch'=>'2'},'demo',date+1,now+86400)
  by_id = db.presets(date).to_h { |r| [r['id'],r] }
  check(by_id['alder']['active'] == 0 && by_id['birch']['active'] == 1,
    'presets active flags did not follow replanning')
end
Dir.mktmpdir do |dir|
  check(Provider.supported.frozen? && Provider.supported == %w[demo booking booking-sandbox google],
    'Provider.supported is not the frozen provider list')
  check(Provider.new('demo','nl').credentials?,'demo provider should always report credentials')
  saved = {'BOOKING_TOKEN'=>ENV['BOOKING_TOKEN'],'BOOKING_AFFILIATE_ID'=>ENV['BOOKING_AFFILIATE_ID']}
  begin
    ENV['BOOKING_TOKEN'] = 'secret-token-value'
    ENV['BOOKING_AFFILIATE_ID'] = ''
    info = Provider.new('booking','nl').describe
    check(info['name'] == 'booking' && info['market'] == 'nl' && info.key?('credentials'),
      'Provider#describe missing name, market or credentials')
    creds = info['credentials']
    check(creds['BOOKING_TOKEN'] == true && creds['BOOKING_AFFILIATE_ID'] == false,
      'Provider#describe did not report token presence and affiliate absence')
    check(!JSON.generate(info).include?('secret-token-value'),'Provider#describe leaked a credential value')
    check(!Provider.new('booking','nl').credentials?,'booking without an affiliate id reported ready')
    ENV['BOOKING_AFFILIATE_ID'] = 'aff-id'
    check(Provider.new('booking','nl').credentials?,'booking with both credentials reported unready')
  ensure
    saved.each { |k,v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end
end
Dir.mktmpdir do |dir|
  provider = Provider.new('demo','nl')
  payload = {'data'=>[{'id'=>1,'currency'=>'EUR','price'=>{'total'=>123.45}}]}
  gzipped = Zlib.gzip(JSON.generate(payload))
  current = nil
  original_start = Net::HTTP.method(:start)
  Net::HTTP.define_singleton_method(:start) do |*_args,&block|
    http = Object.new
    http.define_singleton_method(:request) { |_req| current }
    block.call(http)
  end
  begin
    gzip_response = Net::HTTPOK.new('1.1','200','OK')
    gzip_response['Content-Encoding'] = 'gzip'
    gzip_response.instance_variable_set(:@read, true)
    gzip_response.instance_variable_set(:@body, gzipped)
    current = gzip_response
    uri = URI('https://example.test/search')
    decoded = provider.request(uri,Net::HTTP::Get.new(uri))
    check(decoded == JSON.parse(JSON.generate(payload),decimal_class: BigDecimal),
      'gzip response body was not decoded to the JSON payload')
    empty = Net::HTTPOK.new('1.1','200','OK')
    empty.instance_variable_set(:@read, true)
    empty.instance_variable_set(:@body, '')
    current = empty
    begin
      provider.request(uri,Net::HTTP::Get.new(uri))
      raise 'empty response body accepted'
    rescue RuntimeError => e
      raise unless e.message == 'Provider returned a non-JSON response'
    end
    junk = Net::HTTPOK.new('1.1','200','OK')
    junk.instance_variable_set(:@read, true)
    junk.instance_variable_set(:@body, 'not json')
    current = junk
    begin
      provider.request(uri,Net::HTTP::Get.new(uri))
      raise 'non-JSON response body accepted'
    rescue RuntimeError => e
      raise unless e.message == 'Provider returned a non-JSON response'
    end
  ensure
    Net::HTTP.define_singleton_method(:start) { |*args,&block| original_start.call(*args,&block) }
  end
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'migrate.sqlite3')
  db = Store.new(path)
  date = Date.new(2026,12,1)
  now = Time.utc(2026,12,1).to_i
  db.plan({'alder'=>'1'},'demo',date,now)
  job = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                WHERE s.arrival='#{date.iso8601}' AND s.guests=4 AND s.nights=2 AND p.listing='1'").first
  db.record([job],{'1'=>12345},now)
  reopened = Store.new(path)
  check(reopened.sql('PRAGMA user_version').first['user_version'] > 0,
    'schema user_version was not stamped on a populated database')
  check(reopened.sql("SELECT total_cents FROM observation WHERE stay_id=#{job['id']}").first['total_cents'] == 12345,
    'reopen lost a recorded observation')
  check(reopened.sql('SELECT count(*) AS n FROM stay').first['n'] == 20440,'reopen lost planned stays')
  check(File.read(File.join(ROOT,'sql/schema.sql')).include?("PRAGMA user_version = #{Store::SCHEMA_VERSION};"),
    'schema.sql and Store::SCHEMA_VERSION disagree')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'cli.sqlite3')
  db = Store.new(path)
  date = Date.new(2026,12,1)
  now = Time.utc(2026,12,1).to_i
  db.plan({'demo-alder'=>'1','demo-birch'=>'2'},'demo/nl/desktop/EUR/one-room',date,now)
  nights1 = db.sql("SELECT s.id,p.listing,s.arrival,s.guests,s.nights,s.failures
                    FROM stay s JOIN property p ON p.id=s.property_id
                    WHERE s.arrival='#{date}' AND s.guests=4 AND s.nights=1")
  alder = nights1.find { |j| j['listing'] == '1' }
  birch = nights1.find { |j| j['listing'] == '2' }
  [12000,12000,13000,nil,13000].each_with_index { |cents, i| db.record([alder],{'1'=>cents},now+i) }
  db.record([birch],{'2'=>9900},now)

  env = {'INNTRACE_DB'=>path}
  cli = [RbConfig.ruby, File.join(ROOT,'inntrace.rb')]
  out, err, status = Open3.capture3(env, *cli, 'providers')
  check(status.success? && JSON.parse(out) == %w[demo booking booking-sandbox google], "providers command: #{err}")
  out, err, status = Open3.capture3(env, *cli, 'presets')
  check(status.success?, "presets command: #{err}")
  check(JSON.parse(out).map { |r| r.values_at('id','active') } == [['demo-alder',1],['demo-birch',1]], 'presets ids')
  out, err, status = Open3.capture3(env, *cli, 'audit')
  check(status.success? && JSON.parse(out)['schema_version'] == Store::SCHEMA_VERSION, "audit command: #{err}")
  out, err, status = Open3.capture3(env, *cli, 'nightly', date.iso8601, date.iso8601, '4', 'demo-alder', 'demo-birch')
  check(status.success?, "nightly command: #{err}")
  check(JSON.parse(out).map { |r| r.values_at('property_id','total_cents') } ==
    [['demo-alder',13000],['demo-birch',9900]], 'nightly latest one-night totals')
  out, err, status = Open3.capture3(env, *cli, 'changes', 'demo-alder', date.iso8601, '4', '1')
  check(status.success?, "changes command: #{err}")
  check(JSON.parse(out).map { |r| r.values_at('total_cents','change_cents') } ==
    [[12000,nil],[13000,1000],[nil,nil],[13000,nil]], 'changes events')
  out, err, status = Open3.capture3(env, *cli, 'nightly', date.iso8601, date.iso8601, '4')
  check(!status.success? && err.include?('Supply at least one property key'), 'nightly accepted no property')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'hardening.sqlite3')
  db = Store.new(path)
  date = Time.now.utc.to_date
  now = Time.now.to_i
  keys = {'alder'=>'1','birch'=>'2'}
  db.plan(keys,'demo',date,now)
  before = db.sql('SELECT count(*) AS n FROM stay').first['n']
  begin
    db.plan({'alder'=>'1','birch'=>'1'},'demo',date,now)
    raise 'duplicate listing accepted'
  rescue RuntimeError => e
    raise unless e.message.include?('Each listing ID')
  end
  begin
    db.plan(keys,'demo',"#{date.iso8601}'; DROP TABLE stay; --",now)
    raise 'malformed plan date accepted'
  rescue Date::Error
    # Date.iso8601 rejects the injected text before it can reach SQLite.
  end
  check(db.sql('SELECT count(*) AS n FROM stay').first['n'] == before,'invalid plan changed the queue')
  first = db.batch(date,now,1).first
  db.record([first],{first['listing']=>10000},now)
  begin
    db.record([first],{first['listing']=>10000.5},now)
    raise 'fractional cents accepted'
  rescue RuntimeError => e
    raise unless e.message == 'Invalid stay price'
  end
  check(db.sql("SELECT count(*) AS n FROM observation WHERE stay_id=#{first['id']}").first['n'] == 1,
    'fractional cents wrote an observation')
  db.record([first],{first['listing']=>11000},now)
  rows = db.sql("SELECT observed,total_cents FROM observation WHERE stay_id=#{first['id']} ORDER BY observed")
  check(rows.map { |r| r.values_at('observed','total_cents') } == [[now,10000],[now+1,11000]],
    'same-second refresh overwrote or lost an observation')
  chosen = db.sql("SELECT s.id,p.listing FROM stay s JOIN property p ON p.id=s.property_id
                   WHERE s.arrival=#{db.literal(date+1)} AND s.guests=1 AND s.nights=1
                     AND p.listing='1'").first
  db.record([chosen],{chosen['listing']=>9000},now-10)
  db.sql("UPDATE stay SET due=0 WHERE id=#{chosen['id']}")
  provider = Provider.new('demo','nl')
  provider.define_singleton_method(:fetch) { |_| {chosen['listing']=>9000.5} }
  check(!ingest(db,provider,1,0,10),'malformed provider result accepted')
  quotes = db.sql("SELECT total_cents FROM observation WHERE stay_id=#{chosen['id']} ORDER BY observed")
  check(quotes == [{'total_cents'=>9000}],'malformed provider result changed the last quote')
  check(db.sql("SELECT failures FROM stay WHERE id=#{chosen['id']}").first['failures'] == 1,
    'malformed provider result did not schedule a retry')
  check(db.sql('SELECT used FROM quota').first['used'] == 1,'malformed provider result did not consume quota')
end
Dir.mktmpdir do |dir|
  path = File.join(dir,'audit.sqlite3')
  db = Store.new(path)
  date = Date.new(2027,4,1)
  now = Time.utc(2027,4,1).to_i
  db.plan({'alder'=>'1','birch'=>'2'},'demo/nl/desktop/EUR/one-room',date,now)
  job = db.batch(date,now,1).first
  db.record([job],{job['listing']=>10000},now)
  clean = db.audit(date,now)
  check(clean['ok'] && clean['issues'].empty?,'clean audit reported an issue')
  check(clean['schema_version'] == Store::SCHEMA_VERSION &&
        clean['counts']['planned_stays'] == 40880 &&
        clean['counts']['observations'] == 1 &&
        clean['counts']['incomplete_arrivals'] == 0,'audit summary omitted collection state')
  victim = db.sql("SELECT s.id FROM stay s WHERE s.property_id='alder'
                   AND s.arrival=#{db.literal(date)} AND s.guests=1 AND s.nights=1").first
  db.sql("DELETE FROM stay WHERE id=#{victim['id']}")
  damaged = db.audit(date,now)
  check(!damaged['ok'] && damaged['counts']['incomplete_arrivals'] == 1 &&
        damaged['issues'].any? { |text| text.include?('missing') },'audit missed a missing stay combination')
  # An orphan observation is visible even if foreign keys were disabled when it was written.
  db.sql("PRAGMA foreign_keys=OFF; INSERT INTO observation(stay_id,observed,total_cents)
          VALUES(999999,#{now+1},5000);")
  orphaned = db.audit(date,now)
  check(orphaned['counts']['orphan_observations'] == 1 && orphaned['foreign_key_violations'] >= 1,
    'audit missed an orphan observation')
  env = {'INNTRACE_DB'=>path,'INNTRACE_PROVIDER'=>'booking',
         'BOOKING_TOKEN'=>nil,'BOOKING_AFFILIATE_ID'=>nil}
  out, err, status = Open3.capture3(env,RbConfig.ruby,File.join(ROOT,'inntrace.rb'),'audit')
  check(status.success?, "audit command: #{err}")
  report = JSON.parse(out)
  check(report['schema_version'] == Store::SCHEMA_VERSION && !report['ok'],
    'audit command lost the database report or required credentials')
end
puts 'All checks passed'

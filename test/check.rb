require 'tmpdir'
require_relative '../inntrace'

def check(condition, message)
  raise message unless condition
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
    check(params.values_at('check_in_date','check_out_date','adults','currency') ==
      [date.iso8601,(date+2).iso8601,'4','EUR'],'Google Hotels itinerary')
    {'property_token'=>params.fetch('property_token'),'total_rate'=>{'extracted_after_taxes_fees'=>125.50}}
  end
  check(google.fetch([jobs.first]) == {jobs.first['listing']=>12550},'Google stay total')
  booking = Provider.new('booking-sandbox','nl')
  booking.define_singleton_method(:request) do |uri,req|
    body = JSON.parse(req.body)
    check(uri.host == 'demandapi-sandbox.booking.com' && body['accommodations'].sort == [1,2] &&
      body['guests'] == {'number_of_adults'=>4,'number_of_rooms'=>1},'Booking search')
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
puts 'All checks passed'

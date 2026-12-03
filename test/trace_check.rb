require_relative '../inntrace'
require_relative '../lib/competitor_survey'

def assert(condition, message)
  raise message unless condition
end

def fixture(name)
  JSON.parse(File.read(File.join(__dir__, 'fixtures', "#{name}.json")), decimal_class: BigDecimal)
end

def config(providers: {'demo' => {}}, profiles: [{'guests' => [1], 'nights' => [1]}], properties: nil, contracts: {})
  properties ||= {'alder' => providers.keys.to_h { |name| [name, name.start_with?('booking') ? '10004' : '1001'] }}
  TraceConfig.new('providers' => providers, 'profiles' => profiles, 'properties' => properties, 'contracts' => contracts)
end

def stay(id, listing, date, guests, nights)
  {'id' => id, 'listing' => listing, 'arrival' => date.to_s, 'departure' => (date + nights).to_s,
   'guests' => guests, 'nights' => nights}
end

def expect_error(type)
  yield
rescue type
  true
else
  raise "Expected #{type}"
end

def await(message, timeout: 15)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  loop do
    result = yield
    return result if result
    raise message if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.05
  end
end

def count(db, table, filter = 'true')
  db.sql("SELECT count(*) AS n FROM #{table} WHERE #{filter}").first.fetch('n')
end

def fork_engine(path, survey, factory, limit: nil, heartbeat_timeout: nil)
  fork do
    if heartbeat_timeout
      TraceEngine.send(:remove_const, :HEARTBEAT_TIMEOUT)
      TraceEngine.const_set(:HEARTBEAT_TIMEOUT, heartbeat_timeout)
    end
    TraceStore.with_coordinator_lock(path) do |db|
      TraceEngine.new(db, survey, provider_factory: factory).run(limit: limit)
    end
    exit! 0
  end
end

def active_workers(db)
  db.sql("SELECT * FROM worker_health WHERE state IN ('starting','idle','busy') AND pid>0 ORDER BY slot")
end

def execution_directory(workers)
  Dir.glob(File.join(TraceMailbox::ROOT, 'run-*')).find do |path|
    workers.all? { |worker| File.directory?(File.join(path, worker['worker_id'])) }
  end || raise('workers do not share an isolated run directory')
end

def process_running?(pid)
  File.read("/proc/#{pid}/stat").split(') ', 2).last[0] != 'Z'
rescue Errno::ENOENT, Errno::ESRCH
  false
end

def stop_coordinator(pid, signal)
  Process.kill(signal, pid) if process_running?(pid)
  Process.waitpid2(pid).last
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

day = Date.new(2026, 3, 7)
ENV['BOOKING_TOKEN'] = 'fixture-token'
ENV['BOOKING_AFFILIATE_ID'] = '100'
booking = TraceProvider.new('booking-sandbox', 'nl', 'EUR', {})
booking_fixture = fixture('booking_availability')
batch = (10004..10053).map { |id| stay(id, id.to_s, day, 2, 3) }
booking.define_singleton_method(:request) do |uri, req|
  body = JSON.parse(req.body)
  assert(uri.host == 'demandapi-sandbox.booking.com' && uri.path == '/3.3/accommodations/availability', 'Booking v3.3 sandbox endpoint')
  assert(body['accommodations'].size == 50 && body.values_at('checkin', 'checkout', 'currency') ==
    %w[2026-03-07 2026-03-10 EUR], 'Booking batch or itinerary parameters')
  assert(body['guests'] == {'number_of_adults' => 2, 'number_of_rooms' => 1}, 'Booking occupancy')
  assert(req['Authorization'] == 'Bearer fixture-token' && req['X-Affiliate-Id'] == '100', 'Booking authentication headers')
  booking_fixture
end
quotes = booking.observations('stay', batch, Time.now.to_i)
assert(quotes.map { |q| q.values_at('job_id', 'availability', 'amount_minor', 'tax') } ==
  [[10004, 'available', 126052, 'included'], [10005, 'unavailable', nil, 'unknown']], 'Booking total, explicit no-offer or omitted IDs')
booking_fixture['metadata'] = {'next_page' => 'partial'}
expect_error(TraceProvider::InvalidResponse) { booking.observations('stay', batch, Time.now.to_i) }
booking_fixture.delete('metadata')
booking_fixture['data'][0]['recommendation']['products'][0]['number_of_adults'] = 1
expect_error(TraceProvider::InvalidResponse) { booking.observations('stay', batch, Time.now.to_i) }
booking_fixture['data'][0]['recommendation']['products'][0]['number_of_adults'] = 2

ENV['SERPAPI_KEY'] = 'secret-fixture'
expect_error(RuntimeError) { config(providers: {'google' => {}}).validate_live! }
expect_error(RuntimeError) { config(providers: {'google' => {'retention_authorized' => true}}).validate_live! }
config(providers: {'google' => {'retention_authorized' => true, 'daily_requests' => 1, 'monthly_requests' => 1}}).validate_live!
expect_error(RuntimeError) { config(providers: {'booking-search' => {'destination' => 'Amsterdam'}}).validate_live! }
expect_error(RuntimeError) do
  config(providers: {'booking-search' => {'destination' => 'Amsterdam', 'retention_authorized' => true}}).validate_live!
end
config(providers: {'booking-search' => {'destination' => 'Amsterdam', 'retention_authorized' => true,
  'daily_requests' => 1, 'monthly_requests' => 1}}).validate_live!
assert(config.profiles.first.values_at('id', 'market', 'market_language') == ['nl/EUR', 'nl', nil],
  'Omitted market changed the existing profile identity')
assert(config(profiles: [{'market' => 'gb'}, {'market' => {'country' => 'fr'}}]).profiles.map { |p| p['id'] } ==
  %w[gb/EUR fr/EUR], 'Legacy and object country forms did not resolve')
[nil, {'country' => 'NL'}, {'language' => 'en_US'}, {'region' => 'NH'}].each do |market|
  expect_error(RuntimeError) { config(profiles: [{'market' => market}]) }
end
expect_error(RuntimeError) { config(profiles: [{'market' => {'language' => 'en'}}]) }
contract = {'provider' => 'google', 'policy' => {'retention_authorized' => true, 'daily_requests' => 1, 'monthly_requests' => 10}}
contracts = {'account' => contract}
contracted = config(contracts: contracts, providers: {'google' => {'contract' => 'account', 'spacing_seconds' => 10}})
contracted.validate_live!
assert(contracted.providers['google'].values_at('daily_requests', 'monthly_requests', 'spacing_seconds', 'batch_size') ==
  [1, 10, 10, 1], 'Contract, local additions, and adapter defaults did not compose')
expect_error(RuntimeError) { config(contracts: contracts, providers: {'demo' => {'contract' => 'account'}}) }
expect_error(RuntimeError) { config(providers: {'google' => {'contract' => 'missing'}}) }
expect_error(RuntimeError) do
  config(contracts: contracts, providers: {'google' => {'contract' => 'account', 'daily_requests' => 100}})
end
expect_error(RuntimeError) do
  config(contracts: {'bad' => contract.merge('policy' => {'batch_size' => 2})})
end
missing_cap = {'account' => contract.merge('policy' => contract['policy'].reject { |key, _| key == 'monthly_requests' })}
expect_error(RuntimeError) do
  config(contracts: missing_cap, providers: {'google' => {'contract' => 'account'}}).validate_live!
end

google = TraceProvider.new('google', 'nl', 'EUR', {'allow_cache' => false})
google_data = fixture('google_stay')
google.define_singleton_method(:request) do |uri, _|
  params = URI.decode_www_form(uri.query).to_h
  assert(params['no_cache'] == 'true' && params['api_key'] == 'secret-fixture', 'SerpApi no-cache and auth')
  assert(google_data['search_parameters'].all? { |key, value| params[key] == value.to_s }, 'SerpApi dates and scope')
  google_data
end
requested_at = Time.utc(2026, 3, 1, 10).to_i
job = stay(1, 'fixture-property', day, 2, 3)
quote = google.observations('stay', [job], requested_at).first
assert(quote.values_at('amount_minor','tax','cache_state') == [35900,'included','fresh'], 'SerpApi actual whole stay total')
google_data['total_rate']['extracted_after_taxes_fees'] = BigDecimal('359.001')
expect_error(TraceProvider::InvalidResponse) { google.observations('stay', [job], requested_at) }
google_data = fixture('google_stay_malformed')
expect_error(TraceProvider::InvalidResponse) { google.observations('stay', [job], requested_at) }
google_data = fixture('google_stay').reject { |key| key == 'total_rate' }
assert(google.observations('stay', [job], requested_at).empty?, 'Nightly fallback fabricated a multi-night total')
google_data['prices'] = []
assert(google.observations('stay', [job], requested_at).empty?, 'Nightly quote with no total was misclassified as no offer')
google_data.delete('rate_per_night')
assert(google.observations('stay', [job], requested_at).first['availability'] == 'unavailable', 'Explicit Google no offers')
google_data = fixture('google_calendar')
calendar_jobs = (0..2).map { |i| stay(i + 1, 'fixture-property', day + i, 2, 1) }
quotes = google.observations('calendar', calendar_jobs, requested_at + 600)
assert(quotes.map { |q| q.values_at('job_id','amount_minor','cache_state') } == [[1,12100,'cached']],
  'Calendar missing dates or tax semantics; cache was refreshed incorrectly')
expect_error(ArgumentError) { google.observations('calendar', [job], requested_at) }
google_data['prices'].first['currency'] = 'GBP'
expect_error(TraceProvider::InvalidResponse) { google.observations('calendar', calendar_jobs, requested_at) }
google_data['prices'].first['currency'] = 'EUR'
google_data['prices'] << google_data['prices'].first.dup
expect_error(TraceProvider::InvalidResponse) { google.observations('calendar', calendar_jobs, requested_at) }

localized = TraceProvider.new('google', 'nl', 'EUR', {'market_language' => 'en'})
localized_data = fixture('google_stay')
localized.define_singleton_method(:request) do |uri, _|
  params = URI.decode_www_form(uri.query).to_h
  assert(params.values_at('gl', 'hl') == %w[nl en], 'SerpApi did not receive granular market')
  localized_data
end
expect_error(TraceProvider::InvalidResponse) { localized.observations('stay', [job], requested_at) }
localized_data['search_parameters']['hl'] = 'en'
assert(localized.observations('stay', [job], requested_at).one?, 'Explicit market language was not accepted')
localized_data['search_parameters']['hl'] = 'nl'
expect_error(TraceProvider::InvalidResponse) { localized.observations('stay', [job], requested_at) }
localized_data = fixture('google_calendar')
localized_data['search_parameters']['hl'] = 'en'
assert(localized.observations('calendar', calendar_jobs, requested_at).one?, 'Explicit language was lost in the calendar request')

expect_error(RuntimeError) { config(providers: {'booking-search' => {}}) }
assert(config(providers: {'booking-search' => {'destination' => 'Amsterdam'}}).providers['booking-search']
  .values_at('batch_size', 'search_limit', 'max_adults', 'calendar_days') == [50, 25, 30, 0],
  'booking-search adapter defaults')
bar = {'destination' => 'Amsterdam'}
[{'search_limit' => 0}, {'search_limit' => 101}, {'max_adults' => 31}, {'destination' => "Amsterdam\n"}].each do |bad|
  expect_error(RuntimeError) { config(providers: {'booking-search' => bar.merge(bad)}) }
end
expect_error(RuntimeError) { config(providers: {'booking-search' => bar, 'demo' => {'destination' => 'Amsterdam'}}) }
localized_search = config(providers: {'booking-search' => bar},
  profiles: [{'market' => {'country' => 'nl', 'language' => 'en-gb'}}])
assert(localized_search.profiles.first.values_at('id', 'market_language') == ['nl/EUR/en-gb', 'en-gb'],
  'booking-search profile lost its market language')
expect_error(RuntimeError) { config(providers: {'booking-search' => bar, 'demo' => {}},
  profiles: [{'market' => {'language' => 'en'}}]) }

# Malformed configuration documents must fail as configuration errors, not as
# KeyError or an encoding exception raised by a later String operation.
expect_error(RuntimeError) { TraceConfig.new('properties' => {}) }
expect_error(RuntimeError) { TraceConfig.new('providers' => {'demo' => {}}, 'profiles' => [{}]) }
expect_error(RuntimeError) do
  TraceConfig.new(JSON.parse("{\"providers\":{\"demo\":{}},\"profiles\":[{}]," \
    "\"properties\":{\"alder\":{\"demo\":\"\xFF\"}}}".b))
end
expect_error(RuntimeError) do
  TraceConfig.new(JSON.parse("{\"providers\":{\"demo\":{}},\"profiles\":[{\"market\":\"\xFF\"}]," \
    "\"properties\":{\"alder\":{\"demo\":\"1\"}}}".b))
end
Dir.mktmpdir do |dir|
  file = File.join(dir, 'invalid.json')
  File.binwrite(file, "{\"providers\":".b + "\xFF".b + '}')
  previous = ENV['INNTRACE_CONFIG']
  ENV['INNTRACE_CONFIG'] = file
  begin
    expect_error(RuntimeError) { TraceConfig.load(ROOT) }
  ensure
    previous ? ENV['INNTRACE_CONFIG'] = previous : ENV.delete('INNTRACE_CONFIG')
  end
end

search = TraceProvider.new('booking-search', 'nl', 'EUR',
  {'destination' => 'Amsterdam', 'search_limit' => 25, 'allow_cache' => false})
search_data = fixture('serpapi_booking')
search.define_singleton_method(:request) do |uri, _|
  params = URI.decode_www_form(uri.query).to_h
  assert(params.values_at('engine', 'q', 'check_in_date', 'check_out_date', 'adults', 'rooms', 'currency', 'limit') ==
    %w[booking Amsterdam 2026-03-07 2026-03-10 2 1 EUR 25], 'SerpApi Booking.com scope or occupancy')
  assert(params['no_cache'] == 'true' && params['api_key'] == 'secret-fixture', 'SerpApi Booking.com cache or auth')
  search_data
end
search_jobs = [stay(1, '181844', day, 2, 3), stay(2, '181845', day, 2, 3), stay(3, '181846', day, 2, 3)]
quotes = search.observations('stay', search_jobs, requested_at)
assert(quotes.map { |q| q.values_at('job_id', 'amount_minor', 'tax', 'provenance', 'cache_state') } ==
  [[1, 107630, 'excluded', 'serpapi_booking_search', 'fresh']],
  'SerpApi Booking.com whole-stay pre-tax total, unpriced or absent property proved availability')
assert(search.observations('stay', search_jobs, requested_at + 600).first['cache_state'] == 'cached',
  'Booking.com search cache hit was reported as fresh')
expect_error(ArgumentError) { search.observations('stay', [stay(1, '181844', day, 2, 3), stay(2, '181845', day, 4, 3)], requested_at) }
search_data['search_metadata']['status'] = 'Error'
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['search_metadata']['status'] = 'Success'
search_data['search_parameters']['adults'] = 3
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['search_parameters']['adults'] = 2
search_data['search_parameters'].delete('q')
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['search_parameters']['q'] = 'Amsterdam'
search_data['properties'][0]['currency'] = 'USD'
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['properties'][0]['currency'] = 'EUR'
search_data['properties'] << search_data['properties'][0].merge('position' => 9)
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['properties'].pop
localized_search_adapter = TraceProvider.new('booking-search', 'nl', 'EUR',
  {'destination' => 'Amsterdam', 'search_limit' => 25, 'market_language' => 'en-gb', 'allow_cache' => false})
localized_search_data = fixture('serpapi_booking')
localized_search_data['search_parameters']['hl'] = 'en-gb'
localized_search_adapter.define_singleton_method(:request) do |uri, _|
  params = URI.decode_www_form(uri.query).to_h
  assert(params['hl'] == 'en-gb', 'SerpApi Booking.com did not receive the profile language')
  localized_search_data
end
assert(localized_search_adapter.observations('stay', search_jobs, requested_at).one?,
  'Localized Booking.com search was rejected')
localized_search_data['search_parameters']['hl'] = 'en-us'
expect_error(TraceProvider::InvalidResponse) { localized_search_adapter.observations('stay', search_jobs, requested_at) }

# Untrusted timestamps and nested price objects must be rejected as invalid
# responses. They must not leak ArgumentError, NoMethodError or KeyError.
search_data['search_metadata']['created_at'] = "\xFF".b.force_encoding('UTF-8')
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['search_metadata']['created_at'] = '2026-13-45 99:99:99 UTC'
expect_error(TraceProvider::InvalidResponse) { search.observations('stay', search_jobs, requested_at) }
search_data['search_metadata']['created_at'] = '2026-03-01 10:00:00 UTC'
original_price = booking_fixture['data'][0]['recommendation']['price']
booking_fixture['data'][0]['recommendation']['price'] = 5
expect_error(TraceProvider::InvalidResponse) { booking.observations('stay', batch, requested_at) }
booking_fixture['data'][0]['recommendation']['price'] = original_price

Dir.mktmpdir do |dir|
  file = File.join(dir, 'competitors.json')
  File.binwrite(file, "{\"alder\":\"https://www.booking.com/hotel/nl/your-competitor.html\"".b + "\xFF".b + '}')
  expect_error(RuntimeError) { CompetitorSurvey.new(nil, 'fixture').load_targets(file) }
  File.binwrite(file, "{\"\xFF\":\"https://www.booking.com/hotel/nl/your-competitor.html\"}".b)
  expect_error(RuntimeError) { CompetitorSurvey.new(nil, 'fixture').load_targets(file) }
  File.write(file, JSON.generate('alder' => 'https:o/www.booking.com/hotel/nl/your-competitor.html'))
  expect_error(RuntimeError) { CompetitorSurvey.new(nil, 'fixture').load_targets(file) }
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'migration.sqlite3')
  time = Time.utc(2028, 2, 28, 12)
  legacy = Store.new(path)
  legacy.plan({'alder' => '1001'}, 'demo/nl/desktop/EUR/one-room', time.to_date, time.to_i)
  original = legacy.batch(time.to_date, time.to_i, 1).first
  legacy.record([original], {'1001' => 10200}, time.to_i)
  legacy.record([original], {'1001' => nil}, time.to_i)
  legacy.sql("UPDATE quota SET day='2028-02-28',used=12,resume_at=#{time.to_i + 60}")
  db = TraceStore.new(path)
  assert(db.schema_version == 3 && count(db, 'itinerary') == 20440, 'v1 migration did not preserve itineraries')
  assert(db.sql('SELECT id,market_language FROM survey_profile') == [{'id' => 'nl/EUR', 'market_language' => nil}],
    'Migration changed the existing market identity')
  historical = TraceReports.new(db, time).history('alder', time.to_date, 4, 2, 'changes')
  assert(historical.map { |q| q.values_at('total_cents','provenance') } == [[10200,'legacy_v1'],[nil,'legacy_v1']],
    'v1 migration changed history')
  assert(db.sql("SELECT daily_used,open_until FROM provider_control").first.values_at('daily_used','open_until') ==
    [12, time.to_i + 60], 'v1 quota or cooldown lost')
  assert(count(TraceStore.new(path), 'quote_observation') == 2, 'migration duplicated history on reopen')
  expect_error(RuntimeError) { db.sql('DELETE FROM quote_observation') }
  assert(db.sql('PRAGMA foreign_key_check').empty?, 'migration broke foreign keys')

  migrated = config(providers: {'demo' => {}, 'booking-sandbox' => {'max_adults' => 1}},
    profiles: [{'guests' => [1,3], 'nights' => [1,4]}])
  tomorrow = time.to_date + 1
  db.plan_survey(migrated, tomorrow, time.to_i + 86_400)
  assert(count(db, 'survey_job', 'active=1') == 2 * 365 * 4 &&
    count(db, 'survey_job', 'active=1 AND supported=0') == 365 * 2, 'rolling/profile dimensions and unsupported states')
  assert(count(db, 'survey_job', "active=1 AND arrival='#{time.to_date}'") == 0 &&
    count(db, 'quote_observation') == 2, 'expired itinerary history lost or stayed active')
  db.sql("DELETE FROM survey_job WHERE arrival='#{tomorrow}' AND provider='booking-sandbox'")
  assert(!TraceReports.new(db, time + 86_400).audit['ok'], 'audit missed damaged coverage')
  db.plan_survey(migrated, tomorrow, time.to_i + 86_400)
  assert(TraceReports.new(db, time + 86_400).audit['ok'], 'rollover did not repair combinations')
  db.plan_survey(config(properties: {}), tomorrow, time.to_i + 86_400)
  assert(count(db, 'survey_job', 'active=1') == 0 && count(db, 'quote_observation') == 2, 'removing properties erased history')
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'v2.sqlite3')
  legacy = Store.new(path)
  migration = File.read(File.join(__dir__, '../sql/trace.sql'))
  legacy.sql("BEGIN IMMEDIATE;\n#{migration}\nCOMMIT;")
  legacy.sql("INSERT INTO survey_profile VALUES('custom','gb','GBP',1,0,'desktop');")
  assert(TraceStore.new(path, readonly: true).schema_version == 2, 'Read-only open migrated v2 database')
  db = TraceStore.new(path)
  assert(db.schema_version == 3 && db.sql('SELECT id,market,currency,market_language FROM survey_profile').first ==
    {'id' => 'custom', 'market' => 'gb', 'currency' => 'GBP', 'market_language' => nil}, 'v2 upgrade changed the profile')
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'rollback.sqlite3')
  legacy = Store.new(path)
  legacy.sql("PRAGMA foreign_keys=OFF; INSERT INTO observation VALUES(123,1,1);")
  expect_error(RuntimeError) { TraceStore.new(path) }
  assert(legacy.schema_version == 1 && count(legacy, 'observation') == 1 &&
    count(legacy, 'sqlite_master', "name='itinerary'") == 0, 'failed migration damaged v1 database')
  legacy.sql('PRAGMA user_version=0; DROP TABLE rotation;')
  expect_error(RuntimeError) { TraceStore.new(path) }
  assert(legacy.schema_version == 0 && count(legacy, 'observation') == 1 &&
    count(legacy, 'sqlite_master', "name='rotation'") == 0, 'failed migration left an unstamped legacy database half-upgraded')
end

Dir.mktmpdir do |dir|
  db = TraceStore.new(File.join(dir, 'quota.sqlite3'))
  policy = {'daily_requests' => 3, 'monthly_requests' => 4, 'concurrency' => 2, 'spacing_seconds' => 5}
  survey = config(providers: {'demo' => {'contract' => 'quota'}},
    contracts: {'quota' => {'provider' => 'demo', 'policy' => policy}},
    profiles: [{'id' => 'base', 'guests' => [1], 'nights' => [1]}, {'id' => 'other', 'guests' => [1], 'nights' => [1]}])
  start = Time.utc(2028, 2, 27, 23, 58, 0) + 0.750
  db.plan_survey(survey, start.to_date, start.to_i)
  db.begin_run('quota-run', start.to_i)
  main, other = survey.streams
  req1 = db.claim('quota-run', 'w1', *main, start)
  assert(req1 && !db.claim('quota-run', 'w2', *other, start + 4.999), 'global sub-second spacing')
  req2 = db.claim('quota-run', 'w2', *other, start + 5)
  assert(req2 && !db.claim('quota-run', 'w3', *main, start + 10), 'global provider concurrency')
  assert(!db.finish(req1.merge('lease_token' => 'wrong'), main.first, start.to_i + 11), 'wrong lease token accepted')
  assert(!db.finish(req1.merge('worker_id' => 'w2'), main.first, start.to_i + 11), 'wrong worker accepted')
  db.finish(req2, other.first, start.to_i + 11, failure: 'throttled', http_status: 429, retry_after: 300)
  demo = TraceProvider.new('demo', 'nl', 'EUR', {})
  quotes = demo.observations(req1['kind'], req1['jobs'], req1['reserved_at'])
  assert(db.finish(req1, main.first, start.to_i + 12, observations: quotes), 'valid result not committed')
  assert(!db.finish(req1, main.first, start.to_i + 13, observations: quotes) && count(db, 'quote_observation') == 1,
    'duplicate result produced an observation')
  assert(!db.claim('quota-run', 'w3', *main, start + 200), 'another in-flight success cleared Retry-After')
  probe = db.claim('quota-run', 'w3', *main, start + 311)
  assert(probe && !db.claim('quota-run', 'w4', *other, start + 320), 'half-open circuit accepted a second probe')
  assert(!db.finish(probe, main.first, probe['lease_until'], observations: []), 'expired result accepted')
  db.finish(probe, main.first, probe['lease_until'], failure: 'worker_exit', abandoned: true)
  final = db.claim('quota-run', 'w4', *other, start + 415)
  assert(final, 'next day did not expose remaining monthly quota')
  db.finish(final, other.first, (start + 416).to_i, observations: demo.observations(final['kind'], final['jobs'], final['reserved_at']))
  assert(!db.claim('quota-run', 'w5', *main, start + 430), 'monthly budget reset with UTC day')
  march = Time.utc(2028, 3, 1)
  db.plan_survey(survey, march.to_date, march.to_i)
  assert(db.claim('quota-run', 'w5', *main, march), 'monthly reset did not admit request')
end

Dir.mktmpdir do |dir|
  db = TraceStore.new(File.join(dir, 'calendar.sqlite3'))
  survey = config(providers: {'google' => {'calendar_days' => 4, 'concurrency' => 2, 'spacing_seconds' => 0}},
    profiles: [{'market' => {'language' => 'en'}, 'guests' => [1], 'nights' => [1,3]}])
  time = Time.utc(2027, 1, 1)
  db.plan_survey(survey, time.to_date, time.to_i)
  db.begin_run('calendar-run', time.to_i)
  stream = survey.streams.first
  one = db.claim('calendar-run', 'w1', *stream, time)
  two = db.claim('calendar-run', 'w2', *stream, time)
  ids = one.fetch('jobs').map { |entry| entry['id'] }
  assert(one['kind'] == 'calendar' && ids.size == 4 && one['jobs'].all? { |entry| entry['nights'] == 1 }, 'calendar batch shape')
  assert(two['kind'] == 'stay' && two['jobs'].first['nights'] == 3, 'calendar used for a multi-night stay')
  assert(one.values_at('profile_id', 'market', 'market_language') == ['nl/EUR/en', 'nl', 'en'],
    'Granular market was lost when claiming work')
  changed = config(providers: {'google' => {}}, profiles: [{'id' => 'nl/EUR/en', 'market' => 'nl'}])
  expect_error(RuntimeError) { db.plan_survey(changed, time.to_date, time.to_i) }
  assert(db.sql('SELECT id,market_language FROM survey_profile') == [{'id' => 'nl/EUR/en', 'market_language' => 'en'}],
    'Replanning under the same ID changed the recorded market language')
  db.finish(one, stream.first, time.to_i, observations: [])
  assert(count(db, 'survey_job', 'force_stay=1') == 4 && count(db, 'quote_observation') == 0,
    'incomplete calendar did not fall back without inventing no offers')
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'workers.sqlite3')
  survey = config(providers: {'demo' => {'daily_requests' => 10}})
  factory = lambda do |*args, **kwargs|
    adapter = TraceProvider.new(*args, **kwargs)
    adapter.define_singleton_method(:observations) do |*inputs|
      sleep 3
      super(*inputs)
    end
    adapter
  end
  pid = fork_engine(path, survey, factory, heartbeat_timeout: 2.5)
  begin
    db = await('coordinator did not create database') do
      TraceStore.new(path, readonly: true) if File.file?(path) &&
        Store.new(path, readonly: true).schema_version == TraceStore::VERSION
    end
    workers = await('did not run eight requests concurrently') do
      rows = active_workers(db)
      rows if rows.size == 8 && count(db, 'request_attempt', 'finished_at IS NULL') == 8
    end
    assert(workers.map { |w| w['pid'] }.uniq.size == 8, 'eight unique worker processes expected')
    assert(count(db, 'attempt_job') == 8 && db.sql('SELECT count(DISTINCT job_id) AS n FROM attempt_job').first['n'] == 8,
      'same itinerary leased to multiple workers')
    run_path = execution_directory(workers)
    assert(File.stat(run_path).mode & 0777 == 0700, 'run directory permissions')
    assert(Dir.glob(File.join(run_path, '*', '*.lock')).all? { |f| File.stat(f).mode & 0777 == 0600 }, 'mailbox file permissions')
    expect_error(RuntimeError) { TraceStore.with_coordinator_lock(path) { raise 'unexpected lock owner' } }
    Process.kill('KILL', workers[0]['pid'])
    Process.kill('STOP', workers[1]['pid'])
    await('worker loss and timeout were not recovered') do
      count(db, 'request_attempt', "outcome='abandoned' AND failure IN ('worker_exit','timeout')") == 2 &&
        count(db, 'worker_health', 'restarts>0') == 2
    end
    await('replacement workers did not start') { active_workers(db).size == 8 }
    await('shared daily quota not reached') { count(db, 'request_attempt', 'finished_at IS NOT NULL') == 10 }
    assert(count(db, 'quote_observation') == 8 && count(db, 'request_attempt') == 10, 'quota or committed history changed after loss')
    status = stop_coordinator(pid, 'TERM')
    assert(status.success?, 'graceful TERM did not exit cleanly')
    pid = nil
    assert(!File.exist?(run_path) && count(db, 'worker_health', "state='stopped'") == 8, 'graceful shutdown did not reap and clean up')
  ensure
    stop_coordinator(pid, 'KILL') if pid
  end
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'crash.sqlite3')
  survey = config
  factory = lambda do |*args, **kwargs|
    adapter = TraceProvider.new(*args, **kwargs)
    adapter.define_singleton_method(:observations) do |kind, jobs, reserved|
      sleep(jobs.first['id'] == 1 ? 0.15 : 10)
      super(kind, jobs, reserved)
    end
    adapter
  end
  pid = fork_engine(path, survey, factory)
  begin
    db = await('coordinator did not initialize') do
      TraceStore.new(path, readonly: true) if File.file?(path) &&
        Store.new(path, readonly: true).schema_version == TraceStore::VERSION
    end
    workers = await('expected committed history and live leases') do
      rows = active_workers(db)
      rows if rows.size == 8 && count(db, 'quote_observation') == 1 && count(db, 'request_attempt', 'finished_at IS NULL') >= 7
    end
    run_path = execution_directory(workers)
    historical = db.sql('SELECT * FROM quote_observation')
    Process.kill('STOP', workers.last['pid'])
    stop_coordinator(pid, 'KILL')
    pid = nil
    await('old workers survived coordinator SIGKILL') { workers.none? { |w| process_running?(w['pid']) } }
    await('coordinator lock was not released after the crash') do
      File.open(path + '.lock') { |lock| lock.flock(File::LOCK_EX | File::LOCK_NB) }
    end
    TraceStore.with_coordinator_lock(path) do |writable|
      TraceEngine.new(writable, survey).run(limit: 1)
    end
    assert(!File.exist?(run_path), 'orphaned IPC directory survived successful restart')
    assert(count(db, 'ingestion_run', "outcome='interrupted'") == 1 &&
      count(db, 'request_attempt', "outcome='abandoned' AND failure='interrupted'") >= 7 &&
      count(db, 'survey_job', 'request_id IS NOT NULL') == 0, 'abandoned coordinator leases were not recovered')
    assert(db.sql('SELECT * FROM quote_observation ORDER BY id').first == historical.first &&
      count(db, 'quote_observation') == 2, 'coordinator interruption lost historical quotes or failed to resume')
  ensure
    stop_coordinator(pid, 'KILL') if pid
  end
end

Dir.mktmpdir do |dir|
  db = TraceStore.new(File.join(dir, 'freshness.sqlite3'))
  survey = config(providers: {'google' => {'spacing_seconds' => 0, 'daily_requests' => 1}},
    profiles: [{'guests' => [1], 'nights' => [1], 'near_refresh_hours' => 1, 'near_days' => 3}])
  time = Time.utc(2027, 1, 1)
  db.plan_survey(survey, time.to_date, time.to_i)
  db.begin_run('freshness-run', time.to_i)
  stream = survey.streams.first
  base = db.claim('freshness-run', 'w1', *stream, time)
  id = base['jobs'].first['id']
  quote = {'job_id' => id, 'amount_minor' => 18500, 'availability' => 'available', 'currency' => 'EUR',
           'tax' => 'included', 'cache_state' => 'fresh', 'provenance' => 'serpapi_google_hotels_total'}
  db.finish(base, stream.first, time.to_i, observations: [quote])
  assert(db.next_claim_at(time.to_date, time, bounded: false) == (time + 86_400).to_f &&
    db.next_claim_at(time.to_date, time, bounded: true).nil?, 'quota wait ignored UTC rollover or bounded exit')
  # Temporarily admit a second request to force a refresh of the same job.
  db.sql("UPDATE provider_control SET daily_used=0; UPDATE survey_job SET due=0 WHERE id=#{id};
          UPDATE survey_job SET due=#{time.to_i + 60_000} WHERE id<>#{id};")
  second = db.claim('freshness-run', 'w1', *stream, time + 4000)
  db.finish(second, stream.first, time.to_i + 4000, observations: [quote.merge(
    'amount_minor' => 23000, 'cache_state' => 'cached', 'upstream_at' => time.to_i - 60)])
  reports = TraceReports.new(db, time + 4001)
  status = reports.status
  assert(status['coverage'].map { |r| r['dimension'] }.uniq.sort == %w[arrival occupancy property stay_length stream],
    'missing coverage dimensions')
  assert(status['coverage'].find { |r| r['dimension'] == 'stream' }.values_at('stale','last_available') == [1,1],
    'older cache entry advanced freshness')
  nightly = File.read(File.join(ROOT, 'sql/nightly.sql')) % {start: db.literal(time.to_date), finish: db.literal(time.to_date),
    guests: 1, properties: db.literal('alder')}
  assert(reports.eur_report(nightly).first['total_cents'] == 18500, 'older cached result displaced newer quote')
  assert(reports.history('alder', time.to_date, 1, 1, 'observations').map { |q| q['amount_minor'] } == [18500,23000],
    'cached observation not retained')
  assert(reports.capacity.first['coverage_exceeds_capacity'], 'capacity shortfall hidden')
end

TraceMailbox.open do |path, _|
  mailbox = TraceMailbox.new(path, SecureRandom.uuid)
  mailbox.publish('job', 'job', 'test-worker', {'request_id' => 'req'})
  expect_error(RuntimeError) { mailbox.publish('job', 'job', 'test-worker') }
  assert(mailbox.take('job').values_at('version', 'type', 'worker_id', 'request_id') == [1, 'job', 'test-worker', 'req'] &&
    mailbox.take('job').nil?, 'mailbox lost an unread message or consumed a message twice')
  File.binwrite(File.join(mailbox.path, 'result.json'), "{\"type\":".b + "\xFF".b + '}')
  expect_error(RuntimeError) { mailbox.take('result') }
  File.binwrite(File.join(mailbox.path, 'result.json'), '')
  expect_error(RuntimeError) { mailbox.take('result') }
  File.binwrite(File.join(mailbox.path, 'result.json'), "{\"type\":".b + "\xFF".b + '}')
  worker = Struct.new(:mailbox, :failure).new(mailbox, nil)
  assert(TraceEngine.allocate.send(:take, worker, 'result').nil? && worker.failure == 'protocol',
    'coordinator did not classify a malformed IPC message as a protocol failure')
  starts = 2.times.map do |slot|
    output = File.join(path, "test-start-#{slot}")
    pid = fork do
      TraceMailbox.start_gate(path, 'demo', 1) {}.call
      File.write(output, Process.clock_gettime(Process::CLOCK_MONOTONIC).to_s)
      exit! 0
    end
    [pid, output]
  end.map do |pid, output|
    Process.waitpid(pid)
    Float(File.read(output))
  end
  assert((starts[1] - starts[0]).abs >= 0.99, 'actual request starts from two workers were not spaced')
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'breaker.sqlite3')
  survey = config(providers: {'google' => {'daily_requests' => 2, 'concurrency' => 2, 'spacing_seconds' => 0}})
  factory = lambda do |_name, _market, _currency, _options, start_gate:|
    adapter = Object.new
    adapter.define_singleton_method(:observations) do |_kind, jobs, _reserved|
      if jobs.first['id'] == 1
        start_gate.call
        sleep 0.25
        reply = Net::HTTPTooManyRequests.new('1.1', '429', 'never-record-this-secret')
        reply['Retry-After'] = '300'
        raise Provider::HTTPError.new(reply)
      end
      sleep 1.5
      start_gate.call
      raise 'worker should not have started a second provider request'
    end
    adapter
  end
  pid = fork_engine(path, survey, factory, limit: 2)
  begin
    db = await('coordinator did not initialize') do
      TraceStore.new(path, readonly: true) if File.file?(path) &&
        Store.new(path, readonly: true).schema_version == TraceStore::VERSION
    end
    await('breaker did not defer reserved request') { count(db, 'request_attempt', 'finished_at IS NOT NULL') == 2 }
    rows = TraceReports.new(db).attempts(2).sort_by { |row| row['failure'] }
    assert(rows.map { |r| r.values_at('failure','http_status','retry_after') } ==
      [['deferred',nil,nil],['throttled',429,300]] && rows.first['started_at_ms'].nil? &&
      count(db, 'quote_observation') == 0, 'breaker deferral published a quote or lost Retry-After')
    assert(stop_coordinator(pid, 'TERM').success?, 'bounded breaker run failed')
    pid = nil
  ensure
    stop_coordinator(pid, 'KILL') if pid
  end
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'cli.sqlite3')
  preset = File.join(dir, 'config.json')
  File.write(preset, JSON.generate('properties' => {'alder' => {'demo' => '1001'}},
    'profiles' => [{'guests' => [1], 'nights' => [1]}], 'providers' => {'demo' => {}}))
  cli = [RbConfig.ruby, File.join(ROOT, 'inntrace.rb')]
  env = {'INNTRACE_DB' => path, 'INNTRACE_CONFIG' => preset,
         'INNTRACE_REPORT_PROVIDER' => nil, 'INNTRACE_REPORT_PROFILE' => nil}
  invoke = lambda do |*args|
    output, err, status = Open3.capture3(env, *cli, *args)
    assert(status.success?, "CLI #{args.first}: #{err}")
    output
  end
  assert(invoke.call('ingest', '1').then { |out| JSON.parse(out).first['requests'] } == 1, 'bounded ingest reported wrong count')
  attempt = JSON.parse(invoke.call('attempts', '1')).first
  today = Time.at(attempt['reserved_at']).utc.to_date.to_s
  assert(attempt.values_at('outcome','observation_count') == ['success',1], 'attempt ledger output incorrect')
  assert(JSON.parse(invoke.call('audit'))['ok'], 'CLI audit reported an issue')
  assert(JSON.parse(invoke.call('history', 'alder', today, '1', '1')).first['availability'] == 'priced', 'TRACE history missing price')
  assert(JSON.parse(invoke.call('nightly', today, today, '1', 'alder')).size == 1, 'TRACE nightly missing price')
end

puts 'TRACE checks passed'

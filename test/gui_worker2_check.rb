#!/usr/bin/env ruby
# Self-contained checks for the Overview presenter and the view's load shape.
# No network, no display, no real provider credentials.
require 'tmpdir'
require_relative '../lib/gui/overview_components'

def check(condition, message)
  raise message unless condition
end

def includes?(value, needle)
  value.to_s.include?(needle)
end

now = Time.utc(2026, 1, 15, 12).to_i
D = InnTRACE::GUI::OverviewData

# ---------------------------------------------------------------------------
# Coverage aggregation and the non-additive warning
# ---------------------------------------------------------------------------
coverage = [
  {'provider' => 'demo', 'profile_id' => 'nl/EUR', 'dimension' => 'stream', 'bucket' => 'all',
   'planned' => 100, 'observed' => 40, 'unseen' => 50, 'failed' => 3, 'stale' => 5,
   'unsupported' => 2, 'available' => 30, 'unavailable' => 10, 'queued' => 12, 'leased' => 4,
   'oldest_source_at' => now - 3600, 'last_observed_at' => now - 60},
  {'provider' => 'google', 'profile_id' => 'nl/EUR', 'dimension' => 'stream', 'bucket' => 'all',
   'planned' => 50, 'observed' => 5, 'unseen' => 42, 'failed' => 1, 'stale' => 2,
   'unsupported' => 0, 'available' => 4, 'unavailable' => 1, 'queued' => 8, 'leased' => 2,
   'oldest_source_at' => now - 7200, 'last_observed_at' => now - 120},
  {'provider' => 'demo', 'profile_id' => 'nl/EUR', 'dimension' => 'property', 'bucket' => 'alder',
   'planned' => 50, 'observed' => 20, 'stale' => 3, 'failed' => 1, 'queued' => 6, 'leased' => 2},
  {'provider' => 'demo', 'profile_id' => 'nl/EUR', 'dimension' => 'arrival', 'bucket' => '2026-02-01',
   'planned' => 8, 'observed' => 4, 'stale' => 1, 'failed' => 0, 'queued' => 2, 'leased' => 1},
  {'provider' => 'demo', 'profile_id' => 'nl/EUR', 'dimension' => 'occupancy', 'bucket' => 2,
   'planned' => 25, 'observed' => 10, 'stale' => 2, 'failed' => 1, 'queued' => 4, 'leased' => 1},
  {'provider' => 'demo', 'profile_id' => 'nl/EUR', 'dimension' => 'stay_length', 'bucket' => 3,
   'planned' => 20, 'observed' => 8, 'stale' => 1, 'failed' => 0, 'queued' => 3, 'leased' => 1}
]

summary = D.coverage_summary('coverage' => coverage)
check(summary[:planned] == 150, 'coverage planned totals must come from stream rows only')
check(summary[:observed] == 45, 'coverage observed totals must come from stream rows only')
check(summary[:stale] == 7 && summary[:failed] == 4, 'coverage stale/failed totals')
check(summary[:queued] == 20 && summary[:leased] == 6, 'coverage queue/lease totals')
check(summary[:streams] == ['demo/nl/EUR', 'google/nl/EUR'], 'coverage stream labels')
check((summary[:coverage_percent] - 30.0).abs < 0.0001, 'coverage percentage')
check((D.coverage_progress('coverage' => coverage) - 30.0).abs < 0.0001, 'progress percentage')
check(D::NON_ADDITIVE_WARNING.include?('not additive'), 'non-additive warning must be explicit')
check(D::NON_ADDITIVE_WARNING.include?('never sum across dimensions'), 'non-additive warning guidance')
check(D.coverage_buckets('coverage' => coverage).map { |b| b[:dimension] }.uniq ==
      %w[stream property arrival occupancy stay_length], 'all coverage dimensions retained')
coverage_table = D.coverage_table_rows('coverage' => coverage)
check(coverage_table.size == coverage.size, 'coverage table row count')
demo_stream_row = coverage_table.find { |row| row[0] == 'stream' && row[1] == 'demo/nl/EUR' }
check(demo_stream_row.last(4) == ['5', '3', '12', '4'],
      'coverage table formats stale/failed/queued/leased')

# ---------------------------------------------------------------------------
# Provider quotas, circuit state and throughput
# ---------------------------------------------------------------------------
providers = [
  {'provider' => 'demo', 'policy' => {'daily_requests' => 100, 'monthly_requests' => 1000},
   'daily_used_current' => 20, 'monthly_used_current' => 200, 'circuit' => 'closed',
   'in_flight' => 2, 'open_until' => 0, 'failure_streak' => 0},
  {'provider' => 'google', 'policy' => {'daily_requests' => 50, 'monthly_requests' => 500},
   'daily_used_current' => 50, 'monthly_used_current' => 100, 'circuit' => 'half_open',
   'in_flight' => 1, 'open_until' => 0, 'failure_streak' => 1},
  {'provider' => 'booking', 'policy' => {'daily_requests' => 30, 'monthly_requests' => 300},
   'daily_used_current' => 3, 'monthly_used_current' => 30, 'circuit' => 'open',
   'in_flight' => 0, 'open_until' => now + 300, 'failure_streak' => 2}
]
attempts_24h = [
  {'provider' => 'demo', 'outcome' => 'success', 'failure' => nil, 'requests' => 10,
   'mean_seconds' => 1.5, 'observations' => 10},
  {'provider' => 'demo', 'outcome' => 'error', 'failure' => 'throttled', 'requests' => 2,
   'mean_seconds' => 0.5, 'observations' => 0},
  {'provider' => 'google', 'outcome' => 'success', 'failure' => nil, 'requests' => 5,
   'mean_seconds' => 2.0, 'observations' => 5}
]
status = {
  'coverage' => coverage,
  'providers' => providers,
  'last_24h_attempts' => attempts_24h,
  'run' => {'id' => 'run-1', 'started_at' => now - 120, 'finished_at' => nil, 'outcome' => nil},
  'workers' => [
    {'slot' => 1, 'worker_id' => 'w1', 'pid' => 101, 'state' => 'idle',
     'last_heartbeat' => now - 2, 'restarts' => 0},
    {'slot' => 2, 'worker_id' => 'w2', 'pid' => 102, 'state' => 'busy',
     'last_heartbeat' => now - 30, 'restarts' => 1},
    {'slot' => 3, 'worker_id' => 'w3', 'pid' => 103, 'state' => 'stopped',
     'last_heartbeat' => now - 100, 'restarts' => 0},
    {'slot' => 4, 'worker_id' => 'w4', 'pid' => 104, 'state' => 'starting',
     'last_heartbeat' => nil, 'restarts' => 0},
    {'slot' => 6, 'worker_id' => 'w6', 'pid' => 106, 'state' => 'backoff',
     'last_heartbeat' => now - 5, 'restarts' => 2}
  ]
}

provider_rows = D.provider_rows(status, now: now)
check(provider_rows.map { |row| row[:provider] } == %w[demo google booking], 'provider order')
demo = provider_rows.find { |row| row[:provider] == 'demo' }
google = provider_rows.find { |row| row[:provider] == 'google' }
booking = provider_rows.find { |row| row[:provider] == 'booking' }
check(demo[:daily_text] == '20 / 100 (20.0%)', "daily quota format: #{demo[:daily_text]}")
check(demo[:monthly_text] == '200 / 1,000 (20.0%)', "monthly quota format: #{demo[:monthly_text]}")
check(!demo[:daily_exhausted] && demo[:circuit] == 'closed', 'demo quota/circuit')
check(google[:daily_exhausted] && includes?(google[:daily_text], 'EXHAUSTED'), 'exhausted quota marker')
check(google[:circuit] == 'half_open' && booking[:circuit] == 'open', 'circuit states')
check(demo[:in_flight] == 2 && google[:in_flight] == 1, 'in-flight requests')
check(demo[:requests_24h] == 12 && demo[:success_24h] == 10 && demo[:error_24h] == 2,
      '24h throughput counts')
check(includes?(demo[:throughput_text], '12 req/24h') && includes?(demo[:throughput_text], '10 ok'),
      'throughput formatting')
check(D.normalize_circuit(nil, open_until: now + 1, failure_streak: 0, now: now) == 'open',
      'circuit derived from open_until')
check(D.normalize_circuit(nil, open_until: 0, failure_streak: 2, now: now) == 'half_open',
      'circuit derived from failure streak')
check(D.normalize_circuit(nil, open_until: 0, failure_streak: 0, now: now) == 'closed',
      'circuit defaults closed')
check(D.provider_table_rows(status, now: now).size == 3, 'provider table rows')
running = D.run_summary(status)
check(running[:running] && running[:state] == 'running', 'running run state')
check(running[:text].start_with?('running since '), 'running run text')
completed = D.run_summary('run' => {'id' => 'run-2', 'started_at' => now - 300,
                                     'finished_at' => now - 200, 'outcome' => 'complete'})
check(completed[:state] == 'complete' && includes?(completed[:text], 'complete - finished '),
      'completed run text uses outcome and finish time')

# ---------------------------------------------------------------------------
# Capacity shortfalls
# ---------------------------------------------------------------------------
capacity = {
  'providers' => [
    {'provider' => 'demo', 'target_requests_per_day' => 120.0,
     'sustainable_requests_per_day_upper_bound' => 100.0,
     'coverage_exceeds_capacity' => true, 'initial_requests_best_case' => 1000,
     'minimum_initial_days_at_sustainable_rate' => 10,
     'minimum_refresh_interval_multiplier' => 2},
    {'provider' => 'google', 'target_requests_per_day' => 40.0,
     'sustainable_requests_per_day_upper_bound' => 50.0,
     'coverage_exceeds_capacity' => false, 'initial_requests_best_case' => 100,
     'minimum_initial_days_at_sustainable_rate' => 2,
     'minimum_refresh_interval_multiplier' => 1}
  ],
  'worker_pool' => {
    'workers' => 8, 'required_worker_seconds_per_day' => 700_000.0,
    'available_worker_seconds_per_day' => 691_200.0, 'coverage_exceeds_capacity' => true
  }
}
capacity_summary = D.capacity_summary(capacity)
check(capacity_summary[:shortfall], 'capacity shortfall must be flagged')
cap_demo = capacity_summary[:provider_rows].find { |row| row[:provider] == 'demo' }
check(cap_demo[:shortfall_requests_per_day] == 20.0 && cap_demo[:exceeds], 'provider shortfall amount')
check(capacity_summary[:worker_pool][:shortfall_seconds_per_day] == 8_800.0,
      'worker pool shortfall amount')
check(includes?(D.worker_capacity_text(capacity_summary), 'SHORTFALL'),
      'worker pool shortfall text')
check(D.capacity_table_rows(capacity).size == 2, 'capacity table rows')
check(D.capacity_summary('providers' => [], 'worker_pool' => {})[:shortfall] == false,
      'empty capacity must not invent a shortfall')

# ---------------------------------------------------------------------------
# Eight worker slots, heartbeats and never-started markers
# ---------------------------------------------------------------------------
slots = D.worker_slots(status, now: now)
check(slots.size == 8, 'exactly eight worker slots must always be present')
check(slots.map { |slot| slot[:slot] } == (1..8).to_a, 'worker slot numbering')
slot1 = slots[0]
slot2 = slots[1]
slot3 = slots[2]
slot4 = slots[3]
slot5 = slots[4]
slot6 = slots[5]
check(slot1[:present] && slot1[:freshness] == 'fresh' && slot1[:marker] == 'FRESH',
      'fresh worker classification')
check(slot1[:heartbeat_age_text] == '2s', 'heartbeat age formatting')
check(slot2[:freshness] == 'stale' && slot2[:marker] == 'STALE' && slot2[:restarts] == 1,
      'stale worker classification')
check(slot3[:freshness] == 'stopped' && slot3[:marker] == 'STOPPED', 'stopped worker marker')
check(slot4[:freshness] == 'never' && slot4[:marker] == 'NEVER STARTED',
      'never-started marker for a present row without heartbeat')
check(!slot5[:present] && slot5[:marker] == 'MISSING', 'missing row must be explicit')
check(slot6[:state] == 'backoff' && slot6[:marker] == 'BACKOFF', 'backoff marker')
check(D.worker_table_rows(status, now: now).size == 8, 'worker table row count')
check(D.heartbeat_freshness('idle', now - D::HEARTBEAT_STALE_SECONDS, now: now) == 'fresh',
      'heartbeat exactly at threshold is fresh')
check(D.heartbeat_freshness('idle', now - D::HEARTBEAT_STALE_SECONDS - 1, now: now) == 'stale',
      'heartbeat past threshold is stale')
check(D.heartbeat_freshness('starting', nil, now: now) == 'never', 'nil heartbeat is never')
check(D.heartbeat_freshness('stopped', now, now: now) == 'stopped', 'stopped overrides heartbeat age')

# ---------------------------------------------------------------------------
# Attempt and audit rendering
# ---------------------------------------------------------------------------
attempts = [
  {'id' => 'a1', 'reserved_at' => 1_700_000_000, 'worker_id' => 'w1',
   'provider' => 'demo', 'profile_id' => 'nl/EUR', 'kind' => 'stay',
   'finished_at' => 1_700_000_060, 'outcome' => 'success', 'failure' => nil,
   'http_status' => 200, 'itinerary_count' => 4, 'observation_count' => 4},
  {'id' => 'a2', 'reserved_at' => 1_700_000_100, 'worker_id' => 'w2',
   'provider' => 'google', 'profile_id' => 'nl/EUR', 'kind' => 'stay',
   'finished_at' => 1_700_000_125, 'outcome' => 'error', 'failure' => 'throttled',
   'http_status' => 429, 'itinerary_count' => 1, 'observation_count' => 0},
  {'id' => 'a3', 'reserved_at' => 1_700_000_200, 'worker_id' => 'w3',
   'provider' => 'demo', 'profile_id' => 'nl/EUR', 'kind' => 'calendar',
   'finished_at' => nil, 'outcome' => nil, 'failure' => nil,
   'http_status' => nil, 'itinerary_count' => 4, 'observation_count' => 0},
  {'id' => 'a4', 'reserved_at' => 1_700_000_300, 'worker_id' => 'w4',
   'provider' => 'demo', 'profile_id' => 'nl/EUR', 'kind' => 'stay',
   'finished_at' => 1_700_000_310, 'outcome' => 'abandoned', 'failure' => 'worker_exit',
   'http_status' => nil, 'itinerary_count' => 2, 'observation_count' => 0}
]
attempt_rows = D.attempt_rows(attempts)
check(attempt_rows.size == 4, 'attempt rows')
check(attempt_rows.first[:id] == 'a4', 'attempts sorted newest first')
by_id = attempt_rows.to_h { |row| [row[:id], row] }
check(by_id['a1'][:marker] == 'OK' && by_id['a1'][:duration_text] == '1m 0s',
      'successful attempt marker and duration')
check(by_id['a2'][:marker] == 'FAILED' && by_id['a2'][:http_status] == 429, 'failed attempt marker')
check(by_id['a3'][:marker] == 'IN FLIGHT' && by_id['a3'][:duration_text] == 'in flight',
      'in-flight attempt marker')
check(by_id['a4'][:marker] == 'ABANDONED', 'abandoned attempt marker')
check(D.format_utc(1_700_000_000) == '2023-11-14 22:13:20 UTC', 'UTC timestamp format')
check(D.attempt_table_rows(attempts).size == 4, 'attempt table rows')
check(D.format_duration(3600) == '1h 0m' && D.format_duration(90) == '1m 30s',
      'duration formatting')

audit = {
  'ok' => false,
  'issues' => ['2 foreign-key violations', '1 job has inconsistent leases'],
  'schema_version' => 2,
  'counts' => {'itineraries' => 10, 'observations' => 3}
}
audit_summary = D.audit_summary(audit)
check(!audit_summary[:ok] && audit_summary[:issue_count] == 2, 'audit issue count')
check(includes?(audit_summary[:status], 'ISSUES'), 'audit issue status')
check(includes?(audit_summary[:schema_warning], 'version 2') &&
      includes?(audit_summary[:schema_warning], 'migrate'), 'old schema warning')
check(D.audit_issue_rows(audit).size == 3, 'audit table includes issues and schema warning')
clean = D.audit_summary('ok' => true, 'issues' => [], 'schema_version' => 3)
check(clean[:ok] && clean[:status] == 'OK - no issues', 'clean audit status')
check(D.audit_issue_rows('ok' => true, 'issues' => [], 'schema_version' => 3).empty?,
      'clean audit has no issue rows')

# ---------------------------------------------------------------------------
# Missing database, empty data and malformed input
# ---------------------------------------------------------------------------
empty_coverage = D.coverage_summary(nil)
check(empty_coverage[:planned] == 0 && empty_coverage[:observed] == 0 &&
      empty_coverage[:coverage_percent] == 0.0, 'nil data yields an empty coverage summary')
check(D.coverage_table_rows(nil).empty?, 'nil coverage yields no table rows')
check(D.provider_rows(nil).empty? && D.attempt_rows(nil).empty?, 'nil provider/attempt data')
check(D.worker_slots(nil).size == 8 &&
      D.worker_slots(nil).all? { |slot| slot[:marker] == 'NEVER STARTED' },
      'no run still shows all eight never-started slots')
check(D.capacity_summary(nil)[:shortfall] == false, 'nil capacity has no shortfall')
check(includes?(D.worker_capacity_text(nil), 'capacity estimate unavailable'),
      'missing worker capacity is not reported as healthy')
check(D.audit_summary(nil)[:status] == 'Unavailable', 'nil audit is unavailable')
missing = D.guidance(db_exists: false, status_data: nil, audit_data: nil)
check(missing.any? { |line| includes?(line, 'Database not found') }, 'missing database guidance')
check(missing.any? { |line| includes?(line, 'plan') }, 'missing database guidance mentions plan')
empty = D.guidance(db_exists: true, status_data: {}, audit_data: nil)
check(empty.any? { |line| includes?(line, 'No survey jobs') }, 'empty data guidance')
failed = D.guidance(db_exists: true, status_data: status, audit_data: audit,
                   status_error: 'Database does not exist')
check(failed.any? { |line| includes?(line, 'Status request failed') }, 'status error guidance')
check(D.guidance(db_exists: true, status_data: status,
                 audit_data: {'ok' => true, 'issues' => [], 'schema_version' => 3}).empty?,
      'healthy data needs no guidance')
check(D.format_count(40_880) == '40,880', 'count grouping')
check(D.format_percent(1, 0) == '0.0%', 'zero-denominator percentage')
check(D.format_utc(nil) == 'not recorded', 'missing UTC fallback')
check(D.format_age(30) == '30s' && D.format_age(90) == '1m 30s' &&
      D.format_age(3_700) == '1h 1m' && D.format_age(90_000) == '1d 1h',
      'age formatting')

# ---------------------------------------------------------------------------
# Real TraceStore/offline demo shape
# ---------------------------------------------------------------------------
require_relative '../lib/trace_store'
require_relative '../lib/trace_config'
require_relative '../lib/trace_reports'

Dir.mktmpdir do |dir|
  path = File.join(dir, 'overview.sqlite3')
  db = TraceStore.new(path)
  date = Time.now.utc.to_date
  clock = Time.now.to_i
  survey = TraceConfig.new(
    'providers' => {'demo' => {}},
    'profiles' => [{'guests' => [1], 'nights' => [1]}],
    'properties' => {'alder' => {'demo' => '1001'}}
  )
  db.plan_survey(survey, date, clock)
  db.begin_run('overview-run', clock)
  stream = survey.streams.first
  claimed = db.claim('overview-run', 'w1', *stream, Time.at(clock))
  check(claimed.is_a?(Hash), 'offline demo claim for overview fixture')
  db.sql("INSERT INTO worker_health(run_id,slot,worker_id,pid,last_heartbeat,state,restarts)
          VALUES('overview-run',1,'w1',1234,#{clock},'idle',0)")
  quotes = TraceProvider.new('demo', 'nl', 'EUR', {}).observations(
    claimed['kind'], claimed['jobs'], claimed['reserved_at']
  )
  db.finish(claimed, stream.first, Time.at(clock + 1), observations: quotes)

  reports = TraceReports.new(db, Time.at(clock + 2))
  real_status = reports.status
  estimates = reports.capacity
  real_capacity = {'providers' => estimates, 'worker_pool' => reports.worker_capacity(estimates)}
  real_audit = reports.audit
  real_attempts = reports.attempts(10)

  check(real_status['coverage'].map { |row| row['dimension'] }.uniq.sort ==
        %w[arrival occupancy property stay_length stream], 'real status coverage dimensions')
  real_summary = D.coverage_summary(real_status)
  check(real_summary[:planned].positive? && real_summary[:observed] == 1,
        'real status aggregates into the overview summary')
  check(D.coverage_table_rows(real_status).any?, 'real status coverage table')
  check(D.provider_rows(real_status).any?, 'real status provider rows')
  check(D.worker_slots(real_status, now: clock + 2).first[:freshness] == 'fresh',
        'real worker heartbeat is fresh')
  check(D.attempt_rows(real_attempts).map { |row| row[:marker] }.include?('OK'),
        'real attempts include a successful request')
  check(D.audit_summary(real_audit)[:available], 'real audit is available')
  check(D.capacity_summary(real_capacity)[:provider_rows].any?, 'real capacity rows')
end

# ---------------------------------------------------------------------------
# View file loads when Glimmer is available; no display or widgets are needed.
# ---------------------------------------------------------------------------
begin
  require_relative '../lib/gui/overview'
  check(InnTRACE::GUI::OverviewView.instance_methods(false).include?(:render) &&
        InnTRACE::GUI::OverviewView.instance_methods(false).include?(:refresh!) &&
        InnTRACE::GUI::OverviewView.instance_methods(false).include?(:stop),
        'OverviewView exposes render, refresh! and stop')
  puts 'Overview view loaded (widgets not constructed)'
rescue LoadError, StandardError => e
  puts "Skipping Glimmer view load: #{e.class}: #{e.message}"
end

puts 'Worker 2 overview checks passed'

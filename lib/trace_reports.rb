require_relative 'trace_store'

class TraceReports
  def initialize(db, time = Time.now.utc)
    @db = db
    @now = time.to_i
    @day = db.literal(time.to_date)
    @horizon = db.literal(time.to_date + TraceStore::DAYS - 1)
  end

  def status
    coverage = @db.sql(<<~SQL)
      WITH states AS MATERIALIZED (
        SELECT j.*,i.guests,i.nights,
          CASE WHEN supported=0 OR last_state='unsupported' THEN 'unsupported'
               WHEN failures>0 THEN 'failed'
               WHEN last_observed IS NULL THEN 'unseen'
               WHEN fresh_until<=#{@now} THEN 'stale'
               ELSE last_state END AS state
        FROM survey_job j JOIN itinerary i ON i.id=j.itinerary_id
        WHERE j.active=1 AND j.arrival BETWEEN #{@day} AND #{@horizon}
      ), dimensions(dimension) AS (VALUES ('stream'),('property'),('arrival'),('occupancy'),('stay_length')),
      buckets AS (
        SELECT states.*,dimension, CASE dimension
          WHEN 'property' THEN property_id WHEN 'arrival' THEN arrival WHEN 'occupancy' THEN guests
          WHEN 'stay_length' THEN nights ELSE 'all' END AS bucket
        FROM states CROSS JOIN dimensions
      )
      SELECT provider,profile_id,dimension,bucket,count(*) AS planned,
        count(last_observed) AS observed,
        count(*) FILTER (WHERE state='unseen') AS unseen,
        count(*) FILTER (WHERE state='failed') AS failed,
        count(*) FILTER (WHERE state='stale') AS stale,
        count(*) FILTER (WHERE state='unsupported') AS unsupported,
        count(*) FILTER (WHERE state='available') AS available,
        count(*) FILTER (WHERE state='unavailable') AS unavailable,
        count(*) FILTER (WHERE last_state='available') AS last_available,
        count(*) FILTER (WHERE last_state='unavailable') AS last_unavailable,
        count(*) FILTER (WHERE supported=1 AND request_id IS NULL AND due<=#{@now}) AS queued,
        count(request_id) AS leased, min(last_source_at) AS oldest_source_at,
        min(last_observed) AS oldest_observed_at,max(last_observed) AS last_observed_at
      FROM buckets GROUP BY provider,profile_id,dimension,bucket ORDER BY provider,profile_id,dimension,bucket;
    SQL
    controls = @db.sql(<<~SQL)
      SELECT c.*,
        CASE WHEN open_until>#{@now} THEN 'open'
             WHEN failure_streak>0 THEN 'half_open' ELSE 'closed' END AS circuit,
        (SELECT count(*) FROM request_attempt r WHERE r.provider=c.provider AND finished_at IS NULL) AS in_flight
      FROM provider_control c ORDER BY provider;
    SQL
    controls.each do |row|
      row['policy'] = JSON.parse(row['policy']) if row['policy']
      row['daily_used_current'] = row['utc_day'] == Time.at(@now).utc.strftime('%F') ? row['daily_used'] : 0
      row['monthly_used_current'] = row['utc_month'] == Time.at(@now).utc.strftime('%Y-%m') ? row['monthly_used'] : 0
    end
    attempts = @db.sql(<<~SQL)
      SELECT provider,profile_id,kind,coalesce(outcome,'in_flight') AS outcome,failure,http_status,
             count(*) AS requests,avg(finished_at-reserved_at) AS mean_seconds,
             sum((SELECT count(*) FROM quote_observation o WHERE o.request_id=a.id)) AS observations
      FROM request_attempt a WHERE reserved_at>=#{@now - 86_400}
      GROUP BY provider,profile_id,kind,coalesce(outcome,'in_flight'),failure,http_status
      ORDER BY provider,profile_id,kind,outcome;
    SQL
    estimates = capacity(controls)
    {'coverage' => coverage, 'providers' => controls, 'last_24h_attempts' => attempts,
     'capacity' => estimates, 'worker_capacity' => worker_capacity(estimates), 'run' => latest_run, 'workers' => workers}
  end

  def attempts(limit)
    @db.sql(<<~SQL)
      SELECT a.id,a.run_id,a.worker_id,a.provider,a.profile_id,a.kind,a.reserved_at,a.started_at_ms,
        a.lease_until,a.finished_at,a.outcome,a.failure,a.http_status,a.retry_after,
        (SELECT count(*) FROM attempt_job j WHERE j.request_id=a.id) AS itinerary_count,
        (SELECT count(*) FROM quote_observation o WHERE o.request_id=a.id) AS observation_count
      FROM request_attempt a WHERE true #{report_filters('a')}
      ORDER BY a.reserved_at DESC,a.rowid DESC LIMIT #{Integer(limit)};
    SQL
  end

  def presets
    @db.sql(<<~SQL)
      SELECT l.property_id AS id,l.provider,l.external_id AS listing,j.profile_id,
        EXISTS(SELECT 1 FROM survey_target t WHERE t.listing_id=l.id AND t.profile_id=j.profile_id) AS active,
        count(j.id) FILTER (WHERE j.arrival BETWEEN #{@day} AND #{@horizon}) AS planned,
        count(j.last_observed) FILTER (WHERE j.arrival BETWEEN #{@day} AND #{@horizon}) AS observed
      FROM provider_listing l LEFT JOIN survey_job j ON j.listing_id=l.id
      GROUP BY l.id,j.profile_id ORDER BY l.property_id,l.provider,j.profile_id,l.id;
    SQL
  end

  def audit
    problems = @db.sql('PRAGMA foreign_key_check')
    expected = @db.sql(<<~SQL)
      SELECT t.listing_id,t.profile_id,s.provider,json_array_length(s.policy,'$.guests') *
        json_array_length(s.policy,'$.nights') * #{TraceStore::DAYS} AS expected,
        count(j.id) AS actual
      FROM survey_target t JOIN provider_listing l ON l.id=t.listing_id
      JOIN survey_stream s ON s.provider=l.provider AND s.profile_id=t.profile_id
      LEFT JOIN survey_job j ON j.listing_id=t.listing_id AND j.profile_id=t.profile_id
        AND j.active=1 AND j.arrival BETWEEN #{@day} AND #{@horizon}
      WHERE s.policy IS NOT NULL GROUP BY t.listing_id,t.profile_id HAVING actual<>expected;
    SQL
    orphaned_leases = @db.sql(<<~SQL).first.fetch('n')
      SELECT count(*) AS n FROM survey_job j JOIN request_attempt a ON a.id=j.request_id
      WHERE a.finished_at IS NOT NULL OR NOT EXISTS
        (SELECT 1 FROM attempt_job aj WHERE aj.job_id=j.id AND aj.request_id=a.id);
    SQL
    issues = []
    issues << "#{problems.size} foreign-key violations" unless problems.empty?
    issues << "#{expected.size} listing profiles have missing or extra itinerary combinations" unless expected.empty?
    issues << "#{orphaned_leases} jobs have inconsistent leases" if orphaned_leases.positive?
    {'ok' => issues.empty?, 'issues' => issues, 'schema_version' => @db.schema_version,
     'foreign_key_examples' => problems.first(5), 'coverage_gaps' => expected, 'run' => latest_run,
     'counts' => @db.sql(<<~SQL).first}
       SELECT (SELECT count(*) FROM itinerary) AS itineraries,
              (SELECT count(*) FROM quote_observation) AS observations,
              (SELECT count(*) FROM request_attempt) AS attempts,
              (SELECT count(*) FROM ingestion_run) AS runs;
     SQL
  end

  def history(property, arrival, guests, nights, mode)
    where = <<~SQL
      j.property_id=#{@db.literal(property)} AND j.arrival=#{@db.literal(arrival)}
        AND i.guests=#{Integer(guests)} AND i.nights=#{Integer(nights)}
        #{report_filters('j')}
    SQL
    rows = @db.sql(<<~SQL)
      WITH checks AS (
        SELECT o.*, j.property_id,j.arrival,i.departure,l.external_id AS listing,
          lag(o.id) OVER w AS prior_id,lag(o.amount_minor) OVER w AS prior_amount,
          lag(o.availability) OVER w AS prior_availability,lag(o.tax) OVER w AS prior_tax
        FROM survey_job j JOIN itinerary i ON i.id=j.itinerary_id JOIN provider_listing l ON l.id=j.listing_id
        JOIN quote_observation o ON o.job_id=j.id
        WHERE #{where} WINDOW w AS (PARTITION BY j.id ORDER BY o.observed_at,o.id)
      )
      SELECT * FROM checks ORDER BY provider,profile_id,job_id,observed_at,id;
    SQL
    case mode
    when 'observations' then rows
    when 'changes'
      rows.select { |row| changed?(row) }.map do |row|
        row.merge('observed_utc' => utc(row['observed_at']),
          'prior_cents' => row['currency'] == 'EUR' ? row['prior_amount'] : nil,
          'total_cents' => row['currency'] == 'EUR' ? row['amount_minor'] : nil,
          'change_cents' => row['currency'] == 'EUR' ? price_delta(row) : nil,
          'change_minor' => price_delta(row))
      end
    when 'history'
      rows.slice_before { |row| changed?(row) }.map do |group|
        first, last = group.first, group.last
        euros = first['currency'] == 'EUR'
        availability = {'available' => 'priced', 'unavailable' => 'no_offer'}.fetch(first['availability'], first['availability'])
        first.slice('provider','profile_id','listing','currency','amount_minor','tax').merge(
          'availability' => availability, 'state' => first['availability'],
          'first_seen_utc' => utc(first['observed_at']), 'last_confirmed_utc' => utc(last['observed_at']),
          'checks' => group.size, 'total_eur' => euros ? first['amount_minor']&.fdiv(100) : nil,
          'change_eur' => euros ? price_delta(first)&.fdiv(100) : nil,
          'change_minor' => price_delta(first),
          'last_cache_state' => last['cache_state'], 'last_upstream_at' => last['upstream_at'])
      end
    end
  end

  # Existing percentile and nightly SQL are EUR reports. Scope them to one
  # provider/profile so independent quotes and different currencies never mix.
  def eur_report(statement)
    streams = @db.sql(<<~SQL)
      SELECT s.provider,s.profile_id
      FROM survey_stream s JOIN survey_profile p ON p.id=s.profile_id
      WHERE p.currency='EUR' #{report_filters('s')}
      ORDER BY s.provider,s.profile_id;
    SQL
    raise 'Select one EUR stream with INNTRACE_REPORT_PROVIDER and INNTRACE_REPORT_PROFILE' if streams.size > 1
    return [] if streams.empty?
    stream = streams.first
    @db.sql(<<~SQL)
      CREATE TEMP VIEW stay AS SELECT id,property_id,arrival,guests,nights FROM itinerary;
      CREATE TEMP VIEW observation AS
        SELECT i.id AS stay_id, o.observed_at AS observed,
               CASE WHEN o.availability='available' THEN o.amount_minor END AS total_cents
        FROM itinerary i JOIN quote_observation o ON o.id=(
          SELECT candidate.id FROM survey_job j JOIN quote_observation candidate ON candidate.job_id=j.id
          WHERE j.itinerary_id=i.id AND j.provider=#{@db.literal(stream['provider'])}
            AND j.profile_id=#{@db.literal(stream['profile_id'])}
          ORDER BY (candidate.cache_state<>'unknown' OR candidate.upstream_at IS NOT NULL OR candidate.request_id IS NULL) DESC,
                   min(coalesce(candidate.upstream_at,candidate.observed_at),candidate.observed_at) DESC,
                   candidate.id DESC LIMIT 1
        );
      #{statement}
    SQL
  end

  private

  def changed?(row)
    row['prior_id'].nil? || row['prior_availability'] != row['availability'] ||
      row['prior_amount'] != row['amount_minor'] || row['prior_tax'] != row['tax']
  end

  def price_delta(row)
    row['amount_minor'] - row['prior_amount'] if row['amount_minor'] && row['prior_amount']
  end

  def utc(seconds)
    Time.at(seconds).utc.strftime('%F %T')
  end

  def report_filters(table)
    {'provider' => ENV['INNTRACE_REPORT_PROVIDER'], 'profile_id' => ENV['INNTRACE_REPORT_PROFILE']}
      .filter_map { |field, value| "AND #{table}.#{field}=#{@db.literal(value)}" if value }.join(' ')
  end

  def latest_run
    @db.sql('SELECT * FROM ingestion_run ORDER BY started_at DESC,rowid DESC LIMIT 1').first
  end

  def workers
    @db.sql(<<~SQL)
      SELECT w.*, CASE WHEN state IN ('starting','idle','busy')
        THEN last_heartbeat IS NOT NULL AND last_heartbeat>#{@now - 10} ELSE 0 END AS heartbeat_recent
      FROM worker_health w WHERE run_id=(SELECT id FROM ingestion_run ORDER BY started_at DESC,rowid DESC LIMIT 1)
      ORDER BY slot;
    SQL
  end

  public

  def capacity(controls = @db.sql('SELECT provider, policy FROM provider_control WHERE policy IS NOT NULL ORDER BY provider'))
    rows = @db.sql(<<~SQL)
      SELECT s.provider,s.profile_id,s.policy,count(t.listing_id) AS properties
      FROM survey_stream s JOIN provider_listing l ON l.provider=s.provider
      JOIN survey_target t ON t.listing_id=l.id AND t.profile_id=s.profile_id
      WHERE s.policy IS NOT NULL GROUP BY s.provider,s.profile_id;
    SQL
    controls.filter_map do |control|
      policy = control['policy']
      next unless policy
      policy = JSON.parse(policy) if policy.is_a?(String)
      estimates = rows.select { |row| row['provider'] == control['provider'] }.map do |row|
        profile = JSON.parse(row['policy'])
        guests = profile.fetch('guests').count { |n| n <= policy['max_adults'] }
        nights = profile.fetch('nights').count { |n| n <= policy['max_nights'] }
        one_night = profile.fetch('nights').include?(1)
        near = profile['near_days'] + 1
        far = TraceStore::DAYS - near
        near_requests = request_count(near, row['properties'], guests, nights, one_night, policy)
        far_requests = request_count(far, row['properties'], guests, nights, one_night, policy)
        window_requests = request_count(TraceStore::DAYS, row['properties'], guests, nights, one_night, policy)
        added_daily = request_count(1, row['properties'], guests, nights, one_night, policy)
        refresh_requests = near_requests * 24.0 / profile['near_refresh_hours'] +
          far_requests * 24.0 / profile['refresh_hours']
        {'profile_id' => row['profile_id'], 'properties' => row['properties'],
         'initial_requests_best_case' => window_requests, 'rollover_requests_per_day' => added_daily,
         'refresh_requests_per_day' => refresh_requests.round(2),
         'near_refresh_hours' => profile['near_refresh_hours'], 'refresh_hours' => profile['refresh_hours'],
         'refresh_percent' => profile['refresh_percent']}
      end
      spacing = policy['spacing_seconds']
      cap = [policy['daily_requests'], policy['monthly_requests'] / 31.0,
             86_400.0 * policy['concurrency'] / policy['request_seconds']]
      cap << 86_400.0 / spacing if spacing.positive?
      sustainable = cap.min
      rollover = estimates.sum { |r| r['rollover_requests_per_day'] }
      refresh = estimates.sum { |r| r['refresh_requests_per_day'] }
      demand = rollover + refresh
      initial = estimates.sum { |r| r['initial_requests_best_case'] }
      cost = policy['request_cost_micros']
      interval_multiplier = if refresh.zero?
                              1
                            elsif sustainable > rollover
                              [1, (refresh / (sustainable - rollover)).ceil].max
                            end
      estimates.each do |stream|
        stream['estimated_sustainable_near_hours'] = interval_multiplier && stream['near_refresh_hours'] * interval_multiplier
        stream['estimated_sustainable_far_hours'] = interval_multiplier && stream['refresh_hours'] * interval_multiplier
      end
      {'provider' => control['provider'], 'streams' => estimates,
       'assumed_request_seconds' => policy['request_seconds'],
       'initial_requests_best_case' => initial,
       'minimum_initial_days_at_sustainable_rate' => initial.fdiv(sustainable).ceil,
       'sustainable_requests_per_day_upper_bound' => sustainable.round(2),
       'target_requests_per_day' => demand.round(2), 'coverage_exceeds_capacity' => demand > sustainable,
       'minimum_refresh_interval_multiplier' => interval_multiplier,
       'initial_cost_micros' => cost && initial * cost,
       'target_daily_cost_micros' => cost && (demand * cost).round}
    end
  end

  def worker_capacity(estimates)
    seconds = estimates.sum { |row| row['target_requests_per_day'] * row['assumed_request_seconds'] }
    available = TraceConfig::WORKERS * 86_400
    {'workers' => TraceConfig::WORKERS, 'required_worker_seconds_per_day' => seconds.round(2),
     'available_worker_seconds_per_day' => available, 'coverage_exceeds_capacity' => seconds > available}
  end

  private

  def request_count(days, properties, guests, nights, one_night, policy)
    calendar = policy['calendar_days']
    if one_night && calendar.positive?
      properties * guests * (days * (nights - 1) + (days + calendar - 1) / calendar)
    else
      days * ((properties + policy['batch_size'] - 1) / policy['batch_size']) * guests * nights
    end
  end
end

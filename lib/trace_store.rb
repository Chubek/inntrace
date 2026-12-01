require 'securerandom'
require_relative 'store'
require_relative 'trace_provider'

class TraceStore < Store
  VERSION = 3
  LEASE_SECONDS = 90
  DAYS = 365

  def self.with_coordinator_lock(path)
    path = File.expand_path(path)
    path = File.exist?(path) ? File.realpath(path) : File.join(File.realpath(File.dirname(path)), File.basename(path))
    raise 'SQLite database must not have hard links' if File.exist?(path) && File.stat(path).nlink > 1
    File.open(path + '.lock', File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |lock|
      raise 'Another TRACE coordinator owns this database' unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      yield new(path)
    end
  end

  def initialize(path, readonly: false)
    super(path, readonly: readonly, initialize_schema: false)
    version = schema_version
    raise "Unsupported TRACE schema version #{version}" if version > VERSION
    return if readonly || version == VERSION

    legacy = if version.zero?
               File.read(File.join(__dir__, '../sql/schema.sql')).delete_prefix("PRAGMA journal_mode=WAL;\n")
             end
    migrations = []
    migrations << File.read(File.join(__dir__, '../sql/002_trace.sql')) if version < 2
    migrations << File.read(File.join(__dir__, '../sql/003_market_language.sql')) if version < 3
    sql("PRAGMA journal_mode=WAL;\nBEGIN IMMEDIATE;\n#{legacy}\n#{migrations.join("\n")}\nCOMMIT;")
  end

  def plan_survey(config, today, now)
    now = Integer(now)
    start, finish = window(today)
    registrations = config.properties.map do |property, sources|
      ids = sources.map do |name, external|
        "INSERT INTO provider_listing(provider,external_id,property_id)
         VALUES(#{literal(name)},#{literal(external)},#{literal(property)})
         ON CONFLICT(provider,external_id) DO UPDATE SET property_id=excluded.property_id
         WHERE provider_listing.property_id<>excluded.property_id;"
      end
      "INSERT OR IGNORE INTO canonical_property VALUES(#{literal(property)}); #{ids.join("\n")}"
    end
    plans = config.streams.map do |profile, name, options|
      source = literal(name)
      profile_id = literal(profile.fetch('id'))
      language = profile['market_language'] ? literal(profile['market_language']) : 'NULL'
      listings = config.properties.filter_map { |_, mapping| literal(mapping[name]) if mapping.key?(name) }
      guest_values = profile.fetch('guests').map { |n| "(#{n})" }.join(',')
      night_values = profile.fetch('nights').map { |n| "(#{n})" }.join(',')
      dimensions = "i.guests IN (#{profile['guests'].join(',')}) AND i.nights IN (#{profile['nights'].join(',')})"
      fresh_until = refresh_deadline(profile, 'j.arrival', 'j.last_source_at')
      <<~SQL
        INSERT INTO provider_control(provider,policy) VALUES(#{source},#{literal(JSON.generate(config.providers.fetch(name)))})
        ON CONFLICT(provider) DO UPDATE SET policy=excluded.policy;
        INSERT INTO survey_profile(id,market,currency,rooms,children,platform,market_language)
        VALUES(#{profile_id},#{literal(profile['market'])},#{literal(profile['currency'])},1,0,'desktop',#{language})
        ON CONFLICT(id) DO UPDATE SET market=excluded.market,currency=excluded.currency,market_language=excluded.market_language
        WHERE market<>excluded.market OR currency<>excluded.currency OR market_language IS NOT excluded.market_language;
        INSERT INTO survey_stream(profile_id,provider,policy)
          VALUES(#{profile_id},#{source},#{literal(JSON.generate(profile))})
          ON CONFLICT(profile_id,provider) DO UPDATE SET policy=excluded.policy;
        INSERT INTO survey_target
          SELECT id,#{profile_id} FROM provider_listing WHERE provider=#{source}
          AND external_id IN (#{listings.join(',')});
        WITH RECURSIVE dates(arrival) AS (
          SELECT #{start} UNION ALL SELECT date(arrival,'+1 day') FROM dates WHERE arrival<#{finish}
        ), incomplete AS MATERIALIZED (
          SELECT l.property_id,d.arrival FROM survey_target t JOIN provider_listing l ON l.id=t.listing_id
          CROSS JOIN dates d WHERE t.profile_id=#{profile_id} AND l.provider=#{source}
          AND (SELECT count(*) FROM itinerary i WHERE i.property_id=l.property_id AND i.arrival=d.arrival
            AND #{dimensions}) < #{profile['guests'].size * profile['nights'].size}
        ), guests(n) AS (VALUES #{guest_values}), nights(n) AS (VALUES #{night_values})
        INSERT INTO itinerary(property_id,arrival,guests,nights)
          SELECT d.property_id,d.arrival,g.n,n.n FROM incomplete d CROSS JOIN guests g CROSS JOIN nights n
          WHERE true
          ON CONFLICT(property_id,arrival,guests,nights) DO NOTHING;
        INSERT INTO survey_job(itinerary_id,arrival,property_id,listing_id,provider,profile_id,active,supported,due)
          SELECT i.id,i.arrival,i.property_id,l.id,l.provider,#{profile_id},1,
                 i.guests<=#{options['max_adults']} AND i.nights<=#{options['max_nights']},#{now}
          FROM survey_target t JOIN provider_listing l ON l.id=t.listing_id
          JOIN itinerary i ON i.property_id=l.property_id
          WHERE t.profile_id=#{profile_id} AND l.provider=#{source}
            AND i.arrival BETWEEN #{start} AND #{finish}
            AND #{dimensions}
          ON CONFLICT(itinerary_id,listing_id,profile_id) DO UPDATE SET active=1,supported=excluded.supported
          WHERE survey_job.active=0 OR survey_job.supported<>excluded.supported;
        UPDATE survey_job SET active=0 WHERE active=1 AND provider=#{source} AND profile_id=#{profile_id}
          AND itinerary_id IN (SELECT id FROM itinerary WHERE arrival BETWEEN #{start} AND #{finish}
            AND (guests NOT IN (#{profile['guests'].join(',')}) OR nights NOT IN (#{profile['nights'].join(',')})));
        UPDATE survey_job AS j SET fresh_until=#{fresh_until},
          due=CASE WHEN failures=0 THEN max(last_observed+60,#{fresh_until}) ELSE due END
          WHERE profile_id=#{profile_id} AND provider=#{source} AND active=1 AND request_id IS NULL
            AND arrival BETWEEN #{start} AND #{finish} AND last_source_at IS NOT NULL AND fresh_until IS NOT #{fresh_until};
      SQL
    end
    sql(<<~SQL)
      BEGIN IMMEDIATE;
      DELETE FROM survey_target;
      UPDATE provider_control SET policy=NULL WHERE policy IS NOT NULL;
      UPDATE survey_stream SET policy=NULL WHERE policy IS NOT NULL;
      #{registrations.join("\n")}
      #{plans.join("\n")}
      UPDATE survey_job AS j SET active=0 WHERE active=1 AND (
        j.arrival<#{start} OR j.arrival>#{finish} OR NOT EXISTS (
          SELECT 1 FROM survey_target d WHERE d.listing_id=j.listing_id AND d.profile_id=j.profile_id));
      COMMIT;
    SQL
  end

  def begin_run(id, now)
    # The coordinator lock can only be obtained once all old workers exited.
    sql(<<~SQL)
      BEGIN IMMEDIATE;
      UPDATE provider_control AS c SET next_start_ms=max(next_start_ms,
        (#{now}+1+coalesce(json_extract(policy,'$.spacing_seconds'),0))*1000)
        WHERE EXISTS(SELECT 1 FROM request_attempt a WHERE a.provider=c.provider AND a.finished_at IS NULL);
      UPDATE survey_job SET request_id=NULL,failures=failures+1,
        due=#{now}+min(3600,(60 << min(failures,6))+(random() & 31))
        WHERE request_id IN (SELECT id FROM request_attempt WHERE finished_at IS NULL);
      UPDATE request_attempt SET finished_at=#{now},outcome='abandoned',failure='interrupted' WHERE finished_at IS NULL;
      UPDATE worker_health SET state='stopped' WHERE run_id IN (SELECT id FROM ingestion_run WHERE finished_at IS NULL);
      UPDATE ingestion_run SET finished_at=#{now},outcome='interrupted' WHERE finished_at IS NULL;
      INSERT INTO ingestion_run(id,started_at) VALUES(#{literal(id)},#{now});
      COMMIT;
    SQL
  end

  def provider_hold_until(provider)
    sql("SELECT open_until FROM provider_control WHERE provider=#{literal(provider)};").first.fetch('open_until')
  end

  def end_run(id, now, outcome)
    sql("UPDATE ingestion_run SET finished_at=#{now},outcome=#{literal(outcome)} WHERE id=#{literal(id)};")
  end

  def worker_health(run, workers)
    values = workers.map do |worker|
      [literal(run), worker.slot, literal(worker.id), worker.pid || 0, worker.heartbeat || 'NULL',
       literal(worker.state), worker.restarts].join(',')
    end
    return if values.empty?
    sql(<<~SQL)
      INSERT INTO worker_health VALUES #{values.map { |row| "(#{row})" }.join(',')}
      ON CONFLICT(run_id,slot) DO UPDATE SET
        worker_id=excluded.worker_id,pid=excluded.pid,last_heartbeat=excluded.last_heartbeat,
        state=excluded.state,restarts=excluded.restarts;
    SQL
  end

  def claim(run, worker, profile, name, options, time)
    now = time.to_i
    now_ms = (time.to_r * 1000).floor
    start, finish = window(time.to_date)
    profile_id = literal(profile.fetch('id'))
    provider = literal(name)
    request, lease = [SecureRandom.uuid, SecureRandom.uuid].map { |id| literal(id) }
    day, month = [time.strftime('%F'), time.strftime('%Y-%m')].map { |period| literal(period) }
    stream = "profile_id=#{profile_id} AND provider=#{provider}"
    eligible = ->(prefix) do
      "#{prefix}profile_id=#{profile_id} AND #{prefix}provider=#{provider} AND #{prefix}active=1
       AND #{prefix}supported=1 AND #{prefix}request_id IS NULL AND #{prefix}due<=#{now}
       AND #{prefix}arrival BETWEEN #{start} AND #{finish}"
    end
    initial = "(SELECT id FROM survey_job WHERE #{eligible.call('')} AND last_observed IS NULL ORDER BY arrival,due,id LIMIT 1)"
    refresh = "(SELECT id FROM survey_job WHERE #{eligible.call('')} AND last_observed IS NOT NULL ORDER BY due,arrival,id LIMIT 1)"
    calendar_days = options.fetch('calendar_days')
    size = options.fetch('batch_size')
    rows = sql(<<~SQL)
      BEGIN IMMEDIATE;
      CREATE TEMP TABLE seed AS
        SELECT j.id,j.listing_id,j.arrival,j.force_stay,i.guests,i.nights,
               CASE WHEN #{calendar_days}>0 AND i.nights=1 AND j.force_stay=0 THEN 'calendar' ELSE 'stay' END AS kind
        FROM survey_stream s JOIN provider_control c USING(provider)
        JOIN survey_job j ON j.id=CASE WHEN (s.turn % 100)+#{profile.fetch('refresh_percent')}>=100
          THEN coalesce(#{refresh},#{initial}) ELSE coalesce(#{initial},#{refresh}) END
        JOIN itinerary i ON i.id=j.itinerary_id
        WHERE s.profile_id=#{profile_id} AND s.provider=#{provider}
          AND c.next_start_ms<=#{now_ms} AND c.open_until<=#{now}
          AND c.utc_day<=#{day} AND (c.utc_day<>#{day} OR c.daily_used<#{options.fetch('daily_requests')})
          AND c.utc_month<=#{month} AND (c.utc_month<>#{month} OR c.monthly_used<#{options.fetch('monthly_requests')})
          AND (SELECT count(*) FROM request_attempt WHERE provider=#{provider} AND finished_at IS NULL)
            < CASE WHEN c.failure_streak>0 THEN 1 ELSE #{options.fetch('concurrency')} END;
      CREATE TEMP TABLE selected(id INTEGER PRIMARY KEY);
      INSERT INTO selected SELECT id FROM seed;
      INSERT OR IGNORE INTO selected
        SELECT j.id FROM seed JOIN itinerary i ON i.arrival=seed.arrival AND i.guests=seed.guests AND i.nights=seed.nights
        JOIN survey_job j ON j.itinerary_id=i.id
        WHERE seed.kind='stay' AND j.id<>seed.id AND #{eligible.call('j.')}
        ORDER BY j.due,j.id LIMIT #{size - 1};
      INSERT OR IGNORE INTO selected
        WITH RECURSIVE calendar_jobs(id,arrival,offset) AS (
          SELECT id,arrival,1 FROM seed WHERE kind='calendar'
          UNION ALL
          SELECT s.id,s.arrival,c.offset+1 FROM calendar_jobs c CROSS JOIN seed
          JOIN survey_job s ON s.listing_id=seed.listing_id AND s.arrival=date(c.arrival,'+1 day')
          JOIN itinerary i ON i.id=s.itinerary_id
          WHERE c.offset<#{calendar_days} AND i.nights=1 AND i.guests=seed.guests
            AND s.force_stay=0 AND #{eligible.call('s.')}
        )
        SELECT id FROM calendar_jobs WHERE offset>1;
      INSERT INTO request_attempt(id,run_id,worker_id,lease_token,profile_id,provider,kind,reserved_at,lease_until,breaker_epoch)
        SELECT #{request},#{literal(run)},#{literal(worker)},#{lease},#{profile_id},#{provider},
               CASE WHEN (SELECT count(*) FROM selected)=1 THEN 'stay' ELSE seed.kind END,
               #{now},#{now + LEASE_SECONDS},c.breaker_epoch
        FROM seed JOIN provider_control c ON c.provider=#{provider};
      INSERT INTO attempt_job
        SELECT #{request},id,#{profile_id},#{provider} FROM selected;
      UPDATE survey_job SET request_id=#{request} WHERE id IN (SELECT id FROM selected);
      UPDATE provider_control SET
        daily_used=CASE WHEN utc_day=#{day} THEN daily_used+1 ELSE 1 END,utc_day=#{day},
        monthly_used=CASE WHEN utc_month=#{month} THEN monthly_used+1 ELSE 1 END,utc_month=#{month},
        next_start_ms=#{now_ms + 1000 * options.fetch('spacing_seconds')}
        WHERE provider=#{provider} AND EXISTS (SELECT 1 FROM seed);
      UPDATE survey_stream SET turn=(turn+#{profile.fetch('refresh_percent')}) % 100
        WHERE #{stream} AND EXISTS (SELECT 1 FROM seed);
      SELECT j.id,i.arrival,i.departure,i.guests,i.nights,l.external_id AS listing,
             r.id AS request_id,r.worker_id,r.lease_token,r.kind,r.reserved_at,r.lease_until
      FROM selected t JOIN survey_job j ON j.id=t.id JOIN itinerary i ON i.id=j.itinerary_id
      JOIN provider_listing l ON l.id=j.listing_id JOIN request_attempt r ON r.id=j.request_id ORDER BY i.arrival,j.id;
      COMMIT;
    SQL
    return if rows.empty?

    identity = rows.first.slice('request_id', 'worker_id', 'lease_token', 'kind', 'reserved_at', 'lease_until')
    identity.merge('provider' => name, 'profile_id' => profile['id'], 'market' => profile['market'],
      'market_language' => profile['market_language'], 'currency' => profile['currency'],
      'jobs' => rows.map { |row| row.slice('id','arrival','departure','guests','nights','listing') })
  end

  # Return the next time capacity and due work overlap; in-flight completions
  # and replanning also invalidate this estimate.
  def next_claim_at(today, time, bounded:)
    now = time.to_i
    day, month = today.strftime('%F'), today.strftime('%Y-%m')
    midnight = Time.utc(today.year, today.month, today.day).to_i + 86_400
    next_month = today.next_month
    month_boundary = Time.utc(next_month.year, next_month.month, 1).to_i
    start, finish = window(today)
    waits = sql(<<~SQL).filter_map do |row|
      SELECT c.*,(SELECT min(j.due) FROM survey_job j
        WHERE j.profile_id=s.profile_id AND j.provider=s.provider AND j.active=1 AND j.supported=1
          AND j.request_id IS NULL AND j.arrival BETWEEN #{start} AND #{finish}) AS due,
        (SELECT count(*) FROM request_attempt a WHERE a.provider=c.provider AND a.finished_at IS NULL) AS in_flight
      FROM survey_stream s JOIN provider_control c USING(provider) WHERE s.policy IS NOT NULL;
    SQL
      due = row['due']
      next unless due
      policy = JSON.parse(row['policy'])
      next if row['in_flight'] >= (row['failure_streak'].positive? ? 1 : policy['concurrency'])
      daily_blocked = row['utc_day'] > day || row['utc_day'] == day && row['daily_used'] >= policy['daily_requests']
      monthly_blocked = row['utc_month'] > month || row['utc_month'] == month && row['monthly_used'] >= policy['monthly_requests']
      if bounded
        next if daily_blocked || monthly_blocked || row['open_until'] > now || due > now
      end
      [due, row['open_until'], row['next_start_ms'].fdiv(1000),
       daily_blocked ? midnight : 0, monthly_blocked ? month_boundary : 0].max
    end
    earliest = waits.min
    [time.to_f + 0.05, earliest].max if earliest
  end

  def finish(job, profile, now, observations: [], failure: nil, http_status: nil, retry_after: nil,
             observed_at: now, started_at_ms: nil, abandoned: false)
    now = Integer(now)
    request = literal(job.fetch('request_id'))
    provider = literal(job.fetch('provider'))
    profile_id = literal(job.fetch('profile_id'))
    calendar = job.fetch('kind') == 'calendar'
    expiration = abandoned ? '' : "AND lease_until>#{now}"
    outcome = if abandoned
                'abandoned'
              elsif failure
                'error'
              elsif observations.size == job.fetch('jobs').size
                'success'
              else
                failure = 'incomplete'
                'partial'
              end
    retry_after = retry_after.nil? ? nil : Integer(retry_after).clamp(0, 2**53)
    observed_at = Integer(observed_at)
    started_at_ms = started_at_ms ? Integer(started_at_ms) : 'NULL'
    spacing_base = abandoned ? (now + 1) * 1000 : started_at_ms
    status = http_status ? Integer(http_status) : 'NULL'
    retry_value = retry_after || 'NULL'
    shared = TraceProvider::SHARED_FAILURES.include?(failure) || retry_after.to_i.positive?
    quote_values = observations.map do |quote|
      [Integer(quote.fetch('job_id')), quote['upstream_at'] ? Integer(quote['upstream_at']) : 'NULL',
       literal(quote.fetch('availability')), quote['amount_minor'] ? Integer(quote['amount_minor']) : 'NULL',
       literal(quote.fetch('currency')), literal(quote.fetch('tax')),
       literal(quote.fetch('provenance')), literal(quote.fetch('cache_state'))].join(',')
    end
    staged_quotes = if quote_values.empty?
                      ''
                    else
                      "INSERT INTO received VALUES #{quote_values.map { |values| "(#{values})" }.join(',')};"
                    end
    origin = "min(coalesce(q.upstream_at,#{observed_at}),#{observed_at})"
    known_origin = "(q.cache_state<>'unknown' OR q.upstream_at IS NOT NULL)"
    latest = "j.last_source_at IS NULL OR (#{known_origin} AND #{origin}>=j.last_source_at)"
    freshness = "CASE WHEN #{known_origin} THEN #{refresh_deadline(profile, 'j.arrival', origin)} ELSE #{observed_at} END"
    refreshed = "CASE WHEN #{latest} THEN #{freshness} ELSE j.fresh_until END"
    deferred = failure == 'deferred'
    calendar_fallback = calendar && %w[incomplete rejected invalid_response].include?(failure)
    retry_due = deferred ? "max(due,#{now + 1})" :
      "#{now}+max(#{retry_after.to_i},min(3600,(60 << min(failures,6))+(random() & 31)))"
    breaker = if shared
                <<~SQL
                  UPDATE provider_control SET failure_streak=failure_streak+1,breaker_epoch=breaker_epoch+1,
                    open_until=max(open_until,#{now}+max(#{retry_after.to_i},
                      min(3600,(60 << min(failure_streak,6))+(random() & 31))))
                  WHERE provider=#{provider} AND EXISTS (SELECT 1 FROM accepted);
                SQL
              elsif outcome == 'success' || outcome == 'partial' && observations.any?
                <<~SQL
                  UPDATE provider_control SET failure_streak=0,open_until=0
                  WHERE provider=#{provider} AND EXISTS (SELECT 1 FROM accepted a WHERE a.breaker_epoch=provider_control.breaker_epoch);
                SQL
              else
                ''
              end
    sql(<<~SQL).first.fetch('accepted') == 1
      BEGIN IMMEDIATE;
      CREATE TEMP TABLE accepted AS SELECT id,breaker_epoch FROM request_attempt
        WHERE id=#{request} AND worker_id=#{literal(job.fetch('worker_id'))}
          AND lease_token=#{literal(job.fetch('lease_token'))} AND profile_id=#{profile_id}
          AND provider=#{provider} AND finished_at IS NULL #{expiration};
      CREATE TEMP TABLE received(id INTEGER PRIMARY KEY,upstream_at,availability,amount_minor,currency,tax,provenance,cache_state);
      #{staged_quotes}
      INSERT INTO quote_observation(job_id,profile_id,provider,request_id,observed_at,upstream_at,
                                    availability,amount_minor,currency,tax,provenance,cache_state)
        SELECT q.id,#{profile_id},#{provider},a.id,#{observed_at},q.upstream_at,q.availability,q.amount_minor,
               q.currency,q.tax,q.provenance,q.cache_state
        FROM accepted a JOIN survey_job j ON j.request_id=a.id JOIN received q ON q.id=j.id;
      UPDATE survey_job AS j SET failures=0,
          last_state=CASE WHEN #{latest} THEN q.availability ELSE j.last_state END,
          last_observed=CASE WHEN #{latest} THEN #{observed_at} ELSE j.last_observed END,
          last_source_at=CASE WHEN #{latest} AND #{known_origin} THEN #{origin} ELSE j.last_source_at END,
          fresh_until=#{refreshed},
          due=max(#{now}+CASE WHEN #{refreshed}<=#{now} THEN 3600 ELSE 60 END,#{refreshed}),
          request_id=NULL,force_stay=0
        FROM received q CROSS JOIN accepted a WHERE j.request_id=a.id AND q.id=j.id;
      UPDATE survey_job SET request_id=NULL,failures=failures+#{deferred ? 0 : 1},
          due=#{retry_due},force_stay=CASE WHEN #{calendar_fallback ? 1 : 0} THEN 1 ELSE force_stay END
        WHERE request_id IN (SELECT id FROM accepted);
      #{breaker}
      UPDATE provider_control SET next_start_ms=max(next_start_ms,#{spacing_base}+
          1000*coalesce(json_extract(policy,'$.spacing_seconds'),0))
        WHERE provider=#{provider} AND #{spacing_base} IS NOT NULL
          AND coalesce(json_extract(policy,'$.spacing_seconds'),0)>0 AND EXISTS (SELECT 1 FROM accepted);
      UPDATE request_attempt SET finished_at=#{now},outcome=#{literal(outcome)},
          started_at_ms=#{started_at_ms},failure=#{failure ? literal(failure) : 'NULL'},
          http_status=#{status},retry_after=#{retry_value}
        WHERE id IN (SELECT id FROM accepted);
      SELECT count(*) AS accepted FROM accepted;
      COMMIT;
    SQL
  end

  private

  def refresh_deadline(profile, arrival, origin)
    near = profile.fetch('near_refresh_hours') * 3600
    far = profile.fetch('refresh_hours') * 3600
    opens = "CAST(strftime('%s',date(#{arrival},'-#{profile.fetch('near_days')} days')) AS INTEGER)"
    "min(#{origin}+#{far},max(#{opens},#{origin}+#{near}))"
  end

  def window(today)
    date = Date.iso8601(today.to_s)
    [literal(date), literal(date + DAYS - 1)]
  end
end

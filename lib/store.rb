require 'json'
require 'open3'
require 'date'
require 'time'
require 'tmpdir'

class Store
  # Keep in sync with PRAGMA user_version in sql/schema.sql.
  SCHEMA_VERSION = 1
  WINDOW_DAYS = 365
  GUEST_HOURS = [48, 30, 42, 24, 72, 36, 96, 60].freeze
  LENGTH_FACTOR = [1.15, 1, 1.5, 2, 3, 4, 5].freeze
  COMBINATIONS = GUEST_HOURS.size * LENGTH_FACTOR.size
  MAX_CENTS = 2**63 - 1

  def initialize(path, readonly: false, initialize_schema: true)
    @path = File.expand_path(path)
    @readonly = readonly
    return if readonly || !initialize_schema
    raise 'Use the TRACE engine with this database' if schema_version > SCHEMA_VERSION
    sql(File.read(File.join(__dir__, '../sql/schema.sql')))
  end

  def schema_version
    sql('PRAGMA user_version').first.fetch('user_version')
  end

  # Encode external text as SQL text literals without exposing CLI dot commands.
  def literal(value)
    "CAST(X'#{value.to_s.unpack1('H*')}' AS TEXT)"
  end

  def sql(statement)
    flags = @readonly ? ['-readonly'] : []
    sqlite_env = {'SQLITE_TMPDIR' => ENV.fetch('SQLITE_TMPDIR', Dir.tmpdir)}
    out, err, status = Open3.capture3(sqlite_env, 'sqlite3', '-init', '/dev/null', '-batch', '-bail', '-json', *flags, @path,
      stdin_data: ".timeout 5000\nPRAGMA foreign_keys=ON;\nPRAGMA synchronous=FULL;\n#{statement}\n")
    raise err.strip unless status.success?
    out.empty? ? [] : JSON.parse(out)
  end

  def plan(properties, profile, today, now)
    raise 'Configure at least one property' unless properties.is_a?(Hash) && !properties.empty?
    raise 'Profile must be a nonempty string' unless profile.is_a?(String) && !profile.empty?
    date = Date.iso8601(today.to_s)
    horizon = date + (WINDOW_DAYS - 1)
    now = Integer(now)
    start = literal(date)
    finish = literal(horizon)
    existing = sql('SELECT profile FROM settings').first
    raise 'Use a separate database for this provider and market' if existing && existing['profile'] != profile
    guests = GUEST_HOURS.each_with_index.map { |h, i| "(#{i+1},#{h})" }.join(',')
    lengths = LENGTH_FACTOR.each_with_index.map { |f, i| "(#{i+1},#{f})" }.join(',')
    registrations = properties.map do |id, listing|
      raise 'Property IDs and listings must be nonempty strings' unless [id, listing].all? { |s| s.is_a?(String) && !s.empty? }
      # Keep the listing tied to the historical identity. A remap requires a new property key.
      "INSERT INTO property VALUES(#{literal(id)},#{literal(listing)},1)
       ON CONFLICT(id) DO UPDATE SET active=1 WHERE listing=excluded.listing;"
    end
    listings = properties.values
    raise 'Each listing ID must belong to one property key' unless listings.uniq.size == listings.size
    saved = sql('SELECT id,listing FROM property').to_h { |r| r.values_at('id','listing') }
    raise 'Existing property mapped to another listing' if properties.any? { |k,v| saved.key?(k) && saved[k] != v }
    duplicate = properties.any? { |k, v| saved.any? { |id, listing| listing == v && id != k } }
    raise 'Listing ID already belongs to another property key' if duplicate
    result = sql(<<~SQL)
      BEGIN IMMEDIATE;
      INSERT OR IGNORE INTO settings VALUES(#{literal(profile)});
      UPDATE property SET active=0;
      #{registrations.join("\n")}
      WITH RECURSIVE dates(arrival) AS (
        SELECT #{start} UNION ALL SELECT date(arrival,'+1 day') FROM dates WHERE arrival<#{finish}
      ), incomplete(property_id,arrival) AS MATERIALIZED (
        SELECT p.id,d.arrival FROM property p CROSS JOIN dates d
        WHERE p.active=1 AND (
          SELECT count(*) FROM stay s WHERE s.property_id=p.id AND s.arrival=d.arrival
        ) < #{COMBINATIONS}
      ), guest(g,h) AS (VALUES #{guests}), length(n,f) AS (VALUES #{lengths})
      INSERT INTO stay(property_id,arrival,guests,nights,due,interval_hours)
      SELECT property_id,arrival,g,n,#{now},h*f FROM incomplete CROSS JOIN guest CROSS JOIN length
      WHERE true ON CONFLICT(property_id,arrival,guests,nights) DO NOTHING;
      SELECT changes() AS added;
      -- Bring previously scheduled quotes onto the current cadence on restart.
      UPDATE stay AS s SET due=r.due FROM refresh_schedule AS r
      WHERE s.id=r.stay_id AND s.failures=0 AND s.due>#{now} AND r.due<s.due
        AND s.arrival BETWEEN #{start} AND #{finish}
        AND s.property_id IN (SELECT id FROM property WHERE active=1);
      COMMIT;
    SQL
    result.fetch(0).fetch('added')
  end

  def batch(today, now, limit, prefer_refresh: false)
    date = Date.iso8601(today.to_s)
    horizon = date + (WINDOW_DAYS - 1)
    now = Integer(now)
    limit = Integer(limit)
    raise 'Batch limit must not be negative' if limit.negative?
    eligible = "active=1 AND due<=#{now} AND arrival BETWEEN #{literal(date)} AND #{literal(horizon)}"
    seen = 'EXISTS (SELECT 1 FROM observation WHERE stay_id=stay.id)'
    # Keep the ordinary due-time index usable. Only the reserved turn searches for a refresh.
    preferred = prefer_refresh ? "AND #{seen}" : ''
    selection = "SELECT stay.id FROM stay JOIN property ON property.id=property_id
                 WHERE #{eligible} %s ORDER BY due,arrival,interval_hours,stay.id LIMIT 1"
    first = "(#{selection % preferred})"
    first = "coalesce(#{first},(#{selection % ''}))" if prefer_refresh
    sql(<<~SQL)
      WITH first AS (SELECT * FROM stay WHERE id=#{first})
      SELECT stay.id,listing,stay.arrival,stay.guests,stay.nights,stay.failures
      FROM first JOIN stay USING(arrival,guests,nights)
      JOIN property ON property.id=stay.property_id
      WHERE active=1 AND stay.due<=#{now}
      ORDER BY (stay.id=first.id) DESC,stay.due,stay.id LIMIT #{limit};
    SQL
  end

  def next_due(today)
    date = Date.iso8601(today.to_s)
    horizon = date + (WINDOW_DAYS - 1)
    sql(<<~SQL).first.fetch('due')
      SELECT min(s.due) AS due FROM stay s JOIN property p ON p.id=s.property_id
      WHERE p.active=1 AND s.arrival BETWEEN #{literal(date)} AND #{literal(horizon)};
    SQL
  end

  def coverage(today, now)
    date = Date.iso8601(today.to_s)
    horizon = date + (WINDOW_DAYS - 1)
    statement = File.read(File.join(__dir__, '../sql/coverage.sql'))
    sql(statement % {today: literal(date), horizon: literal(horizon), now: Integer(now)})
  end

  def retry_batch(batch, now, shared: false, retry_after: 0)
    raise 'Cannot retry an empty batch' if batch.empty?
    now = Integer(now)
    retry_after = retry_after.nil? ? 0 : Integer(retry_after)
    retry_after = [retry_after, 0].max
    prior = batch.map { |job| Integer(job.fetch('failures')) }.max
    stay_delay = 60 * 2**([[prior, 0].max, 10].min)
    stay_delay = [stay_delay, retry_after].max
    update_provider = ''
    if shared
      row = sql('SELECT failures FROM provider_backoff').first
      failures = row ? Integer(row.fetch('failures')) : 0
      shared_delay = [60 * 2**([[failures, 0].max, 6].min), 3600].min
      shared_delay = [shared_delay, retry_after].max
      stay_delay = [stay_delay, shared_delay].max
      update_provider = "INSERT INTO provider_backoff VALUES(1,1)
                         ON CONFLICT(singleton) DO UPDATE SET failures=failures+1;
                         UPDATE quota SET resume_at=max(resume_at,#{now+shared_delay});"
    end
    ids = batch.map { |job| Integer(job.fetch('id')) }.join(',')
    sql("BEGIN IMMEDIATE; UPDATE stay SET failures=failures+1,due=#{now+stay_delay} WHERE id IN (#{ids});
         #{update_provider} COMMIT;")
    stay_delay
  end

  def record(batch, prices, now)
    return if batch.empty?
    raise 'Prices must be a map keyed by listing ID' unless prices.is_a?(Hash)
    now = Integer(now)
    updates = batch.map do |job|
      amount = prices.fetch(job.fetch('listing'))
      cents = cents_literal(amount)
      id = Integer(job.fetch('id'))
      # A same-second refresh must append a new observation rather than collide
      # with the WITHOUT ROWID primary key. The refresh view reads this timestamp.
      observed = "max(#{now},coalesce((SELECT max(observed)+1 FROM observation WHERE stay_id=#{id}),#{now}))"
      "INSERT INTO observation(stay_id,observed,total_cents) VALUES(#{id},#{observed},#{cents});
       UPDATE stay SET due=(SELECT due FROM refresh_schedule WHERE stay_id=#{id}),
         failures=0 WHERE id=#{id};"
    end
    sql("BEGIN IMMEDIATE; #{updates.join("\n")} DELETE FROM provider_backoff; COMMIT;")
  end

  def nightly(properties, from, through, guests)
    statement = File.read(File.join(__dir__, '../sql/nightly.sql'))
    sql(statement % {
      properties: properties.map { |id| literal(id) }.join(','),
      start: date_literal(from), finish: date_literal(through), guests: Integer(guests)
    })
  end

  def changes(property, arrival, guests, nights)
    statement = File.read(File.join(__dir__, '../sql/changes.sql'))
    sql(statement % {
      property: literal(property), arrival: date_literal(arrival),
      guests: Integer(guests), nights: Integer(nights)
    })
  end

  def presets(today = Time.now.utc.to_date)
    date = Date.iso8601(today.to_s)
    horizon = date + (WINDOW_DAYS - 1)
    statement = File.read(File.join(__dir__, '../sql/presets.sql'))
    sql(statement % {today: literal(date), horizon: literal(horizon)})
  end

  def audit(today, now)
    date = Date.iso8601(today.to_s)
    horizon = date + (WINDOW_DAYS - 1)
    now = Integer(now)
    statement = File.read(File.join(__dir__, '../sql/audit.sql'))
    row = sql(statement % {
      today: literal(date), horizon: literal(horizon), now: now, combinations: COMBINATIONS
    }).first
    version = sql('PRAGMA user_version').first.fetch('user_version')
    violations = sql('PRAGMA foreign_key_check')
    issues = []
    issues << 'No survey profile is recorded' if row['profile'].to_s.empty?
    if row['incomplete_arrivals'].positive?
      issues << "#{row['incomplete_arrivals']} active arrival dates are missing one or more of the #{COMBINATIONS} stay combinations"
    end
    issues << "#{row['orphan_observations']} observations refer to a missing stay" if row['orphan_observations'].positive?
    issues << "#{violations.size} foreign-key violations" if violations.any?
    if row['invalid_observations'].positive?
      issues << "#{row['invalid_observations']} observations have a malformed timestamp or total"
    end
    issues << "#{row['invalid_stays']} planned stays have malformed fields" if row['invalid_stays'].positive?
    if row['invalid_properties'].positive?
      issues << "#{row['invalid_properties']} property rows have malformed identity or activity flags"
    end
    issues << "#{row['invalid_quota']} quota rows are malformed" if row['invalid_quota'].positive?
    issues << "#{row['invalid_rotation']} rotation rows are malformed" if row['invalid_rotation'].positive?
    if row['invalid_backoff'].positive?
      issues << "#{row['invalid_backoff']} provider-backoff rows are malformed"
    end
    issues << "Expected one quota row, found #{row['quota_rows']}" unless row['quota_rows'] == 1
    issues << "Expected one rotation row, found #{row['rotation_rows']}" unless row['rotation_rows'] == 1
    issues << "Schema version #{version} does not match #{SCHEMA_VERSION}" unless version == SCHEMA_VERSION
    {
      'ok' => issues.empty?,
      'issues' => issues,
      'schema_version' => version,
      'expected_schema_version' => SCHEMA_VERSION,
      'today' => date.iso8601,
      'horizon' => horizon.iso8601,
      'profile' => row['profile'],
      'quota' => {
        'day' => row['quota_day'],
        'used' => row['quota_used'],
        'resume_at' => row['quota_resume_at'],
        'resume_utc' => Time.at(Integer(row['quota_resume_at'] || 0)).utc.iso8601
      },
      'rotation_turn' => row['rotation_turn'],
      'provider_backoff_failures' => row['backoff_failures'],
      'counts' => {
        'active_properties' => row['active_properties'],
        'inactive_properties' => row['inactive_properties'],
        'planned_stays' => row['planned_stays'],
        'observed_stays' => row['observed_stays'],
        'observations' => row['observations'],
        'latest_observed_utc' => row['latest_observed_utc'],
        'incomplete_arrivals' => row['incomplete_arrivals'],
        'due_stays' => row['due_stays'],
        'awaiting_retry' => row['awaiting_retry'],
        'orphan_observations' => row['orphan_observations'],
        'invalid_observations' => row['invalid_observations'],
        'invalid_stays' => row['invalid_stays'],
        'invalid_properties' => row['invalid_properties']
      },
      'foreign_key_violations' => violations.size,
      'foreign_key_examples' => violations.first(5)
    }
  end

  private

  def date_literal(value)
    literal(Date.iso8601(value.to_s))
  end

  # A provider result is already in integer EUR cents. Reject fractional,
  # negative, non-numeric and out-of-range amounts before issuing any SQL.
  def cents_literal(amount)
    return 'NULL' if amount.nil?
    raise 'Invalid stay price' unless amount.is_a?(Numeric) && !amount.is_a?(Complex) && amount.finite?
    integer = Integer(amount)
    raise 'Invalid stay price' unless integer == amount && integer >= 0 && integer <= MAX_CENTS
    integer.to_s
  rescue ArgumentError, RangeError, FloatDomainError, TypeError
    raise 'Invalid stay price'
  end
end

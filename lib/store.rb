require 'json'
require 'open3'
require 'date'

class Store
  GUEST_HOURS = [48, 30, 42, 24, 72, 36, 96, 60].freeze
  LENGTH_FACTOR = [1.15, 1, 1.5, 2, 3, 4, 5].freeze

  def initialize(path, readonly: false)
    @path = File.expand_path(path)
    @readonly = readonly
    sql(File.read(File.join(__dir__, '../sql/schema.sql'))) unless readonly
  end

  # Encode external text as SQL text literals without exposing CLI dot commands.
  def literal(value)
    "CAST(X'#{value.to_s.unpack1('H*')}' AS TEXT)"
  end

  def sql(statement)
    flags = @readonly ? ['-readonly'] : []
    out, err, status = Open3.capture3('sqlite3', '-batch', '-bail', '-json', *flags, @path,
      stdin_data: ".timeout 5000\nPRAGMA foreign_keys=ON;\n#{statement}\n")
    raise err.strip unless status.success?
    out.empty? ? [] : JSON.parse(out)
  end

  def plan(properties, profile, today, now)
    raise 'Configure at least one property' if properties.empty?
    existing = sql('SELECT profile FROM settings').first
    raise 'Use a separate database for this provider and market' if existing && existing['profile'] != profile
    guests = GUEST_HOURS.each_with_index.map { |h, i| "(#{i+1},#{h})" }.join(',')
    lengths = LENGTH_FACTOR.each_with_index.map { |f, i| "(#{i+1},#{f})" }.join(',')
    listings = properties.map do |id, listing|
      raise 'Property IDs and listings must be nonempty strings' unless [id, listing].all? { |s| s.is_a?(String) && !s.empty? }
      # Keep the listing tied to the historical identity. A remap requires a new property key.
      "INSERT INTO property VALUES(#{literal(id)},#{literal(listing)},1)
       ON CONFLICT(id) DO UPDATE SET active=1 WHERE listing=excluded.listing;"
    end
    saved = sql('SELECT id,listing FROM property').to_h { |r| r.values_at('id','listing') }
    raise 'Existing property mapped to another listing' if properties.any? { |k,v| saved.key?(k) && saved[k] != v }
    result = sql(<<~SQL)
      BEGIN IMMEDIATE;
      INSERT OR IGNORE INTO settings VALUES(#{literal(profile)});
      UPDATE property SET active=0;
      #{listings.join("\n")}
      WITH RECURSIVE dates(arrival) AS (
        SELECT '#{today}' UNION ALL SELECT date(arrival,'+1 day') FROM dates WHERE arrival<'#{today+364}'
      ), incomplete(property_id,arrival) AS MATERIALIZED (
        SELECT p.id,d.arrival FROM property p CROSS JOIN dates d
        WHERE p.active=1 AND (
          SELECT count(*) FROM stay s WHERE s.property_id=p.id AND s.arrival=d.arrival
        ) < #{GUEST_HOURS.size * LENGTH_FACTOR.size}
      ), guest(g,h) AS (VALUES #{guests}), length(n,f) AS (VALUES #{lengths})
      INSERT INTO stay(property_id,arrival,guests,nights,due,interval_hours)
      SELECT property_id,arrival,g,n,#{now},h*f FROM incomplete CROSS JOIN guest CROSS JOIN length
      WHERE true ON CONFLICT(property_id,arrival,guests,nights) DO NOTHING;
      SELECT changes() AS added;
      -- Bring previously scheduled quotes onto the current cadence on restart.
      UPDATE stay AS s SET due=r.due FROM refresh_schedule AS r
      WHERE s.id=r.stay_id AND s.failures=0 AND s.due>#{now} AND r.due<s.due
        AND s.arrival BETWEEN '#{today}' AND '#{today+364}'
        AND s.property_id IN (SELECT id FROM property WHERE active=1);
      COMMIT;
    SQL
    result.fetch(0).fetch('added')
  end

  def batch(today, now, limit, prefer_refresh: false)
    eligible = "active=1 AND due<=#{now} AND arrival BETWEEN '#{today}' AND '#{today+364}'"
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
    sql(<<~SQL).first.fetch('due')
      SELECT min(s.due) AS due FROM stay s JOIN property p ON p.id=s.property_id
      WHERE p.active=1 AND s.arrival BETWEEN #{literal(today)} AND #{literal(today + 364)};
    SQL
  end

  def coverage(today, now)
    statement = File.read(File.join(__dir__, '../sql/coverage.sql'))
    sql(statement % {today: literal(today), horizon: literal(today+364), now: Integer(now)})
  end

  def retry_batch(batch, now, shared:, retry_after:)
    prior = batch.map { |job| job.fetch('failures') }.max
    stay_delay = 60 * 2**[prior, 10].min
    stay_delay = [stay_delay, retry_after].max
    update_provider = ''
    if shared
      row = sql('SELECT failures FROM provider_backoff').first
      failures = row ? row.fetch('failures') : 0
      shared_delay = [60 * 2**[failures, 6].min, 3600].min
      shared_delay = [shared_delay, retry_after].max
      stay_delay = [stay_delay, shared_delay].max
      update_provider = "INSERT INTO provider_backoff VALUES(1,1)
                         ON CONFLICT(singleton) DO UPDATE SET failures=failures+1;
                         UPDATE quota SET resume_at=max(resume_at,#{now+shared_delay});"
    end
    ids = batch.map { |job| job.fetch('id') }.join(',')
    sql("BEGIN IMMEDIATE; UPDATE stay SET failures=failures+1,due=#{now+stay_delay} WHERE id IN (#{ids});
         #{update_provider} COMMIT;")
    stay_delay
  end

  def record(batch, prices, now)
    updates = batch.map do |job|
      amount = prices.fetch(job.fetch('listing'))
      cents = amount.nil? ? 'NULL' : Integer(amount)
      id = job.fetch('id')
      "INSERT INTO observation VALUES(#{id},#{now},#{cents});
       UPDATE stay SET due=(SELECT due FROM refresh_schedule WHERE stay_id=#{id}),
         failures=0 WHERE id=#{id};"
    end
    sql("BEGIN IMMEDIATE; #{updates.join("\n")} DELETE FROM provider_backoff; COMMIT;")
  end

  def nightly(properties, from, through, guests)
    statement = File.read(File.join(__dir__, '../sql/nightly.sql'))
    sql(statement % {
      properties: properties.map { |id| literal(id) }.join(','),
      start: literal(from), finish: literal(through), guests: Integer(guests)
    })
  end

  def changes(property, arrival, guests, nights)
    statement = File.read(File.join(__dir__, '../sql/changes.sql'))
    sql(statement % {
      property: literal(property), arrival: literal(arrival),
      guests: Integer(guests), nights: Integer(nights)
    })
  end

  def presets
    sql(File.read(File.join(__dir__, '../sql/presets.sql')))
  end
end

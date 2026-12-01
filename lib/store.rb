require 'json'
require 'open3'
require 'date'

class Store
  GUEST_HOURS = [48, 30, 42, 24, 72, 36, 96, 60].freeze
  LENGTH_FACTOR = [1.15, 1, 1.5, 2, 3, 4, 5].freeze

  def initialize(path)
    @path = File.expand_path(path)
    sql(File.read(File.join(__dir__, '../sql/schema.sql')))
  end

  # Encode external text as SQL text literals without exposing CLI dot commands.
  def literal(value)
    "CAST(X'#{value.to_s.unpack1('H*')}' AS TEXT)"
  end

  def sql(statement)
    out, err, status = Open3.capture3('sqlite3', '-batch', '-bail', '-json', @path,
      stdin_data: ".timeout 5000\nPRAGMA foreign_keys=ON;\n#{statement}\n")
    raise err.strip unless status.success?
    out.empty? ? [] : JSON.parse(out)
  end

  def plan(properties, profile, today, now)
    raise 'Configure at least one property' if properties.empty?
    existing = sql('SELECT profile FROM settings').first
    raise 'Use a separate database for this provider and market' if existing && existing['profile'] != profile
    days = (0...365).map { |i| "('#{today + i}')" }.join(',')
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
    sql(<<~SQL)
      BEGIN IMMEDIATE;
      INSERT OR IGNORE INTO settings VALUES(#{literal(profile)});
      UPDATE property SET active=0;
      #{listings.join("\n")}
      WITH dates(d) AS (VALUES #{days}), guest(g,h) AS (VALUES #{guests}), length(n,f) AS (VALUES #{lengths})
      INSERT OR IGNORE INTO stay(property_id,arrival,guests,nights,due,interval_hours)
      SELECT property.id,d,g,n,#{now},h*f FROM property,dates,guest,length WHERE active=1;
      COMMIT;
    SQL
  end

  def batch(today, now, limit)
    eligible = "active=1 AND due<=#{now} AND arrival BETWEEN '#{today}' AND '#{today+364}'"
    sql(<<~SQL)
      WITH first AS (SELECT arrival,guests,nights FROM stay JOIN property ON property.id=property_id
        WHERE #{eligible} ORDER BY due,arrival,interval_hours,stay.id LIMIT 1)
      SELECT stay.id,listing,arrival,guests,nights,failures FROM stay JOIN first USING(arrival,guests,nights)
      JOIN property ON property.id=property_id WHERE #{eligible} ORDER BY due,stay.id LIMIT #{limit};
    SQL
  end

  def record(batch, prices, now)
    updates = batch.map do |job|
      amount = prices.fetch(job.fetch('listing'))
      cents = amount.nil? ? 'NULL' : Integer(amount)
      days_ahead = (Date.iso8601(job.fetch('arrival')) - Time.at(now).utc.to_date).to_i
      factor = case days_ahead
               when ..7 then 1
               when 8..30 then 3
               when 31..90 then 7
               else 14
               end
      id = job.fetch('id')
      "INSERT INTO observation VALUES(#{id},#{now},#{cents});
       UPDATE stay SET due=#{now}+CAST(interval_hours*3600*#{factor} AS INTEGER), failures=0 WHERE id=#{id};"
    end
    sql("BEGIN; #{updates.join("\n")} COMMIT;")
  end
end

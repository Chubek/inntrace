require 'digest'
require_relative 'store'
require_relative 'lightpanda'

class CompetitorSurvey
  WORKERS = 4
  BOOKING_HOSTS = %w[booking.com www.booking.com].freeze
  SCENARIO_PARAMS = %w[checkin checkout group_adults group_children no_rooms selected_currency lang].freeze

  def self.run(command, args, root)
    raise 'Unexpected competitor command arguments' unless args.empty?
    mode = ENV.fetch('INNTRACE_BROWSER_MODE', 'live')
    raise 'INNTRACE_BROWSER_MODE must be live or fixture' unless %w[live fixture].include?(mode)
    file = ENV.fetch('INNTRACE_COMPETITORS', File.join(root, 'competitors.json'))
    if command == 'competitors-validate'
      targets = new(nil, mode).load_targets(file)
      return puts "Valid competitor configuration (#{targets.size} scenarios)"
    end
    name = mode == 'fixture' ? 'competitors-fixture.sqlite3' : 'competitors.sqlite3'
    path = File.expand_path(ENV.fetch('INNTRACE_COMPETITOR_DB', File.join(root, name)))
    path = File.exist?(path) ? File.realpath(path) : File.join(File.realpath(File.dirname(path)), File.basename(path))
    return puts JSON.pretty_generate(new(path, mode).status) if command == 'competitors-status'

    raise 'SQLite database must not have hard links' if File.exist?(path) && File.stat(path).nlink > 1
    File.open("#{path}.lock", File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |lock|
      raise 'Another competitor worker pool owns this database' unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      survey = new(path, mode, readonly: false)
      if command == 'competitors-resume'
        survey.resume
      else
        survey.work(file, once: command == 'competitors-tick')
      end
    end
  end

  def initialize(path, mode, readonly: true)
    @mode = mode
    return unless path

    raise 'Competitor database does not exist' if readonly && !File.file?(path)
    @db = Store.new(path, readonly: readonly, initialize_schema: false)
    tables = @db.sql("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'").map { |r| r['name'] }
    if tables.empty? && !readonly
      @db.sql("PRAGMA journal_mode=WAL;\nBEGIN IMMEDIATE;\n" \
              "#{File.read(File.join(__dir__, '../sql/competitors.sql'))}\n" \
              "INSERT INTO competitor_control(singleton,mode) VALUES(1,#{@db.literal(mode)});\nCOMMIT;")
    elsif !tables.include?('competitor_control')
      raise 'Use a dedicated competitor database'
    end
    raise 'Competitor database mode differs from INNTRACE_BROWSER_MODE' unless control['mode'] == mode
    @mutex = Mutex.new
    @wake = ConditionVariable.new
    @next_dispatch = 0
  end

  def status
    {
      'control' => control,
      'targets' => @db.sql(<<~SQL),
        SELECT t.property_id,t.url,t.guests,t.active,t.due_at,t.failures,
               c.fetched_at,c.expires_at,c.expires_at<=unixepoch() AS stale
        FROM competitor_target t LEFT JOIN competitor_cache c ON c.target_id=t.id ORDER BY t.id
      SQL
      'recent_attempts' => @db.sql(<<~SQL)
        SELECT a.*,t.property_id FROM competitor_attempt a
        JOIN competitor_target t ON t.id=a.target_id ORDER BY a.id DESC LIMIT 20
      SQL
    }
  end

  def load_targets(file)
    data = JSON.parse(File.read(file))
    raise 'competitors.json must map stable property keys to hotel URLs' unless data.is_a?(Hash)
    targets = data.flat_map do |key, urls|
      unless key.is_a?(String) && key.valid_encoding? &&
             key.match?(/\A[[:alnum:]][[:alnum:]_.-]{0,127}\z/)
        raise 'Invalid competitor property key'
      end
      urls = Array(urls)
      raise "Supply a hotel URL for #{key}" if urls.empty?
      rows = urls.map { |url| target(key, url) }
      raise "Stay URLs for #{key} must use the same hotel path" unless rows.map { |r| r[:path] }.uniq.one?
      rows
    end
    raise 'Each hotel URL or stay scenario must be unique' unless targets.map { |t| t[:url] }.uniq.size == targets.size
    if targets.group_by { |t| t[:path] }.values.any? { |rows| rows.map { |r| r[:key] }.uniq.size > 1 }
      raise 'Use one property key for all scenarios of the same hotel'
    end
    targets
  rescue JSON::ParserError, EncodingError
    raise 'Invalid competitor configuration JSON'
  end

  def resume
    @db.sql('UPDATE competitor_control SET paused=NULL WHERE singleton=1')
    puts 'Competitor access pause cleared'
  end

  def work(file, once:)
    targets = load_targets(file)
    if live? && ENV['INNTRACE_RETENTION_AUTHORIZED'] != 'yes'
      raise 'Confirm that your agreement authorizes competitive browser collection and historical retention'
    end
    @daily_cap = live? ? integer_env('INNTRACE_BROWSER_DAILY_REQUESTS', 1..10_000) : 1000
    @spacing = live? ? integer_env('INNTRACE_BROWSER_SPACING', 30..86_400, '60') : 0
    @port = integer_env('INNTRACE_BROWSER_PORT', 1..65_535, '18893')
    plan(targets)
    @remaining = WORKERS if once
    @owner = Thread.current
    handlers = %w[INT TERM].to_h { |signal| [signal, Signal.trap(signal) { @stopping = true }] }
    pool = []
    (1..WORKERS).each do |slot|
      pool << Thread.new do
        Thread.current.name = "competitor-#{slot}"
        worker(slot, once)
      end
    end
    warn "Started #{WORKERS} competitor workers (#{@mode})"
    pool.each(&:value)
  ensure
    @stopping = true
    pool&.each(&:join)
    handlers&.each { |signal, handler| Signal.trap(signal, handler) }
  end

  private

  def live?
    @mode == 'live'
  end

  def control
    @db.sql('SELECT * FROM competitor_control WHERE singleton=1').fetch(0)
  end

  def integer_env(key, range, default = nil)
    value = Integer(ENV.fetch(key, default), exception: false)
    raise "#{key} must be an integer in #{range}" unless value && range.cover?(value)
    value
  end

  def listing_uri(url)
    return unless url.is_a?(String) && url.valid_encoding? && url.bytesize <= 4096
    uri = URI.parse(url)
    return unless uri.is_a?(URI::HTTP) && uri.host && !uri.userinfo &&
                  uri.path.is_a?(String) && uri.path.start_with?('/hotel/')
    if live?
      return unless uri.scheme == 'https' && BOOKING_HOSTS.include?(uri.host) && uri.port == 443
      return unless uri.path.match?(%r{\A/hotel/[a-z]{2}/[^/]+\.html\z})
    else
      fixture_port = integer_env('INNTRACE_BROWSER_FIXTURE_PORT', 1..65_535, '18894')
      return unless uri.scheme == 'http' && uri.host == '127.0.0.1' && uri.port == fixture_port
    end
    uri
  rescue URI::InvalidURIError
    nil
  end

  def target(key, url)
    uri = listing_uri(url)
    raise "Invalid hotel URL for #{key}" unless uri
    params = URI.decode_www_form(uri.query.to_s).select { |name, _| SCENARIO_PARAMS.include?(name) }
    values = params.to_h
    invalid = values.any? { |_name, value| !value.valid_encoding? }
    adults = values['group_adults']
    guests = adults.to_i if adults&.valid_encoding? && adults.match?(/\A[1-9]\d?\z/)
    checkin, checkout = values.values_at('checkin', 'checkout')
    invalid ||= values.size != params.size || (adults && !guests&.between?(1, 50)) ||
              ![nil, '0'].include?(values['group_children']) || ![nil, '1'].include?(values['no_rooms']) ||
              (values['selected_currency'] && (!values['selected_currency'].valid_encoding? ||
                !values['selected_currency'].match?(/\A[A-Z]{3}\z/))) ||
              (values['lang'] && (!values['lang'].valid_encoding? ||
                !values['lang'].match?(/\A[a-z]{2}(?:-[a-z]{2})?\z/)))
    if checkin || checkout
      first, last = [checkin, checkout].map do |date|
        Date.iso8601(date) if date&.valid_encoding? && date.match?(/\A\d{4}-\d\d-\d\d\z/)
      end
      invalid ||= !first || !last || !(last - first).between?(1, 90)
    end
    raise "Invalid stay parameters for #{key}" if invalid
    uri.host = 'www.booking.com' if live?
    uri.fragment = nil
    uri.query = values.empty? ? nil : URI.encode_www_form(values.sort)
    {key: key, url: uri.to_s, path: uri.path, guests: guests, checkin: checkin}
  rescue ArgumentError
    raise "Invalid stay parameters for #{key}"
  end

  def accepted_page?(requested, url)
    final = listing_uri(url)
    return false unless final && URI(requested).path == final.path
    expected = URI.decode_www_form(URI(requested).query.to_s).to_h
    actual = URI.decode_www_form(final.query.to_s).to_h
    expected.all? { |key, value| actual[key] == value }
  rescue ArgumentError
    false
  end

  def plan(targets)
    now = Time.now.to_i
    registrations = targets.map do |target|
      guests = target[:guests] || 'NULL'
      checkin = target[:checkin] ? @db.literal(target[:checkin]) : 'NULL'
      "INSERT INTO competitor_target(property_id,url,guests,checkin,active,due_at) " \
        "VALUES(#{@db.literal(target[:key])},#{@db.literal(target[:url])},#{guests},#{checkin},1,#{now}) " \
        'ON CONFLICT(url) DO UPDATE SET active=1,property_id=excluded.property_id;'
    end
    @db.sql(<<~SQL)
      BEGIN IMMEDIATE;
      UPDATE competitor_target SET due_at=max(due_at,#{now + 300})
      WHERE id IN (SELECT target_id FROM competitor_attempt WHERE finished_at IS NULL);
      UPDATE competitor_attempt SET finished_at=#{now},outcome='interrupted' WHERE finished_at IS NULL;
      UPDATE competitor_target SET active=0 WHERE active=1;
      #{registrations.join("\n")}
      COMMIT;
    SQL
  end

  def worker(slot, once)
    browser = Lightpanda.new(@port)
    loop do
      job = @mutex.synchronize do
        loop do
          break if @stopping || @remaining == 0
          candidate = Time.now.to_i >= @next_dispatch ? reserve(slot) : nil
          break candidate if candidate || once
          @wake.wait(@mutex, 1)
        end
      end
      break unless job
      begin
        result = browser.collect(job['url']) { |url| accepted_page?(job['url'], url) }
        @mutex.synchronize { finish(job, 'success', result[:status], result) }
      rescue Lightpanda::Failure => error
        @mutex.synchronize { finish(job, error.outcome, error.status) }
      end
    end
  rescue StandardError => error
    @stopping = true
    @owner.raise(error)
  end

  def reserve(slot)
    time = Time.now.utc
    now = time.to_i
    day = time.to_date
    midnight = Time.utc(time.year, time.month, time.day).to_i + 86_400
    state = control
    used = state['utc_day'] == day.iso8601 ? state['used'] : 0
    allowed_at = [state['next_start'], state['cooldown_until']].max
    if state['paused'] || used >= @daily_cap || allowed_at > now
      @next_dispatch = state['paused'] || used >= @daily_cap ? midnight : [allowed_at, midnight].min
      return
    end
    job = @db.sql(<<~SQL).first
      SELECT t.* FROM competitor_target t
      WHERE active=1 AND (checkin IS NULL OR checkin>=#{@db.literal(day)})
      AND NOT EXISTS (SELECT 1 FROM competitor_attempt a WHERE a.target_id=t.id AND a.finished_at IS NULL)
      ORDER BY due_at,id LIMIT 1
    SQL
    if !job || job['due_at'] > now
      @next_dispatch = [job&.fetch('due_at'), midnight].compact.min
      return
    end

    spacing = @spacing * network_factor(state['latency_ms'])
    next_start = spacing.positive? ? (time.to_r + spacing).ceil : now
    attempt = @db.sql(<<~SQL).fetch(0).fetch('id')
      BEGIN IMMEDIATE;
      UPDATE competitor_control SET utc_day=#{@db.literal(day)},used=#{used + 1},
        next_start=#{next_start} WHERE singleton=1;
      INSERT INTO competitor_attempt(target_id,worker,started_at) VALUES(#{job['id']},#{slot},#{now}) RETURNING id;
      COMMIT;
    SQL
    @remaining -= 1 if @remaining
    @next_dispatch = next_start
    job.merge('attempt_id' => attempt, 'started_at' => now)
  end

  def finish(job, outcome, status, result = nil)
    now = Time.now.to_i
    state = control
    cache_sql = ''
    fingerprint, unchanged, failures = job.values_at('fingerprint', 'unchanged', 'failures')
    if result
      facts = JSON.generate(result.fetch(:facts))
      digest = Digest::SHA256.hexdigest(facts)
      changed = fingerprint && digest != fingerprint
      unchanged = fingerprint == digest ? unchanged + 1 : 0
      fingerprint = digest
      latency = state['latency_ms']
      state['latency_ms'] = latency.zero? ? result[:latency] : (latency * 3 + result[:latency]) / 4
      state['throttle_streak'] = 0 if state['cooldown_until'] <= job['started_at']
      state['network_streak'] = 0
      due = now + refresh_interval(job, changed, unchanged, state['latency_ms'], now)
      failures = 0
      cache_sql = <<~SQL
        INSERT INTO competitor_observation VALUES(#{job['attempt_id']},#{@db.literal(facts)});
        INSERT INTO competitor_cache VALUES(#{job['id']},#{now},#{due},#{@db.literal(result[:url])},
          #{@db.literal(JSON.generate(result[:metadata]))},#{@db.literal(result[:markdown])})
        ON CONFLICT(target_id) DO UPDATE SET fetched_at=excluded.fetched_at,expires_at=excluded.expires_at,
          final_url=excluded.final_url,metadata=excluded.metadata,markdown=excluded.markdown;
      SQL
    else
      failures += 1
      due = now + [300 * 2**[failures - 1, 8].min, 86_400].min
      apply_failure(state, outcome, now)
    end
    pause = state['paused'] ? @db.literal(state['paused']) : 'NULL'
    digest_sql = fingerprint ? @db.literal(fingerprint) : 'NULL'
    @db.sql(<<~SQL)
      BEGIN IMMEDIATE;
      UPDATE competitor_attempt SET finished_at=#{now},outcome=#{@db.literal(outcome)},http_status=#{status || 'NULL'}
      WHERE id=#{job['attempt_id']};
      UPDATE competitor_target SET failures=#{failures},due_at=#{due},unchanged=#{unchanged},fingerprint=#{digest_sql}
      WHERE id=#{job['id']};
      UPDATE competitor_control SET cooldown_until=#{state['cooldown_until']}, paused=#{pause},
        throttle_streak=#{state['throttle_streak']},network_streak=#{state['network_streak']},
        latency_ms=#{state['latency_ms']} WHERE singleton=1;
      #{cache_sql}
      COMMIT;
    SQL
    @next_dispatch = 0
    @wake.broadcast
    warn "Competitor #{job['property_id']}: #{outcome}" unless result
  end

  def apply_failure(state, outcome, now)
    case outcome
    when 'blocked', 'robots'
      state['paused'] ||= outcome
    when 'throttled'
      state['throttle_streak'] += 1
      wait = [3600 * 2**[state['throttle_streak'] - 1, 5].min, 86_400].min
      state['cooldown_until'] = [state['cooldown_until'], now + wait].max
    when 'transport', 'upstream'
      state['network_streak'] += 1
      if state['network_streak'] >= 3
        wait = [300 * 2**[state['network_streak'] - 3, 4].min, 3600].min
        state['cooldown_until'] = [state['cooldown_until'], now + wait].max
      end
    end
  end

  def network_factor(latency_ms)
    (latency_ms / 1500.0).clamp(1.0, 4.0)
  end

  def refresh_interval(job, changed, unchanged, latency, now)
    base = live? ? 86_400 : 60
    stability = changed ? 0.5 : 1 + [unchanged, 4].min * 0.5
    occupancy = job['guests'].to_i > 2 ? 1.5 : 1.0
    weekday = [5, 6, 0].include?(Time.at(now).utc.wday) ? 0.8 : 1.0
    interval = base * stability * occupancy * weekday * network_factor(latency) / demand(job, now)
    interval.round.clamp(base / 8, base * 7)
  end

  def demand(job, now)
    path = ENV['INNTRACE_COMPETITOR_DEMAND']
    return 1.0 unless path
    data = JSON.parse(File.read(path, 256 * 1024))
    sample = data[job['property_id']] if data.is_a?(Hash)
    return 1.0 unless sample.is_a?(Hash)
    timestamp = Time.iso8601(sample.fetch('as_of')).to_i
    return 1.0 unless timestamp.between?(now - 86_400, now + 60)
    bookings, searches = sample.values_at('bookings_24h', 'searches_24h')
    return 1.0 unless [bookings, searches].all? { |value| value.is_a?(Integer) && value >= 0 }
    (1 + [bookings, 20].min / 20.0 + [searches, 200].min / 200.0)
  rescue JSON::ParserError, TypeError, KeyError, ArgumentError, SystemCallError
    1.0
  end
end

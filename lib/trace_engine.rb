require_relative 'trace_store'
require_relative 'trace_mailbox'

class TraceEngine
  WORKERS = TraceConfig::WORKERS
  HEARTBEAT_SECONDS = 1
  HEARTBEAT_TIMEOUT = 10
  REQUEST_TIMEOUT = 65
  SHUTDOWN_SECONDS = 15
  IDENTITY = %w[request_id lease_token].freeze
  Worker = Struct.new(:slot, :pid, :id, :mailbox, :state, :heartbeat, :last_seen, :job,
                      :deadline, :restart_at, :restarts, :crashes, :failure, keyword_init: true)

  def initialize(db, config, provider_factory: TraceProvider.method(:new))
    @db, @config, @provider_factory = db, config, provider_factory
    @streams = config.streams
    @profiles = config.profiles.to_h { |profile| [profile['id'], profile] }
    @workers = []
    @cursor = 0
  end

  def run(limit: nil)
    @run_id = SecureRandom.uuid
    @stopping = false
    handlers = %w[INT TERM].to_h { |signal| [signal, Signal.trap(signal) { @stopping = true }] }
    @db.begin_run(@run_id, Time.now.to_i)
    outcome = 'error'
    TraceMailbox.open do |path, owner|
      @path, @owner = path, owner
      begin
        @workers = (1..WORKERS).map { |slot| Worker.new(slot: slot, restarts: 0, crashes: 0) }
        @workers.each { |worker| spawn_worker(worker) }
        outcome = supervise(limit) { yield if block_given? }
      ensure
        shutdown
      end
    end
    outcome
  ensure
    handlers&.each { |signal, handler| Signal.trap(signal, handler) }
    @db.end_run(@run_id, Time.now.to_i, outcome) if outcome
  end

  def request_totals
    @db.sql(<<~SQL)
      SELECT provider,profile_id,outcome,count(*) AS requests FROM request_attempt
      WHERE run_id=#{@db.literal(@run_id)} GROUP BY provider,profile_id,outcome;
    SQL
  end

  private

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def spawn_worker(worker)
    parent = Process.pid
    worker.id = SecureRandom.uuid
    worker.mailbox = TraceMailbox.new(@path, worker.id)
    worker.state = 'starting'
    worker.last_seen = monotonic
    worker.heartbeat = nil
    worker.failure = nil
    worker.pid = fork do
      TraceMailbox.arm_parent_death(parent)
      # Retain inherited coordinator/IPC ownership locks until this child exits.
      Signal.trap('TERM', 'DEFAULT')
      Signal.trap('INT', 'IGNORE')
      Thread.report_on_exception = false
      begin
        worker_loop(worker.mailbox, worker.id)
      rescue StandardError
        exit! 1
      end
    end
  rescue Errno::EAGAIN, Errno::ENOMEM
    schedule_restart(worker)
  end

  def worker_loop(mailbox, worker_id)
    context = {}.freeze
    Thread.new do
      loop do
        mailbox.publish('heartbeat', 'heartbeat', worker_id, context, replace: true)
        sleep HEARTBEAT_SECONDS
      end
    end.abort_on_exception = true
    loop do
      job = mailbox.take('job')
      unless job
        sleep 0.025
        next
      end
      exit! 1 unless envelope?(job, 'job', worker_id)
      context = job.slice(*IDENTITY).freeze
      options = @config.providers.fetch(job.fetch('provider'))
      provider = job.fetch('provider')
      allowed = lambda do
        now = Time.now.to_i
        if now / 86_400 != job['reserved_at'] / 86_400 || now >= job['lease_until'] ||
            TraceMailbox.hold_until(@path, provider) > now
          raise TraceProvider::Deferred
        end
      end
      spacing_gate = TraceMailbox.start_gate(@path, provider, options.fetch('spacing_seconds'), &allowed)
      started = nil
      gate = lambda do
        spacing_gate.call
        started = (Time.now.to_r * 1000).floor
      end
      # Build request credentials only in the worker; never forward exception text.
      begin
        allowed.call
        request_options = job['market_language'] ? options.merge('market_language' => job['market_language']) : options
        adapter = @provider_factory.call(provider, job['market'], job['currency'], request_options, start_gate: gate)
        gate.call if job['provider'] == 'demo'
        observations = adapter.observations(job.fetch('kind'), job.fetch('jobs'), job.fetch('reserved_at'))
        mailbox.publish('result', 'result', worker_id, context.merge('observations' => observations,
          'observed_at' => Time.now.to_i, 'started_at_ms' => started))
      rescue StandardError => error
        mailbox.publish('result', 'error', worker_id, context.merge(TraceProvider.failure(error),
          'started_at_ms' => started))
      end
      context = {}.freeze
    end
  end

  def supervise(limit)
    day = nil
    dispatched = 0
    @next_claim = 0
    health_at = 0
    until @stopping
      time = Time.now.utc
      tick
      if day != time.to_date
        break if day && limit
        @db.plan_survey(@config, time.to_date, time.to_i)
        yield
        day = time.to_date
        @next_claim = 0
      end
      if monotonic >= health_at
        @db.worker_health(@run_id, @workers)
        health_at = monotonic + 1
      end
      if @next_claim && time.to_f >= @next_claim && (!limit || dispatched < limit)
        @workers.select { |worker| worker.state == 'idle' }.each do |worker|
          break if @stopping || (limit && dispatched >= limit)
          job = reserve(worker, day)
          unless job
            @next_claim = @db.next_claim_at(day, Time.now.utc, bounded: !limit.nil?)
            break
          end
          worker.job = job
          worker.deadline = monotonic + REQUEST_TIMEOUT
          worker.state = 'busy'
          worker.mailbox.publish('job', 'job', worker.id, job)
          dispatched += 1
        end
      end
      if limit && @workers.none?(&:job)
        break if dispatched >= limit
        break if @next_claim.nil?
      end
      sleep 0.025
    end
    @stopping ? 'stopped' : 'complete'
  end

  def reserve(worker, day)
    @streams.size.times do
      time = Time.now.utc
      return if time.to_date != day
      profile, provider, options = @streams.fetch(@cursor)
      @cursor = (@cursor + 1) % @streams.size
      job = @db.claim(@run_id, worker.id, profile, provider, options, time)
      return job if job
    end
    nil
  end

  def tick(restart: true)
    @workers.each do |worker|
      if worker.pid
        receive(worker) unless worker.failure
        if Process.waitpid(worker.pid, Process::WNOHANG)
          worker.pid = nil
          abandon(worker, worker.failure || 'worker_exit')
          schedule_restart(worker)
          @next_claim = 0
        elsif worker.failure || monotonic - worker.last_seen >= HEARTBEAT_TIMEOUT ||
              (worker.job && (monotonic >= worker.deadline || Time.now.to_i >= worker.job['lease_until']))
          worker.failure ||= 'timeout'
          kill_worker(worker, 'KILL')
        end
      elsif restart && !@stopping && monotonic >= worker.restart_at
        spawn_worker(worker)
      end
    end
  end

  def receive(worker)
    heartbeat = take(worker, 'heartbeat')
    if envelope?(heartbeat, 'heartbeat', worker.id)
      worker.last_seen = monotonic
      worker.heartbeat = Time.now.to_i
      if worker.state == 'starting'
        worker.state = 'idle'
        @next_claim = 0
      end
    end
    result = take(worker, 'result')
    job = worker.job
    return unless result.is_a?(Hash) && job && result.slice(*IDENTITY) == job.slice(*IDENTITY)

    fields = result_fields(result, job)
    return worker.failure = 'protocol' unless fields
    if @db.finish(job, @profiles.fetch(job['profile_id']), Time.now.to_i, **fields)
      if TraceProvider::SHARED_FAILURES.include?(fields[:failure]) || fields[:retry_after].to_i.positive?
        provider = job.fetch('provider')
        TraceMailbox.hold_starts(@path, provider, @db.provider_hold_until(provider))
      end
      worker.job = nil
      worker.state = 'idle'
      worker.crashes = 0
      @next_claim = 0
    end
  end

  def take(worker, channel)
    worker.mailbox.take(channel)
  rescue JSON::ParserError, EncodingError, RuntimeError
    worker.failure = 'protocol'
    nil
  end

  def envelope?(message, type, worker_id)
    message.is_a?(Hash) && message['type'] == type &&
      message['version'] == TraceMailbox::VERSION && message['worker_id'] == worker_id
  end

  def result_fields(result, job)
    started = result['started_at_ms']
    return unless started.nil? || started.is_a?(Integer) &&
      started.between?(job['reserved_at'] * 1000, (Time.now.to_i + 1) * 1000)
    if envelope?(result, 'error', job['worker_id'])
      failure, code, retry_after = result.values_at('failure', 'http_status', 'retry_after')
      return unless TraceProvider::FAILURES.include?(failure) &&
        (code.nil? || code.is_a?(Integer) && code.between?(100, 599)) &&
        (retry_after.nil? || retry_after.is_a?(Integer) && retry_after >= 0)
      return {failure: failure, http_status: code, retry_after: retry_after, started_at_ms: started}
    end
    return unless envelope?(result, 'result', job['worker_id'])

    quotes = result['observations']
    observed = result['observed_at']
    return unless observed.is_a?(Integer) && observed.between?(job['reserved_at'], Time.now.to_i) &&
      (!started || observed >= started / 1000)
    ids = job['jobs'].map { |item| item['id'] }
    return unless quotes.is_a?(Array) && quotes.all? { |quote| valid_quote?(quote, job, ids) }
    return unless quotes.map { |quote| quote['job_id'] }.uniq.size == quotes.size
    {observations: quotes, observed_at: observed, started_at_ms: started}
  end

  def valid_quote?(quote, job, ids)
    return false unless quote.is_a?(Hash)
    id, availability, amount, tax, source, cache, upstream = quote.values_at(
      'job_id', 'availability', 'amount_minor', 'tax', 'provenance', 'cache_state', 'upstream_at')
    expected_source = TraceProvider::PROVENANCE.fetch(job['provider'])[job['kind'] == 'calendar' ? 1 : 0]
    ids.include?(id) && id.is_a?(Integer) && quote['currency'] == job['currency'] &&
      TraceProvider::AVAILABILITY.include?(availability) && TraceProvider::TAX_STATES.include?(tax) &&
      source == expected_source && TraceProvider::CACHE_STATES.include?(cache) &&
      (upstream.nil? || upstream.is_a?(Integer) && upstream.between?(0, Time.now.to_i + 60)) &&
      (availability == 'available' ? amount.is_a?(Integer) && amount.between?(0, Store::MAX_CENTS) : amount.nil?)
  end

  def abandon(worker, reason)
    job = worker.job
    return unless job
    @db.finish(job, @profiles.fetch(job['profile_id']), Time.now.to_i, abandoned: true, failure: reason)
    worker.job = nil
  end

  def schedule_restart(worker)
    worker.state = 'backoff'
    worker.restart_at = monotonic + [0.25 * 2**[worker.crashes, 7].min, 30].min
    worker.crashes += 1
    worker.restarts += 1
    FileUtils.remove_entry_secure(worker.mailbox.path) if worker.mailbox
    worker.mailbox = nil
  end

  def kill_worker(worker, signal)
    Process.kill(signal, worker.pid) if worker.pid
  rescue Errno::ESRCH
    nil
  end

  def shutdown
    until_at = monotonic + SHUTDOWN_SECONDS
    begin
      while @workers.any?(&:job) && monotonic < until_at
        tick(restart: false)
        sleep 0.025
      end
    ensure
      @workers.each { |worker| kill_worker(worker, worker.job ? 'KILL' : 'TERM') }
      deadline = monotonic + 1
      while @workers.any?(&:pid) && monotonic < deadline
        @workers.each { |worker| worker.pid = nil if worker.pid && Process.waitpid(worker.pid, Process::WNOHANG) }
        sleep 0.025
      end
      @workers.each { |worker| kill_worker(worker, 'KILL') }
      @workers.each do |worker|
        Process.waitpid(worker.pid) if worker.pid
        worker.pid = nil
      end
      @workers.each do |worker|
        abandon(worker, 'interrupted')
        worker.state = 'stopped'
      end
      @db.worker_health(@run_id, @workers.select(&:id))
    end
  end
end

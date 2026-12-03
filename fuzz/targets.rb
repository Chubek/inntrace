# Ruby entry points for the libFuzzer binaries in this directory.
#
# fuzz/driver.c starts Coverage before requiring this file.  Each target
# rescues the exception classes that the production callers expect and lets
# every other exception escape to the driver, which records it as a fuzzer
# crash.  That distinction is deliberate: a malformed document may be
# rejected, but it must not raise an unexpected exception class.

require 'json'
require 'bigdecimal'
require 'date'
require 'fileutils'
require 'tmpdir'
require 'zlib'

ROOT = File.expand_path('..', __dir__)
LIB = File.join(ROOT, 'lib')
$LOAD_PATH.unshift(LIB) unless $LOAD_PATH.include?(LIB)

require 'trace_engine'
require 'competitor_survey'

module InnTraceFuzz
  DAY = Date.new(2026, 3, 7)
  RESERVED_AT = Time.utc(2026, 3, 7).to_i

  # Activity names from the provider configuration used in the seeds.
  BOOKING_LISTINGS = (10004..10013).map(&:to_s).freeze
  SEARCH_LISTINGS = %w[181844 181845 181846].freeze
  GOOGLE_LISTING = 'fixture-property'

  class HarnessFailure < StandardError; end

  class << self
    def run(mode, bytes)
      case mode
      when 'config' then config(bytes)
      when 'provider' then provider(bytes)
      when 'envelope' then envelope(bytes)
      when 'competitors' then competitors(bytes)
      when 'ipc' then ipc(bytes)
      else raise HarnessFailure, "unknown fuzz mode #{mode.inspect}"
      end
    ensure
      feed
    end

    # Coverage bridge.  Only the product library is tracked; tracing this
    # file would reward the harness rather than the code under test.
    def feed
      Coverage.result(clear: true, stop: false).each do |file, data|
        next unless file.start_with?("#{LIB}/")

        lines = data[:lines]
        next unless lines.is_a?(Array)

        indexes = ((@indexes ||= {})[file] ||= lines.each_index.map do |line|
          Zlib.crc32("#{file}:#{line}") & 0xffff
        end)
        lines.each_with_index do |count, line|
          cover(indexes[line]) if count.is_a?(Integer) && count.positive?
        end
      end
    end

    private

    def config(bytes)
      data = JSON.parse(bytes)
      configuration = TraceConfig.new(data)
      check_config(configuration)
    rescue JSON::ParserError, EncodingError, RuntimeError
      nil
    end

    def provider(bytes)
      mode = bytes.getbyte(0)
      payload = bytes.byteslice(1, bytes.bytesize - 1) || ''.b
      document = JSON.parse(payload, decimal_class: BigDecimal)
      adapter, kind, jobs = provider_case(mode)
      document = provider_document(document)
      adapter.define_singleton_method(:request) { |_uri, _request| document }
      quotes = adapter.observations(kind, jobs, RESERVED_AT)
      check_quotes(quotes, adapter.name, kind, jobs)
    rescue JSON::ParserError, EncodingError, RuntimeError, TraceProvider::InvalidResponse,
           TraceProvider::Deferred
      nil
    end

    def envelope(bytes)
      result = JSON.parse(bytes)
      raise RuntimeError, 'result envelope must be an object' unless result.is_a?(Hash)

      job = envelope_job
      fields = TraceEngine.allocate.send(:result_fields, result, job)
      check_fields(fields, job)
    rescue JSON::ParserError, EncodingError, RuntimeError
      nil
    end

    def competitors(bytes)
      path = File.join(Dir.tmpdir, "inntrace-fuzz-#{Process.pid}.json")
      File.binwrite(path, bytes)
      survey = CompetitorSurvey.new(nil, 'fixture')
      targets = survey.load_targets(path)
      check_targets(targets)
    rescue JSON::ParserError, RuntimeError
      nil
    ensure
      File.unlink(path) if path && File.exist?(path)
    end

    def ipc(bytes)
      directory = Dir.mktmpdir('inntrace-fuzz-ipc-')
      mailbox = TraceMailbox.new(directory, 'worker')
      File.binwrite(File.join(mailbox.path, 'result.json'), bytes)
      worker = Struct.new(:mailbox, :failure).new(mailbox, nil)
      # The engine validates envelope shape later; any successfully parsed JSON
      # value is a valid return from the transport layer.
      TraceEngine.allocate.send(:take, worker, 'result')
    rescue JSON::ParserError, RuntimeError
      nil
    ensure
      FileUtils.remove_entry_secure(directory) if directory && File.directory?(directory)
    end

    def provider_case(mode)
      case mode
      when 98 # 'b'
        [TraceProvider.new('booking-sandbox', 'nl', 'EUR',
                           TraceContract.normalize('booking-sandbox', {}, workers: 8)),
         'stay', booking_jobs]
      when 115 # 's'
        [TraceProvider.new('booking-search', 'nl', 'EUR',
                           TraceContract.normalize('booking-search',
                                                   {'destination' => 'Amsterdam'}, workers: 8)),
         'stay', search_jobs]
      when 103 # 'g'
        [TraceProvider.new('google', 'nl', 'EUR', TraceContract.normalize('google', {}, workers: 8)),
         'stay', google_stay_jobs]
      when 99 # 'c'
        [TraceProvider.new('google', 'nl', 'EUR', TraceContract.normalize('google', {}, workers: 8)),
         'calendar', google_calendar_jobs]
      else
        raise RuntimeError, 'unknown provider fuzz selector'
      end
    end

    # Mirror the post-parse checks in Provider#request so the fuzzer sees the
    # same contract that the network adapter enforces.
    def provider_document(document)
      raise RuntimeError, 'Expected a provider response object' unless document.is_a?(Hash)
      if document['error'] || document['errors'] && !document['errors'].empty?
        raise RuntimeError, 'Provider returned an error payload'
      end
      document
    end

    def booking_jobs
      BOOKING_LISTINGS.each_with_index.map do |listing, index|
        stay(index + 1, listing, DAY, 2, 3)
      end
    end

    def search_jobs
      SEARCH_LISTINGS.each_with_index.map do |listing, index|
        stay(index + 1, listing, DAY, 2, 3)
      end
    end

    def google_stay_jobs
      [stay(1, GOOGLE_LISTING, DAY, 2, 3)]
    end

    def google_calendar_jobs
      (0..2).map { |offset| stay(offset + 1, GOOGLE_LISTING, DAY + offset, 2, 1) }
    end

    def stay(id, listing, arrival, guests, nights)
      {'id' => id, 'listing' => listing, 'arrival' => arrival.iso8601,
       'departure' => (arrival + nights).iso8601, 'guests' => guests, 'nights' => nights}
    end

    def envelope_job
      jobs = [stay(1, '10004', DAY, 2, 3)]
      {'request_id' => 'request', 'worker_id' => 'worker', 'lease_token' => 'lease',
       'provider' => 'booking-sandbox', 'profile_id' => 'nl/EUR', 'market' => 'nl',
       'market_language' => nil, 'currency' => 'EUR', 'kind' => 'stay',
       'reserved_at' => RESERVED_AT, 'lease_until' => RESERVED_AT + 90, 'jobs' => jobs}
    end

    def check_config(configuration)
      bad = ->(message) { raise HarnessFailure, message }
      bad.call('empty providers') if configuration.providers.empty?
      bad.call('empty profiles') if configuration.profiles.empty?
      ids = configuration.profiles.map { |profile| profile['id'] }
      bad.call('duplicate profile IDs') unless ids.uniq.size == ids.size

      configuration.streams.each do |profile, name, options|
        bad.call('stream provider is not configured') unless configuration.providers.key?(name)
        bad.call('stream is absent from its profile') unless profile['providers'].include?(name)
        bad.call('stream has an unsupported currency') unless TraceConfig::SCALES.key?(profile['currency'])
        bad.call('stream has no options') unless options.is_a?(Hash)
        guests = profile['guests']
        nights = profile['nights']
        bad.call('empty guest dimensions') unless guests.is_a?(Array) && !guests.empty?
        bad.call('empty night dimensions') unless nights.is_a?(Array) && !nights.empty?
        bad.call('guest dimensions out of range') unless guests.all? { |n| n.is_a?(Integer) && n.between?(1, 50) }
        bad.call('night dimensions out of range') unless nights.all? { |n| n.is_a?(Integer) && n.between?(1, 90) }
        bad.call('guest dimensions are not canonical') unless guests == guests.uniq.sort
        bad.call('night dimensions are not canonical') unless nights == nights.uniq.sort
        bad.call('refresh order') unless profile['near_refresh_hours'] <= profile['refresh_hours']
        bad.call('refresh percent') unless profile['refresh_percent'].between?(1, 99)
        bad.call('near days') unless profile['near_days'].between?(0, 364)
      end

      assigned = {}
      configuration.properties.each do |key, listings|
        check_key(key)
        bad.call('empty property listing map') unless listings.is_a?(Hash) && !listings.empty?
        listings.each do |name, id|
          bad.call('property listing provider is not configured') unless configuration.providers.key?(name)
          check_key(id)
          bad.call('duplicate provider listing') if assigned[[name, id]]
          assigned[[name, id]] = true
        end
      end
    end

    def check_key(value)
      valid = value.is_a?(String) && value.valid_encoding? &&
              value.bytesize.between?(1, 512) && !value.match?(/[[:cntrl:]]/)
      raise HarnessFailure, 'invalid identifier escaped configuration validation' unless valid
    end

    def check_quotes(quotes, provider, kind, jobs)
      raise HarnessFailure, 'observations did not return an array' unless quotes.is_a?(Array)

      engine = TraceEngine.allocate
      job = {'provider' => provider, 'kind' => kind, 'currency' => 'EUR', 'jobs' => jobs}
      ids = jobs.map { |item| item['id'] }
      raise HarnessFailure, 'duplicate quote job IDs' unless quotes.map { |q| q['job_id'] }.uniq.size == quotes.size
      quotes.each do |quote|
        unless engine.send(:valid_quote?, quote, job, ids)
          raise HarnessFailure, "invalid quote escaped normalization: #{quote.inspect}"
        end
      end
    end

    def check_fields(fields, job)
      return if fields.nil?

      raise HarnessFailure, 'result_fields returned a non-hash' unless fields.is_a?(Hash)
      if fields.key?(:failure)
        unless TraceProvider::FAILURES.include?(fields[:failure])
          raise HarnessFailure, "invalid failure escaped envelope validation: #{fields[:failure].inspect}"
        end
      end
      observations = fields[:observations]
      if observations
        raise HarnessFailure, 'observations did not stay an array' unless observations.is_a?(Array)
        quotes = observations
        engine = TraceEngine.allocate
        ids = job['jobs'].map { |item| item['id'] }
        quotes.each do |quote|
          next if engine.send(:valid_quote?, quote, job, ids)

          raise HarnessFailure, "invalid quote escaped envelope validation: #{quote.inspect}"
        end
      end
    end

    def check_targets(targets)
      raise HarnessFailure, 'targets did not return an array' unless targets.is_a?(Array)

      urls = targets.map { |target| target[:url] }
      raise HarnessFailure, 'duplicate target URLs' unless urls.uniq.size == urls.size
      targets.each do |target|
        check_key(target[:key])
        url = target[:url]
        raise HarnessFailure, 'invalid target URL escaped validation' unless
          url.is_a?(String) && url.valid_encoding? && url.start_with?('http')
        raise HarnessFailure, 'invalid hotel path escaped validation' unless
          target[:path].is_a?(String) && target[:path].start_with?('/hotel/')
        next unless target[:guests]

        raise HarnessFailure, 'invalid guest count escaped validation' unless
          target[:guests].is_a?(Integer) && target[:guests].between?(1, 50)
      end
    end
  end
end

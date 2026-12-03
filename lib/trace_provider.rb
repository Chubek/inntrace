require_relative 'trace_config'

class TraceProvider < Provider
  # Registry of normalized values permitted in IPC and persisted diagnostics.
  PROVENANCE = {
    'demo' => ['demo_synthetic'],
    'booking' => ['booking_3_3_availability'],
    'booking-sandbox' => ['booking_3_3_availability'],
    'booking-search' => %w[serpapi_booking_search serpapi_booking_search],
    'google' => %w[serpapi_google_hotels_total serpapi_google_hotels_calendar]
  }.freeze
  CACHE_STATES = %w[fresh cached unknown synthetic].freeze
  TAX_STATES = %w[included excluded unknown].freeze
  AVAILABILITY = %w[available unavailable unsupported].freeze
  FAILURES = %w[auth throttled upstream transport invalid_response rejected deferred].freeze
  SHARED_FAILURES = %w[auth throttled upstream transport].freeze
  class InvalidResponse < StandardError; end
  class Deferred < StandardError; end

  def initialize(name, market, currency, options, start_gate: nil)
    super(name, market)
    @currency, @options, @start_gate = currency, options, start_gate
  end

  # An array keyed by internal job ID permits many arrivals or properties per response.
  # Omitted IDs are incomplete and will be retried; they do not imply unavailability.
  def observations(kind, jobs, reserved_at)
    validate_batch(kind, jobs)
    begin
      case name
      when 'demo'
        result = fetch(jobs)
        jobs.map do |job|
          quote(job, amount: result.fetch(job['listing']), tax: 'unknown',
            source: PROVENANCE.fetch(name).first, cache: 'synthetic', minor: true)
        end
      when 'booking', 'booking-sandbox'
        booking_availability(jobs)
      when 'booking-search'
        booking_search(jobs, reserved_at)
      when 'google'
        google_observations(kind, jobs, reserved_at)
      end
    rescue InvalidResponse, Deferred
      raise
    rescue ArgumentError, KeyError, TypeError, NoMethodError
      # Upstream JSON is untrusted. A field of the wrong shape is an invalid
      # response, not a programming error in this adapter.
      raise InvalidResponse
    end
  end

  def self.failure(error)
    return {'failure' => 'deferred'} if error.is_a?(Deferred)
    code = error.code if error.is_a?(HTTPError)
    category =
      case code
      when 401, 403 then 'auth'
      when 429 then 'throttled'
      when 408, 500..599 then 'upstream'
      when Integer then 'rejected'
      else shared_failure?(error) ? 'transport' : 'invalid_response'
      end
    {'failure' => category, 'http_status' => code,
     'retry_after' => code ? error.delay : nil}
  end

  private

  def validate_batch(kind, jobs)
    first = jobs.fetch(0)
    if kind == 'calendar'
      raise ArgumentError unless name == 'google' && jobs.all? { |job|
        job['nights'] == 1 && job.values_at('listing', 'guests') == first.values_at('listing', 'guests')
      }
    else
      limit = name == 'google' ? 1 : @options.fetch('batch_size', 50)
      raise ArgumentError unless kind == 'stay' && jobs.size <= limit && jobs.all? { |job|
        job.values_at('arrival','departure','guests','nights') == first.values_at('arrival','departure','guests','nights')
      }
    end
  end

  def request_with_body(http, request)
    body = String.new(encoding: Encoding::BINARY)
    request['Accept-Encoding'] = 'identity'
    @start_gate&.call
    response = http.request(request) do |reply|
      raise HTTPError.new(reply) unless reply.is_a?(Net::HTTPSuccess)
      reply.read_body do |chunk|
        raise InvalidResponse if body.bytesize + chunk.bytesize > MAX_RESPONSE_BYTES
        body << chunk
      end
    end
    [response, body]
  end

  def booking_availability(jobs)
    first = jobs.fetch(0)
    host = name == 'booking' ? 'demandapi.booking.com' : 'demandapi-sandbox.booking.com'
    uri = URI("https://#{host}/3.3/accommodations/availability")
    req = Net::HTTP::Post.new(uri, 'Authorization' => "Bearer #{@token}",
      'X-Affiliate-Id' => @affiliate, 'Content-Type' => 'application/json')
    req.body = JSON.generate(accommodations: jobs.map { |job| Integer(job['listing'], 10) },
      checkin: first['arrival'], checkout: first['departure'], currency: @currency,
      booker: {country: market, platform: 'desktop'},
      guests: {number_of_adults: first['guests'], number_of_rooms: 1})
    data = request(uri, req)
    rows = data['data']
    raise InvalidResponse unless rows.is_a?(Array) && !data['next_page'] && !data.dig('metadata', 'next_page')
    matched = index_rows(rows, jobs.to_h { |job| [job['listing'], job] }) do |row|
      raise InvalidResponse unless row['id'].is_a?(Integer)
      row['id'].to_s
    end
    matched.filter_map do |row, job|
      source = PROVENANCE.fetch(name).first
      raise InvalidResponse unless row['currency'].is_a?(Hash) && row.dig('currency', 'booker') == @currency
      validate_echo(row, 'checkin' => job['arrival'], 'checkout' => job['departure'])
      products = row['products']
      recommendation = row['recommendation']
      if products == [] && recommendation.nil?
        quote(job, source: source, cache: 'fresh')
      elsif recommendation.is_a?(Hash) && products.is_a?(Array) && !products.empty?
        allocation = recommendation['products']
        raise InvalidResponse unless allocation.is_a?(Array) && allocation.size == 1 &&
          allocation.first.is_a?(Hash) && allocation.first['number_of_adults'] == job['guests'] &&
          allocation.first['children'] == [] && products.any? { |p| p.is_a?(Hash) && p['id'] == allocation.first['id'] } &&
          allocation.first['id'].is_a?(String)
        quote(job, amount: required_amount(recommendation.dig('price', 'total', 'booker_currency')),
          tax: 'included', source: source, cache: 'fresh')
      end
    end
  end

  # SerpApi runs a Booking.com destination search, not a listing lookup. One
  # request prices the destination's ranked window, so a requested property that
  # falls outside it is incomplete, never a no-offer, and a property returned
  # without a price proves nothing about availability.
  def booking_search(jobs, reserved_at)
    first = jobs.fetch(0)
    scope = {'engine' => 'booking', 'q' => @options.fetch('destination'),
      'check_in_date' => first['arrival'], 'check_out_date' => first['departure'],
      'adults' => first['guests'], 'rooms' => 1, 'currency' => @currency}
    params = scope.merge('limit' => @options.fetch('search_limit'))
    params['hl'] = @options['market_language'] if @options['market_language']
    uri = URI('https://serpapi.com/search.json')
    uri.query = URI.encode_www_form(params.merge('api_key' => @key, 'no_cache' => !@options['allow_cache']))
    data = request(uri, Net::HTTP::Get.new(uri))
    metadata = data['search_metadata']
    echoed = data['search_parameters']
    raise InvalidResponse unless metadata.is_a?(Hash) && metadata['status'] == 'Success' && echoed.is_a?(Hash)
    scope.each do |key, value|
      raise InvalidResponse unless echoed[key].to_s == value.to_s
    end
    %w[hl limit].each do |key|
      raise InvalidResponse if params.key?(key) && echoed.key?(key) && echoed[key].to_s != params[key].to_s
    end
    if echoed.key?('no_cache') && echoed['no_cache'].to_s != (!@options['allow_cache']).to_s
      raise InvalidResponse
    end
    upstream, cache = freshness(metadata, reserved_at)
    rows = data['properties']
    raise InvalidResponse unless rows.is_a?(Array)
    requested = jobs.to_h { |job| [job['listing'], job] }
    found = {}
    rows.each do |row|
      raise InvalidResponse unless row.is_a?(Hash) && row['property_id'].is_a?(Integer)
      key = row['property_id'].to_s
      # Unrequested properties are expected; a repeated requested one is not.
      next unless requested.key?(key)
      raise InvalidResponse if found.key?(key)
      found[key] = row
    end
    jobs.filter_map do |job|
      row = found[job['listing']]
      next unless row
      raise InvalidResponse unless row['currency'] == @currency
      next if row['extracted_price'].nil?
      quote(job, amount: required_amount(row['extracted_price']), tax: 'excluded',
        source: PROVENANCE.fetch(name).first, cache: cache, upstream: upstream)
    end
  end

  def google_observations(kind, jobs, reserved_at)
    first = jobs.fetch(0)
    calendar = kind == 'calendar'
    arrivals = jobs.to_h { |job| [job['arrival'], job] }
    dates = if calendar
              {'start_date' => arrivals.keys.min, 'end_date' => arrivals.keys.max}
            else
              {'check_in_date' => first['arrival'], 'check_out_date' => first['departure']}
            end
    engine = calendar ? 'google_hotels_price_calendar' : 'google_hotels'
    params = dates.merge('engine' => engine, 'property_token' => first['listing'], 'gl' => market,
      'currency' => @currency, 'adults' => first['guests'], 'children' => 0)
    params['hl'] = @options['market_language'] if @options['market_language']
    uri = URI('https://serpapi.com/search.json')
    uri.query = URI.encode_www_form(params.merge('api_key' => @key, 'no_cache' => !@options['allow_cache']))
    data = request(uri, Net::HTTP::Get.new(uri))
    metadata = data['search_metadata']
    echoed = data['search_parameters']
    raise InvalidResponse unless metadata.is_a?(Hash) && metadata['status'] == 'Success' && echoed.is_a?(Hash)
    # SerpApi may omit default children=0. All other sent scope parameters must match.
    params.each do |key, value|
      next if key == 'children' && !echoed.key?(key)
      raise InvalidResponse unless echoed[key].to_s == value.to_s
    end
    validate_echo(data, params.reject { |key, _| key == 'engine' })
    upstream, cache = freshness(metadata, reserved_at)
    if calendar
      raise InvalidResponse unless data['prices'].is_a?(Array)
      seen = {}
      data['prices'].filter_map do |row|
        raise InvalidResponse unless row.is_a?(Hash) && row['currency'] == @currency
        date = row.fetch('date')
        raise InvalidResponse unless date.is_a?(String) && Date.iso8601(date).iso8601 == date &&
          date.between?(dates['start_date'], dates['end_date']) && !seen[date]
        seen[date] = true
        job = arrivals[date]
        next unless job
        validate_echo(row, 'currency' => @currency, 'adults' => job['guests'], 'children' => 0,
          'check_in_date' => job['arrival'], 'check_out_date' => job['departure'])
        amount = row['extracted_after_taxes_fees']
        next if amount.nil?
        quote(job, amount: amount, tax: 'included', source: PROVENANCE.fetch(name).last,
          cache: cache, upstream: upstream)
      end
    else
      total = data['total_rate']
      source = PROVENANCE.fetch(name).first
      if total.is_a?(Hash)
        validate_echo(total, 'currency' => @currency)
        [quote(first, amount: required_amount(total['extracted_after_taxes_fees']),
          tax: 'included', source: source, cache: cache, upstream: upstream)]
      elsif total.nil? && data['rate_per_night'].nil? && data['prices'] == [] &&
          [[], nil].include?(data['featured_prices'])
        # A successful dated result explicitly returning an empty offers array.
        [quote(first, source: source, cache: cache, upstream: upstream)]
      else
        []
      end
    end
  rescue ArgumentError, KeyError, TypeError
    raise InvalidResponse
  end

  def validate_echo(data, expected)
    expected.each do |key, value|
      raise InvalidResponse if data.key?(key) && data[key].to_s != value.to_s
    end
  end

  # An upstream creation time before the reservation began means a cache hit.
  def freshness(metadata, reserved_at)
    upstream = nil
    if metadata.key?('created_at')
      created = metadata['created_at']
      raise InvalidResponse unless created.is_a?(String) && created.valid_encoding? &&
        created.match?(/\A\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(?:\.\d+)?(?: UTC|Z|[+-]\d\d:\d\d)\z/)
      begin
        upstream = Time.parse(created).to_i
      rescue ArgumentError
        raise InvalidResponse
      end
      raise InvalidResponse unless upstream.between?(0, Time.now.to_i + 60)
    end
    cache = if upstream && upstream < reserved_at
              'cached'
            elsif !@options['allow_cache']
              'fresh'
            else
              'unknown'
            end
    [upstream, cache]
  end

  def index_rows(rows, requested)
    seen = {}
    rows.map do |row|
      raise InvalidResponse unless row.is_a?(Hash)
      key = yield row
      raise InvalidResponse unless requested.key?(key) && !seen[key]
      seen[key] = true
      [row, requested.fetch(key)]
    end
  end

  def required_amount(value)
    raise InvalidResponse if value.nil?
    value
  end

  def quote(job, source:, cache:, amount: nil, tax: 'unknown', upstream: nil, minor: false)
    unless amount.nil? || amount.is_a?(Numeric) && amount.finite? && amount >= 0
      raise InvalidResponse
    end
    if amount
      scaled = minor ? amount : BigDecimal(amount.to_s) * 10**TraceConfig::SCALES.fetch(@currency)
      raise InvalidResponse if scaled > 2**63 - 1 || scaled.to_i != scaled
      amount = scaled.to_i
    end
    {'job_id' => job.fetch('id'), 'availability' => amount ? 'available' : 'unavailable',
     'amount_minor' => amount, 'currency' => @currency, 'tax' => tax, 'provenance' => source,
     'cache_state' => cache, 'upstream_at' => upstream}
  end
end

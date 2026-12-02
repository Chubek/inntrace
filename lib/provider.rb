require 'net/http'
require 'json'
require 'bigdecimal'
require 'date'
require 'time'
require 'zlib'
require 'stringio'

class Provider
  MAX_RESPONSE_BYTES = 16 * 1024 * 1024
  class HTTPError < StandardError
    attr_reader :code, :delay

    def initialize(response)
      @code = response.code.to_i
      header = response['Retry-After']
      @delay = if header&.match?(/\A\d+\z/)
                 header.to_i
               elsif header
                 (Time.httpdate(header) - Time.now).ceil rescue nil
               end
      @delay = nil unless @delay.is_a?(Integer) && @delay.positive?
      super("Provider returned HTTP #{@code}")
    end
  end

  def self.shared_failure?(error)
    case error
    when HTTPError
      [401, 403, 408, 429].include?(error.code) || (500..599).cover?(error.code)
    when SocketError, Timeout::Error, EOFError, Errno::ECONNREFUSED, Errno::ECONNRESET,
         Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
         OpenSSL::SSL::SSLError
      true
    else
      false
    end
  end

  SUPPORTED = %w[demo booking booking-sandbox google booking-search].freeze

  def self.supported
    SUPPORTED
  end

  attr_reader :name, :market

  def initialize(name, market)
    raise 'Unknown provider' unless self.class.supported.include?(name)
    raise 'Market must be a lowercase two-letter country' unless market.match?(/\A[a-z]{2}\z/)
    @name, @market = name, market
    case name
    when 'booking', 'booking-sandbox'
      @token = ENV['BOOKING_TOKEN']
      @affiliate = ENV['BOOKING_AFFILIATE_ID']
    when 'google', 'booking-search'
      @key = ENV['SERPAPI_KEY']
    end
  end

  def describe
    {'name' => name, 'market' => market,
     'credentials' => credential_keys.to_h { |key| [key, present?(key)] }}
  end

  def credentials?
    credential_keys.all? { |key| present?(key) }
  end

  # Legacy v1 quote mapping. Live TRACE calls TraceProvider#observations instead.
  def fetch(batch)
    job = batch.fetch(0)
    listing_ids = batch.map { |r| r.fetch('listing') }
    arrival = job.fetch('arrival')
    adults = job.fetch('guests')
    nights = job.fetch('nights')
    unless batch.all? { |stay| stay.values_at('arrival', 'guests', 'nights') == [arrival, adults, nights] }
      raise ArgumentError, 'All listings in a request must share the same itinerary'
    end
    departure = (Date.iso8601(arrival) + nights).iso8601
    case name
    when 'demo'
      listing_ids.to_h do |id|
        nightly = 7000 + Zlib.crc32(id + arrival) % 5000 + adults * 600
        [id, nightly * job['nights']]
      end
    when 'booking', 'booking-sandbox'
      raise ArgumentError, 'Booking.com supports up to ten listings per request' if listing_ids.size > 10
      ids = listing_ids.map { |id| Integer(id, 10) }
      host = name == 'booking' ? 'demandapi.booking.com' : 'demandapi-sandbox.booking.com'
      uri = URI("https://#{host}/3.1/accommodations/search")
      req = Net::HTTP::Post.new(uri, 'Authorization'=>"Bearer #{@token}",
        'X-Affiliate-Id'=>@affiliate, 'Content-Type'=>'application/json')
      req.body = JSON.generate(accommodations: ids, checkin: arrival, checkout: departure,
        currency: 'EUR', booker: {country: market, platform: 'desktop'},
        guests: {number_of_adults: adults, number_of_rooms: 1}, rows: 10)
      booking_prices(request(uri, req), listing_ids)
    when 'booking-search'
      # Destination search cannot be replayed one listing at a time from a v1 batch.
      raise ArgumentError, 'booking-search quotes are collected only through TRACE ingestion'
    when 'google'
      raise 'Google Hotels supports exactly one listing per request' if listing_ids.size != 1
      id = listing_ids.fetch(0)
      uri = URI('https://serpapi.com/search.json')
      uri.query = URI.encode_www_form(engine: 'google_hotels', property_token: id, gl: market,
        currency: 'EUR', adults: adults, check_in_date: arrival, check_out_date: departure, api_key: @key)
      data = request(uri, Net::HTTP::Get.new(uri))
      raise 'Unexpected Google Hotels listing' unless data.fetch('property_token') == id

      total_rate = data['total_rate']
      featured = data['featured_prices']
      if data.key?('search_metadata') && data.dig('search_metadata', 'status') != 'Success'
        raise 'Incomplete Google Hotels result'
      end
      return {id => cents(total_rate.fetch('extracted_after_taxes_fees'))} if total_rate.is_a?(Hash)
      return {id => nil} if total_rate.nil? && data['prices'] == [] && (featured.nil? || featured == [])

      raise 'Missing Google Hotels tax-inclusive stay total'
    end
  end

  def booking_prices(data, ids)
    raise 'Missing Booking.com data' unless data.key?('data')
    rows = data.fetch('data')
    raise 'Incomplete Booking.com result' unless rows.is_a?(Array) && !data['next_page']
    found = {}
    rows.each do |row|
      id = row.fetch('id').to_s
      raise 'Unexpected Booking.com listing or currency' unless ids.include?(id) && !found.key?(id) && row.fetch('currency') == 'EUR'
      found[id] = cents(row.fetch('price').fetch('total'))
    end
    ids.to_h { |id| [id, found[id]] }
  end

  def cents(value)
    raise 'Invalid stay price' unless value.is_a?(Numeric) && value.finite? && value >= 0
    (BigDecimal(value.to_s) * 100).round.to_i
  end

  def request(uri, req)
    response, body = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 8, read_timeout: 20,
      write_timeout: 10, max_retries: 0) { |http| request_with_body(http, req) }
    raise HTTPError.new(response) unless response.is_a?(Net::HTTPSuccess)
    body = body.to_s
    if response['Content-Encoding'].to_s.downcase == 'gzip' || body.unpack1('H4') == '1f8b'
      begin
        body = Zlib::GzipReader.wrap(StringIO.new(body.b)) { |reader| reader.read(MAX_RESPONSE_BYTES + 1) }
      rescue Zlib::Error
        raise 'Provider returned a corrupt gzip response'
      end
    end
    raise 'Oversized provider response' if body.to_s.bytesize > MAX_RESPONSE_BYTES
    raise 'Provider returned a non-JSON response' if body.empty?
    begin
      data = JSON.parse(body, decimal_class: BigDecimal)
    rescue JSON::ParserError, EncodingError
      raise 'Provider returned a non-JSON response'
    end
    raise 'Expected a provider response object' unless data.is_a?(Hash)
    raise 'Provider returned an error payload' if data['error'] || data['errors'] && !data['errors'].empty?
    data
  end

  private

  def request_with_body(http, request)
    response = http.request(request)
    [response, response.body]
  end

  def credential_keys
    case name
    when 'booking', 'booking-sandbox' then %w[BOOKING_TOKEN BOOKING_AFFILIATE_ID]
    when 'google', 'booking-search' then %w[SERPAPI_KEY]
    else []
    end
  end

  def present?(key)
    !ENV[key].to_s.empty?
  end
end

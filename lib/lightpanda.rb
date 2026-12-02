require 'json'
require 'net/http'

class Lightpanda
  MAX_RESPONSE = 768 * 1024
  SCHEMA = {
    'name' => '[data-testid="title"], #hp_hotel_name',
    'address' => '[data-testid="address"], #showMap2 .hp_address_subtitle, .hp_address_subtitle',
    'description' => '[data-testid="property-description"], #property_description_content',
    'rating_display' => '[data-testid="review-score-right-component"]',
    'checkin_display' => '[data-testid="check-in"]',
    'checkout_display' => '[data-testid="check-out"]',
    'availability_display' => '[data-testid="availability-message"], #availability_msg',
    'amenities' => [{'selector' => '[data-testid="property-most-popular-facilities-wrapper"] li', 'limit' => 80}],
    'room_names' => [{'selector' => '.hprt-roomtype-icon-link, [data-testid="room-name"]', 'limit' => 50}],
    'displayed_prices' => [{'selector' => '#hprt-table .prco-valign-middle-helper, [data-testid="availability-table"] [data-testid="price-and-discounted-price"]', 'limit' => 50}],
    'challenge' => [
      {'selector' => '#challenge-form, #px-captcha, iframe[src*="captcha"]', 'limit' => 1}
    ]
  }.freeze
  LODGING_TYPES = %w[Hotel LodgingBusiness Hostel Motel BedAndBreakfast Resort VacationRental
                     Apartment Accommodation].freeze

  class Failure < StandardError
    attr_reader :outcome, :status

    def initialize(outcome, status = nil)
      @outcome, @status = outcome, status
      super(outcome)
    end
  end

  def initialize(port)
    @port = port
    @id = 0
  end

  def collect(url)
    initialize_session
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    navigation = tool('goto', 'url' => url, 'timeout' => 12_000, 'waitUntil' => 'load')
    state = navigation['structuredContent']
    state = {} unless state.is_a?(Hash)
    status = state['httpStatus']
    status = nil unless status.is_a?(Integer) && status.between?(100, 599)
    note = text(navigation)
    raise Failure.new('robots') if note.match?(/navigation failed: RobotsBlocked\b/i)
    raise Failure.new('blocked', status) if [401, 403, 407, 451].include?(status) ||
      note.match?(/^(?:Blocked by a .* bot challenge|A .* bot challenge blocked some)/i) ||
      state['title'].to_s.strip.match?(/\A(?:access denied|just a moment|verify (?:that )?you are human|captcha)[.!… ]*\z/i)
    raise Failure.new('throttled', status) if status == 429 || note.match?(/\d+ of the page's own request\(s\) were refused with HTTP 403\/429/)
    raise Failure.new('upstream', status) if status && status >= 500
    raise Failure.new('transport') if navigation['isError'] || status.nil? || note.include?('before the timeout')
    raise Failure.new('invalid', status) unless status.between?(200, 299) && yield(state['url'])
    latency = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round

    dom = json_tool('extract', 'schema' => JSON.generate(SCHEMA))
    raise Failure.new('blocked', status) if Array(dom['challenge']).any?
    metadata = json_tool('structuredData')
    markdown = text(checked_tool('markdown', 'maxBytes' => 48_000, 'strip' => {'clutter' => true}))
    final_url = text(checked_tool('getUrl')).strip
    raise Failure.new('invalid', status) unless yield(final_url) && final_url == state['url']

    {
      status: status, latency: latency, url: final_url, metadata: metadata,
      markdown: clip(markdown, 49_152), facts: facts(metadata, dom, status)
    }
  rescue JSON::ParserError
    raise Failure.new('invalid')
  rescue IOError, SystemCallError, Timeout::Error, Net::HTTPBadResponse
    raise Failure.new('transport')
  ensure
    close_session
  end

  private

  def initialize_session
    result = rpc('initialize', {'protocolVersion' => '2025-03-26', 'capabilities' => {},
                               'clientInfo' => {'name' => 'inntrace', 'version' => '1'}})
    raise Failure.new('transport') unless @session && result['protocolVersion']
    rpc('notifications/initialized', nil, notification: true)
  end

  def close_session
    return unless @session
    request(Net::HTTP::Delete.new('/mcp'), read_timeout: 2)
  rescue IOError, SystemCallError, Timeout::Error, Net::HTTPBadResponse, Failure
    nil
  ensure
    @session = nil
  end

  def request(req, read_timeout: 18)
    req['Mcp-Session-Id'] = @session if @session
    req['Accept'] = 'application/json'
    http = Net::HTTP.new('127.0.0.1', @port, nil)
    http.open_timeout = 2
    http.read_timeout = read_timeout
    http.write_timeout = 2
    http.max_retries = 0
    body = +''
    response = http.request(req) do |reply|
      raise Failure.new('transport') unless reply.is_a?(Net::HTTPSuccess)
      reply.read_body do |chunk|
        raise Failure.new('invalid') if body.bytesize + chunk.bytesize > MAX_RESPONSE
        body << chunk
      end
    end
    [response, body]
  end

  def rpc(method, params, notification: false)
    payload = {'jsonrpc' => '2.0', 'method' => method}
    payload['id'] = (@id += 1) unless notification
    payload['params'] = params if params
    post = Net::HTTP::Post.new('/mcp')
    post['Content-Type'] = 'application/json'
    post.body = JSON.generate(payload)
    response, body = request(post)
    return if notification
    @session = response['Mcp-Session-Id'] if method == 'initialize'
    message = JSON.parse(body)
    raise Failure.new('transport') unless message.is_a?(Hash) && message['id'] == @id
    message['result'] || {'isError' => true, 'content' => [{'text' => message.dig('error', 'message')}]}
  end

  def tool(name, args)
    result = rpc('tools/call', {'name' => name, 'arguments' => args})
    raise Failure.new('invalid') unless result.is_a?(Hash)
    result
  end

  def checked_tool(name, args = {})
    result = tool(name, args)
    raise Failure.new('invalid') if result['isError']
    result
  end

  def text(result)
    result.dig('content', 0, 'text').to_s
  end

  def json_tool(name, args = {})
    value = JSON.parse(text(checked_tool(name, args)))
    raise Failure.new('invalid') unless value.is_a?(Hash)
    value
  end

  def clip(value, bytes)
    value.to_s.byteslice(0, bytes).scrub('').strip
  end

  def facts(metadata, dom, status)
    lodging = Array(metadata['jsonLd']).filter_map do |block|
      JSON.parse(block) if block.is_a?(String)
    rescue JSON::ParserError
      nil
    end.flat_map { |block| block.is_a?(Hash) ? [block, *block['@graph']] : block }
      .find do |entry|
        entry.is_a?(Hash) && Array(entry['@type']).any? { |type| LODGING_TYPES.include?(type.to_s.split('/').last) }
      end || {}
    name = clip(dom['name'] || lodging['name'], 1024)
    raise Failure.new('invalid', status) if name.empty?

    address = lodging['address']
    if address.is_a?(Hash)
      address = address.values_at('streetAddress', 'addressLocality', 'addressRegion', 'postalCode', 'addressCountry')
        .grep(String).join(', ')
    end
    rating = lodging['aggregateRating'].is_a?(Hash) ? lodging['aggregateRating'] : {}
    score = Float(rating['ratingValue'], exception: false)
    scale = Float(rating['bestRating'], exception: false)
    count = Integer(rating['reviewCount'] || rating['ratingCount'], exception: false)
    facts = {
      'name' => name, 'address' => clip(dom['address'] || address, 2048),
      'description' => clip(dom['description'] || lodging['description'], 12_000),
      'rating' => (score if score&.finite? && score >= 0),
      'rating_scale' => (scale if scale&.finite? && scale > 0),
      'review_count' => (count if count && count.between?(0, 2**63 - 1)),
      'rating_display' => clip(dom['rating_display'], 1024),
      'checkin_display' => clip(dom['checkin_display'] || lodging['checkinTime'], 1024),
      'checkout_display' => clip(dom['checkout_display'] || lodging['checkoutTime'], 1024),
      'availability_display' => clip(dom['availability_display'], 2048)
    }
    %w[amenities room_names displayed_prices].each do |field|
      facts[field] = Array(dom[field]).grep(String).map { |value| clip(value, 1024) }.reject(&:empty?).uniq
    end
    facts
  end
end

#!/usr/bin/env ruby
# Offline verification for the Booking.com competitor-page scraper.
#
# These fixtures are synthetic Booking-like HTML, not pages downloaded from
# Booking.com. The test stubs only the Lightpanda MCP transport; the real
# Lightpanda.collect parser, facts extraction, and CompetitorSurvey persistence
# path are exercised. Run:
#   ruby test/competitor_fixture_check.rb
require 'json'
require 'uri'
require 'date'
require 'tmpdir'

ROOT = File.expand_path('..', __dir__)
FIXTURE_DIR = File.join(__dir__, 'fixtures')
FIXTURE_PORT = 18_894
BROWSER_PORT = 18_893

require_relative '../lib/competitor_survey'
require_relative '../lib/store'

def check(condition, message)
  raise message unless condition
end

FIXTURE_PAGES = {
  '/hotel/nl/fixture-canal.html' => 'booking_hotel_canal.html',
  '/hotel/nl/fixture-garden.html' => 'booking_hotel_garden.html',
  '/hotel/nl/fixture-challenge.html' => 'booking_hotel_challenge.html',
  '/hotel/nl/fixture-invalid.html' => 'booking_hotel_invalid.html'
}.freeze

# Replace only the network-facing MCP calls. Everything below `collect` stays
# in the production classes: status checks, challenge detection, DOM/JSON-LD
# fact extraction, URL validation, and SQLite writes.
class Lightpanda
  class << self
    attr_accessor :fixture_pages
  end

  def initialize(port)
    @port = port
    @fixture_url = nil
    @fixture_html = nil
  end

  def initialize_session
    @session = 'fixture-session'
  end

  def close_session; end

  def tool(name, args)
    case name
    when 'goto'
      @fixture_url = args.fetch('url')
      path = URI(@fixture_url).path
      @fixture_html = self.class.fixture_pages.fetch(path)
      {
        'structuredContent' => {
          'httpStatus' => 200,
          'url' => @fixture_url,
          'title' => 'Fixture hotel'
        },
        'content' => [{'text' => ''}],
        'isError' => false
      }
    else
      raise "Unexpected Lightpanda tool in fixture test: #{name}"
    end
  end

  def json_tool(name, _args = {})
    case name
    when 'extract' then build_dom(@fixture_html)
    when 'structuredData' then build_metadata(@fixture_html)
    else raise "Unexpected Lightpanda JSON tool in fixture test: #{name}"
    end
  end

  def checked_tool(name, _args = {})
    case name
    when 'markdown'
      {'content' => [{'text' => markdown(@fixture_html)}], 'isError' => false}
    when 'getUrl'
      {'content' => [{'text' => @fixture_url}]}
    else
      raise "Unexpected Lightpanda tool in fixture test: #{name}"
    end
  end

  private

  def strip_tags(value)
    value.to_s.gsub(/<[^>]*>/, '')
            .gsub('&euro;', '€').gsub('&amp;', '&').gsub('&nbsp;', ' ')
            .strip
  end

  def testid_text(html, name)
    match = html.match(/<[^>]*data-testid="#{Regexp.escape(name)}"[^>]*>(.*?)<\/[^>]+>/m)
    match ? strip_tags(match[1]) : nil
  end

  def build_dom(html)
    amenities = html.scan(/<li[^>]*>(.*?)<\/li>/m).flatten.map { |item| strip_tags(item) }
    rooms = html.scan(/<a[^>]*class="[^"]*hprt-roomtype-icon-link[^"]*"[^>]*>(.*?)<\/a>/m).flatten
    rooms += html.scan(/<[^>]*data-testid="room-name"[^>]*>(.*?)<\/[^>]+>/m).flatten
    prices = html.scan(/<span[^>]*class="[^"]*prco-valign-middle-helper[^"]*"[^>]*>(.*?)<\/span>/m).flatten
    prices += html.scan(/<[^>]*data-testid="price-and-discounted-price"[^>]*>(.*?)<\/[^>]+>/m).flatten
    challenge = []
    challenge << 'captcha' if html.match?(/id="px-captcha"|id="challenge-form"|iframe[^>]*captcha/i)

    {
      'name' => testid_text(html, 'title'),
      'address' => testid_text(html, 'address'),
      'description' => testid_text(html, 'property-description'),
      'rating_display' => testid_text(html, 'review-score-right-component'),
      'checkin_display' => testid_text(html, 'check-in'),
      'checkout_display' => testid_text(html, 'check-out'),
      'availability_display' => testid_text(html, 'availability-message'),
      'amenities' => amenities,
      'room_names' => rooms.map { |room| strip_tags(room) }.uniq,
      'displayed_prices' => prices.map { |price| strip_tags(price) }.uniq,
      'challenge' => challenge
    }
  end

  def build_metadata(html)
    json_ld = html.scan(/<script[^>]*type="application\/ld\+json"[^>]*>(.*?)<\/script>/m)
                  .flatten.map(&:strip).reject(&:empty?)
    {'jsonLd' => json_ld}
  end

  def markdown(html)
    text = html.gsub(/<script.*?<\/script>/m, '')
               .gsub(/<style.*?<\/style>/m, '')
               .gsub(/<[^>]*>/, ' ')
               .gsub('&euro;', '€').gsub('&amp;', '&')
               .gsub(/\s+/, ' ')
               .strip
    text.byteslice(0, 48_000).to_s
  end
end

Lightpanda.fixture_pages = FIXTURE_PAGES.to_h do |path, file|
  [path, File.read(File.join(FIXTURE_DIR, file), encoding: 'UTF-8')]
end

def fixture_url(path)
  "http://127.0.0.1:#{FIXTURE_PORT}#{path}"
end

def collect_fixture(path)
  Lightpanda.new(BROWSER_PORT).collect(fixture_url(path)) { true }
end

# ---------------------------------------------------------------------------
# Live URLs are deliberately rejected in fixture mode: wget'ed pages cannot be
# passed to the scraper as local files or as live targets.
# ---------------------------------------------------------------------------
Dir.mktmpdir do |dir|
  live_map = File.join(dir, 'live.json')
  File.write(live_map, JSON.generate('hotel' => 'https://www.booking.com/hotel/nl/example.html'))
  begin
    CompetitorSurvey.new(nil, 'fixture').load_targets(live_map)
    raise 'fixture mode accepted a live Booking.com URL'
  rescue RuntimeError => e
    check(e.message.include?('Invalid hotel URL'), "unexpected validation error: #{e.message}")
  end
end

# ---------------------------------------------------------------------------
# Challenge and missing-name pages exercise the real failure branches.
# ---------------------------------------------------------------------------
begin
  collect_fixture('/hotel/nl/fixture-challenge.html')
  raise 'challenge page was accepted'
rescue Lightpanda::Failure => e
  check(e.outcome == 'blocked', "expected blocked outcome, got #{e.outcome}")
end

begin
  collect_fixture('/hotel/nl/fixture-invalid.html')
  raise 'page without a hotel name was accepted'
rescue Lightpanda::Failure => e
  check(e.outcome == 'invalid', "expected invalid outcome, got #{e.outcome}")
end

# ---------------------------------------------------------------------------
# Run competitors-tick against the loopback fixture map and inspect SQLite.
# ---------------------------------------------------------------------------
Dir.mktmpdir do |dir|
  db_path = File.join(dir, 'competitors-fixture.sqlite3')
  ENV['INNTRACE_BROWSER_MODE'] = 'fixture'
  ENV['INNTRACE_BROWSER_FIXTURE_PORT'] = FIXTURE_PORT.to_s
  ENV['INNTRACE_BROWSER_PORT'] = BROWSER_PORT.to_s
  ENV['INNTRACE_COMPETITORS'] = File.join(FIXTURE_DIR, 'competitors_fixture.json')
  ENV['INNTRACE_COMPETITOR_DB'] = db_path

  CompetitorSurvey.run('competitors-tick', [], ROOT)

  db = Store.new(db_path, readonly: true, initialize_schema: false)
  attempts = db.sql('SELECT outcome,http_status FROM competitor_attempt ORDER BY id')
  check(attempts.size == 2, "expected 2 attempts, got #{attempts.size}")
  check(attempts.all? { |row| row['outcome'] == 'success' && row['http_status'] == 200 },
        "unexpected attempt outcomes: #{attempts.inspect}")

  history = db.sql(<<~SQL)
    SELECT property_id,name,address,rating,review_count,displayed_prices,facts
    FROM competitor_history ORDER BY property_id
  SQL
  check(history.size == 2, "expected 2 history rows, got #{history.size}")
  by_key = history.to_h { |row| [row['property_id'], row] }
  check(by_key['canal-hotel']['name'] == 'Fixture Canal Hotel', 'canal hotel name')
  check(by_key['garden-hotel']['name'] == 'Fixture Garden Hotel', 'garden hotel name')
  check((by_key['canal-hotel']['rating'] - 8.4).abs < 0.001, 'canal hotel rating')
  check((by_key['garden-hotel']['rating'] - 9.1).abs < 0.001, 'garden hotel rating')
  check(by_key['canal-hotel']['review_count'] == 312, 'canal hotel review count')
  check(by_key['garden-hotel']['review_count'] == 87, 'garden hotel review count')
  canal_prices = JSON.parse(by_key['canal-hotel']['displayed_prices'])
  garden_prices = JSON.parse(by_key['garden-hotel']['displayed_prices'])
  check(canal_prices.include?('€120') && canal_prices.include?('€108'), "canal prices: #{canal_prices.inspect}")
  check(garden_prices.include?('€205'), "garden prices: #{garden_prices.inspect}")
  canal_facts = JSON.parse(by_key['canal-hotel']['facts'])
  check(canal_facts['address'].include?('Amsterdam'), "canal address: #{canal_facts['address'].inspect}")
  check(canal_facts['checkin_display'] == '15:00', 'canal check-in display')
  check(canal_facts['amenities'].include?('Free WiFi'), 'canal amenities')

  cached = db.sql('SELECT property_id,markdown,stale FROM competitor_cached_pages ORDER BY property_id')
  check(cached.size == 2, "expected 2 cached pages, got #{cached.size}")
  check(cached.all? { |row| row['stale'] == 0 || row['stale'] == false }, 'cached pages are fresh')
  check(cached.any? { |row| row['markdown'].include?('Fixture Canal Hotel') }, 'canal markdown cached')
  check(cached.any? { |row| row['markdown'].include?('Fixture Garden Hotel') }, 'garden markdown cached')

  status = CompetitorSurvey.new(db_path, 'fixture').status
  check(status['control']['paused'].nil?, "collector should not be paused: #{status['control'].inspect}")
  check(status['targets'].size == 2, "expected 2 targets, got #{status['targets'].size}")
  check(status['recent_attempts'].all? { |row| row['outcome'] == 'success' }, 'recent attempts all successful')
end

puts 'Competitor fixture checks passed'

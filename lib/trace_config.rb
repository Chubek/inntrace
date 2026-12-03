require_relative 'trace_contract'

class TraceConfig
  WORKERS = 8

  # Configured currencies with an explicit ISO 4217 minor-unit scale.
  SCALES = %w[EUR USD GBP CHF CAD AUD NZD CNY HKD SGD INR SEK NOK DKK PLN CZK
              HUF RON MXN BRL AED SAR THB TWD TRY ZAR ILS PHP IDR MYR].to_h { |code| [code, 2] }
    .merge(%w[JPY KRW VND CLP ISK].to_h { |code| [code, 0] })
    .merge(%w[BHD JOD KWD OMR TND].to_h { |code| [code, 3] }).freeze

  # Providers that accept an explicit shopper language alongside the country.
  LOCALIZED = %w[google booking-search].freeze

  attr_reader :profiles, :providers, :properties

  def self.load(root)
    if ENV['INNTRACE_CONFIG']
      data = JSON.parse(File.read(ENV.fetch('INNTRACE_CONFIG')))
      if ENV['INNTRACE_CONTRACTS']
        external = JSON.parse(File.read(ENV.fetch('INNTRACE_CONTRACTS')))
        raise 'Survey configuration must be an object' unless data.is_a?(Hash)
        local = data.fetch('contracts', {})
        raise 'Contracts must be an object' unless external.is_a?(Hash) && local.is_a?(Hash)
        conflicts = local.keys & external.keys
        raise "Duplicate contract IDs: #{conflicts.join(', ')}" unless conflicts.empty?
        data['contracts'] = local.merge(external)
      end
      return new(data)
    end
    raise 'External contracts require a multi-provider survey configuration' if ENV['INNTRACE_CONTRACTS']
    provider = ENV.fetch('INNTRACE_PROVIDER', 'demo')
    file = ENV.fetch('INNTRACE_PROPERTIES',
      File.join(root, provider == 'demo' ? 'properties.example.json' : 'properties.json'))
    legacy_properties = JSON.parse(File.read(file))
    raise 'Legacy properties must be an object' unless legacy_properties.is_a?(Hash)
    policy = {'retention_authorized' => ENV['INNTRACE_RETENTION_AUTHORIZED'] == 'yes'}
    {'INNTRACE_SPACING' => 'spacing_seconds', 'INNTRACE_DAILY_REQUESTS' => 'daily_requests',
     'INNTRACE_MONTHLY_REQUESTS' => 'monthly_requests'}.each do |env, option|
      policy[option] = Integer(ENV[env]) if ENV.key?(env)
    end
    new('properties' => legacy_properties.transform_values { |id| {provider => id} },
        'profiles' => [{'market' => ENV.fetch('INNTRACE_MARKET', 'nl')}],
        'providers' => {provider => policy})
  rescue JSON::ParserError, EncodingError
    raise 'Invalid survey configuration JSON'
  end

  def initialize(data)
    raise 'Survey configuration must be an object' unless data.is_a?(Hash)
    provider_options = data['providers']
    raise 'Providers must be an object' unless provider_options.is_a?(Hash)
    effective = TraceContract.resolve(data.fetch('contracts', {}), provider_options, workers: WORKERS)
    @explicit_caps = effective.filter_map do |name, options|
      name if options.key?('daily_requests') && options.key?('monthly_requests')
    end
    @providers = effective.to_h do |name, options|
      [name, TraceContract.normalize(name, options, workers: WORKERS)]
    end
    raise 'Configure at least one provider' if providers.empty?
    profile_options = data.fetch('profiles', [{}])
    raise 'Profiles must be a list of objects' unless profile_options.is_a?(Array) && profile_options.all?(Hash)
    @profiles = profile_options.map do |options|
      market, language = market_context(options.fetch('market', 'nl'))
      currency = options.fetch('currency', 'EUR')
      raise 'Unsupported survey currency' unless SCALES.key?(currency)
      id = options.fetch('id', [market, currency, language].compact.join('/'))
      key!(id)
      sources = options.fetch('providers', providers.keys)
      raise 'Profile providers must be a nonempty list of configured providers' unless
        sources.is_a?(Array) && !sources.empty? && (sources - providers.keys).empty?
      if language && sources.any? { |name| !LOCALIZED.include?(name) }
        raise 'Market language requires a profile without other providers; use a separate profile for them'
      end
      near = number(options, 'near_refresh_hours', 24, 1..8760)
      far = number(options, 'refresh_hours', 168, near..8760)
      {
        'id' => id, 'market' => market, 'market_language' => language, 'currency' => currency, 'providers' => sources.uniq,
        'guests' => dimensions(options, 'guests', 8, 50), 'nights' => dimensions(options, 'nights', 7, 90),
        'near_days' => number(options, 'near_days', 14, 0..364),
        'near_refresh_hours' => near, 'refresh_hours' => far,
        'refresh_percent' => number(options, 'refresh_percent', 25, 1..99)
      }
    end
    raise 'Configure distinct survey profiles' if profiles.empty? || profiles.map { |p| p['id'] }.uniq.size != profiles.size
    @properties = data['properties']
    raise 'Properties must be an object' unless properties.is_a?(Hash)
    assigned = {}
    properties.each do |key, listings|
      key!(key)
      raise 'Supply provider listing IDs for each property' unless listings.is_a?(Hash) && !listings.empty?
      listings.each do |name, id|
        raise 'Listing provider is not configured' unless providers.key?(name)
        key!(id)
        raise 'Each provider listing must map to exactly one property' if assigned[[name, id]]
        assigned[[name, id]] = true
        if name.start_with?('booking') && (!id.match?(/\A[1-9]\d{0,18}\z/) || id.to_i > 2**63-1)
          raise 'Booking.com listing IDs must be positive decimal strings'
        end
      end
    end
  end

  def streams
    profiles.flat_map { |profile| profile['providers'].map { |name| [profile, name, providers.fetch(name)] } }
  end

  def validate_live!
    streams.map { |_, name, _| name }.uniq.each do |name|
      next if name == 'demo'
      if name != 'booking-sandbox'
        unless providers.fetch(name)['retention_authorized']
          raise "Confirm that your agreement authorizes competitive historical retention for #{name}"
        end
        unless @explicit_caps.include?(name)
          raise "Set authorized daily_requests and monthly_requests for #{name}"
        end
      end
      raise "Missing credentials for #{name}" unless Provider.new(name, 'nl').credentials?
    end
  end

  private

  def market_context(value)
    if value.is_a?(Hash)
      raise 'Unknown market field' unless (value.keys - %w[country language]).empty?
      country = value.fetch('country', 'nl')
      language = value['language']
      if value.key?('language') && !(language.is_a?(String) && language.valid_encoding? &&
                                   language.match?(/\A[a-z]{2}(-[a-z]{2})?\z/))
        raise 'Market language must be a lowercase code such as en or zh-cn'
      end
    else
      country = value
    end
    unless country.is_a?(String) && country.valid_encoding? && country.match?(/\A[a-z]{2}\z/)
      raise 'Market country must be a lowercase two-letter code'
    end
    [country, language]
  end

  def key!(value)
    raise 'IDs must be nonempty strings of at most 512 bytes' unless
      value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 512) &&
      !value.match?(/[[:cntrl:]]/)
  end

  def number(options, key, default, range)
    value = options.fetch(key, default)
    raise "#{key} must be an integer in #{range}" unless value.is_a?(Integer) && range.cover?(value)
    value
  end

  def dimensions(options, key, default, maximum)
    values = options.fetch(key, (1..default).to_a)
    unless values.is_a?(Array) && !values.empty? && values.all? { |n| n.is_a?(Integer) && n.between?(1, maximum) }
      raise "#{key} must be a nonempty integer list in 1..#{maximum}"
    end
    values.uniq.sort
  end
end

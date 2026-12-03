require_relative 'provider'

# A named contract supplies deployment policy for one built-in adapter. It
# cannot change adapter capabilities or the provider key used for quota.
class TraceContract
  def self.resolve(definitions, providers, workers:)
    raise 'Contracts must be an object' unless definitions.is_a?(Hash)
    raise 'Providers must be an object' unless providers.is_a?(Hash)
    contracts = definitions.to_h do |id, definition|
      unless id.is_a?(String) && id.valid_encoding? &&
             id.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/)
        raise 'Invalid contract ID'
      end
      unless definition.is_a?(Hash) && (definition.keys - %w[provider policy]).empty?
        raise "Contract #{id} must contain a provider and a policy object"
      end
      name, policy = definition.values_at('provider', 'policy')
      raise "Unknown provider for contract #{id}" unless Provider.supported.include?(name)
      raise "Contract #{id} policy must be an object" unless policy.is_a?(Hash)
      normalize(name, policy, workers: workers) # Validate unused definitions too.
      [id, [name, policy]]
    end
    providers.to_h do |name, options|
      raise 'Provider settings must be an object' unless options.is_a?(Hash)
      raise 'Unknown provider in configuration' unless Provider.supported.include?(name)
      next [name, options] unless options.key?('contract')

      id = options['contract']
      bound, policy = contracts.fetch(id) { raise "Unknown contract for #{name}" }
      raise "Contract #{id} is not for #{name}" unless name == bound
      local = options.reject { |key, _| key == 'contract' }
      overlap = policy.keys & local.keys
      raise "Provider #{name} cannot override contract #{id}: #{overlap.join(', ')}" unless overlap.empty?
      [name, policy.merge(local)]
    end
  end

  def self.normalize(name, options, workers:)
    demo = name == 'demo'
    # booking-search is a destination search: one `q` per provider policy, and
    # SerpApi accepts at most 30 adults and a search window of 100 results.
    search = name == 'booking-search'
    maximum = name == 'google' ? 1 : 50
    adults = search ? 30 : 50
    integers = {
      'batch_size' => [maximum, 1..maximum],
      'calendar_days' => [0, name == 'google' ? 0..365 : 0..0],
      'search_limit' => [search ? 25 : 0, search ? 1..100 : 0..0],
      'max_adults' => [adults, 1..adults],
      'max_nights' => [90, 1..90],
      'concurrency' => [demo ? workers : 1, 1..workers],
      'spacing_seconds' => [demo ? 0 : 5, 0..86_400],
      'daily_requests' => [1000, 1..10_000_000],
      'monthly_requests' => [31_000, 1..310_000_000],
      'request_seconds' => [demo ? 1 : 5, 1..90],
      'request_cost_micros' => [nil, 0..1_000_000_000]
    }
    booleans = %w[allow_cache retention_authorized]
    strings = search ? %w[destination] : []
    unless (options.keys - integers.keys - booleans - strings).empty?
      raise "Unknown provider policy field for #{name}"
    end
    if search
      destination = options['destination']
      unless destination.is_a?(String) && destination.valid_encoding? && destination.bytesize.between?(1, 512) &&
             !destination.match?(/[[:cntrl:]]/)
        raise 'booking-search requires a destination: a city, region, district, landmark or airport'
      end
    end
    numbers = integers.to_h do |key, (default, range)|
      value = options.fetch(key, default)
      if options.key?(key) && !(value.is_a?(Integer) && range.cover?(value))
        raise "#{key} must be an integer in #{range}"
      end
      [key, value]
    end
    numbers.merge(booleans.to_h do |key|
      value = options.fetch(key, false)
      raise "#{key} must be a boolean" unless value == true || value == false
      [key, value]
    end).merge(strings.to_h { |key| [key, options.fetch(key)] })
  end
end

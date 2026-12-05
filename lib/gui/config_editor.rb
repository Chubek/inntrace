# frozen_string_literal: true

# Atomic, permission-preserving configuration editing for the InnTRACE desktop
# GUI.  This file is pure Ruby and must never load Glimmer or LibUI.

require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'tempfile'
require 'fileutils'
require 'uri'
require 'time'

module InnTRACE
  module GUI
    class ConfigEditor
      class Error < StandardError; end
      class ValidationError < Error; end
      class PathError < Error; end

      SaveResult = Struct.new(:path, :backup, :warnings, keyword_init: true)

      KINDS = %i[survey properties competitors contracts toml].freeze

      DEFAULT_NAMES = {
        survey: 'trace.json',
        properties: 'properties.json',
        competitors: 'competitors.json',
        contracts: 'contracts.json',
        toml: 'InnTRACE.toml'
      }.freeze

      ENV_PATHS = {
        survey: 'INNTRACE_CONFIG',
        properties: 'INNTRACE_PROPERTIES',
        competitors: 'INNTRACE_COMPETITORS',
        contracts: 'INNTRACE_CONTRACTS',
        toml: 'INNTRACE_TOML'
      }.freeze

      # Mirrors lib/inntrace_config.py.  Used only for precedence warnings; this
      # editor never copies environment values into a file.
      TOML_ENV = {
        'paths' => {
          'survey' => 'INNTRACE_CONFIG',
          'properties' => 'INNTRACE_PROPERTIES',
          'contracts' => 'INNTRACE_CONTRACTS',
          'database' => 'INNTRACE_DB',
          'competitors' => 'INNTRACE_COMPETITORS',
          'competitor_database' => 'INNTRACE_COMPETITOR_DB',
          'competitor_demand' => 'INNTRACE_COMPETITOR_DEMAND'
        },
        'survey' => {
          'provider' => 'INNTRACE_PROVIDER',
          'market' => 'INNTRACE_MARKET',
          'retention_authorized' => 'INNTRACE_RETENTION_AUTHORIZED',
          'spacing_seconds' => 'INNTRACE_SPACING',
          'daily_requests' => 'INNTRACE_DAILY_REQUESTS',
          'monthly_requests' => 'INNTRACE_MONTHLY_REQUESTS'
        },
        'browser' => {
          'mode' => 'INNTRACE_BROWSER_MODE',
          'port' => 'INNTRACE_BROWSER_PORT',
          'daily_requests' => 'INNTRACE_BROWSER_DAILY_REQUESTS',
          'spacing_seconds' => 'INNTRACE_BROWSER_SPACING',
          'fixture_port' => 'INNTRACE_BROWSER_FIXTURE_PORT',
          'proxy' => 'INNTRACE_BROWSER_PROXY',
          'proxy_bearer_token' => 'INNTRACE_BROWSER_PROXY_BEARER_TOKEN'
        },
        'mcp' => {
          'report_provider' => 'INNTRACE_REPORT_PROVIDER',
          'report_profile' => 'INNTRACE_REPORT_PROFILE'
        },
        'agent' => {
          'provider' => 'INNTRACE_AGENT_PROVIDER',
          'auth' => 'INNTRACE_AGENT_AUTH',
          'model' => 'INNTRACE_AGENT_MODEL',
          'base_url' => 'INNTRACE_AGENT_BASE_URL',
          'url' => 'INNTRACE_AGENT_URL',
          'task' => 'INNTRACE_AGENT_TASK',
          'trace' => 'INNTRACE_AGENT_TRACE',
          'save' => 'INNTRACE_AGENT_SAVE',
          'api_key' => 'INNTRACE_AGENT_API_KEY'
        }
      }.freeze

      TOML_SETTING_KEYS = TOML_ENV.flat_map do |section, keys|
        keys.keys.map { |key| "#{section}.#{key}" }
      end.freeze

      # Credential-shaped keys are never displayed and never written with a new
      # value.  Existing values are preserved when unrelated settings change.
      SECRET_KEY = /(?:\A|_)(?:token|api[_-]?key|key|secret|password|passwd|auth|authorization|credential|credentials|private[_-]?key)(?:\z|_)/i

      attr_reader :root, :backup_dir, :env, :last_save_result

      def initialize(root:, env: ENV, paths: {}, backup_dir: nil, allow_outside_root: false,
                     runner: nil, toml_runner: nil, toml_reader: nil, ruby: RbConfig.ruby,
                     python: nil, cli: nil, max_bytes: 8 * 1024 * 1024,
                     allow_secret_write: false)
        @root = File.expand_path(root)
        @env = env
        @allow_outside_root = allow_outside_root
        @max_bytes = Integer(max_bytes)
        @ruby = ruby
        @python = python || @env['PYTHON'] || 'python3'
        @cli = cli || File.join(@root, 'inntrace.rb')
        @runner = runner
        @toml_runner = toml_runner
        @toml_reader = toml_reader
        @allow_secret_write = allow_secret_write
        @paths = {}
        @explicit_paths = {}

        paths.each do |kind, value|
          next if value.nil? || value.to_s.empty?
          kind = kind.to_sym
          @paths[kind] = File.expand_path(value, @root)
          @explicit_paths[kind] = @paths[kind]
        end
        ENV_PATHS.each do |kind, name|
          value = @env[name]
          next if value.nil? || value.to_s.empty?
          @explicit_paths[kind] = File.expand_path(value, @root)
        end
        @backup_dir = backup_dir.nil? ? default_backup_dir : File.expand_path(backup_dir, @root)
      end

      def path(kind)
        kind = kind.to_sym
        return @paths[kind] if @paths.key?(kind)
        value = @env[ENV_PATHS.fetch(kind)]
        return File.expand_path(value, @root) if value && !value.to_s.empty?
        File.expand_path(DEFAULT_NAMES.fetch(kind), @root)
      end

      def survey_path = path(:survey)
      def properties_path = path(:properties)
      def competitors_path = path(:competitors)
      def toml_path = path(:toml)
      def contracts_path = path(:contracts)

      def contracts_external?
        !@env['INNTRACE_CONTRACTS'].to_s.empty? || @paths.key?(:contracts)
      end

      def exists?(kind)
        File.file?(path(kind))
      end

      def empty_survey
        { 'properties' => {}, 'profiles' => [], 'providers' => {} }
      end

      # --- reading ---------------------------------------------------------

      def read_json(kind, default: nil)
        kind = kind.to_sym
        file = path(kind)
        return deep_dup(default) unless File.file?(file)
        data = parse_json(read_bounded(file), file)
        raise Error, "#{File.basename(file)} must contain a JSON object" unless data.is_a?(Hash)
        data
      end

      def read_survey
        data = read_json(:survey, default: empty_survey)
        data['properties'] ||= {}
        data['profiles'] ||= []
        data['providers'] ||= {}
        data
      end

      def read_legacy_properties
        read_json(:properties, default: {})
      end

      def read_competitors
        read_json(:competitors, default: {})
      end

      def read_contracts
        contracts_external? ? read_json(:contracts, default: {}) : read_survey.fetch('contracts', {})
      end

      def read_toml_text
        file = toml_path
        return '' unless File.file?(file)
        read_bounded(file).force_encoding(Encoding::UTF_8)
      end

      def toml_data
        text = read_toml_text
        return {} if text.strip.empty?
        if @toml_reader
          value = @toml_reader.call(text, path: toml_path)
          raise Error, 'TOML reader did not return an object' unless value.is_a?(Hash)
          return value
        end
        parse_toml_with_python(text)
      end

      # Masked copy for display.  Use read_* for mutation so existing credentials
      # are preserved rather than replaced by the mask.
      def display_data(kind)
        data = case kind.to_sym
               when :survey then read_survey
               when :properties then read_legacy_properties
               when :competitors then read_competitors
               when :contracts then read_contracts
               when :toml then toml_data
               else raise Error, "Unknown configuration kind: #{kind}"
               end
        mask_value(data)
      end
      alias masked_data display_data

      def masked_json_text(kind)
        JSON.pretty_generate(display_data(kind)) + "\n"
      end

      def masked_toml_text
        read_toml_text.lines.map do |line|
          match = line.match(/\A(\s*)([A-Za-z0-9_.-]+)(\s*=\s*)(.*?)(\r?\n)?\z/)
          next line unless match
          value = secret_key?(match[2]) ? '"***"' : mask_url_credentials(match[4])
          "#{match[1]}#{match[2]}#{match[3]}#{value}#{match[5] || "\n"}"
        end.join
      end

      # --- validation and atomic writes ------------------------------------

      def save_json(kind, data, validate: true)
        @last_save_result = nil
        kind = kind.to_sym
        raise Error, "#{kind} data must be an object" unless data.is_a?(Hash)
        data = deep_dup(data)
        previous = current_json(kind)
        reject_new_secrets!(data, previous)
        validate_json_data!(kind, data) if validate
        text = JSON.pretty_generate(data) + "\n"
        result = write_text(path(kind), text, default_mode: 0o600)
        result.warnings = precedence_warnings(kind)
        result
      end

      def save_toml_text(text, validate: true)
        @last_save_result = nil
        validate_toml_text!(text) if validate
        result = write_text(toml_path, text, default_mode: 0o600)
        result.warnings = precedence_warnings(:toml)
        result
      end

      def save_toml(section, key, value, validate: true)
        key = key.to_s
        if secret_key?(key) && !@allow_secret_write
          raise Error, 'Refusing to write a credential into TOML; use an environment variable or api_key_file'
        end
        text = set_toml_value(read_toml_text, section, key, value)
        result = save_toml_text(text, validate: validate)
        result.warnings = precedence_warnings(:toml, [[section.to_s, key]])
        result
      end

      def delete_toml(section, key, validate: true)
        @last_save_result = nil
        text = delete_toml_value(read_toml_text, section, key.to_s)
        validate_toml_text!(text) if validate
        result = write_text(toml_path, text, default_mode: 0o600)
        result.warnings = precedence_warnings(:toml, [[section.to_s, key.to_s]])
        result
      end

      def validate!(kind = :survey)
        kind = kind.to_sym
        if kind == :toml
          validate_toml_text!(read_toml_text)
        else
          validate_json_data!(kind, current_json(kind))
        end
        true
      end

      def validation_command(kind)
        case kind.to_sym
        when :survey, :properties, :contracts then 'validate'
        when :competitors then 'competitors-validate'
        else raise Error, "No validator for #{kind}"
        end
      end

      def validation_environment(kind, candidate_path)
        base = validation_env
        # inntrace.rb loads TOML before dispatching validation.  Isolate every
        # JSON candidate from an inherited TOML file so its paths cannot replace
        # the candidate selected here.
        base['INNTRACE_TOML'] = File::NULL
        case kind.to_sym
        when :survey
          base['INNTRACE_CONFIG'] = candidate_path
          base.delete('INNTRACE_PROPERTIES')
        when :properties
          base['INNTRACE_PROPERTIES'] = candidate_path
          base.delete('INNTRACE_CONFIG')
          base.delete('INNTRACE_CONTRACTS')
        when :contracts
          base['INNTRACE_CONFIG'] = candidate_path
          base.delete('INNTRACE_CONTRACTS')
          base.delete('INNTRACE_PROPERTIES')
        when :competitors
          base['INNTRACE_COMPETITORS'] = candidate_path
        else
          raise Error, "No validator for #{kind}"
        end
        base
      end

      # --- masking ---------------------------------------------------------

      def mask_value(value, key = nil)
        return '***' if key && secret_key?(key) && !value.nil?
        case value
        when Hash
          value.each_with_object({}) { |(k, v), out| out[k] = mask_value(v, k) }
        when Array
          value.map { |item| mask_value(item) }
        when String
          mask_url_credentials(value)
        else
          value
        end
      end

      def secret_key?(key)
        name = key.to_s
        return false if name.end_with?('_file')
        name.match?(SECRET_KEY)
      end

      def mask_url_credentials(value)
        value.gsub(%r{(://)[^/@\s]+@}, '\\1***@')
      end

      # --- precedence ------------------------------------------------------

      def precedence_warnings(kind = nil, operations = nil)
        warnings = []
        kind = kind&.to_sym
        if kind
          env_name = ENV_PATHS[kind]
          if env_name && !@env[env_name].to_s.empty?
            warnings << "Environment #{env_name} selects #{path(kind)}; edits update that file."
          end
        end
        case kind
        when :survey
          warnings << 'INNTRACE_CONTRACTS adds external contracts; duplicate IDs are rejected.' if
            !@env['INNTRACE_CONTRACTS'].to_s.empty?
          warnings << "INNTRACE_PROVIDER=#{@env['INNTRACE_PROVIDER']} overrides survey provider settings." if
            !@env['INNTRACE_PROVIDER'].to_s.empty?
        when :properties
          warnings << "INNTRACE_PROVIDER=#{@env['INNTRACE_PROVIDER']} selects the legacy provider." if
            !@env['INNTRACE_PROVIDER'].to_s.empty?
          warnings << 'INNTRACE_CONFIG is set, so the legacy properties file is not used by the CLI.' if
            !@env['INNTRACE_CONFIG'].to_s.empty?
        when :competitors
          warnings << "INNTRACE_BROWSER_MODE=#{@env['INNTRACE_BROWSER_MODE']} controls URL validation." if
            !@env['INNTRACE_BROWSER_MODE'].to_s.empty?
        when :toml
          operations ||= TOML_ENV.flat_map { |section, keys| keys.keys.map { |key| [section, key] } }
          operations.each do |section, key|
            env_name = TOML_ENV.dig(section.to_s, key.to_s)
            next unless env_name && !@env[env_name].to_s.empty?
            warnings << "Environment #{env_name} overrides [#{section}] #{key}; the file value is ignored."
          end
        end
        warnings.uniq
      end

      # --- TOML line editing ----------------------------------------------

      def set_toml_value(text, section, key, value)
        rendered = render_toml_value(value)
        newline = text.include?("\r\n") ? "\r\n" : "\n"
        lines = text.lines
        header = /\A\s*\[#{Regexp.escape(section.to_s)}\]\s*(?:#.*)?\z/
        start = lines.index { |line| line.match?(header) }
        unless start
          text = "#{text}#{newline}" unless text.empty? || text.end_with?("\n")
          return "#{text}[#{section}]#{newline}#{key} = #{rendered}#{newline}"
        end
        finish = ((start + 1)...lines.size).find { |i| lines[i].match?(/\A\s*\[/) } || lines.size
        key_re = /\A(\s*)#{Regexp.escape(key.to_s)}\s*=/
        index = ((start + 1)...finish).find { |i| lines[i].match?(key_re) }
        if index
          lines[index] = replace_toml_assignment(lines[index], rendered)
        else
          insert_at = finish
          insert_at -= 1 while insert_at > start + 1 && lines[insert_at - 1].strip.empty?
          indent = lines[(start + 1)...finish].filter_map { |line| line[/\A(\s*)\S/, 1] }.first || ''
          lines.insert(insert_at, "#{indent}#{key} = #{rendered}#{newline}")
        end
        lines.join
      end

      def delete_toml_value(text, section, key)
        newline = text.include?("\r\n") ? "\r\n" : "\n"
        lines = text.lines
        header = /\A\s*\[#{Regexp.escape(section.to_s)}\]\s*(?:#.*)?\z/
        start = lines.index { |line| line.match?(header) }
        return text unless start
        finish = ((start + 1)...lines.size).find { |i| lines[i].match?(/\A\s*\[/) } || lines.size
        key_re = /\A(\s*)#{Regexp.escape(key.to_s)}\s*=/
        index = ((start + 1)...finish).find { |i| lines[i].match?(key_re) }
        return text unless index
        indent = lines[index][/\A(\s*)/, 1]
        lines[index] = "#{indent}# #{lines[index].lstrip.sub(/\r?\n\z/, '')}#{newline}"
        lines.join
      end

      def render_toml_value(value)
        case value
        when String then JSON.generate(value)
        when Symbol then JSON.generate(value.to_s)
        when Integer, Float then value.to_s
        when true then 'true'
        when false then 'false'
        when Array then "[#{value.map { |item| render_toml_value(item) }.join(', ')}]"
        when nil then raise Error, 'TOML has no null value'
        else raise Error, "Unsupported TOML value type: #{value.class}"
        end
      end

      def replace_toml_assignment(line, rendered)
        newline = line.end_with?("\r\n") ? "\r\n" : (line.end_with?("\n") ? "\n" : '')
        body = line.sub(/\r?\n\z/, '')
        equals = body.index('=')
        return line unless equals
        prefix = body[0..equals]
        rest = body[(equals + 1)..]
        comment_at = toml_comment_index(rest)
        value_part = comment_at ? rest[0...comment_at] : rest
        comment = comment_at ? rest[comment_at..] : ''
        trailing = value_part[/\s*\z/]
        separator = prefix.end_with?(' ') ? '' : ' '
        "#{prefix}#{separator}#{rendered}#{trailing}#{comment}#{newline}"
      end

      def toml_comment_index(text)
        quote = nil
        escaped = false
        text.each_char.with_index do |char, index|
          if quote
            if escaped
              escaped = false
            elsif char == '\\'
              escaped = true
            elsif char == quote
              quote = nil
            end
          elsif char == '"' || char == "'"
            quote = char
          elsif char == '#'
            return index
          end
        end
        nil
      end

      # --- survey CRUD -----------------------------------------------------

      def survey_properties
        deep_dup(read_survey.fetch('properties', {}))
      end

      def property_keys
        survey_properties.keys.sort
      end

      def property_mappings(key)
        deep_dup(survey_properties.fetch(key.to_s, {}))
      end

      def property_mapping_rows
        survey_properties.flat_map do |property, listings|
          listings.map { |provider, listing| { property: property, provider: provider, listing: listing } }
        end
      end

      def add_property(key, listings)
        key = key.to_s
        listings = stringify_keys(listings)
        raise Error, 'Property key is required' if key.empty?
        raise Error, "Property #{key} already exists" if survey_properties.key?(key)
        raise Error, 'At least one provider listing is required' if listings.empty?
        mutate_survey { |data| data['properties'][key] = listings }
      end

      def rename_property(old_key, new_key)
        old_key = old_key.to_s
        new_key = new_key.to_s
        raise Error, 'New property key is required' if new_key.empty?
        raise Error, "New property key #{new_key} already exists" if survey_properties.key?(new_key)
        mutate_survey do |data|
          raise Error, "Property #{old_key} does not exist" unless data['properties'].key?(old_key)
          data['properties'][new_key] = data['properties'].delete(old_key)
        end
      end

      def set_property_mapping(property, provider, listing)
        property = property.to_s
        provider = provider.to_s
        listing = listing.to_s
        raise Error, 'Provider is required' if provider.empty?
        raise Error, 'Listing ID is required' if listing.empty?
        mutate_survey do |data|
          mappings = data['properties'][property]
          raise Error, "Property #{property} does not exist" unless mappings
          mappings[provider] = listing
        end
      end

      def remove_property_mapping(property, provider)
        property = property.to_s
        provider = provider.to_s
        mutate_survey do |data|
          mappings = data['properties'][property]
          raise Error, "Property #{property} does not exist" unless mappings
          raise Error, "Mapping for #{provider} does not exist" unless mappings.key?(provider)
          if mappings.size <= 1
            raise Error, 'Add another provider mapping before removing the last one, or remove the property'
          end
          mappings.delete(provider)
        end
      end

      def remove_property(key)
        key = key.to_s
        mutate_survey do |data|
          raise Error, "Property #{key} does not exist" unless data['properties'].key?(key)
          data['properties'].delete(key)
        end
      end

      def profiles
        deep_dup(read_survey.fetch('profiles', []))
      end

      def add_profile(profile)
        profile = stringify_keys(profile)
        raise Error, 'Profile must be an object' unless profile.is_a?(Hash)
        id = profile['id']
        raise Error, "Profile #{id} already exists" if id && profiles.any? { |item| item['id'] == id }
        mutate_survey { |data| data['profiles'] << profile }
      end

      def update_profile(id, changes, new_id: nil)
        id = id.to_s
        changes = stringify_keys(changes)
        mutate_survey do |data|
          index = data['profiles'].index { |item| item['id'].to_s == id }
          raise Error, "Profile #{id} does not exist" unless index
          merged = deep_merge(data['profiles'][index], changes)
          merged['id'] = new_id.to_s if new_id
          data['profiles'][index] = merged
        end
      end

      def remove_profile(id)
        id = id.to_s
        mutate_survey do |data|
          before = data['profiles'].size
          data['profiles'].reject! { |item| item['id'].to_s == id }
          raise Error, "Profile #{id} does not exist" if data['profiles'].size == before
        end
      end

      def contracts
        deep_dup(read_contracts)
      end

      def add_contract(id, contract)
        id = id.to_s
        contract = stringify_keys(contract)
        raise Error, 'Contract ID is required' if id.empty?
        raise Error, "Contract #{id} already exists" if contracts.key?(id)
        mutate_contracts { |data| data[id] = contract }
      end

      def update_contract(id, changes, new_id: nil)
        id = id.to_s
        changes = stringify_keys(changes)
        mutate_contracts do |data|
          raise Error, "Contract #{id} does not exist" unless data.key?(id)
          merged = deep_merge(data[id], changes)
          data.delete(id) if new_id
          data[(new_id || id).to_s] = merged
        end
      end

      def remove_contract(id)
        id = id.to_s
        mutate_contracts do |data|
          raise Error, "Contract #{id} does not exist" unless data.key?(id)
          data.delete(id)
        end
      end

      # --- legacy properties and competitors ------------------------------

      def legacy_properties
        deep_dup(read_legacy_properties)
      end

      def add_legacy_property(key, listing)
        key = key.to_s
        raise Error, 'Property key is required' if key.empty?
        raise Error, "Property #{key} already exists" if legacy_properties.key?(key)
        mutate_json(:properties) { |data| data[key] = listing.to_s }
      end

      def update_legacy_property(key, listing, new_key: nil)
        key = key.to_s
        mutate_json(:properties) do |data|
          raise Error, "Property #{key} does not exist" unless data.key?(key)
          value = listing.nil? ? data[key] : listing.to_s
          data.delete(key) if new_key
          data[(new_key || key).to_s] = value
        end
      end

      def remove_legacy_property(key)
        key = key.to_s
        mutate_json(:properties) do |data|
          raise Error, "Property #{key} does not exist" unless data.key?(key)
          data.delete(key)
        end
      end

      def competitor_targets
        deep_dup(read_competitors)
      end

      def add_competitor_target(key, urls)
        key = key.to_s
        value = normalize_target_urls(urls)
        raise Error, 'Competitor key is required' if key.empty?
        raise Error, "Competitor #{key} already exists" if competitor_targets.key?(key)
        mutate_json(:competitors) { |data| data[key] = value }
      end

      def update_competitor_target(key, urls)
        key = key.to_s
        value = normalize_target_urls(urls)
        mutate_json(:competitors) do |data|
          raise Error, "Competitor #{key} does not exist" unless data.key?(key)
          data[key] = value
        end
      end

      def remove_competitor_target(key)
        key = key.to_s
        mutate_json(:competitors) do |data|
          raise Error, "Competitor #{key} does not exist" unless data.key?(key)
          data.delete(key)
        end
      end

      # --- seed helpers (explicit user action) ----------------------------

      def seed_survey!
        source = File.join(@root, 'trace.example.json')
        raise Error, 'trace.example.json is missing' unless File.file?(source)
        save_json(:survey, parse_json(read_bounded(source), source))
      end

      def seed_legacy_properties!
        source = File.join(@root, 'properties.example.json')
        raise Error, 'properties.example.json is missing' unless File.file?(source)
        save_json(:properties, parse_json(read_bounded(source), source))
      end

      def seed_competitors!
        source = File.join(@root, 'competitors.example.json')
        raise Error, 'competitors.example.json is missing' unless File.file?(source)
        save_json(:competitors, parse_json(read_bounded(source), source))
      end

      private

      def mutate_survey
        data = read_survey
        yield data
        save_json(:survey, data)
      end

      def mutate_contracts
        if contracts_external?
          data = read_json(:contracts, default: {})
          yield data
          save_json(:contracts, data)
        else
          mutate_survey { |data| data['contracts'] ||= {}; yield data['contracts'] }
        end
      end

      def mutate_json(kind)
        data = read_json(kind, default: {})
        yield data
        save_json(kind, data)
      end

      def current_json(kind)
        case kind.to_sym
        when :survey then read_survey
        when :properties then read_legacy_properties
        when :competitors then read_competitors
        when :contracts then read_contracts
        else {}
        end
      end

      def normalize_target_urls(urls)
        list = Array(urls).map { |url| url.to_s.strip }.reject(&:empty?)
        raise Error, 'At least one competitor URL is required' if list.empty?
        list.size == 1 ? list.first : list
      end

      def stringify_keys(value)
        return value unless value.is_a?(Hash)
        value.each_with_object({}) { |(key, item), out| out[key.to_s] = item }
      end

      def deep_merge(base, changes)
        return deep_dup(changes) unless base.is_a?(Hash) && changes.is_a?(Hash)
        merged = deep_dup(base)
        changes.each do |key, value|
          merged[key] = merged.key?(key) ? deep_merge(merged[key], value) : deep_dup(value)
        end
        merged
      end

      def deep_dup(value)
        case value
        when Hash then value.each_with_object({}) { |(key, item), out| out[key] = deep_dup(item) }
        when Array then value.map { |item| deep_dup(item) }
        when String then value.dup
        else value
        end
      end

      def reject_new_secrets!(data, previous, path = [])
        return unless data.is_a?(Hash)
        data.each do |key, value|
          if secret_key?(key)
            old = previous.is_a?(Hash) ? previous[key] : nil
            unless @allow_secret_write || secret_value_equal?(value, old)
              location = (path + [key]).join('.')
              raise Error, "Refusing to write a new credential at #{location}; use an environment variable or key file"
            end
          elsif value.is_a?(Hash)
            reject_new_secrets!(value, previous.is_a?(Hash) ? previous[key] : nil, path + [key])
          end
        end
      end

      def secret_value_equal?(value, old)
        value == old || (value.nil? && old.nil?) || (value.to_s.empty? && old.to_s.empty?)
      end

      # --- filesystem ------------------------------------------------------

      def read_bounded(file)
        stat = File.stat(file)
        raise Error, "#{file} is not a regular file" unless stat.file?
        raise Error, "#{File.basename(file)} exceeds #{@max_bytes} bytes" if stat.size > @max_bytes
        File.binread(file)
      rescue SystemCallError => e
        raise Error, "Cannot read #{file}: #{e.message}"
      end

      def parse_json(text, file)
        JSON.parse(text)
      rescue JSON::ParserError, EncodingError => e
        raise Error, "Invalid JSON in #{File.basename(file)}: #{e.message.lines.first.to_s.strip}"
      end

      def write_text(file, text, default_mode: 0o600)
        guard_path!(file)
        previous = File.binread(file) if File.file?(file)
        mode = if File.file?(file)
                 File.stat(file).mode & 0o777
               else
                 default_mode
               end
        backup = previous ? create_backup(file, previous, mode) : nil
        atomic_write(file, text, mode)
        @last_save_result = SaveResult.new(path: file, backup: backup, warnings: [])
      end

      def create_backup(file, bytes, mode)
        FileUtils.mkdir_p(@backup_dir, mode: 0o700)
        stamp = Time.now.utc.strftime('%Y%m%dT%H%M%S.%6N')
        name = "#{File.basename(file)}.#{stamp}.#{Process.pid}.#{rand(1_000_000)}.bak"
        target = File.join(@backup_dir, name)
        atomic_write(target, bytes, mode & 0o777)
        target
      rescue SystemCallError => e
        raise Error, "Cannot create configuration backup in #{@backup_dir}: #{e.message}"
      end

      def atomic_write(file, bytes, mode)
        guard_path!(file)
        dir = File.dirname(file)
        FileUtils.mkdir_p(dir, mode: 0o700)
        temp = Tempfile.new([".#{File.basename(file)}.", '.tmp'], dir, binmode: true)
        begin
          temp.write(bytes)
          temp.flush
          temp.fsync
          temp.close
          File.chmod(mode, temp.path)
          File.rename(temp.path, file)
          fsync_directory(dir)
        ensure
          temp.close! rescue nil
        end
      rescue SystemCallError => e
        raise Error, "Cannot write #{file}: #{e.message}"
      end

      def fsync_directory(dir)
        File.open(dir, File::RDONLY) { |handle| handle.fsync }
      rescue SystemCallError, IOError
        nil
      end

      def guard_path!(file)
        file = File.expand_path(file)
        unless within_root?(file) || inside_backup_dir?(file) ||
               @allow_outside_root || @explicit_paths.value?(file)
          raise PathError, "Refusing to write outside #{@root}: #{file}"
        end
        raise PathError, "Refusing to follow symlink: #{file}" if File.symlink?(file)
        if File.exist?(file)
          stat = File.lstat(file)
          raise PathError, "Refusing to replace multiply-linked file: #{file}" if stat.file? && stat.nlink > 1
        end
        parent = File.dirname(file)
        if File.exist?(parent) && File.symlink?(parent)
          raise PathError, "Refusing to write through symlinked directory: #{parent}"
        end
        file
      end

      def within_root?(file)
        root = File.realpath(@root)
        path = File.expand_path(file)
        path == root || path.start_with?("#{root}#{File::SEPARATOR}")
      rescue SystemCallError
        path = File.expand_path(file)
        path == @root || path.start_with?("#{@root}#{File::SEPARATOR}")
      end

      def inside_backup_dir?(file)
        base = File.expand_path(@backup_dir)
        path = File.expand_path(file)
        path == base || path.start_with?("#{base}#{File::SEPARATOR}")
      end

      def default_backup_dir
        base = @env['XDG_STATE_HOME']
        base = File.join(Dir.home, '.local', 'state') if base.nil? || base.to_s.empty?
        File.expand_path(File.join(base, 'inntrace', 'backups'))
      rescue ArgumentError
        File.expand_path(File.join(Dir.tmpdir, 'inntrace-backups'))
      end

      # --- validators ------------------------------------------------------

      def validate_json_data!(kind, data)
        kind = kind.to_sym
        payload = kind == :contracts ? merged_contracts_payload(data) : data
        Tempfile.create(["inntrace-candidate-#{kind}", '.json']) do |file|
          file.binmode
          file.write(JSON.generate(payload))
          file.flush
          file.fsync
          command = validation_command(kind)
          env = validation_environment(kind, file.path)
          stdout, stderr, status = run_json_validator(command, [], env)
          next if success_status?(status)
          detail = [stderr, stdout].map(&:to_s).map(&:strip).reject(&:empty?).join(' ')[0, 2000]
          detail = 'validator rejected the file' if detail.empty?
          raise ValidationError, "#{command} failed: #{detail}"
        end
        nil
      rescue SystemCallError => e
        raise Error, "Cannot run the configuration validator: #{e.message}"
      end

      def merged_contracts_payload(data)
        survey = read_survey
        survey['contracts'] = data
        survey
      end

      def validation_env
        @env.respond_to?(:to_h) ? @env.to_h.dup : @env.dup
      end

      def run_json_validator(command, args, env)
        return @runner.call(command, args, env) if @runner
        raise Error, "CLI is missing: #{@cli}" unless File.file?(@cli)
        Open3.capture3(env, @ruby, @cli, command, *args, chdir: @root)
      end

      def success_status?(status)
        return status if status == true || status == false
        status.respond_to?(:success?) ? status.success? : !!status
      end

      def validate_toml_text!(text)
        Tempfile.create(['inntrace-candidate', '.toml']) do |file|
          file.binmode
          file.write(text)
          file.flush
          file.fsync
          stdout, stderr, status = if @toml_runner
                                     @toml_runner.call(file.path)
                                   else
                                     validate_toml_with_python(file.path)
                                   end
          next if success_status?(status)
          detail = [stderr, stdout].map(&:to_s).map(&:strip).reject(&:empty?).join(' ')[0, 2000]
          detail = 'TOML validator rejected the file' if detail.empty?
          raise ValidationError, "Invalid TOML: #{detail}"
        end
        nil
      rescue SystemCallError => e
        raise Error, "Cannot validate TOML: #{e.message}"
      end

      def validate_toml_with_python(file)
        script = File.join(@root, 'lib', 'inntrace_config.py')
        raise Error, "TOML validator is missing: #{script}" unless File.file?(script)
        Open3.capture3(@python, script, file, chdir: @root)
      end

      def parse_toml_with_python(text)
        Tempfile.create(['inntrace-read', '.toml']) do |file|
          file.binmode
          file.write(text)
          file.flush
          script = 'import json,sys,tomllib; f=open(sys.argv[1],"rb"); print(json.dumps(tomllib.load(f)))'
          stdout, stderr, status = Open3.capture3(@python, '-c', script, file.path)
          return JSON.parse(stdout) if success_status?(status)
          raise Error, "Cannot read TOML: #{stderr.strip}"
        end
      rescue Errno::ENOENT
        parse_toml_minimal(text)
      rescue JSON::ParserError => e
        raise Error, "Cannot read TOML: #{e.message}"
      end

      def parse_toml_minimal(text)
        data = {}
        table = data
        text.each_line do |line|
          line = line.sub(/#.*\z/, '').strip
          next if line.empty?
          if (match = line.match(/\A\[([^\]]+)\]\z/))
            table = (data[match[1].strip] ||= {})
          elsif (match = line.match(/\A([A-Za-z0-9_.-]+)\s*=\s*(.+)\z/))
            table[match[1]] = parse_toml_scalar(match[2].strip)
          end
        end
        data
      end

      def parse_toml_scalar(value)
        case value
        when /\A"(.*)"\z/ then JSON.parse(value)
        when /\A'(.*)'\z/ then Regexp.last_match(1)
        when 'true' then true
        when 'false' then false
        when /\A-?\d+\z/ then value.to_i
        when /\A-?\d+\.\d+\z/ then value.to_f
        when /\A\[.*\]\z/ then JSON.parse(value)
        else value
        end
      rescue JSON::ParserError
        value
      end
    end
  end
end



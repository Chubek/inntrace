# frozen_string_literal: true

require_relative 'config_editor'

module InnTRACE
  module GUI
    # Structured editors for survey properties, provider mappings, profiles and
    # competitor targets.  Loaded only after Glimmer is available.
    class PropertiesView
      include Glimmer

      def initialize(app, editor: nil)
        @app = app
        @fixed_editor = !editor.nil?
        @editor = editor || build_editor
        @refreshing = false
      end

      attr_reader :editor

      def render
        vertical_box {
          label {
            text 'Canonical properties, provider-to-listing mappings, survey profiles, and competitor targets.'
            stretchy false
          }
          @status_label = label {
            text ''
            stretchy false
          }
          tab {
            stretchy false
            tab_item('Properties') { render_properties_tab }
            tab_item('Provider mappings') { render_mappings_tab }
            tab_item('Profiles') { render_profiles_tab }
            tab_item('Competitors') { render_competitors_tab }
            tab_item('Legacy properties') { render_legacy_tab }
          }
        }
        refresh!
        nil
      end

      def refresh!
        return if @refreshing
        @refreshing = true
        begin
          reconfigure!
          @property_path_label.text = "Survey file: #{@editor.survey_path}" if @property_path_label
          @legacy_path_label.text = "Legacy file: #{@editor.properties_path}" if @legacy_path_label
          @competitor_path_label.text = "Competitors file: #{@editor.competitors_path}" if @competitor_path_label
          update_combo(@property_combo, property_keys)
          update_combo(@mapping_property_combo, property_keys)
          update_combo(@profile_combo, profile_ids)
          update_combo(@competitor_combo, competitor_keys)
          update_combo(@legacy_combo, legacy_keys)
          load_property(@property_combo.selected_item) if @property_combo
          load_mapping(@mapping_property_combo.selected_item) if @mapping_property_combo
          load_profile(@profile_combo.selected_item) if @profile_combo
          load_competitor(@competitor_combo.selected_item) if @competitor_combo
          load_legacy(@legacy_combo.selected_item) if @legacy_combo
          refresh_database_hint
        rescue ConfigEditor::Error => error
          fail_with("Cannot load configuration: #{error.message}")
        ensure
          @refreshing = false
        end
      end

      def stop; end

      private

      def render_properties_tab
        vertical_box {
          @property_path_label = label {
            text ''
            stretchy false
          }
          horizontal_box {
            stretchy false
            @property_combo = combobox {
              items property_keys
              on_selected { |combo| load_property(combo.selected_item) unless @refreshing }
            }
            button('Reload') { on_clicked { refresh! } }
          }
          form {
            stretchy false
            @property_key_entry = entry { label 'Property key' }
            @property_provider_entry = entry { label 'Provider' }
            @property_listing_entry = entry { label 'Listing ID' }
          }
          horizontal_box {
            stretchy false
            button('Create') { on_clicked { create_property } }
            button('Rename selected') { on_clicked { rename_selected_property } }
            button('Set mapping') { on_clicked { set_selected_mapping } }
            button('Remove mapping') { on_clicked { remove_selected_mapping } }
            button('Remove property') { on_clicked { remove_selected_property } }
          }
          @property_summary_label = label {
            text ''
            stretchy false
          }
          @database_property_label = label {
            text ''
            stretchy false
          }
        }
      end

      def render_mappings_tab
        vertical_box {
          horizontal_box {
            stretchy false
            @mapping_property_combo = combobox {
              items property_keys
              on_selected { |combo| load_mapping(combo.selected_item) unless @refreshing }
            }
          }
          @mapping_summary_label = label {
            text ''
            stretchy false
          }
          form {
            stretchy false
            @mapping_provider_entry = entry { label 'Provider' }
            @mapping_listing_entry = entry { label 'Listing ID' }
          }
          horizontal_box {
            stretchy false
            button('Set mapping') { on_clicked { set_mapping_from_tab } }
            button('Remove mapping') { on_clicked { remove_mapping_from_tab } }
          }
        }
      end

      def render_profiles_tab
        vertical_box {
          horizontal_box {
            stretchy false
            @profile_combo = combobox {
              items profile_ids
              on_selected { |combo| load_profile(combo.selected_item) unless @refreshing }
            }
            button('Reload') { on_clicked { refresh! } }
          }
          form {
            stretchy false
            @profile_id_entry = entry { label 'Profile ID' }
            @profile_market_entry = entry { label 'Market (optional)' }
            @profile_currency_entry = entry { label 'Currency' }
            @profile_providers_entry = entry { label 'Providers (comma separated)' }
            @profile_guests_entry = entry { label 'Guests (comma separated)' }
            @profile_nights_entry = entry { label 'Nights (comma separated)' }
            @profile_near_days_entry = entry { label 'Near days' }
            @profile_near_refresh_entry = entry { label 'Near refresh hours' }
            @profile_refresh_entry = entry { label 'Refresh hours' }
            @profile_percent_entry = entry { label 'Refresh percent' }
          }
          horizontal_box {
            stretchy false
            button('Create') { on_clicked { create_profile } }
            button('Update selected') { on_clicked { update_selected_profile } }
            button('Remove selected') { on_clicked { remove_selected_profile } }
          }
        }
      end

      def render_competitors_tab
        vertical_box {
          @competitor_path_label = label {
            text ''
            stretchy false
          }
          horizontal_box {
            stretchy false
            @competitor_combo = combobox {
              items competitor_keys
              on_selected { |combo| load_competitor(combo.selected_item) unless @refreshing }
            }
            button('Reload') { on_clicked { refresh! } }
          }
          form {
            stretchy false
            @competitor_key_entry = entry { label 'Competitor key' }
          }
          label {
            text 'One URL per line. Stay URLs for the same hotel must share the hotel path.'
            stretchy false
          }
          @competitor_urls_entry = multiline_entry { text '' }
          horizontal_box {
            stretchy false
            button('Create') { on_clicked { create_competitor } }
            button('Update selected') { on_clicked { update_selected_competitor } }
            button('Remove selected') { on_clicked { remove_selected_competitor } }
          }
          @competitor_summary_label = label {
            text ''
            stretchy false
          }
        }
      end

      def render_legacy_tab
        vertical_box {
          label {
            text 'Legacy single-provider listing map (properties.json). Survey properties take precedence when INNTRACE_CONFIG is set; for the demo provider, set INNTRACE_PROPERTIES to use properties.json.'
            stretchy false
          }
          @legacy_path_label = label {
            text ''
            stretchy false
          }
          horizontal_box {
            stretchy false
            @legacy_combo = combobox {
              items legacy_keys
              on_selected { |combo| load_legacy(combo.selected_item) unless @refreshing }
            }
            button('Reload') { on_clicked { refresh! } }
          }
          form {
            stretchy false
            @legacy_key_entry = entry { label 'Property key' }
            @legacy_listing_entry = entry { label 'Listing ID' }
          }
          horizontal_box {
            stretchy false
            button('Create') { on_clicked { create_legacy } }
            button('Rename selected') { on_clicked { rename_legacy } }
            button('Update selected') { on_clicked { update_legacy } }
            button('Remove selected') { on_clicked { remove_legacy } }
          }
        }
      end

      # --- data access -----------------------------------------------------

      def reconfigure!
        return if @fixed_editor
        candidate = build_editor
        changed = @editor.nil? ||
                  @editor.survey_path != candidate.survey_path ||
                  @editor.properties_path != candidate.properties_path ||
                  @editor.competitors_path != candidate.competitors_path ||
                  @editor.backup_dir != candidate.backup_dir
        @editor = candidate if changed
      end

      def build_editor
        root = @app.respond_to?(:root) ? @app.root : Dir.pwd
        paths = {}
        state = @app.respond_to?(:state) ? @app.state : nil
        if state.respond_to?(:config_path) && state.config_path && !state.config_path.to_s.empty?
          paths[:survey] = state.config_path
        end
        backup = if state.respond_to?(:paths) && state.paths.respond_to?(:backup_dir)
                   state.paths.backup_dir
                 end
        ConfigEditor.new(root: root, env: ENV, paths: paths, backup_dir: backup)
      end

      def property_keys
        @editor.survey_properties.keys.sort
      end

      def profile_ids
        @editor.profiles.filter_map { |profile| profile['id']&.to_s }.reject(&:empty?)
      end

      def competitor_keys
        @editor.competitor_targets.keys.sort
      end

      def legacy_keys
        @editor.legacy_properties.keys.sort
      end

      def update_combo(combo, values)
        return unless combo
        current = combo.selected_item
        combo.items = values
        combo.selected = current if current && values.include?(current)
      rescue StandardError
        nil
      end

      def refresh_database_hint
        return unless @database_property_label
        keys = begin
          backend = @app.respond_to?(:backend) ? @app.backend : nil
          backend.respond_to?(:property_keys) ? Array(backend.property_keys) : []
        rescue StandardError
          []
        end
        missing = keys.map(&:to_s) - property_keys
        @database_property_label.text = if keys.empty?
                                          'Database: no property keys reported (a database is not required).'
                                        elsif missing.empty?
                                          'Database property keys are all present in the survey configuration.'
                                        else
                                          "Database keys not in survey configuration: #{missing.join(', ')}"
                                        end
      rescue StandardError
        nil
      end

      # --- property handlers ----------------------------------------------

      def load_property(key)
        return clear_property_fields if key.nil?
        mappings = @editor.property_mappings(key)
        first_provider, first_listing = mappings.first
        @property_key_entry.text = key
        @property_provider_entry.text = first_provider.to_s
        @property_listing_entry.text = first_listing.to_s
        @property_summary_label.text = mapping_text(key, mappings)
      rescue ConfigEditor::Error => error
        fail_with(error.message)
      end

      def clear_property_fields
        @property_key_entry.text = ''
        @property_provider_entry.text = ''
        @property_listing_entry.text = ''
        @property_summary_label.text = ''
      end

      def mapping_text(key, mappings)
        return "#{key}: no mappings" if mappings.empty?
        "#{key}: #{mappings.map { |provider, listing| "#{provider}=#{listing}" }.join(', ')}"
      end

      def create_property
        key = @property_key_entry.text.to_s.strip
        provider = @property_provider_entry.text.to_s.strip
        listing = @property_listing_entry.text.to_s.strip
        return status('Enter a property key, provider, and listing ID.') if [key, provider, listing].any?(&:empty?)
        perform('Create property') do
          @editor.add_property(key, { provider => listing })
          refresh!
          load_property(key)
        end
      end

      def rename_selected_property
        old = @property_combo.selected_item
        return status('Select a property to rename.') unless old
        new_key = @property_key_entry.text.to_s.strip
        return status('Enter the new property key.') if new_key.empty?
        perform('Rename property') do
          @editor.rename_property(old, new_key)
          refresh!
          load_property(new_key)
        end
      end

      def set_selected_mapping
        key = @property_combo.selected_item
        return status('Select a property first.') unless key
        provider = @property_provider_entry.text.to_s.strip
        listing = @property_listing_entry.text.to_s.strip
        return status('Enter a provider and listing ID.') if provider.empty? || listing.empty?
        perform('Set provider mapping') do
          @editor.set_property_mapping(key, provider, listing)
          refresh!
          load_property(key)
        end
      end

      def remove_selected_mapping
        key = @property_combo.selected_item
        return status('Select a property first.') unless key
        provider = @property_provider_entry.text.to_s.strip
        return status('Enter the provider mapping to remove.') if provider.empty?
        perform('Remove provider mapping') do
          @editor.remove_property_mapping(key, provider)
          refresh!
          load_property(key)
        end
      end

      def remove_selected_property
        key = @property_combo.selected_item
        return status('Select a property first.') unless key
        perform('Remove property', destructive: true) do
          @editor.remove_property(key)
          refresh!
        end
      end

      def load_mapping(key)
        if key.nil?
          @mapping_summary_label.text = ''
          @mapping_provider_entry.text = ''
          @mapping_listing_entry.text = ''
          return
        end
        mappings = @editor.property_mappings(key)
        @mapping_summary_label.text = mapping_text(key, mappings)
        first = mappings.first
        @mapping_provider_entry.text = first ? first[0].to_s : ''
        @mapping_listing_entry.text = first ? first[1].to_s : ''
      rescue ConfigEditor::Error => error
        fail_with(error.message)
      end

      def set_mapping_from_tab
        key = @mapping_property_combo.selected_item
        return status('Select a property first.') unless key
        provider = @mapping_provider_entry.text.to_s.strip
        listing = @mapping_listing_entry.text.to_s.strip
        return status('Enter a provider and listing ID.') if provider.empty? || listing.empty?
        perform('Set provider mapping') do
          @editor.set_property_mapping(key, provider, listing)
          refresh!
          load_mapping(key)
        end
      end

      def remove_mapping_from_tab
        key = @mapping_property_combo.selected_item
        return status('Select a property first.') unless key
        provider = @mapping_provider_entry.text.to_s.strip
        return status('Enter the provider mapping to remove.') if provider.empty?
        perform('Remove provider mapping') do
          @editor.remove_property_mapping(key, provider)
          refresh!
          load_mapping(key)
        end
      end

      # --- profile handlers ------------------------------------------------

      def load_profile(id)
        profile = @editor.profiles.find { |item| item['id'].to_s == id.to_s }
        return clear_profile_fields unless profile
        @profile_id_entry.text = profile['id'].to_s
        @profile_market_entry.text = profile_market_text(profile['market'])
        @profile_currency_entry.text = profile['currency'].to_s
        @profile_providers_entry.text = Array(profile['providers']).join(', ')
        @profile_guests_entry.text = Array(profile['guests']).join(', ')
        @profile_nights_entry.text = Array(profile['nights']).join(', ')
        @profile_near_days_entry.text = profile['near_days'].to_s
        @profile_near_refresh_entry.text = profile['near_refresh_hours'].to_s
        @profile_refresh_entry.text = profile['refresh_hours'].to_s
        @profile_percent_entry.text = profile['refresh_percent'].to_s
      rescue ConfigEditor::Error => error
        fail_with(error.message)
      end

      def profile_market_text(market)
        market.is_a?(Hash) ? market.map { |key, value| "#{key}:#{value}" }.join(',') : market.to_s
      end

      def clear_profile_fields
        [@profile_id_entry, @profile_market_entry, @profile_currency_entry, @profile_providers_entry,
         @profile_guests_entry, @profile_nights_entry, @profile_near_days_entry,
         @profile_near_refresh_entry, @profile_refresh_entry, @profile_percent_entry].compact.each do |entry|
          entry.text = ''
        end
      end

      def profile_changes
        changes = {}
        id = @profile_id_entry.text.to_s.strip
        market = parse_market(@profile_market_entry.text.to_s.strip)
        currency = @profile_currency_entry.text.to_s.strip
        providers = split_list(@profile_providers_entry.text)
        guests = split_integers(@profile_guests_entry.text, 'guests')
        nights = split_integers(@profile_nights_entry.text, 'nights')
        changes['id'] = id unless id.empty?
        changes['market'] = market unless market.nil?
        changes['currency'] = currency unless currency.empty?
        changes['providers'] = providers unless providers.empty?
        changes['guests'] = guests unless guests.empty?
        changes['nights'] = nights unless nights.empty?
        add_integer(changes, 'near_days', @profile_near_days_entry.text, 'near days')
        add_integer(changes, 'near_refresh_hours', @profile_near_refresh_entry.text, 'near refresh hours')
        add_integer(changes, 'refresh_hours', @profile_refresh_entry.text, 'refresh hours')
        add_integer(changes, 'refresh_percent', @profile_percent_entry.text, 'refresh percent')
        changes
      end

      def parse_market(text)
        return nil if text.empty?
        return text unless text.include?(':')
        text.split(',').each_with_object({}) do |pair, out|
          key, value = pair.split(':', 2).map(&:strip)
          raise ConfigEditor::Error, 'Market must use country:xx or language:xx entries' if value.nil? || value.empty?
          out[key] = value
        end
      end

      def split_list(text)
        text.split(',').map(&:strip).reject(&:empty?)
      end

      def split_integers(text, name)
        split_list(text).map do |value|
          Integer(value, exception: false) || raise(ConfigEditor::Error, "#{name} must be comma-separated integers")
        end
      end

      def add_integer(changes, key, text, name)
        value = text.to_s.strip
        return if value.empty?
        changes[key] = Integer(value, exception: false) ||
                       raise(ConfigEditor::Error, "#{name} must be an integer")
      end

      def create_profile
        changes = profile_changes
        perform('Create profile') do
          @editor.add_profile(changes)
          refresh!
          load_profile(changes['id'])
        end
      end

      def update_selected_profile
        selected = @profile_combo.selected_item
        return status('Select a profile first.') unless selected
        changes = profile_changes
        new_id = changes['id']
        changes = changes.reject { |key, _| key == 'id' } if new_id == selected
        perform('Update profile') do
          @editor.update_profile(selected, changes, new_id: new_id == selected ? nil : new_id)
          refresh!
          load_profile(new_id || selected)
        end
      end

      def remove_selected_profile
        selected = @profile_combo.selected_item
        return status('Select a profile first.') unless selected
        perform('Remove profile', destructive: true) do
          @editor.remove_profile(selected)
          refresh!
        end
      end

      # --- competitor handlers --------------------------------------------

      def load_competitor(key)
        if key.nil?
          @competitor_key_entry.text = ''
          @competitor_urls_entry.text = ''
          @competitor_summary_label.text = ''
          return
        end
        urls = @editor.competitor_targets[key]
        @competitor_key_entry.text = key
        @competitor_urls_entry.text = Array(urls).join("\n")
        @competitor_summary_label.text = "#{key}: #{Array(urls).size} URL(s)"
      rescue ConfigEditor::Error => error
        fail_with(error.message)
      end

      def competitor_urls
        @competitor_urls_entry.text.to_s.lines.map(&:strip).reject(&:empty?)
      end

      def create_competitor
        key = @competitor_key_entry.text.to_s.strip
        urls = competitor_urls
        return status('Enter a competitor key and at least one URL.') if key.empty? || urls.empty?
        perform('Create competitor target') do
          @editor.add_competitor_target(key, urls)
          refresh!
          load_competitor(key)
        end
      end

      def update_selected_competitor
        key = @competitor_combo.selected_item
        return status('Select a competitor target first.') unless key
        urls = competitor_urls
        return status('Enter at least one URL.') if urls.empty?
        perform('Update competitor target') do
          @editor.update_competitor_target(key, urls)
          refresh!
          load_competitor(key)
        end
      end

      def remove_selected_competitor
        key = @competitor_combo.selected_item
        return status('Select a competitor target first.') unless key
        perform('Remove competitor target', destructive: true) do
          @editor.remove_competitor_target(key)
          refresh!
        end
      end

      # --- legacy handlers -------------------------------------------------

      def load_legacy(key)
        return clear_legacy_fields if key.nil?
        @legacy_key_entry.text = key
        @legacy_listing_entry.text = @editor.legacy_properties[key].to_s
      rescue ConfigEditor::Error => error
        fail_with(error.message)
      end

      def clear_legacy_fields
        @legacy_key_entry.text = ''
        @legacy_listing_entry.text = ''
      end

      def create_legacy
        key = @legacy_key_entry.text.to_s.strip
        listing = @legacy_listing_entry.text.to_s.strip
        return status('Enter a property key and listing ID.') if key.empty? || listing.empty?
        perform('Create legacy property') do
          @editor.add_legacy_property(key, listing)
          refresh!
          load_legacy(key)
        end
      end

      def rename_legacy
        old = @legacy_combo.selected_item
        return status('Select a legacy property first.') unless old
        new_key = @legacy_key_entry.text.to_s.strip
        return status('Enter the new property key.') if new_key.empty?
        perform('Rename legacy property') do
          @editor.update_legacy_property(old, nil, new_key: new_key)
          refresh!
          load_legacy(new_key)
        end
      end

      def update_legacy
        key = @legacy_combo.selected_item
        return status('Select a legacy property first.') unless key
        listing = @legacy_listing_entry.text.to_s.strip
        return status('Enter a listing ID.') if listing.empty?
        perform('Update legacy property') do
          @editor.update_legacy_property(key, listing)
          refresh!
          load_legacy(key)
        end
      end

      def remove_legacy
        key = @legacy_combo.selected_item
        return status('Select a legacy property first.') unless key
        perform('Remove legacy property', destructive: true) do
          @editor.remove_legacy_property(key)
          refresh!
        end
      end

      # --- feedback --------------------------------------------------------

      def perform(context, destructive: false)
        confirm = "This writes the configuration file and creates a timestamped backup." \
                  "#{destructive ? ' The change removes an entry; stored observations are retained.' : ''}"
        msg_box('Confirm configuration update', "#{context}\n\n#{confirm}")
        yield
        result = @editor.last_save_result
        raise ConfigEditor::Error, 'No configuration change was written' unless result
        message = "#{context}: saved #{result.path}"
        message += " (backup: #{result.backup})" if result.backup
        if result.warnings && !result.warnings.empty?
          message += " Warnings: #{result.warnings.join(' ')}"
        end
        status(message)
        notify(message)
        result
      rescue ConfigEditor::ValidationError => error
        fail_with("#{context} rejected: #{error.message}")
      rescue ConfigEditor::Error => error
        fail_with("#{context}: #{error.message}")
      rescue StandardError => error
        fail_with("#{context}: #{error.class}: #{error.message}")
      end

      def status(message)
        @status_label.text = message
        message
      end

      def notify(message)
        @app.notify(message) if @app.respond_to?(:notify)
      rescue StandardError
        nil
      end

      def fail_with(message)
        status(message)
        if @app.respond_to?(:notify)
          @app.notify(message, error: true)
        else
          msg_box_error('InnTRACE configuration', message)
        end
        nil
      rescue StandardError
        nil
      end
    end
  end
end

# frozen_string_literal: true

require 'json'
require_relative 'config_editor'

module InnTRACE
  module GUI
    # Runtime selectors, diagnostics, and structured InnTRACE.toml / contract
    # editors.  Loaded only after Glimmer is available.
    class SettingsView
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
            text 'Runtime selectors, GUI diagnostics, environment precedence, and configuration editors.'
            stretchy false
          }
          @status_label = label {
            text ''
            stretchy false
          }
          tab {
            stretchy false
            tab_item('Runtime') { render_runtime_tab }
            tab_item('InnTRACE.toml') { render_toml_tab }
            tab_item('Contracts') { render_contracts_tab }
            tab_item('Diagnostics') { render_diagnostics_tab }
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
          @toml_path_label.text = "TOML file: #{@editor.toml_path}" if @toml_path_label
          if @contract_path_label
            @contract_path_label.text = if @editor.contracts_external?
                                          "Contracts file: #{@editor.contracts_path}"
                                        else
                                          "Contracts embedded in: #{@editor.survey_path}"
                                        end
          end
          update_combo(@provider_combo, stream_providers)
          update_combo(@profile_combo, stream_profiles)
          load_runtime_state
          update_combo(@toml_key_combo, ConfigEditor::TOML_SETTING_KEYS)
          update_combo(@contract_combo, contract_ids)
          load_toml_setting(@toml_key_combo.selected_item) if @toml_key_combo
          load_contract(@contract_combo.selected_item) if @contract_combo
          refresh_diagnostics
          refresh_db_status
        rescue ConfigEditor::Error => error
          fail_with("Settings: #{error.message}")
        ensure
          @refreshing = false
        end
      end

      def stop; end

      private

      def render_runtime_tab
        vertical_box {
          form {
            stretchy false
            @db_path_entry = entry { label 'Database path' }
            @config_path_entry = entry { label 'Survey JSON path' }
            @provider_combo = combobox { items stream_providers }
            @profile_combo = combobox { items stream_profiles }
            @refresh_entry = entry { label 'Refresh seconds (5..3600)' }
          }
          horizontal_box {
            stretchy false
            @auto_refresh_checkbox = checkbox('Auto-refresh')
            button('Apply runtime settings') { on_clicked { apply_runtime } }
            button('Refresh') { on_clicked { refresh! } }
          }
          horizontal_box {
            stretchy false
            button('Initialize survey from example') { on_clicked { seed_from_example(:survey) } }
            button('Initialize properties from example') { on_clicked { seed_from_example(:properties) } }
            button('Initialize competitors from example') { on_clicked { seed_from_example(:competitors) } }
          }
          @runtime_status_label = label {
            text ''
            stretchy false
          }
          label {
            text 'Survey properties, provider mappings, and profiles are edited in the Properties tab; contracts and TOML settings are edited here.'
            stretchy false
          }
          label {
            text 'Runtime selectors update this GUI session only; they never write credentials or environment values to disk.'
            stretchy false
          }
        }
      end

      def render_toml_tab
        vertical_box {
          @toml_path_label = label {
            text ''
            stretchy false
          }
          label {
            text 'Known settings are edited in place; comments and unknown lines are retained. Paths are relative to the TOML file.'
            stretchy false
          }
          horizontal_box {
            stretchy false
            @toml_key_combo = combobox {
              items ConfigEditor::TOML_SETTING_KEYS
              on_selected { |combo| load_toml_setting(combo.selected_item) unless @refreshing }
            }
            button('Reload') { on_clicked { refresh! } }
          }
          @toml_current_label = label {
            text ''
            stretchy false
          }
          form {
            stretchy false
            @toml_value_entry = entry { label 'Value' }
          }
          horizontal_box {
            stretchy false
            button('Save setting') { on_clicked { save_toml_setting } }
            button('Comment out setting') { on_clicked { delete_toml_setting } }
            button('Validate TOML') { on_clicked { validate_toml } }
          }
          @toml_warning_label = label {
            text ''
            stretchy false
          }
          label {
            text 'Environment variables take precedence; warnings appear above when an INNTRACE_* variable overrides a setting.'
            stretchy false
          }
        }
      end

      def render_contracts_tab
        vertical_box {
          @contract_path_label = label {
            text ''
            stretchy false
          }
          label {
            text 'Contracts are stored in trace.json or the external INNTRACE_CONTRACTS file. Unknown contract fields are preserved.'
            stretchy false
          }
          horizontal_box {
            stretchy false
            @contract_combo = combobox {
              items contract_ids
              on_selected { |combo| load_contract(combo.selected_item) unless @refreshing }
            }
            button('Reload') { on_clicked { refresh! } }
          }
          form {
            stretchy false
            @contract_id_entry = entry { label 'Contract ID' }
            @contract_provider_entry = entry { label 'Provider' }
            @contract_daily_entry = entry { label 'Daily requests' }
            @contract_monthly_entry = entry { label 'Monthly requests' }
          }
          horizontal_box {
            stretchy false
            button('Create') { on_clicked { create_contract } }
            button('Update selected') { on_clicked { update_selected_contract } }
            button('Remove selected') { on_clicked { remove_selected_contract } }
            button('Validate survey configuration') { on_clicked { validate_survey } }
          }
          @contract_status_label = label {
            text ''
            stretchy false
          }
        }
      end

      def render_diagnostics_tab
        vertical_box {
          @dependency_label = label {
            text ''
            stretchy false
          }
          @gem_label = label {
            text ''
            stretchy false
          }
          @env_banner_label = label {
            text ''
            stretchy false
          }
          @db_status_label = multiline_entry { read_only true; stretchy false; text '' }
          @docs_label = label {
            text ''
            stretchy false
          }
          horizontal_box {
            stretchy false
            button('Refresh diagnostics') { on_clicked { refresh! } }
            button('Validate survey and TOML') { on_clicked { validate_all } }
          }
        }
      end

      # --- runtime ---------------------------------------------------------

      def reconfigure!
        return if @fixed_editor
        candidate = build_editor
        changed = @editor.nil? ||
                  @editor.survey_path != candidate.survey_path ||
                  @editor.toml_path != candidate.toml_path ||
                  @editor.contracts_path != candidate.contracts_path ||
                  @editor.backup_dir != candidate.backup_dir
        @editor = candidate if changed
      end

      def build_editor
        root = @app.respond_to?(:root) ? @app.root : Dir.pwd
        paths = {}
        state = self.state
        if state.respond_to?(:config_path) && state.config_path && !state.config_path.to_s.empty?
          paths[:survey] = state.config_path
        end
        backup = if state.respond_to?(:paths) && state.paths.respond_to?(:backup_dir)
                   state.paths.backup_dir
                 end
        ConfigEditor.new(root: root, env: ENV, paths: paths, backup_dir: backup)
      end

      def state
        @app.respond_to?(:state) ? @app.state : nil
      end

      def streams
        return [] unless @app.respond_to?(:streams)
        Array(@app.streams)
      rescue StandardError
        []
      end

      def stream_providers
        values = streams.filter_map { |row| row_value(row, 'provider') }
        current = state_value(:provider)
        (values + [current]).compact.map(&:to_s).reject(&:empty?).uniq
      end

      def stream_profiles
        values = streams.filter_map { |row| row_value(row, 'profile') || row_value(row, 'profile_id') }
        current = state_value(:report_profile)
        (values + [current]).compact.map(&:to_s).reject(&:empty?).uniq
      end

      def row_value(row, key)
        row[key] || row[key.to_sym] if row.respond_to?(:[])
      rescue StandardError
        nil
      end

      def state_value(name)
        state.respond_to?(name) ? state.public_send(name) : nil
      rescue StandardError
        nil
      end

      def update_combo(combo, values)
        return unless combo
        current = combo.selected_item
        combo.items = values
        combo.selected = current if current && values.include?(current)
      rescue StandardError
        nil
      end

      def load_runtime_state
        return unless @db_path_entry
        @db_path_entry.text = state_value(:db_path).to_s
        @config_path_entry.text = state_value(:config_path).to_s
        @refresh_entry.text = state_value(:refresh_seconds).to_s
        @auto_refresh_checkbox.checked = !!state_value(:auto_refresh) if @auto_refresh_checkbox
        select_combo(@provider_combo, state_value(:provider))
        select_combo(@profile_combo, state_value(:report_profile))
      rescue StandardError
        nil
      end

      def select_combo(combo, value)
        return unless combo && value && !value.to_s.empty?
        items = combo.items
        combo.selected = value.to_s if items.include?(value.to_s)
      rescue StandardError
        nil
      end

      def apply_runtime
        changes = []
        begin
          if state
            apply_state_value(:db_path, @db_path_entry.text.to_s.strip, changes, 'database')
            apply_state_value(:config_path, @config_path_entry.text.to_s.strip, changes, 'survey config')
            provider = @provider_combo.selected_item
            apply_state_value(:provider, provider, changes, 'provider') if provider
            profile = @profile_combo.selected_item
            if profile
              apply_state_value(:report_profile, profile, changes, 'report profile')
              provider ||= state_value(:provider)
              if @app.respond_to?(:select_stream)
                @app.select_stream(provider.to_s, profile.to_s)
                changes << 'report stream'
              elsif state.respond_to?(:select_stream)
                state.select_stream(provider.to_s, profile.to_s)
                changes << 'report stream'
              end
            end
            seconds = Integer(@refresh_entry.text.to_s.strip, exception: false)
            unless seconds && seconds.between?(5, 3600)
              raise ArgumentError, 'refresh seconds must be an integer from 5 to 3600'
            end
            state.refresh_seconds = seconds if state.respond_to?(:refresh_seconds=)
            if state.respond_to?(:auto_refresh=)
              state.auto_refresh = @auto_refresh_checkbox.checked?
            end
            changes << 'refresh interval' if state.respond_to?(:refresh_seconds=)
            changes << 'auto-refresh' if state.respond_to?(:auto_refresh=)
          end
          reconfigure!
          @runtime_status_label.text = "Applied: #{changes.uniq.join(', ')}"
          @app.refresh_all if @app.respond_to?(:refresh_all)
        rescue StandardError => error
          fail_with("Apply runtime settings: #{error.message}")
        end
      end

      def seed_from_example(kind)
        label = { survey: 'survey configuration', properties: 'legacy properties',
                  competitors: 'competitor targets' }.fetch(kind)
        if editor.exists?(kind)
          return status("#{editor.path(kind)} already exists; refusing to overwrite it from the example.")
        end
        msg_box('Create configuration from example',
                "Create #{editor.path(kind)} from the repository example and a timestamped backup?")
        result = case kind
                 when :survey then editor.seed_survey!
                 when :properties then editor.seed_legacy_properties!
                 when :competitors then editor.seed_competitors!
                 end
        status("Created #{label} at #{result.path}")
        notify("Created #{label}")
        refresh!
      rescue ConfigEditor::Error => error
        fail_with("Create #{label}: #{error.message}")
      rescue StandardError => error
        fail_with("Create #{label}: #{error.class}: #{error.message}")
      end

      def apply_state_value(name, value, changes, label)
        return if value.nil? || value.empty?
        return unless state.respond_to?("#{name}=")
        state.public_send("#{name}=", value)
        changes << label
      end

      # --- TOML ------------------------------------------------------------

      def load_toml_setting(name)
        if name.nil? || name.empty?
          @toml_current_label.text = ''
          @toml_value_entry.text = ''
          return
        end
        section, key = name.split('.', 2)
        value = editor.toml_data.dig(section, key)
        shown = editor.secret_key?(key) ? '***' : format_toml_value(value)
        @toml_current_label.text = "Current [#{section}] #{key} = #{shown}"
        @toml_value_entry.text = editor.secret_key?(key) ? '' : scalar_text(value)
        @toml_warning_label.text = editor.precedence_warnings(:toml, [[section, key]]).join(' ')
      rescue ConfigEditor::Error => error
        fail_with("TOML: #{error.message}")
      end

      def format_toml_value(value)
        case value
        when String then value
        when nil then '(unset)'
        else JSON.generate(value)
        end
      end

      def scalar_text(value)
        return '' if value.nil?
        value.is_a?(String) ? value : value.to_s
      end

      def save_toml_setting
        name = @toml_key_combo.selected_item
        return status('Select a TOML setting first.') unless name
        section, key = name.split('.', 2)
        existing = editor.toml_data.dig(section, key)
        value = coerce_toml_value(key, @toml_value_entry.text.to_s, existing)
        msg_box('Confirm InnTRACE.toml update',
                "Write [#{section}] #{key} and create a timestamped backup?")
        result = editor.save_toml(section, key, value)
        message = "Saved [#{section}] #{key} to #{result.path}"
        message += " (backup: #{result.backup})" if result.backup
        message += " Warnings: #{result.warnings.join(' ')}" unless result.warnings.empty?
        @toml_warning_label.text = result.warnings.join(' ')
        status(message)
        notify(message)
        refresh!
      rescue ConfigEditor::ValidationError => error
        fail_with("TOML rejected: #{error.message}")
      rescue ConfigEditor::Error => error
        fail_with("TOML: #{error.message}")
      rescue StandardError => error
        fail_with("TOML: #{error.class}: #{error.message}")
      end

      def delete_toml_setting
        name = @toml_key_combo.selected_item
        return status('Select a TOML setting first.') unless name
        section, key = name.split('.', 2)
        msg_box('Confirm InnTRACE.toml change', "Comment out [#{section}] #{key}? A backup is created.")
        result = editor.delete_toml(section, key)
        status("Commented out [#{section}] #{key} (backup: #{result.backup})")
        notify("Commented out [#{section}] #{key}")
        refresh!
      rescue ConfigEditor::Error => error
        fail_with("TOML: #{error.message}")
      end

      def coerce_toml_value(key, text, existing)
        return '' if editor.secret_key?(key) && text.empty?
        case existing
        when Integer
          Integer(text, exception: false) || raise(ConfigEditor::Error, "#{key} must be an integer")
        when Float
          Float(text, exception: false) || raise(ConfigEditor::Error, "#{key} must be a number")
        when TrueClass, FalseClass
          return true if %w[true yes 1].include?(text.downcase)
          return false if %w[false no 0].include?(text.downcase)
          raise ConfigEditor::Error, "#{key} must be true or false"
        when Array
          text.split(',').map(&:strip).reject(&:empty?)
        else
          text
        end
      end

      def validate_toml
        editor.validate!(:toml)
        status('InnTRACE.toml is valid.')
        notify('InnTRACE.toml is valid.')
      rescue ConfigEditor::Error => error
        fail_with("TOML validation failed: #{error.message}")
      end

      # --- contracts -------------------------------------------------------

      def contract_ids
        editor.contracts.keys.sort
      end

      def load_contract(id)
        contract = editor.contracts[id]
        return clear_contract_fields unless contract
        policy = contract['policy'].is_a?(Hash) ? contract['policy'] : {}
        @contract_id_entry.text = id.to_s
        @contract_provider_entry.text = contract['provider'].to_s
        @contract_daily_entry.text = policy['daily_requests'].to_s
        @contract_monthly_entry.text = policy['monthly_requests'].to_s
      rescue ConfigEditor::Error => error
        fail_with("Contracts: #{error.message}")
      end

      def clear_contract_fields
        @contract_id_entry.text = ''
        @contract_provider_entry.text = ''
        @contract_daily_entry.text = ''
        @contract_monthly_entry.text = ''
      end

      def contract_changes
        changes = {}
        provider = @contract_provider_entry.text.to_s.strip
        changes['provider'] = provider unless provider.empty?
        policy = {}
        add_contract_integer(policy, 'daily_requests', @contract_daily_entry.text)
        add_contract_integer(policy, 'monthly_requests', @contract_monthly_entry.text)
        changes['policy'] = policy unless policy.empty?
        changes
      end

      def add_contract_integer(policy, key, text)
        value = text.to_s.strip
        return if value.empty?
        policy[key] = Integer(value, exception: false) ||
                      raise(ConfigEditor::Error, "#{key} must be an integer")
      end

      def create_contract
        id = @contract_id_entry.text.to_s.strip
        return status('Enter a contract ID.') if id.empty?
        msg_box('Confirm contract creation', "Create contract #{id} and a timestamped backup?")
        result = editor.add_contract(id, contract_changes)
        @contract_status_label.text = "Created #{id} (backup: #{result.backup})"
        notify("Created contract #{id}")
        refresh!
      rescue ConfigEditor::Error => error
        fail_with("Contracts: #{error.message}")
      end

      def update_selected_contract
        selected = @contract_combo.selected_item
        return status('Select a contract first.') unless selected
        new_id = @contract_id_entry.text.to_s.strip
        msg_box('Confirm contract update', "Update contract #{selected} and a timestamped backup?")
        result = editor.update_contract(selected, contract_changes,
                                        new_id: new_id.empty? || new_id == selected ? nil : new_id)
        @contract_status_label.text = "Updated #{selected} (backup: #{result.backup})"
        notify("Updated contract #{selected}")
        refresh!
      rescue ConfigEditor::Error => error
        fail_with("Contracts: #{error.message}")
      end

      def remove_selected_contract
        selected = @contract_combo.selected_item
        return status('Select a contract first.') unless selected
        msg_box('Confirm contract removal', "Remove contract #{selected}? A timestamped backup is created.")
        result = editor.remove_contract(selected)
        @contract_status_label.text = "Removed #{selected} (backup: #{result.backup})"
        notify("Removed contract #{selected}")
        refresh!
      rescue ConfigEditor::Error => error
        fail_with("Contracts: #{error.message}")
      end

      def validate_survey
        editor.validate!(:survey)
        status('Survey configuration is valid.')
        notify('Survey configuration is valid.')
      rescue ConfigEditor::Error => error
        fail_with("Survey validation failed: #{error.message}")
      end

      def validate_all
        editor.validate!(:survey)
        editor.validate!(:toml)
        status('Survey configuration and InnTRACE.toml are valid.')
      rescue ConfigEditor::Error => error
        fail_with("Validation failed: #{error.message}")
      end

      # --- diagnostics -----------------------------------------------------

      def refresh_diagnostics
        return unless @dependency_label
        available = gui_available?
        @dependency_label.text = available ?
          'GUI dependencies: available (Glimmer DSL for LibUI and native libui loaded).' :
          'GUI dependencies: unavailable in this process; see docs/gui-install.md. The CLI remains usable headless.'
        native = native_libui_path
        native_name = native ? File.basename(native) : 'not found'
        @gem_label.text = [
          "Ruby #{RUBY_VERSION}",
          RUBY_PLATFORM,
          "glimmer #{gem_version('glimmer-dsl-libui')}",
          "libui #{gem_version('libui')}",
          "csv #{gem_version('csv')}",
          "native #{native_name}",
          "third_party #{third_party_libui_version || 'not checked out'}"
        ].join(' | ')
        @env_banner_label.text = environment_summary(environment_banner)
        @docs_label.text = 'Installation and troubleshooting: docs/gui-install.md. User guide: docs/gui.md.'
      rescue StandardError => error
        fail_with("Diagnostics: #{error.message}")
      end

      def gui_available?
        return false unless defined?(InnTRACE::GUI) && InnTRACE::GUI.respond_to?(:available?)
        InnTRACE::GUI.available? ? true : false
      rescue StandardError
        false
      end

      def gem_version(name)
        Gem::Specification.find_by_name(name).version.to_s
      rescue Gem::LoadError, StandardError
        'not installed'
      end

      def native_libui_path
        return ENV['LIBUIDIR'] if ENV['LIBUIDIR'] && !ENV['LIBUIDIR'].empty?
        spec = Gem::Specification.find_by_name('libui')
        candidates = Dir[File.join(spec.full_gem_path, 'vendor', "libui.{so,dylib,dll}")]
        candidates.first
      rescue Gem::LoadError, StandardError
        nil
      end

      def third_party_libui_version
        root = @app.respond_to?(:root) ? @app.root : Dir.pwd
        file = File.join(root, 'third_party', 'LibUI', 'lib', 'libui', 'version.rb')
        return nil unless File.file?(file)
        File.read(file)[/VERSION\s*=\s*['"]([^'"]+)/, 1]
      rescue StandardError
        nil
      end

      def environment_banner
        values = []
        values.concat(Array(state_value(:banner))) if state.respond_to?(:banner)
        values.concat(editor.precedence_warnings(:survey))
        values.concat(editor.precedence_warnings(:toml))
        env_names = ENV.keys.grep(/\AINNTRACE_/).sort
        values << "set: #{env_names.join(', ')}" unless env_names.empty?
        values.compact.map(&:to_s).reject(&:empty?).uniq
      rescue StandardError
        []
      end

      def environment_summary(entries)
        return 'Environment precedence: no INNTRACE_* overrides detected.' if entries.empty?
        shown = entries.first(2).map { |entry| shorten_text(entry, 60) }
        remaining = entries.size - shown.size
        text = "Environment precedence: #{shown.join('; ')}"
        text += "; and #{remaining} more precedence entries" if remaining.positive?
        shorten_text(text, 160)
      end

      def shorten_text(value, limit)
        text = value.to_s
        text.length > limit ? "#{text[0, limit - 3]}..." : text
      end

      def database_status_summary(db, data)
        data = {} unless data.is_a?(Hash)
        coverage = Array(data['coverage'])
        workers = Array(data['workers'])
        run = data['run'].is_a?(Hash) ? data['run'] : {}
        schema = data['schema_version'] || run['schema_version'] || 'not reported'
        streams = coverage.filter_map do |row|
          [row['provider'], row['profile_id']] if row.is_a?(Hash)
        end.uniq.size
        active = workers.count do |worker|
          worker.is_a?(Hash) && (worker['heartbeat_recent'] == true || worker['heartbeat_recent'].to_i == 1)
        end
        parts = ["Database: #{db}", "schema #{schema}"]
        parts << "run #{run['id']}" unless run['id'].nil?
        parts << "coverage #{streams} stream(s), #{coverage.size} bucket row(s)"
        parts << "workers #{active}/#{workers.size} active"
        parts << "providers #{Array(data['providers']).size}"
        parts.join("\n")
      end

      def refresh_db_status
        return unless @db_status_label
        db = state_value(:db_path)
        exists = db && File.file?(db.to_s)
        unless exists
          @db_status_label.text = "Database: #{db || 'not configured'} (missing; status unavailable)"
          return
        end
        if @app.respond_to?(:request)
          @app.request(:settings_db_status, 'status', timeout: 15) do |result|
            @db_status_label.text = if result.respond_to?(:ok?) && result.ok?
                                      database_status_summary(db, result.data)
                                    else
                                      error = result.respond_to?(:error) ? result.error : 'status failed'
                                      "Database: #{db} | #{error.to_s.lines.first.to_s.strip[0, 300]}"
                                    end
          end
        else
          @db_status_label.text = "Database: #{db} (exists; backend status unavailable)"
        end
      rescue StandardError => error
        @db_status_label.text = "Database status unavailable: #{error.message}"
      end

      # --- feedback --------------------------------------------------------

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
          msg_box_error('InnTRACE settings', message)
        end
        nil
      rescue StandardError
        nil
      end
    end
  end
end

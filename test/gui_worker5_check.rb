# frozen_string_literal: true

# Worker 5 checks: pure configuration editor, installer/CMake text, and no
# display/network dependency.  Run with: ruby test/gui_worker5_check.rb

require 'tmpdir'
require 'json'
require 'fileutils'
require 'open3'
require 'rbconfig'
require_relative '../lib/gui/config_editor'

ROOT = File.expand_path('..', __dir__) unless defined?(ROOT)

def check(condition, message)
  raise message unless condition
end

Status = Struct.new(:ok) do
  def success?
    ok
  end
end

def fake_runner(state)
  lambda do |command, _args, env|
    candidate = env['INNTRACE_CONFIG'] || env['INNTRACE_PROPERTIES'] || env['INNTRACE_COMPETITORS']
    state[:calls] << [command, candidate]
    if state[:fail]
      ['', 'validator rejected candidate', Status.new(false)]
    else
      ['', '', Status.new(true)]
    end
  end
end

def survey_fixture
  {
    'properties' => {
      'alder' => { 'demo' => '1001' },
      'birch' => { 'demo' => '1002' }
    },
    'profiles' => [
      {
        'id' => 'nl/EUR',
        'currency' => 'EUR',
        'providers' => ['demo'],
        'guests' => [2, 4],
        'nights' => [1, 2],
        'unknown_profile_field' => 'keep-me'
      }
    ],
    'contracts' => {
      'offline-demo' => {
        'provider' => 'demo',
        'policy' => { 'daily_requests' => 1000, 'monthly_requests' => 31_000 },
        'unknown_contract_field' => { 'keep' => true }
      }
    },
    'providers' => {
      'demo' => {
        'api_key' => 'secret-value',
        'url' => 'https://user:password@example.test/path'
      }
    },
    'unknown_top_level' => { 'preserve' => ['yes'] }
  }
end

Dir.mktmpdir do |dir|
  survey = File.join(dir, 'trace.json')
  File.write(survey, JSON.pretty_generate(survey_fixture) + "\n")
  File.chmod(0o640, survey)
  state = { calls: [], fail: false }
  env = { 'INNTRACE_PROVIDER' => 'demo', 'XDG_STATE_HOME' => File.join(dir, 'state') }
  editor = InnTRACE::GUI::ConfigEditor.new(
    root: dir, env: env, paths: { survey: survey },
    backup_dir: File.join(dir, 'backups'), runner: fake_runner(state)
  )

  check(editor.survey_path == survey, 'explicit survey path not honoured')
  check(editor.property_mappings('alder') == { 'demo' => '1001' }, 'property mapping read')
  check(editor.property_keys == %w[alder birch], 'property keys')

  editor.add_property('cedar', { 'demo' => '1003' })
  editor.rename_property('cedar', 'dogwood')
  editor.set_property_mapping('dogwood', 'demo', '1004')
  editor.remove_property_mapping('dogwood', 'demo') rescue nil
  editor.add_profile('id' => 'us/USD', 'currency' => 'USD', 'providers' => ['demo'],
                     'guests' => [2], 'nights' => [1], 'unknown_profile_field' => 'keep')
  editor.update_profile('us/USD', { 'refresh_percent' => 50 })
  editor.add_contract('second', { 'provider' => 'demo',
                                  'policy' => { 'daily_requests' => 5, 'monthly_requests' => 10 },
                                  'extra' => { 'keep' => true } })
  editor.update_contract('second', { 'policy' => { 'daily_requests' => 6 } })
  editor.add_competitor_target('hotel-a', ['https://www.booking.com/hotel/nl/a.html'])
  editor.update_competitor_target('hotel-a', ['https://www.booking.com/hotel/nl/a.html?checkin=2027-01-01'])
  editor.add_legacy_property('legacy-a', '9001')
  editor.update_legacy_property('legacy-a', '9002')

  data = JSON.parse(File.read(survey))
  check(data['unknown_top_level'] == { 'preserve' => ['yes'] }, 'unknown top-level field dropped')
  check(data['properties'].key?('dogwood'), 'property add/rename failed')
  check(data['profiles'].find { |p| p['id'] == 'us/USD' }['unknown_profile_field'] == 'keep',
        'profile unknown field dropped')
  check(data['contracts']['offline-demo']['unknown_contract_field'] == { 'keep' => true },
        'contract unknown field dropped')
  check(data['contracts']['second']['extra'] == { 'keep' => true }, 'contract update dropped unknown field')
  check(data['contracts']['second']['policy']['daily_requests'] == 6, 'contract policy update')
  check(data['properties']['dogwood']['demo'] == '1004', 'property mapping update')

  check((File.stat(survey).mode & 0o777) == 0o640, 'existing file mode not preserved')
  check(!Dir[File.join(dir, '**', '*.tmp')].any?, 'temporary file left behind')
  backups = Dir[File.join(dir, 'backups', '*.bak')]
  check(backups.any?, 'timestamped backup not created')
  check(backups.any? { |path| File.read(path).include?('unknown_top_level') }, 'backup content missing')

  displayed = editor.display_data(:survey)
  check(displayed['providers']['demo']['api_key'] == '***', 'api_key not masked')
  check(displayed['providers']['demo']['url'].include?('://***@'), 'URL credentials not masked')
  check(!editor.masked_json_text(:survey).include?('secret-value'), 'secret leaked into display text')

  before = File.binread(survey)
  before_backups = Dir[File.join(dir, 'backups', '*.bak')].size
  state[:fail] = true
  begin
    editor.remove_property('alder')
    raise 'invalid configuration was written'
  rescue InnTRACE::GUI::ConfigEditor::ValidationError
    nil
  end
  check(File.binread(survey) == before, 'failed validation changed the file')
  check(Dir[File.join(dir, 'backups', '*.bak')].size == before_backups,
        'failed validation created a backup')
  state[:fail] = false

  begin
    editor.save_json(:survey, editor.read_survey.merge('api_key' => 'new-secret'))
    raise 'new credential was written'
  rescue InnTRACE::GUI::ConfigEditor::Error
    nil
  end

  check(env['INNTRACE_PROVIDER'] == 'demo', 'environment hash was modified')
  check(editor.precedence_warnings(:survey).any? { |warning| warning.include?('INNTRACE_PROVIDER') },
        'provider precedence warning missing')

  # New files default to 0600.
  legacy_path = File.join(dir, 'properties.json')
  legacy_editor = InnTRACE::GUI::ConfigEditor.new(
    root: dir, env: {}, paths: { properties: legacy_path },
    backup_dir: File.join(dir, 'backups'), runner: fake_runner(state)
  )
  legacy_editor.add_legacy_property('new-a', '1')
  check((File.stat(legacy_path).mode & 0o777) == 0o600, 'new configuration file is not 0600')

  # Symlink and outside-root writes are refused.
  outside = File.join(dir, 'outside.json')
  File.write(outside, '{"keep":true}')
  link = File.join(dir, 'link.json')
  File.symlink(outside, link)
  symlink_editor = InnTRACE::GUI::ConfigEditor.new(
    root: dir, env: {}, paths: { survey: link },
    backup_dir: File.join(dir, 'backups'), runner: fake_runner(state)
  )
  begin
    symlink_editor.save_json(:survey, { 'properties' => {}, 'profiles' => [], 'providers' => {} })
    raise 'symlink was followed'
  rescue InnTRACE::GUI::ConfigEditor::PathError
    check(File.read(outside) == '{"keep":true}', 'symlink target changed')
  end
  begin
    symlink_editor.send(:write_text, File.join(dir, '..', 'outside-root.json'), '{}')
    raise 'outside-root write accepted'
  rescue InnTRACE::GUI::ConfigEditor::PathError
    nil
  end
end

Dir.mktmpdir do |dir|
  toml = File.join(dir, 'InnTRACE.toml')
  original = <<~TOML
    # leading comment
    [paths]
    competitors = "competitors.json" # keep path comment
    # unknown_setting = "keep"

    [survey]
    spacing_seconds = 0 # keep inline comment

    [unknown]
    arbitrary = 42
  TOML
  File.write(toml, original)
  File.chmod(0o640, toml)
  calls = []
  fail_toml = false
  runner = lambda do |candidate|
    calls << candidate
    fail_toml ? ['', 'bad TOML', Status.new(false)] : ['', '', Status.new(true)]
  end
  editor = InnTRACE::GUI::ConfigEditor.new(
    root: dir, env: { 'INNTRACE_PROVIDER' => 'demo' }, paths: { toml: toml },
    backup_dir: File.join(dir, 'backups'), toml_runner: runner
  )
  result = editor.save_toml('survey', 'provider', 'demo')
  text = File.read(toml)
  check(text.include?('# leading comment'), 'TOML leading comment lost')
  check(text.include?('# unknown_setting = "keep"'), 'TOML unknown line lost')
  check(text.include?('spacing_seconds = 0 # keep inline comment'), 'TOML inline comment lost')
  check(text.include?('provider = "demo"'), 'TOML setting not written')
  check(text.include?('[unknown]') && text.include?('arbitrary = 42'), 'TOML unknown table lost')
  check((File.stat(toml).mode & 0o777) == 0o640, 'TOML mode not preserved')
  check(result.backup && File.file?(result.backup), 'TOML backup missing')
  check(editor.precedence_warnings(:toml, [['survey', 'provider']]).any? { |w| w.include?('INNTRACE_PROVIDER') },
        'TOML precedence warning missing')

  editor.save_toml('survey', 'spacing_seconds', 12)
  check(File.read(toml).include?('spacing_seconds = 12 # keep inline comment'),
        'TOML inline comment not retained on update')

  editor.delete_toml('survey', 'provider')
  check(File.read(toml).include?('# provider = "demo"'), 'TOML delete did not preserve a comment')

  before = File.read(toml)
  fail_toml = true
  begin
    editor.save_toml('survey', 'provider', 'changed')
    raise 'invalid TOML was written'
  rescue InnTRACE::GUI::ConfigEditor::ValidationError
    nil
  end
  check(File.read(toml) == before, 'failed TOML validation changed the file')

  fail_toml = false
  begin
    editor.save_toml('agent', 'api_key', 'sk-do-not-write')
    raise 'credential TOML write accepted'
  rescue InnTRACE::GUI::ConfigEditor::Error
    nil
  end
  check(!File.read(toml).include?('sk-do-not-write'), 'credential appeared in TOML')
  check(calls.all? { |path| path.end_with?('.toml') }, 'TOML validator did not receive a TOML candidate')

  secret_toml = File.join(dir, 'secret.toml')
  File.write(secret_toml, <<~TOML)
    [agent]
    api_key = "sk-secret"
    api_key_file = "key.txt"

    [browser]
    proxy = "http://user:pass@proxy.example:8080"
    proxy_bearer_token = "secret-token"
  TOML
  secret_editor = InnTRACE::GUI::ConfigEditor.new(
    root: dir, env: {}, paths: { toml: secret_toml },
    backup_dir: File.join(dir, 'backups'), toml_runner: runner
  )
  masked = secret_editor.masked_toml_text
  check(masked.include?('api_key = "***"'), 'TOML credential not masked')
  check(masked.include?('api_key_file = "key.txt"'), 'TOML key-file path was over-masked')
  check(masked.include?('proxy_bearer_token = "***"'), 'TOML proxy bearer token not masked')
  check(masked.include?('://***@'), 'TOML proxy URL credentials not masked')
  %w[browser.proxy browser.proxy_bearer_token].each do |key|
    check(InnTRACE::GUI::ConfigEditor::TOML_SETTING_KEYS.include?(key),
          "#{key} missing from structured TOML editors")
  end
end

# An inherited TOML file must never replace the candidate JSON file during
# validation.  This TOML is deliberately invalid and points at a bad survey.
Dir.mktmpdir do |dir|
  bad_survey = File.join(dir, 'bad.json')
  File.write(bad_survey, '{}')
  toml = File.join(dir, 'InnTRACE.toml')
  File.write(toml, "[paths]\nsurvey = \"bad.json\"\n[survey]\nprovider = 5\n")

  properties_file = File.join(dir, 'properties.json')
  File.write(properties_file, JSON.generate('demo-test' => '1'))
  properties_editor = InnTRACE::GUI::ConfigEditor.new(
    root: ROOT, env: { 'INNTRACE_TOML' => toml },
    paths: { properties: properties_file }, backup_dir: File.join(dir, 'backups')
  )
  check(properties_editor.validate!(:properties),
        'inherited TOML replaced the legacy-properties validation candidate')

  survey_file = File.join(dir, 'trace.json')
  File.write(survey_file, File.read(File.join(ROOT, 'trace.example.json')))
  survey_editor = InnTRACE::GUI::ConfigEditor.new(
    root: ROOT, env: { 'INNTRACE_TOML' => toml },
    paths: { survey: survey_file }, backup_dir: File.join(dir, 'backups')
  )
  check(survey_editor.validate!(:survey),
        'inherited TOML replaced the survey validation candidate')

  competitors_file = File.join(dir, 'competitors.json')
  File.write(competitors_file, JSON.generate('hotel-a' => 'https://www.booking.com/hotel/nl/a.html'))
  competitors_editor = InnTRACE::GUI::ConfigEditor.new(
    root: ROOT, env: { 'INNTRACE_TOML' => toml, 'INNTRACE_BROWSER_MODE' => 'live' },
    paths: { competitors: competitors_file }, backup_dir: File.join(dir, 'backups')
  )
  check(competitors_editor.validate!(:competitors),
        'inherited TOML replaced the competitor validation candidate')
end

# Exercise the real tomllib-based validation when Python 3.11+ is available.
if system('python3', '-c', 'import tomllib', out: File::NULL, err: File::NULL)
  Dir.mktmpdir do |dir|
    toml = File.join(dir, 'InnTRACE.toml')
    File.write(toml, "[browser]\nport = 18893\n")
    editor = InnTRACE::GUI::ConfigEditor.new(
      root: ROOT, env: {}, paths: { toml: toml }, backup_dir: File.join(dir, 'backups')
    )
    check(editor.validate!(:toml), 'valid TOML rejected by tomllib')
    File.write(toml, "[browser]\nport = \"not-an-integer\"\n")
    begin
      editor.validate!(:toml)
      raise 'invalid TOML type accepted by tomllib validation'
    rescue InnTRACE::GUI::ConfigEditor::ValidationError
      nil
    end
  end
end

# Packaging and installer assertions.
install_sh = File.read(File.join(ROOT, 'install.sh'))
install_ps1 = File.read(File.join(ROOT, 'Install.ps1'))
cmake = File.read(File.join(ROOT, 'CMakeLists.txt'))
gitmodules = File.read(File.join(ROOT, '.gitmodules'))
docs = File.read(File.join(ROOT, 'docs/gui-install.md'))

check(install_sh.include?('--gui'), 'install.sh is missing --gui')
check(install_sh.include?('INNTRACE_INSTALL_GUI'), 'install.sh is missing the CMake GUI flag')
check(install_sh.include?('third_party/LibUI'), 'install.sh does not use third_party/LibUI')
check(install_sh.include?('gem build'), 'install.sh does not build the local LibUI gem')
check(install_sh.include?('gem install --local'), 'install.sh does not install the local gem')
check(install_sh.include?('glimmer-dsl-libui'), 'install.sh does not install glimmer-dsl-libui')
check(install_sh.include?('libui -v 0.1.2'), 'install.sh does not pin libui 0.1.2')
check(!install_sh.match?(/npm install|gem install (electron|qt)|qt5-default|webkit2gtk/i),
      'install.sh installs a forbidden GUI stack')

check(install_ps1.match?(/\[switch\]\$Gui/), 'Install.ps1 is missing -Gui')
check(install_ps1.include?('INNTRACE_INSTALL_GUI'), 'Install.ps1 is missing the CMake GUI flag')
check(install_ps1.include?('third_party/LibUI'), 'Install.ps1 does not use third_party/LibUI')
check(install_ps1.include?('glimmer-dsl-libui'), 'Install.ps1 does not install glimmer-dsl-libui')
check(!install_ps1.match?(/npm install|gem install (electron|qt)|qt5-default|webkit2gtk/i),
      'Install.ps1 installs a forbidden GUI stack')

check(cmake.match?(/option\(INNTRACE_INSTALL_GUI .* OFF\)/), 'CMake GUI option missing or not default OFF')
check(cmake.include?('lib/gui.rb'), 'CMake does not install the GUI entry point')
check(cmake.include?('v0.1.2'), 'CMake does not verify the LibUI v0.1.2 tag')

check(gitmodules.include?('[submodule "third_party/LibUI"]'), '.gitmodules is missing third_party/LibUI')
check(gitmodules.include?('https://github.com/kojix2/LibUI'), '.gitmodules has the wrong LibUI URL')
check(File.read(File.join(ROOT, 'third_party/LibUI/lib/libui/version.rb')).include?("'0.1.2'"),
      'third_party/LibUI is not tag v0.1.2')

check(docs.include?('docs/gui.md'), 'gui-install.md does not link the user guide')
check(docs.include?('gem fetch libui -v 0.1.2'), 'gui-install.md lacks the reproducible native-library fallback')
check(docs.include?('--user-install'), 'gui-install.md does not document user gem installs')
check(docs.include?('headless') || docs.include?('Headless'), 'gui-install.md lacks headless guidance')

puts 'gui_worker5_check: OK'

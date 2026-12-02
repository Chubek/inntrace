require 'optparse'
require 'uri'

# Launches Lightpanda's agent mode inside the same sandbox as the page
# collector. The agent is a debugging worker: it can inspect a competitor page
# with an LLM and propose extraction changes, but it does not write surveys.
class AgentWorker
  AUTHENTICATION = %w[auto api_key subscription].freeze
  VERBOSITY = %w[low medium high].freeze
  EFFORT = %w[null none minimal low medium high xhigh].freeze
  TOKEN = /\A[A-Za-z0-9][A-Za-z0-9._:\/-]*\z/

  def self.run(args, root)
    new(root).run(args)
  end

  def initialize(root)
    @root = root
  end

  def run(args)
    options = parse(args)
    provider = setting(options[:provider], ENV['INNTRACE_AGENT_PROVIDER'])
    auth = setting(options[:auth], ENV['INNTRACE_AGENT_AUTH'], 'auto')
    model = setting(options[:model], ENV['INNTRACE_AGENT_MODEL'])
    base_url = setting(options[:base_url], ENV['OPENAI_BASE_URL'], ENV['INNTRACE_AGENT_BASE_URL'])
    task = setting(options[:task], ENV['INNTRACE_AGENT_TASK'])
    url = setting(options[:url], ENV['INNTRACE_AGENT_URL'])
    trace = setting(options[:trace], ENV['INNTRACE_AGENT_TRACE'])
    save = setting(options[:save], ENV['INNTRACE_AGENT_SAVE'])
    home = setting(options[:home], ENV['INNTRACE_AGENT_HOME'])
    api_key_file = setting(options[:api_key_file], ENV['INNTRACE_AGENT_API_KEY_FILE'])

    raise "auth must be one of #{AUTHENTICATION.join(', ')}" unless AUTHENTICATION.include?(auth)
    validate_token!(provider, 'provider') if provider
    validate_token!(model, 'model') if model
    validate_url!(base_url, 'base URL') if base_url
    validate_url!(url, 'page URL') if url
    trace = artifact(trace, 'trace') if trace
    save = artifact(save, 'save') if save
    home = File.expand_path(home) if home
    if options[:llm]
      if options[:api_key_file]
        read_key_file!(options[:api_key_file])
      elsif ENV['OPENAI_API_KEY'].to_s.empty?
        if api_key_file
          read_key_file!(api_key_file)
        elsif !ENV['INNTRACE_AGENT_API_KEY'].to_s.strip.empty?
          ENV['OPENAI_API_KEY'] = ENV['INNTRACE_AGENT_API_KEY'].strip
        end
      end
      provider = 'codex' if auth == 'subscription' && provider.nil?
      if auth == 'api_key' && provider == 'codex'
        raise 'The codex provider uses a ChatGPT subscription; set auth = "subscription"'
      elsif auth == 'api_key' && ENV['OPENAI_API_KEY'].to_s.empty?
        raise 'Set OPENAI_API_KEY, agent.api_key, or agent.api_key_file before using api_key authentication'
      elsif auth == 'subscription' && provider != 'codex'
        raise 'Subscription authentication requires provider = "codex"'
      end
    end
    if options[:verbosity] && !VERBOSITY.include?(options[:verbosity])
      raise "verbosity must be one of #{VERBOSITY.join(', ')}"
    end
    if options[:effort] && !EFFORT.include?(options[:effort])
      raise "effort must be one of #{EFFORT.join(', ')}"
    end

    command = [File.join(@root, 'bin/inntrace-agent'), binary(options[:lightpanda])]
    command += ['--provider', provider] if provider
    command += ['--model', model] if model
    command += ['--base-url', base_url] if base_url
    command += ['--task', task] if task
    command += ['--url', url] if url
    command += ['--trace', trace] if trace
    command += ['--save', save] if save
    command += ['--verbosity', options[:verbosity]] if options[:verbosity]
    command += ['--effort', options[:effort]] if options[:effort]
    command << '--list-models' if options[:list_models]
    command << '--no-llm' unless options[:llm]

    ENV['INNTRACE_AGENT_HOME'] = home if home
    ENV['OPENAI_BASE_URL'] = base_url if base_url
    exec(*command)
  end

  private

  def parse(args)
    options = {llm: true}
    parser = OptionParser.new do |opts|
      opts.on('--provider NAME', 'Lightpanda provider: openai, openai_compatible, codex, ...') do |value|
        options[:provider] = value
      end
      opts.on('--auth MODE', 'Authentication: auto, api_key or subscription') { |value| options[:auth] = value }
      opts.on('--model NAME', 'Chat model name') { |value| options[:model] = value }
      opts.on('--base-url URL', 'OpenAI-compatible backend URL') { |value| options[:base_url] = value }
      opts.on('--url URL', 'Initial competitor page') { |value| options[:url] = value }
      opts.on('--task TEXT', 'Run one task instead of the interactive agent') { |value| options[:task] = value }
      opts.on('--trace FILE', 'Write a JSON trace, relative to agent.home') { |value| options[:trace] = value }
      opts.on('--save FILE', 'Save the session script, relative to agent.home') { |value| options[:save] = value }
      opts.on('--home DIR', 'Persistent agent home for logins and artifacts') { |value| options[:home] = value }
      opts.on('--api-key-file FILE', 'Read the OpenAI API key from FILE') { |value| options[:api_key_file] = value }
      opts.on('--lightpanda PATH', 'Lightpanda executable') { |value| options[:lightpanda] = value }
      opts.on('--verbosity LEVEL', 'Agent verbosity: low, medium or high') { |value| options[:verbosity] = value }
      opts.on('--effort LEVEL', 'Reasoning effort: null, none, minimal, low, medium, high or xhigh') do |value|
        options[:effort] = value
      end
      opts.on('--list-models', 'List models for the selected provider') { options[:list_models] = true }
      opts.on('--[no-]llm', 'Run the agent REPL without an LLM') { |value| options[:llm] = value }
    end
    parser.parse!(args)
    raise ArgumentError, "Unexpected arguments: #{args.join(' ')}" unless args.empty?
    options
  rescue OptionParser::ParseError => e
    raise ArgumentError, e.message
  end

  def setting(*values)
    values.each do |value|
      next if value.nil?
      text = value.to_s.strip
      return text unless text.empty?
    end
    nil
  end

  def validate_token!(value, label)
    raise "Invalid #{label}: #{value.inspect}" unless value.bytesize <= 256 && TOKEN.match?(value)
  end

  def validate_url!(value, label)
    uri = URI.parse(value)
    unless %w[http https].include?(uri.scheme) && uri.host && !uri.userinfo && uri.fragment.nil? && value.bytesize <= 4096
      raise "Invalid #{label}: #{value.inspect}"
    end
  rescue URI::InvalidURIError
    raise "Invalid #{label}: #{value.inspect}"
  end

  def artifact(value, label)
    if value.start_with?('/') || value.bytesize > 255 || value.split('/').include?('..') || value.include?("\0")
      raise "The agent #{label} must be a relative path inside agent.home"
    end
    value
  end

  def read_key_file!(path)
    value = File.read(File.expand_path(path), encoding: 'UTF-8').strip
    raise "The agent API key file is empty: #{path}" if value.empty? || value.match?(/\s/) || value.include?("\0")
    ENV['OPENAI_API_KEY'] = value
  rescue SystemCallError => e
    raise "Cannot read the agent API key file: #{e.message}"
  end

  def binary(option)
    if option
      path = File.expand_path(option)
      unless File.file?(path) && File.executable?(path)
        raise "Lightpanda is not executable: #{option}"
      end
      return path
    end
    candidates = [ENV['INNTRACE_AGENT_BINARY'], ENV['LIGHTPANDA_BINARY'], ENV['LIGHTPANDA']]
    candidates << File.join(@root, 'third_party/browser/zig-out/bin/lightpanda')
    path = candidates.compact.reject(&:empty?).map { |value| File.expand_path(value) }.find do |value|
      File.file?(value) && File.executable?(value)
    end
    raise 'Lightpanda executable not found; build third_party/browser or pass --lightpanda PATH' unless path
    path
  end
end

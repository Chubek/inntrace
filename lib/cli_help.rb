module CLIHelp
  GROUPS = {
    'setup' => ['Configuration and setup', {
      'init' => ['[FILE]', 'Create InnTRACE.toml from the example without overwriting an existing file.',
                 'FILE defaults to INNTRACE_TOML or InnTRACE.toml in the project root.'],
      'validate' => ['', 'Check survey JSON and named contracts without opening a database or contacting providers.'],
      'providers' => ['', 'List supported survey providers as JSON. No database or credentials are needed.'],
      'migrate' => ['', 'Create or upgrade the SQLite database in place without planning or collecting.',
                    'Stop the collector and back up the database before upgrading.']
    }],
    'interface' => ['Desktop and operator interfaces', {
      'gui' => ['[--db FILE] [--config FILE] [--provider NAME] [--report-provider NAME] ' \
                '[--report-profile NAME] [--refresh SECONDS] [--no-refresh]',
                'Open the optional native desktop client (Glimmer DSL for LibUI).',
                'The window reports through the same read-only CLI JSON commands and does not',
                'require a database or survey configuration to open. Requires the optional GUI',
                'gems and a graphical session; see docs/gui-install.md. Press Ctrl-C in the',
                'terminal or close the window to quit. Closing the GUI never stops a collector.']
    }],
    'survey' => ['Rate and availability collection', {
      'plan' => ['', 'Reconcile the rolling 365-day UTC survey horizon without contacting providers.',
                 'Initializes or migrates the database. Stop any running collector first.'],
      'ingest' => ['[REQUESTS]', 'Run the eight-worker collector for up to REQUESTS reservations, then drain.',
                   'Default: 1; range: 1–1,000,000. Quotas, cooldowns and available work can reduce the count.',
                   'Prints totals by provider, profile and outcome; a non-success outcome exits with status 1.'],
      'work' => ['', 'Collect continuously using the eight-worker pool and the durable SQLite queue.',
                 'Stop with Ctrl-C or SIGTERM; restart to pick up configuration changes.']
    }],
    'diagnostics' => ['Survey diagnostics (read-only JSON)', {
      'status' => ['', 'Show coverage, queue depth, quotas, circuits and worker heartbeats.'],
      'capacity' => ['', 'Estimate request demand and sustainable throughput by provider and for the worker pool.'],
      'attempts' => ['[LIMIT]', 'List recent request reservations and outcomes, newest first.',
                     'Default: 50; range: 1–10,000. Supports the report provider and profile filters.'],
      'presets' => ['', 'List property mappings, profile membership and current-horizon job counts.'],
      'audit' => ['', 'Check database foreign keys, coverage and lease links.',
                  'Inspect the JSON ok and issues fields; a finding does not change the exit status.']
    }],
    'reports' => ['Observation and price reports (read-only JSON)', {
      'observations' => ['PROPERTY ARRIVAL GUESTS NIGHTS', 'Show raw stored observations for one itinerary.',
                         'Prices are whole-stay amounts in minor currency units; cached and fresh samples are identified.'],
      'history' => ['PROPERTY ARRIVAL GUESTS NIGHTS', 'Group successive equal observations for one itinerary.'],
      'changes' => ['PROPERTY ARRIVAL GUESTS NIGHTS', 'Show the initial observation and changes in price, availability or tax.'],
      'nightly' => ['FROM THROUGH GUESTS PROPERTY...', 'Show latest eligible one-night EUR quotes per property and arrival.',
                    'FROM and THROUGH form an inclusive range. Select a provider and profile if multiple streams match.'],
      'query' => ['FROM THROUGH GUESTS NIGHTS PROPERTY...', 'Compare whole-stay EUR quotes with per-arrival P40 and P50.',
                   'Selects P40 when P50 − P40 is strictly below EUR 5; otherwise selects P50.']
    }],
    'competitors' => ['Lightpanda competitor page collection', {
      'competitors-work' => ['', 'Run the four-worker competitor page collector continuously.',
                             'Requires a running Lightpanda daemon. Restart workers to apply edited targets.'],
      'competitors-tick' => ['', 'Process up to four currently eligible page attempts and exit.'],
      'competitors-agent' => ['[OPTIONS]',
                              'Start a Lightpanda agent worker to inspect a page and extend the extraction schema.',
                              'Options: --url, --task, --provider, --model, --base-url, --auth, --api-key-file,',
                              '--trace, --save. Defaults come from [agent] in InnTRACE.toml, then',
                              'INNTRACE_AGENT_* and OPENAI_*.'],
      'competitors-status' => ['', 'Show browser collector targets, cache freshness, pause state and recent attempts.'],
      'competitors-resume' => ['', 'Clear the access pause after resolving its cause and stopping the collector.'],
      'competitors-validate' => ['', 'Check the competitor URL map and stay parameters without opening a database or browsing.']
    }],
    'lookups' => ['External listing lookups', {
      'tripadvisor' => ['LOCATION_ID', 'Fetch Tripadvisor listing identity and address using TRIPADVISOR_KEY.',
                        'Sends one Content API request. LOCATION_ID is a positive integer. No survey data is written.']
    }]
  }.freeze
  COMMANDS = GROUPS.values.map(&:last).reduce({}, :merge).freeze
  FLAGS = %w[--help -h].freeze

  def self.show(topics, out: $stdout)
    colors = !ENV.key?('NO_COLOR') && ENV['TERM'] != 'dumb' && out.tty?
    heading = ->(text) { colors ? "\e[1;36m#{text}\e[0m" : text }
    name = ->(text) { colors ? "\e[1;33m#{text}\e[0m" : text }
    topic, child = topics
    group = GROUPS[topic]
    command = child || topic
    if topics.empty?
      out.puts heading.call('InnTRACE — accommodation price and availability surveys')
      out.puts 'Usage: ruby inntrace.rb COMMAND [ARGS]'
      out.puts '       ruby inntrace.rb help [GROUP [COMMAND] | COMMAND]'
      out.puts
      GROUPS.each do |key, (label, commands)|
        out.puts "#{heading.call(key)} — #{label}"
        commands.each { |item, (_, summary)| out.puts "  #{name.call(item)}  #{summary}" }
        out.puts
      end
      out.puts 'Use `help configuration` for TOML, environment overrides and deployment.'
      out.puts 'Use `COMMAND --help` for arguments and behavior.'
    elsif topics == ['configuration']
      out.puts heading.call('Configuration and deployment')
      out.puts 'Run `ruby inntrace.rb init` to create InnTRACE.toml; INNTRACE_TOML selects another file.'
      out.puts 'Relative TOML paths are relative to that file. Existing environment variables take precedence.'
      out.puts 'Use Python 3.11+ when loading TOML. With no TOML, the original environment-only setup works.'
      out.puts 'INNTRACE_CONFIG selects survey JSON, INNTRACE_CONTRACTS selects extra contract JSON,'
      out.puts 'INNTRACE_DB selects SQLite, and INNTRACE_COMPETITORS selects the browser URL map.'
      out.puts 'The [agent] table configures the Lightpanda debugging worker: provider, auth, model,'
      out.puts 'base_url and its persistent home. OPENAI_API_KEY and OPENAI_BASE_URL are also honored.'
      out.puts 'See `bin/deploy.sh --help` for daemon and MCP settings and `python3 bin/mcp.py --help` for local MCP.'
    elsif group && topics.size == 1
      out.puts "#{heading.call(topic)} — #{group.first}"
      group.last.each { |item, (args, summary)| out.puts "  #{name.call(item)} #{args}".rstrip, "    #{summary}" }
      out.puts "Use `ruby inntrace.rb help #{topic} COMMAND` for details."
    elsif (topics.size == 1 || (topics.size == 2 && group&.last&.key?(child))) && COMMANDS.key?(command)
      args, *details = COMMANDS.fetch(command)
      out.puts "Usage: ruby inntrace.rb #{name.call(command)} #{args}".rstrip
      out.puts '', *details
      out.puts 'Dates are YYYY-MM-DD. GUESTS counts adults (1–50); NIGHTS is 1–90.' if args.include?('GUESTS')
      if GROUPS['reports'].last.key?(command)
        out.puts 'Use INNTRACE_REPORT_PROVIDER and INNTRACE_REPORT_PROFILE to select a stream.'
      end
    elsif topics == ['help']
      out.puts 'Usage: ruby inntrace.rb help [GROUP [COMMAND] | COMMAND]'
      out.puts 'Run without a topic to list groups and commands.'
    else
      raise ArgumentError, "Unknown help topic: #{topics.join(' ')}. Use `ruby inntrace.rb help`."
    end
  end
end

# InnTRACE

InnTRACE continuously surveys competing accommodation properties. It records whole-stay prices and availability for each arrival, adult count, and stay length without replacing older observations. A Ruby coordinator and eight Ruby ingestion workers collect quotes; SQLite is the durable queue, history, and operational ledger. Statistical reports are optional and do not drive ingestion.

```sh
./install.sh                           # local build and install under ~/.local
ruby inntrace.rb help                   # grouped command reference
ruby inntrace.rb help reports query     # arguments and behavior for one command
ruby inntrace.rb init                   # create InnTRACE.toml from the example
bin/deploy.sh --systemd operator@server # install the collectors and MCP control panel
```

See [deployment and MCP](docs/deployment.md) for local CMake and `install.sh` options, SSH or Telnet deployment, SysV init, reverse proxies, dataset maintenance, and TeX82 reports. To build the browser and run the authenticated MCP harness in a container, see [Docker](docs/docker.md).

## Optional desktop GUI

A native desktop client is available for operators who prefer a window over the
command line:

```sh
inntrace gui
# from a repository checkout:
ruby inntrace.rb gui
```

It is built with Ruby and Glimmer DSL for LibUI (not Electron, Qt, or a web
view) and shows Overview, Rates, History, Properties, Operations, and Settings
tabs. Reports still come from the same read-only CLI JSON commands, and closing
the window never stops a collector. The GUI is optional and works only with a
graphical session; every other command remains usable on headless servers.

See the [GUI guide](docs/gui.md) for usage, architecture, headless and security
notes, and [GUI installation](docs/gui-install.md) for the optional gems and
native LibUI setup. Installation is deliberately not required for the
collector, MCP server, or tests.

## Run the offline survey

Use Linux with `/dev/shm` mounted as tmpfs, Ruby 3.1+, and the SQLite 3.38+ CLI with JSON support. The `demo` provider needs no network credentials. Install `bigdecimal` if your Ruby distribution packages it separately. The ten included listings and their prices are synthetic.

```sh
export INNTRACE_DB="$PWD/demo.sqlite3"
ruby test/all.rb
ruby inntrace.rb plan          # no provider calls
ruby inntrace.rb ingest 4      # reserve up to four requests, then drain and exit
ruby inntrace.rb work          # continuous ingestion; stop with Ctrl-C or SIGTERM
```

In another terminal, with the same database setting:

```sh
ruby inntrace.rb status
ruby inntrace.rb capacity
ruby inntrace.rb attempts 20
ruby inntrace.rb audit
ruby inntrace.rb presets
today=$(date -u +%F)
ruby inntrace.rb observations demo-alder "$today" 1 1
ruby inntrace.rb history demo-alder "$today" 1 1
ruby inntrace.rb changes demo-alder "$today" 1 1
ruby inntrace.rb nightly "$today" "$today" 1 demo-alder demo-birch
ruby inntrace.rb query "$today" "$today" 1 1 demo-alder demo-birch
```

`ingest` starts the same eight-worker engine as `work`. It exits when the attempt limit is reached, the UTC day changes, or there is no eligible work other than normal request spacing. It may make fewer requests than specified. `status` reports coverage by provider, profile, property, arrival, adult count, and stay length, along with queue depth, quota use, circuits, and worker heartbeats. `capacity` estimates demand and highlights shortfalls; it does not raise quotas. Reports are read-only and use no provider quota.

## Configure competitors and providers

Copy [`trace.example.json`](trace.example.json) to `trace.json`, edit the property keys, provider listing IDs and profiles, and set `[paths] survey = "trace.json"` in [`InnTRACE.toml`](InnTRACE.toml.example) or set `INNTRACE_CONFIG`. A property key represents a hotel independently of each provider's listing. The same canonical key can have one current listing per configured provider. Arrivals cover today UTC through today + 364 days; defaults are 1–8 adults and 1–7 nights, one room, no children. Checkout may fall beyond the arrival window. Removing property listings or dimensions stops polling them after restart/replan but retains their observations.

`market` is optional per profile and defaults to `nl`. A profile can use a country string such as `"gb"` or an object such as `{"country": "nl", "language": "en"}`. Language is supported only in Google-only and `booking-search`-only profiles and is kept separate in history. Optional named `contracts` extend the built-in provider policy with settings such as quota and retention. See [market profiles and provider contracts](docs/trace-operations.md#market-profiles-and-provider-contracts) for examples and precedence.

The older single-provider configuration still works: `INNTRACE_PROVIDER` (`demo`, `booking-sandbox`, `booking`, `google`, or `booking-search`), `INNTRACE_PROPERTIES` (flat listing map, as in [`properties.example.json`](properties.example.json)), `INNTRACE_MARKET` (default `nl`), `INNTRACE_SPACING`, `INNTRACE_DAILY_REQUESTS`, and `INNTRACE_MONTHLY_REQUESTS`. Without `INNTRACE_DB`, the database defaults to `<provider>.sqlite3` in the project root, or `trace.sqlite3` when `INNTRACE_CONFIG` is set. Use `ruby inntrace.rb migrate` to upgrade an existing file in place, after backing it up. `plan`, `ingest`, and `work` also migrate before writing.

**Do not enable live collection until your provider agreement authorizes competitive rate shopping and historical retention.** Production Booking.com and SerpApi require credentials, explicit daily and monthly caps, and `retention_authorized: true` (or `INNTRACE_RETENTION_AUTHORIZED=yes` in single-provider mode). This is an operator attestation, not a license check. See [Provider contracts and live validation](docs/providers.md) for credential names, known capabilities, and unresolved vendor access.

## Price and history semantics

A one-night quote is a directly observed nightly price; a multi-night quote is an actual whole-stay total, never nightly price × nights. UTC observation time is distinct from arrival and departure. Where available, the upstream collection time and cache classification are kept separately. A failed request or a missing date/listing does not prove that the hotel is unavailable. Confirmed no-offer observations have no amount; failed attempts leave previous observations intact. Amounts are integer minor units with an explicit currency and tax status.

`observations` returns raw normalized history; `changes` reports changes in price, availability, or tax treatment. `history` groups consecutive identical observations within a provider/listing/profile. These commands include cached observations and distinguish them from fresh ones. Use `INNTRACE_REPORT_PROVIDER` and `INNTRACE_REPORT_PROFILE` to narrow history or attempts. `query` and `nightly` retain their existing EUR output and require those filters when more than one EUR stream matches. `query` uses the latest eligible quote per property and arrival; it chooses P40 when P50 − P40 is strictly below EUR 5, otherwise P50. Neither report mixes currencies or provider streams.

See the [user manual](docs/manual.md) for a worked survey, report interpretation, the command reference, and troubleshooting. The [operations guide](docs/trace-operations.md) covers deployment, scheduling, and IPC. See also the [SQL notes](sql/README.md), [test instructions](test/README.md), and [parser fuzzing](docs/fuzzing.md).

## Booking.com competitor pages

The [Lightpanda collector](docs/competitor-browser.md) runs four workers against a sandboxed browser daemon. Copy [`competitors.example.json`](competitors.example.json) to `competitors.json` and use your existing InnTRACE property keys and public hotel URLs. The collector keeps its page cache and structured history in a dedicated SQLite database. `competitors-agent` starts a separate Lightpanda debugging worker; its OpenAI provider, authentication mode, model and backend URL come from `[agent]` in `InnTRACE.toml`, the command line, or `INNTRACE_AGENT_*` and `OPENAI_*` variables.

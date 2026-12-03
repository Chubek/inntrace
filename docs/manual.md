# InnTRACE user manual

InnTRACE collects and keeps a history of accommodation prices and availability. Use it to answer two different questions: **What did the provider quote for this stay?** and **How completely and recently has InnTRACE surveyed the configured properties?** Price reports answer the first; coverage and attempt reports answer the second. InnTRACE does not book rooms, set prices, or guarantee that a recorded offer is still bookable.

- [Run a first survey](#run-a-first-survey)
- [Configure an ongoing survey](#configure-an-ongoing-survey)
- [Read prices and coverage](#read-prices-and-coverage)
- [Command reference](#command-reference)
- [Maintain and troubleshoot a survey](#maintain-and-troubleshoot-a-survey)

## Run a first survey

Run the commands from the repository root on Linux with `/dev/shm` mounted as tmpfs, Ruby 3.1 or later, and a SQLite 3.38 or later command-line program with JSON support. The `demo` provider uses deterministic synthetic prices. It requires no API account or network access.

In a fresh shell, make a temporary survey for one property, one adult, and stays of one or two nights. Setting both environment variables keeps this exercise separate from any existing survey.

```sh
survey_dir=$(mktemp -d)
export INNTRACE_CONFIG="$survey_dir/trace.json"
export INNTRACE_DB="$survey_dir/demo.sqlite3"

cat > "$INNTRACE_CONFIG" <<'JSON'
{
  "properties": {"demo-alder": {"demo": "1001"}},
  "profiles": [{"guests": [1], "nights": [1, 2]}],
  "providers": {"demo": {}}
}
JSON

ruby inntrace.rb plan
ruby inntrace.rb presets
ruby inntrace.rb ingest 2
ruby inntrace.rb attempts 2
```

On an uninterrupted run away from UTC midnight, `presets` shows 730 planned jobs before ingestion (365 arrival dates × one adult count × two stay lengths). `attempts` then shows two successful requests with one observation each. The two-night quote is stored separately from the one-night quote. To inspect them, use the arrival date for the run, normally today's UTC date:

```sh
arrival=$(date -u +%F)
ruby inntrace.rb observations demo-alder "$arrival" 1 1
ruby inntrace.rb observations demo-alder "$arrival" 1 2
ruby inntrace.rb audit
```

The arguments are the **canonical property key**, **arrival date**, **number of adults**, and **number of nights**, in that order. `1 2` means one adult for two nights, not two adults. The checkout date is exclusive. A quote for arrival `2027-05-10` and two nights has departure `2027-05-12`.

To continue collecting, run `ruby inntrace.rb work`. This is a foreground process: stop it with Ctrl-C or send it `SIGTERM`. It stops claiming new work, gives in-flight work a bounded time to finish, and resumes from SQLite next time. Run reports from another shell using the same `INNTRACE_DB`. Do not run `plan`, `ingest`, or a second `work` against that database while the first collector owns it.

## Configure an ongoing survey

### Properties, profiles, and streams

Start with [`trace.example.json`](../trace.example.json) and set `INNTRACE_CONFIG` to your edited JSON file. Set `INNTRACE_DB` explicitly so that changing configurations does not accidentally select a different database. Use an existing writable parent directory on persistent local storage.

- **Property:** a stable name you choose, such as `alder-hotel`. Reports take this key, not an external listing ID. Map each provider to its own listing ID as a JSON string under that key. The same hotel can have different IDs on Booking.com and SerpApi. Removing a mapping stops future collection after a replan; it does not erase history. Do not reuse a stored property key for a different hotel.
- **Itinerary:** a property, arrival date, adult count, and number of nights. The rolling horizon spans today UTC through 364 days from today, inclusive. The default dimensions are 1–8 adults and 1–7 nights, giving 20,440 itineraries per property. Checkout may be beyond the horizon. Quotes are for one room, adults only, in the desktop shopping context.
- **Profile:** a shopper market, currency, selected guest/stay dimensions, refresh policy, and set of providers. Omitting `market` uses `nl`; with the default currency `EUR`, the profile ID is `nl/EUR`. Google-only and `booking-search`-only profiles can also specify a language. Use a new profile ID when changing country, language, or currency. Different profiles can cover the same itineraries without mixing observations.
- **Stream:** one pair of provider and profile. InnTRACE schedules streams separately but shares each provider's request budget across its streams in the database. A single request can fill several jobs: compatible properties can be batched, or an authorized Google Hotels calendar can supply several one-night arrivals. Neither changes the itinerary dimensions being measured.

The collector replans on startup and at UTC day rollover. It fills missing combinations and adds dates at the far end of the window. No configuration is reloaded while `work` is running: stop and restart it after editing the JSON. To inspect a changed plan without sending requests, stop collection and run `plan`, then `capacity` and `audit`.

### Database and configuration selection

| Setting | Meaning |
| --- | --- |
| `INNTRACE_DB` | Path to the survey database. By default: `trace.sqlite3` in the repository root with `INNTRACE_CONFIG` set, or `<provider>.sqlite3` without it. |
| `INNTRACE_CONFIG` | Path to the multi-provider JSON file. When set, its property mappings, profiles, and provider policies replace the single-provider settings below. |
| `INNTRACE_PROVIDER` | Single-provider mode only: `demo` (default), `booking-sandbox`, `booking`, `google`, or `booking-search`. |
| `INNTRACE_PROPERTIES` | Single-provider mode only: path to a flat JSON object of property keys to listing ID strings. Defaults to `properties.example.json` for `demo`, `properties.json` otherwise. |
| `INNTRACE_MARKET` | Single-provider shopper country (default `nl`, in lowercase). That mode quotes in EUR. |
| `INNTRACE_SPACING`, `INNTRACE_DAILY_REQUESTS`, `INNTRACE_MONTHLY_REQUESTS` | Single-provider overrides for minimum seconds between starts, daily request cap, and monthly request cap. |
| `INNTRACE_RETENTION_AUTHORIZED` | Single-provider live-use attestation: `yes` only when your agreement authorizes competitive collection and historical retention. The equivalent JSON option is `retention_authorized: true`. |
| `INNTRACE_REPORT_PROVIDER`, `INNTRACE_REPORT_PROFILE` | Exact-match filters for `observations`, `history`, `changes`, `attempts`, `nightly`, and `query`. They do not change collection or filter `status`, `capacity`, `audit`, or `presets`. |

See the [operations guide](trace-operations.md#configuration-and-deployment) for the full JSON settings, refresh policy and a systemd example. Production `booking`, `google` and `booking-search` require credentials, explicit daily and monthly caps, and the retention attestation. Keep credentials outside JSON. The [provider guide](providers.md) explains how to check your agreement and validate a source. The offline demo neither requires nor tests live credentials. Tripadvisor is a listing lookup, not a pricing source; there are no Lighthouse or RateGain adapters.

## Read prices and coverage

### Choose the right price report

| If you want to see… | Use… | Interpretation |
| --- | --- | --- |
| Every recorded check for an itinerary | `observations` | Shows `observed_at` (when TRACE recorded the check), `upstream_at` if supplied, `cache_state`, `provenance`, `availability`, `tax`, and `amount_minor` with `currency`. Failure and quota events are in `attempts`, not here. |
| How long a quoted state lasted across recorded checks | `history` | Groups consecutive observations with the same amount, availability, and tax treatment within each listing, provider, and profile. The first and last times are check times, not proof that the offer stayed unchanged between checks. |
| The events at which a value changed | `changes` | Includes the first observation and later changes in price, availability or tax. `change_minor` is null if this is the first observation or either of the two consecutive observations has no price. |
| The latest recorded one-night total for each property and arrival | `nightly` | EUR only. A recorded no-offer is not replaced with an older price. Longer stays are excluded. |
| A comparison across properties for one stay length and adult count | `query` | EUR only. Per arrival, interpolates the 40th and 50th percentiles over available property quotes and reports the sample size and oldest included check time. `selected_eur` is P40 if the unrounded P50 − P40 gap is strictly less than EUR 5, otherwise P50. It is not a pricing instruction. |

Prices are integers in minor units: `18500` in EUR is €185.00, not €18,500. A null amount is not a zero-price offer. `available` means a qualifying price was returned; `unavailable` is a qualifying no-offer result, not a claim about all channels or all room types. Missing results and transport failures do not produce no-offer observations. A one-night quote measures one night directly. A multi-night total measures the entire stay; it does not identify what was charged for each individual night.

`observations` and `changes` include cached samples in collection order. A cached sample observed today can have an older source timestamp than a sample observed yesterday. `nightly` and `query` prefer known source evidence and use the newer source time when available, rather than automatically taking the most recently received payload. They can still show stale prices and are not restricted to the active horizon. Inspect `status` and the underlying `observations` before using them where freshness matters. The formatted `*_utc` fields are UTC; numeric observation and attempt timestamps are Unix seconds unless the name ends in `_ms`.

For `nightly` and `query`, select a provider and profile if more than one historical or active EUR stream matches. Set the filters for one command to avoid affecting later reports:

```sh
INNTRACE_REPORT_PROVIDER=demo INNTRACE_REPORT_PROFILE=nl/EUR \
  ruby inntrace.rb query "$arrival" "$arrival" 1 2 demo-alder
```

### Track progress and diagnose gaps

Start with `status`. Its `coverage` rows describe the same jobs at several levels: a stream total and breakdowns by property, arrival, adult count (`occupancy`), and stay length. Do **not** sum across those dimensions: a single job appears in each breakdown. `observed` includes no-offer results, and `last_available` / `last_unavailable` describe stored last-known availability even when a job is currently stale or failed. A coverage bucket uses these mutually exclusive current states:

| State | Meaning |
| --- | --- |
| `unseen` | No observation and no outstanding failure is recorded. |
| `available` | The current, non-stale observation contains a price. |
| `unavailable` | The current, non-stale check reported no qualifying offer. |
| `unsupported` | Outside the configured provider limits, or the latest observation explicitly marked it unsupported. |
| `stale` | An observation exists, but its freshness deadline has passed or its source freshness could not be established. |
| `failed` | An outstanding collection failure is recorded. An older usable observation may still be in history. |

`queued` counts due, unleased jobs within configured provider limits, not necessarily jobs that can start now. `leased` counts jobs attached to active request reservations; one request can lease several jobs. Inspect the provider's `daily_used_current`, `monthly_used_current`, and `circuit` beside these totals. A budget may be exhausted, or the circuit may be `open` (cooldown) or `half_open` (only one probe may run). Use `attempts` to distinguish a complete response (`success`), one missing results (`partial`), a failed or deferred request (`error`), and interrupted or lost work (`abandoned`). A null `started_at_ms` means no start was reported, not proof that a crashed worker never contacted the provider.

Use `capacity` before expanding a survey. Compare `target_requests_per_day` with `sustainable_requests_per_day_upper_bound` for each provider, then check `worker_pool` for combined pressure. Estimates assume favorable batching and the configured request duration. If capacity falls short, narrow the property or itinerary scope or lengthen refresh intervals; increase quotas only when authorized. Neither `plan` nor `capacity` verifies provider billing or changes account limits.

## Command reference

Invoke commands as `ruby inntrace.rb COMMAND`. Use `YYYY-MM-DD` for dates, integer adult and night counts, and canonical property keys (quote keys containing spaces). `FROM` and `THROUGH` are inclusive arrival dates. Report commands read SQLite without issuing provider requests. JSON reports use standard output; diagnostics and capacity warnings go to standard error.

Run `ruby inntrace.rb help` for all command groups, `ruby inntrace.rb help reports` for a group, or `ruby inntrace.rb query --help` for one command. Help uses color in a terminal; set `NO_COLOR` to disable it.

| Command | Arguments | Behavior |
| --- | --- | --- |
| `init` | `[FILE]` | Create `InnTRACE.toml` from the example. The path defaults to `INNTRACE_TOML` or the project root. Refuses to overwrite a file. |
| `validate` | None | Validate the survey JSON and external contracts without opening the database or contacting providers. |
| `providers` | None | List supported collection provider names. No database or credentials needed. |
| `plan` | None | Initialize or migrate if needed, reconcile the active horizon and report its end date. No provider requests. |
| `ingest` | `[REQUESTS]` | Start the eight-worker collector for up to this many reservations (default 1; valid range 1–1,000,000). Drain and print totals grouped by provider, profile and outcome. May reserve fewer requests because of the day boundary, quota, cooldown or available work. Exits with status 1 if any reported outcome is not `success`; an empty result can be a successful run. |
| `work` | None | Collect continuously, waiting for work, quota, or cooldown as needed. Stop with Ctrl-C or `SIGTERM`; restart to resume. |
| `migrate` | None | Create or upgrade the selected database to the current schema. Does not read survey configuration or plan work. |
| `status` | None | Show coverage, worker health, current run, provider controls, 24-hour attempt totals and capacity estimates. |
| `capacity` | None | Estimate initial effort and sustainable refresh from the stored plan. |
| `attempts` | `[LIMIT]` | Show newest reservations first (default 50, up to 10,000). |
| `presets` | None | List provider mappings and profile membership, including inactive mappings, with counts for the current horizon. |
| `audit` | None | Report foreign-key, coverage, and lease-link checks. For automation, check JSON `ok` and `issues`; an issue does not itself cause a nonzero exit. |
| `observations` | `PROPERTY ARRIVAL GUESTS NIGHTS` | Show recorded observations for one itinerary. |
| `history` | `PROPERTY ARRIVAL GUESTS NIGHTS` | Group successive equal observations for one itinerary. |
| `changes` | `PROPERTY ARRIVAL GUESTS NIGHTS` | List initial and changed observations for one itinerary. |
| `nightly` | `FROM THROUGH GUESTS PROPERTY...` | Show latest available one-night EUR totals in the chosen stream. |
| `query` | `FROM THROUGH GUESTS NIGHTS PROPERTY...` | Show per-arrival EUR percentile summaries in the chosen stream. |
| `tripadvisor` | `LOCATION_ID` | Fetch listing identity and address via the Content API using `TRIPADVISOR_KEY`. Sends a network request; does not collect prices or update the survey. |

See [competitor commands](competitor-browser.md) and [deployment and MCP](deployment.md) for service management, dataset editing, and TeX reports.

## Maintain and troubleshoot a survey

### Upgrade or back up a database

Stop the collector before the first upgrade, confirm that `INNTRACE_DB` is the intended file, and make a backup with SQLite's `.backup` command (or backup API). Do not copy just the main database file while a writer is active; recent commits can be in the WAL. Then run:

```sh
ruby inntrace.rb migrate
ruby inntrace.rb plan
ruby inntrace.rb audit
```

`migrate` preserves legacy observations and does not reconstruct request history that was never recorded. Check remaining live account quota before resuming: the legacy database cannot supply a full monthly usage history. Never point a legacy writer at the migrated database. See [schema and migration](../sql/README.md) for what is imported and how legacy prices are labeled.

### Common symptoms

| Symptom | What to check |
| --- | --- |
| `Database does not exist` | Check `INNTRACE_DB` in the current shell. If this is a new survey, run `plan` before requesting reports. |
| `Invalid survey configuration JSON` or a configuration-field error | Check `INNTRACE_CONFIG`, the top-level `providers`, `properties`, and `profiles` objects, and the contract and listing IDs. JSON must be UTF-8; identifiers must not contain control characters. A missing `providers` or `properties` key is a configuration error, not an empty survey. |
| `Invalid competitor configuration JSON`, `Invalid competitor property key`, or `Invalid hotel URL` | Check `competitors.json` and the URL scheme, host, `/hotel/<country>/<slug>.html` path, and stay query parameters. Live mode accepts only `https://www.booking.com` or `https://booking.com` on port 443; fixture mode accepts only the loopback fixture port. |
| `Another TRACE coordinator owns this database` | Keep one writer per database. Stop the existing coordinator and let it reap workers before retrying. Do not delete the lock file. Read-only reports do not take this coordinator lock. |
| `/dev/shm` or mailbox permission error | Confirm the tmpfs mount and that `/dev/shm/inntrace` is owned by the service user with mode `0700`. Do not make it world-writable. See [deployment and IPC](trace-operations.md). |
| No new attempts despite a growing queue | Check the current run and worker heartbeat timestamps, then provider quota and circuit state. `ingest` does not wait through a provider cooldown or quota reset; `work` does. |
| Repeated `partial` or `invalid_response` outcomes | Check listing mappings, account/endpoint access, and returned dates, occupancy, currency and tax fields using the authorized [live smoke test](providers.md#live-smoke-test). A calendar gap can trigger a direct one-night detail request. Do not reinterpret a failed check as no availability. |
| Empty history or comparison output | Check the database, property key, arrival, adult count, nights, and report filters. A job may be unseen or a request may have failed; an observed no-offer appears in history but not in `nightly` or `query`. |
| `Select one EUR stream…` | Set `INNTRACE_REPORT_PROVIDER` and `INNTRACE_REPORT_PROFILE` for the report. An inactive historical stream can still match. |
| `audit` reports missing itinerary combinations | Confirm the service has planned the current UTC day. Stop the writer, run `plan` with the intended configuration, then rerun `audit`. Investigate foreign-key or lease-link findings separately. |
| A worker repeatedly restarts after a protocol failure | Check `/dev/shm/inntrace` ownership and mode, free space, and that all coordinator and worker processes are from the same build. An empty or undecodable message is discarded and the worker is restarted automatically; repeated occurrences indicate a corrupted mailbox or a version mismatch, not provider data. |

For ongoing operation, monitor disk growth as well as worker and provider health. SQLite history is retained; the shared-memory mailbox directory is not a backup. See [TRACE operations](trace-operations.md) for recovery, deployment, and the IPC protocol, and [offline verification](../test/README.md) for the test suite. Configuration, provider, IPC, and competitor parsers also have libFuzzer targets and regression coverage; see [fuzzing the parsers](fuzzing.md).

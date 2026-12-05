# InnTRACE desktop GUI — architecture and worker interfaces

This document is the coordination contract for the native Glimmer DSL for LibUI
desktop client. It is deliberately written before the implementation so five
parallel workers can work on exclusive files without inventing incompatible
interfaces. The shipped user documentation is `docs/gui.md`; installation
details are in `docs/gui-install.md`.

## Non-negotiable constraints

- The GUI is Ruby plus [Glimmer DSL for LibUI](https://github.com/AndyObtiva/glimmer-dsl-libui).
  Do not add Electron, Qt, a browser, a web server, or a web view.
- `inntrace gui` is the launcher. `lib/gui.rb` is the only GUI entry point.
- All GUI code lives below `lib/gui/` (plus `lib/gui.rb`).
- GUI gems and `libui` must be loaded lazily. Requiring `lib/gui` or running any
  existing CLI command must work on a headless machine without the gems.
- Existing CLI, MCP, ingestion, reporting, deployment, service, and SQLite
  behaviour must be preserved. Do not rewrite report SQL or provider logic.
- GUI reports call the existing CLI through `Open3` with an argument array and
  parse JSON. The GUI never opens the survey database read-write except through
  the existing collector/CLI or the read-only helpers explicitly named here.
- No network collection starts without an explicit user action and the normal
  authorization/quota checks in the existing code.

## File ownership

Only the owner edits a file. If another worker needs a change in a file it does
not own, it reports the request to Worker 1 during integration instead of
editing it.

| Owner | Exclusive files |
| --- | --- |
| Worker 1 | `inntrace.rb`, `lib/cli_help.rb`, `lib/gui.rb`, `lib/gui/application.rb`, `lib/gui/backend.rb`, `lib/gui/state.rb`, `test/gui_worker1_check.rb`, `test/gui_integration_check.rb`, `test/gui_all.rb`, `docs/gui.md`, `README.md` |
| Worker 2 | `lib/gui/overview.rb`, `lib/gui/overview_components.rb`, `test/gui_worker2_check.rb` |
| Worker 3 | `lib/gui/rates.rb`, `lib/gui/history.rb`, `lib/gui/charts.rb`, `lib/gui/report_export.rb`, `test/gui_worker3_check.rb` |
| Worker 4 | `lib/gui/collector.rb`, `lib/gui/operations.rb`, `lib/gui/service_control.rb`, `test/gui_worker4_check.rb` |
| Worker 5 | `lib/gui/properties.rb`, `lib/gui/settings.rb`, `lib/gui/config_editor.rb`, `install.sh`, `Install.ps1`, `CMakeLists.txt`, `.gitmodules`, `docs/gui-install.md`, `test/gui_worker5_check.rb` |

The coordinator owns this file. Test fixtures are created under `Dir.mktmpdir`
and must not be committed as databases, logs, or generated reports.

## Runtime layering

```
inntrace.rb
  -> command == "gui"
  -> require_relative "lib/gui"                 # no Glimmer yet
  -> InnTRACE::GUI.launch(options)              # loads Glimmer only here
       -> lib/gui/application.rb
            -> lib/gui/state.rb                 # pure Ruby
            -> lib/gui/backend.rb               # pure Ruby + Open3/JSON
            -> lib/gui/overview.rb              # Glimmer views
            -> lib/gui/rates.rb
            -> lib/gui/history.rb
            -> lib/gui/properties.rb
            -> lib/gui/operations.rb
            -> lib/gui/settings.rb
```

`lib/gui.rb` must provide a `DependencyError` with an actionable message when
`glimmer-dsl-libui` or the native `libui` library is unavailable. It must not
print a stack trace for that ordinary case.

## Worker 1 public interface

### `InnTRACE::GUI` (`lib/gui.rb`)

```ruby
InnTRACE::GUI.available?                     # boolean, must not raise
InnTRACE::GUI.launch(options = {})           # blocks; returns nil or raises DependencyError
InnTRACE::GUI::DependencyError < StandardError
InnTRACE::GUI::Error < StandardError
```

`options` keys (all optional; symbols):

- `:db` / `"db"` — explicit SQLite path.
- `:config` — explicit survey JSON path.
- `:provider` — collection provider name.
- `:report_provider` / `:report_profile` — report stream filters.
- `:refresh_seconds` — dashboard refresh interval, integer 5..3600.
- `:no_refresh` — disable periodic refresh.
- `:root` — application root (defaults to the repository/installed root).

Unknown options are ignored by `launch` after a concise warning. CLI parsing is
Worker 1's responsibility; `inntrace.rb` may pass the raw remaining `args` to a
small parser in `lib/gui.rb`.

### `InnTRACE::GUI::State` (`lib/gui/state.rb`)

Pure Ruby; no Glimmer, no LibUI. Public API used by every tab:

```ruby
state = InnTRACE::GUI::State.new(root: root, env: ENV, options: {})
state.root                 # String
state.db_path              # String, default resolution mirrors inntrace.rb
state.config_path          # String or nil
state.provider             # String, collection provider (default "demo")
state.report_provider      # String or nil
state.report_profile       # String or nil
state.refresh_seconds      # Integer, default 30
state.auto_refresh         # true/false
state.status_message       # String
state.last_error           # String or nil
state.db_path = path       # validated/normalised
state.config_path = path
state.provider = name
state.report_provider = name
state.report_profile = name
state.refresh_seconds = n
state.auto_refresh = bool
state.banner               # Array<String> of non-fatal environment warnings
state.db_exists?           # boolean
state.database_path        # alias of db_path
state.to_h                 # plain Hash for diagnostics/tests
state.env_overrides        # Hash<String,String|nil> used by Backend
state.select_stream(provider, profile)  # sets report filters; returns self
```

Default database path resolution must match `inntrace.rb`: if
`INNTRACE_DB` is set use it; otherwise `trace.sqlite3` when `INNTRACE_CONFIG`
is set; otherwise `<provider>.sqlite3` under `root`.

`env_overrides` contains at minimum `INNTRACE_DB`, `INNTRACE_PROVIDER`,
`INNTRACE_CONFIG` (nil removes it), `INNTRACE_REPORT_PROVIDER`,
`INNTRACE_REPORT_PROFILE`. It must preserve every other parent environment
variable when passed to `Open3`.

### `InnTRACE::GUI::Backend` (`lib/gui/backend.rb`)

Pure Ruby; no Glimmer. Reuses the existing CLI as the reporting engine.

```ruby
backend = InnTRACE::GUI::Backend.new(root: root, state: state,
                                     timeout: 30, max_output: 4 * 1024 * 1024,
                                     ruby: RbConfig.ruby)
backend.run("status")                          # synchronous
backend.run("query", from, through, guests, nights, *properties,
            timeout: 45, env: {"INNTRACE_REPORT_PROVIDER" => "demo"})
backend.async("status", timeout: 30) { |result| ... } # returns Thread
backend.command_available?("nightly")          # boolean
backend.db_exists?
backend.streams                                # Array<Hash> provider/profile rows
backend.property_keys                         # Array<String>
backend.providers                             # Array<Hash> from `providers` CLI
backend.refresh_metadata                       # reload streams/properties
```

`Result` is a value object with: `ok` (boolean), `ok?`, `command` (String),
`argv` (Array<String>), `data` (parsed JSON or nil), `error` (String or nil),
`stderr` (String), `duration` (Float seconds), `exit_status` (Integer or nil),
`truncated` (boolean), and `raw` (bounded stdout String).

Rules:

- Invoke `RbConfig.ruby`, `<root>/inntrace.rb`, the command and its arguments as
  separate array elements. Never use a shell string.
- Merge `state.env_overrides` with the caller's `env:` and parent `ENV`.
- Set `chdir: root`, use a clean, bounded read loop, close stdin, and terminate
  the child process group on timeout. Default timeout 30 seconds.
- Limit stdout to `max_output` bytes and stderr to 512 KiB. Mark `truncated` and
  fail cleanly rather than growing without bound.
- Parse stdout as JSON on success. Nonzero exit, timeout, missing database,
  malformed JSON, and output overflow all return a structured failed `Result`;
  they must not raise across an async thread boundary.
- `async` must never block the caller and must invoke the callback exactly once.
  Callers are responsible for marshalling the callback using `app.post`.
- `streams` and `property_keys` may use a read-only `TraceStore` connection or
  the `presets` CLI output; they must not write. Never open a second writable
  connection while the collector runs.
- Whitelist read-only commands only: `status`, `capacity`, `attempts`, `audit`,
  `presets`, `query`, `nightly`, `history`, `changes`, `observations`,
  `providers`, `validate`, `competitors-status`. `competitors-resume` is allowed
  only with an explicit `allow_write: true` argument from Operations.

### `InnTRACE::GUI::Application` (`lib/gui/application.rb`)

The only file allowed to `require "glimmer-dsl-libui"`. Public helpers used by
the four tab workers:

```ruby
app = InnTRACE::GUI::Application.new(root:, state:, backend:)
app.run                                        # builds window, runs LibUI main loop
app.backend                                    # InnTRACE::GUI::Backend
app.state                                      # InnTRACE::GUI::State
app.root                                       # String
app.post { ... }                               # Glimmer::LibUI.queue_main; inline if not running
app.request(key, command, *args, timeout: 30) { |result| ... }
                                               # false if key already in flight, true otherwise
app.in_flight?(key)                            # boolean
app.notify(message, error: false)              # status bar + optional message box on error
app.select_stream(provider, profile)           # state update + notify all views
app.streams                                    # backend.streams
app.on_stream_change { |provider, profile| }   # register callback; views may use it
app.add_cleanup { ... }                        # run on window close, bounded
app.refresh_all                                # ask every view to refresh if loaded
app.view(name)                                 # :overview, :rates, ... or nil
```

`app.request` is the standard non-overlapping async pattern. It stores one
in-flight flag per key, runs `backend.async`, then inside `app.post` clears the
flag and yields the `Result`. A second request with the same key is ignored.
Views must use distinct keys (for example `:overview_status`).

`Application#run` must:

- Build a resizable main window titled `InnTRACE`, defaulting to 1200×800
  (native diagnostic tables impose a minimum around 1290×740), with menus
  (File, View, Help), a status bar, and exactly six tabs.
- Instantiate the six views in this order: `OverviewView`, `RatesView`,
  `HistoryView`, `PropertiesView`, `OperationsView`, `SettingsView`.
- Guard each view with a clear inline error if its file is missing during
  parallel development; that guard must disappear naturally when all files are
  present.
- Marshal every async update with `post`/`backend.async`+`app.post`.
- On close: run cleanups, stop timers, and leave any collector process running.
  Never send TERM to a collector just because the GUI window closed.
- Rescue UI construction errors, log them, and show a message box instead of
  crashing the process.

### View protocol (Workers 2–5)

Each view is a normal Ruby class in `InnTRACE::GUI` with this shape:

```ruby
class OverviewView
  include Glimmer

  def initialize(app)
    @app = app
  end

  def render       # called inside a tab_item block; creates widgets, returns nil
  end

  def refresh!     # optional; schedules async work through @app.request
  end

  def stop         # optional; cancel timers, unsubscribe callbacks
  end
end
```

Because `include Glimmer` uses the active Glimmer parent, `render` must only
create a single container (typically `vertical_box` or `grid`) at its root so
the application can place it in the tab. Do not create a nested `window`.
Views must not require `glimmer-dsl-libui` in a pure module that the CLI loads
before `launch`; only view files may do so.

### `inntrace.rb` and `lib/cli_help.rb`

- Add `gui` to the command help, preferably in a new `interface` group:
  `gui [--db FILE] [--config FILE] [--provider NAME] [--report-provider NAME] [--report-profile NAME] [--refresh SECONDS] [--no-refresh]`.
- `gui --help` prints arguments and behavior without loading Glimmer.
- Dispatch only for `command == "gui"`; leave every existing branch untouched.
- `gui` must not require a database or survey configuration before opening the
  window. It may load TOML/environment defaults using the existing
  `inntrace_config.py` path, but must not abort when they are absent.
- On a missing GUI dependency, print `InnTRACE GUI unavailable: ...` to stderr
  and exit 1 with an installation hint.
- `gui` must work from the generated installed launcher, not only from the repo
  root. Resolve `ROOT`/`__dir__` correctly.

## Tab responsibilities

### Worker 2 — Overview

`lib/gui/overview.rb` (+ `overview_components.rb`) consumes `status`,
`capacity`, `attempts`, and `audit` output. It must show:

- Coverage summary by stream and dimension (`stream`, `property`, `arrival`,
  `occupancy`, `stay_length`), clearly warning that buckets are not additive.
- Survey coverage, observed itineraries, stale observations, queue depth, leased
  jobs, failed jobs, and last run outcome.
- Provider quota use (daily/monthly), circuit state (`closed`, `half_open`,
  `open`), in-flight requests, throughput from `last_24h_attempts`, and capacity
  shortfalls from both provider and worker-pool estimates.
- All eight worker slots with state, heartbeat age, restarts, and a clear
  stale/never-started marker. Never assume all eight rows exist; fill missing
  slots explicitly.
- Progress indicators and a diagnostic table for recent attempts and audit
  issues. Missing DB, old schema, inactive collectors, and empty data must show
  guidance, not an exception.
- Periodic refresh through `app.request`, default interval from `state`, no
  overlapping requests, and a visible last-updated timestamp.

### Worker 3 — Rates, history, charts, export

`lib/gui/rates.rb`, `lib/gui/history.rb`, `lib/gui/charts.rb`,
`lib/gui/report_export.rb`:

- Selectors: arrival range (date fields), adult count, stay length, property
  multi-select or comma-separated list, provider, and profile. Populate choices
  from `app.streams` / `app.backend.property_keys`; never hard-code demo keys.
- Rates: run `query` and `nightly`; sortable tables; P40, P50, selected rate,
  availability counts, currency, tax, property, arrival, sample size, and
  oldest source time. Make it explicit when a property has no observation, a
  confirmed no-offer, a cached quote, or a failed request. Never treat a missing
  row as unavailability.
- History: run `history`, `changes`, `observations`; table of groups/changes and
  a chart of individual nightly prices and historical changes. Preserve the
  whole-stay versus nightly distinction in labels.
- Charts: custom LibUI `area` line charts with readable axes, grid lines,
  legends, currency-aware formatting, and an empty state. No image/web charts.
  Handle one point, identical values, nulls, and large ranges without dividing
  by zero.
- CSV export using Ruby's standard `csv` library, atomic writes, and a file
  dialog where available. Export exactly the displayed rows plus headers.
- TeX82: reuse `bin/TeX82.c`/`bin/tex82` if present (or the existing MCP
  `tex_source`/`tex_dvi` logic where practical) to export a plain-TeX report and
  optionally a DVI. Report a clear message when the engine or fonts are absent;
  do not make TeX a hard dependency.
- All output must retain currency boundaries and never mix currencies or
  provider/profile streams. Use the existing `INNTRACE_REPORT_PROVIDER` /
  `INNTRACE_REPORT_PROFILE` filters through the backend.

### Worker 4 — Collector and operations

`lib/gui/collector.rb`, `lib/gui/operations.rb`, `lib/gui/service_control.rb`:

- Local collector controls: start `work`, start bounded `ingest N`, graceful
  stop (TERM then bounded KILL), restart, and status. Use `Process.spawn` with
  an argument array, `chdir: app.root`, `pgroup: true`, log redirection, and
  `Process.detach` or a waiter that does not block the UI.
- Closing the GUI must not stop an independently running collector. Reopening
  the GUI must detect and attach to it for status/log display.
- Prevent duplicate collectors: verify the PID registry, process command line,
  and the existing `<db>.lock` coordinator lock before spawning. Never delete a
  lock file or bypass `TraceStore.with_coordinator_lock`.
- Reap children, detect crashes, verify PIDs (protect against reuse), stream
  bounded logs into a read-only text view, and keep log files out of the repo.
- Reuse `lib/inntrace_services.py` for deployed systemd/SysV status and
  start/stop/restart. Do not invent a second service manager. Report missing
  sudo/service manager as unavailable rather than hanging.
- Lightpanda: show `competitors-status` (targets, cache freshness, pause state,
  recent attempts) and allow `competitors-resume` only after explicit
  confirmation. Do not bypass daily caps, spacing, URL validation, or the
  retention attestation.
- Controls must be disabled/clearly explained when the DB is missing, the
  config is invalid, or the process is not verified.

### Worker 5 — Properties, settings, packaging

`lib/gui/properties.rb`, `lib/gui/settings.rb`, `lib/gui/config_editor.rb`:

- CRUD for canonical properties, provider-to-listing mappings, survey profiles,
  and competitor targets. Edit the configured survey JSON (`INNTRACE_CONFIG` or
  `trace.json`), legacy `properties.json`, and `competitors.json`.
- Validate proposed JSON with the existing `validate` / `competitors-validate`
  commands before replacing the file. Preserve unknown fields. For TOML, edit
  known scalar/table values while retaining unknown lines and comments where
  feasible; never silently reorder or discard unrelated configuration.
- Environment-variable precedence must stay intact: do not write environment
  values into files, and do not override an existing `INNTRACE_*` variable.
- Atomic writes: temp file in the same directory, `fsync`, `File.rename`, no
  symlink following, preserve restrictive mode, create a timestamped backup,
  and keep credentials masked. Refuse to display or write secret values.
- Settings tab: database/config/provider/profile selectors, refresh interval,
  auto-refresh toggle, GUI dependency diagnostics, database schema/status, and
  links to documentation. Provide structured editors for `InnTRACE.toml`,
  survey JSON, contracts, and relevant settings.
- Packaging: add optional `--gui` to `install.sh` and `-Gui` to `Install.ps1`,
  and `INNTRACE_INSTALL_GUI` (default OFF) to CMake. Resolve the
  `third_party/LibUI` git entry by adding it to `.gitmodules`, make the
  installer initialise/install the local LibUI gem reproducibly, and document
  exactly which gems/native libraries are needed on each platform. Installation
  must remain optional and must not break headless deployments.
- `docs/gui-install.md` must document reproducible offline/online install,
  headless behaviour, and troubleshooting. Do not use Electron/Qt/web.

## Testing requirements

- Every worker adds a self-contained `test/gui_workerN_check.rb` that a plain
  `ruby test/gui_workerN_check.rb` can run. Use `Dir.mktmpdir`, synthetic
  fixtures, and the offline `demo` provider. No network, no credentials.
- Pure modules (state, backend, collector, config editor) must be tested without
  loading Glimmer. View files may be syntax-checked with `ruby -c`; real widget
  tests must skip cleanly when `glimmer-dsl-libui` or a display is unavailable.
- Worker 1 owns `test/gui_all.rb` (runs the five worker checks and the existing
  `test/all.rb`) and `test/gui_integration_check.rb` (CLI dispatch, lazy load,
  lifecycle, six tabs, status bar, no-collector-kill-on-close, backend
  timeouts/output bounds). All tests must pass locally before delivery.
- Do not weaken or modify existing tests to hide regressions.

## Error and data semantics

- A missing observation is not a confirmed no-offer. Only an explicit
  `unavailable` observation means no qualifying offer.
- Prices are integer minor units. Format with the profile currency; never mix
  currencies or provider/profile streams.
- Whole-stay totals are never divided into nightly prices.
- Fresh, cached, stale, and failed data must be visually distinct.
- All writes (configuration, CSV, logs, PID registry) go through atomic,
  permission-preserving helpers where applicable.

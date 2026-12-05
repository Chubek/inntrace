# InnTRACE desktop GUI

InnTRACE ships an optional native desktop client built with Ruby and
[Glimmer DSL for LibUI](https://github.com/AndyObtiva/glimmer-dsl-libui). It is
not Electron, Qt, a browser, or a web application. The command-line collector,
MCP server, providers, SQLite schema, and report SQL are unchanged.

Installation is optional and platform-specific. See
[GUI installation](gui-install.md) for the exact gems, native LibUI library,
offline install, packaging flags, headless deployment behaviour, and
troubleshooting. This page covers using the client and its design limits.

## Start the client

```sh
inntrace gui
# from a repository checkout:
ruby inntrace.rb gui
```

The GUI does not require a database or survey configuration to open. It starts
with the same defaults as the CLI and shows guidance when data is missing.

```text
gui [--db FILE] [--config FILE] [--provider NAME]
    [--report-provider NAME] [--report-profile NAME]
    [--refresh SECONDS] [--no-refresh]
```

| Option | Meaning |
| --- | --- |
| `--db FILE` | SQLite survey database. Defaults to `INNTRACE_DB`, then `trace.sqlite3` when `INNTRACE_CONFIG` is set, otherwise `<provider>.sqlite3` under the application root. |
| `--config FILE` | Survey JSON configuration. Defaults to `INNTRACE_CONFIG`. It may be absent for legacy/demo use. |
| `--provider NAME` | Collection provider stream shown by the client. Default `demo`. |
| `--report-provider NAME` | Report stream provider filter. Defaults to `INNTRACE_REPORT_PROVIDER`. |
| `--report-profile NAME` | Report stream profile filter. Defaults to `INNTRACE_REPORT_PROFILE`. |
| `--refresh SECONDS` | Periodic refresh interval, 5–3600 seconds. Default 30. |
| `--no-refresh` | Disable periodic refresh; menus and tabs still refresh on demand. |

`gui --help` prints this usage without loading Glimmer or opening a window.
Environment variables and `InnTRACE.toml` are loaded with the same precedence
as the rest of the CLI; existing `INNTRACE_*` values are never overwritten.

## What the window contains

The resizable main window is titled **InnTRACE**. Its requested default size is
about 1200×800. The wide native LibUI diagnostic tables may impose a minimum
width around 1290px, so the window can open wider than the requested default;
the extra height keeps the bottom status bar visible. Resize the window as
needed on smaller displays. The window has File, View, and Help menus, a bottom
status bar, and exactly six tabs:

1. **Overview** — coverage by stream and dimension, queue and lease health,
   provider quota/circuit state, worker slots, capacity shortfalls, and recent
   attempts/audit findings.
2. **Rates** — whole-stay queries and one-night nightly quotes, with explicit
   P40/P50/selected-rate columns and currency boundaries.
3. **History** — grouped observation history, changes, raw observations, and a
   native LibUI line chart.
4. **Properties** — canonical properties, provider-to-listing mappings, survey
   profiles, and competitor targets.
5. **Operations** — local collector controls, service status, and the
   Lightpanda competitor browser controls.
6. **Settings** — database/config/provider selectors, refresh interval,
   auto-refresh, dependency diagnostics, and structured configuration editors.

Menus provide Refresh, Auto-refresh, Open Database, Open Configuration, Quit,
About, and Shortcuts. File dialogs select a database or configuration without
typing a path in the window.

Closing the GUI runs registered cleanup callbacks, stops GUI timers, and
detaches. It **never stops a collector process**. A collector started from the
Operations tab (or from a terminal) keeps running; reopening the GUI detects it
for status and log display.

## Architecture summary

```text
inntrace.rb (command == "gui")
  -> lib/gui.rb                    lazy entry point, argument parsing
  -> lib/gui/application.rb        only file that requires glimmer-dsl-libui
  -> lib/gui/state.rb              pure Ruby state and defaults
  -> lib/gui/backend.rb            Open3 + JSON adapter for the existing CLI
  -> lib/gui/{overview,rates,history,properties,operations,settings}.rb
```

- **No reporting logic is duplicated.** The backend runs
  `RbConfig.ruby <root>/inntrace.rb <command> ...` with an argument array,
  `chdir` set to the application root, `stdin` closed, and the normal
  environment plus `INNTRACE_*` stream filters. There is no shell string, so
  property names, dates, and paths cannot inject commands.
- **Read-only by default.** The whitelist is `status`, `capacity`, `attempts`,
  `audit`, `presets`, `query`, `nightly`, `history`, `changes`, `observations`,
  `providers`, `validate`, `competitors-status`, and
  `competitors-validate`. `competitors-resume` is allowed only after an
  explicit `allow_write: true` confirmation in Operations.
- **Bounded subprocesses.** Stdout is capped at 4 MiB and stderr at 512 KiB.
  The default timeout is 30 seconds; on timeout the child process group is
  terminated (TERM, then bounded KILL). Overflow, nonzero exit, missing
  database, and malformed JSON return a structured failed result instead of
  raising across a thread boundary.
- **Async without overlapping work.** Each view uses distinct request keys.
  `app.request` ignores a duplicate key while its first request is in flight,
  runs the backend on a thread, and marshals the result back through
  `Glimmer::LibUI.queue_main`.
- **Pure modules are testable headlessly.** `lib/gui`, `state.rb`, and
  `backend.rb` do not require Glimmer or LibUI. Requiring `lib/gui` loads none
  of the GUI stack; only `InnTRACE::GUI.launch` loads
  `lib/gui/application.rb`.
- **State defaults mirror `inntrace.rb`.** `INNTRACE_DB` wins; otherwise
  `trace.sqlite3` is used when `INNTRACE_CONFIG` is set; otherwise
  `<provider>.sqlite3` under the root. `state.env_overrides` supplies
  `INNTRACE_DB`, `INNTRACE_PROVIDER`, `INNTRACE_CONFIG`,
  `INNTRACE_REPORT_PROVIDER`, and `INNTRACE_REPORT_PROFILE`; all other parent
  environment variables are inherited.
- **Local state files.** GUI logs and backups use
  `$XDG_STATE_HOME/inntrace` (or `~/.local/state/inntrace`) with `logs/` and
  `backups/` subdirectories. They never live in the repository.

## Data semantics preserved

- Amounts remain integer minor units with an explicit currency and tax status.
  The GUI never adds or compares prices across currencies, providers, or
  profiles.
- A missing observation is **not** a confirmed no-offer. Only an explicit
  `unavailable` observation means no qualifying offer.
- Whole-stay totals are never divided into nightly prices. The Rates and
  History tabs label whole-stay and nightly values separately.
- Fresh, cached, stale, and failed observations are visually distinct.
- Missing databases, old schemas, empty data, and inactive collectors produce
  guidance rather than an exception.

## Headless behaviour

The GUI is optional and must not affect server deployments. On a machine with
no `DISPLAY`/`WAYLAND_DISPLAY` (and no native GUI stack), `inntrace gui` prints:

```text
InnTRACE GUI unavailable: ...
```

to stderr and exits with status 1. All other commands continue to work. A
headless install can omit the GUI gems and LibUI entirely; see
[GUI installation](gui-install.md). The test suite does not require a display:
pure state/backend checks run anywhere, and native window lifecycle checks skip
cleanly when the GUI stack or display is unavailable.

## Security notes

- Report and diagnostic commands run as argument arrays through `Open3`;
  never through `sh -c`. Property keys, dates, and paths are not shell code.
- Only the read-only command whitelist is reachable. Starting collection,
  ingesting, and resuming competitor browsing require explicit user actions and
  the existing authorization/quota checks. The GUI does not invent a second
  network collector.
- Child stdout/stderr and timeouts are bounded, so a broken command cannot grow
  GUI memory without limit or freeze the event loop indefinitely.
- Configuration writes (Properties/Settings) use atomic writes, preserve file
  permissions, keep timestamped backups, and refuse to display or write secret
  values. Existing `INNTRACE_*` environment variables are not copied into
  files.
- GUI logs and status messages redact values of environment variables whose
  names look like credentials (key/token/secret/password/auth/cookie/etc.).
  The Glimmer native logger is silenced because its invalid-keyword diagnostics
  can inspect objects that hold configuration state.
- The GUI is a local desktop client. It does not expose a network listener.

## Limitations and future remote MCP support

- LibUI is a native toolkit. Rendering, fonts, HiDPI scaling, and file-dialog
  behaviour depend on the platform GTK/Cocoa/Win32 backend; it is not intended
  to match a web UI pixel for pixel.
- The application is single-user and local. It has no login screen and does not
  expose the MCP server, collector IPC, or SQLite over the network.
- Charts are drawn with LibUI `area` primitives. Very large result sets should
  be narrowed with date/property filters rather than exported wholesale.
- CSV and TeX82 exports are optional. The bundled `bin/data` supplies the
  TeX82 format and Computer Modern metrics; a built `bin/tex82` engine and a
  writable destination are still required, and failures are reported clearly.
- **Future work:** an authenticated remote MCP transport for the GUI is not
  implemented. The existing MCP server remains a local/authenticated harness.
  Any future remote mode must add explicit authentication/authorization,
  transport encryption, audit logging, and the same provider quota/retention
  checks before it is exposed beyond localhost. No unauthenticated remote
  endpoint is planned or supported.

## Verification

```sh
ruby test/gui_worker1_check.rb       # state/backend/lazy-load
ruby test/gui_integration_check.rb   # CLI dispatch; native window if available
ruby test/gui_all.rb                 # all present GUI checks + test/all.rb
```

The GUI checks use temporary databases and the offline `demo` provider. They do
not contact providers, read credentials, or require a graphical session for the
pure-Ruby portions.

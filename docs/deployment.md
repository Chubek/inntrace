# Deploy InnTRACE and the MCP control panel

## Configure the survey

Run `ruby inntrace.rb init` in the project root to create [`InnTRACE.toml`](../InnTRACE.toml.example). Use `init FILE` or set `INNTRACE_TOML` to use another file. Python 3.11+ reads TOML for both Ruby and MCP. Without a TOML file, the Ruby CLI can still run with its original environment settings. Existing `INNTRACE_*` variables override equivalent TOML settings.

Put `survey = "trace.json"` in `[paths]` to enable [multi-provider JSON](../trace.example.json). You can also set `contracts = "contracts.json"` to load a separate JSON object of named contract definitions, in the same format as the survey's `"contracts"` object. Names must be unique across both files. Use `ruby inntrace.rb validate` to validate both together. The example TOML defaults to the offline demo; to use a flat listing map, set `[paths] properties` instead. Paths in TOML are relative to the TOML file. With TOML, default SQLite files live alongside it; use `[paths] database` and `competitor_database` to select other files.

## Local build and install

The remote installer below is the supported deployment path. For a local or development install, use CMake directly or the `install.sh` wrapper. The install prefix defaults to `$HOME/.local`; the generated `bin/inntrace` launcher contains the absolute application path, so re-run the installer after moving the prefix.

```sh
./install.sh                         # application, TeX82, third_party/browser source
./install.sh --prefix /opt/inntrace  # choose the prefix
./install.sh --no-browser            # omit third_party/browser
./install.sh --build-browser         # build Lightpanda before installing it
./install.sh --fuzzers               # also build the libFuzzer harnesses
./install.sh --venv                  # create share/inntrace/.venv and install the MCP SDK
./install.sh --gui                   # optional native desktop GUI gems (LibUI)
```

The equivalent CMake invocations are:

```sh
cmake -S . -B build -DCMAKE_INSTALL_PREFIX="$HOME/.local"
cmake --build build --parallel
cmake --install build
```

CMake options are `INNTRACE_BUILD_TEX82`, `INNTRACE_BUILD_FUZZERS`, `INNTRACE_INSTALL_APPLICATION`, `INNTRACE_INSTALL_BROWSER`, and optional `INNTRACE_INSTALL_GUI` (default `OFF`). GUI gems are installed by `./install.sh --gui` or `Install.ps1 -Gui`; see [GUI installation](gui-install.md). `INNTRACE_INSTALL_BROWSER` defaults to `ON`; pass `-DINNTRACE_INSTALL_BROWSER=OFF` to omit the competitor browser. The installer copies the Lightpanda source tree and installs the `zig-out` output directory if it has already been built. Building Lightpanda itself needs Zig, Rust, `make`, `curl`, and network access for the V8 archive; `./install.sh --build-browser` performs that build, otherwise build it later in `<prefix>/share/inntrace/third_party/browser` or point `--lightpanda` at a compatible binary.

The install tree is:

| Path | Contents |
| --- | --- |
| `<prefix>/bin/inntrace` | Launcher for the installed Ruby CLI |
| `<prefix>/share/inntrace` | `inntrace.rb`, `lib/`, `sql/`, `docs/`, `bin/`, `test/`, `fuzz/`, and the examples |
| `<prefix>/share/inntrace/bin/tex82` | Bundled TeX82 report engine, unless `--no-tex82` |
| `<prefix>/share/inntrace/third_party/browser` | Lightpanda source and, if built, `zig-out/bin/lightpanda` |

On Windows, `Install.ps1` installs the source tree and native helpers into `%LOCALAPPDATA%\InnTRACE` by default. It accepts `-NoBrowser`, `-BuildBrowser`, `-Fuzzers`, `-NoApp`, `-NoTex82`, and `-Venv`. Building Lightpanda and the libFuzzer harnesses is supported under Linux or WSL, not native Windows; the collector itself also requires Linux (`/dev/shm`, `fork`, and `prctl`).

```powershell
.\Install.ps1 -Prefix C:\InnTRACE
.\Install.ps1 -NoBrowser -NoTex82
```

## Install

The target needs Linux with `/dev/shm` mounted as tmpfs, GNU userland tools, Ruby 3.1+, SQLite 3.38+ with JSON support, Python 3.11+ with `venv` and `pip`, a C compiler and libc development headers, and `sudo`/`visudo`. The installer downloads the MCP SDK from the target's configured Python package index. If the target Ruby is missing libraries such as `bigdecimal`, the installer uses RubyGems to install them into the release. Gems with native extensions need `make` and Ruby development headers. Use a remote root account or an account with noninteractive `sudo` access to run the installer. Systemd is the default; SysV requires the dpkg `start-stop-daemon` and `update-rc.d` or `chkconfig`.

```sh
bin/deploy.sh --systemd operator@192.0.2.10
bin/deploy.sh --sysvinit --ssh --port 2222 operator@192.0.2.11
bin/deploy.sh --sysvinit --telnet operator@192.0.2.12
```

SSH uses the regular client and host-key checks. Telnet needs the local `telnet` and `expect` programs and an interactive terminal; the password and payload travel in cleartext. Use it only on a trusted network. `--systmd` is an alias for `--systemd`.

The first install seeds `/var/lib/inntrace/workspace/InnTRACE.toml` from the project's `InnTRACE.toml` if present (override with `--config FILE`), otherwise from the example. It also uploads existing relative JSON inputs explicitly named in `[paths]`. An absolute TOML path for an input refers to a file already on the server. Databases and credentials are managed separately. Redeploying preserves the remote configuration and SQLite files. Put live API credentials in `/etc/inntrace/credentials.env` using `NAME=value` lines for `BOOKING_TOKEN`, `BOOKING_AFFILIATE_ID`, or `SERPAPI_KEY`; restart the collector after editing it.

The installer builds TeX82, installs the release under `/opt/inntrace`, and enables and starts `inntrace-work` and `inntrace-mcp` as the `inntrace` user. To deploy the competitor browser and its workers, install Bubblewrap and a compatible [Lightpanda binary](competitor-browser.md#start-the-sandbox-and-workers) on the target, then pass `--lightpanda /absolute/path/to/lightpanda`. Configure the server's `[browser] daily_requests` and `[survey] retention_authorized` before using live mode; `[browser] proxy` / `proxy_bearer_token` (or their `INNTRACE_BROWSER_*` environment overrides) configure an outbound proxy. Add URLs to the deployed `competitors.json` or use MCP. Remove the browser daemons with `--no-browser`. The optional `competitors-agent` debugging worker is not a managed service; configure `[agent]` in the remote TOML (preferably `api_key_file`, readable by the `inntrace` user) and run it as that user with `--lightpanda /absolute/path/to/lightpanda`.

```sh
sudo systemctl status inntrace-work inntrace-mcp
sudo systemctl restart inntrace-work       # after changing survey configuration
sudo /etc/init.d/inntrace-work restart    # equivalent on SysV
sudo tail -n 50 /var/log/inntrace/work.log
```

The log files are under `/var/log/inntrace`. On upgrades, back up SQLite with SQLite's backup API or `.backup`; the installer can restore the previous release and daemon definitions if activation fails, but database migrations are persistent.

## Connect to MCP

The Streamable HTTP endpoint is `/mcp`; the backend listens on `127.0.0.1:8765` by default. Change it with `--mcp-port` or `[mcp] port`. The installer creates a bearer token in `/etc/inntrace/mcp.token`, readable by the host administrator and the service account. Use `--mcp-token-file /absolute/path` or `[mcp] token_file` to supply a different token file on the target. Configure the MCP client to send `Authorization: Bearer <token>` on every request.

Without a reverse proxy, forward the loopback port and connect your client to `http://127.0.0.1:8765/mcp`:

```sh
ssh -N -L 8765:127.0.0.1:8765 operator@192.0.2.10
```

Standalone HTTP binds loopback by default. `INNTRACE_MCP_HOST` changes the listener, and `INNTRACE_MCP_ALLOWED_HOSTS` / `INNTRACE_MCP_ALLOWED_ORIGINS` set the SDK's Host and Origin allowlists; `*` disables that SDK check and leaves the bearer token as the only application-level control. Use these settings only behind a trusted network or a TLS reverse proxy. The [Docker guide](docker.md) uses them for a port-mapped container.

### Install a reverse proxy

Install the selected proxy binary on the server before deploying. `deploy.sh` manages a dedicated `inntrace-proxy` service; settings may come from `[proxy]` in the deployed TOML or from the deployment command. An explicit deployment flag overrides its TOML equivalent. Rerun deployment to apply changes to the proxy or HTTP port. `--no-proxy` removes the proxy daemon.

```sh
bin/deploy.sh --caddy --proxy-host mcp.example.com --proxy-port 8443 \
  --proxy-cert /etc/inntrace/fullchain.pem --proxy-key /etc/inntrace/key.pem \
  operator@192.0.2.10

bin/deploy.sh --claudflared operator@192.0.2.10

bin/deploy.sh --cloudflared --proxy-host mcp.example.com \
  --cloudflare-tunnel 00000000-0000-0000-0000-000000000000 \
  --cloudflare-credentials /etc/inntrace/tunnel.json \
  operator@192.0.2.10
```

`--nginx` and `--apache2` use the same host, port, and certificate settings as `--caddy`. Use an unprivileged HTTPS port (1024–65535, default 8443), different from the backend port. The TLS key must be readable by the `inntrace` service user. Apache needs the Unix privilege, SSL, proxy, headers, authorization and MPM modules; supply `--apache-modules` if the installation does not use `/usr/lib/apache2/modules`.

With `--cloudflared` (also spelled `--claudflared`) and no named tunnel settings, deployment starts a Quick Tunnel and prints the URL assigned by Cloudflare, including `/mcp`. The address can change when `cloudflared` restarts; its startup log is in `/var/log/inntrace/proxy.log`. A named tunnel uses your configured hostname instead. Set up that tunnel and its DNS route in Cloudflare before deploying.

If Cloudflare rate-limits Quick Tunnel provisioning (`HTTP 429`), the proxy retries in the background with increasing delays. If deployment is still waiting for a URL after 45 seconds, it reports the tunnel as pending and prints the working loopback endpoint. Use SSH port forwarding in the meantime, and check `proxy.log` for the public URL once Cloudflare assigns it.

### Tools

| Tool | Use |
| --- | --- |
| `diagnostics` | Check survey and competitor configuration, SQLite file availability, and daemon health. |
| `service_status`, `service_control` | Inspect a deployed service; start, stop, or restart `work`, `browser`, and `competitors`. |
| `logs` | Read the latest lines from a deployed service's log file. |
| `dataset_list`, `dataset_put`, `dataset_remove` | View, add, replace, or remove entries in `competitors`, `survey_properties`, or `legacy_properties`. |
| `report` | Read the existing JSON reports. Supply the Ruby CLI command name and its arguments in order. |
| `tex_report` | Download a TeX source attachment and, by default, a DVI compiled with the bundled TeX82. |

Use a URL (or list of stay URLs) as the competitor value, a provider-to-listing-ID object for a survey property, or a single listing ID string for a legacy property. Legacy editing requires an explicit `[paths] properties` for the demo. Edits are validated before replacing the JSON file. Restart the matching collector via `service_control` to apply the change. Removing a property, including the last competitor, retains stored observations.

For example, `report` and `tex_report` can use `{"command":"history","arguments":["demo-alder","2027-01-15","2","1"]}`. Optional report filters are `[mcp] report_provider` and `report_profile`. TeX82 uses `cmtt10.tfm` and a plain format; the bundled `bin/data` directory now contains the Computer Modern metrics, `plain.tex`, `hyphen.tex`, and a TeX82-compatible `plain.fmt`, so no host TeX installation is required. `[mcp] tex_fonts` and `INNTRACE_TEX_FONTS` can still override the bundled fonts, and `[mcp] tex_engine` can point at another TeX82 binary. The tool always attaches the TeX source; set `compile_dvi: false` for source only.

For local use without deploying daemons, install the dependencies in a virtual environment and run `bin/mcp.py` as an MCP **stdio** server:

```sh
python3 -m venv .venv
.venv/bin/pip install -r bin/requirements-mcp.txt
.venv/bin/python bin/mcp.py --config InnTRACE.toml
```

`--http` enables authenticated loopback HTTP in standalone mode; supply `[mcp] token_file` or `INNTRACE_MCP_TOKEN`. See `python3 bin/mcp.py --help` for local options. Run `test/mcp_check.py` with the same virtual environment to test the MCP protocol, dataset validation, and report delivery offline.

For parser-level changes, run `ruby test/all.rb` from the project root and, when changing configuration or provider parsing, the libFuzzer targets described in [fuzzing the parsers](fuzzing.md). Both suites are independent of a deployed service and do not consume provider quota.

# Booking.com competitor pages

`competitors.json` maps stable InnTRACE property keys to public Booking.com hotel URLs. The key and URL are the only required data. Reuse an existing property key to join browser history to other InnTRACE data. Display name, address, ratings, amenities and room names are extracted when the page presents them.

```json
{
  "canal-hotel": "https://www.booking.com/hotel/nl/your-competitor.html"
}
```

For specific stays, supply an array of URLs for the same hotel path. You can include a `checkin` and `checkout` pair (`YYYY-MM-DD`), `group_adults` (1–50), `group_children=0`, `no_rooms=1`, `selected_currency`, or `lang`. The collector drops other query parameters and fragments and stops dispatching a dated URL after its check-in day. It does not generate stay dates from a bare URL. The requested dates, guest count and currency are request context; display text alone does not verify a priced offer.

## Start the sandbox and workers

Build the submodule with its documented dependencies (including Zig and Rust):

```sh
git submodule update --init third_party/browser
make -C third_party/browser download-v8
make -C third_party/browser build
systemd-run --user --unit=inntrace-lightpanda --property=Restart=on-failure \
  "$PWD/bin/inntrace-browser" "$PWD/third_party/browser/zig-out/bin/lightpanda"
```

The launcher uses Linux Bubblewrap with private filesystem and process namespaces, ephemeral storage, a read-only Lightpanda binary, and no inherited environment. Lightpanda exposes its native MCP tools on `127.0.0.1:18893`, obeys `robots.txt`, and blocks requests to private/internal networks in live mode. Use a trusted host account: the loopback MCP endpoint has no authentication. Set `INNTRACE_BROWSER_PORT` on both services to use a different port.

## Outbound proxy

Set an outbound HTTP proxy for Lightpanda in the `[browser]` table of
`InnTRACE.toml`:

```toml
[browser]
mode = "live"
proxy = "http://proxy.example:8080"
# Optional bearer auth instead of basic-auth credentials in the URL:
# proxy_bearer_token = "..."
```

The launcher maps these to Lightpanda's `--http-proxy` and
`--proxy-bearer-token` options for both `competitors-work` and the debugging
agent. Environment variables take precedence, matching the rest of the
configuration system:

```sh
INNTRACE_BROWSER_PROXY=http://user:pass@proxy.example:8080
INNTRACE_BROWSER_PROXY_BEARER_TOKEN=...
```

`browser.proxy` must be an `http://` or `https://` URL with a host and no
whitespace; basic-auth credentials may be embedded in the URL. Prefer
environment variables or a secret store for the bearer token and URL
credentials: the values are visible in the browser process arguments and, for
TOML, readable by the service account. Do not set either proxy option in
`fixture` mode — that mode deliberately permits only loopback traffic and the
launcher rejects the combination. The separate `[proxy]` table in
`InnTRACE.toml` configures the MCP reverse proxy (nginx/Caddy/cloudflared) and
is unrelated to this outbound browser proxy.

The local CMake and `install.sh` installers copy this submodule to `<prefix>/share/inntrace/third_party/browser` and install `zig-out` when it has already been built. Pass `--no-browser` to omit it, or `--build-browser` to run the build before installing. `Install.ps1` installs the source tree but does not build Lightpanda on native Windows.

Use the live collector only if your agreement authorizes competitive collection and historical retention. Set the daily cap to your permitted number of **top-level page navigations** (a navigation can also load subresources).

```sh
export INNTRACE_RETENTION_AUTHORIZED=yes
export INNTRACE_BROWSER_DAILY_REQUESTS=40  # Example; use your allowed cap.
ruby inntrace.rb competitors-work
```

`competitors-work` starts four workers and sleeps until a target is due. It can run under a user service manager with the same environment. To use cron instead, run `competitors-tick` with the same environment and working directory (for example, once per minute). Each tick starts four workers, claims up to four currently eligible attempts, and exits rather than waiting for the next due time. Run one scheduling method per database; a coordinator lock prevents overlapping pools. Restart the continuous worker pool to pick up changes to the competitor list.

```cron
* * * * * cd /path/to/inntrace && /usr/bin/ruby inntrace.rb competitors-tick
```

`competitors-status` shows persisted due times, cached-page freshness, cooldowns and recent attempts. After resolving an access pause with the provider, stop the worker pool and run `competitors-resume` before starting it again.

## Debug pages with the agent worker

Lightpanda's agent mode drives the same browser with a model and returns a PandaScript you can replay without a model. InnTRACE exposes it as `competitors-agent`, a separate debugging worker that does not read or write the competitor database. It runs in the same Bubblewrap sandbox as the collector, still obeys `robots.txt`, and uses `browser.mode` for its private-network policy. Because the sandbox starts with an empty environment, only `OPENAI_API_KEY` and `OPENAI_BASE_URL` are passed through.

The `[agent]` table in `InnTRACE.toml` supplies defaults; command-line options override them, and the corresponding `INNTRACE_AGENT_*` variables override the TOML. A typical OpenAI configuration is:

```toml
[agent]
provider = "openai"
auth = "api_key"
model = "gpt-5"
base_url = "https://api.openai.com/v1"
home = "agent-state"
```

The environment names are `INNTRACE_AGENT_PROVIDER`, `INNTRACE_AGENT_AUTH`, `INNTRACE_AGENT_MODEL`, `INNTRACE_AGENT_BASE_URL`, `INNTRACE_AGENT_URL`, `INNTRACE_AGENT_TASK`, `INNTRACE_AGENT_TRACE`, `INNTRACE_AGENT_SAVE`, `INNTRACE_AGENT_HOME`, `INNTRACE_AGENT_API_KEY`, and `INNTRACE_AGENT_API_KEY_FILE`. `OPENAI_API_KEY` and `OPENAI_BASE_URL` are also read directly, as they are by Lightpanda itself.

Set `OPENAI_API_KEY` in the environment, point `agent.api_key_file` at a file containing it, or pass `--api-key-file FILE`. `agent.base_url` also feeds `OPENAI_BASE_URL` when that variable is not already set, so any OpenAI-compatible gateway works. A literal `api_key` in the TOML is accepted for local use, but `bin/deploy.sh` copies the file and the service account can read it; prefer the environment or a separate key file.

```sh
export OPENAI_API_KEY=...
ruby inntrace.rb competitors-agent --url "https://www.booking.com/hotel/nl/example.html"
ruby inntrace.rb competitors-agent --task "Describe the room table and propose stable selectors." \
  --trace agent-trace.json --save session.js
```

Without `--task`, the command opens an interactive agent REPL. `agent.home` persists between runs, so `/save`, traces and OAuth credentials survive; it defaults to `${XDG_STATE_HOME:-$HOME/.local/state}/inntrace/agent`. Keep it outside version control because it contains credentials. `--trace` and `--save` are relative to that directory. Use `--lightpanda PATH` or `INNTRACE_AGENT_BINARY` when the built binary is not at `third_party/browser/zig-out/bin/lightpanda`.

For a ChatGPT subscription instead of an API key, select the Codex provider and complete the device login in the interactive REPL:

```toml
[agent]
provider = "codex"
auth = "subscription"
```

```sh
ruby inntrace.rb competitors-agent --url "https://www.booking.com/hotel/nl/example.html"
# At the agent prompt, run: /provider codex
```

The login is stored under `agent.home`. A one-shot `--task` run cannot complete the device flow, so perform the login interactively first. `--no-llm` opens the basic REPL when no provider or key is configured. The agent is a debugging aid, not a collector: inspect any PandaScript it proposes before adding selectors to `lib/lightpanda.rb`.

## How intervals adapt

- Successful pages start at a 24-hour cadence. Changes to normalized facts shorten it; repeated identical facts lengthen it. Friday through Sunday get a shorter interval and scenarios for more than two adults get a longer one. An average of recent navigation latency can slow both refreshes and dispatch spacing. The live successful-refresh interval stays between 3 hours and 7 days.
- To incorporate real-world and online demand, set `INNTRACE_COMPETITOR_DEMAND` to a JSON file keyed by property. On successful refresh, the scheduler uses samples no more than 24 hours old. Each input increases refresh frequency by up to one baseline unit (one extra unit at 20 bookings or 200 searches, for up to 3× when both are high). Missing or stale samples are neutral. Use aggregate counts from sources you are authorized to use; neither signal is inferred from Booking.com errors or sold-out pages.

  ```json
  {
    "canal-hotel": {
      "as_of": "2026-12-02T12:00:00Z",
      "bookings_24h": 12,
      "searches_24h": 85
    }
  }
  ```

- Live workers share the UTC daily cap and a minimum 60-second gap between reservations (`INNTRACE_BROWSER_SPACING` can set it, minimum 30 seconds). An HTTP 429 triggers a shared cooldown starting at 1 hour, up to 24 hours for repeat throttling. Access denials, detected bot challenges and `robots.txt` denials pause the whole pool until explicitly cleared. Network or upstream failures back off without replacing successful cached pages.

## Read the data

The database defaults to `competitors.sqlite3` (`INNTRACE_COMPETITOR_DB` overrides it). `competitor_cached_pages` holds the latest successful bounded markdown and structured metadata per URL, with fetch and expiry timestamps. `competitor_history` contains append-only structured observations, including the displayed price and availability text when found. These are page observations, so they do not feed the existing normalized whole-stay quote reports in `sql/`.

```sh
sqlite3 -header -column competitors.sqlite3 \
  "SELECT property_id, datetime(observed_at, 'unixepoch'), name, rating, review_count FROM competitor_history ORDER BY observed_at DESC LIMIT 20;"
```

For local fixture verification, use `INNTRACE_BROWSER_MODE=fixture` on both services and point `INNTRACE_COMPETITORS` to a file of `http://127.0.0.1:18894/hotel/...` fixture URLs (override the fixture port with `INNTRACE_BROWSER_FIXTURE_PORT`). This mode uses a separate database by default, permits only loopback browser traffic, and refreshes on a seconds-scale cadence.

## Offline scraper test

The automated suite includes synthetic Booking-like HTML pages in
`test/fixtures/` and a loopback competitor map in
`test/fixtures/competitors_fixture.json`. `test/competitor_fixture_check.rb`
stubs only the Lightpanda MCP transport, then runs the real
`Lightpanda.collect` parser and `CompetitorSurvey` code:

```sh
ruby test/competitor_fixture_check.rb
ruby test/all.rb
```

It verifies extracted names, addresses, ratings, review counts, amenities,
room names, displayed prices, cached markdown, and successful attempts, plus
the `blocked` and `invalid` failure branches. No Booking.com pages are fetched,
no network collection is performed, and a built Lightpanda binary is not
required. Do not replace these synthetic fixtures with `wget`-downloaded
Booking.com pages: live collection requires the authorization, quota, and
`robots.txt` controls described above, and the fixture test deliberately keeps
the browser offline.

An authorized two-page live smoke test with the prebuilt Lightpanda 1.0.7
binary (December 2026) reached Booking.com and recorded both navigations, but
Booking.com returned `HTTP 202 Accepted` with a WebGL-dependent challenge page.
Lightpanda rendered no hotel DOM or markdown, so the collector correctly
recorded `invalid` attempts and backed off. This is not a confirmed no-offer or
a scraper defect: the page presented no extractable lodging facts. A live
deployment needs a browser/provider arrangement that returns renderable hotel
content before `competitor_history` can be populated from real pages.

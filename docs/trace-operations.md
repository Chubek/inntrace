# TRACE operations

## Configuration and deployment

Use one coordinator per database and one database per provider account allocation. The eight workers share a provider's counters across all profiles in the database; a second database, external API client, or separately billed provider is not covered by those counters. If sharing an account, allocate nonoverlapping daily/monthly budgets and observe the account-wide rate limits outside TRACE. Keep the database on a local persistent filesystem that supports WAL and `flock`, not in tmpfs or on a network filesystem. Back up with SQLite's backup API or `.backup`; copying a live database file without its WAL can miss commits. Stop ingestion and take a backup before the first migration. Do not start a legacy writer on the migrated database.

Use a dedicated Unix user and a private writable state directory. `/dev/shm/inntrace` must be mode 0700 and owned by the service user; use the same UID for coordinators sharing that mount namespace. Put API credentials in an environment file readable only by the service account and its administrator, not in the JSON file. Configuration is read at process start. Restart (or run `plan` while stopped) after editing it. Do not delete the database `.lock` while a coordinator may own it.

Example systemd service (adjust paths and executable for the deployment):

```ini
[Unit]
Description=InnTRACE accommodation quote collection
After=network-online.target
Wants=network-online.target

[Service]
User=inntrace
Group=inntrace
WorkingDirectory=/opt/inntrace
StateDirectory=inntrace
StateDirectoryMode=0700
Environment=INNTRACE_DB=/var/lib/inntrace/trace.sqlite3
Environment=INNTRACE_CONFIG=/etc/inntrace/trace.json
EnvironmentFile=-/etc/inntrace/credentials.env
ExecStart=/usr/bin/ruby /opt/inntrace/inntrace.rb work
UMask=0077
KillMode=mixed
TimeoutStopSec=30s
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
```

In the JSON configuration:

| Section | Fields |
| --- | --- |
| `properties` | Canonical key → object of provider name → listing ID string. A listing cannot move to another canonical key after it has history. A replacement listing on the same property keeps the old listing's history separate. An empty object stops collection without deleting data. |
| `profiles` | `id`, optional `market`, `currency` (default `EUR`), `providers` (defaults to all), `guests` (default 1–8), `nights` (default 1–7). The current model is one room, adults only, desktop. |
| `contracts` | Optional named provider policies. A provider selects one with `contract` in its `providers` entry. |
| Refresh | Per profile: `near_days` (14), `near_refresh_hours` (24), `refresh_hours` (168), `refresh_percent` (25). Times are UTC. |
| Provider limits | `concurrency` (1 live; 8 demo), `spacing_seconds` (5 live; 0 demo), `daily_requests` (1,000 offline/sandbox default), `monthly_requests` (31,000 offline/sandbox default), `batch_size` (50 Booking and demo; 1 Google), `max_adults` (50), `max_nights` (90). Set any stricter provider/account limits explicitly; these occupancy/duration defaults are local ceilings, not a promise of API support. |
| Google policy | `calendar_days` defaults to 0 (disabled); use a validated contiguous batch length up to 365. `allow_cache` is false by default. |
| Booking.com search policy | `booking-search` requires `destination`, a plain-text `q` such as `"Amsterdam"`; `search_limit` sets how many ranked destination results to request (1–100, default 25). `max_adults` is capped at 30 by that engine, and `calendar_days` stays 0. |
| Estimates | `request_seconds` (assumed worker time; 5 live, 1 demo), optional `request_cost_micros` (millionths of the account billing currency per request, not the quote currency). |
| Authorization | `retention_authorized` is mandatory for paid production sources. Set it only after confirming the permitted purpose and retention with each provider and any upstream licensors. |

### Market profiles and provider contracts

Omit `market` to use `nl`, or specify a lowercase two-letter country such as `"gb"`. The object form lets you set `country` (also defaults to `nl`) and, for `google` and `booking-search` profiles, `language` (`en` or `zh-cn`, for example; `booking-search` expects a Booking.com language code such as `en-gb`). Omit `language` to leave it to the provider. These are shopper settings, not property locations. The default ID is `<country>/<currency>` or `<country>/<currency>/<language>` with an explicit language. Country, language, and currency are immutable for an existing profile ID. Use a new ID to change any of them so old and new observations are not mixed.

This fragment defines an English-language Google profile for the Netherlands and attaches the account's quota and request spacing. Add your own `properties` mappings. Supply the retention attestation only after confirming your agreement permits this use.

```json
{
  "profiles": [{"providers": ["google"], "market": {"country": "nl", "language": "en"}}],
  "contracts": {
    "google-account": {
      "provider": "google",
      "policy": {"daily_requests": 100, "monthly_requests": 2000, "spacing_seconds": 10}
    }
  },
  "providers": {"google": {"contract": "google-account", "concurrency": 1}}
}
```

A contract extends a built-in adapter's defaults with any of the provider settings listed above. The provider entry may supply settings the contract leaves out, but may not repeat or override contract fields. Without a contract, settings go directly in the provider entry as before. Both sources count toward the explicit production caps and retention attestation. Contracts do not register new adapters, supply credentials, or create separate quota pools. The quota remains shared by all profiles of the provider.

## Scheduling and quota

On startup and each UTC day change, the coordinator repairs missing property/date/adult/night combinations and updates the plan. An itinerary persists even after it expires or is removed. Within each provider/profile stream, unseen jobs favor upcoming arrivals; refresh jobs favor the oldest due deadline. A persisted weighted rotation makes `refresh_percent` of seed selections prefer due refreshes when both categories are eligible. Empty categories fall back to the other. The coordinator rotates among streams; a single request can fill multiple compatible jobs. The freshness deadline is the earlier of the far interval after the quote and the near interval after the quote, with the latter allowed no sooner than the near window opens. An older upstream result is retained in history without postponing freshness for a newer quote.

With the default dimensions there are 20,440 itineraries per property/profile. For ten properties with synchronized full batches, Booking needs at least 20,440 requests for the initial window; a single-property-per-request source would need 204,400 without calendar batching. At 1,000 requests/day the former takes at least 21 days even without retries or ongoing refresh. `capacity` models aligned batches, all expected supported dimensions, rollover, refresh targets, quota, spacing, assumed latency, and the shared worker pool. It uses a 31-day month for sustainable monthly capacity. The estimate is optimistic about batching and coverage; failures, cache behavior, unequal latencies, missing calendar prices, competition across streams, and scheduling overhead can make collection slower. Compare the estimate with `status` and your bill before increasing scope. The estimate excludes taxes on service charges, tiered billing, and any traffic outside this database.

Each request consumes quota when its lease is reserved, before external I/O. Counters do not refund failures, abandoned work, deferrals, or cache hits: the server's receipt/billing is not always knowable. A worker cannot start under a previous UTC day's reservation. Request starts are spaced at the HTTP dispatch boundary, after connection setup. Shared authentication, throttling, upstream, and transport failures open the provider circuit with jittered backoff and honor longer `Retry-After` values. A single probe is admitted after the wait; replies from earlier attempts cannot close a newer circuit. A provider hold is also published to workers so reservations that haven't started are checked again before dispatch. Already-started requests may finish. Rate limits and the circuit are independent of whether the result produced a price. The service never turns an HTTP or transport error into a no-offer observation.

`status` separates `unseen`, `available`, `unavailable`, `unsupported`, `stale`, and `failed`; it also reports last-known availability alongside freshness and failures. `attempts` shows individual reservations and failure classifications. `audit` checks foreign keys, coverage counts, and lease links. Alert on prolonged lack of recent worker heartbeats, rising failure rates, exhausted budgets, stale observations, and disk growth. Interrupted run state is repaired on the next startup; between crash and restart, a run may still look open, so check heartbeat timestamps as well as state labels.

## IPC protocol (version 1)

The coordinator forks eight worker slots. Each process incarnation has a UUID and a private mailbox directory inside its execution's `/dev/shm/inntrace/run-*` directory. Workers do not open SQLite; the coordinator uses the existing SQLite CLI transport for database access, not for coordinator/worker messages.

| Channel | Publisher → consumer | Payload in addition to `version`, `type`, `worker_id` |
| --- | --- | --- |
| `job` | coordinator → worker | `request_id`, `lease_token`, `reserved_at`, `lease_until`, `provider`, `profile_id`, `kind` (`stay` or `calendar`), `market` (country), `market_language` (nullable), `currency`, `jobs` (internal job ID, listing ID, arrival, departure, guests, nights) |
| `result` / type `result` | worker → coordinator | `request_id`, `lease_token`, `started_at_ms`, `observed_at`, `observations` (job ID, availability, minor units, currency, tax, provenance, cache state, optional upstream timestamp) |
| `result` / type `error` | worker → coordinator | `request_id`, `lease_token`, normalized `failure`, optional `http_status`, `retry_after` in seconds, and `started_at_ms` if dispatched |
| `heartbeat` | worker → coordinator | Active `request_id` and `lease_token`, or neither while idle; latest heartbeat may overwrite an unread heartbeat |

SQLite timestamps are Unix seconds except fields suffixed `_ms`. Message files are JSON, at most 1 MiB, published under the corresponding `flock` via a private staging file and atomic rename. The owning consumer reads and unlinks the file while locked. Job and result slots cannot overwrite an unread message. Per-provider start and hold files carry only timing data. Mailbox directories and files are 0700 and 0600 respectively. Credentials, request URLs, upstream response bodies, and exception text are not in IPC or persisted operational diagnostics.

A message that is empty, oversized, not valid JSON, or not valid in the
encoding expected by `JSON.parse` is discarded and classified as a protocol
failure. The coordinator marks the worker failed and restarts it with bounded
backoff; it does not pass the malformed value to SQLite and does not terminate
the run. A persistent protocol failure points to a corrupted mailbox or a
writer that is not this version of the engine, not to provider data.

Claim, attempt creation, quota reservation, and attachment of the job lease commit together. Results are accepted only for the matching live request, worker, lease token, and job set; observations and the next schedule commit together. A lost or unresponsive worker is terminated and reaped before its jobs are released; restarts use bounded backoff. Workers inherit coordinator ownership locks and install a Linux parent-death signal so they cannot continue an old run while a replacement claims its jobs. A restart marks abandoned attempts and reschedules them without touching committed quotes. On SIGINT/SIGTERM the coordinator stops claiming, drains for up to 15 seconds, reaps children, and removes its execution directory. After abrupt death, the next run removes unlocked orphan execution directories. The database lease ledger, not the mailboxes, is the source of truth.

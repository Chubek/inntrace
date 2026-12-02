# SQLite schema and migration

`schema.sql` is the legacy v1 schema. `trace.sql` is a one-time migration executed inside `BEGIN IMMEDIATE`, gated by `PRAGMA user_version`. Fresh or unstamped databases also install any missing legacy tables in that transaction. The migration checks foreign keys and reconciles imported observation counts before committing v2; a failure leaves the previous schema and data intact. `market_language.sql` upgrades v2 to v3 by adding immutable profile language. Existing profiles keep their IDs and have no explicit language. Any needed migrations run in order in the same transaction. Use `inntrace.rb migrate`, not a standalone shell invocation of the SQL files.

| Tables | Purpose |
| --- | --- |
| `canonical_property`, `provider_listing` | Stable property keys and immutable provider/listing mappings. |
| `itinerary` | Immutable property, arrival, adult count, and night count; generated departure. |
| `survey_profile`, `survey_stream`, `survey_target` | Market/currency and occupancy scope, persistent coverage rotation per provider/profile, and current listing membership. |
| `survey_job` | One schedule per itinerary/listing/profile. Stores eligibility, due time, retry and lease state, and most recent known offer/freshness. |
| `ingestion_run`, `worker_health` | Supervisor lifetimes and latest per-slot health. |
| `provider_control` | Provider-wide UTC counters, dispatch spacing, and circuit state. |
| `request_attempt`, `attempt_job` | Every reserved attempt and all leased itinerary jobs, including partial, expired, and interrupted requests. |
| `quote_observation`, `quote_changes` | Append-only normalized observations (including repeated and cached results) and price, availability, or tax change events. |

Observation IDs allow multiple observations in one second without inventing timestamps. Composite foreign keys tie quotes to their itinerary job, provider, profile and attempt. The attempt link is null for imports; those rows carry `legacy_v1` provenance, unknown tax/cache treatment, and the previous system's EUR amounts and no-offer semantics (including any omissions that version treated as no offers). Legacy code cannot reconstruct historical attempts or counters not previously recorded. Only the last known legacy daily usage is imported into the corresponding monthly counter; check remaining account quota with the provider before resuming live collection. Unrecognized legacy sources/contexts are kept separately. The v1 tables are retained for compatibility, but are no longer updated by the TRACE engine.

`history.sql`, `changes.sql`, `nightly.sql`, `query.sql`, `coverage.sql`, `presets.sql`, and `audit.sql` support legacy read-only reports. With v2 and later, `query.sql` and `nightly.sql` operate on temporary views constrained to one EUR provider/profile. See `lib/trace_reports.rb` for TRACE coverage and history queries. Filter TRACE history by `survey_job.itinerary_id`, `provider`, and `profile_id`, and order events by `(observed_at, id)`.

`competitors.sql` initializes the dedicated [Lightpanda competitor database](../docs/competitor-browser.md). Use `competitor_cached_pages` for current page snapshots and `competitor_history` for normalized facts over time. Join to TRACE data by `property_id` using `ATTACH DATABASE` if needed. Displayed price text is kept as evidence in the browser database; existing quote queries retain their whole-stay price semantics.

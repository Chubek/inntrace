# Collection libraries

- `trace_config.rb` validates property/listing mappings, survey profiles, quota policy and live-use prerequisites.
- `trace_engine.rb` supervises eight ingestion processes; `trace_mailbox.rb` implements private tmpfs mailboxes and dispatch timing.
- `trace_store.rb` owns migrations, rolling plans, request leases, quotas and transactional history commits. It builds on the SQLite CLI transport in `store.rb`.
- `trace_provider.rb` constructs authorized provider requests and normalizes whole-stay and one-night observations. It uses the common HTTPS and quota-error handling in `provider.rb`.
- `trace_reports.rb` supplies read-only coverage, audits, attempts, capacity estimates and history.

`store.rb` also preserves the v1 readers. `STORE_ANALYSIS.md` describes the legacy implementation and cadence, not the current TRACE engine. See [operations](../docs/trace-operations.md) for the current model and IPC protocol.

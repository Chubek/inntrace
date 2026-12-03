# Offline verification

Run `ruby test/all.rb` from the project root (Linux `/dev/shm` tmpfs, Ruby 3.1+, SQLite 3.38+ CLI). The suite uses temporary databases and provider fixtures, not API accounts. Legacy checks emit a simulated HTTP 429 warning.

`check.rb` tests legacy scheduling, stored observations, read-only reports, currency arithmetic, and HTTP-body handling. `trace_check.rb` covers transactional migrations and rollback, rolling-window repair, removed properties, provider normalization for the Booking.com Demand API, SerpApi Google Hotels and SerpApi Booking.com search, missing and malformed data, calendar fallback, old-cache freshness, quotas and circuit recovery, and durable deduplication. It also launches real coordinators and all eight workers, checks private IPC and spacing, kills and stops workers, and checks restart after a coordinator crash. Do not run these tests as the service user against a running production installation.

For authenticated smoke tests, see [Provider contracts and live validation](../docs/providers.md).

The libFuzzer harnesses under [`fuzz/`](../fuzz) exercise the
untrusted JSON parsers (survey configuration, provider responses, IPC and
competitor URLs) with Ruby line coverage fed back into libFuzzer. See
[fuzzing the InnTRACE parsers](../docs/fuzzing.md) for the target contract,
build and run commands, and triage guidance.

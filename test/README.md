# Offline verification

Run `ruby test/check.rb` from the project root. Checks use temporary SQLite databases, controlled observations, an HTTP throttling fixture, and a gzip response fixture for the provider request path. Coverage includes the nightly, changes, presets and audit reports, provider capability and credential description, schema versioning across reopen, the expanded ten-property demo preset, and regression cases for fractional-hour cadence, duplicate listings, malformed prices, same-second refreshes and stale views. A simulated HTTP 429 warning is expected.

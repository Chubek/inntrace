# Offline verification

Run `ruby test/check.rb` from the project root. Checks use temporary SQLite databases, controlled observations, an HTTP throttling fixture, and a gzip response fixture for the provider request path. Coverage includes the nightly, changes and presets reports, provider capability and credential description, and schema versioning across reopen. A simulated HTTP 429 warning is expected.

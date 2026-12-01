# Offline verification

Run `ruby test/check.rb` from the project root. Checks use a temporary SQLite database, controlled observations and an HTTP throttling fixture. A simulated HTTP 429 warning is expected.

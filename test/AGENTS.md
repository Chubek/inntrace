# Offline verification

Run `ruby test/check.rb` from the repository root. The suite uses temporary SQLite databases and provider fixtures. A simulated HTTP 429 warning is expected. Keep tests independent of live credentials and network access.

Choose regression cases that exercise the behavior being changed.

- For provider changes, exercise the request builder and response parser together. Check the requested itinerary, currency, listing identity and whole-stay total. Verify that an incomplete response writes no observation.
- For scheduling changes, use fixed UTC dates. Test incremental planning, gap repair and the affected refresh boundary. Include fractional-hour one-night factors and a populated database carrying a stale refresh view. For worker waits, follow the process-local clock example in `check.rb` so midnight and cooldown tests finish immediately.
- For retry and quota changes, reopen the same temporary database before the next attempt. Verify the persisted deadline, quota or rotation as applicable, and check that failed attempts preserve the last quote.
- For store hardening, include duplicate listing IDs, malformed dates, fractional cents, same-second refreshes and a malformed provider result that preserves the last quote while consuming quota.
- For `audit`, check a clean database, a missing stay combination, an orphan observation and the CLI without live credentials.
- For reporting changes, include both priced and no-offer observations. Percentile cases should cover singleton, odd and even samples, and the exact EUR 5 boundary. For history, check repeated confirmations and a price that returns after an offer disappears. Exercise CLI argument handling and JSON output through the command when either changes.
- For the store reports (nightly, changes, presets, audit), drive the Store methods directly with recorded observations and fixed UTC timestamps; for provider capabilities and gzip handling, stub `Net::HTTP.start` and check `PRAGMA user_version` after reopening a populated database.

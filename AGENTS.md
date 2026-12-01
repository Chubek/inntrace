# Working on InnTRACE

InnTRACE’s primary job is to collect a history of competitor stay prices. A stay identifies one property, arrival date, adult guest count and stay length. A quote is the whole-stay total in EUR. Only a one-night stay directly measures the price of an individual night.

- Start with `README.md` for setup, provider configuration and command examples. Use Ruby 3.1+ and the SQLite 3.35+ CLI. Keep live credentials in the environment.
- `inntrace.rb` owns command dispatch, the worker lock and the request loop. Preserve the distinction between bounded `ingest` runs and continuous `work`. Reserve quota before sending a request; a malformed or incomplete result must reschedule the batch without changing the last quote. The worker must be able to replan at midnight UTC even during a provider cooldown.
- Keep provider calls and queue updates in the collection path. The `status`, `history`, `query`, `nightly`, `changes`, `presets` and `audit` commands open the existing database read-only and can run without provider credentials.
- Consult the local guidance in `lib/`, `sql/` or `test/` when editing those directories. Keep a README.md and an AGENTS.md in each new project directory. Update the user-facing README when a command or operating policy changes.

Run `ruby test/check.rb` from the project root. For manual collection checks, select the demo provider and point `INNTRACE_DB` at a temporary database.

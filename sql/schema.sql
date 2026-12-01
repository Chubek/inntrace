PRAGMA journal_mode=WAL;
-- Schema versioning. The on-disk revision is stored in the SQLite header as
-- `PRAGMA user_version` and can be read back by Store with `PRAGMA user_version`
-- (or `SELECT * FROM pragma_user_version`). Bump the value below whenever this
-- file changes in a way that needs migration. Additive `CREATE ... IF NOT EXISTS`
-- and idempotent `PRAGMA`/`DROP INDEX IF EXISTS` statements stay safe on every
-- writable open; gate any non-idempotent migration on the previously persisted
-- version before raising it.
PRAGMA user_version = 1;
CREATE TABLE IF NOT EXISTS settings (profile TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS property (
  id TEXT PRIMARY KEY, listing TEXT NOT NULL UNIQUE, active INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS stay (
  id INTEGER PRIMARY KEY, property_id TEXT NOT NULL REFERENCES property,
  arrival TEXT NOT NULL, guests INTEGER NOT NULL CHECK(guests BETWEEN 1 AND 8),
  nights INTEGER NOT NULL CHECK(nights BETWEEN 1 AND 7),
  due INTEGER NOT NULL, interval_hours REAL NOT NULL, failures INTEGER NOT NULL DEFAULT 0,
  UNIQUE(property_id, arrival, guests, nights)
);
CREATE INDEX IF NOT EXISTS stay_due ON stay(due, arrival, interval_hours);
CREATE INDEX IF NOT EXISTS stay_batch ON stay(arrival, guests, nights, due);
-- A NULL total is a successful observation of no offer. Transport errors never enter this table.
CREATE TABLE IF NOT EXISTS observation (
  stay_id INTEGER NOT NULL REFERENCES stay, observed INTEGER NOT NULL,
  total_cents INTEGER CHECK(total_cents >= 0), PRIMARY KEY(stay_id, observed)
) WITHOUT ROWID;
-- stay_id lookups, including the per-stay max(observed) used by refresh_schedule,
-- are already served by the WITHOUT ROWID primary key (stay_id, observed). The old
-- observation_stay secondary index was an exact duplicate of that key, so it is
-- dropped here for databases that still carry it.
DROP INDEX IF EXISTS observation_stay;
CREATE TABLE IF NOT EXISTS quota (
  singleton INTEGER PRIMARY KEY CHECK(singleton=1), day TEXT, used INTEGER, resume_at INTEGER
);
INSERT OR IGNORE INTO quota VALUES(1,'',0,0);
-- Present only while consecutive provider-wide failures are outstanding.
CREATE TABLE IF NOT EXISTS provider_backoff (
  singleton INTEGER PRIMARY KEY CHECK(singleton=1), failures INTEGER NOT NULL CHECK(failures>0)
);
CREATE VIEW IF NOT EXISTS price_changes AS
WITH history AS (
  SELECT stay_id, observed, total_cents,
    lag(observed) OVER w AS prior_observed, lag(total_cents) OVER w AS prior_cents
  FROM observation WINDOW w AS (PARTITION BY stay_id ORDER BY observed)
)
SELECT * FROM history WHERE prior_observed IS NULL OR prior_cents IS NOT total_cents;
-- Persistent position in the four-request scheduling cycle, shared across UTC days.
CREATE TABLE IF NOT EXISTS rotation (
  singleton INTEGER PRIMARY KEY CHECK(singleton=1), turn INTEGER NOT NULL CHECK(turn BETWEEN 0 AND 3)
);
INSERT OR IGNORE INTO rotation VALUES(1,0);
-- Earliest instant at which the quote is old enough under the cadence then in effect.
-- A shorter interval can apply only after the corresponding arrival window opens.
-- Drop and recreate this view on every writable open so a populated database also
-- receives cadence fixes. Stored interval_hours values may be fractional (1.15
-- times a guest interval); round once to whole seconds before integer arithmetic.
DROP VIEW IF EXISTS refresh_schedule;
CREATE VIEW refresh_schedule AS
WITH latest AS (
  SELECT s.id AS stay_id, CAST(strftime('%s',s.arrival) AS INTEGER) AS arrival_utc,
    CAST(round(s.interval_hours * 3600) AS INTEGER) AS base_seconds, o.observed
  FROM stay s JOIN observation o ON o.stay_id=s.id AND o.observed=(
    SELECT max(h.observed) FROM observation h WHERE h.stay_id=s.id
  )
)
SELECT stay_id, min(
  observed + 14 * base_seconds,
  max(arrival_utc - 90*86400, observed + 7 * base_seconds),
  max(arrival_utc - 30*86400, observed + 3 * base_seconds),
  max(arrival_utc -  7*86400, observed + base_seconds)
) AS due
FROM latest;

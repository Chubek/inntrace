PRAGMA journal_mode=WAL;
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
CREATE TABLE IF NOT EXISTS quota (
  singleton INTEGER PRIMARY KEY CHECK(singleton=1), day TEXT, used INTEGER, resume_at INTEGER
);
INSERT OR IGNORE INTO quota VALUES(1,'',0,0);
CREATE VIEW IF NOT EXISTS price_changes AS
WITH history AS (
  SELECT stay_id, observed, total_cents,
    lag(observed) OVER w AS prior_observed, lag(total_cents) OVER w AS prior_cents
  FROM observation WINDOW w AS (PARTITION BY stay_id ORDER BY observed)
)
SELECT * FROM history WHERE prior_observed IS NULL OR prior_cents IS NOT total_cents;

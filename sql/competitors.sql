CREATE TABLE IF NOT EXISTS competitor_control (
  singleton INTEGER PRIMARY KEY CHECK(singleton=1),
  mode TEXT NOT NULL CHECK(mode IN ('live','fixture')),
  utc_day TEXT NOT NULL DEFAULT '',
  used INTEGER NOT NULL DEFAULT 0 CHECK(used>=0),
  next_start INTEGER NOT NULL DEFAULT 0,
  cooldown_until INTEGER NOT NULL DEFAULT 0,
  paused TEXT,
  throttle_streak INTEGER NOT NULL DEFAULT 0,
  network_streak INTEGER NOT NULL DEFAULT 0,
  latency_ms INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS competitor_target (
  id INTEGER PRIMARY KEY,
  property_id TEXT NOT NULL,
  url TEXT NOT NULL UNIQUE,
  guests INTEGER CHECK(guests BETWEEN 1 AND 50),
  checkin TEXT,
  active INTEGER NOT NULL CHECK(active IN (0,1)),
  due_at INTEGER NOT NULL,
  failures INTEGER NOT NULL DEFAULT 0,
  unchanged INTEGER NOT NULL DEFAULT 0,
  fingerprint TEXT
);
CREATE TRIGGER IF NOT EXISTS competitor_target_owner BEFORE UPDATE OF property_id ON competitor_target
WHEN OLD.property_id <> NEW.property_id BEGIN
  SELECT RAISE(ABORT,'Competitor URL already belongs to a different property');
END;
CREATE INDEX IF NOT EXISTS competitor_due ON competitor_target(due_at,id) WHERE active=1;
CREATE TABLE IF NOT EXISTS competitor_attempt (
  id INTEGER PRIMARY KEY,
  target_id INTEGER NOT NULL REFERENCES competitor_target,
  worker INTEGER NOT NULL CHECK(worker BETWEEN 1 AND 4),
  started_at INTEGER NOT NULL,
  finished_at INTEGER,
  outcome TEXT CHECK(outcome IN ('success','blocked','robots','throttled','upstream','transport','invalid','interrupted')),
  http_status INTEGER CHECK(http_status BETWEEN 100 AND 599),
  CHECK((finished_at IS NULL)=(outcome IS NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS competitor_inflight ON competitor_attempt(target_id) WHERE finished_at IS NULL;
CREATE TABLE IF NOT EXISTS competitor_cache (
  target_id INTEGER PRIMARY KEY REFERENCES competitor_target,
  fetched_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  final_url TEXT NOT NULL,
  metadata TEXT NOT NULL CHECK(json_valid(metadata)),
  markdown TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS competitor_observation (
  attempt_id INTEGER PRIMARY KEY REFERENCES competitor_attempt,
  facts TEXT NOT NULL CHECK(json_type(facts)='object')
);
CREATE VIEW IF NOT EXISTS competitor_history AS
SELECT t.property_id, t.url, t.guests, a.finished_at AS observed_at,
       json_extract(o.facts,'$.name') AS name,
       json_extract(o.facts,'$.address') AS address,
       json_extract(o.facts,'$.rating') AS rating,
       json_extract(o.facts,'$.review_count') AS review_count,
       json_extract(o.facts,'$.displayed_prices') AS displayed_prices,
       o.facts
FROM competitor_observation o
JOIN competitor_attempt a ON a.id=o.attempt_id
JOIN competitor_target t ON t.id=a.target_id;

CREATE VIEW IF NOT EXISTS competitor_cached_pages AS
SELECT t.property_id,t.url,c.*,c.expires_at<=unixepoch() AS stale
FROM competitor_cache c JOIN competitor_target t ON t.id=c.target_id;

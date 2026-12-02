-- Executed once inside BEGIN IMMEDIATE; v1 tables are retained for older reports.
-- Refuse corrupt legacy data before joins could silently omit any rows.
CREATE TEMP TABLE migration_integrity (violations INTEGER CHECK(violations=0));
INSERT INTO migration_integrity SELECT count(*) FROM pragma_foreign_key_check;
CREATE TABLE canonical_property (
  id TEXT PRIMARY KEY NOT NULL CHECK(length(id)>0)
);
CREATE TABLE provider_listing (
  id INTEGER PRIMARY KEY,
  provider TEXT NOT NULL,
  external_id TEXT NOT NULL CHECK(length(external_id)>0),
  property_id TEXT NOT NULL REFERENCES canonical_property,
  UNIQUE(provider,external_id),
  UNIQUE(id,property_id),
  UNIQUE(id,provider)
);
CREATE INDEX listing_property ON provider_listing(property_id,provider);
CREATE TRIGGER listing_identity BEFORE UPDATE ON provider_listing BEGIN
  SELECT RAISE(ABORT,'Provider listing already belongs to a canonical property');
END;
CREATE TABLE survey_profile (
  id TEXT PRIMARY KEY NOT NULL,
  market TEXT NOT NULL CHECK(market GLOB '[a-z][a-z]'),
  currency TEXT NOT NULL CHECK(currency GLOB '[A-Z][A-Z][A-Z]'),
  rooms INTEGER NOT NULL CHECK(rooms=1),
  children INTEGER NOT NULL CHECK(children=0),
  platform TEXT NOT NULL CHECK(platform='desktop')
);
CREATE TABLE itinerary (
  id INTEGER PRIMARY KEY,
  property_id TEXT NOT NULL REFERENCES canonical_property,
  arrival TEXT NOT NULL CHECK(date(arrival,'+0 days') IS arrival),
  departure TEXT GENERATED ALWAYS AS (date(arrival,'+'||nights||' days')) STORED NOT NULL,
  guests INTEGER NOT NULL CHECK(typeof(guests)='integer' AND guests BETWEEN 1 AND 50),
  nights INTEGER NOT NULL CHECK(typeof(nights)='integer' AND nights BETWEEN 1 AND 90),
  UNIQUE(property_id,arrival,guests,nights),
  UNIQUE(id,property_id),
  UNIQUE(id,arrival)
);
CREATE TRIGGER profile_identity BEFORE UPDATE ON survey_profile BEGIN
  SELECT RAISE(ABORT,'Survey profile ID already identifies a different market or currency');
END;
CREATE TRIGGER itinerary_identity BEFORE UPDATE ON itinerary BEGIN
  SELECT RAISE(ABORT,'Itinerary identities are immutable');
END;
CREATE INDEX itinerary_dates ON itinerary(arrival,guests,nights,property_id);
CREATE TABLE ingestion_run (
  id TEXT PRIMARY KEY NOT NULL, started_at INTEGER NOT NULL,
  finished_at INTEGER, outcome TEXT CHECK(outcome IN ('complete','stopped','interrupted','error'))
);
CREATE TABLE worker_health (
  run_id TEXT NOT NULL REFERENCES ingestion_run,
  slot INTEGER NOT NULL CHECK(slot BETWEEN 1 AND 8),
  worker_id TEXT NOT NULL, pid INTEGER NOT NULL, last_heartbeat INTEGER,
  state TEXT NOT NULL CHECK(state IN ('starting','idle','busy','stopped','backoff')),
  restarts INTEGER NOT NULL,
  PRIMARY KEY(run_id,slot)
);
CREATE TABLE provider_control (
  provider TEXT PRIMARY KEY NOT NULL,
  utc_day TEXT NOT NULL DEFAULT '',
  daily_used INTEGER NOT NULL DEFAULT 0 CHECK(daily_used>=0),
  utc_month TEXT NOT NULL DEFAULT '',
  monthly_used INTEGER NOT NULL DEFAULT 0 CHECK(monthly_used>=0),
  next_start_ms INTEGER NOT NULL DEFAULT 0,
  open_until INTEGER NOT NULL DEFAULT 0,
  failure_streak INTEGER NOT NULL DEFAULT 0 CHECK(failure_streak>=0),
  breaker_epoch INTEGER NOT NULL DEFAULT 0,
  policy TEXT CHECK(policy IS NULL OR json_valid(policy))
);
CREATE TABLE survey_stream (
  profile_id TEXT NOT NULL REFERENCES survey_profile,
  provider TEXT NOT NULL REFERENCES provider_control,
  turn INTEGER NOT NULL DEFAULT 0,
  policy TEXT CHECK(policy IS NULL OR json_valid(policy)),
  PRIMARY KEY(profile_id,provider)
);
CREATE TABLE survey_target (
  listing_id INTEGER NOT NULL REFERENCES provider_listing,
  profile_id TEXT NOT NULL REFERENCES survey_profile,
  PRIMARY KEY(listing_id,profile_id)
);
CREATE TABLE request_attempt (
  id TEXT PRIMARY KEY NOT NULL,
  run_id TEXT NOT NULL REFERENCES ingestion_run,
  worker_id TEXT NOT NULL,
  lease_token TEXT NOT NULL UNIQUE,
  profile_id TEXT NOT NULL,
  provider TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('stay','calendar')),
  reserved_at INTEGER NOT NULL,
  started_at_ms INTEGER,
  lease_until INTEGER NOT NULL,
  breaker_epoch INTEGER NOT NULL,
  finished_at INTEGER,
  outcome TEXT CHECK(outcome IN ('success','partial','error','abandoned')),
  failure TEXT CHECK(failure IN ('auth','throttled','upstream','transport','invalid_response',
    'rejected','incomplete','worker_exit','timeout','interrupted','protocol','deferred')),
  http_status INTEGER CHECK(http_status BETWEEN 100 AND 599),
  retry_after INTEGER CHECK(retry_after>=0),
  CHECK((finished_at IS NULL)=(outcome IS NULL)),
  FOREIGN KEY(profile_id,provider) REFERENCES survey_stream,
  UNIQUE(id,profile_id,provider)
);
CREATE INDEX attempt_active ON request_attempt(provider,lease_until) WHERE finished_at IS NULL;
CREATE INDEX attempt_recent ON request_attempt(reserved_at,provider,outcome);
CREATE INDEX attempt_run ON request_attempt(run_id,provider,profile_id,outcome);
CREATE TABLE survey_job (
  id INTEGER PRIMARY KEY,
  itinerary_id INTEGER NOT NULL,
  arrival TEXT NOT NULL,
  property_id TEXT NOT NULL,
  listing_id INTEGER NOT NULL,
  provider TEXT NOT NULL,
  profile_id TEXT NOT NULL,
  active INTEGER NOT NULL CHECK(active IN (0,1)),
  supported INTEGER NOT NULL DEFAULT 1 CHECK(supported IN (0,1)),
  due INTEGER NOT NULL,
  failures INTEGER NOT NULL DEFAULT 0 CHECK(failures>=0),
  last_state TEXT CHECK(last_state IN ('available','unavailable','unsupported')),
  last_observed INTEGER,
  last_source_at INTEGER,
  fresh_until INTEGER,
  force_stay INTEGER NOT NULL DEFAULT 0 CHECK(force_stay IN (0,1)),
  request_id TEXT,
  FOREIGN KEY(itinerary_id,property_id) REFERENCES itinerary(id,property_id),
  FOREIGN KEY(itinerary_id,arrival) REFERENCES itinerary(id,arrival),
  FOREIGN KEY(listing_id,property_id) REFERENCES provider_listing(id,property_id),
  FOREIGN KEY(listing_id,provider) REFERENCES provider_listing(id,provider),
  FOREIGN KEY(profile_id,provider) REFERENCES survey_stream,
  FOREIGN KEY(request_id,profile_id,provider) REFERENCES request_attempt(id,profile_id,provider),
  UNIQUE(itinerary_id,listing_id,profile_id),
  UNIQUE(id,profile_id,provider)
);
CREATE TRIGGER job_identity BEFORE UPDATE OF itinerary_id,arrival,property_id,listing_id,provider,profile_id ON survey_job
BEGIN
  SELECT RAISE(ABORT,'Survey job identity is immutable');
END;
CREATE INDEX job_queue ON survey_job(profile_id,provider,due)
  WHERE active=1 AND supported=1 AND request_id IS NULL;
CREATE INDEX job_initial ON survey_job(profile_id,provider,arrival,due,id)
  WHERE active=1 AND supported=1 AND request_id IS NULL AND last_observed IS NULL;
CREATE INDEX job_refresh ON survey_job(profile_id,provider,due,arrival,id)
  WHERE active=1 AND supported=1 AND request_id IS NULL AND last_observed IS NOT NULL;
CREATE INDEX job_lease ON survey_job(request_id) WHERE request_id IS NOT NULL;
CREATE INDEX job_listing ON survey_job(listing_id,profile_id,arrival);
CREATE TABLE attempt_job (
  request_id TEXT NOT NULL, job_id INTEGER NOT NULL, profile_id TEXT NOT NULL, provider TEXT NOT NULL,
  FOREIGN KEY(request_id,profile_id,provider) REFERENCES request_attempt(id,profile_id,provider),
  FOREIGN KEY(job_id,profile_id,provider) REFERENCES survey_job(id,profile_id,provider),
  PRIMARY KEY(request_id,job_id)
);
CREATE TABLE quote_observation (
  id INTEGER PRIMARY KEY,
  job_id INTEGER NOT NULL, profile_id TEXT NOT NULL, provider TEXT NOT NULL,
  request_id TEXT,
  observed_at INTEGER NOT NULL CHECK(typeof(observed_at)='integer'),
  upstream_at INTEGER CHECK(upstream_at IS NULL OR typeof(upstream_at)='integer'),
  availability TEXT NOT NULL CHECK(availability IN ('available','unavailable','unsupported')),
  amount_minor INTEGER CHECK(typeof(amount_minor)='integer' AND amount_minor>=0 OR amount_minor IS NULL),
  currency TEXT NOT NULL CHECK(currency GLOB '[A-Z][A-Z][A-Z]'),
  tax TEXT NOT NULL CHECK(tax IN ('included','excluded','unknown')),
  provenance TEXT NOT NULL,
  cache_state TEXT NOT NULL CHECK(cache_state IN ('fresh','cached','unknown','synthetic')),
  FOREIGN KEY(job_id,profile_id,provider) REFERENCES survey_job(id,profile_id,provider),
  FOREIGN KEY(request_id,job_id) REFERENCES attempt_job,
  CHECK((amount_minor IS NOT NULL)=(availability='available')),
  UNIQUE(request_id,job_id)
);
CREATE INDEX quote_history ON quote_observation(job_id,observed_at,id);
CREATE TRIGGER quote_currency_insert BEFORE INSERT ON quote_observation
WHEN NEW.currency<>(SELECT currency FROM survey_profile WHERE id=NEW.profile_id)
BEGIN
  SELECT RAISE(ABORT,'Observation currency does not match profile');
END;
CREATE TRIGGER quote_immutable BEFORE UPDATE ON quote_observation BEGIN
  SELECT RAISE(ABORT,'Quote observations are immutable');
END;
CREATE TRIGGER quote_append_only BEFORE DELETE ON quote_observation BEGIN
  SELECT RAISE(ABORT,'Quote observations are append-only');
END;
CREATE VIEW quote_changes AS
WITH history AS (
  SELECT o.*, lag(id) OVER w AS prior_id, lag(amount_minor) OVER w AS prior_amount,
         lag(availability) OVER w AS prior_availability, lag(tax) OVER w AS prior_tax
  FROM quote_observation o WINDOW w AS (PARTITION BY job_id ORDER BY observed_at,id)
)
SELECT * FROM history WHERE prior_id IS NULL OR prior_amount IS NOT amount_minor
  OR prior_availability IS NOT availability OR prior_tax IS NOT tax;

-- Import known legacy streams into their default profile; preserve unidentified sources separately.
CREATE TEMP TABLE legacy_context AS
WITH config AS (SELECT coalesce((SELECT profile FROM settings LIMIT 1),'legacy') AS original),
     parts AS (
       SELECT original, substr(original,1,instr(original||'/','/')-1) AS source,
              substr(original,instr(original,'/')+1,2) AS market FROM config
     )
SELECT CASE WHEN source IN ('demo','booking','booking-sandbox','google') THEN source ELSE 'legacy' END AS provider,
       CASE WHEN market GLOB '[a-z][a-z]' AND
           original=source||'/'||market||'/desktop/EUR/one-room' THEN market ELSE 'nl' END AS market,
       CASE WHEN source IN ('demo','booking','booking-sandbox','google') AND
           original=source||'/'||market||'/desktop/EUR/one-room' AND market GLOB '[a-z][a-z]'
            THEN market||'/EUR' WHEN original='demo' THEN 'nl/EUR' ELSE 'legacy' END AS profile_id
FROM parts WHERE EXISTS (SELECT 1 FROM property);
INSERT INTO canonical_property SELECT id FROM property;
INSERT INTO survey_profile SELECT profile_id,market,'EUR',1,0,'desktop' FROM legacy_context;
INSERT INTO provider_control(provider,utc_day,daily_used,utc_month,monthly_used,next_start_ms,open_until,failure_streak)
  SELECT provider,coalesce(day,''),coalesce(used,0),substr(coalesce(day,''),1,7),coalesce(used,0),
         coalesce(resume_at,0)*1000,coalesce(resume_at,0),
         coalesce((SELECT failures FROM provider_backoff WHERE singleton=1),0)
  FROM legacy_context CROSS JOIN quota WHERE singleton=1;
INSERT INTO survey_stream(profile_id,provider,turn)
  SELECT profile_id,provider,(SELECT turn FROM rotation WHERE singleton=1) FROM legacy_context;
INSERT INTO provider_listing(provider,external_id,property_id)
  SELECT c.provider,p.listing,p.id FROM property p CROSS JOIN legacy_context c;
INSERT INTO survey_target
  SELECT l.id,c.profile_id FROM provider_listing l JOIN property p ON p.id=l.property_id
  CROSS JOIN legacy_context c WHERE p.active=1;
INSERT INTO itinerary(id,property_id,arrival,guests,nights)
  SELECT id,property_id,arrival,guests,nights FROM stay;
INSERT INTO survey_job(id,itinerary_id,arrival,property_id,listing_id,provider,profile_id,active,due,failures,
                      last_observed,last_source_at,last_state,fresh_until)
  SELECT s.id,s.id,s.arrival,s.property_id,l.id,c.provider,c.profile_id,p.active,s.due,s.failures,o.observed,o.observed,
    CASE WHEN o.observed IS NULL THEN NULL WHEN o.total_cents IS NULL THEN 'unavailable' ELSE 'available' END,
    CASE WHEN o.observed IS NOT NULL THEN s.due END
  FROM stay s JOIN property p ON p.id=s.property_id JOIN provider_listing l ON l.property_id=p.id
  CROSS JOIN legacy_context c LEFT JOIN observation o ON o.stay_id=s.id AND o.observed=(
    SELECT max(h.observed) FROM observation h WHERE h.stay_id=s.id);
INSERT INTO quote_observation(job_id,profile_id,provider,observed_at,availability,amount_minor,
                              currency,tax,provenance,cache_state)
  SELECT stay_id,profile_id,provider,observed,
    CASE WHEN total_cents IS NULL THEN 'unavailable' ELSE 'available' END,
    total_cents,'EUR','unknown','legacy_v1','unknown' FROM observation CROSS JOIN legacy_context
  ORDER BY stay_id,observed;
INSERT INTO migration_integrity SELECT count(*) FROM pragma_foreign_key_check;
INSERT INTO migration_integrity
  SELECT abs((SELECT count(*) FROM observation)-(SELECT count(*) FROM quote_observation));
DROP TABLE migration_integrity;
DROP TABLE legacy_context;
PRAGMA user_version = 2;

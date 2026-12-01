-- Read-only collection state and integrity snapshot for the caller's UTC window.
-- Normal quota, cooldown, retry and rotation values are reported, not treated as errors.
WITH RECURSIVE dates(arrival) AS (
  SELECT %{today}
  UNION ALL
  SELECT date(arrival,'+1 day') FROM dates WHERE arrival < %{horizon}
), active_properties AS (
  SELECT id FROM property WHERE active=1
), expected AS (
  SELECT p.id AS property_id, d.arrival
  FROM active_properties p CROSS JOIN dates d
), planned AS (
  SELECT property_id, arrival, count(*) AS stays
  FROM stay
  WHERE arrival BETWEEN %{today} AND %{horizon}
  GROUP BY property_id, arrival
), quota_state AS (
  SELECT day, used, resume_at FROM quota WHERE singleton=1
), rotation_state AS (
  SELECT turn FROM rotation WHERE singleton=1
), backoff_state AS (
  SELECT failures FROM provider_backoff WHERE singleton=1
)
SELECT
  (SELECT profile FROM settings LIMIT 1) AS profile,
  (SELECT day FROM quota_state) AS quota_day,
  (SELECT used FROM quota_state) AS quota_used,
  (SELECT resume_at FROM quota_state) AS quota_resume_at,
  (SELECT turn FROM rotation_state) AS rotation_turn,
  coalesce((SELECT failures FROM backoff_state), 0) AS backoff_failures,
  (SELECT count(*) FROM property WHERE active=1) AS active_properties,
  (SELECT count(*) FROM property WHERE active=0) AS inactive_properties,
  (SELECT count(*) FROM stay s JOIN property p ON p.id=s.property_id
     WHERE p.active=1 AND s.arrival BETWEEN %{today} AND %{horizon}) AS planned_stays,
  (SELECT count(DISTINCT o.stay_id) FROM observation o
     JOIN stay s ON s.id=o.stay_id JOIN property p ON p.id=s.property_id
     WHERE p.active=1 AND s.arrival BETWEEN %{today} AND %{horizon}) AS observed_stays,
  (SELECT count(*) FROM observation) AS observations,
  (SELECT datetime(max(observed),'unixepoch') FROM observation) AS latest_observed_utc,
  (SELECT count(*) FROM expected e
     LEFT JOIN planned p ON p.property_id=e.property_id AND p.arrival=e.arrival
     WHERE coalesce(p.stays,0) < %{combinations}) AS incomplete_arrivals,
  (SELECT count(*) FROM stay s JOIN property p ON p.id=s.property_id
     WHERE p.active=1 AND s.arrival BETWEEN %{today} AND %{horizon} AND s.due<=%{now}) AS due_stays,
  (SELECT count(*) FROM stay s JOIN property p ON p.id=s.property_id
     WHERE p.active=1 AND s.arrival BETWEEN %{today} AND %{horizon} AND s.failures>0) AS awaiting_retry,
  (SELECT count(*) FROM observation o LEFT JOIN stay s ON s.id=o.stay_id
     WHERE s.id IS NULL) AS orphan_observations,
  (SELECT count(*) FROM observation
     WHERE typeof(observed) <> 'integer'
        OR (total_cents IS NOT NULL AND (typeof(total_cents) <> 'integer' OR total_cents < 0))) AS invalid_observations,
  (SELECT count(*) FROM stay
     WHERE typeof(due) <> 'integer' OR guests NOT BETWEEN 1 AND 8
        OR nights NOT BETWEEN 1 AND 7 OR date(arrival) IS NULL OR date(arrival) <> arrival) AS invalid_stays,
  (SELECT count(*) FROM property
     WHERE listing IS NULL OR listing = '' OR typeof(active) <> 'integer' OR active NOT IN (0,1)) AS invalid_properties,
  (SELECT count(*) FROM quota
     WHERE singleton<>1 OR typeof(used) <> 'integer' OR typeof(resume_at) <> 'integer') AS invalid_quota,
  (SELECT count(*) FROM rotation
     WHERE singleton<>1 OR typeof(turn) <> 'integer' OR turn NOT BETWEEN 0 AND 3) AS invalid_rotation,
  (SELECT count(*) FROM provider_backoff
     WHERE singleton<>1 OR typeof(failures) <> 'integer' OR failures <= 0) AS invalid_backoff,
  (SELECT count(*) FROM quota) AS quota_rows,
  (SELECT count(*) FROM rotation) AS rotation_rows;

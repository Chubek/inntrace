-- One current state per planned stay. Unavailable offers count as observed.
WITH current_state AS (
  SELECT p.id AS property_id, s.id AS stay_id, s.due, s.failures,
    o.observed, o.total_cents
  FROM property p
  LEFT JOIN stay s ON s.property_id=p.id AND s.arrival BETWEEN %{today} AND %{horizon}
  LEFT JOIN observation o ON o.stay_id=s.id AND o.observed=(
    SELECT max(h.observed) FROM observation h WHERE h.stay_id=s.id
  )
  WHERE p.active=1
)
SELECT property_id, count(stay_id) AS planned, count(observed) AS observed,
  count(stay_id)-count(observed) AS unseen,
  count(total_cents) AS priced, count(observed)-count(total_cents) AS no_offer,
  count(*) FILTER (WHERE due<=%{now}) AS due,
  count(*) FILTER (WHERE failures>0) AS awaiting_retry,
  datetime(max(observed),'unixepoch') AS last_observed_utc
FROM current_state GROUP BY property_id ORDER BY property_id;

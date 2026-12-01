-- Directly observed one-night price: the latest priced nights=1 observation per (property, arrival).
-- Select the latest observation per stay before excluding NULL totals, so a stay whose most
-- recent state is a no-offer is omitted rather than falling back to an earlier priced quote.
WITH latest AS (
  SELECT s.property_id, s.arrival, o.total_cents, o.observed
  FROM stay s JOIN observation o ON o.stay_id=s.id AND o.observed=(
    SELECT max(h.observed) FROM observation h WHERE h.stay_id=s.id
  )
  WHERE s.nights=1 AND s.guests=%{guests}
    AND s.arrival BETWEEN %{start} AND %{finish}
    AND s.property_id IN (%{properties})
)
SELECT property_id, arrival, total_cents, datetime(observed,'unixepoch') AS observed_utc
FROM latest
WHERE total_cents IS NOT NULL
ORDER BY arrival, property_id;

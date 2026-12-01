-- One most recently observed quote per selected property and arrival.
WITH latest AS (
  SELECT s.arrival, o.total_cents, o.observed
  FROM stay s JOIN observation o ON o.stay_id=s.id AND o.observed=(
    SELECT max(h.observed) FROM observation h WHERE h.stay_id=s.id
  )
  WHERE s.arrival BETWEEN %{start} AND %{finish} AND s.guests=%{guests}
    AND s.nights=%{nights} AND s.property_id IN (%{properties})
), ranked AS (
  SELECT *, row_number() OVER (PARTITION BY arrival ORDER BY total_cents)-1 AS i,
    count(*) OVER (PARTITION BY arrival) AS n FROM latest
  WHERE total_cents IS NOT NULL
), targets AS (
  SELECT *, (n-1)*p/10 AS lower_rank, (n-1)*p%%10 AS weight, p
  FROM ranked CROSS JOIN (SELECT 4 AS p UNION ALL SELECT 5)
), endpoints AS (
  SELECT arrival,n,p,weight,MIN(observed) AS oldest_observation,
    MAX(total_cents) FILTER (WHERE i=lower_rank) AS lo,
    MAX(total_cents) FILTER (WHERE i=lower_rank+1) AS hi
  FROM targets GROUP BY arrival,n,p
), parts AS (
  -- Split before multiplying so that large integer cents remain exact.
  SELECT *, (coalesce(hi,lo)-lo) AS span FROM endpoints
), quantiles AS (
  SELECT arrival,n,p,oldest_observation,
    lo + (span/10)*weight + ((span%%10)*weight)/10 AS cents,
    ((span%%10)*weight)%%10 AS tenths
  FROM parts
), pivoted AS (
  SELECT arrival,n,MIN(oldest_observation) AS oldest_observation,
    MAX(cents) FILTER (WHERE p=4) AS p40, MAX(tenths) FILTER (WHERE p=4) AS t40,
    MAX(cents) FILTER (WHERE p=5) AS p50, MAX(tenths) FILTER (WHERE p=5) AS t50
  FROM quantiles GROUP BY arrival,n
), displayed AS (
  SELECT *, (p40 + (t40>=5))/100.0 AS p40_eur, (p50 + (t50>=5))/100.0 AS p50_eur
  FROM pivoted
)
SELECT arrival,n AS available_properties,datetime(oldest_observation,'unixepoch') AS oldest_quote_utc,
  p40_eur,p50_eur,
  CASE WHEN p50-p40<500 OR (p50-p40=500 AND t50<t40) THEN p40_eur ELSE p50_eur END AS selected_eur
FROM displayed ORDER BY arrival;

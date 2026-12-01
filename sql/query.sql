-- One most recently observed quote per selected property and arrival.
WITH latest AS (
  SELECT s.arrival, o.total_cents, o.observed,
         row_number() OVER (PARTITION BY s.id ORDER BY o.observed DESC) AS recency
  FROM stay s JOIN observation o ON o.stay_id=s.id
  WHERE s.arrival BETWEEN %{start} AND %{finish} AND s.guests=%{guests}
    AND s.nights=%{nights} AND s.property_id IN (%{properties})
), ranked AS (
  SELECT *, row_number() OVER (PARTITION BY arrival ORDER BY total_cents)-1 AS i,
    count(*) OVER (PARTITION BY arrival) AS n FROM latest
  WHERE recency=1 AND total_cents IS NOT NULL
), targets AS (
  SELECT *, (n-1)*p AS pos, p FROM ranked CROSS JOIN (SELECT 0.4 AS p UNION ALL SELECT 0.5)
), quantiles AS (
  SELECT arrival,n,p,MIN(observed) AS oldest_observation,
    SUM(CASE WHEN i=CAST(pos AS INTEGER) THEN total_cents*(1-(pos-i))
             WHEN i=CAST(pos AS INTEGER)+1 THEN total_cents*(pos-(i-1)) ELSE 0 END) AS cents
  FROM targets GROUP BY arrival,n,p
), pivoted AS (
  SELECT arrival,n,oldest_observation,MAX(CASE WHEN p=0.4 THEN cents END) AS p40,
    MAX(CASE WHEN p=0.5 THEN cents END) AS p50 FROM quantiles GROUP BY arrival,n
)
SELECT arrival,n AS available_properties,datetime(oldest_observation,'unixepoch') AS oldest_quote_utc,
  round(p40/100,2) AS p40_eur, round(p50/100,2) AS p50_eur,
  round((CASE WHEN round(p50-p40,6)<500 THEN p40 ELSE p50 END)/100,2) AS selected_eur
FROM pivoted ORDER BY arrival;

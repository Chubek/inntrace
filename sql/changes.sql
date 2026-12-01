-- Price-change events for a single stay, matching the price_changes view: the initial
-- observation and every later change in amount or availability. The stay is resolved first,
-- then its observations are read through the observation primary key so only that stay is read.
WITH target AS (
  SELECT id FROM stay WHERE property_id=%{property} AND arrival=%{arrival}
    AND guests=%{guests} AND nights=%{nights}
), history AS (
  SELECT observed, total_cents,
    lag(observed) OVER (ORDER BY observed) AS prior_observed,
    lag(total_cents) OVER (ORDER BY observed) AS prior_cents
  FROM observation WHERE stay_id=(SELECT id FROM target)
)
SELECT datetime(observed,'unixepoch') AS observed_utc,
       prior_cents, total_cents, total_cents - prior_cents AS change_cents
FROM history
WHERE prior_observed IS NULL OR prior_cents IS NOT total_cents
ORDER BY observed;

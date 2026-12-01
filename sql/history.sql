WITH checks AS (
  SELECT o.observed, o.total_cents,
         lag(o.total_cents) OVER (ORDER BY o.observed) AS prior_cents
  FROM observation o WHERE o.stay_id=(
    SELECT id FROM stay WHERE property_id=%{property} AND arrival=%{arrival}
      AND guests=%{guests} AND nights=%{nights}
  )
), numbered AS (
  SELECT *, sum(total_cents IS NOT prior_cents) OVER (ORDER BY observed) AS period
  FROM checks
), periods AS (
  SELECT min(observed) AS first_seen, max(observed) AS last_seen, count(*) AS checks, total_cents
  FROM numbered GROUP BY period, total_cents
)
SELECT datetime(first_seen,'unixepoch') AS first_seen_utc,
       datetime(last_seen,'unixepoch') AS last_confirmed_utc, checks,
       CASE WHEN total_cents IS NULL THEN 'no_offer' ELSE 'priced' END AS availability,
       total_cents / 100.0 AS total_eur,
       (total_cents - lag(total_cents) OVER (ORDER BY first_seen)) / 100.0 AS change_eur
FROM periods ORDER BY first_seen;

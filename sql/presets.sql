-- Configured property registry with planning and observation counts for the current
-- rolling arrival window (today UTC through today + 364 days).
SELECT p.id, p.listing, p.active,
  (SELECT count(*) FROM stay s
     WHERE s.property_id=p.id
       AND s.arrival BETWEEN strftime('%Y-%m-%d','now') AND date('now','+364 days')) AS planned,
  (SELECT count(DISTINCT o.stay_id) FROM observation o JOIN stay s ON s.id=o.stay_id
     WHERE s.property_id=p.id
       AND s.arrival BETWEEN strftime('%Y-%m-%d','now') AND date('now','+364 days')) AS observed
FROM property p
ORDER BY p.id;

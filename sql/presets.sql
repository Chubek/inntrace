-- Configured property registry with planning and observation counts for the caller's
-- UTC rolling arrival window. The Ruby caller validates and encodes both date literals,
-- so this report agrees with status and audit even at a UTC day boundary.
SELECT p.id, p.listing, p.active,
  (SELECT count(*) FROM stay s
     WHERE s.property_id=p.id
       AND s.arrival BETWEEN %{today} AND %{horizon}) AS planned,
  (SELECT count(DISTINCT o.stay_id) FROM observation o JOIN stay s ON s.id=o.stay_id
     WHERE s.property_id=p.id
       AND s.arrival BETWEEN %{today} AND %{horizon}) AS observed
FROM property p
ORDER BY p.id;

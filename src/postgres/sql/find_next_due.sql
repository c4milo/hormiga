-- $1 the kinds and $2 the versions that the process can run, $3 the time now.
-- When the next workflow is due that this process can run. A row that is due now is one that another process
-- had locked, and that process gives it a new time.
SELECT due
FROM hormiga_workflows
WHERE ended IS NULL
  AND due > $3
  AND (kind, version) IN (SELECT registered.kind, registered.version FROM unnest($1::text[], $2::int8[]) AS registered (kind, version))
ORDER BY due
LIMIT 1

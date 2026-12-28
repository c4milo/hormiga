-- $1 the kinds and $2 the versions that the process can run, $3 the time now, $4 the end of the lease.
-- The workflow that has been due for the longest time. A row that another process is about to claim or to
-- change is locked, and this statement skips it.
WITH first_due AS (
  SELECT kind, id
  FROM hormiga_workflows
  WHERE ended IS NULL
    AND due <= $3
    AND (kind, version) IN (SELECT registered.kind, registered.version FROM unnest($1::text[], $2::int8[]) AS registered (kind, version))
  ORDER BY due
  LIMIT 1
  FOR UPDATE SKIP LOCKED
)
UPDATE hormiga_workflows AS workflow
SET fence = workflow.fence + 1, due = $4
FROM first_due
WHERE workflow.kind = first_due.kind AND workflow.id = first_due.id
RETURNING
  workflow.kind, workflow.id, workflow.version, workflow.fence, workflow.input, workflow.retries, workflow.failed_attempts,
  workflow.last_step, workflow.last_error

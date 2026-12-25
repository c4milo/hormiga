-- $1 the kinds and $2 the versions that the process can run, $3 the time now, $4 the end of the lease.
-- The workflow that has been due for the longest time. A row that another process is about to take or to
-- change is locked, and this statement skips it.
WITH first_due AS (
  SELECT kind, id
  FROM durable_workflows
  WHERE ended IS NULL
    AND due <= $3
    AND (kind, version) IN (SELECT known.kind, known.version FROM unnest($1::text[], $2::int8[]) AS known (kind, version))
  ORDER BY due
  LIMIT 1
  FOR UPDATE SKIP LOCKED
)
UPDATE durable_workflows AS workflow
SET fence = workflow.fence + 1, due = $4
FROM first_due
WHERE workflow.kind = first_due.kind AND workflow.id = first_due.id
RETURNING
  workflow.kind, workflow.id, workflow.version, workflow.fence, workflow.input, workflow.waits, workflow.attempts,
  workflow.last_step, workflow.last_error

-- $1 kind, $2 id, $3 fence, $4 the new end of the lease.
-- No row when the process has lost the workflow.
UPDATE durable_workflows
SET due = $4
WHERE kind = $1 AND id = $2 AND fence = $3 AND ended IS NULL
RETURNING kind

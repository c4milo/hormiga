-- $1 kind, $2 id, $3 fence, $4 the time of the next try, $5 retries, $6 failed attempts, $7 the last error, or nothing.
-- No row when the process has lost the workflow.
UPDATE hormiga_workflows
SET due = $4, retries = $5, failed_attempts = $6, last_error = $7
WHERE kind = $1 AND id = $2 AND fence = $3 AND ended IS NULL
RETURNING kind

-- $1 kind, $2 id, $3 fence, $4 the time now, $5 the result or null, $6 the error name or null.
-- No row when the process has lost the workflow, or when it has ended.
UPDATE hormiga_workflows
SET ended = $4, result = $5, error_name = $6
WHERE kind = $1 AND id = $2 AND fence = $3 AND ended IS NULL
RETURNING kind

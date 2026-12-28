-- $1 kind, $2 id.
-- No row when there is no such workflow.
SELECT ended IS NOT NULL AS is_ended, result, error_name
FROM hormiga_workflows
WHERE kind = $1 AND id = $2

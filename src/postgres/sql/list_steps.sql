-- $1 kind, $2 the ID of the workflow, $3 the most rows.
-- It runs after the claim, as a statement of its own. A statement sees the rows from before its start, so the
-- claim could miss a step that the last process saved just before it lost the workflow.
SELECT name, step_id, result, error_name
FROM hormiga_steps
WHERE kind = $1 AND workflow_id = $2
ORDER BY finished
LIMIT $3

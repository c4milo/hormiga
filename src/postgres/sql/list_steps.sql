-- $1 kind, $2 the ID of the workflow, $3 the most rows.
-- It runs after the take, as a statement of its own. A statement sees the rows from before its start, so the
-- take could miss a step that the last process saved just before it lost the workflow.
SELECT name, step_id, result, refusal
FROM workflow_steps
WHERE kind = $1 AND workflow_id = $2
LIMIT $3

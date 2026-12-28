-- $1 kind, $2 the ID of the workflow, $3 fence, $4 the name of the step, $5 its ID or null, $6 the time now,
-- $7 the result or null, $8 the error name or null.
-- No row when the process has lost the workflow. The lock keeps another process from the workflow until the
-- step is saved.
WITH held AS (
  SELECT kind, id
  FROM hormiga_workflows
  WHERE kind = $1 AND id = $2 AND fence = $3 AND ended IS NULL
  FOR UPDATE
), saved AS (
  INSERT INTO hormiga_steps (kind, workflow_id, name, step_id, finished, result, error_name)
  SELECT held.kind, held.id, $4, $5, $6, $7, $8
  FROM held
  ON CONFLICT DO NOTHING
  RETURNING kind, workflow_id
), counted AS (
  UPDATE hormiga_workflows AS workflow
  SET retries = 0, failed_attempts = 0, last_error = '', last_step = $6
  FROM saved
  WHERE workflow.kind = saved.kind AND workflow.id = saved.workflow_id
)
SELECT EXISTS (SELECT FROM saved) AS is_saved
FROM held

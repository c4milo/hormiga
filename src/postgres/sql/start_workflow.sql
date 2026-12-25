-- $1 kind, $2 id, $3 version, $4 input, $5 the time now.
-- One row for a new workflow, and none when it is there already.
INSERT INTO durable_workflows (kind, id, version, input, started, due, last_step)
VALUES ($1, $2, $3, $4, $5, $5, $5)
ON CONFLICT (kind, id) DO NOTHING
RETURNING kind

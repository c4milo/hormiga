-- The tables of hormiga's storage. A version that a database has never changes: a change is a new file.

CREATE TABLE durable_workflows (
  kind text NOT NULL,
  id uuid NOT NULL,
  -- The version of the function that runs it.
  version bigint NOT NULL,
  input json NOT NULL,
  started timestamptz NOT NULL,
  -- When a process may take it: the next try, or the end of the lease of the process that has it.
  due timestamptz NOT NULL,
  -- One more each time that a process takes the workflow. A write with an older number changes nothing.
  fence bigint NOT NULL DEFAULT 0,
  -- The waits, and the tries without an answer, since the last finished step.
  waits bigint NOT NULL DEFAULT 0,
  attempts bigint NOT NULL DEFAULT 0,
  -- The time of the last finished step, or of the start.
  last_step timestamptz NOT NULL,
  last_error text NOT NULL DEFAULT '',
  -- Null until the workflow ends. Then it has a result, or the name of the error that refused it.
  ended timestamptz,
  result json,
  refusal text,
  PRIMARY KEY (kind, id),
  CHECK (num_nonnulls(result, refusal) = CASE WHEN ended IS NULL THEN 0 ELSE 1 END)
);

-- Each process looks here for work, so ended workflows are not in it.
CREATE INDEX durable_workflows_due ON durable_workflows (due) WHERE ended IS NULL;

CREATE TABLE durable_steps (
  kind text NOT NULL,
  workflow_id uuid NOT NULL,
  name text NOT NULL,
  -- For a step inside a loop.
  step_id uuid,
  finished timestamptz NOT NULL,
  -- A finished step has a result, or the name of the error that refused it.
  result json,
  refusal text,
  -- The first save of a step wins. Two steps with one name and no ID are the same step.
  UNIQUE NULLS NOT DISTINCT (kind, workflow_id, name, step_id),
  FOREIGN KEY (kind, workflow_id) REFERENCES durable_workflows (kind, id) ON DELETE CASCADE,
  CHECK (num_nonnulls(result, refusal) = 1)
);

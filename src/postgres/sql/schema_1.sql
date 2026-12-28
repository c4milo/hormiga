-- The tables of hormiga's storage. A version that a database has never changes: a change is a new file.

CREATE TABLE hormiga_workflows (
  kind text NOT NULL,
  id uuid NOT NULL,
  -- The version of the function that runs it.
  version bigint NOT NULL,
  input json NOT NULL,
  started timestamptz NOT NULL,
  -- When a process may claim it: the next try, or the end of the lease of the process that has it.
  due timestamptz NOT NULL,
  -- One more each time that a process claims the workflow. A write with an older number changes nothing.
  fence bigint NOT NULL DEFAULT 0,
  -- The retries that were scheduled, and the tries that failed, since the last finished step.
  retries bigint NOT NULL DEFAULT 0,
  failed_attempts bigint NOT NULL DEFAULT 0,
  -- The time of the last finished step, or of the start.
  last_step timestamptz NOT NULL,
  last_error text NOT NULL DEFAULT '',
  -- Null until the workflow ends. Then it has a result, or the name of the terminal error that ended it.
  ended timestamptz,
  result json,
  error_name text,
  PRIMARY KEY (kind, id),
  CHECK (num_nonnulls(result, error_name) = CASE WHEN ended IS NULL THEN 0 ELSE 1 END)
);

-- Each process finds due workflows here, so ended workflows are not in it.
CREATE INDEX hormiga_workflows_due ON hormiga_workflows (due) WHERE ended IS NULL;

CREATE TABLE hormiga_steps (
  kind text NOT NULL,
  workflow_id uuid NOT NULL,
  name text NOT NULL,
  -- For a step inside a loop.
  step_id uuid,
  finished timestamptz NOT NULL,
  -- A finished step has a result, or the name of the terminal error that ended it.
  result json,
  error_name text,
  -- The first save of a step wins. Two steps with one name and no ID are the same step.
  UNIQUE NULLS NOT DISTINCT (kind, workflow_id, name, step_id),
  FOREIGN KEY (kind, workflow_id) REFERENCES hormiga_workflows (kind, id) ON DELETE CASCADE,
  CHECK (num_nonnulls(result, error_name) = 1)
);

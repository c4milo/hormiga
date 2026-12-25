-- $1 a time.
-- The workflow that has been due for the longest time, when it was due before $1.
SELECT kind, id, version, due
FROM durable_workflows
WHERE ended IS NULL AND due < $1
ORDER BY due
LIMIT 1

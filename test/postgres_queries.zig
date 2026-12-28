//! The statements with which the tests read the server.
const std = @import("std");
const hormiga_postgres = @import("hormiga_postgres");
const trompa = @import("trompa");

pub const FindSaved = trompa.Statement(
    \\SELECT input, ended IS NOT NULL AS is_ended, coalesce(result::text, error_name, '') AS outcome, error_name IS NOT NULL AS is_failed,
    \\  fence, due, failed_attempts, last_error,
    \\  (SELECT count(*) FROM hormiga_steps WHERE kind = $1 AND workflow_id = $2) AS steps,
    \\  EXISTS (SELECT FROM hormiga_steps WHERE kind = $1 AND workflow_id = $2 AND error_name IS NOT NULL) AS has_failed_step
    \\FROM hormiga_workflows WHERE kind = $1 AND id = $2
, struct { kind: []const u8, id: trompa.Uuid }, struct {
    input: trompa.Json,
    is_ended: bool,
    outcome: []const u8,
    is_failed: bool,
    fence: i64,
    due: trompa.Timestamp,
    failed_attempts: i64,
    last_error: []const u8,
    steps: i64,
    has_failed_step: bool,
});

/// Whether a session sleeps in the trigger of a test.
pub const FindSleeper = trompa.Statement(
    \\SELECT EXISTS (SELECT FROM pg_stat_activity WHERE wait_event = 'PgSleep') AS is_asleep
, struct {}, struct { is_asleep: bool });

pub const ExplainClaim = Explain("$4 the end of the lease");
pub const ExplainNextDue = Explain("When the next workflow is due");
pub const ExplainAbandoned = Explain("when it was due before $1");

pub const all = [_]type{ FindSaved, FindSleeper, ExplainClaim, ExplainNextDue, ExplainAbandoned };

/// The plan of the storage's own statement whose SQL or comment has this text, for the same parameters.
fn Explain(comptime text: []const u8) type {
    @setEvalBranchQuota(100_000);
    const S = for (hormiga_postgres.statements) |S| {
        if (std.mem.find(u8, S.description.sql, text) != null) break S;
    } else @compileError("no statement has '" ++ text ++ "'");
    return trompa.Statement("EXPLAIN (FORMAT JSON) " ++ S.description.sql, S.Parameters, struct { plan: trompa.Json });
}

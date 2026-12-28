//! The types of each SQL statement. The SQL of each one is a file in `sql/`, and `sql/schema_1.sql` has the
//! tables.
const trompa = @import("trompa");

const Json = trompa.Json;
const Timestamp = trompa.Timestamp;
const Uuid = trompa.Uuid;

/// Each version of the tables. A version that a database has never changes, so a change is a new one.
pub const schema_versions = [_][]const u8{@embedFile("sql/schema_1.sql")};

/// What a write gives when it changed the workflow.
pub const Touched = struct { kind: []const u8 };

pub const StartWorkflow = Statement(
    "start_workflow",
    struct { kind: []const u8, id: Uuid, version: i64, input: Json, now: Timestamp },
    Touched,
);
pub const ClaimWorkflow = Statement(
    "claim_workflow",
    struct { kinds: []const []const u8, versions: []const i64, now: Timestamp, lease_until: Timestamp },
    struct { kind: []const u8, id: Uuid, version: i64, fence: i64, input: Json, retries: i64, failed_attempts: i64, last_step: Timestamp, last_error: []const u8 },
);
pub const ListSteps = Statement(
    "list_steps",
    struct { kind: []const u8, workflow_id: Uuid, rows_max: i64 },
    struct { name: []const u8, step_id: ?Uuid, result: ?Json, error_name: ?[]const u8 },
);
pub const FindNextDue = Statement(
    "find_next_due",
    struct { kinds: []const []const u8, versions: []const i64, now: Timestamp },
    struct { due: Timestamp },
);
pub const SaveStep = Statement(
    "save_step",
    struct { kind: []const u8, workflow_id: Uuid, fence: i64, name: []const u8, step_id: ?Uuid, now: Timestamp, result: ?Json, error_name: ?[]const u8 },
    struct { is_saved: bool },
);
pub const RetryWorkflow = Statement(
    "retry_workflow",
    struct { kind: []const u8, id: Uuid, fence: i64, due: Timestamp, retries: i64, failed_attempts: i64, last_error: []const u8 },
    Touched,
);
pub const RenewLease = Statement(
    "renew_lease",
    struct { kind: []const u8, id: Uuid, fence: i64, due: Timestamp },
    Touched,
);
pub const EndWorkflow = Statement(
    "end_workflow",
    struct { kind: []const u8, id: Uuid, fence: i64, now: Timestamp, result: ?Json, error_name: ?[]const u8 },
    Touched,
);
pub const FindAbandonedWorkflow = Statement(
    "find_abandoned_workflow",
    struct { due_before: Timestamp },
    struct { kind: []const u8, id: Uuid, version: i64, due: Timestamp },
);

pub const FindStatus = Statement(
    "find_status",
    struct { kind: []const u8, id: Uuid },
    struct { is_ended: bool, result: ?Json, error_name: ?[]const u8 },
);

pub const all = [_]type{
    StartWorkflow, ClaimWorkflow, ListSteps,   FindNextDue,           SaveStep,
    RetryWorkflow, RenewLease,    EndWorkflow, FindAbandonedWorkflow, FindStatus,
};

/// The statement of the file `file_name` in `sql/`.
fn Statement(comptime file_name: []const u8, comptime Parameters: type, comptime Row: type) type {
    return trompa.Statement(@embedFile("sql/" ++ file_name ++ ".sql"), Parameters, Row);
}

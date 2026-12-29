//! What a storage keeps, and the calls that it must have.
//!
//! A storage is a type with an `Error` and the calls that `check` names. Each call returns a thing to
//! wait for: a struct with `WaitResult`, `wait_poll` and `wait_stop`, which starts at its first poll. The
//! slices of the arguments stay valid until it gives its result. It must give one in bounded time, with
//! an error if need be, because the engine waits for it before it stops.
//!
//! What must hold:
//!   start          A second start with the same kind and ID changes nothing.
//!   claim          One process gets the workflow, with a fence that is one more than the last. It gives
//!                  only a kind and a version that are in `ClaimRequest.registered_workflows`, and no more than
//!                  `Record.steps.len` steps. For a workflow with more, it gives
//!                  `error.TooManySteps`, before or after it saves the new lease. The steps are in the order in which
//!                  they were saved, also when the clock of a process was wrong.
//!   save_step      The first save of a step wins, and an old fence is refused. A save sets `retries` and
//!                  `failed_attempts` to zero, clears `last_error`, and sets `last_step_ms`.
//!   retry          An old fence is refused.
//!   renew_lease    An old fence is refused.
//!   end            Once, and an old fence is refused.
//!   find_abandoned Gives the workflow that has been due for the longest time. Changes nothing.
//!   find_status    Gives what `end` saved, or says that the workflow is running or was not found. Changes nothing.
//! If a storage has its own limit of steps for one workflow, it has a field `steps_max`, and `Engine.init` asserts that the
//! engine's `steps_max` is not higher.
//! A fence never goes back. An ended workflow is never claimed, and refuses each later write.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");

const Uuid = stdx.uuid.Uuid;

/// Bytes with a limit, in place.
pub fn Bounded(comptime bytes_max: usize) type {
    return struct {
        const Self = @This();

        bytes: [bytes_max]u8 = undefined,
        len: u16 = 0,

        /// Null when `text` is too long.
        pub fn from(text: []const u8) ?Self {
            if (text.len > bytes_max) return null;
            var bounded: Self = .{};
            bounded.set(text);
            return bounded;
        }

        /// As much of `text` as fits.
        pub fn cut(text: []const u8) Self {
            return from(text[0..@min(text.len, bytes_max)]).?;
        }

        pub fn set(bounded: *Self, text: []const u8) void {
            std.debug.assert(text.len <= bytes_max);
            @memcpy(bounded.bytes[0..text.len], text);
            bounded.len = @intCast(text.len);
        }

        pub fn slice(bounded: *const Self) []const u8 {
            return bounded.bytes[0..bounded.len];
        }
    };
}

pub const Kind = Bounded(limits.kind_bytes_max);
pub const StepName = Bounded(limits.step_name_bytes_max);
pub const ErrorName = Bounded(limits.error_name_bytes_max);
pub const Json = Bounded(limits.json_bytes_max);

/// How a step or a workflow ended. A storage keeps it beside the text.
pub const Ending = enum {
    /// The text is the result, as JSON.
    completed,
    /// The text is the name of a terminal error.
    failed,
};

/// A kind and a version that a process can run.
pub const RegisteredWorkflow = struct { kind: []const u8, version: u32 };

pub const StartRequest = struct {
    kind: []const u8,
    id: Uuid,
    version: u32,
    /// JSON.
    input: []const u8,
    now_ms: u64,
};

pub const Started = enum { started, exists };

pub const ClaimRequest = struct {
    registered_workflows: []const RegisteredWorkflow,
    now_ms: u64,
    /// The end of the lease of what is claimed.
    lease_until_ms: u64,
    /// The engine knows of no workflow that became due since the last claim began, so a storage that needs several claims
    /// to see each workflow can go on where that one ended. If this is false, it must see each workflow again before it gives
    /// a later due time. A storage that sees each workflow in one claim can ignore it.
    resume_scan: bool = false,
};

pub const Claimed = union(enum) {
    claimed,
    /// No due workflow was found. The time is the earliest one at which a registered workflow will be due, if there is
    /// one. A storage that has not seen each workflow yet gives `ClaimRequest.now_ms`, and the engine claims again at once.
    none_due: ?u64,
};

/// Who writes. A storage refuses the write when the workflow has another fence.
pub const Lease = struct { kind: []const u8, id: Uuid, fence: u64 };

pub const Step = struct {
    name: []const u8,
    /// For a step inside a loop.
    id: ?Uuid,
    ending: Ending,
    text: []const u8,
    now_ms: u64,
};

/// `lost` says that another process claimed the workflow, or that it has ended.
pub const Saved = enum { saved, exists, lost };
/// Whether the write had the current fence. After `retry` or `end`, `held` means that the write was saved. `lost` is as in
/// `Saved`.
pub const LeaseStatus = enum { held, lost };

pub const Retry = struct {
    due_ms: u64,
    retries: u32,
    failed_attempts: u32,
    /// Empty when nothing went wrong.
    last_error: []const u8,
};

pub const End = struct { ending: Ending, text: []const u8, now_ms: u64 };

pub const Abandoned = struct { kind: Kind, id: Uuid, version: u32, due_ms: u64 };

pub const StatusRequest = struct { kind: []const u8, id: Uuid, now_ms: u64 };

/// How a workflow ended, as `end` saved it.
pub const Outcome = struct { ending: Ending, text: Json };

pub const Status = union(enum) {
    /// No workflow has this kind and ID.
    not_found,
    /// It has not ended. It can wait for a new try, or for a process to claim it.
    running,
    ended: Outcome,
};

/// A finished step, as `claim` gives it.
pub const StepRecord = struct {
    name: StepName,
    id: ?Uuid,
    ending: Ending,
    text: Json,
};

/// A workflow that a process holds. `claim` fills it, but keeps the slice `steps`.
pub const Record = struct {
    kind: Kind,
    id: Uuid,
    version: u32,
    fence: u64,
    input: Json,
    /// The most retries of one step, or the pauses by an error. They set how long the next wait is.
    retries: u32,
    /// The most failed tries of one step, or the pauses by an error, since the last finished step.
    failed_attempts: u32,
    /// The time of the last finished step, or of the start.
    last_step_ms: u64,
    last_error: ErrorName,
    step_count: u32,
    /// The engine gives the memory. The first `step_count` steps have a value, in the order
    /// in which they were saved, because each run gives them to the function in that order.
    steps: []StepRecord,

    pub fn lease(record: *const Record) Lease {
        return .{ .kind = record.kind.slice(), .id = record.id, .fence = record.fence };
    }
};

/// What the call `name` of `Storage` returns.
pub fn Pending(comptime Storage: type, comptime name: []const u8) type {
    return @typeInfo(@TypeOf(@field(Storage, name))).@"fn".return_type.?;
}

/// Stops the build with a clear message when a storage lacks a call or gives another result.
pub fn check(comptime Storage: type) void {
    if (!@hasDecl(Storage, "Error")) @compileError(@typeName(Storage) ++ " has no `Error`, the errors of its calls");
    const calls = .{
        .{ "start", Started },
        .{ "claim", Claimed },
        .{ "save_step", Saved },
        .{ "retry", LeaseStatus },
        .{ "renew_lease", LeaseStatus },
        .{ "end", LeaseStatus },
        .{ "find_abandoned", ?Abandoned },
        .{ "find_status", Status },
    };
    for (calls) |call| {
        const name, const Answer = call;
        if (!@hasDecl(Storage, name)) @compileError(@typeName(Storage) ++ " has no call `" ++ name ++ "`");
        if (Pending(Storage, name).WaitResult != Storage.Error!Answer)
            @compileError(@typeName(Storage) ++ "." ++ name ++ " must give " ++ @typeName(Storage.Error!Answer));
    }
}

test "a bounded text refuses, or cuts, what is too long" {
    const Short = Bounded(3);
    try std.testing.expectEqual(null, Short.from("four"));
    try std.testing.expectEqualStrings("fou", Short.cut("four").slice());
    try std.testing.expectEqualStrings("abc", Short.from("abc").?.slice());
}

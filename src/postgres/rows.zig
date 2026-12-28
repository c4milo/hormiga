//! Between the rows of PostgreSQL and what the engine keeps. A person can change a row to something that hormiga
//! cannot hold. Such a row is `Malformed`.
const std = @import("std");
const hormiga = @import("hormiga");
const trompa = @import("trompa");
const limits = @import("limits.zig");
const statements = @import("statements.zig");

const storage = hormiga.storage;
const Timestamp = trompa.Timestamp;

pub const Error = error{Malformed};

const microseconds_per_ms = 1_000;

/// A workflow as `take` finds it. Its steps come from another statement.
pub const Head = struct {
    kind: storage.Kind,
    id: hormiga.Uuid,
    version: u32,
    fence: u64,
    input: storage.Json,
    waits: u32,
    attempts: u32,
    last_step_ms: u64,
    last_error: storage.ErrorName,

    pub fn from(row: *const statements.TakeWorkflow.Row) Error!Head {
        return .{
            .kind = storage.Kind.from(row.kind) orelse return error.Malformed,
            .id = uuid_from(row.id),
            .version = try number(u32, row.version),
            .fence = try number(u64, row.fence),
            .input = storage.Json.from(row.input.text) orelse return error.Malformed,
            .waits = try number(u32, row.waits),
            .attempts = try number(u32, row.attempts),
            .last_step_ms = to_ms(row.last_step),
            .last_error = .cut(row.last_error),
        };
    }

    /// Writes everything but the steps.
    pub fn write(head: *const Head, record: *storage.Record) void {
        inline for (@typeInfo(Head).@"struct".fields) |field| @field(record, field.name) = @field(head, field.name);
    }
};

pub fn step(row: *const statements.ListSteps.Row) Error!storage.StepRecord {
    const ended = try outcome_from(row.result, row.refusal);
    return .{
        .name = storage.StepName.from(row.name) orelse return error.Malformed,
        .id = if (row.step_id) |id| uuid_from(id) else null,
        .ending = ended.ending,
        .text = ended.text,
    };
}

pub fn status(row: *const statements.FindStatus.Row) Error!storage.Status {
    return if (row.is_ended) .{ .ended = try outcome_from(row.result, row.refusal) } else .unfinished;
}

fn outcome_from(result: ?trompa.Json, refusal: ?[]const u8) Error!storage.Outcome {
    const text = if (result) |json| json.text else refusal orelse return error.Malformed;
    return .{
        .ending = if (result == null) .refused else .done,
        .text = storage.Json.from(text) orelse return error.Malformed,
    };
}

pub fn abandoned(row: *const statements.FindAbandonedWorkflow.Row) Error!storage.Abandoned {
    return .{
        .kind = .cut(row.kind),
        .id = uuid_from(row.id),
        .version = try number(u32, row.version),
        .due_ms = to_ms(row.due),
    };
}

/// How a step or a workflow ended, as its two columns.
pub const Outcome = struct {
    result: ?trompa.Json,
    refusal: ?[]const u8,

    pub fn of(ending: storage.Ending, text: []const u8) Outcome {
        return switch (ending) {
            .done => .{ .result = .{ .text = text }, .refusal = null },
            .refused => .{ .result = null, .refusal = text },
        };
    }
};

fn number(comptime T: type, value: i64) Error!T {
    return std.math.cast(T, value) orelse error.Malformed;
}

/// A fence that no row can have matches none.
pub fn fence_of(fence: u64) i64 {
    return std.math.cast(i64, fence) orelse -1;
}

pub fn uuid_of(id: hormiga.Uuid) trompa.Uuid {
    return .{ .bytes = id.bytes };
}

fn uuid_from(id: trompa.Uuid) hormiga.Uuid {
    return .{ .bytes = id.bytes };
}

/// A time past the year 9999 becomes the end of it.
pub fn timestamp(ms: u64) Timestamp {
    const bounded_ms: i64 = @intCast(@min(ms, limits.time_last_ms));
    return .{ .unix_microseconds = bounded_ms * microseconds_per_ms };
}

/// An operator can put a workflow off with the time `infinity`, which is later than each time of a clock.
pub fn to_ms(time: Timestamp) u64 {
    return std.math.lossyCast(u64, @divFloor(time.unix_microseconds, microseconds_per_ms));
}

test "a time keeps its milliseconds, and the ends have a place" {
    try std.testing.expectEqual(1_234, to_ms(timestamp(1_234)));
    try std.testing.expectEqual(limits.time_last_ms, to_ms(timestamp(std.math.maxInt(u64))));
    try std.testing.expect(to_ms(.infinity) > limits.time_last_ms);
    try std.testing.expectEqual(0, to_ms(.negative_infinity));
}

test "a row that a person broke is malformed" {
    const row: statements.ListSteps.Row = .{ .name = "a", .step_id = null, .result = null, .refusal = null };
    try std.testing.expectError(error.Malformed, step(&row));
    try std.testing.expectError(error.Malformed, number(u32, -1));
}

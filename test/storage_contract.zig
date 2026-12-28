//! What each storage must hold, as src/storage.zig says.
const std = @import("std");
const hormiga = @import("hormiga");

const storage = hormiga.storage;
const gpa = std.testing.allocator;

pub const kind = "ship order";
/// No workflow has it.
const id_other = hormiga.Uuid.parse("0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001") catch unreachable;
/// The requests of one call are far fewer.
const polls_max = 2_000;
/// The looks of one round are far fewer.
const looks_max = 100;
const known = [_]storage.Known{.{ .kind = kind, .version = 1 }};

pub fn Contract(comptime Storage: type) type {
    return struct {
        const Self = @This();
        storage: *Storage,
        /// Runs the event loop until each call that waits can go on.
        settle: *const fn () anyerror!void = settle_nothing,
        /// Each time of the contract counts from here. A real store refuses a request whose time is far from its own.
        epoch_ms: u64 = 0,

        pub fn wait(self: Self, call: anytype) !@typeInfo(@TypeOf(call).WaitResult).error_union.payload {
            var pending = call;
            for (0..polls_max) |_| {
                if (pending.wait_poll()) |answer| return answer;
                try self.settle();
            }
            return error.NeverEnds;
        }

        pub fn start(self: Self, name: []const u8, version: u32) !storage.Started {
            return self.wait(self.storage.start(.{ .kind = name, .id = .nil, .version = version, .input = "{}", .now_ms = self.epoch_ms + 10 }));
        }

        /// Looks until the storage has seen each workflow, as the engine does.
        pub fn take(self: Self, now_ms: u64, record: *storage.Record) !storage.Taken {
            for (0..looks_max) |index| {
                const taken = try self.look(now_ms, record, index > 0);
                if (!std.meta.eql(taken, .{ .nothing = now_ms })) return taken;
            }
            return error.NeverEnds;
        }

        /// One look, which may not have seen each workflow.
        pub fn look(self: Self, now_ms: u64, record: *storage.Record, is_continued: bool) !storage.Taken {
            const at_ms = self.epoch_ms + now_ms;
            const taken = try self.wait(self.storage.take(.{ .known = &known, .now_ms = at_ms, .lease_until_ms = at_ms + 100, .is_continued = is_continued }, record));
            return since(taken, self.epoch_ms);
        }

        pub fn save(self: Self, lease: storage.Lease, id: ?hormiga.Uuid, text: []const u8) !storage.Saved {
            return self.wait(self.storage.save_step(lease, .{ .name = "charge", .id = id, .ending = .refused, .text = text, .now_ms = self.epoch_ms + 20 }));
        }

        fn retry(self: Self, lease: storage.Lease, due_ms: u64) !storage.Held {
            return self.wait(self.storage.retry(lease, .{ .due_ms = self.epoch_ms + due_ms, .waits = 3, .attempts = 2, .last_error = "NoAnswer" }));
        }

        fn renew(self: Self, lease: storage.Lease, until_ms: u64) !storage.Held {
            return self.wait(self.storage.renew_lease(lease, self.epoch_ms + until_ms));
        }

        fn find_abandoned(self: Self, due_before_ms: u64) !?storage.Abandoned {
            return self.wait(self.storage.find_abandoned(self.epoch_ms + due_before_ms));
        }

        pub fn status(self: Self, id: hormiga.Uuid) !storage.Status {
            return self.wait(self.storage.find_status(.{ .kind = kind, .id = id, .now_ms = self.epoch_ms + 40 }));
        }

        pub fn end(self: Self, lease: storage.Lease) !storage.Held {
            return self.wait(self.storage.end(lease, .{ .ending = .done, .text = "null", .now_ms = self.epoch_ms + 30 }));
        }
    };
}

/// Polls two calls in turn, so that their requests are on their way together.
pub fn race(comptime Answer: type, calls: anytype, settle: *const fn () anyerror!void) ![2]Answer {
    var answers: [2]?Answer = @splat(null);
    for (0..polls_max) |_| {
        for (calls, &answers) |*call, *answer| {
            if (answer.* != null) continue;
            answer.* = try (call.wait_poll() orelse continue);
        }
        if (answers[0] != null and answers[1] != null) return .{ answers[0].?, answers[1].? };
        try settle();
    }
    return error.NeverEnds;
}

/// The storage holds no workflow, and has space for two workflows and two steps.
pub fn check_contract(comptime Storage: type, contract: Contract(Storage)) !void {
    const records = try gpa.create([2]storage.Record);
    defer gpa.destroy(records);
    try std.testing.expectEqual(.absent, try contract.status(.nil));
    try std.testing.expectEqual(.started, try contract.start(kind, 1));
    try std.testing.expectEqual(.unfinished, try contract.status(.nil));
    try std.testing.expectEqual(.exists, try contract.start(kind, 2));
    try std.testing.expectEqual(.started, try contract.start("another kind", 1));

    try std.testing.expectEqual(storage.Taken{ .nothing = 10 }, try contract.take(9, &records[0]));
    try std.testing.expectEqual(.taken, try contract.take(10, &records[0]));
    try std.testing.expectEqual(storage.Taken{ .nothing = 110 }, try contract.take(109, &records[1]));
    try std.testing.expectEqual(.taken, try contract.take(110, &records[1]));
    try std.testing.expectEqual(records[0].fence + 1, records[1].fence);
    try check_old_fence(Storage, contract, records[0].lease());
    try check_new_fence(Storage, contract, &records[1], &records[0]);
}

fn since(taken: storage.Taken, epoch_ms: u64) storage.Taken {
    if (taken == .taken) return .taken;
    return .{ .nothing = if (taken.nothing) |next_ms| next_ms - epoch_ms else null };
}

fn settle_nothing() anyerror!void {}

fn check_old_fence(comptime Storage: type, contract: Contract(Storage), old: storage.Lease) !void {
    try std.testing.expectEqual(.lost, try contract.save(old, null, "One"));
    try std.testing.expectEqual(.lost, try contract.renew(old, 500));
    try std.testing.expectEqual(.lost, try contract.retry(old, 0));
    try std.testing.expectEqual(.lost, try contract.end(old));
}

fn check_new_fence(comptime Storage: type, contract: Contract(Storage), held: *storage.Record, next: *storage.Record) !void {
    try std.testing.expectEqual(.held, try contract.retry(held.lease(), 200));
    try std.testing.expectEqual(.taken, try contract.take(200, held));
    try std.testing.expectEqual(3, held.waits);
    try std.testing.expectEqual(2, held.attempts);
    try std.testing.expectEqualStrings("NoAnswer", held.last_error.slice());

    try std.testing.expectEqual(.saved, try contract.save(held.lease(), null, "Two"));
    try std.testing.expectEqual(.exists, try contract.save(held.lease(), null, "Three"));
    try std.testing.expectEqual(.saved, try contract.save(held.lease(), .nil, "Four"));
    try std.testing.expectEqual(.held, try contract.renew(held.lease(), 400));
    try std.testing.expectEqual(storage.Taken{ .nothing = 400 }, try contract.take(399, next));
    try std.testing.expectEqual(.taken, try contract.take(400, next));
    try check_steps(next, contract.epoch_ms);

    const lease = next.lease();
    try std.testing.expectEqual(.unfinished, try contract.status(.nil));
    try std.testing.expectEqual(.held, try contract.end(lease));
    try std.testing.expectEqual(.lost, try contract.end(lease));
    const status = try contract.status(.nil);
    try std.testing.expectEqual(.done, status.ended.ending);
    try std.testing.expectEqualStrings("null", status.ended.text.slice());
    try std.testing.expectEqual(.absent, try contract.status(id_other));
    try std.testing.expectEqual(storage.Taken{ .nothing = null }, try contract.take(9_999, held));
    const abandoned = (try contract.find_abandoned(11)).?;
    try std.testing.expectEqualStrings("another kind", abandoned.kind.slice());
    try std.testing.expectEqual(null, try contract.find_abandoned(10));
}

/// A save clears the counts, and the steps come back as they were saved first.
fn check_steps(record: *const storage.Record, epoch_ms: u64) !void {
    try std.testing.expectEqual(0, record.waits);
    try std.testing.expectEqual(0, record.attempts);
    try std.testing.expectEqualStrings("", record.last_error.slice());
    try std.testing.expectEqual(epoch_ms + 20, record.last_step_ms);
    try std.testing.expectEqual(2, record.step_count);
    for (record.steps[0..2]) |*step| {
        try std.testing.expectEqualStrings("charge", step.name.slice());
        try std.testing.expectEqual(.refused, step.ending);
        try std.testing.expectEqualStrings(if (step.id == null) "Two" else "Four", step.text.slice());
    }
}

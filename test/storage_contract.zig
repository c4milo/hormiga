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
/// The claims of one scan are far fewer.
const claims_max = 100;
const registered = [_]storage.RegisteredWorkflow{.{ .kind = kind, .version = 1 }};

/// A record without a value, whose steps go to `steps`.
pub fn empty_record(steps: []storage.StepRecord) storage.Record {
    var record: storage.Record = undefined;
    record.steps = steps;
    return record;
}

/// Two records with the memory of their steps.
pub const TwoRecords = struct {
    records: [2]storage.Record,
    steps: [2][hormiga.limits.steps_max]storage.StepRecord,

    /// `gpa.destroy` frees it.
    pub fn create() !*TwoRecords {
        const two = try gpa.create(TwoRecords);
        for (&two.records, &two.steps) |*record, *steps| record.* = empty_record(steps);
        return two;
    }
};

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

        /// Claims until the storage has seen each workflow, as the engine does.
        pub fn claim(self: Self, now_ms: u64, record: *storage.Record) !storage.Claimed {
            for (0..claims_max) |index| {
                const claimed = try self.claim_once(now_ms, record, index > 0);
                if (!std.meta.eql(claimed, .{ .none_due = now_ms })) return claimed;
            }
            return error.NeverEnds;
        }

        /// One claim, which may not have seen each workflow.
        pub fn claim_once(self: Self, now_ms: u64, record: *storage.Record, resume_scan: bool) !storage.Claimed {
            const at_ms = self.epoch_ms + now_ms;
            const claimed = try self.wait(self.storage.claim(.{ .registered_workflows = &registered, .now_ms = at_ms, .lease_until_ms = at_ms + 100, .resume_scan = resume_scan }, record));
            return since(claimed, self.epoch_ms);
        }

        /// A step with an ID is saved after the one without, by a clock that is behind.
        pub fn save(self: Self, lease: storage.Lease, id: ?hormiga.Uuid, text: []const u8) !storage.Saved {
            return self.wait(self.storage.save_step(lease, .{ .name = "charge", .id = id, .ending = .failed, .text = text, .now_ms = self.epoch_ms + if (id == null) @as(u64, 20) else 15 }));
        }

        fn retry(self: Self, lease: storage.Lease, due_ms: u64) !storage.LeaseStatus {
            return self.wait(self.storage.retry(lease, .{ .due_ms = self.epoch_ms + due_ms, .retries = 3, .failed_attempts = 2, .last_error = "NoAnswer" }));
        }

        fn renew(self: Self, lease: storage.Lease, until_ms: u64) !storage.LeaseStatus {
            return self.wait(self.storage.renew_lease(lease, self.epoch_ms + until_ms));
        }

        fn find_abandoned(self: Self, due_before_ms: u64) !?storage.Abandoned {
            return self.wait(self.storage.find_abandoned(self.epoch_ms + due_before_ms));
        }

        pub fn status(self: Self, id: hormiga.Uuid) !storage.Status {
            return self.wait(self.storage.find_status(.{ .kind = kind, .id = id, .now_ms = self.epoch_ms + 40 }));
        }

        pub fn end(self: Self, lease: storage.Lease) !storage.LeaseStatus {
            return self.wait(self.storage.end(lease, .{ .ending = .completed, .text = "null", .now_ms = self.epoch_ms + 30 }));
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
    const two: *TwoRecords = try .create();
    defer gpa.destroy(two);
    const records = &two.records;
    try std.testing.expectEqual(.not_found, try contract.status(.nil));
    try std.testing.expectEqual(.started, try contract.start(kind, 1));
    try std.testing.expectEqual(.running, try contract.status(.nil));
    try std.testing.expectEqual(.exists, try contract.start(kind, 2));
    try std.testing.expectEqual(.started, try contract.start("another kind", 1));

    try std.testing.expectEqual(storage.Claimed{ .none_due = 10 }, try contract.claim(9, &records[0]));
    try std.testing.expectEqual(.claimed, try contract.claim(10, &records[0]));
    try std.testing.expectEqual(storage.Claimed{ .none_due = 110 }, try contract.claim(109, &records[1]));
    try std.testing.expectEqual(.claimed, try contract.claim(110, &records[1]));
    try std.testing.expectEqual(records[0].fence + 1, records[1].fence);
    try check_old_fence(Storage, contract, records[0].lease());
    try check_new_fence(Storage, contract, &records[1], &records[0]);
}

fn since(claimed: storage.Claimed, epoch_ms: u64) storage.Claimed {
    if (claimed == .claimed) return .claimed;
    return .{ .none_due = if (claimed.none_due) |next_ms| next_ms - epoch_ms else null };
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
    try std.testing.expectEqual(.claimed, try contract.claim(200, held));
    try std.testing.expectEqual(3, held.retries);
    try std.testing.expectEqual(2, held.failed_attempts);
    try std.testing.expectEqualStrings("NoAnswer", held.last_error.slice());

    try std.testing.expectEqual(.saved, try contract.save(held.lease(), null, "Two"));
    try std.testing.expectEqual(.exists, try contract.save(held.lease(), null, "Three"));
    try std.testing.expectEqual(.saved, try contract.save(held.lease(), .nil, "Four"));
    try std.testing.expectEqual(.held, try contract.renew(held.lease(), 400));
    try std.testing.expectEqual(storage.Claimed{ .none_due = 400 }, try contract.claim(399, next));
    try check_too_many_steps(Storage, contract, next);
    try std.testing.expectEqual(.claimed, try contract.claim(500, next));
    try check_steps(next, contract.epoch_ms);

    const lease = next.lease();
    try std.testing.expectEqual(.running, try contract.status(.nil));
    try std.testing.expectEqual(.held, try contract.end(lease));
    try std.testing.expectEqual(.lost, try contract.end(lease));
    const status = try contract.status(.nil);
    try std.testing.expectEqual(.completed, status.ended.ending);
    try std.testing.expectEqualStrings("null", status.ended.text.slice());
    try std.testing.expectEqual(.not_found, try contract.status(id_other));
    try std.testing.expectEqual(storage.Claimed{ .none_due = null }, try contract.claim(9_999, held));
    const abandoned = (try contract.find_abandoned(11)).?;
    try std.testing.expectEqualStrings("another kind", abandoned.kind.slice());
    try std.testing.expectEqual(null, try contract.find_abandoned(10));
}

/// The engine takes one step, and the workflow has two.
fn check_too_many_steps(comptime Storage: type, contract: Contract(Storage), record: *storage.Record) !void {
    const steps = record.steps;
    record.steps = steps[0..1];
    defer record.steps = steps;
    try std.testing.expectError(error.TooManySteps, contract.claim(400, record));
}

/// A save clears the counts, and the steps come back as they were saved first, in the order of the saves.
fn check_steps(record: *const storage.Record, epoch_ms: u64) !void {
    try std.testing.expectEqual(0, record.retries);
    try std.testing.expectEqual(0, record.failed_attempts);
    try std.testing.expectEqualStrings("", record.last_error.slice());
    try std.testing.expectEqual(epoch_ms + 15, record.last_step_ms);
    try std.testing.expectEqual(2, record.step_count);
    for (record.steps[0..2], [_]?hormiga.Uuid{ null, .nil }, [_][]const u8{ "Two", "Four" }) |*step, id, text| {
        try std.testing.expectEqual(id, step.id);
        try std.testing.expectEqualStrings("charge", step.name.slice());
        try std.testing.expectEqual(.failed, step.ending);
        try std.testing.expectEqualStrings(text, step.text.slice());
    }
}

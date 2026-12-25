//! What each storage must hold, as src/storage.zig says. A new storage gives itself to `check_contract`.
const std = @import("std");
const hormiga = @import("hormiga");

const storage = hormiga.storage;
const Memory = hormiga.Memory;
const gpa = std.testing.allocator;

const kind = "ship order";
const known = [_]storage.Known{.{ .kind = kind, .version = 1 }};

fn Contract(comptime Storage: type) type {
    return struct {
        const Self = @This();
        storage: *Storage,

        /// The storage in memory answers at the first poll. The loop has a bound for the others.
        fn wait(call: anytype) !@typeInfo(@TypeOf(call).WaitResult).error_union.payload {
            var pending = call;
            for (0..1_000_000) |_| if (pending.wait_poll()) |answer| return answer;
            return error.NeverEnds;
        }

        fn start(self: Self, name: []const u8, version: u32) !storage.Started {
            return wait(self.storage.start(.{ .kind = name, .id = .nil, .version = version, .input = "{}", .now_ms = 10 }));
        }

        fn take(self: Self, now_ms: u64, record: *storage.Record) !storage.Taken {
            return wait(self.storage.take(.{ .known = &known, .now_ms = now_ms, .lease_until_ms = now_ms + 100 }, record));
        }

        fn save(self: Self, lease: storage.Lease, id: ?hormiga.Uuid, text: []const u8) !storage.Saved {
            return wait(self.storage.save_step(lease, .{ .name = "charge", .id = id, .ending = .refused, .text = text, .now_ms = 20 }));
        }

        fn try_later(self: Self, lease: storage.Lease, due_ms: u64) !storage.Held {
            return wait(self.storage.try_later(lease, .{ .due_ms = due_ms, .waits = 3, .attempts = 2, .last_error = "NoAnswer" }));
        }

        fn end(self: Self, lease: storage.Lease) !storage.Held {
            return wait(self.storage.end(lease, .{ .ending = .done, .text = "null", .now_ms = 30 }));
        }
    };
}

/// `empty` holds no workflow, and has space for two workflows and two steps.
fn check_contract(comptime Storage: type, empty: *Storage) !void {
    const contract: Contract(Storage) = .{ .storage = empty };
    const records = try gpa.create([2]storage.Record);
    defer gpa.destroy(records);
    try std.testing.expectEqual(.started, try contract.start(kind, 1));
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

fn check_old_fence(comptime Storage: type, contract: Contract(Storage), old: storage.Lease) !void {
    try std.testing.expectEqual(.lost, try contract.save(old, null, "One"));
    try std.testing.expectEqual(.lost, try Contract(Storage).wait(contract.storage.keep(old, 500)));
    try std.testing.expectEqual(.lost, try contract.try_later(old, 0));
    try std.testing.expectEqual(.lost, try contract.end(old));
}

fn check_new_fence(comptime Storage: type, contract: Contract(Storage), held: *storage.Record, next: *storage.Record) !void {
    try std.testing.expectEqual(.held, try contract.try_later(held.lease(), 200));
    try std.testing.expectEqual(.taken, try contract.take(200, held));
    try std.testing.expectEqual(3, held.waits);
    try std.testing.expectEqual(2, held.attempts);
    try std.testing.expectEqualStrings("NoAnswer", held.last_error.slice());

    try std.testing.expectEqual(.saved, try contract.save(held.lease(), null, "Two"));
    try std.testing.expectEqual(.exists, try contract.save(held.lease(), null, "Three"));
    try std.testing.expectEqual(.saved, try contract.save(held.lease(), .nil, "Four"));
    try std.testing.expectEqual(.held, try Contract(Storage).wait(contract.storage.keep(held.lease(), 400)));
    try std.testing.expectEqual(storage.Taken{ .nothing = 400 }, try contract.take(399, next));
    try std.testing.expectEqual(.taken, try contract.take(400, next));
    try check_steps(next);

    const lease = next.lease();
    try std.testing.expectEqual(.held, try contract.end(lease));
    try std.testing.expectEqual(.lost, try contract.end(lease));
    try std.testing.expectEqual(storage.Taken{ .nothing = null }, try contract.take(9_999, held));
    const abandoned = (try Contract(Storage).wait(contract.storage.find_abandoned(11))).?;
    try std.testing.expectEqualStrings("another kind", abandoned.kind.slice());
    try std.testing.expectEqual(null, try Contract(Storage).wait(contract.storage.find_abandoned(10)));
}

/// A save clears the counts, and the steps come back as they were saved first.
fn check_steps(record: *const storage.Record) !void {
    try std.testing.expectEqual(0, record.waits);
    try std.testing.expectEqual(0, record.attempts);
    try std.testing.expectEqualStrings("", record.last_error.slice());
    try std.testing.expectEqual(20, record.last_step_ms);
    try std.testing.expectEqual(2, record.step_count);
    for (record.steps[0..2]) |*step| {
        try std.testing.expectEqualStrings("charge", step.name.slice());
        try std.testing.expectEqual(.refused, step.ending);
        try std.testing.expectEqualStrings(if (step.id == null) "Two" else "Four", step.text.slice());
    }
}

test "the storage in memory holds the contract" {
    var memory: Memory = try .init(gpa, .{ .workflows_max = 2, .steps_max = 2 });
    defer memory.deinit(gpa);
    try check_contract(Memory, &memory);
}

test "a full storage says so" {
    var memory: Memory = try .init(gpa, .{ .workflows_max = 1, .steps_max = 0 });
    defer memory.deinit(gpa);
    const contract: Contract(Memory) = .{ .storage = &memory };
    const record = try gpa.create(storage.Record);
    defer gpa.destroy(record);
    _ = try contract.start(kind, 1);
    try std.testing.expectError(error.NoSpaceLeft, contract.start("another kind", 1));
    _ = try contract.take(10, record);
    try std.testing.expectError(error.NoSpaceLeft, contract.save(record.lease(), null, "One"));
}

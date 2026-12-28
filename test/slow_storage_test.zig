//! What the engine does while a storage answers late, or never.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const Shop = shop_module.Shop;
const Engine = shop_module.Engine;
const Count = shop_module.Count;
const limits = hormiga.limits;
const gpa = shop_module.gpa;
const id = shop_module.id;

const hour_ms = 3_600_000;

/// One process, one workflow with one step, and a clock that goes on by one millisecond a round.
const Case = struct {
    shop: Shop,
    engine: Engine,
    /// The polls that asked for another poll at once.
    urgent_polls: u32 = 0,

    fn init(case: *Case, concurrent_workflows_max: usize) !void {
        case.urgent_polls = 0;
        try case.shop.init();
        errdefer case.shop.deinit();
        case.engine = try case.shop.open(Engine, concurrent_workflows_max);
        errdefer case.engine.deinit(gpa);
        _ = try case.shop.start(&case.engine, Count, id(1), .{ .steps = 1 });
    }

    fn deinit(case: *Case) void {
        case.engine.deinit(gpa);
        case.shop.deinit();
    }

    fn poll(case: *Case) void {
        const world = &case.shop.world;
        if (case.engine.poll(world.now_ms) <= world.now_ms) case.urgent_polls += 1;
        world.now_ms += 1;
    }

    fn poll_for(case: *Case, duration_ms: u64) void {
        for (0..duration_ms) |_| case.poll();
    }

    fn poll_until(case: *Case, what: hormiga.Event.Name, count: u32) !void {
        for (0..200_000) |_| {
            if (case.shop.world.events.get(what) >= count) return;
            case.poll();
        }
        return error.NeverHappens;
    }
};

test "a slow lease renewal or a slow save does not make the engine spin" {
    for ([_]bool{ true, false }) |is_save_slow| {
        var case: Case = undefined;
        try case.init(1);
        defer case.deinit();
        if (!is_save_slow) case.shop.world.answer = .hangs;
        case.shop.storage.delays_ms.set(.renew_lease, 100_000);
        case.shop.storage.delays_ms.set(.save_step, 100_000);
        case.poll_for(100);
        case.urgent_polls = 0;
        case.poll_for(3 * limits.lease_ms);
        try std.testing.expect(case.urgent_polls < 20);
        try std.testing.expect(case.shop.world.events.get(.lease_lost) >= 1);
    }
}

test "a step that never answers is stuck, and is reported again" {
    var case: Case = undefined;
    try case.init(1);
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    const start_ms = world.now_ms;
    while (world.now_ms < start_ms + 2 * hour_ms) {
        _ = case.engine.poll(world.now_ms);
        world.now_ms += 1_000;
    }
    try std.testing.expectEqual(2 * hour_ms / limits.stuck_ms - 1, world.events.get(.stuck));
    try std.testing.expectEqual(0, world.events.get(.lease_lost));
}

test "a process that lost a workflow does not hold it any longer" {
    var case: Case = undefined;
    try case.init(1);
    defer case.deinit();
    const world = &case.shop.world;
    case.shop.storage.delays_ms.set(.save_step, 120_000);
    case.poll_for(10);
    world.now_ms += limits.lease_ms;
    case.poll_for(1);
    try std.testing.expectEqual(1, world.events.get(.lease_lost));
    const due_ms = (try case.shop.saved(Count, id(1))).due_ms;
    case.poll_for(2 * limits.lease_renew_interval_ms);
    try std.testing.expectEqual(0, case.shop.storage.calls.get(.renew_lease));
    try std.testing.expectEqual(due_ms, (try case.shop.saved(Count, id(1))).due_ms);
}

test "a lease renewal on its way does not undo a hand-over" {
    var case: Case = undefined;
    try case.init(1);
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    case.shop.storage.delays_ms.set(.renew_lease, 50);
    while (case.shop.storage.calls.get(.renew_lease) == 0) case.poll();
    case.engine.stop();
    case.poll_for(100);
    try std.testing.expect(case.engine.is_idle());
    try std.testing.expect((try case.shop.saved(Count, id(1))).due_ms <= world.now_ms);
}

test "a start during a claim does not wait for the next poll of the storage" {
    var case: Case = undefined;
    try case.init(2);
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    try case.poll_until(.claimed, 1);
    // The next claim is on its way, and reads before the start.
    case.shop.storage.delays_ms.set(.claim, 8);
    while (!case.engine.home.scheduler.claim.is_busy) case.poll();
    _ = try case.shop.start(&case.engine, Count, id(2), .{ .steps = 1 });
    case.shop.backing.inner.workflows[1].due_ms = world.now_ms + 9;
    const start_ms = world.now_ms;
    try case.poll_until(.claimed, 2);
    try std.testing.expect(world.now_ms - start_ms < 50);
}

test "a clock that steps back does not stop the engine" {
    var case: Case = undefined;
    try case.init(1);
    defer case.deinit();
    const world = &case.shop.world;
    world.now_ms = 10 * hour_ms;
    try case.poll_until(.completed, 1);
    case.poll_for(10);
    world.now_ms -= hour_ms;
    var start = case.shop.backing.inner.start(.{ .kind = Count.kind, .id = id(2), .version = 1, .input = "{\"steps\":1}", .now_ms = world.now_ms });
    _ = try start.wait_poll().?;
    const start_ms = world.now_ms;
    try case.poll_until(.completed, 2);
    try std.testing.expect(world.now_ms - start_ms < 2 * limits.storage_poll_interval_ms);
}

test "a lease renewal that fails once does not lose the workflow" {
    var case: Case = undefined;
    try case.init(1);
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    try case.poll_until(.claimed, 1);
    case.poll_for(limits.lease_renew_interval_ms / 2);
    world.fuse = .{ .left = 0, .only_fails = true };
    case.poll_for(3 * limits.lease_ms);
    try std.testing.expectEqual(1, world.events.get(.storage_failed));
    try std.testing.expectEqual(0, world.events.get(.lease_lost));
    try std.testing.expectEqual(1, (try case.shop.saved(Count, id(1))).fence);
}

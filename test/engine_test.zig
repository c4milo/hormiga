//! Waits, stuck workflows, versions, leases and limits.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const Shop = shop_module.Shop;
const Engine = shop_module.Engine;
const limits = hormiga.limits;
const gpa = shop_module.gpa;
const id = shop_module.id;

/// A shop with one process and one workflow that has started.
pub const Case = struct {
    shop: Shop,
    engine: Engine,

    pub const Limits = struct { steps_max: usize = limits.steps_max, concurrent_steps_max: usize = limits.concurrent_steps_max, storage_poll_interval_ms: u64 = limits.storage_poll_interval_ms };

    pub fn init(case: *Case, comptime Workflow: type, input: Workflow.Input) !void {
        return case.init_with(Workflow, input, .{});
    }

    pub fn init_with(case: *Case, comptime Workflow: type, input: Workflow.Input, engine_limits: Limits) !void {
        try case.shop.init();
        errdefer case.shop.deinit();
        case.shop.steps_max = engine_limits.steps_max;
        case.shop.concurrent_steps_max = engine_limits.concurrent_steps_max;
        case.shop.storage_poll_interval_ms = engine_limits.storage_poll_interval_ms;
        case.shop.jump_ms_max = 1_000;
        case.engine = try case.shop.open(Engine, 2);
        errdefer case.engine.deinit(gpa);
        _ = try case.shop.start(&case.engine, Workflow, id(1), input);
    }

    pub fn deinit(case: *Case) void {
        case.engine.deinit(gpa);
        case.shop.deinit();
    }
};

test "each wait is twice as long, up to the longest one" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .no_answer;
    var whole = limits.retry_initial_interval_ms;
    for (1..15) |try_number| {
        errdefer std.debug.print("try {d}: {d} attempts, wait {d} of {d}, stuck {d}\n", .{ try_number, world.last_attempts, world.last_wait_ms, whole, world.events.get(.stuck) });
        try case.shop.round_until(&case.engine, .retry_scheduled, @intCast(try_number));
        try std.testing.expect(world.last_wait_ms >= whole / 2 and world.last_wait_ms <= whole);
        try std.testing.expectEqual(try_number, world.last_attempts);
        whole = @min(whole * 2, limits.retry_max_interval_ms);
        // The tenth try without an answer makes it stuck, and the library still goes on.
        const stuck: u32 = @intCast(try_number -| limits.stuck_failed_attempts);
        try std.testing.expectEqual(stuck, world.events.get(.stuck));
    }
    world.answer = .works;
    try case.shop.round_until(&case.engine, .completed, 1);
}

test "a step that is not ready is no failure, but a long time without a step is stuck" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .not_ready;
    const start_ms = world.now_ms;
    try case.shop.round_until(&case.engine, .retry_scheduled, 20);
    try std.testing.expectEqual(0, world.last_attempts);
    try std.testing.expectEqual(0, world.events.get(.stuck));
    try std.testing.expectEqualStrings("", (try case.shop.saved(shop_module.Count, id(1))).last_error.slice());
    try case.shop.round_until(&case.engine, .stuck, 1);
    try std.testing.expect(world.now_ms - start_ms >= limits.stuck_ms);
}

test "a finished step resets the retries" {
    var case: Case = undefined;
    // The second step starts in the round that saves the first one.
    try case.init(shop_module.Count, .{ .steps = 3 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .no_answer;
    try case.shop.round_until(&case.engine, .retry_scheduled, 6);
    world.answer = .works;
    try case.shop.round_until(&case.engine, .step_completed, 1);
    world.answer = .no_answer;
    try case.shop.round_until(&case.engine, .retry_scheduled, 7);
    try std.testing.expect(world.last_wait_ms <= limits.retry_initial_interval_ms);
    try std.testing.expectEqual(1, world.last_attempts);
}

test "a step that takes longer than a lease keeps it" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    const start_ms = world.now_ms;
    var other = try case.shop.open(Engine, 1);
    defer other.deinit(gpa);
    while (world.now_ms < start_ms + 4 * limits.lease_ms) {
        try case.shop.round(&case.engine);
        try case.shop.round(&other);
    }
    try std.testing.expectEqual(1, world.calls);
    try std.testing.expectEqual(0, world.events.get(.lease_lost));
    try std.testing.expectEqual(1, (try case.shop.saved(shop_module.Count, id(1))).fence);
}

test "a process that wakes up after the end of its lease does not go on" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    try case.shop.round_until(&case.engine, .claimed, 1);
    world.now_ms += limits.lease_ms;
    try case.shop.round(&case.engine);
    // Nobody else claimed the workflow, and the storage would still take a write. Another process could have.
    try std.testing.expectEqual(1, world.events.get(.lease_lost));
    world.answer = .works;
    try case.shop.round_until(&case.engine, .completed, 1);
    try std.testing.expectEqual(2, (try case.shop.saved(shop_module.Count, id(1))).fence);
}

test "a step that the storage already has keeps its first result" {
    var case: Case = undefined;
    try case.init(shop_module.ShipOrder, shop_module.order);
    defer case.deinit();
    try case.shop.round_until(&case.engine, .claimed, 1);
    const lease: hormiga.storage.Lease = .{ .kind = shop_module.ShipOrder.kind, .id = id(1), .fence = 1 };
    var save = case.shop.backing.inner.save_step(lease, .{ .name = "price", .id = null, .ending = .completed, .text = "7", .now_ms = 0 });
    try std.testing.expectEqual(.saved, try save.wait_poll().?);
    try case.shop.round_until(&case.engine, .completed, 1);
    try std.testing.expectEqual(7, case.shop.world.amount_of("/charge").?);
}

test "a storage that is down is not asked in a tight loop" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    while (world.effect_count == 0) try case.shop.round(&case.engine);
    world.fuse = .{ .left = 0, .only_fails = true, .stays_burnt = true };
    case.shop.jump_ms_max = 20;
    // Less than one interval between two polls of the storage.
    for (0..limits.storage_poll_interval_ms / 20 - 1) |_| try case.shop.round(&case.engine);
    try std.testing.expect(world.events.get(.storage_failed) <= 2);
    world.fuse = .{};
    case.shop.jump_ms_max = 1_000;
    try case.shop.round_until(&case.engine, .completed, 1);
}

test "a program that stops hands its workflow over at once" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    for (0..10) |_| try case.shop.round(&case.engine);
    try std.testing.expect(!case.engine.is_idle());
    case.engine.stop();
    for (0..10) |_| try case.shop.round(&case.engine);
    try std.testing.expect(case.engine.is_idle());
    const workflow = try case.shop.saved(shop_module.Count, id(1));
    try std.testing.expect(workflow.due_ms <= world.now_ms);
    try std.testing.expectEqual(0, workflow.failed_attempts);
    world.answer = .works;
    var next = try case.shop.open(Engine, 1);
    defer next.deinit(gpa);
    try case.shop.round_until(&next, .completed, 1);
}

test "a program that stops during a claim keeps no workflow" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 2 });
    defer case.deinit();
    _ = case.engine.poll(case.shop.world.now_ms);
    case.engine.stop();
    for (0..10) |_| try case.shop.round(&case.engine);
    try std.testing.expect(case.engine.is_idle());
    try std.testing.expectEqual(0, case.shop.world.effect_count);
    try std.testing.expectEqual(null, (try case.shop.saved(shop_module.Count, id(1))).ending);
}

test "a second start with one ID changes nothing, and another kind can have the ID" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    try std.testing.expectEqual(.exists, try case.shop.start(&case.engine, shop_module.Count, id(1), .{ .steps = 9 }));
    try std.testing.expectEqualStrings("{\"steps\":1}", (try case.shop.saved(shop_module.Count, id(1))).input.slice());
    try std.testing.expectEqual(.started, try case.shop.start(&case.engine, shop_module.ShipOrder, id(1), shop_module.order));
}

test "a workflow that hangs does not hold up another one" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .hangs;
    while (world.calls == 0) try case.shop.round(&case.engine);
    world.later_answer = .works;
    _ = try case.shop.start(&case.engine, shop_module.Count, id(2), .{ .steps = 1 });
    try case.shop.round_until(&case.engine, .completed, 1);
    try std.testing.expectEqual(null, (try case.shop.saved(shop_module.Count, id(1))).ending);
    try std.testing.expectEqual(.completed, (try case.shop.saved(shop_module.Count, id(2))).ending.?);
}

test "each workflow keeps the version that it started with" {
    var case: Case = undefined;
    try case.init(shop_module.ShipOrder, shop_module.order);
    defer case.deinit();
    _ = try case.shop.start(&case.engine, shop_module.ShipOrder2, id(2), shop_module.order);
    try case.shop.round_until(&case.engine, .completed, 2);
    try std.testing.expectEqual(4, case.shop.world.effect_count);
    try std.testing.expectEqual(6, case.shop.backing.inner.step_count);
}

test "a version that no process has is reported, and is never claimed" {
    var case: Case = undefined;
    try case.init(shop_module.ShipOrder2, shop_module.order);
    defer case.deinit();
    var old = try case.shop.open(shop_module.OldEngine, 1);
    defer old.deinit(gpa);
    try case.shop.round_until(&old, .abandoned, 1);
    const workflow = try case.shop.saved(shop_module.ShipOrder2, id(1));
    try std.testing.expect(case.shop.world.now_ms - workflow.due_ms >= limits.stuck_ms);
    try std.testing.expectEqual(0, workflow.fence);
    try case.shop.round_until(&case.engine, .completed, 1);
}

test "as many steps as the limit, and no more" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = limits.steps_max });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .completed, 1);
    _ = try case.shop.start(&case.engine, shop_module.Count, id(2), .{ .steps = limits.steps_max + 1 });
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    try std.testing.expectEqualStrings("TooManySteps", (try case.shop.saved(shop_module.Count, id(2))).last_error.slice());
}

test "two steps with one name never share a result" {
    var case: Case = undefined;
    try case.init(shop_module.SameName, .{ .steps = 0 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 2);
    try std.testing.expectEqualStrings("StepNameUsedTwice", (try case.shop.saved(shop_module.SameName, id(1))).last_error.slice());
    try std.testing.expectEqual(1, case.shop.world.effect_count);
}

test "a step name that cannot be saved pauses the workflow, and does not end the process" {
    const long: [limits.step_name_bytes_max + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "with/slash", &long }) |name| {
        var case: Case = undefined;
        try case.init(shop_module.NamedStep, .{ .name = name });
        defer case.deinit();
        try case.shop.round_until(&case.engine, .retry_scheduled, 1);
        try std.testing.expectEqualStrings("StepNameInvalid", case.shop.world.last_error.slice());
    }
    var case: Case = undefined;
    try case.init(shop_module.NamedStep, .{ .name = long[1..] });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .completed, 1);
}

test "a step inside another one pauses the workflow" {
    var case: Case = undefined;
    try case.init(shop_module.NestedStep, .{ .steps = 1 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    try std.testing.expectEqualStrings("StepInsideStep", case.shop.world.last_error.slice());
}

test "a hand-over does not bring an old error back" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 3 });
    defer case.deinit();
    const world = &case.shop.world;
    world.answer = .no_answer;
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    world.answer = .works;
    try case.shop.round_until(&case.engine, .step_completed, 1);
    case.engine.stop();
    while (!case.engine.is_idle()) try case.shop.round(&case.engine);
    const workflow = try case.shop.saved(shop_module.Count, id(1));
    try std.testing.expectEqual(null, workflow.ending);
    try std.testing.expectEqualStrings("", workflow.last_error.slice());
}

test "an error outside a step is a try without an answer" {
    var case: Case = undefined;
    try case.init(shop_module.NoStep, .{ .steps = 0 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 2);
    try std.testing.expectEqualStrings("ConnectionLost", (try case.shop.saved(shop_module.NoStep, id(1))).last_error.slice());
}

test "an input over the limit does not start" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 0 });
    defer case.deinit();
    const long: [limits.json_bytes_max]u8 = @splat('a');
    const input: shop_module.ShipOrder.Input = .{ .customer = &long, .parcels = "" };
    try std.testing.expectError(error.ValueUnwritable, case.shop.start(&case.engine, shop_module.ShipOrder, id(2), input));
}

test "a saved step that no longer fits its type stops the workflow, and is not read wrong" {
    var case: Case = undefined;
    try case.init(shop_module.ShipOrder, shop_module.order);
    defer case.deinit();
    try case.shop.round_until(&case.engine, .step_completed, 1);
    case.shop.world.answer = .no_answer;
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    case.shop.backing.inner.steps[0].record.text.set("\"no number\"");
    case.shop.world.answer = .works;
    try case.shop.round_until(&case.engine, .retry_scheduled, 2);
    try std.testing.expectEqualStrings("SavedValueUnreadable", case.shop.world.last_error.slice());
}

//! Ends the process at every point of a workflow, starts another one, and checks that the work is done as
//! if nothing had happened. Each storage has these checks, with a `ShopOn` of it. `Workflow` ships an order.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const gpa = shop_module.gpa;

const rounds_max = 10_000;

/// Runs a process until the workflow ends or the fuse does. Nothing of the process is left after it.
pub fn run_process(comptime Shop: type, comptime Workflow: type, shop: *Shop, points: ?u32) !void {
    shop.world.fuse = .{ .left = points };
    var engine = try shop.open(Shop.Engine, 1);
    defer engine.deinit(gpa);
    for (0..rounds_max) |_| {
        if (shop.world.fuse.is_burnt or try is_ended(Workflow, shop)) return;
        try shop.round(&engine);
    }
    return error.NeverEnds;
}

pub fn is_ended(comptime Workflow: type, shop: anytype) !bool {
    return (try shop.saved(Workflow, shop_module.id(1))).ending != null;
}

pub fn start_order(comptime Workflow: type, shop: anytype) !void {
    var engine = try shop.open(@TypeOf(shop.*).Engine, 1);
    defer engine.deinit(gpa);
    try std.testing.expectEqual(.started, try shop.start(&engine, Workflow, shop_module.id(1), shop_module.order));
}

/// The saved result, and what the services did, agree on one price.
pub fn check_shipped(comptime Workflow: type, shop: anytype) !void {
    const world = &shop.world;
    const price = world.amount_of("/reserve").?;
    var buffer: [64]u8 = undefined;
    const receipt = try std.fmt.bufPrint(&buffer, "{{\"price\":{d},\"parcels\":2}}", .{price});
    const workflow = try shop.saved(Workflow, shop_module.id(1));
    try std.testing.expectEqual(.completed, workflow.ending.?);
    try std.testing.expectEqualStrings(receipt, workflow.outcome.slice());
    try std.testing.expectEqual(price, world.amount_of("/charge").?);
    try std.testing.expectEqual(null, world.amount_of("/release"));
    // One effect for the reserve, one for the charge and one for each parcel.
    try std.testing.expectEqual(4, world.effect_count);
}

fn check_declined(comptime Workflow: type, shop: anytype) !void {
    const world = &shop.world;
    const workflow = try shop.saved(Workflow, shop_module.id(1));
    try std.testing.expectEqual(.failed, workflow.ending.?);
    try std.testing.expectEqualStrings("CardDeclined", workflow.outcome.slice());
    try std.testing.expectEqual(world.amount_of("/reserve").?, world.amount_of("/release").?);
    try std.testing.expectEqual(null, world.amount_of("/charge"));
    // A step that ends with a terminal error does not stop those beside it.
    if (Workflow == shop_module.ShipOrderInParallel) try std.testing.expectEqual(4, world.effect_count);
}

/// The points of a workflow that no crash interrupts.
fn count_points(comptime Shop: type, comptime Workflow: type) !u32 {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    try start_order(Workflow, &shop);
    try run_process(Shop, Workflow, &shop, null);
    try check_shipped(Workflow, &shop);
    return shop.world.fuse.passed;
}

pub fn check_two_crashes(comptime Shop: type, comptime Workflow: type) !void {
    const points = try count_points(Shop, Workflow);
    try std.testing.expect(points > 20);
    // The second processes that claimed the workflow, and those that ended while they had it.
    var claimed: u32 = 0;
    var ended: u32 = 0;
    for (0..points) |first| {
        for (0..points) |second| {
            var shop: Shop = undefined;
            try shop.init();
            defer shop.deinit();
            errdefer std.debug.print("crashes at the points {d} and {d}\n", .{ first, second });
            try start_order(Workflow, &shop);
            try run_process(Shop, Workflow, &shop, @intCast(first));
            // The next process starts when the lease has ended, so it spends its points on the workflow.
            shop.world.now_ms += hormiga.limits.lease_ms;
            const fence = (try shop.saved(Workflow, shop_module.id(1))).fence;
            if (!try is_ended(Workflow, &shop)) try run_process(Shop, Workflow, &shop, @intCast(second));
            claimed += @intFromBool((try shop.saved(Workflow, shop_module.id(1))).fence > fence);
            ended += @intFromBool(shop.world.fuse.is_burnt);
            if (!try is_ended(Workflow, &shop)) try run_process(Shop, Workflow, &shop, null);
            try check_shipped(Workflow, &shop);
        }
    }
    try std.testing.expect(claimed > points * points / 2);
    try std.testing.expect(ended > points * points / 4);
}

pub fn check_crash_after_terminal_error(comptime Shop: type, comptime Workflow: type) !void {
    for (0..40) |first| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("a crash at the point {d}\n", .{first});
        shop.world.declined = "/charge";
        try start_order(Workflow, &shop);
        try run_process(Shop, Workflow, &shop, @intCast(first));
        // Once the terminal error is saved, the bank would accept the card. The workflow must not ask again.
        if ((try shop.saved(Workflow, shop_module.id(1))).has_failed_step) shop.world.declined = null;
        if (!try is_ended(Workflow, &shop)) try run_process(Shop, Workflow, &shop, null);
        try check_declined(Workflow, &shop);
    }
}

pub fn check_failures(comptime Shop: type, comptime Workflow: type) !void {
    const points = try count_points(Shop, Workflow);
    for (0..points) |point| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("a failure at the point {d}\n", .{point});
        try start_order(Workflow, &shop);
        shop.world.fuse = .{ .left = @intCast(point), .only_fails = true };
        var engine = try shop.open(Shop.Engine, 1);
        defer engine.deinit(gpa);
        for (0..rounds_max) |_| {
            if (try is_ended(Workflow, &shop)) break;
            try shop.round(&engine);
        }
        try check_shipped(Workflow, &shop);
    }
}

pub fn check_sleeper(comptime Shop: type, comptime Workflow: type) !void {
    for (0..60) |rounds| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("asleep after {d} rounds\n", .{rounds});
        try start_order(Workflow, &shop);
        var sleeper = try shop.open(Shop.Engine, 1);
        defer sleeper.deinit(gpa);
        for (0..rounds) |_| try shop.round(&sleeper);
        shop.world.now_ms += hormiga.limits.lease_ms + 1;
        if (!try is_ended(Workflow, &shop)) try run_process(Shop, Workflow, &shop, null);
        const before = try shop.saved(Workflow, shop_module.id(1));
        for (0..rounds_max / 100) |_| try shop.round(&sleeper);
        const after = try shop.saved(Workflow, shop_module.id(1));
        try std.testing.expectEqual(before.fence, after.fence);
        try std.testing.expectEqualStrings(before.outcome.slice(), after.outcome.slice());
        try std.testing.expectEqual(before.step_count, after.step_count);
        try check_shipped(Workflow, &shop);
    }
}

pub fn check_two_processes(comptime Shop: type, comptime Workflow: type) !void {
    for (0..300) |seed| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("seed {d}\n", .{seed});
        try start_order(Workflow, &shop);
        var engines = [_]Shop.Engine{ try shop.open(Shop.Engine, 1), try shop.open(Shop.Engine, 1) };
        defer for (&engines) |*engine| engine.deinit(gpa);
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        for (0..rounds_max) |_| {
            if (try is_ended(Workflow, &shop)) break;
            // One jump in eight ends a lease, so both processes often believe that they have the workflow.
            if (random.uintLessThan(u32, 8) == 0) shop.world.now_ms += hormiga.limits.lease_ms;
            try shop.round(&engines[random.uintLessThan(usize, engines.len)]);
        }
        try check_shipped(Workflow, &shop);
    }
}

/// The most steps that `check_many_steps` saves. A storage with a limit of its own must take as many.
pub const many_steps = hormiga.limits.steps_max + 36;

/// The second process claims a workflow with more steps than the default limit.
pub fn check_many_steps(comptime Shop: type) !void {
    const Workflow = shop_module.CountInParallel;
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    shop.steps_max = many_steps;
    {
        var engine = try shop.open(Shop.Engine, 1);
        defer engine.deinit(gpa);
        _ = try shop.start(&engine, Workflow, shop_module.id(1), .{ .steps = many_steps });
        try shop.round_until(&engine, .step_completed, many_steps - 5);
        engine.stop();
        while (!engine.is_idle()) try shop.round(&engine);
    }
    const before = try shop.saved(Workflow, shop_module.id(1));
    try std.testing.expect(before.ending == null and before.step_count >= many_steps - 5);
    try run_process(Shop, Workflow, &shop, null);
    const after = try shop.saved(Workflow, shop_module.id(1));
    try std.testing.expectEqual(.completed, after.ending.?);
    try std.testing.expectEqual(many_steps, after.step_count);
    try std.testing.expectEqual(many_steps, shop.world.effect_count);
}

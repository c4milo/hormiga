//! Ends the process at every point of a workflow, starts another one, and checks that the work is done as
//! if nothing had happened.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const Shop = shop_module.Shop;
const Engine = shop_module.Engine;
const ShipOrder = shop_module.ShipOrder;
const gpa = shop_module.gpa;

const rounds_max = 10_000;

/// Runs a process until the workflow ends or the fuse does. Nothing of the process is left after it.
fn run_process(shop: *Shop, points: ?u32) !void {
    shop.world.fuse = .{ .left = points };
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    for (0..rounds_max) |_| {
        if (shop.world.fuse.is_burnt or is_ended(shop)) return;
        shop.round(&engine);
    }
    return error.NeverEnds;
}

fn is_ended(shop: *Shop) bool {
    return shop.saved(ShipOrder, shop_module.id(1)).ending != null;
}

fn start_order(shop: *Shop) !void {
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    try std.testing.expectEqual(.started, try shop.start(&engine, ShipOrder, shop_module.id(1), shop_module.order));
}

/// The saved result, and what the services did, agree on one price.
fn check_shipped(shop: *Shop) !void {
    const world = &shop.world;
    const price = world.amount_of("/reserve").?;
    var buffer: [64]u8 = undefined;
    const receipt = try std.fmt.bufPrint(&buffer, "{{\"price\":{d},\"parcels\":2}}", .{price});
    const workflow = shop.saved(ShipOrder, shop_module.id(1));
    try std.testing.expectEqual(.done, workflow.ending.?);
    try std.testing.expectEqualStrings(receipt, workflow.outcome.slice());
    try std.testing.expectEqual(price, world.amount_of("/charge").?);
    try std.testing.expectEqual(null, world.amount_of("/release"));
    // One effect for the reserve, one for the charge and one for each parcel.
    try std.testing.expectEqual(4, world.effect_count);
}

fn check_declined(shop: *Shop) !void {
    const world = &shop.world;
    const workflow = shop.saved(ShipOrder, shop_module.id(1));
    try std.testing.expectEqual(.refused, workflow.ending.?);
    try std.testing.expectEqualStrings("CardDeclined", workflow.outcome.slice());
    try std.testing.expectEqual(world.amount_of("/reserve").?, world.amount_of("/release").?);
    try std.testing.expectEqual(null, world.amount_of("/charge"));
}

/// The points of a workflow that no crash interrupts.
fn count_points() !u32 {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    try start_order(&shop);
    try run_process(&shop, null);
    try check_shipped(&shop);
    return shop.world.fuse.passed;
}

test "a crash at each point, and a second one at each point of the next process" {
    const points = try count_points();
    try std.testing.expect(points > 20);
    // The second processes that took the workflow, and those that ended while they had it.
    var taken: u32 = 0;
    var ended: u32 = 0;
    for (0..points) |first| {
        for (0..points) |second| {
            var shop: Shop = undefined;
            try shop.init();
            defer shop.deinit();
            errdefer std.debug.print("crashes at the points {d} and {d}\n", .{ first, second });
            try start_order(&shop);
            try run_process(&shop, @intCast(first));
            // The next process starts when the lease has ended, so it spends its points on the workflow.
            shop.world.now_ms += hormiga.limits.lease_ms;
            const fence = shop.saved(ShipOrder, shop_module.id(1)).fence;
            if (!is_ended(&shop)) try run_process(&shop, @intCast(second));
            taken += @intFromBool(shop.saved(ShipOrder, shop_module.id(1)).fence > fence);
            ended += @intFromBool(shop.world.fuse.is_burnt);
            if (!is_ended(&shop)) try run_process(&shop, null);
            try check_shipped(&shop);
        }
    }
    try std.testing.expect(taken > points * points / 2);
    try std.testing.expect(ended > points * points / 4);
}

test "a refusal takes the same way after a crash at each point" {
    for (0..40) |first| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("a crash at the point {d}\n", .{first});
        shop.world.declined = "/charge";
        try start_order(&shop);
        try run_process(&shop, @intCast(first));
        // After the refusal the bank would take the card. The workflow must not ask again.
        if (is_refusal_saved(&shop)) shop.world.declined = null;
        if (!is_ended(&shop)) try run_process(&shop, null);
        try check_declined(&shop);
    }
}

fn is_refusal_saved(shop: *Shop) bool {
    for (shop.memory.steps[0..shop.memory.step_count]) |*step| if (step.record.ending == .refused) return true;
    return false;
}

test "a storage call that fails at each point does no harm" {
    const points = try count_points();
    for (0..points) |point| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("a failure at the point {d}\n", .{point});
        try start_order(&shop);
        shop.world.fuse = .{ .left = @intCast(point), .only_fails = true };
        var engine = try shop.open(Engine, 1);
        defer engine.deinit(gpa);
        for (0..rounds_max) |_| {
            if (is_ended(&shop)) break;
            shop.round(&engine);
        }
        try check_shipped(&shop);
    }
}

test "a process that sleeps past its lease writes nothing more" {
    for (0..60) |rounds| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("asleep after {d} rounds\n", .{rounds});
        try start_order(&shop);
        var sleeper = try shop.open(Engine, 1);
        defer sleeper.deinit(gpa);
        for (0..rounds) |_| shop.round(&sleeper);
        shop.world.now_ms += hormiga.limits.lease_ms + 1;
        if (!is_ended(&shop)) try run_process(&shop, null);
        const before = shop.saved(ShipOrder, shop_module.id(1)).*;
        const steps = shop.memory.step_count;
        for (0..rounds_max / 100) |_| shop.round(&sleeper);
        const after = shop.saved(ShipOrder, shop_module.id(1));
        try std.testing.expectEqual(before.fence, after.fence);
        try std.testing.expectEqualStrings(before.outcome.slice(), after.outcome.slice());
        try std.testing.expectEqual(steps, shop.memory.step_count);
        try check_shipped(&shop);
    }
}

test "two processes with clocks that jump still do the work once" {
    for (0..300) |seed| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("seed {d}\n", .{seed});
        try start_order(&shop);
        var engines = [_]Engine{ try shop.open(Engine, 1), try shop.open(Engine, 1) };
        defer for (&engines) |*engine| engine.deinit(gpa);
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        for (0..rounds_max) |_| {
            if (is_ended(&shop)) break;
            // One jump in eight ends a lease, so both processes often believe that they have the workflow.
            if (random.uintLessThan(u32, 8) == 0) shop.world.now_ms += hormiga.limits.lease_ms;
            shop.round(&engines[random.uintLessThan(usize, engines.len)]);
        }
        try check_shipped(&shop);
    }
}

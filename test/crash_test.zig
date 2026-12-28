//! Ends the process at every point of a workflow, starts another one, and checks that the work is done as
//! if nothing had happened. Each storage has these checks, with a `ShopOn` of it.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const ShipOrder = shop_module.ShipOrder;
const gpa = shop_module.gpa;

const rounds_max = 10_000;

/// Runs a process until the workflow ends or the fuse does. Nothing of the process is left after it.
pub fn run_process(comptime Shop: type, shop: *Shop, points: ?u32) !void {
    shop.world.fuse = .{ .left = points };
    var engine = try shop.open(Shop.Engine, 1);
    defer engine.deinit(gpa);
    for (0..rounds_max) |_| {
        if (shop.world.fuse.is_burnt or try is_ended(shop)) return;
        try shop.round(&engine);
    }
    return error.NeverEnds;
}

pub fn is_ended(shop: anytype) !bool {
    return (try shop.saved(ShipOrder, shop_module.id(1))).ending != null;
}

pub fn start_order(shop: anytype) !void {
    var engine = try shop.open(@TypeOf(shop.*).Engine, 1);
    defer engine.deinit(gpa);
    try std.testing.expectEqual(.started, try shop.start(&engine, ShipOrder, shop_module.id(1), shop_module.order));
}

/// The saved result, and what the services did, agree on one price.
pub fn check_shipped(shop: anytype) !void {
    const world = &shop.world;
    const price = world.amount_of("/reserve").?;
    var buffer: [64]u8 = undefined;
    const receipt = try std.fmt.bufPrint(&buffer, "{{\"price\":{d},\"parcels\":2}}", .{price});
    const workflow = try shop.saved(ShipOrder, shop_module.id(1));
    try std.testing.expectEqual(.done, workflow.ending.?);
    try std.testing.expectEqualStrings(receipt, workflow.outcome.slice());
    try std.testing.expectEqual(price, world.amount_of("/charge").?);
    try std.testing.expectEqual(null, world.amount_of("/release"));
    // One effect for the reserve, one for the charge and one for each parcel.
    try std.testing.expectEqual(4, world.effect_count);
}

fn check_declined(shop: anytype) !void {
    const world = &shop.world;
    const workflow = try shop.saved(ShipOrder, shop_module.id(1));
    try std.testing.expectEqual(.refused, workflow.ending.?);
    try std.testing.expectEqualStrings("CardDeclined", workflow.outcome.slice());
    try std.testing.expectEqual(world.amount_of("/reserve").?, world.amount_of("/release").?);
    try std.testing.expectEqual(null, world.amount_of("/charge"));
}

/// The points of a workflow that no crash interrupts.
fn count_points(comptime Shop: type) !u32 {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    try start_order(&shop);
    try run_process(Shop, &shop, null);
    try check_shipped(&shop);
    return shop.world.fuse.passed;
}

pub fn check_two_crashes(comptime Shop: type) !void {
    const points = try count_points(Shop);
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
            try run_process(Shop, &shop, @intCast(first));
            // The next process starts when the lease has ended, so it spends its points on the workflow.
            shop.world.now_ms += hormiga.limits.lease_ms;
            const fence = (try shop.saved(ShipOrder, shop_module.id(1))).fence;
            if (!try is_ended(&shop)) try run_process(Shop, &shop, @intCast(second));
            taken += @intFromBool((try shop.saved(ShipOrder, shop_module.id(1))).fence > fence);
            ended += @intFromBool(shop.world.fuse.is_burnt);
            if (!try is_ended(&shop)) try run_process(Shop, &shop, null);
            try check_shipped(&shop);
        }
    }
    try std.testing.expect(taken > points * points / 2);
    try std.testing.expect(ended > points * points / 4);
}

pub fn check_crash_after_refusal(comptime Shop: type) !void {
    for (0..40) |first| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("a crash at the point {d}\n", .{first});
        shop.world.declined = "/charge";
        try start_order(&shop);
        try run_process(Shop, &shop, @intCast(first));
        // After the refusal the bank would take the card. The workflow must not ask again.
        if ((try shop.saved(ShipOrder, shop_module.id(1))).has_refusal) shop.world.declined = null;
        if (!try is_ended(&shop)) try run_process(Shop, &shop, null);
        try check_declined(&shop);
    }
}

pub fn check_failures(comptime Shop: type) !void {
    const points = try count_points(Shop);
    for (0..points) |point| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("a failure at the point {d}\n", .{point});
        try start_order(&shop);
        shop.world.fuse = .{ .left = @intCast(point), .only_fails = true };
        var engine = try shop.open(Shop.Engine, 1);
        defer engine.deinit(gpa);
        for (0..rounds_max) |_| {
            if (try is_ended(&shop)) break;
            try shop.round(&engine);
        }
        try check_shipped(&shop);
    }
}

pub fn check_sleeper(comptime Shop: type) !void {
    for (0..60) |rounds| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("asleep after {d} rounds\n", .{rounds});
        try start_order(&shop);
        var sleeper = try shop.open(Shop.Engine, 1);
        defer sleeper.deinit(gpa);
        for (0..rounds) |_| try shop.round(&sleeper);
        shop.world.now_ms += hormiga.limits.lease_ms + 1;
        if (!try is_ended(&shop)) try run_process(Shop, &shop, null);
        const before = try shop.saved(ShipOrder, shop_module.id(1));
        for (0..rounds_max / 100) |_| try shop.round(&sleeper);
        const after = try shop.saved(ShipOrder, shop_module.id(1));
        try std.testing.expectEqual(before.fence, after.fence);
        try std.testing.expectEqualStrings(before.outcome.slice(), after.outcome.slice());
        try std.testing.expectEqual(before.step_count, after.step_count);
        try check_shipped(&shop);
    }
}

pub fn check_two_processes(comptime Shop: type) !void {
    for (0..300) |seed| {
        var shop: Shop = undefined;
        try shop.init();
        defer shop.deinit();
        errdefer std.debug.print("seed {d}\n", .{seed});
        try start_order(&shop);
        var engines = [_]Shop.Engine{ try shop.open(Shop.Engine, 1), try shop.open(Shop.Engine, 1) };
        defer for (&engines) |*engine| engine.deinit(gpa);
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        for (0..rounds_max) |_| {
            if (try is_ended(&shop)) break;
            // One jump in eight ends a lease, so both processes often believe that they have the workflow.
            if (random.uintLessThan(u32, 8) == 0) shop.world.now_ms += hormiga.limits.lease_ms;
            try shop.round(&engines[random.uintLessThan(usize, engines.len)]);
        }
        try check_shipped(&shop);
    }
}

test "a crash at each point, and a second one at each point of the next process" {
    try check_two_crashes(shop_module.Shop);
}

test "a refusal takes the same way after a crash at each point" {
    try check_crash_after_refusal(shop_module.Shop);
}

test "a storage call that fails at each point does no harm" {
    try check_failures(shop_module.Shop);
}

test "a process that sleeps past its lease writes nothing more" {
    try check_sleeper(shop_module.Shop);
}

test "two processes with clocks that jump still do the work once" {
    try check_two_processes(shop_module.Shop);
}

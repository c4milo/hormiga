//! How often an engine looks for work, when the program chose the time.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const Count = shop_module.Count;
const Engine = shop_module.Engine;
const Shop = shop_module.Shop;
const gpa = shop_module.gpa;
const id = shop_module.id;

const look_ms = 3_600_000;

fn open(shop: *Shop) !Engine {
    return .init(gpa, .{
        .context = &shop.world,
        .storage = &shop.storage,
        .seed = 1,
        .look_ms = look_ms,
        .features = .target(),
        .observe = shop_module.World.observe,
    });
}

/// Polls the engine only when it asks for it. Gives the number of polls.
fn sleep_until(shop: *Shop, engine: *Engine, until_ms: u64) !u32 {
    const world = &shop.world;
    var polls: u32 = 0;
    while (world.now_ms < until_ms) : (polls += 1) {
        if (polls == 10_000) return error.NeverEnds;
        // The second poll has the answers of the storage, as after an event of a loop.
        _ = engine.poll(world.now_ms);
        world.now_ms = @max(world.now_ms + 1, @min(engine.poll(world.now_ms), until_ms));
    }
    return polls;
}

test "an idle engine looks for work as often as the program says" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try open(&shop);
    defer engine.deinit(gpa);
    _ = try sleep_until(&shop, &engine, shop.world.now_ms + 10 * look_ms);
    const looks = shop.storage.calls.get(.take);
    try std.testing.expect(looks >= 9 and looks <= 11);
}

test "a program that sleeps until the next poll still hears of an abandoned workflow" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try open(&shop);
    defer engine.deinit(gpa);
    const minutes = 20;
    const polls = try sleep_until(&shop, &engine, shop.world.now_ms + minutes * std.time.ms_per_min);
    const looks = shop.storage.calls.get(.find_abandoned);
    try std.testing.expect(looks >= minutes - 1 and looks <= minutes);
    try std.testing.expect(polls < 5 * minutes);
}

test "a look that fails is tried again soon, also when an idle engine looks rarely" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try open(&shop);
    defer engine.deinit(gpa);
    _ = try shop.start(&engine, Count, id(1), .{ .steps = 1 });
    shop.world.fuse = .{ .left = 0, .only_fails = true };
    const start_ms = shop.world.now_ms;
    try shop.round_until(&engine, .done, 1);
    try std.testing.expectEqual(1, shop.world.events.get(.storage_failed));
    try std.testing.expect(shop.world.now_ms - start_ms < 10_000);
}

test "a look goes on where the last one ended, except after a start or a wake" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try open(&shop);
    defer engine.deinit(gpa);
    const world = &shop.world;
    _ = try sleep_until(&shop, &engine, world.now_ms + 3 * look_ms);
    try std.testing.expect(shop.storage.is_continued);
    engine.wake();
    _ = engine.poll(world.now_ms);
    try std.testing.expect(!shop.storage.is_continued);
    _ = try sleep_until(&shop, &engine, world.now_ms + 2 * look_ms);
    try std.testing.expect(shop.storage.is_continued);
    _ = try shop.start(&engine, Count, id(1), .{ .steps = 1 });
    _ = engine.poll(world.now_ms);
    try std.testing.expect(!shop.storage.is_continued);
}

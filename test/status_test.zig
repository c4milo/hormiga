//! What a program reads of a workflow from outside, and how often an idle engine looks for work.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");

const Shop = shop_module.Shop;
const Engine = shop_module.Engine;
const ShipOrder = shop_module.ShipOrder;
const Count = shop_module.Count;
const gpa = shop_module.gpa;
const id = shop_module.id;

var strings: [hormiga.limits.json_bytes_max]u8 = undefined;

test "a program reads the result of a workflow that has ended" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    try std.testing.expectEqual(.absent, try shop.status(&engine, ShipOrder, id(1), &strings));
    _ = try shop.start(&engine, ShipOrder, id(1), shop_module.order);
    try std.testing.expectEqual(.unfinished, try shop.status(&engine, ShipOrder, id(1), &strings));
    try shop.round_until(&engine, .done, 1);
    const status = try shop.status(&engine, ShipOrder, id(1), &strings);
    try std.testing.expectEqual(2, status.done.parcels);
    try std.testing.expectEqual(shop.world.amount_of("/charge").?, status.done.price);
    // The same ID in another kind is another workflow.
    try std.testing.expectEqual(.absent, try shop.status(&engine, Count, id(1), &strings));
}

test "a program reads the final error of a workflow, and a workflow with no result" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    shop.world.declined = "/charge";
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    _ = try shop.start(&engine, ShipOrder, id(1), shop_module.order);
    try shop.round_until(&engine, .refused, 1);
    try std.testing.expectEqual(error.CardDeclined, (try shop.status(&engine, ShipOrder, id(1), &strings)).refused);
    _ = try shop.start(&engine, Count, id(1), .{ .steps = 1 });
    try shop.round_until(&engine, .done, 1);
    try std.testing.expectEqual({}, (try shop.status(&engine, Count, id(1), &strings)).done);
}

test "a saved ending that the program does not know is an error" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    _ = try shop.start(&engine, ShipOrder, id(1), shop_module.order);
    try shop.round_until(&engine, .done, 1);
    const workflow = &shop.backing.inner.workflows[0];
    workflow.outcome.set("[]");
    try std.testing.expectError(error.SavedValueUnreadable, shop.status(&engine, ShipOrder, id(1), &strings));
    workflow.ending = .refused;
    workflow.outcome.set("BankClosed");
    try std.testing.expectError(error.SavedValueUnreadable, shop.status(&engine, ShipOrder, id(1), &strings));
}

test "an idle engine looks for work as often as the program says" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    const look_ms = 60_000;
    var engine: Engine = try .init(gpa, .{
        .context = &shop.world,
        .storage = &shop.storage,
        .seed = 1,
        .look_ms = look_ms,
        .features = .target(),
    });
    defer engine.deinit(gpa);
    const start_ms = shop.world.now_ms;
    while (shop.world.now_ms < start_ms + 10 * look_ms) try shop.round(&engine);
    const looks = shop.storage.calls.get(.take);
    try std.testing.expect(looks >= 9 and looks <= 11);
}

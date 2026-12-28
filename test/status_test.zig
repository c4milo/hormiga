//! What a program reads of a workflow from outside: whether it has ended, and with what.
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
    try std.testing.expectEqual(.not_found, try shop.status(&engine, ShipOrder, id(1), &strings));
    _ = try shop.start(&engine, ShipOrder, id(1), shop_module.order);
    try std.testing.expectEqual(.running, try shop.status(&engine, ShipOrder, id(1), &strings));
    try shop.round_until(&engine, .completed, 1);
    const status = try shop.status(&engine, ShipOrder, id(1), &strings);
    try std.testing.expectEqual(2, status.completed.parcels);
    try std.testing.expectEqual(shop.world.amount_of("/charge").?, status.completed.price);
    // The same ID in another kind is another workflow.
    try std.testing.expectEqual(.not_found, try shop.status(&engine, Count, id(1), &strings));
}

test "a program reads the terminal error of a workflow, and a workflow with no result" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    shop.world.declined = "/charge";
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    _ = try shop.start(&engine, ShipOrder, id(1), shop_module.order);
    try shop.round_until(&engine, .failed, 1);
    try std.testing.expectEqual(error.CardDeclined, (try shop.status(&engine, ShipOrder, id(1), &strings)).failed);
    _ = try shop.start(&engine, Count, id(1), .{ .steps = 1 });
    try shop.round_until(&engine, .completed, 1);
    try std.testing.expectEqual({}, (try shop.status(&engine, Count, id(1), &strings)).completed);
}

test "a saved ending that the program does not know is an error" {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    var engine = try shop.open(Engine, 1);
    defer engine.deinit(gpa);
    _ = try shop.start(&engine, ShipOrder, id(1), shop_module.order);
    try shop.round_until(&engine, .completed, 1);
    const workflow = &shop.backing.inner.workflows[0];
    workflow.outcome.set("[]");
    try std.testing.expectError(error.SavedValueUnreadable, shop.status(&engine, ShipOrder, id(1), &strings));
    workflow.ending = .failed;
    workflow.outcome.set("BankClosed");
    try std.testing.expectError(error.SavedValueUnreadable, shop.status(&engine, ShipOrder, id(1), &strings));
}

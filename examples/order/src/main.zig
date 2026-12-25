//! A program that ships an order, a crash in the middle, and a second program that goes on.
//!
//! Both programs are in this one process, and the storage in memory stands for a database that lives on.
const std = @import("std");
const hormiga = @import("hormiga");
const orders = @import("orders");
const Shop = @import("shop").Shop;

const ShipOrder = hormiga.Workflow("ship order", 1, orders.ship_order);
const Engine = hormiga.Engine(hormiga.Memory, &.{ShipOrder});

/// More rounds than either program needs, so the loops end in any case.
const rounds_max = 1_000;

pub fn main(init: std.process.Init) !void {
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    var shop: Shop = .{ .out = &stdout.interface };
    var storage: hormiga.Memory = try .init(init.gpa, .{ .workflows_max = 10, .steps_max = 100 });
    defer storage.deinit(init.gpa);

    // A real program reads the clock. This one makes its own time, so nobody waits for the lease.
    var now_ms: u64 = 1_800_000_000_000;

    shop.print("The first program\n", .{});
    var first = try open(init.gpa, &shop, &storage, 1);
    const order_id = try hormiga.Uuid.parse("0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001");
    var start = first.start(ShipOrder, order_id, .{ .customer = "Ada", .books = 3 }, now_ms);
    // The storage in memory answers at once. With another one, the event loop polls the start too.
    _ = try start.wait_poll().?;

    // Two polls: the price is saved, and the bank has the call. Then the program crashes.
    for (0..2) |_| now_ms = @max(first.poll(now_ms), now_ms + 1);
    first.deinit(init.gpa);
    shop.print("It crashes before the bank answers.\n\nThe second program, after the lease has ended\n", .{});
    now_ms += hormiga.limits.lease_ms;

    var second = try open(init.gpa, &shop, &storage, 2);
    defer second.deinit(init.gpa);
    for (0..rounds_max) |_| {
        if (shop.is_done) break;
        now_ms = @max(second.poll(now_ms), now_ms + 1);
    }
    shop.print("\nThe saved result: {s}\n", .{storage.find(ShipOrder.kind, order_id).?.outcome.slice()});
    try shop.out.flush();
}

fn open(gpa: std.mem.Allocator, shop: *Shop, storage: *hormiga.Memory, seed: u64) !Engine {
    return .init(gpa, .{
        .context = shop,
        .storage = storage,
        .seed = seed,
        .features = .detect(),
        .observe = Shop.observe,
    });
}

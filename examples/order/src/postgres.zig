//! The same order with a storage in PostgreSQL, so it survives a real end of the program.
//!
//! `order_postgres crash` ends while the bank works. `order_postgres` then waits for the lease and goes on. The variable
//! `DATABASE_URL` says where the server is.
const std = @import("std");
const hormiga = @import("hormiga");
const hormiga_postgres = @import("hormiga_postgres");
const orders = @import("orders");
const rotor = @import("rotor");
const trompa = @import("trompa");
const trompa_rotor = @import("trompa_rotor");
const Shop = @import("shop").Shop;

const Client = trompa_rotor.Client(.{ .statements = &hormiga_postgres.statements, .connections = 2 });
const Queries = hormiga_postgres.Queries(Client);
const Storage = hormiga_postgres.Storage(Client, Queries);
const ShipOrder = hormiga.Workflow("ship order", 1, orders.ship_order);
const Engine = hormiga.Engine(Storage, &.{ShipOrder});

const loop_options: rotor.Loop.Options = .{ .operations = Client.loop_operations };
/// The program gives up after this time without the end of the order.
const patience_ms = hormiga.limits.lease_ms + 15_000;

// They do not move, because the client and the queries point to them.
var loop_memory: [rotor.Loop.memory_bytes(&loop_options)]u8 align(rotor.memory_alignment) = undefined;
var loop: rotor.Loop = undefined;
var client: Client = undefined;
var url_buffer: [1024]u8 = undefined;
var url: trompa.ConnectionUrl = undefined;

pub fn main(init: std.process.Init) !void {
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var shop: Shop = .{ .out = &stdout.interface };
    defer shop.out.flush() catch {};
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const crashes = arguments.len > 1 and std.mem.eql(u8, arguments[1], "crash");

    try connect(&init);
    var storage: Storage = .{ .client = &client };
    var seed: u64 = undefined;
    init.io.random(std.mem.asBytes(&seed));
    var engine = try Engine.init(init.gpa, .{
        .context = &shop,
        .storage = &storage,
        .seed = seed,
        .features = .detect(),
        .observe = Shop.observe,
    });

    const order_id = try hormiga.Uuid.parse("0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001");
    const start_ms = clock_ms(init.io);
    // It does not move after its first poll, because its query points to it.
    var start = engine.start(ShipOrder, order_id, .{ .customer = "Ada", .books = 3 }, start_ms);
    const started = while (true) : (try turn(start_ms, start_ms + 1_000)) {
        if (start.wait_poll()) |answer| break try answer;
    };
    if (started == .exists) shop.print("The order is there already. Its lease has to end first.\n", .{});

    var now_ms = start_ms;
    while (now_ms < start_ms + patience_ms) : (now_ms = clock_ms(init.io)) {
        const next_ms = engine.poll(now_ms);
        if (crashes and shop.is_charging) {
            shop.print("It crashes before the bank answers.\n", .{});
            try shop.out.flush();
            std.process.exit(0);
        }
        if (shop.is_done) break;
        try shop.out.flush();
        try turn(now_ms, next_ms);
    }
    shop.print("{s}\n", .{if (shop.is_done) "The order is shipped." else "Nothing is left to do for the order."});

    // The storage must have no call left when the engine ends.
    engine.stop();
    while (!engine.is_idle()) {
        now_ms = clock_ms(init.io);
        const next_ms = engine.poll(now_ms);
        try turn(now_ms, next_ms);
    }
    engine.deinit(init.gpa);
    try client.finish();
}

fn connect(init: *const std.process.Init) !void {
    const text = init.environ_map.get("DATABASE_URL") orelse return error.DatabaseUrlMissing;
    url = try .parse(text, &url_buffer);
    // A server with TLS needs its certificate authorities here. trompa's README shows how to read them.
    if (url.needs_anchors()) return error.ExampleHasNoTls;
    try loop.init(&loop_memory, &loop_options);
    try client.init(.{ .io = init.io, .loop = &loop, .config = url.config(&.{}) });
    if (try hormiga_postgres.Migrations.run(&client, .migrate, .fromSeconds(60)) != .version) return error.MigrationFailed;
}

/// Runs the event loop until something happens, or until `next_ms`.
fn turn(now_ms: u64, next_ms: u64) !void {
    var events: [32]rotor.Event = undefined;
    const wake_ns = loop.now_ns() + @max(1, next_ms -| now_ms) * std.time.ns_per_ms;
    loop.wait_until(.least(client.drive(), .at(wake_ns)));
    const count = try loop.tick(&events, rotor.constants.wait_ns_max);
    for (events[0..count]) |event| std.debug.assert(client.apply(event));
    while (client.take()) |event| std.debug.assert(Queries.take(&event) != .other);
}

fn clock_ms(io: std.Io) u64 {
    return @intCast(std.Io.Clock.real.now(io).toMilliseconds());
}

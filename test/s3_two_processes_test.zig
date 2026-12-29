//! Two processes that share a store, while requests are lost, late and repeated by chance.
const std = @import("std");
const crash_test = @import("crash_test.zig");
const s3_shop = @import("s3_shop.zig");
const shop_module = @import("shop.zig");
const hormiga = @import("hormiga");

const Shop = s3_shop.Shop;
const gpa = std.testing.allocator;

const seeds = 300;
const rounds_max = 100_000;

/// The second process of a shop. It has a client and a storage of its own.
const Second = struct {
    process: s3_shop.Process,
    storage: Shop.Storage,
    engine: Shop.Engine,

    fn init(second: *Second, shop: *Shop) !void {
        try second.process.init(&shop.backing.store, 2);
        errdefer second.process.deinit();
        second.storage = .{ .inner = &second.process.storage, .world = &shop.world };
        second.engine = try .init(gpa, .{
            .context = &shop.world,
            .storage = &second.storage,
            .concurrent_workflows_max = 1,
            .seed = 2,
            .features = .target(),
        });
    }

    fn deinit(second: *Second) void {
        second.engine.deinit(gpa);
        second.process.deinit();
    }
};

test "two processes on a bad network do the work once" {
    // The simulated store fails the test at a write that breaks a rule.
    var claims: u64 = 0;
    for (0..seeds) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        claims += try ship(shop_module.ShipOrder, seed);
        claims += try ship(shop_module.ShipOrderInParallel, seed);
    }
    // On average, each workflow was claimed more than twice.
    try std.testing.expect(claims > 2 * 2 * seeds);
}

fn ship(comptime Workflow: type, seed: u64) !u64 {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    try crash_test.start_order(Workflow, &shop);
    var first = try shop.open(Shop.Engine, 1);
    defer first.deinit(gpa);
    var second: Second = undefined;
    try second.init(&shop);
    defer second.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    shop.backing.client.random = random;
    second.process.client.random = random;
    for (0..rounds_max) |_| {
        if (try crash_test.is_ended(Workflow, &shop)) break;
        // A lease often ends while its process has a request on its way.
        if (random.uintLessThan(u32, 32) == 0) shop.world.now_ms += hormiga.limits.lease_ms;
        if (random.boolean()) try shop.round(&first) else try shop.round(&second.engine);
        try second.process.client.turn();
    }
    try crash_test.check_shipped(Workflow, &shop);
    return (try shop.saved(Workflow, shop_module.id(1))).fence;
}

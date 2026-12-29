//! The storage in S3, against a simulated store. test/s3_server_test.zig sends the same requests to a real one.
const std = @import("std");
const hormiga = @import("hormiga");
const crash_test = @import("crash_test.zig");
const object_store = @import("object_store.zig");
const s3_shop = @import("s3_shop.zig");
const shop_module = @import("shop.zig");
const storage_contract = @import("storage_contract.zig");

const Contract = storage_contract.Contract(s3_shop.Storage);
const Fault = object_store.Fault;
const Case = s3_shop.Case;
const Process = s3_shop.Process;
const Shop = s3_shop.Shop;
const ShipOrder = shop_module.ShipOrder;
const gpa = std.testing.allocator;
const id = shop_module.id;
const kind = storage_contract.kind;

const unfinished = s3_shop.prefix ++ "unfinished/";

test {
    _ = @import("s3_scan_test.zig");
    _ = @import("s3_two_processes_test.zig");
}

var record_steps: [hormiga.limits.steps_max]hormiga.storage.StepRecord = undefined;
var record: hormiga.storage.Record = storage_contract.empty_record(&record_steps);

test "the storage in S3 holds the contract" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try storage_contract.check_contract(s3_shop.Storage, case.contract());
}

test "a crash at each point, and a second one at each point of the next process" {
    try crash_test.check_two_crashes(Shop, shop_module.ShipOrder);
    try crash_test.check_two_crashes(Shop, shop_module.ShipOrderInParallel);
}

test "a workflow ends with the same terminal error after a crash at each point" {
    try crash_test.check_crash_after_terminal_error(Shop, shop_module.ShipOrder);
    try crash_test.check_crash_after_terminal_error(Shop, shop_module.ShipOrderInParallel);
}

test "a workflow with more steps than the default goes on in another process" {
    try crash_test.check_many_steps(Shop);
}

test "a storage call that fails at each point does no harm" {
    try crash_test.check_failures(Shop, shop_module.ShipOrder);
    try crash_test.check_failures(Shop, shop_module.ShipOrderInParallel);
}

test "a process that sleeps past its lease writes nothing more" {
    try crash_test.check_sleeper(Shop, shop_module.ShipOrder);
    try crash_test.check_sleeper(Shop, shop_module.ShipOrderInParallel);
}

test "two processes with clocks that jump still do the work once" {
    try crash_test.check_two_processes(Shop, shop_module.ShipOrder);
    try crash_test.check_two_processes(Shop, shop_module.ShipOrderInParallel);
}

/// Ships an order while the request with this number has this fault. Gives the number of requests.
fn ship_with(fault: Fault, number: u32) !u32 {
    var shop: Shop = undefined;
    try shop.init();
    defer shop.deinit();
    errdefer std.debug.print("{t} at the request {d}\n", .{ fault, number });
    shop.backing.client.fault = fault;
    shop.backing.client.fault_at = number;
    var starter = try shop.open(Shop.Engine, 1);
    defer starter.deinit(gpa);
    // Whatever happened to the first start, the second one is safe.
    _ = shop.start(&starter, ShipOrder, id(1), shop_module.order) catch {};
    _ = try shop.start(&starter, ShipOrder, id(1), shop_module.order);
    try crash_test.run_process(Shop, ShipOrder, &shop, null);
    try crash_test.check_shipped(ShipOrder, &shop);
    // The next claim finds nothing, and deletes a mark that is left.
    var idle = try shop.open(Shop.Engine, 1);
    defer idle.deinit(gpa);
    for (0..200) |_| try shop.round(&idle);
    try std.testing.expectEqual(0, shop.backing.store.count(unfinished));
    return shop.backing.client.sent;
}

test "a fault of each request does no harm" {
    const requests = try ship_with(.none, 0);
    try std.testing.expect(requests > 20);
    for (std.enums.values(Fault)) |fault| {
        for (1..requests + 1) |number| _ = try ship_with(fault, @intCast(number));
    }
}

test "one lost answer costs no lease" {
    for ([_]Fault{ .lost_before, .lost_after, .sent_twice, .busy }) |fault| {
        // The fault hits the write: the third request of a start and of a claim, and the second one of a save and of an end.
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const contract = case.contract();
        const client = &case.process.client;
        client.fault = fault;
        client.fault_at = 3;
        try std.testing.expectEqual(.started, try contract.start(kind, 1));
        client.fault_at = client.sent + 3;
        try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
        try std.testing.expectEqual(1, record.fence);
        client.fault_at = client.sent + 2;
        try std.testing.expectEqual(.saved, try contract.save(record.lease(), null, "One"));
        client.fault_at = client.sent + 2;
        try std.testing.expectEqual(.held, try contract.end(record.lease()));
        try std.testing.expectEqual(0, case.store.count(unfinished));
    }
}

test "of two processes that claim one workflow at once, one gets it" {
    var store: object_store.ObjectStore = .{};
    defer store.deinit();
    var processes: [2]Process = undefined;
    for (&processes, 1..) |*process, seed| try process.init(&store, seed);
    defer for (&processes) |*process| process.deinit();
    s3_shop.current = &processes[0].client;
    const contract: Contract = .{ .storage = &processes[0].storage, .settle = s3_shop.settle };
    _ = try contract.start(kind, 1);

    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    const request: hormiga.storage.ClaimRequest = .{ .registered_workflows = &.{.{ .kind = kind, .version = 1 }}, .now_ms = 10, .lease_until_ms = 110 };
    var claims = [_]@TypeOf(processes[0].storage.claim(request, &records[0])){ processes[0].storage.claim(request, &records[0]), processes[1].storage.claim(request, &records[1]) };
    s3_shop.second = &processes[1].client;
    defer s3_shop.second = null;
    // The requests of the two go in step, so both read the object before one writes it.
    const answers = try storage_contract.race(hormiga.storage.Claimed, &claims, s3_shop.settle);
    try std.testing.expectEqual(.claimed, answers[0]);
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 110 }, answers[1]);
}

test "a store that refuses, and one that is down, are different errors" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    case.store.outage = .{ .status = 403, .body = "<Error><Code>AccessDenied</Code></Error>" };
    try std.testing.expectError(error.StoreRefused, contract.start(kind, 1));
    try std.testing.expectError(error.StoreRefused, contract.claim(10, &record));
    // Without the bucket, a workflow is not absent.
    case.store.outage = .{ .status = 404, .body = "<Error><Code>NoSuchBucket</Code></Error>" };
    try std.testing.expectError(error.StoreRefused, contract.status(.nil));
    case.store.outage = .{ .status = 503 };
    try std.testing.expectError(error.StoreUnavailable, contract.start(kind, 1));
    case.store.outage = null;
    try std.testing.expectEqual(.started, try contract.start(kind, 1));
}

test "a call waits while the client is full" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var status = case.process.storage.find_status(.{ .kind = kind, .id = .nil, .now_ms = 10 });
    case.process.client.is_full = true;
    for (0..100) |_| {
        try std.testing.expectEqual(null, status.wait_poll());
        try case.process.client.turn();
    }
    case.process.client.is_full = false;
    try std.testing.expectEqual(.not_found, try case.contract().wait(status));
}

test "more calls than the storage has memory for wait for their turn" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const storage = &case.process.storage;
    const Start = @TypeOf(storage.start(undefined));
    var starts: [10]Start = undefined;
    for (&starts, 0..) |*start, index| start.* = storage.start(.{ .kind = kind, .id = id(@intCast(index)), .version = 1, .input = "{}", .now_ms = 10 });
    var is_started: [starts.len]bool = @splat(false);
    for (0..100) |_| {
        for (&starts, &is_started) |*start, *done| {
            if (!done.*) if (start.wait_poll()) |answer| {
                try std.testing.expectEqual(.started, try answer);
                done.* = true;
            };
        }
        try case.process.client.turn();
    }
    try std.testing.expectEqual(@as([starts.len]bool, @splat(true)), is_started);
}

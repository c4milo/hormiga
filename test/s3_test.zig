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
const Process = s3_shop.Process;
const Shop = s3_shop.Shop;
const ShipOrder = shop_module.ShipOrder;
const gpa = std.testing.allocator;
const id = shop_module.id;
const kind = storage_contract.kind;

const workflows = s3_shop.prefix ++ "workflows/";
const unfinished = s3_shop.prefix ++ "unfinished/";

test {
    _ = @import("s3_two_processes_test.zig");
}

/// One process and its store, for the tests that call the storage without an engine.
const Case = struct {
    store: object_store.ObjectStore,
    process: Process,

    fn init(case: *Case) !void {
        case.store = .{};
        try case.process.init(&case.store, 1);
        current = &case.process.client;
    }

    fn deinit(case: *Case) void {
        case.process.deinit();
        case.store.deinit();
    }

    fn contract(case: *Case) Contract {
        return .{ .storage = &case.process.storage, .settle = settle };
    }
};

/// The client that `settle` runs.
var current: *object_store.Client = undefined;
var record: hormiga.storage.Record = undefined;

fn settle() anyerror!void {
    return current.turn();
}

test "the storage in S3 holds the contract" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try storage_contract.check_contract(s3_shop.Storage, case.contract());
}

test "a crash at each point, and a second one at each point of the next process" {
    try crash_test.check_two_crashes(Shop);
}

test "a refusal takes the same way after a crash at each point" {
    try crash_test.check_crash_after_refusal(Shop);
}

test "a storage call that fails at each point does no harm" {
    try crash_test.check_failures(Shop);
}

test "a process that sleeps past its lease writes nothing more" {
    try crash_test.check_sleeper(Shop);
}

test "two processes with clocks that jump still do the work once" {
    try crash_test.check_two_processes(Shop);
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
    try crash_test.run_process(Shop, &shop, null);
    try crash_test.check_shipped(&shop);
    // The next look finds nothing, and deletes a mark that is left.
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
        // The third request of a save is the read after the lost write.
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const contract = case.contract();
        const client = &case.process.client;
        client.fault = fault;
        client.fault_at = 3;
        try std.testing.expectEqual(.started, try contract.start(kind, 1));
        client.fault_at = client.sent + 3;
        try std.testing.expectEqual(.taken, try contract.take(10, &record));
        try std.testing.expectEqual(1, record.fence);
        client.fault_at = client.sent + 2;
        try std.testing.expectEqual(.saved, try contract.save(record.lease(), null, "One"));
        client.fault_at = client.sent + 2;
        try std.testing.expectEqual(.held, try contract.end(record.lease()));
        try std.testing.expectEqual(0, case.store.count(unfinished));
    }
}

test "of two processes that take one workflow at once, one gets it" {
    var store: object_store.ObjectStore = .{};
    defer store.deinit();
    var processes: [2]Process = undefined;
    for (&processes, 1..) |*process, seed| try process.init(&store, seed);
    defer for (&processes) |*process| process.deinit();
    current = &processes[0].client;
    const contract: Contract = .{ .storage = &processes[0].storage, .settle = settle };
    _ = try contract.start(kind, 1);

    const records = try gpa.create([2]hormiga.storage.Record);
    defer gpa.destroy(records);
    const look: hormiga.storage.Look = .{ .known = &.{.{ .kind = kind, .version = 1 }}, .now_ms = 10, .lease_until_ms = 110 };
    var takes = .{ processes[0].storage.take(look, &records[0]), processes[1].storage.take(look, &records[1]) };
    var answers: [2]?hormiga.storage.Taken = @splat(null);
    // The requests of the two go in step, so both read the object before one writes it.
    for (0..20) |_| {
        inline for (&takes, &answers) |*take, *answer| {
            if (answer.* == null) if (take.wait_poll()) |given| {
                answer.* = try given;
            };
        }
        for (&processes) |*process| try process.client.turn();
    }
    try std.testing.expectEqual(.taken, answers[0].?);
    try std.testing.expectEqual(hormiga.storage.Taken{ .nothing = 110 }, answers[1].?);
}

test "a look goes through more workflows than one listing gives, and each one gets its turn" {
    const count = 230;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    const storage = &case.process.storage;
    for (0..count) |index|
        _ = try contract.wait(storage.start(.{ .kind = kind, .id = id(@intCast(index)), .version = 1, .input = "{}", .now_ms = 10 }));
    // A lease ends before the next take, so each workflow is always due.
    var takes: [count]u32 = @splat(0);
    for (0..2 * count) |round| {
        try std.testing.expectEqual(.taken, try contract.take(1_000 * (round + 1), &record));
        for (0..count) |index| takes[index] += @intFromBool(std.meta.eql(record.id, id(@intCast(index))));
    }
    for (takes) |taken| try std.testing.expectEqual(2, taken);
    // The last lease of all is the last to end.
    try std.testing.expectEqual(hormiga.storage.Taken{ .nothing = 1_000 * (count + 1) + 100 }, try contract.take(1_000 * count, &record));
    const abandoned = (try contract.wait(storage.find_abandoned(1_000_000))).?;
    try std.testing.expectEqual(1_000 * (count + 1) + 100, abandoned.due_ms);
}

test "a mark without a workflow stays, and that of an ended workflow goes" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    const nil = "/00000000-0000-0000-0000-000000000000";
    const mark = unfinished ++ kind ++ nil;
    // A start of another process is between its two writes.
    try case.store.write(mark, "\n");
    try case.store.write(unfinished ++ "no workflow", "\n");
    try std.testing.expectEqual(hormiga.storage.Taken{ .nothing = null }, try contract.take(10, &record));
    try std.testing.expect(case.store.find(mark) != null);
    _ = try contract.start(kind, 1);
    try std.testing.expectEqual(.taken, try contract.take(10, &record));
    try std.testing.expectEqual(.held, try contract.end(record.lease()));
    try std.testing.expectEqual(null, case.store.find(mark));
    // The process ended before it deleted the mark.
    try case.store.write(mark, "\n");
    try std.testing.expectEqual(hormiga.storage.Taken{ .nothing = null }, try contract.take(10, &record));
    try std.testing.expectEqual(null, case.store.find(mark));
    try std.testing.expect(case.store.find(workflows ++ kind ++ nil ++ ".jsonl") != null);
}

test "an object that a person broke is reported, and does not hold up the others" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    const storage = &case.process.storage;
    for (1..4) |index| _ = try contract.wait(storage.start(.{ .kind = kind, .id = id(@intCast(index)), .version = 1, .input = "{}", .now_ms = 10 }));
    var buffer: [128]u8 = undefined;
    const key = try std.fmt.bufPrint(&buffer, workflows ++ kind ++ "/{s}.jsonl", .{id(2).write_text()});
    try case.store.write(key, "{\"fence\":1}\n");
    try std.testing.expectEqual(.taken, try contract.take(10, &record));
    try std.testing.expectError(error.Malformed, contract.take(10, &record));
    try std.testing.expectEqual(.taken, try contract.take(10, &record));
    try std.testing.expectEqual(id(3), record.id);
}

test "a store that refuses, and one that is down, are different errors" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    case.store.outage = .{ .status = 403, .body = "<Error><Code>AccessDenied</Code></Error>" };
    try std.testing.expectError(error.StoreRefused, contract.start(kind, 1));
    try std.testing.expectError(error.StoreRefused, contract.take(10, &record));
    // Without the bucket, a workflow is not absent.
    case.store.outage = .{ .status = 404, .body = "<Error><Code>NoSuchBucket</Code></Error>" };
    try std.testing.expectError(error.StoreRefused, contract.status(.nil));
    case.store.outage = .{ .status = 503 };
    try std.testing.expectError(error.StoreUnavailable, contract.start(kind, 1));
    case.store.outage = null;
    case.process.client.is_full = true;
    try std.testing.expectError(error.StoreUnavailable, contract.status(.nil));
    case.process.client.is_full = false;
    try std.testing.expectEqual(.started, try contract.start(kind, 1));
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

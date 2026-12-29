//! The storage in S3, against the MinIO server that test/s3.sh starts. It shows what a simulated store cannot: that a
//! real one takes the signatures, the conditions and the names. test/s3_test.zig has the faults and each crash.
const std = @import("std");
const hormiga = @import("hormiga");
const crash_test = @import("crash_test.zig");
const s3_program = @import("s3_program.zig");
const s3_shop = @import("s3_shop.zig");
const shop_module = @import("shop.zig");
const storage_contract = @import("storage_contract.zig");

const Contract = storage_contract.Contract(Storage);
const Storage = s3_program.Storage;
const gpa = std.testing.allocator;
const id = shop_module.id;
const kind = storage_contract.kind;
const program = &s3_program.program;

/// A store takes a time up to 900 s from its own, and `find_abandoned` gives one 900 s after the workflows that it asks
/// for. So the clock of a test starts in the past.
const clock_offset_ms = 600_000;

/// Each test has its own part of the bucket.
var prefixes: u32 = 0;
var record_steps: [hormiga.limits.steps_max]hormiga.storage.StepRecord = undefined;
var record: hormiga.storage.Record = storage_contract.empty_record(&record_steps);

fn next_prefix(buffer: *[32]u8) ![]const u8 {
    prefixes += 1;
    return std.fmt.bufPrint(buffer, "test {d}/", .{prefixes});
}

fn start_ms() u64 {
    return s3_program.now_ms() - clock_offset_ms;
}

fn settle() anyerror!void {
    return program.settle();
}

/// The storages of two processes. They share a client and a part of the bucket.
const TwoStorages = struct {
    prefix_buffer: [32]u8,
    prefix: []const u8,
    storages: [2]Storage,
    epoch_ms: u64,

    fn init(two: *TwoStorages) !void {
        try program.open();
        two.prefix = try next_prefix(&two.prefix_buffer);
        two.epoch_ms = start_ms();
        two.storages[0] = try two.open(s3_program.endpoint(), 1);
        errdefer two.storages[0].deinit(gpa);
        two.storages[1] = try two.open(s3_program.endpoint(), 2);
        for (&two.storages, &program.storages) |*storage, *held| held.* = storage;
    }

    fn open(two: *TwoStorages, endpoint: anytype, seed: u64) !Storage {
        return .init(gpa, .{ .client = &program.client, .endpoint = endpoint, .prefix = two.prefix, .seed = seed, .calls_max = 4 });
    }

    fn deinit(two: *TwoStorages) void {
        program.settle() catch @panic("a request does not end");
        program.storages = @splat(null);
        for (&two.storages) |*storage| storage.deinit(gpa);
    }

    fn contract(two: *TwoStorages) Contract {
        return .{ .storage = &two.storages[0], .settle = settle, .epoch_ms = two.epoch_ms };
    }

    fn start(two: *TwoStorages, any_kind: []const u8, workflow_id: hormiga.Uuid, input: []const u8) !hormiga.storage.Started {
        return two.contract().wait(two.storages[0].start(.{ .kind = any_kind, .id = workflow_id, .version = 1, .input = input, .now_ms = two.epoch_ms }));
    }
};

const ServerBacking = struct {
    pub const Inner = Storage;

    inner: Storage,
    prefix_buffer: [32]u8,
    prefix: []const u8,

    pub const now_ms = start_ms;

    pub fn init(backing: *ServerBacking) !void {
        try program.open();
        backing.prefix = try next_prefix(&backing.prefix_buffer);
        backing.inner = try .init(gpa, .{ .client = &program.client, .endpoint = s3_program.endpoint(), .prefix = backing.prefix, .seed = prefixes, .steps_max = crash_test.many_steps });
        program.storages[0] = &backing.inner;
    }

    pub fn deinit(backing: *ServerBacking) void {
        program.settle() catch @panic("a request does not end");
        program.storages[0] = null;
        backing.inner.deinit(gpa);
    }

    pub fn settle(_: *ServerBacking) !void {
        return program.settle();
    }

    pub fn find(backing: *ServerBacking, any_kind: []const u8, workflow_id: hormiga.Uuid) !shop_module.Saved {
        var buffer: [256]u8 = undefined;
        var text: [64 * 1024]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "{s}workflows/{s}/{s}.jsonl", .{ backing.prefix, any_kind, workflow_id.write_text() });
        return s3_shop.read(try program.read(key, &text) orelse return error.NoWorkflow);
    }
};

const Shop = shop_module.ShopOn(ServerBacking);

test "the storage in a real store holds the contract" {
    var two: TwoStorages = undefined;
    try two.init();
    defer two.deinit();
    try storage_contract.check_contract(Storage, two.contract());
}

test "a workflow with more steps than the default goes on in another process" {
    try crash_test.check_many_steps(Shop);
}

test "a storage call that fails at each point does no harm" {
    try crash_test.check_failures(Shop, shop_module.ShipOrder);
    try crash_test.check_failures(Shop, shop_module.ShipOrderInParallel);
}

test "a workflow ends with the same terminal error after a crash at each point" {
    try crash_test.check_crash_after_terminal_error(Shop, shop_module.ShipOrder);
    try crash_test.check_crash_after_terminal_error(Shop, shop_module.ShipOrderInParallel);
}

test "of two processes that start or claim one workflow at once, one does it" {
    var two: TwoStorages = undefined;
    try two.init();
    defer two.deinit();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    const first, const second = .{ &two.storages[0], &two.storages[1] };
    for (0..50) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const new: hormiga.storage.StartRequest = .{ .kind = kind, .id = id(@intCast(round)), .version = 1, .input = "{}", .now_ms = two.epoch_ms };
        var starts = [_]@TypeOf(first.start(new)){ first.start(new), second.start(new) };
        const started = try storage_contract.race(hormiga.storage.Started, &starts, settle);
        try std.testing.expect((started[0] == .started) != (started[1] == .started));

        const request: hormiga.storage.ClaimRequest = .{ .registered_workflows = &.{.{ .kind = kind, .version = 1 }}, .now_ms = two.epoch_ms, .lease_until_ms = two.epoch_ms + 100 };
        var claims = [_]@TypeOf(first.claim(request, &records[0])){ first.claim(request, &records[0]), second.claim(request, &records[1]) };
        const claimed = try storage_contract.race(hormiga.storage.Claimed, &claims, settle);
        try std.testing.expect((claimed[0] == .claimed) != (claimed[1] == .claimed));
        const winner: usize = if (claimed[0] == .claimed) 0 else 1;
        try std.testing.expectEqual(1, records[winner].fence);
        const ended = try two.contract().wait(two.storages[winner].end(records[winner].lease(), .{ .ending = .completed, .text = "null", .now_ms = two.epoch_ms }));
        try std.testing.expectEqual(.held, ended);
    }
}

test "a claim goes on after the first listing" {
    const count = 120;
    var two: TwoStorages = undefined;
    try two.init();
    defer two.deinit();
    for (0..count) |index| try std.testing.expectEqual(.started, try two.start(kind, id(@intCast(index)), "{}"));
    var is_claimed: [count]bool = @splat(false);
    for (0..count) |_| {
        try std.testing.expectEqual(.claimed, try two.contract().claim(0, &record));
        for (0..count) |index| {
            if (std.meta.eql(record.id, id(@intCast(index)))) is_claimed[index] = true;
        }
    }
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 100 }, try two.contract().claim(0, &record));
    for (is_claimed) |claimed| try std.testing.expect(claimed);
}

test "a kind may have odd characters, and a workflow may reach each limit" {
    // XML escapes some of them, and a URL others.
    const odd = "a.b c+d%20&é<\"~*'(=)?#";
    var two: TwoStorages = undefined;
    try two.init();
    defer two.deinit();
    const contract = two.contract();
    const storage = &two.storages[0];
    const long = try gpa.alloc(u8, hormiga.limits.json_bytes_max);
    defer gpa.free(long);
    // Each quote takes two bytes in the object.
    @memset(long, '"');
    try std.testing.expectEqual(.started, try two.start(odd, .nil, long));
    const request: hormiga.storage.ClaimRequest = .{ .registered_workflows = &.{.{ .kind = odd, .version = 1 }}, .now_ms = two.epoch_ms, .lease_until_ms = two.epoch_ms + 100 };
    try std.testing.expectEqual(.claimed, try contract.wait(storage.claim(request, &record)));
    for (0..hormiga.limits.steps_max) |index| {
        const step: hormiga.storage.Step = .{ .name = odd, .id = id(@intCast(index)), .ending = .completed, .text = long, .now_ms = two.epoch_ms };
        try std.testing.expectEqual(.saved, try contract.wait(storage.save_step(record.lease(), step)));
    }
    const later: hormiga.storage.ClaimRequest = .{ .registered_workflows = request.registered_workflows, .now_ms = request.lease_until_ms, .lease_until_ms = request.lease_until_ms + 100 };
    try std.testing.expectEqual(.claimed, try contract.wait(storage.claim(later, &record)));
    try std.testing.expectEqual(hormiga.limits.steps_max, record.step_count);
    try std.testing.expectEqualStrings(long, record.input.slice());
    for (record.steps[0..record.step_count]) |*step| {
        try std.testing.expectEqualStrings(odd, step.name.slice());
        try std.testing.expectEqualStrings(long, step.text.slice());
    }
}

test "a wrong secret is refused" {
    var two: TwoStorages = undefined;
    try two.init();
    defer two.deinit();
    var endpoint = s3_program.endpoint();
    endpoint.secret_access_key = "another secret";
    var refused = try two.open(endpoint, 3);
    defer refused.deinit(gpa);
    program.storages[1] = &refused;
    defer program.storages[1] = &two.storages[1];
    var contract = two.contract();
    contract.storage = &refused;
    try std.testing.expectError(error.StoreRefused, contract.start(kind, 1));
    try std.testing.expectError(error.StoreRefused, contract.status(.nil));
    try std.testing.expectError(error.StoreRefused, contract.claim(10, &record));
}

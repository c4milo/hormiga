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
var record: hormiga.storage.Record = undefined;

fn start_ms() u64 {
    return s3_program.now_ms() - clock_offset_ms;
}

fn settle() anyerror!void {
    return program.settle();
}

/// The storage of one process, or of two that share a client.
const Part = struct {
    prefix_buffer: [32]u8,
    prefix: []const u8,
    storages: [2]Storage,
    epoch_ms: u64,

    fn init(part: *Part) !void {
        try program.open();
        prefixes += 1;
        part.prefix = try std.fmt.bufPrint(&part.prefix_buffer, "test {d}/", .{prefixes});
        part.epoch_ms = start_ms();
        part.storages[0] = try part.open(s3_program.endpoint(), 1);
        errdefer part.storages[0].deinit(gpa);
        part.storages[1] = try part.open(s3_program.endpoint(), 2);
        for (&part.storages, &program.storages) |*storage, *held| held.* = storage;
    }

    fn open(part: *Part, endpoint: anytype, seed: u64) !Storage {
        return .init(gpa, .{ .client = &program.client, .endpoint = endpoint, .prefix = part.prefix, .seed = seed, .calls_max = 4 });
    }

    fn deinit(part: *Part) void {
        program.settle() catch @panic("a request does not end");
        program.storages = @splat(null);
        for (&part.storages) |*storage| storage.deinit(gpa);
    }

    fn contract(part: *Part) Contract {
        return .{ .storage = &part.storages[0], .settle = settle, .epoch_ms = part.epoch_ms };
    }

    fn start(part: *Part, any_kind: []const u8, workflow_id: hormiga.Uuid, input: []const u8) !hormiga.storage.Started {
        return part.contract().wait(part.storages[0].start(.{ .kind = any_kind, .id = workflow_id, .version = 1, .input = input, .now_ms = part.epoch_ms }));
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
        prefixes += 1;
        backing.prefix = try std.fmt.bufPrint(&backing.prefix_buffer, "shop {d}/", .{prefixes});
        backing.inner = try .init(gpa, .{ .client = &program.client, .endpoint = s3_program.endpoint(), .prefix = backing.prefix, .seed = prefixes });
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
    var part: Part = undefined;
    try part.init();
    defer part.deinit();
    try storage_contract.check_contract(Storage, part.contract());
}

test "a storage call that fails at each point does no harm" {
    try crash_test.check_failures(Shop);
}

test "a refusal takes the same way after a crash at each point" {
    try crash_test.check_crash_after_refusal(Shop);
}

/// Polls the call of each process in turn, so their requests are at the store together.
fn race(comptime Answer: type, calls: anytype) ![2]Answer {
    var answers: [2]?Answer = @splat(null);
    for (0..1_000) |_| {
        for (calls, &answers) |*call, *answer| {
            if (answer.* == null) if (call.wait_poll()) |given| {
                answer.* = try given;
            };
        }
        if (answers[0] != null and answers[1] != null) return .{ answers[0].?, answers[1].? };
        try program.settle();
    }
    return error.NeverEnds;
}

test "of two processes that start or take one workflow at once, one does it" {
    var part: Part = undefined;
    try part.init();
    defer part.deinit();
    const records = try gpa.create([2]hormiga.storage.Record);
    defer gpa.destroy(records);
    const first, const second = .{ &part.storages[0], &part.storages[1] };
    for (0..50) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const new: hormiga.storage.New = .{ .kind = kind, .id = id(@intCast(round)), .version = 1, .input = "{}", .now_ms = part.epoch_ms };
        var starts = [_]@TypeOf(first.start(new)){ first.start(new), second.start(new) };
        const started = try race(hormiga.storage.Started, &starts);
        try std.testing.expect((started[0] == .started) != (started[1] == .started));

        const look: hormiga.storage.Look = .{ .known = &.{.{ .kind = kind, .version = 1 }}, .now_ms = part.epoch_ms, .lease_until_ms = part.epoch_ms + 100 };
        var takes = [_]@TypeOf(first.take(look, &records[0])){ first.take(look, &records[0]), second.take(look, &records[1]) };
        const taken = try race(hormiga.storage.Taken, &takes);
        try std.testing.expect((taken[0] == .taken) != (taken[1] == .taken));
        const winner: usize = if (taken[0] == .taken) 0 else 1;
        try std.testing.expectEqual(1, records[winner].fence);
        const ended = try part.contract().wait(part.storages[winner].end(records[winner].lease(), .{ .ending = .done, .text = "null", .now_ms = part.epoch_ms }));
        try std.testing.expectEqual(.held, ended);
    }
}

test "a look goes on after the first listing" {
    const count = 120;
    var part: Part = undefined;
    try part.init();
    defer part.deinit();
    for (0..count) |index| try std.testing.expectEqual(.started, try part.start(kind, id(@intCast(index)), "{}"));
    var is_taken: [count]bool = @splat(false);
    for (0..count) |_| {
        try std.testing.expectEqual(.taken, try part.contract().take(0, &record));
        for (0..count) |index| {
            if (std.meta.eql(record.id, id(@intCast(index)))) is_taken[index] = true;
        }
    }
    try std.testing.expectEqual(hormiga.storage.Taken{ .nothing = 100 }, try part.contract().take(0, &record));
    for (is_taken) |taken| try std.testing.expect(taken);
}

test "a kind may have odd characters, and a workflow may reach each limit" {
    // XML escapes some of them, and a URL others.
    const odd = "a.b c+d%20&é<\"~*'(=)?#";
    var part: Part = undefined;
    try part.init();
    defer part.deinit();
    const contract = part.contract();
    const storage = &part.storages[0];
    const long = try gpa.alloc(u8, hormiga.limits.json_bytes_max);
    defer gpa.free(long);
    // Each quote takes two bytes in the object.
    @memset(long, '"');
    try std.testing.expectEqual(.started, try part.start(odd, .nil, long));
    const look: hormiga.storage.Look = .{ .known = &.{.{ .kind = odd, .version = 1 }}, .now_ms = part.epoch_ms, .lease_until_ms = part.epoch_ms + 100 };
    try std.testing.expectEqual(.taken, try contract.wait(storage.take(look, &record)));
    for (0..hormiga.limits.steps_max) |index| {
        const step: hormiga.storage.Step = .{ .name = odd, .id = id(@intCast(index)), .ending = .done, .text = long, .now_ms = part.epoch_ms };
        try std.testing.expectEqual(.saved, try contract.wait(storage.save_step(record.lease(), step)));
    }
    const later: hormiga.storage.Look = .{ .known = look.known, .now_ms = look.lease_until_ms, .lease_until_ms = look.lease_until_ms + 100 };
    try std.testing.expectEqual(.taken, try contract.wait(storage.take(later, &record)));
    try std.testing.expectEqual(hormiga.limits.steps_max, record.step_count);
    try std.testing.expectEqualStrings(long, record.input.slice());
    for (record.steps[0..record.step_count]) |*step| {
        try std.testing.expectEqualStrings(odd, step.name.slice());
        try std.testing.expectEqualStrings(long, step.text.slice());
    }
}

test "a wrong secret is refused" {
    var part: Part = undefined;
    try part.init();
    defer part.deinit();
    var endpoint = s3_program.endpoint();
    endpoint.secret_access_key = "another secret";
    var refused = try part.open(endpoint, 3);
    defer refused.deinit(gpa);
    program.storages[1] = &refused;
    defer program.storages[1] = &part.storages[1];
    var contract = part.contract();
    contract.storage = &refused;
    try std.testing.expectError(error.StoreRefused, contract.start(kind, 1));
    try std.testing.expectError(error.StoreRefused, contract.status(.nil));
    try std.testing.expectError(error.StoreRefused, contract.take(10, &record));
}

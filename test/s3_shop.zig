//! A shop whose workflows are in a simulated store.
const std = @import("std");
const colibri = @import("colibri");
const hormiga = @import("hormiga");
const hormiga_s3 = @import("hormiga_s3");
const stdx = @import("stdx");
const crash_test = @import("crash_test.zig");
const object_store = @import("object_store.zig");
const shop_module = @import("shop.zig");
const storage_contract = @import("storage_contract.zig");

const Client = object_store.Client;
const Saved = shop_module.Saved;
const Contract = storage_contract.Contract(Storage);
const gpa = std.testing.allocator;

pub const Storage = hormiga_s3.Storage(Client);
pub const Shop = shop_module.ShopOn(Backing);

pub const prefix = "test/";

/// The client and the storage of one process.
pub const Process = struct {
    client: Client,
    storage: Storage,

    pub fn init(process: *Process, store: *object_store.ObjectStore, seed: u64) !void {
        process.storage = try .init(gpa, .{ .client = &process.client, .endpoint = endpoint(), .prefix = prefix, .seed = seed, .calls_max = 4 });
        process.client.init(store, &process.storage);
    }

    pub fn deinit(process: *Process) void {
        process.client.deinit();
        process.storage.deinit(gpa);
    }
};

pub const Backing = struct {
    pub const Inner = Storage;

    store: object_store.ObjectStore,
    client: Client,
    inner: Storage,

    pub fn init(backing: *Backing) !void {
        backing.store = .{};
        // A process that ends in a test leaves its calls, so there is space for those of the next ones.
        backing.inner = try .init(gpa, .{ .client = &backing.client, .endpoint = endpoint(), .prefix = prefix, .seed = 1, .steps_max = crash_test.many_steps });
        backing.client.init(&backing.store, &backing.inner);
    }

    pub fn deinit(backing: *Backing) void {
        backing.client.deinit();
        backing.inner.deinit(gpa);
        backing.store.deinit();
    }

    pub fn settle(backing: *Backing) !void {
        return backing.client.turn();
    }

    pub fn find(backing: *Backing, kind: []const u8, id: hormiga.Uuid) !Saved {
        var buffer: [256]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, prefix ++ "workflows/{s}/{s}.jsonl", .{ kind, id.write_text() });
        return read(backing.store.find(key) orelse return error.NoWorkflow);
    }
};

const Head = struct { fence: u64, due_ms: u64, failed_attempts: u32, last_error: []const u8, ending: ?hormiga.storage.Ending, outcome: []const u8, input: []const u8 };

/// Reads the object with Zig's own JSON, so a fault of the storage's reader cannot hide here.
pub fn read(text: []const u8) !Saved {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var memory: [32 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const head = try std.json.parseFromSliceLeaky(Head, fixed.allocator(), lines.next().?, .{ .ignore_unknown_fields = true });
    var saved: Saved = .{
        .input = hormiga.storage.Json.from(head.input).?,
        .ending = head.ending,
        .outcome = hormiga.storage.Json.from(head.outcome).?,
        .fence = head.fence,
        .due_ms = head.due_ms,
        .failed_attempts = head.failed_attempts,
        .last_error = .cut(head.last_error),
        .step_count = 0,
        .has_failed_step = false,
    };
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        saved.step_count += 1;
        if (std.mem.find(u8, line, "\"ending\":\"failed\"") != null) saved.has_failed_step = true;
    }
    return saved;
}

pub fn endpoint() colibri.s3.Endpoint {
    return .{
        .host = "bucket.store.example",
        .region = "us-east-1",
        .access_key_id = "key",
        .secret_access_key = "secret",
        .crypto = crypto(),
    };
}

pub fn crypto() stdx.crypto.Context {
    return stdx.crypto.init(.target(), .init(&no_random, NoRandom.fill));
}

var no_random: NoRandom = .{};

/// A signature draws no random bytes.
const NoRandom = struct {
    fn fill(_: *NoRandom, _: []u8) void {
        @panic("a signature drew random bytes");
    }
};

/// One process and its store, for the tests that call the storage without an engine.
pub const Case = struct {
    store: object_store.ObjectStore,
    process: Process,

    pub fn init(case: *Case) !void {
        case.store = .{};
        try case.process.init(&case.store, 1);
        current = &case.process.client;
    }

    pub fn deinit(case: *Case) void {
        case.process.deinit();
        case.store.deinit();
    }

    pub fn contract(case: *Case) Contract {
        return .{ .storage = &case.process.storage, .settle = settle };
    }
};

/// The client that `settle` runs.
pub var current: *object_store.Client = undefined;

/// One more client, for a test with two processes.
pub var second: ?*object_store.Client = null;

pub fn settle() anyerror!void {
    try current.turn();
    if (second) |client| try client.turn();
}

//! The storage in PostgreSQL, against a real server that test/postgres.sh starts. It runs the same checks as the storage
//! in memory, and what only a server can show.
const std = @import("std");
const hormiga = @import("hormiga");
const hormiga_postgres = @import("hormiga_postgres");
const rotor = @import("rotor");
const settings = @import("settings");
const trompa = @import("trompa");
const trompa_rotor = @import("trompa_rotor");
const crash_test = @import("crash_test.zig");
const shop_module = @import("shop.zig");
const storage_contract = @import("storage_contract.zig");

const Saved = shop_module.Saved;

const DeleteAll = trompa.Statement("DELETE FROM durable_workflows", struct {}, struct {});
const FindSaved = trompa.Statement(
    \\SELECT input, ended IS NOT NULL AS is_ended, coalesce(result::text, refusal, '') AS outcome, refusal IS NOT NULL AS is_refused,
    \\  fence, due, attempts, last_error,
    \\  (SELECT count(*) FROM durable_steps WHERE kind = $1 AND workflow_id = $2) AS steps,
    \\  EXISTS (SELECT FROM durable_steps WHERE kind = $1 AND workflow_id = $2 AND refusal IS NOT NULL) AS has_refusal
    \\FROM durable_workflows WHERE kind = $1 AND id = $2
, struct { kind: []const u8, id: trompa.Uuid }, struct {
    input: trompa.Json,
    is_ended: bool,
    outcome: []const u8,
    is_refused: bool,
    fence: i64,
    due: trompa.Timestamp,
    attempts: i64,
    last_error: []const u8,
    steps: i64,
    has_refusal: bool,
});

const Client = trompa_rotor.Client(.{ .statements = &(hormiga_postgres.statements ++ [_]type{ DeleteAll, FindSaved }), .connections = 2, .requests = 16 });
const Queries = hormiga_postgres.Queries(Client);
const Storage = hormiga_postgres.Storage(Client, Queries);

const loop_options: rotor.Loop.Options = .{ .operations = 256 };
var loop_memory: [rotor.Loop.memory_bytes(&loop_options)]u8 align(rotor.memory_alignment) = undefined;
var loop: rotor.Loop = undefined;
var client: Client = undefined;
var is_open = false;

/// One client serves each test. The tables are new in each run, because the server is.
fn open() !void {
    if (is_open) return;
    try loop.init(&loop_memory, &loop_options);
    try client.init(.{ .io = std.testing.io, .loop = &loop, .config = .{
        .endpoints = &.{.{ .host = .{ .socket_directory = settings.socket_directory } }},
        .user = "postgres",
        .auth = .trust,
        .tls = .cleartext,
    } });
    is_open = true;
    const result = try hormiga_postgres.Migrations.run(&client, .migrate, .fromSeconds(60));
    if (result != .version) return error.MigrationFailed;
}

/// Runs the loop until no query runs. The next poll of each query then has its answer.
fn settle_client() anyerror!void {
    while (try client.wait()) |event| if (Queries.take(&event) == .other) return error.OtherEvent;
}

const PostgresBacking = struct {
    pub const Inner = Storage;

    inner: Storage,

    pub fn init(backing: *PostgresBacking) !void {
        try open();
        try delete_all();
        backing.inner = .{ .client = &client };
    }

    pub fn deinit(_: *PostgresBacking) void {}

    pub fn settle(_: *PostgresBacking) !void {
        return settle_client();
    }

    pub fn find(_: *PostgresBacking, kind: []const u8, id: hormiga.Uuid) !Saved {
        _ = try client.submit(FindSaved, .{ .kind = kind, .id = .{ .bytes = id.bytes } }, .{});
        var found: ?Saved = null;
        while (try client.wait()) |event| switch (event.kind) {
            .rows => |rows| while (try rows.next(FindSaved)) |row| {
                found = saved_from(&row);
            },
            .done => {},
            else => return error.QueryFailed,
        };
        return found.?;
    }

    fn saved_from(row: *const FindSaved.Row) Saved {
        return .{
            .input = hormiga.storage.Json.from(row.input.text).?,
            .ending = if (!row.is_ended) null else if (row.is_refused) .refused else .done,
            .outcome = hormiga.storage.Json.from(row.outcome).?,
            .fence = @intCast(row.fence),
            .due_ms = @intCast(@divFloor(row.due.unix_microseconds, std.time.us_per_ms)),
            .attempts = @intCast(row.attempts),
            .last_error = .cut(row.last_error),
            .step_count = @intCast(row.steps),
            .has_refusal = row.has_refusal,
        };
    }
};

fn delete_all() !void {
    return run(client.submit(DeleteAll, .{}, .{}));
}

/// Runs SQL that a test needs once.
fn execute(sql: []const u8) !void {
    return run(client.submit_script(sql, .{}));
}

fn run(submitted: anytype) !void {
    _ = try submitted;
    while (try client.wait()) |event| if (event.kind == .failed) return error.QueryFailed;
}

const Shop = shop_module.ShopOn(PostgresBacking);

test "the storage in PostgreSQL holds the contract" {
    try open();
    try delete_all();
    var storage: Storage = .{ .client = &client };
    try storage_contract.check_contract(Storage, .{ .storage = &storage, .settle = settle_client });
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

//! The storage in PostgreSQL, against a real server that test/postgres.sh starts. It runs the same checks as the storage
//! in memory. test/postgres_server_test.zig has what only a server can show.
const std = @import("std");
const hormiga = @import("hormiga");
const crash_test = @import("crash_test.zig");
const test_queries = @import("postgres_queries.zig");
const programs = @import("postgres_program.zig");
const shop_module = @import("shop.zig");
const storage_contract = @import("storage_contract.zig");

const Saved = shop_module.Saved;
const Storage = programs.Storage;
const program = &programs.first;

test {
    _ = @import("postgres_server_test.zig");
}

fn settle() anyerror!void {
    return program.settle();
}

const PostgresBacking = struct {
    pub const Inner = Storage;

    inner: Storage,

    pub fn init(backing: *PostgresBacking) !void {
        try program.open();
        backing.inner = .{ .client = &program.client };
    }

    pub fn deinit(_: *PostgresBacking) void {}

    pub fn settle(_: *PostgresBacking) !void {
        return program.settle();
    }

    pub fn find(_: *PostgresBacking, kind: []const u8, id: hormiga.Uuid) !Saved {
        return program.ask(test_queries.FindSaved, .{ .kind = kind, .id = .{ .bytes = id.bytes } }, saved_from);
    }

    fn saved_from(row: *const test_queries.FindSaved.Row) Saved {
        return .{
            .input = hormiga.storage.Json.from(row.input.text).?,
            .ending = if (!row.is_ended) null else if (row.is_failed) .failed else .completed,
            .outcome = hormiga.storage.Json.from(row.outcome).?,
            .fence = @intCast(row.fence),
            .due_ms = @intCast(@divFloor(row.due.unix_microseconds, std.time.us_per_ms)),
            .failed_attempts = @intCast(row.failed_attempts),
            .last_error = .cut(row.last_error),
            .step_count = @intCast(row.steps),
            .has_failed_step = row.has_failed_step,
        };
    }
};

const Shop = shop_module.ShopOn(PostgresBacking);

test "the storage in PostgreSQL holds the contract" {
    try program.open();
    var storage: Storage = .{ .client = &program.client };
    try storage_contract.check_contract(Storage, .{ .storage = &storage, .settle = settle });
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

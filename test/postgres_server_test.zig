//! What only a server can show: two processes in the same row at once, a connection that ends, tables that are not
//! there, and the plans of the queries. A trigger that sleeps holds a query up in the middle of its work.
const std = @import("std");
const hormiga = @import("hormiga");
const trompa = @import("trompa");
const test_queries = @import("postgres_queries.zig");
const programs = @import("postgres_program.zig");
const storage_contract = @import("storage_contract.zig");

const storage = hormiga.storage;
const Program = programs.Program;
const Storage = programs.Storage;
const first = &programs.first;
const second = &programs.second;
const gpa = std.testing.allocator;

const kind = "ship order";
const registered = [_]storage.RegisteredWorkflow{.{ .kind = kind, .version = 1 }};
/// The trigger holds up the write to this workflow alone.
const slow_id: hormiga.Uuid = .nil;
const other_id: hormiga.Uuid = .{ .bytes = @splat(7) };
/// More turns than a query takes that sleeps.
const turns_max = 20_000;

const drop_hook = "DROP FUNCTION IF EXISTS hormiga_test_hook CASCADE;";

/// Each write of this kind to the table then sleeps for a second, with its locks.
fn sleep_in(comptime write: []const u8, comptime table: []const u8, comptime id_column: []const u8) !void {
    try second.execute(drop_hook ++
        "CREATE FUNCTION hormiga_test_hook() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(1); RETURN NEW; END $$;" ++
        "CREATE TRIGGER hormiga_test_hook AFTER " ++ write ++ " ON " ++ table ++ " FOR EACH ROW " ++
        "WHEN (NEW." ++ id_column ++ " = '00000000-0000-0000-0000-000000000000') EXECUTE FUNCTION hormiga_test_hook();");
}

/// Two processes with no workflow, no trigger and storages of their own.
fn open_both() ![2]Storage {
    try first.open();
    try second.open();
    try second.execute(drop_hook);
    return .{ .{ .client = &first.client }, .{ .client = &second.client } };
}

/// The answer of a call that nothing holds up. It stays where it is until then.
fn finish(program: *Program, call: anytype) @typeInfo(@TypeOf(call)).pointer.child.WaitResult {
    for (0..turns_max) |_| {
        if (call.wait_poll()) |answer| return answer;
        program.turn() catch @panic("the loop failed");
    }
    @panic("the query never ends");
}

fn start(of: *Storage, id: hormiga.Uuid, now_ms: u64) !void {
    var call = of.start(.{ .kind = kind, .id = id, .version = 1, .input = "{}", .now_ms = now_ms });
    try std.testing.expectEqual(.started, try finish(first, &call));
}

fn request_at(now_ms: u64) storage.ClaimRequest {
    return .{ .registered_workflows = &registered, .now_ms = now_ms, .lease_until_ms = now_ms + 100 };
}

fn charged(now_ms: u64) storage.Step {
    return .{ .name = "charge", .id = null, .ending = .completed, .text = "1", .now_ms = now_ms };
}

fn is_asleep(row: *const test_queries.FindSleeper.Row) bool {
    return row.is_asleep;
}

/// Polls a call of `first` until it sleeps in the trigger. The call must not end before that.
fn hold_up(call: anytype) !void {
    for (0..turns_max) |_| {
        if (call.wait_poll() != null) return error.EndedTooSoon;
        try first.turn();
        if (try second.ask(test_queries.FindSleeper, .{}, is_asleep)) return;
    }
    return error.NeverHeldUp;
}

test "two processes that claim at once get two workflows" {
    var storages = try open_both();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    try start(&storages[0], slow_id, 10);
    try start(&storages[0], other_id, 20);
    try sleep_in("UPDATE", "hormiga_workflows", "id");

    var slow = storages[0].claim(request_at(30), &records[0]);
    try hold_up(&slow);
    var quick = storages[1].claim(request_at(30), &records[1]);
    try std.testing.expectEqual(.claimed, try finish(second, &quick));
    try std.testing.expectEqual(null, slow.wait_poll());
    try std.testing.expectEqual(.claimed, try finish(first, &slow));
    try std.testing.expectEqual(slow_id, records[0].id);
    try std.testing.expectEqual(other_id, records[1].id);
}

test "the workflow that is due first is claimed first" {
    var storages = try open_both();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    try start(&storages[0], other_id, 20);
    try start(&storages[0], slow_id, 10);
    var claim = storages[1].claim(request_at(30), &records[0]);
    try std.testing.expectEqual(.claimed, try finish(second, &claim));
    try std.testing.expectEqual(slow_id, records[0].id);
}

test "a save that waits for a new lease is refused" {
    var storages = try open_both();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    try start(&storages[0], slow_id, 10);
    var claim = storages[0].claim(request_at(10), &records[0]);
    try std.testing.expectEqual(.claimed, try finish(first, &claim));
    try sleep_in("UPDATE", "hormiga_workflows", "id");

    // The next process has the row, and its new fence is not committed yet.
    var next = storages[0].claim(request_at(200), &records[1]);
    try hold_up(&next);
    var late = storages[1].save_step(records[0].lease(), charged(200));
    try std.testing.expectEqual(.lost, try finish(second, &late));
    try std.testing.expectEqual(.claimed, try finish(first, &next));
    try std.testing.expectEqual(records[0].fence + 1, records[1].fence);
    try std.testing.expectEqual(0, records[1].step_count);
}

test "no process claims a workflow while a step of it is saved" {
    var storages = try open_both();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    try start(&storages[0], slow_id, 10);
    var claim = storages[0].claim(request_at(10), &records[0]);
    try std.testing.expectEqual(.claimed, try finish(first, &claim));
    try sleep_in("INSERT", "hormiga_steps", "workflow_id");

    // The lease has ended, but the save came first.
    var save = storages[0].save_step(records[0].lease(), charged(200));
    try hold_up(&save);
    var early = storages[1].claim(request_at(200), &records[1]);
    try std.testing.expectEqual(storage.Claimed{ .none_due = null }, try finish(second, &early));
    try std.testing.expectEqual(.saved, try finish(first, &save));
    var next = storages[1].claim(request_at(200), &records[1]);
    try std.testing.expectEqual(.claimed, try finish(second, &next));
    try std.testing.expectEqual(1, records[1].step_count);
}

test "a connection that ends in a save saves nothing, and the next save works" {
    var storages = try open_both();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    try start(&storages[0], slow_id, 10);
    var claim = storages[0].claim(request_at(10), &records[0]);
    try std.testing.expectEqual(.claimed, try finish(first, &claim));
    try sleep_in("INSERT", "hormiga_steps", "workflow_id");

    var save = storages[0].save_step(records[0].lease(), charged(20));
    try hold_up(&save);
    try second.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE wait_event = 'PgSleep'");
    try std.testing.expectError(error.DatabaseUnavailable, finish(first, &save));

    try second.execute(drop_hook);
    var again = storages[0].save_step(records[0].lease(), charged(20));
    try std.testing.expectEqual(.saved, try finish(first, &again));
}

test "a warning of a trigger does not make a save fail" {
    var storages = try open_both();
    try second.execute(drop_hook ++
        "CREATE FUNCTION hormiga_test_hook() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE WARNING 'seen'; RETURN NEW; END $$;" ++
        "CREATE TRIGGER hormiga_test_hook AFTER INSERT ON hormiga_workflows FOR EACH ROW EXECUTE FUNCTION hormiga_test_hook();");
    try start(&storages[0], slow_id, 10);
}

test "a query that takes too long gives an error in time" {
    var storages = try open_both();
    try start(&storages[0], slow_id, 10);
    try sleep_in("UPDATE", "hormiga_workflows", "id");
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    storages[0].timeout = .fromMilliseconds(100);
    var claim = storages[0].claim(request_at(10), &records[0]);
    try std.testing.expectError(error.DatabaseUnavailable, finish(first, &claim));
}

test "tables that are not there are an error, and not a crash" {
    var storages = try open_both();
    try second.execute("ALTER TABLE hormiga_workflows RENAME TO hidden_workflows");
    var refused = storages[0].start(.{ .kind = kind, .id = slow_id, .version = 1, .input = "{}", .now_ms = 10 });
    const answer = finish(first, &refused);
    try second.execute("ALTER TABLE hidden_workflows RENAME TO hormiga_workflows");
    try std.testing.expectError(error.DatabaseRefused, answer);
    try start(&storages[0], slow_id, 10);
}

test "a call that the program stops still gives its result" {
    var storages = try open_both();
    var is_new = storages[0].start(.{ .kind = kind, .id = slow_id, .version = 1, .input = "{}", .now_ms = 10 });
    is_new.wait_stop();
    try std.testing.expectError(error.Stopped, finish(first, &is_new));

    try sleep_in("INSERT", "hormiga_workflows", "id");
    var is_running = storages[0].start(.{ .kind = kind, .id = slow_id, .version = 1, .input = "{}", .now_ms = 10 });
    try hold_up(&is_running);
    is_running.wait_stop();
    try std.testing.expectError(error.Stopped, finish(first, &is_running));
}

test "the largest workflow comes back whole" {
    var storages = try open_both();
    const both: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(both);
    const records = &both.records;
    const text = "\"" ++ "a" ** (hormiga.limits.json_bytes_max - 2) ++ "\"";
    var is_new = storages[0].start(.{ .kind = kind, .id = slow_id, .version = 1, .input = text, .now_ms = 10 });
    try std.testing.expectEqual(.started, try finish(first, &is_new));
    var claim = storages[0].claim(request_at(10), &records[0]);
    try std.testing.expectEqual(.claimed, try finish(first, &claim));
    const name = "n" ** hormiga.limits.step_name_bytes_max;
    for (0..hormiga.limits.steps_max) |index| {
        const id: hormiga.Uuid = .{ .bytes = @splat(@intCast(index)) };
        var save = storages[0].save_step(records[0].lease(), .{ .name = name, .id = id, .ending = .completed, .text = text, .now_ms = 20 });
        try std.testing.expectEqual(.saved, try finish(first, &save));
    }
    var next = storages[1].claim(request_at(200), &records[1]);
    try std.testing.expectEqual(.claimed, try finish(second, &next));
    try std.testing.expectEqualStrings(text, records[1].input.slice());
    try std.testing.expectEqual(hormiga.limits.steps_max, records[1].step_count);
    for (records[1].steps) |*step| {
        try std.testing.expectEqualStrings(name, step.name.slice());
        try std.testing.expectEqualStrings(text, step.text.slice());
    }
}

/// The index has the workflows that have not ended, and nothing else.
fn uses_index(row: anytype) bool {
    return std.mem.find(u8, row.plan.text, "\"Index Name\": \"hormiga_workflows_due\"") != null;
}

test "a claim does not read the workflows that have ended" {
    _ = try open_both();
    try first.execute(
        \\INSERT INTO hormiga_workflows (kind, id, version, input, started, due, last_step, ended, result)
        \\SELECT 'ship order', gen_random_uuid(), 1, '{}', to_timestamp(n), to_timestamp(n), to_timestamp(n), to_timestamp(n), '{}'
        \\FROM generate_series(1, 20000) AS n;
        \\INSERT INTO hormiga_workflows (kind, id, version, input, started, due, last_step)
        \\SELECT 'ship order', gen_random_uuid(), 1, '{}', to_timestamp(n), to_timestamp(n), to_timestamp(n)
        \\FROM generate_series(1, 100) AS n;
        \\ANALYZE hormiga_workflows;
    );
    const kinds = [_][]const u8{kind};
    const versions = [_]i64{1};
    const now: trompa.Timestamp = .{ .unix_microseconds = 50 * std.time.us_per_s };
    try std.testing.expect(try first.ask(test_queries.ExplainClaim, .{ .kinds = &kinds, .versions = &versions, .now = now, .lease_until = now }, uses_index));
    try std.testing.expect(try first.ask(test_queries.ExplainNextDue, .{ .kinds = &kinds, .versions = &versions, .now = now }, uses_index));
    try std.testing.expect(try first.ask(test_queries.ExplainAbandoned, .{ .due_before = now }, uses_index));
    try first.open();
}

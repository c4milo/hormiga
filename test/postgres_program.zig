//! A program with a loop and a client of its own, against the server that test/postgres.sh starts.
const std = @import("std");
const hormiga_postgres = @import("hormiga_postgres");
const rotor = @import("rotor");
const settings = @import("settings");
const trompa = @import("trompa");
const trompa_rotor = @import("trompa_rotor");
const test_queries = @import("postgres_queries.zig");

pub const Client = trompa_rotor.Client(.{ .statements = &(hormiga_postgres.statements ++ test_queries.all), .connections = 2, .requests = 16 });
pub const Queries = hormiga_postgres.Queries(Client);
pub const Storage = hormiga_postgres.Storage(Client, Queries);

const loop_options: rotor.Loop.Options = .{ .operations = 256 };
/// How long one turn of a program waits for its server.
const turn_ns = std.time.ns_per_ms;

/// Each test uses the first one. A test with two processes uses both.
/// The alignment is stated, because Zig 0.16 does not always give the one of the type to a variable on x86-64.
pub var first: Program align(@alignOf(Program)) = .{};
/// The second one reads its rows without an index, so a test of an order does not pass by chance.
pub var second: Program align(@alignOf(Program)) = .{ .settings = &.{ .{ .name = "enable_indexscan", .value = "off" }, .{ .name = "enable_bitmapscan", .value = "off" } } };

pub const Program = struct {
    loop_memory: [rotor.Loop.memory_bytes(&loop_options)]u8 align(rotor.memory_alignment) = undefined,
    loop: rotor.Loop = undefined,
    client: Client = undefined,
    settings: []const trompa.SessionSetting = &.{},
    is_open: bool = false,

    /// Opens the client once, and makes the tables if they are not there. Then it deletes each workflow.
    pub fn open(program: *Program) !void {
        if (!program.is_open) {
            try program.loop.init(&program.loop_memory, &loop_options);
            try program.client.init(.{ .io = std.testing.io, .loop = &program.loop, .config = .{
                .endpoints = &.{.{ .host = .{ .socket_directory = settings.socket_directory } }},
                .user = "postgres",
                .auth = .trust,
                .tls = .cleartext,
                .settings = program.settings,
            } });
            program.is_open = true;
            const result = try hormiga_postgres.Migrations.run(&program.client, .migrate, .fromSeconds(60));
            if (result != .version) return error.MigrationFailed;
        }
        return program.execute("DELETE FROM hormiga_workflows");
    }

    /// Runs the loop until no query runs. The next poll of each query then has its answer.
    pub fn settle(program: *Program) !void {
        while (try program.client.wait()) |event| if (Queries.take(&event) == .other) return error.OtherEvent;
    }

    /// Runs the loop once, for a query that another program holds up.
    pub fn turn(program: *Program) !void {
        var events: [16]rotor.Event = undefined;
        program.loop.wait_until(program.client.drive());
        const count = try program.loop.tick(&events, turn_ns);
        for (events[0..count]) |event| if (!program.client.apply(event)) return error.OtherEvent;
        while (program.client.take()) |event| if (Queries.take(&event) == .other) return error.OtherEvent;
    }

    /// Runs SQL that gives no rows, while the program has no other query.
    pub fn execute(program: *Program, sql: []const u8) !void {
        _ = try program.client.submit_script(sql, .{});
        while (try program.client.wait()) |event| if (event.kind == .failed) return error.QueryFailed;
    }

    /// The one row of a statement, as `record_of` keeps it. The slices of the row are valid in `record_of` alone.
    pub fn ask(program: *Program, comptime S: type, parameters: S.Parameters, comptime record_of: anytype) !@typeInfo(@TypeOf(record_of)).@"fn".return_type.? {
        _ = try program.client.submit(S, parameters, .{});
        var found: ?@typeInfo(@TypeOf(record_of)).@"fn".return_type.? = null;
        while (try program.client.wait()) |event| switch (event.kind) {
            .rows => |rows| while (try rows.next(S)) |row| {
                found = record_of(&row);
            },
            .done => {},
            else => return error.QueryFailed,
        };
        return found orelse error.NoRow;
    }
};

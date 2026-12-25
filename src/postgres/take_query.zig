//! The take of a workflow, which is two queries.
const std = @import("std");
const hormiga = @import("hormiga");
const trompa_rotor = @import("trompa_rotor");
const limits = @import("limits.zig");
const rows = @import("rows.zig");
const statements = @import("statements.zig");

const storage = hormiga.storage;

/// The fence of the first process that takes a workflow.
const fence_first = 1;

/// The workflow, and then its steps. When nothing is due, the time at which something is.
pub fn Take(comptime Client: type, comptime ClientQueries: type) type {
    return struct {
        const Self = @This();

        client: *Client,
        request: trompa_rotor.RequestOptions,
        look: storage.Look,
        record: *storage.Record,
        kinds: [limits.known_max][]const u8 = undefined,
        versions: [limits.known_max]i64 = undefined,
        query: union(enum) { new, workflow: Workflow, steps: Steps, next_due: NextDue } = .new,

        const Workflow = ClientQueries.One(statements.TakeWorkflow, rows.Head, head);
        const Steps = ClientQueries.Many(statements.ListSteps, storage.StepRecord, step_record);
        const NextDue = ClientQueries.One(statements.FindNextDue, u64, due_ms);

        pub const Error = ClientQueries.Error;
        pub const WaitResult = Error!storage.Taken;

        pub fn wait_poll(self: *Self) ?WaitResult {
            return poll(self);
        }

        pub fn wait_stop(self: *Self) void {
            if (self.query == .new) ask_workflow(self);
            switch (self.query) {
                .new => unreachable,
                inline else => |*query| query.wait_stop(),
            }
        }

        fn head(row: *const statements.TakeWorkflow.Row) Error!rows.Head {
            return rows.Head.from(row);
        }

        fn step_record(row: *const statements.ListSteps.Row) Error!storage.StepRecord {
            return rows.step(row);
        }

        fn due_ms(row: *const statements.FindNextDue.Row) Error!u64 {
            return rows.to_ms(row.due);
        }
    };
}

fn poll(take: anytype) ?@TypeOf(take.*).WaitResult {
    if (take.query == .new) ask_workflow(take);
    if (take.query == .workflow) {
        const found = take.query.workflow.wait_poll() orelse return null;
        if (go_on(take, found catch |err| return err)) |taken| return taken;
    }
    if (take.query == .next_due) {
        const due = take.query.next_due.wait_poll() orelse return null;
        return .{ .nothing = due catch |err| return err };
    }
    const page = (take.query.steps.wait_poll() orelse return null) catch |err| return err;
    if (page.is_more) return error.Malformed;
    take.record.step_count = @intCast(page.count);
    return .taken;
}

/// The arrays lie in the take, which does not move after its first poll.
fn ask_workflow(take: anytype) void {
    const known = take.look.known;
    std.debug.assert(known.len <= limits.known_max);
    for (known, take.kinds[0..known.len], take.versions[0..known.len]) |name, *kind, *version| {
        kind.* = name.kind;
        version.* = name.version;
    }
    take.query = .{ .workflow = .init(take.client, .{
        .kinds = take.kinds[0..known.len],
        .versions = take.versions[0..known.len],
        .now = rows.timestamp(take.look.now_ms),
        .lease_until = rows.timestamp(take.look.lease_until_ms),
    }, take.request) };
}

/// Asks the second query, or gives the answer when none is needed.
fn go_on(take: anytype, found: ?rows.Head) ?storage.Taken {
    const workflow = found orelse {
        ask_next_due(take);
        return null;
    };
    workflow.write(take.record);
    if (workflow.fence != fence_first) {
        ask_steps(take);
        return null;
    }
    // No process had the workflow before, so no step is saved and none is on its way.
    take.record.step_count = 0;
    return .taken;
}

fn ask_steps(take: anytype) void {
    take.query = .{ .steps = .init(take.client, .{
        .kind = take.record.kind.slice(),
        .workflow_id = rows.uuid_of(take.record.id),
        .rows_max = hormiga.limits.steps_max + 1,
    }, take.request, &take.record.steps) };
}

fn ask_next_due(take: anytype) void {
    const count = take.look.known.len;
    take.query = .{ .next_due = .init(take.client, .{
        .kinds = take.kinds[0..count],
        .versions = take.versions[0..count],
        .now = rows.timestamp(take.look.now_ms),
    }, take.request) };
}

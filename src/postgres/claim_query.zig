//! The claim of a workflow, which is two queries.
const std = @import("std");
const hormiga = @import("hormiga");
const trompa_rotor = @import("trompa_rotor");
const limits = @import("limits.zig");
const rows = @import("rows.zig");
const statements = @import("statements.zig");

const storage = hormiga.storage;

/// The fence of the first process that claims a workflow.
const fence_first = 1;

/// The workflow, and then its steps. When nothing is due, the time at which something is.
pub fn Claim(comptime Client: type, comptime ClientQueries: type) type {
    return struct {
        const Self = @This();

        client: *Client,
        options: trompa_rotor.RequestOptions,
        request: storage.ClaimRequest,
        record: *storage.Record,
        kinds: [limits.registered_workflows_max][]const u8 = undefined,
        versions: [limits.registered_workflows_max]i64 = undefined,
        query: union(enum) { new, workflow: Workflow, steps: Steps, next_due: NextDue } = .new,

        const Workflow = ClientQueries.One(statements.ClaimWorkflow, rows.Head, head);
        const Steps = ClientQueries.Many(statements.ListSteps, storage.StepRecord, step_record);
        const NextDue = ClientQueries.One(statements.FindNextDue, u64, due_ms);

        pub const Error = ClientQueries.Error;
        pub const WaitResult = Error!storage.Claimed;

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

        fn head(row: *const statements.ClaimWorkflow.Row) Error!rows.Head {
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

fn poll(claim: anytype) ?@TypeOf(claim.*).WaitResult {
    if (claim.query == .new) ask_workflow(claim);
    if (claim.query == .workflow) {
        const found = claim.query.workflow.wait_poll() orelse return null;
        if (go_on(claim, found catch |err| return err)) |claimed| return claimed;
    }
    if (claim.query == .next_due) {
        const due = claim.query.next_due.wait_poll() orelse return null;
        return .{ .none_due = due catch |err| return err };
    }
    const page = (claim.query.steps.wait_poll() orelse return null) catch |err| return err;
    if (page.is_more) return error.TooManySteps;
    claim.record.step_count = @intCast(page.count);
    return .claimed;
}

/// The arrays lie in the claim, which does not move after its first poll.
fn ask_workflow(claim: anytype) void {
    const registered = claim.request.registered_workflows;
    std.debug.assert(registered.len <= limits.registered_workflows_max);
    for (registered, claim.kinds[0..registered.len], claim.versions[0..registered.len]) |name, *kind, *version| {
        kind.* = name.kind;
        version.* = name.version;
    }
    claim.query = .{ .workflow = .init(claim.client, .{
        .kinds = claim.kinds[0..registered.len],
        .versions = claim.versions[0..registered.len],
        .now = rows.timestamp(claim.request.now_ms),
        .lease_until = rows.timestamp(claim.request.lease_until_ms),
    }, claim.options) };
}

/// Asks the second query, or gives the answer when none is needed.
fn go_on(claim: anytype, found: ?rows.Head) ?storage.Claimed {
    const workflow = found orelse {
        ask_next_due(claim);
        return null;
    };
    workflow.write(claim.record);
    if (workflow.fence != fence_first) {
        ask_steps(claim);
        return null;
    }
    // No process had the workflow before, so no step is saved and none is on its way.
    claim.record.step_count = 0;
    return .claimed;
}

fn ask_steps(claim: anytype) void {
    claim.query = .{ .steps = .init(claim.client, .{
        .kind = claim.record.kind.slice(),
        .workflow_id = rows.uuid_of(claim.record.id),
        .rows_max = @intCast(claim.record.steps.len + 1),
    }, claim.options, claim.record.steps) };
}

fn ask_next_due(claim: anytype) void {
    const count = claim.request.registered_workflows.len;
    claim.query = .{ .next_due = .init(claim.client, .{
        .kinds = claim.kinds[0..count],
        .versions = claim.versions[0..count],
        .now = rows.timestamp(claim.request.now_ms),
    }, claim.options) };
}

//! The calls of a storage, as queries of trompa.
const std = @import("std");
const hormiga = @import("hormiga");
const trompa_rotor = @import("trompa_rotor");
const limits = @import("limits.zig");
const rows = @import("rows.zig");
const statements = @import("statements.zig");
const claim_query = @import("claim_query.zig");

const storage = hormiga.storage;

/// A storage in PostgreSQL. `Client` is a client of trompa whose `statements` hold those of `statements.all`,
/// and `ClientQueries` are its polled queries. A program that polls queries of its own gives those, so that one `take`
/// serves both. Their `Error` must also hold `Malformed` and `TooManySteps`.
pub fn Storage(comptime Client: type, comptime ClientQueries: type) type {
    return struct {
        const Self = @This();

        client: *Client,
        /// The most time for one query.
        timeout: std.Io.Duration = .fromMilliseconds(limits.query_ms),
        /// What `ClientQueries.take` gives when a query of the storage has ended.
        wake_token: u64 = 0,

        pub const Error = ClientQueries.Error;
        /// The most workflows of one engine.
        pub const registered_workflows_max = limits.registered_workflows_max;

        const Claim = claim_query.Claim(Client, ClientQueries);
        const Start = OrElse(One(statements.StartWorkflow, storage.Started, started), .exists);
        const Retry = OrElse(One(statements.RetryWorkflow, storage.LeaseStatus, held), .lost);
        const RenewLease = OrElse(One(statements.RenewLease, storage.LeaseStatus, held), .lost);
        const End = OrElse(One(statements.EndWorkflow, storage.LeaseStatus, held), .lost);
        const SaveStep = OrElse(One(statements.SaveStep, storage.Saved, saved), .lost);
        const FindStatus = OrElse(One(statements.FindStatus, storage.Status, status_of), .not_found);
        const FindAbandoned = One(statements.FindAbandonedWorkflow, storage.Abandoned, abandoned);

        pub fn start(self: *Self, new: storage.StartRequest) Start {
            return .{ .query = .init(self.client, .{
                .kind = new.kind,
                .id = rows.uuid_of(new.id),
                .version = new.version,
                .input = .{ .text = new.input },
                .now = rows.timestamp(new.now_ms),
            }, self.request()) };
        }

        pub fn claim(self: *Self, claim_request: storage.ClaimRequest, record: *storage.Record) Claim {
            return .{ .client = self.client, .options = self.request(), .request = claim_request, .record = record };
        }

        pub fn save_step(self: *Self, lease: storage.Lease, step: storage.Step) SaveStep {
            const outcome: rows.Outcome = .of(step.ending, step.text);
            return .{ .query = .init(self.client, .{
                .kind = lease.kind,
                .workflow_id = rows.uuid_of(lease.id),
                .fence = rows.fence_of(lease.fence),
                .name = step.name,
                .step_id = if (step.id) |id| rows.uuid_of(id) else null,
                .now = rows.timestamp(step.now_ms),
                .result = outcome.result,
                .error_name = outcome.error_name,
            }, self.request()) };
        }

        pub fn retry(self: *Self, lease: storage.Lease, next_try: storage.Retry) Retry {
            return .{ .query = .init(self.client, .{
                .kind = lease.kind,
                .id = rows.uuid_of(lease.id),
                .fence = rows.fence_of(lease.fence),
                .due = rows.timestamp(next_try.due_ms),
                .retries = next_try.retries,
                .failed_attempts = next_try.failed_attempts,
                .last_error = next_try.last_error,
            }, self.request()) };
        }

        pub fn renew_lease(self: *Self, lease: storage.Lease, until_ms: u64) RenewLease {
            return .{ .query = .init(self.client, .{
                .kind = lease.kind,
                .id = rows.uuid_of(lease.id),
                .fence = rows.fence_of(lease.fence),
                .due = rows.timestamp(until_ms),
            }, self.request()) };
        }

        pub fn end(self: *Self, lease: storage.Lease, ended: storage.End) End {
            const outcome: rows.Outcome = .of(ended.ending, ended.text);
            return .{ .query = .init(self.client, .{
                .kind = lease.kind,
                .id = rows.uuid_of(lease.id),
                .fence = rows.fence_of(lease.fence),
                .now = rows.timestamp(ended.now_ms),
                .result = outcome.result,
                .error_name = outcome.error_name,
            }, self.request()) };
        }

        pub fn find_abandoned(self: *Self, due_before_ms: u64) FindAbandoned {
            return .init(self.client, .{ .due_before = rows.timestamp(due_before_ms) }, self.request());
        }

        pub fn find_status(self: *Self, wanted: storage.StatusRequest) FindStatus {
            return .{ .query = .init(self.client, .{ .kind = wanted.kind, .id = rows.uuid_of(wanted.id) }, self.request()) };
        }

        fn request(self: *const Self) trompa_rotor.RequestOptions {
            return .{ .token = self.wake_token, .timeout = self.timeout };
        }

        fn One(comptime S: type, comptime Record: type, comptime record_of: fn (*const S.Row) Error!Record) type {
            return ClientQueries.One(S, Record, record_of);
        }

        fn started(_: *const statements.Touched) Error!storage.Started {
            return .started;
        }

        fn held(_: *const statements.Touched) Error!storage.LeaseStatus {
            return .held;
        }

        fn saved(row: *const statements.SaveStep.Row) Error!storage.Saved {
            return if (row.is_saved) .saved else .exists;
        }

        fn abandoned(row: *const statements.FindAbandonedWorkflow.Row) Error!storage.Abandoned {
            return rows.abandoned(row);
        }

        fn status_of(row: *const statements.FindStatus.Row) Error!storage.Status {
            return rows.status(row);
        }
    };
}

/// A query whose lack of a row is an answer too.
fn OrElse(comptime Query: type, comptime default: anytype) type {
    const Found = @typeInfo(Query.WaitResult).error_union;
    const Answer = @typeInfo(Found.payload).optional.child;
    return struct {
        query: Query,

        pub const WaitResult = Found.error_set!Answer;

        pub fn wait_poll(self: *@This()) ?WaitResult {
            const found = self.query.wait_poll() orelse return null;
            return (found catch |err| return err) orelse default;
        }

        pub fn wait_stop(self: *@This()) void {
            self.query.wait_stop();
        }
    };
}

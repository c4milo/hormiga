//! What each call of the storage has in common: it takes one of the exchanges, and goes from request to request until it
//! has a result.
const std = @import("std");
const hormiga = @import("hormiga");
const limits = @import("limits.zig");
const exchange_module = @import("exchange.zig");
const Round = @import("look.zig").Round;

const Error = exchange_module.Error;
const Exchange = exchange_module.Exchange;

/// What the calls of one storage share.
pub const Shared = struct {
    store: exchange_module.Store,
    exchanges: []Exchange,
    seed: u64,
    writes: u64 = 0,
    round: Round = .{},

    /// Null while each exchange has a call. No call waits for a second exchange while it holds one, so each comes free.
    fn acquire(shared: *Shared) ?*Exchange {
        for (shared.exchanges) |*exchange| {
            if (exchange.is_taken) continue;
            exchange.is_taken = true;
            exchange.store = &shared.store;
            return exchange;
        }
        return null;
    }

    /// An ID that no other write has, when each process has a seed of its own. If two writes had the same one, two
    /// processes could each believe that they took a workflow.
    pub fn next_write_id(shared: *Shared) hormiga.Uuid {
        shared.writes += 1;
        var id: hormiga.Uuid = undefined;
        std.mem.writeInt(u64, id.bytes[0..8], shared.seed, .big);
        std.mem.writeInt(u64, id.bytes[8..16], shared.writes, .big);
        return id;
    }
};

/// A workflow that is now due can lie behind the round.
fn update_round(shared: *Shared, work: anytype, answer: anytype) void {
    if (!@hasDecl(@TypeOf(work.*), "makes_due")) return;
    if (work.makes_due(answer)) shared.round.restart();
}

/// A thing to wait for. `Work` has an `Answer`, a `begin` that sends the first request, and a `go_on` that takes each
/// answer of the store. `go_on` gives null when it sent another request. `makes_due` says that a workflow can now be due
/// behind the round of the looks.
pub fn Call(comptime Work: type) type {
    return struct {
        const Self = @This();

        shared: *Shared,
        work: Work,
        exchange: ?*Exchange = null,

        pub const WaitResult = Error!Work.Answer;

        pub fn wait_poll(call: *Self) ?WaitResult {
            const exchange = call.exchange orelse first: {
                const free = call.shared.acquire() orelse return null;
                call.exchange = free;
                call.work.begin(free);
                break :first free;
            };
            for (0..limits.requests_per_poll_max) |_| {
                const answer = exchange.poll() orelse return null;
                const result = call.work.go_on(exchange, answer) catch |err| return call.end(err);
                const found = result orelse continue;
                update_round(call.shared, &call.work, found);
                return call.end(found);
            }
            return null;
        }

        fn end(call: *Self, result: WaitResult) WaitResult {
            call.exchange.?.is_taken = false;
            call.exchange = null;
            return result;
        }

        /// Only `FindAbandoned` ends early, because it can read each unfinished workflow. The other calls have a limited
        /// number of requests, and the timeouts of the client bound the time of each one.
        pub fn wait_stop(call: *Self) void {
            if (@hasField(Work, "is_stopping")) call.work.is_stopping = true;
        }
    };
}

//! Finds the workflows that are due, and gives each execution its turn.
const std = @import("std");
const limits = @import("limits.zig");
const storage = @import("storage.zig");
const execution_module = @import("execution.zig");
const storage_port = @import("storage_port.zig");
const Job = @import("workflow.zig").Job;

const Execution = execution_module.Execution;

pub const Scheduler = struct {
    shared: execution_module.Shared,
    executions: []Execution,
    /// The kinds and the versions that this process can run, and at the same index the functions of each.
    registered_workflows: []const storage.RegisteredWorkflow,
    jobs: []const *const Job.Calls,

    claim: storage_port.Port(storage_port.ClaimArguments, storage.Claimed),
    /// The free execution that `claim` fills.
    filled: usize = 0,
    lease_until_ms: u64 = 0,
    storage_poll_at_ms: u64 = 0,
    /// No start, wake or new due time asked for a poll of the storage since the last claim began.
    resume_scan: bool = false,
    /// How often an idle engine polls the storage.
    storage_poll_interval_ms: u64,

    find_abandoned: storage_port.Port(storage_port.FindAbandoned, ?storage.Abandoned),
    abandoned_poll_at_ms: ?u64 = null,

    /// Gives each execution its turn, and returns the time at which the engine needs its next poll.
    pub fn poll(scheduler: *Scheduler, now_ms: u64) u64 {
        scheduler.poll_claim(now_ms);
        var next_ms = now_ms + scheduler.storage_poll_interval_ms;
        for (scheduler.executions) |*execution| {
            const goes_on = execution.poll(now_ms);
            next_ms = @min(next_ms, if (goes_on) now_ms else execution.next_ms());
            const due_ms = execution.due_ms orelse continue;
            if (execution.state != .free) continue;
            scheduler.request_storage_poll(due_ms);
            execution.due_ms = null;
        }
        scheduler.poll_abandoned(now_ms);
        const can_claim = !scheduler.shared.stopping and !scheduler.claim.is_busy and scheduler.free_execution() != null;
        if (can_claim) next_ms = @min(next_ms, scheduler.storage_poll_at_ms);
        if (!scheduler.shared.stopping and !scheduler.find_abandoned.is_busy) next_ms = @min(next_ms, scheduler.abandoned_poll_at_ms.?);
        return @max(next_ms, now_ms);
    }

    /// Polls the storage at this time or before. A workflow is due then that the last claim did not see.
    pub fn request_storage_poll(scheduler: *Scheduler, at_ms: u64) void {
        scheduler.poll_storage_no_later_than(at_ms);
        scheduler.resume_scan = false;
    }

    fn free_execution(scheduler: *const Scheduler) ?usize {
        for (scheduler.executions, 0..) |*execution, index| {
            if (execution.state == .free) return index;
        }
        return null;
    }

    /// Claims what is due while there is a free execution.
    fn poll_claim(scheduler: *Scheduler, now_ms: u64) void {
        // Each turn fills an execution, or ends the loop.
        for (0..scheduler.executions.len) |_| {
            if (!scheduler.claim.is_busy and !scheduler.begin_claim(now_ms)) return;
            const answer = scheduler.claim.poll() orelse return;
            const claimed = answer catch |err| {
                // The next due time is not known now, so a long `storage_poll_interval_ms` could make a workflow late.
                scheduler.poll_storage_no_later_than(now_ms + @min(scheduler.storage_poll_interval_ms, limits.storage_poll_interval_ms));
                return scheduler.emit_failure(err);
            };
            switch (claimed) {
                .claimed => {
                    scheduler.poll_storage_no_later_than(now_ms);
                    const execution = &scheduler.executions[scheduler.filled];
                    execution.begin(scheduler.job_of(&execution.record), now_ms, scheduler.lease_until_ms);
                },
                .none_due => |due_ms| return scheduler.poll_storage_no_later_than(@min(due_ms orelse std.math.maxInt(u64), now_ms + scheduler.storage_poll_interval_ms)),
            }
        }
    }

    /// Sets the latest time of the next poll of the storage, which can go on where the last one ended.
    fn poll_storage_no_later_than(scheduler: *Scheduler, at_ms: u64) void {
        scheduler.storage_poll_at_ms = @min(scheduler.storage_poll_at_ms, at_ms);
    }

    fn begin_claim(scheduler: *Scheduler, now_ms: u64) bool {
        // A clock that steps back must not delay the poll of the storage.
        scheduler.poll_storage_no_later_than(now_ms + scheduler.storage_poll_interval_ms);
        if (scheduler.shared.stopping or now_ms < scheduler.storage_poll_at_ms) return false;
        scheduler.filled = scheduler.free_execution() orelse return false;
        scheduler.lease_until_ms = now_ms + limits.lease_ms;
        // A workflow that starts after this can be too late for this claim, so its start asks for another one.
        scheduler.storage_poll_at_ms = std.math.maxInt(u64);
        scheduler.claim.begin(.{ .{
            .registered_workflows = scheduler.registered_workflows,
            .now_ms = now_ms,
            .lease_until_ms = scheduler.lease_until_ms,
            .resume_scan = scheduler.resume_scan,
        }, &scheduler.executions[scheduler.filled].record });
        scheduler.resume_scan = true;
        return true;
    }

    fn job_of(scheduler: *const Scheduler, record: *const storage.Record) *const Job.Calls {
        for (scheduler.registered_workflows, scheduler.jobs) |registered, calls| {
            if (registered.version == record.version and std.mem.eql(u8, registered.kind, record.kind.slice())) return calls;
        }
        // A storage that gives another workflow breaks its contract.
        std.debug.panic("the storage gave a workflow that is not in ClaimRequest.registered_workflows", .{});
    }

    fn poll_abandoned(scheduler: *Scheduler, now_ms: u64) void {
        if (!scheduler.find_abandoned.is_busy and !scheduler.begin_abandoned(now_ms)) return;
        if (scheduler.shared.stopping) scheduler.find_abandoned.stop();
        const answer = scheduler.find_abandoned.poll() orelse return;
        if (scheduler.shared.stopping) return;
        const found = answer catch |err| return scheduler.emit_failure(err);
        const workflow = found orelse return;
        scheduler.shared.listener.emit(.{
            .name = .abandoned,
            .kind = workflow.kind.slice(),
            .id = workflow.id,
            .version = workflow.version,
            .overdue_ms = now_ms -| workflow.due_ms,
        });
    }

    /// The first search for abandoned workflows comes one interval after the engine's first poll. So a process that has
    /// just started claims what is due before it reports it as abandoned.
    fn begin_abandoned(scheduler: *Scheduler, now_ms: u64) bool {
        const latest_ms = now_ms + limits.abandoned_poll_interval_ms;
        const poll_at_ms = @min(scheduler.abandoned_poll_at_ms orelse latest_ms, latest_ms);
        scheduler.abandoned_poll_at_ms = poll_at_ms;
        if (scheduler.shared.stopping or now_ms < poll_at_ms) return false;
        scheduler.abandoned_poll_at_ms = latest_ms;
        scheduler.find_abandoned.begin(.{now_ms -| limits.stuck_ms});
        return true;
    }

    fn emit_failure(scheduler: *Scheduler, err: anyerror) void {
        scheduler.shared.listener.emit(.{ .name = .storage_failed, .error_name = @errorName(err) });
    }

    pub fn is_idle(scheduler: *const Scheduler) bool {
        if (scheduler.claim.is_busy or scheduler.find_abandoned.is_busy) return false;
        for (scheduler.executions) |*execution| {
            if (execution.state != .free) return false;
        }
        return true;
    }
};

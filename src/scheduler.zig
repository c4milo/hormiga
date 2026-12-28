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
    known: []const storage.Known,
    jobs: []const *const Job.Calls,

    take: storage_port.Port(storage_port.Take, storage.Taken),
    /// The free execution that `take` fills.
    filled: usize = 0,
    lease_until_ms: u64 = 0,
    look_at_ms: u64 = 0,
    /// No start, wake or new due time asked for a look since the last one began.
    is_continued: bool = false,
    /// How often an idle engine looks for work.
    look_ms: u64,

    find_abandoned: storage_port.Port(storage_port.FindAbandoned, ?storage.Abandoned),
    abandoned_look_at_ms: ?u64 = null,

    /// Gives each execution its turn, and returns the time at which it needs the next poll.
    pub fn poll(scheduler: *Scheduler, now_ms: u64) u64 {
        scheduler.poll_take(now_ms);
        var next_ms = now_ms + scheduler.look_ms;
        for (scheduler.executions) |*execution| {
            const goes_on = execution.poll(now_ms);
            next_ms = @min(next_ms, if (goes_on) now_ms else execution.next_ms());
            const due_ms = execution.due_ms orelse continue;
            if (execution.state != .free) continue;
            scheduler.look_by(due_ms);
            execution.due_ms = null;
        }
        scheduler.poll_abandoned(now_ms);
        const can_take = !scheduler.shared.stopping and !scheduler.take.is_busy and scheduler.free_execution() != null;
        if (can_take) next_ms = @min(next_ms, scheduler.look_at_ms);
        if (!scheduler.shared.stopping and !scheduler.find_abandoned.is_busy) next_ms = @min(next_ms, scheduler.abandoned_look_at_ms.?);
        return @max(next_ms, now_ms);
    }

    /// Looks for work at this time, or before it. A workflow is due then that the last look did not know of.
    pub fn look_by(scheduler: *Scheduler, at_ms: u64) void {
        scheduler.put_off(at_ms);
        scheduler.is_continued = false;
    }

    fn free_execution(scheduler: *const Scheduler) ?usize {
        for (scheduler.executions, 0..) |*execution, index| {
            if (execution.state == .free) return index;
        }
        return null;
    }

    /// Takes what is due while there is a free execution.
    fn poll_take(scheduler: *Scheduler, now_ms: u64) void {
        // Each turn fills an execution, or ends the loop.
        for (0..scheduler.executions.len) |_| {
            if (!scheduler.take.is_busy and !scheduler.begin_take(now_ms)) return;
            const answer = scheduler.take.poll() orelse return;
            const taken = answer catch |err| {
                // The next due time is not known now, so a long `look_ms` could make a workflow late.
                scheduler.put_off(now_ms + @min(scheduler.look_ms, limits.look_ms));
                return scheduler.emit_failure(err);
            };
            switch (taken) {
                .taken => {
                    scheduler.put_off(now_ms);
                    const execution = &scheduler.executions[scheduler.filled];
                    execution.begin(scheduler.job_of(&execution.record), now_ms, scheduler.lease_until_ms);
                },
                .nothing => |due_ms| return scheduler.put_off(@min(due_ms orelse std.math.maxInt(u64), now_ms + scheduler.look_ms)),
            }
        }
    }

    /// Sets the latest time of the next look, which can go on where the last one ended.
    fn put_off(scheduler: *Scheduler, at_ms: u64) void {
        scheduler.look_at_ms = @min(scheduler.look_at_ms, at_ms);
    }

    fn begin_take(scheduler: *Scheduler, now_ms: u64) bool {
        // A clock that steps back must not put the look off.
        scheduler.put_off(now_ms + scheduler.look_ms);
        if (scheduler.shared.stopping or now_ms < scheduler.look_at_ms) return false;
        scheduler.filled = scheduler.free_execution() orelse return false;
        scheduler.lease_until_ms = now_ms + limits.lease_ms;
        // A workflow that starts from here on can be too late for this look, so it asks for the next one.
        scheduler.look_at_ms = std.math.maxInt(u64);
        scheduler.take.begin(.{ .{
            .known = scheduler.known,
            .now_ms = now_ms,
            .lease_until_ms = scheduler.lease_until_ms,
            .is_continued = scheduler.is_continued,
        }, &scheduler.executions[scheduler.filled].record });
        scheduler.is_continued = true;
        return true;
    }

    fn job_of(scheduler: *const Scheduler, record: *const storage.Record) *const Job.Calls {
        for (scheduler.known, scheduler.jobs) |known, calls| {
            if (known.version == record.version and std.mem.eql(u8, known.kind, record.kind.slice())) return calls;
        }
        // A storage that gives another workflow breaks its contract.
        std.debug.panic("the storage gave a workflow that is not in Look.known", .{});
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
            .late_ms = now_ms -| workflow.due_ms,
        });
    }

    /// The first look comes one interval after the first poll, so a process that has just started takes
    /// what is due before it says that nobody does.
    fn begin_abandoned(scheduler: *Scheduler, now_ms: u64) bool {
        const latest_ms = now_ms + limits.abandoned_look_ms;
        const look_at_ms = @min(scheduler.abandoned_look_at_ms orelse latest_ms, latest_ms);
        scheduler.abandoned_look_at_ms = look_at_ms;
        if (scheduler.shared.stopping or now_ms < look_at_ms) return false;
        scheduler.abandoned_look_at_ms = latest_ms;
        scheduler.find_abandoned.begin(.{now_ms -| limits.stuck_ms});
        return true;
    }

    fn emit_failure(scheduler: *Scheduler, err: anyerror) void {
        scheduler.shared.listener.emit(.{ .name = .storage_failed, .error_name = @errorName(err) });
    }

    pub fn is_idle(scheduler: *const Scheduler) bool {
        if (scheduler.take.is_busy or scheduler.find_abandoned.is_busy) return false;
        for (scheduler.executions) |*execution| {
            if (execution.state != .free) return false;
        }
        return true;
    }
};

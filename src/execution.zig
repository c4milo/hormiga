//! One workflow that this process holds: its function, its lease, and its writes to the storage.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const retry = @import("retry.zig");
const storage = @import("storage.zig");
const storage_port = @import("storage_port.zig");
const event_module = @import("event.zig");
const Job = @import("workflow.zig").Job;
const progress_module = @import("progress.zig");
const known_step = @import("known_step.zig");

const Progress = progress_module.Progress;
const Event = event_module.Event;
const RenewLeasePort = storage_port.Port(storage_port.RenewLease, storage.LeaseStatus);
const WritePort = storage_port.Port(storage_port.Write, storage.Saved);

/// What all executions of an engine share.
pub const Shared = struct {
    /// The program's, for its workflows.
    context: *anyopaque,
    listener: event_module.Listener,
    features: stdx.platform.CpuFeatures,
    seed: u64,
    concurrent_steps_max: usize,
    /// The program ends, so each workflow goes to another process.
    stopping: bool = false,
};

/// How the workflow leaves this process, unless the lease is lost. Then nothing more is written.
const Departure = union(enum) {
    end: storage.Ending,
    /// It goes on later, for this reason.
    pause: anyerror,
    /// It goes on at `try_at_ms`, for this reason. The record has the counts already.
    wait: struct { err: anyerror, is_reported: bool },
    /// Another process can go on at once.
    hand_over,
};

pub const Execution = struct {
    shared: *const Shared,
    state: enum {
        free,
        /// The function runs, and its finished steps are saved.
        runs,
        /// The function was stopped, and has not ended yet.
        stops,
        /// The function has ended. Its last finished steps are saved.
        drains,
        leaves,
        closes,
    },
    job: Job,
    write: WritePort,
    renew_lease: RenewLeasePort,

    record: storage.Record,
    memory: progress_module.Memory,
    /// The result of the workflow, or the name of its terminal error.
    outcome: storage.Json,
    progress: Progress,
    departure: Departure,
    /// When to renew the lease next.
    renew_at_ms: u64,
    lease_until_ms: u64,
    /// The end of the lease that the current renewal asks for.
    lease_asked_ms: u64,
    /// Another process can have the workflow, or the storage failed. This one writes nothing more.
    is_lost: bool,
    /// Another run saved a step that this one ran too, so this run must not go on with its own answer.
    is_superseded: bool,
    /// An event that names no step gets this one when no step calls or waits any more. It caused the pause, or the
    /// workflow waited for it when it was told to stop.
    stopped_step: ?known_step.Names,
    /// The retries that the record gets with each save, from the steps that the function left without a result. Zero while
    /// the function runs.
    unfinished_retries: u32,
    /// When to say that the workflow is stuck.
    stuck_at_ms: u64,
    retry_delay_ms: u64,
    try_at_ms: u64,
    /// The storage has the workflow again, and it is due at this time. The scheduler takes the value.
    due_ms: ?u64,

    pub const Memory = struct { job: *anyopaque, run: progress_module.Memory };

    /// The buffers stay without a value: `begin` and the storage fill them.
    pub fn init(execution: *Execution, shared: *const Shared, memory: Memory, write: WritePort, renew_lease: RenewLeasePort) void {
        execution.shared = shared;
        execution.state = .free;
        execution.job = .{ .memory = memory.job, .calls = undefined };
        execution.memory = memory.run;
        execution.record.steps = memory.run.steps;
        execution.write = write;
        execution.renew_lease = renew_lease;
        execution.due_ms = null;
    }

    /// Runs the workflow that the storage wrote to `record`.
    pub fn begin(execution: *Execution, calls: *const Job.Calls, now_ms: u64, lease_until_ms: u64) void {
        std.debug.assert(execution.state == .free and !execution.write.is_busy and !execution.renew_lease.is_busy);
        const record = &execution.record;
        std.debug.assert(record.steps.ptr == execution.memory.steps.ptr and record.step_count <= record.steps.len);
        execution.progress = .init(record, &execution.memory, .{
            .features = execution.shared.features,
            .seed = execution.shared.seed,
            .concurrent_steps_max = execution.shared.concurrent_steps_max,
        });
        execution.lease_until_ms = lease_until_ms;
        execution.renew_at_ms = now_ms + limits.lease_renew_interval_ms;
        execution.is_lost = false;
        execution.is_superseded = false;
        execution.stopped_step = null;
        execution.unfinished_retries = 0;
        execution.stuck_at_ms = if (record.failed_attempts >= limits.stuck_failed_attempts) now_ms else record.last_step_ms + limits.stuck_ms;
        execution.due_ms = null;
        execution.emit(.{ .name = .claimed, .failed_attempts = record.failed_attempts });

        execution.job.calls = calls;
        execution.state = .runs;
        calls.begin(execution.job.memory, execution.shared.context, &execution.progress) catch |err| {
            execution.departure = .{ .pause = err };
            execution.state = .leaves;
        };
    }

    /// Goes on as far as it can. Returns whether another poll would find more to do at once.
    pub fn poll(execution: *Execution, now_ms: u64) bool {
        if (execution.state == .free) return false;
        execution.check_stuck(now_ms);
        if (execution.needs_lease()) execution.poll_renew_lease(now_ms);
        for (0..limits.turns_per_poll_max) |_| {
            if (!execution.advance(now_ms)) return false;
        }
        return true;
    }

    fn check_stuck(execution: *Execution, now_ms: u64) void {
        // A clock that steps back must not put this off.
        execution.stuck_at_ms = @min(execution.stuck_at_ms, now_ms + limits.stuck_ms);
        if (now_ms < execution.stuck_at_ms) return;
        execution.stuck_at_ms = now_ms + limits.stuck_ms;
        const record = &execution.record;
        if (execution.progress.pause_error) |*pause| return execution.emit(.{
            .name = .stuck,
            .step = if (pause.step) |*step| step.name.slice() else "",
            .step_id = if (pause.step) |step| step.id else null,
            .error_name = @errorName(pause.err),
            .failed_attempts = record.failed_attempts,
        });
        if (execution.progress.most_failed_step()) |step| if (step.has_failed()) return execution.emit_step(.stuck, step);
        execution.emit(.{ .name = .stuck, .failed_attempts = record.failed_attempts, .error_name = record.last_error.slice() });
    }

    fn advance(execution: *Execution, now_ms: u64) bool {
        return switch (execution.state) {
            .free => false,
            .runs => execution.advance_run(now_ms),
            .stops => execution.advance_stop(now_ms),
            .drains => execution.advance_drain(now_ms),
            .leaves => execution.advance_leave(now_ms),
            .closes => execution.advance_close(),
        };
    }

    /// The function goes on while its finished steps are saved, because its other steps still run.
    fn advance_run(execution: *Execution, now_ms: u64) bool {
        execution.save_steps(now_ms);
        if (execution.is_lost or execution.is_superseded or execution.shared.stopping) return execution.stop_job(.hand_over, names_of(execution.progress.oldest()));
        const progress = &execution.progress;
        progress.begin_poll(now_ms);
        if (execution.poll_job()) |ended| {
            execution.departure = if (ended) |ending| execution.depart_after(ending) else |err| .{ .pause = err };
            return execution.end_job();
        }
        progress.end_poll();
        if (progress.is_stalled()) return execution.pause_job();
        execution.report_retries();
        return progress.can_release() or progress.can_start() or execution.can_begin_save(now_ms);
    }

    /// The function has a result. It counts only if nothing pauses the run.
    fn depart_after(execution: *Execution, ending: storage.Ending) Departure {
        if (execution.progress.check_end()) return .{ .end = ending };
        const pause = &execution.progress.pause_error.?;
        execution.stopped_step = pause.step;
        // The pause waits as long as the step that waited longest, also after the last saves.
        execution.unfinished_retries = execution.progress.most_retries() -| 1;
        execution.record.retries = @max(execution.record.retries, execution.unfinished_retries);
        return .{ .pause = pause.err };
    }

    fn poll_job(execution: *Execution) ?anyerror!storage.Ending {
        return execution.job.calls.poll(execution.job.memory, &execution.progress, &execution.outcome);
    }

    /// No step can go on now, so the workflow leaves until its next try.
    fn pause_job(execution: *Execution) bool {
        const progress = &execution.progress;
        if (progress.pause_error) |pause| {
            execution.report_retries();
            // The pause waits as long as the step that waited longest.
            execution.record.retries = @max(execution.record.retries, progress.most_retries() -| 1);
            execution.count_pause(pause.err, progress.now_ms);
            return execution.stop_job(.{ .wait = .{ .err = pause.err, .is_reported = false } }, pause.step);
        }
        const waiting = progress.most_failed_step().?;
        const is_reported = waiting.is_reported;
        waiting.is_reported = true;
        execution.report_retries();
        execution.try_at_ms = progress.next_retry_ms();
        execution.retry_delay_ms = execution.try_at_ms - progress.now_ms;
        return execution.stop_job(.{ .wait = .{ .err = waiting.last_error, .is_reported = is_reported } }, waiting.names);
    }

    fn stop_job(execution: *Execution, departure: Departure, step: ?known_step.Names) bool {
        execution.departure = departure;
        execution.stopped_step = step;
        execution.unfinished_retries = execution.progress.most_retries();
        execution.progress.keep_counts();
        execution.progress.stopping = true;
        execution.job.calls.stop(execution.job.memory);
        execution.state = .stops;
        return true;
    }

    fn advance_stop(execution: *Execution, now_ms: u64) bool {
        execution.save_steps(now_ms);
        // The function ends with `error.Stopped` or with a late result. Neither leaves a trace.
        if (execution.poll_job() == null) return execution.can_begin_save(now_ms);
        return execution.end_job();
    }

    fn end_job(execution: *Execution) bool {
        // The function has ended, so none of its steps calls or waits any more.
        execution.progress.active = .{};
        execution.state = .drains;
        return true;
    }

    fn advance_drain(execution: *Execution, now_ms: u64) bool {
        execution.save_steps(now_ms);
        if (execution.write.is_busy) return false;
        if (execution.has_save()) return execution.can_begin_save(now_ms);
        execution.state = .leaves;
        return true;
    }

    fn has_save(execution: *const Execution) bool {
        return !execution.is_lost and !execution.is_superseded and execution.progress.has_unsaved();
    }

    /// Many saves in a row must not hold up the lease renewal, which can write the same object. But a renewal without an
    /// answer must not hold up the saves until the lease ends, so they wait for `lease_renew_interval_ms` at most.
    fn can_begin_save(execution: *const Execution, now_ms: u64) bool {
        if (!execution.has_save() or execution.write.is_busy) return false;
        return !execution.renew_lease.is_busy or now_ms >= execution.renew_at_ms;
    }

    /// Saves the finished steps one at a time, in the order in which they finished.
    fn save_steps(execution: *Execution, now_ms: u64) void {
        const record = &execution.record;
        if (!execution.write.is_busy) {
            if (!execution.can_begin_save(now_ms)) return;
            const step = &record.steps[record.step_count];
            execution.write.begin(.{ .lease = record.lease(), .what = .{ .save_step = .{
                .name = step.name.slice(),
                .id = step.id,
                .ending = step.ending,
                .text = step.text.slice(),
                .now_ms = now_ms,
            } } });
        }
        const answer = execution.write.poll() orelse return;
        const saved = answer catch |err| {
            // The save may have happened. The next run reads what the storage has.
            execution.is_lost = true;
            const step = &record.steps[record.step_count];
            return execution.emit(.{
                .name = .storage_failed,
                .step = step.name.slice(),
                .step_id = step.id,
                .error_name = @errorName(err),
            });
        };
        switch (saved) {
            .saved => execution.end_step(now_ms),
            // The first save wins.
            .exists => execution.is_superseded = true,
            .lost => execution.lose(),
        }
    }

    /// The storage has the step. This does to the record what the storage did to the workflow, but
    /// keeps the retries of the steps that this run leaves without a result.
    fn end_step(execution: *Execution, now_ms: u64) void {
        const record = &execution.record;
        const step = &record.steps[record.step_count];
        record.step_count += 1;
        record.retries = execution.unfinished_retries;
        record.failed_attempts = 0;
        record.last_error = .{};
        record.last_step_ms = now_ms;
        execution.progress.forget_failures();
        execution.stuck_at_ms = now_ms + limits.stuck_ms;
        execution.emit(.{
            .name = if (step.ending == .completed) .step_completed else .step_failed,
            .step = step.name.slice(),
            .step_id = step.id,
        });
    }

    fn advance_leave(execution: *Execution, now_ms: u64) bool {
        if (execution.is_lost) {
            execution.state = .closes;
            return true;
        }
        if (!execution.write.is_busy) {
            // A lease renewal that arrives after the write would hold the workflow for one more lease.
            if (execution.renew_lease.is_busy and execution.renew_lease.poll() == null) return false;
            execution.begin_leave(now_ms);
        }
        const answer = execution.write.poll() orelse return false;
        execution.state = .closes;
        const saved = answer catch |err| {
            execution.emit_failure(err);
            return true;
        };
        if (saved == .lost) execution.lose() else execution.end_leave();
        return true;
    }

    fn begin_leave(execution: *Execution, now_ms: u64) void {
        const record = &execution.record;
        switch (execution.departure) {
            .hand_over => execution.try_at_ms = now_ms,
            .pause => |err| execution.count_pause(err, now_ms),
            .wait => {},
            .end => |ending| return execution.write.begin(.{ .lease = record.lease(), .what = .{ .end = .{
                .ending = ending,
                .text = execution.outcome.slice(),
                .now_ms = now_ms,
            } } }),
        }
        execution.write.begin(.{ .lease = record.lease(), .what = .{ .retry = .{
            .due_ms = execution.try_at_ms,
            .retries = record.retries,
            .failed_attempts = record.failed_attempts,
            .last_error = record.last_error.slice(),
        } } });
    }

    fn count_pause(execution: *Execution, err: anyerror, now_ms: u64) void {
        const record = &execution.record;
        execution.retry_delay_ms = retry.delay_ms(record.retries, execution.progress.random(&record.id.bytes));
        execution.try_at_ms = now_ms + execution.retry_delay_ms;
        record.retries +|= 1;
        record.failed_attempts +|= @intFromBool(retry.is_failure(err));
        record.last_error = retry.failure_name(err);
    }

    /// The storage has heard how the workflow leaves.
    fn end_leave(execution: *Execution) void {
        if (execution.departure != .end) execution.due_ms = execution.try_at_ms;
        switch (execution.departure) {
            .hand_over => {},
            .pause => |err| execution.emit_pause(err),
            .wait => |wait| if (!wait.is_reported) execution.emit_pause(wait.err),
            .end => |ending| execution.emit(switch (ending) {
                .completed => .{ .name = .completed },
                .failed => .{ .name = .failed, .error_name = execution.outcome.slice() },
            }),
        }
    }

    fn emit_pause(execution: *Execution, err: anyerror) void {
        execution.emit(.{
            .name = .retry_scheduled,
            .error_name = @errorName(err),
            .failed_attempts = execution.record.failed_attempts,
            .retry_delay_ms = execution.retry_delay_ms,
        });
    }

    fn advance_close(execution: *Execution) bool {
        if (execution.renew_lease.is_busy and execution.renew_lease.poll() == null) return false;
        execution.state = .free;
        return false;
    }

    fn needs_lease(execution: *const Execution) bool {
        return switch (execution.state) {
            .runs, .stops, .drains => !execution.is_lost,
            .free, .leaves, .closes => false,
        };
    }

    /// Keeps the lease until the function has ended and its finished steps are saved. A lease that ends stops both,
    /// because another process can have the workflow by then.
    fn poll_renew_lease(execution: *Execution, now_ms: u64) void {
        if (execution.renew_lease.is_busy) {
            if (execution.renew_lease.poll()) |answer| execution.end_renew_lease(answer);
        }
        if (now_ms >= execution.lease_until_ms) execution.lose();
        // A clock that steps back must not put this off.
        execution.renew_at_ms = @min(execution.renew_at_ms, now_ms + limits.lease_renew_interval_ms);
        if (execution.is_lost or execution.renew_lease.is_busy or now_ms < execution.renew_at_ms) return;
        execution.lease_asked_ms = now_ms + limits.lease_ms;
        execution.renew_at_ms = now_ms + limits.lease_renew_interval_ms;
        execution.renew_lease.begin(.{ execution.record.lease(), execution.lease_asked_ms });
        if (execution.renew_lease.poll()) |answer| execution.end_renew_lease(answer);
    }

    fn end_renew_lease(execution: *Execution, answer: anyerror!storage.LeaseStatus) void {
        const held = answer catch |err| return execution.emit_failure(err);
        if (held == .lost) execution.lose() else execution.lease_until_ms = execution.lease_asked_ms;
    }

    fn lose(execution: *Execution) void {
        if (execution.is_lost) return;
        execution.is_lost = true;
        execution.emit(.{ .name = .lease_lost });
    }

    fn emit_failure(execution: *Execution, err: anyerror) void {
        execution.emit(.{ .name = .storage_failed, .error_name = @errorName(err) });
    }

    /// Reports each try without an answer once. A step whose tries reach the limit makes the workflow stuck.
    fn report_retries(execution: *Execution) void {
        var steps = execution.progress.tried_steps();
        while (steps.next()) |step| {
            if (step.phase != .waits or step.is_reported) continue;
            step.is_reported = true;
            execution.emit_step(.retry_scheduled, step);
            if (step.has_failed() and step.failed_attempts == limits.stuck_failed_attempts) execution.emit_step(.stuck, step);
        }
    }

    fn emit_step(execution: *Execution, name: Event.Name, step: *const known_step.KnownStep) void {
        execution.emit(.{
            .name = name,
            .step = step.names.name.slice(),
            .step_id = step.names.id,
            .error_name = @errorName(step.last_error),
            .failed_attempts = step.failed_attempts,
            .retry_delay_ms = if (name == .retry_scheduled) step.retry_delay_ms else 0,
        });
    }

    /// Sends an event with the names of the workflow. An event that names no step gets the oldest one that calls or waits, or
    /// else `stopped_step`.
    fn emit(execution: *Execution, event: Event) void {
        const record = &execution.record;
        var whole = event;
        whole.kind = record.kind.slice();
        whole.id = record.id;
        whole.version = record.version;
        if (whole.step.len == 0) {
            if (execution.progress.oldest()) |step| {
                whole.step = step.names.name.slice();
                whole.step_id = step.names.id;
            } else if (execution.stopped_step) |*step| {
                whole.step = step.name.slice();
                whole.step_id = step.id;
            }
        }
        execution.shared.listener.emit(whole);
    }

    /// When this execution needs a poll, though nothing that it waits for is ready.
    pub fn next_ms(execution: *const Execution) u64 {
        const never_ms = std.math.maxInt(u64);
        if (execution.state == .free) return never_ms;
        if (!execution.needs_lease()) return execution.stuck_at_ms;
        // During a renewal, a save can wait for this time.
        const has_waiting_save = execution.has_save() and !execution.write.is_busy;
        const renew_at_ms = if (execution.renew_lease.is_busy and !has_waiting_save) never_ms else execution.renew_at_ms;
        const retry_at_ms = if (execution.state == .runs) execution.progress.next_retry_ms() else never_ms;
        return @min(execution.stuck_at_ms, execution.lease_until_ms, renew_at_ms, retry_at_ms);
    }
};

fn names_of(step: ?*const known_step.KnownStep) ?known_step.Names {
    return (step orelse return null).names;
}

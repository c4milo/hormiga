//! One workflow that this process holds: its function, its lease, and its writes to the storage.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const storage = @import("storage.zig");
const storage_port = @import("storage_port.zig");
const event_module = @import("event.zig");
const Job = @import("workflow.zig").Job;
const Progress = @import("progress.zig").Progress;

const Event = event_module.Event;
const KeepPort = storage_port.Port(storage_port.Keep, storage.Held);
const WritePort = storage_port.Port(storage_port.Write, storage.Saved);

/// What all executions of an engine share.
pub const Shared = struct {
    /// The program's, for its workflows.
    context: *anyopaque,
    listener: event_module.Listener,
    features: stdx.platform.CpuFeatures,
    seed: u64,
    /// The program ends, so each workflow goes to another process.
    stopping: bool = false,
};

/// How the workflow leaves this process, unless the lease is lost. Then nothing more is written.
const Departure = union(enum) {
    end: storage.Ending,
    /// It goes on later, for this reason.
    pause: anyerror,
    /// Another process can go on at once.
    hand_over,
};

pub const Execution = struct {
    shared: *const Shared,
    state: enum { free, runs, saves, stops, leaves, closes },
    job: Job,
    write: WritePort,
    keep: KeepPort,

    record: storage.Record,
    strings: [limits.steps_max + 1][limits.json_bytes_max]u8,
    /// The result of the workflow, or the name of its refusal.
    outcome: storage.Json,
    progress: Progress,
    departure: Departure,
    /// When to keep the lease next.
    keep_at_ms: u64,
    lease_until_ms: u64,
    /// The end of the lease that `keep` asks for.
    lease_asked_ms: u64,
    /// Another process can have the workflow, or the storage failed. This one writes nothing more.
    is_lost: bool,
    /// When to say that the workflow is stuck.
    stuck_at_ms: u64,
    wait_ms: u64,
    try_at_ms: u64,
    /// The storage has the workflow again, and it is due at this time. The scheduler takes the value.
    due_ms: ?u64,

    /// The buffers stay without a value: `begin` and the storage fill them.
    pub fn init(execution: *Execution, shared: *const Shared, memory: *anyopaque, write: WritePort, keep: KeepPort) void {
        execution.shared = shared;
        execution.state = .free;
        execution.job = .{ .memory = memory, .calls = undefined };
        execution.write = write;
        execution.keep = keep;
        execution.due_ms = null;
    }

    /// Runs the workflow that the storage wrote to `record`.
    pub fn begin(execution: *Execution, calls: *const Job.Calls, now_ms: u64, lease_until_ms: u64) void {
        std.debug.assert(execution.state == .free and !execution.write.is_busy and !execution.keep.is_busy);
        const record = &execution.record;
        std.debug.assert(record.step_count <= limits.steps_max);
        execution.progress = .{ .record = record, .features = execution.shared.features, .strings = &execution.strings };
        execution.lease_until_ms = lease_until_ms;
        execution.keep_at_ms = now_ms + limits.lease_keep_ms;
        execution.is_lost = false;
        execution.stuck_at_ms = if (record.attempts >= limits.stuck_attempts) now_ms else record.last_step_ms + limits.stuck_ms;
        execution.due_ms = null;
        execution.tell(.{ .what = .taken, .attempts = record.attempts });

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
        if (execution.needs_lease()) execution.poll_keep(now_ms);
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
        execution.tell(.{ .what = .stuck, .attempts = record.attempts, .error_name = record.last_error.slice() });
    }

    fn advance(execution: *Execution, now_ms: u64) bool {
        return switch (execution.state) {
            .free => false,
            .runs => execution.advance_run(),
            .saves => execution.advance_save(now_ms),
            .stops => execution.advance_stop(),
            .leaves => execution.advance_leave(now_ms),
            .closes => execution.advance_close(),
        };
    }

    fn advance_run(execution: *Execution) bool {
        if (execution.is_lost or execution.shared.stopping) return execution.stop_job(.hand_over);
        if (execution.poll_job()) |ended| {
            execution.departure = if (ended) |ending| .{ .end = ending } else |err| .{ .pause = err };
            execution.state = .leaves;
            return true;
        }
        if (execution.progress.pause) |err| return execution.stop_job(.{ .pause = err });
        if (execution.progress.save != .wanted) return false;
        execution.state = .saves;
        return true;
    }

    fn poll_job(execution: *Execution) ?anyerror!storage.Ending {
        return execution.job.calls.poll(execution.job.memory, &execution.progress, &execution.outcome);
    }

    fn stop_job(execution: *Execution, departure: Departure) bool {
        execution.departure = departure;
        execution.progress.stopping = true;
        execution.job.calls.stop(execution.job.memory);
        execution.state = .stops;
        return true;
    }

    fn advance_stop(execution: *Execution) bool {
        // The function ends with `error.Stopped` or with a late result. Neither leaves a trace.
        if (execution.poll_job() == null) return false;
        execution.state = .leaves;
        return true;
    }

    fn advance_save(execution: *Execution, now_ms: u64) bool {
        const record = &execution.record;
        const step = &record.steps[record.step_count];
        if (!execution.write.is_busy) execution.write.begin(.{ .lease = record.lease(), .what = .{ .save_step = .{
            .name = step.name.slice(),
            .id = step.id,
            .ending = step.ending,
            .text = step.text.slice(),
            .now_ms = now_ms,
        } } });
        const answer = execution.write.poll() orelse return false;
        execution.state = .runs;
        const saved = answer catch |err| {
            // The save may have happened. The next run reads what the storage has.
            execution.is_lost = true;
            execution.tell_failure(err);
            return true;
        };
        switch (saved) {
            .saved => execution.end_step(now_ms),
            // The first save wins, so this run must not go on with its own answer.
            .exists => return execution.stop_job(.hand_over),
            .lost => execution.lose(),
        }
        return true;
    }

    /// The storage has the step. This does to the record what the storage did to the workflow.
    fn end_step(execution: *Execution, now_ms: u64) void {
        const record = &execution.record;
        const ending = record.steps[record.step_count].ending;
        record.waits = 0;
        record.attempts = 0;
        record.last_error = .{};
        record.last_step_ms = now_ms;
        execution.stuck_at_ms = now_ms + limits.stuck_ms;
        execution.progress.save = .saved;
        execution.tell(.{ .what = if (ending == .done) .step_done else .step_refused });
    }

    fn advance_leave(execution: *Execution, now_ms: u64) bool {
        if (execution.is_lost) {
            execution.state = .closes;
            return true;
        }
        if (!execution.write.is_busy) {
            // A keep that arrives after the write would hold the workflow for one more lease.
            if (execution.keep.is_busy and execution.keep.poll() == null) return false;
            execution.begin_leave(now_ms);
        }
        const answer = execution.write.poll() orelse return false;
        execution.state = .closes;
        const saved = answer catch |err| {
            execution.tell_failure(err);
            return true;
        };
        if (saved == .lost) execution.lose() else execution.end_leave();
        return true;
    }

    fn begin_leave(execution: *Execution, now_ms: u64) void {
        const record = &execution.record;
        execution.try_at_ms = now_ms;
        switch (execution.departure) {
            .hand_over => {},
            .pause => |err| execution.count_pause(err),
            .end => |ending| return execution.write.begin(.{ .lease = record.lease(), .what = .{ .end = .{
                .ending = ending,
                .text = execution.outcome.slice(),
                .now_ms = now_ms,
            } } }),
        }
        execution.write.begin(.{ .lease = record.lease(), .what = .{ .try_later = .{
            .due_ms = execution.try_at_ms,
            .waits = record.waits,
            .attempts = record.attempts,
            .last_error = record.last_error.slice(),
        } } });
    }

    /// A step that is only not ready yet is no failure.
    fn count_pause(execution: *Execution, err: anyerror) void {
        const record = &execution.record;
        const is_failure = err != error.NotReady;
        execution.wait_ms = next_wait(record, execution.shared.seed);
        execution.try_at_ms += execution.wait_ms;
        record.waits +|= 1;
        record.attempts +|= @intFromBool(is_failure);
        record.last_error = if (is_failure) .cut(@errorName(err)) else .{};
    }

    /// The storage has heard how the workflow leaves.
    fn end_leave(execution: *Execution) void {
        switch (execution.departure) {
            .hand_over => execution.due_ms = execution.try_at_ms,
            .pause => |err| {
                execution.due_ms = execution.try_at_ms;
                execution.tell(.{
                    .what = .waits,
                    .error_name = @errorName(err),
                    .attempts = execution.record.attempts,
                    .wait_ms = execution.wait_ms,
                });
            },
            .end => |ending| execution.tell(switch (ending) {
                .done => .{ .what = .done },
                .refused => .{ .what = .refused, .error_name = execution.outcome.slice() },
            }),
        }
    }

    fn advance_close(execution: *Execution) bool {
        if (execution.keep.is_busy and execution.keep.poll() == null) return false;
        execution.state = .free;
        return false;
    }

    fn needs_lease(execution: *const Execution) bool {
        return switch (execution.state) {
            .runs, .saves, .stops => !execution.is_lost,
            .free, .leaves, .closes => false,
        };
    }

    /// Keeps the lease while the function runs. A lease that ends stops the function, because another
    /// process can have the workflow by then.
    fn poll_keep(execution: *Execution, now_ms: u64) void {
        if (execution.keep.is_busy) {
            if (execution.keep.poll()) |answer| execution.end_keep(answer);
        }
        if (now_ms >= execution.lease_until_ms) execution.lose();
        // A clock that steps back must not put this off.
        execution.keep_at_ms = @min(execution.keep_at_ms, now_ms + limits.lease_keep_ms);
        if (execution.is_lost or execution.keep.is_busy or now_ms < execution.keep_at_ms) return;
        execution.lease_asked_ms = now_ms + limits.lease_ms;
        execution.keep_at_ms = now_ms + limits.lease_keep_ms;
        execution.keep.begin(.{ execution.record.lease(), execution.lease_asked_ms });
        if (execution.keep.poll()) |answer| execution.end_keep(answer);
    }

    fn end_keep(execution: *Execution, answer: anyerror!storage.Held) void {
        const held = answer catch |err| return execution.tell_failure(err);
        if (held == .lost) execution.lose() else execution.lease_until_ms = execution.lease_asked_ms;
    }

    fn lose(execution: *Execution) void {
        if (execution.is_lost) return;
        execution.is_lost = true;
        execution.tell(.{ .what = .lost });
    }

    fn tell_failure(execution: *Execution, err: anyerror) void {
        execution.tell(.{ .what = .storage_failed, .error_name = @errorName(err) });
    }

    /// Sends an event with the names of the workflow and of its step.
    fn tell(execution: *Execution, event: Event) void {
        const record = &execution.record;
        var whole = event;
        whole.kind = record.kind.slice();
        whole.id = record.id;
        whole.version = record.version;
        if (execution.progress.has_step) {
            const step = &record.steps[record.step_count];
            whole.step = step.name.slice();
            whole.step_id = step.id;
        }
        execution.shared.listener.tell(whole);
    }

    /// When this execution needs a poll, though nothing that it waits for is ready.
    pub fn next_ms(execution: *const Execution) u64 {
        const never_ms = std.math.maxInt(u64);
        if (execution.state == .free) return never_ms;
        if (!execution.needs_lease()) return execution.stuck_at_ms;
        const keep_at_ms = if (execution.keep.is_busy) never_ms else execution.keep_at_ms;
        return @min(execution.stuck_at_ms, execution.lease_until_ms, keep_at_ms);
    }
};

/// Twice as long at each wait, up to the longest one. Up to half of each wait is taken off at random, so
/// that workflows that failed together do not all come back together.
fn next_wait(record: *const storage.Record, seed: u64) u64 {
    var whole = limits.wait_first_ms;
    for (0..record.waits) |_| {
        if (whole >= limits.wait_last_ms) break;
        whole *= 2;
    }
    whole = @min(whole, limits.wait_last_ms);
    const random = stdx.hash.xxh64(.scalar, seed ^ record.fence, &record.id.bytes);
    return whole - random % (whole / 2 + 1);
}

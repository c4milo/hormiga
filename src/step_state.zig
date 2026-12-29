//! The part of a step that lies in the memory of the function, without the types of its work.
const std = @import("std");
const stdx = @import("stdx");
const key_module = @import("key.zig");
const limits = @import("limits.zig");
const retry = @import("retry.zig");
const known_step = @import("known_step.zig");
const Progress = @import("progress.zig").Progress;

const KnownStep = known_step.KnownStep;
const Uuid = stdx.uuid.Uuid;

pub const State = struct {
    progress: *Progress,
    /// The bytes of the program, which it can use again after the first poll.
    name: []const u8,
    id: ?Uuid,
    phase: Phase = .new,
    /// Its call was started, and has not ended.
    is_calling: bool = false,
    /// Where this struct was at the last poll. Only compared, and never followed.
    address: ?*const State = null,
    /// Null before the first poll, and once the step has paused or stopped.
    known: ?*KnownStep = null,
    key_bytes: [limits.key_bytes_max]u8 = undefined,

    pub const Phase = enum {
        new,
        /// The function polled it. `known.phase` says more.
        active,
        /// The run pauses, so this step does not go on.
        paused,
        stopped,
    };

    /// Goes on as far as it can without the call. Gives true when the call must start from its beginning.
    pub fn prepare(state: *State) bool {
        const progress = state.progress;
        state.check_address();
        // The next run would not make the call of `outer` if `outer` had an answer, so it would not poll this step.
        if (progress.current) |outer| progress.block(outer.known.?, error.StepInsideStep);
        if (state.phase == .stopped) return false;
        if (progress.stopping) {
            if (!state.is_calling and !state.is_released()) state.leave(.stopped);
            return false;
        }
        if (state.phase == .new) progress.find_saved(state);
        const known = state.known orelse return false;
        known.is_polled = true;
        if (state.is_calling) return false;
        state.is_calling = switch (known.phase) {
            .queued => progress.start(known),
            .waits => known.is_due(progress.now_ms) and progress.start(known),
            .saved, .calls, .blocked, .finished, .given, .gone => false,
        };
        return state.is_calling;
    }

    /// A call can point into itself, and what it waits for can point to it. So a move pauses the run, also when it did no
    /// harm yet. The call still gets its polls, so that it can stop.
    fn check_address(state: *State) void {
        if (state.address != null and state.address != state) {
            if (state.known) |known| state.progress.block(known, error.StepMoved);
        }
        state.address = state;
    }

    /// Whether the function may have the answer. `Progress.begin_poll` releases the saved answers one at a time.
    pub fn is_released(state: *const State) bool {
        const known = state.known orelse return false;
        return (known.phase == .finished or known.phase == .given) and known.index < state.progress.released_count;
    }

    /// The call gave no answer.
    pub fn wait_for_retry(state: *State, err: anyerror) void {
        const progress = state.progress;
        const known = state.known.?;
        std.debug.assert(known.phase == .calls);
        progress.running_count -= 1;
        known.phase = .waits;
        known.last_error = err;
        known.retry_delay_ms = retry.delay_ms(known.retries, progress.random(state.key()));
        known.retry_at_ms = progress.now_ms + known.retry_delay_ms;
        known.is_reported = false;
        known.retries +|= 1;
        known.failed_attempts +|= @intFromBool(known.has_failed());
    }

    /// The step runs no more in this run.
    pub fn leave(state: *State, phase: Phase) void {
        if (state.known) |known| state.progress.remove(known, .gone);
        state.known = null;
        state.phase = phase;
    }

    /// A step has a key from its first poll until it pauses or stops.
    pub fn key(state: *State) []const u8 {
        const record = state.progress.record;
        const step = &state.known.?.names;
        return key_module.write(&state.key_bytes, .{ .kind = record.kind.slice(), .workflow = record.id, .name = step.name.slice(), .step = step.id });
    }
};

//! Where one step is, without the types of its work.
const std = @import("std");
const stdx = @import("stdx");
const key_module = @import("key.zig");
const limits = @import("limits.zig");
const retry = @import("retry.zig");
const storage = @import("storage.zig");
const Progress = @import("progress.zig").Progress;

const Uuid = stdx.uuid.Uuid;

/// A copy of the name and the ID of a step, which stays valid after the function of the workflow has ended.
pub const Names = struct { name: storage.StepName, id: ?Uuid };

/// Do not move it after the first `prepare`, because the run points to it.
pub const State = struct {
    progress: *Progress,
    name: []const u8,
    id: ?Uuid,
    phase: Phase = .new,
    /// The place of the answer in `Progress.record`, once the step has finished.
    index: usize = 0,
    /// The tries without an answer. They start with those that the workflow has saved.
    retries: u32 = 0,
    /// The tries that failed since the last finished step of the workflow.
    failed_attempts: u32 = 0,
    last_error: anyerror = error.NotReady,
    retry_at_ms: u64 = 0,
    retry_delay_ms: u64 = 0,
    /// The program has the event of the last try.
    is_reported: bool = false,
    /// A step was started inside this one, so the run pauses. An answer of its call is not saved.
    is_blocked: bool = false,
    /// In `Progress.active` while the step calls or waits.
    node: std.DoublyLinkedList.Node = .{},
    key_bytes: [limits.key_bytes_max]u8 = undefined,
    name_bytes: [limits.step_name_bytes_max]u8 = undefined,

    pub const Phase = enum {
        new,
        /// It has no saved answer, and waits until fewer steps run.
        queued,
        /// Its call runs.
        calls,
        /// The last try gave no answer. The next one starts at `retry_at_ms`.
        waits,
        /// It has an answer, which may not be saved yet.
        finished,
        /// The run pauses, so this step does not go on.
        paused,
        stopped,
    };

    /// Goes on as far as it can without the call. Gives true when the call must start from its beginning.
    pub fn prepare(state: *State) bool {
        if (state.phase == .calls or state.phase == .stopped or state.is_saved()) return false;
        if (state.progress.stopping) {
            state.leave(.stopped);
            return false;
        }
        if (state.phase == .new) state.progress.find_saved(state);
        return switch (state.phase) {
            .queued => state.progress.start(state),
            .waits => state.is_due() and state.progress.start(state),
            else => false,
        };
    }

    pub fn is_saved(state: *const State) bool {
        return state.phase == .finished and state.index < state.progress.record.step_count;
    }

    fn is_due(state: *State) bool {
        const now_ms = state.progress.now_ms;
        // A clock that steps back must not put this off.
        state.retry_at_ms = @min(state.retry_at_ms, now_ms + state.retry_delay_ms);
        return now_ms >= state.retry_at_ms;
    }

    /// The call gave no answer.
    pub fn wait_for_retry(state: *State, err: anyerror) void {
        std.debug.assert(state.phase == .calls and !state.is_blocked);
        const progress = state.progress;
        progress.running_count -= 1;
        state.phase = .waits;
        state.last_error = err;
        state.retry_delay_ms = retry.delay_ms(state.retries, progress.random(state.key()));
        state.retry_at_ms = progress.now_ms + state.retry_delay_ms;
        state.is_reported = false;
        state.retries +|= 1;
        state.failed_attempts +|= @intFromBool(state.has_failed());
    }

    pub fn has_failed(state: *const State) bool {
        return retry.is_failure(state.last_error);
    }

    /// The step runs no more in this run.
    pub fn leave(state: *State, phase: Phase) void {
        const progress = state.progress;
        if (state.phase == .calls and !state.is_blocked) progress.running_count -= 1;
        if (state.phase == .calls or state.phase == .waits) progress.active.remove(&state.node);
        state.phase = phase;
    }

    /// The run cannot go on with this step, so it pauses.
    pub fn refuse(state: *State, err: anyerror) void {
        state.leave(.paused);
        state.progress.pause(err, state.names());
    }

    pub fn key(state: *State) []const u8 {
        const record = state.progress.record;
        return key_module.write(&state.key_bytes, .{ .kind = record.kind.slice(), .workflow = record.id, .name = state.name, .step = state.id });
    }

    /// Keeps the name, so that the program can use its bytes again.
    pub fn keep_name(state: *State) void {
        if (state.name.ptr == &state.name_bytes) return;
        const kept = state.name_bytes[0..state.name.len];
        @memcpy(kept, state.name);
        state.name = kept;
    }

    /// Null when the name is too long for a step.
    pub fn names(state: *const State) ?Names {
        return .{ .name = storage.StepName.from(state.name) orelse return null, .id = state.id };
    }

    pub fn is_named(state: *const State, name: []const u8, id: ?Uuid) bool {
        return std.meta.eql(state.id, id) and std.mem.eql(u8, state.name, name);
    }

    pub fn from(node: *std.DoublyLinkedList.Node) *State {
        return @fieldParentPtr("node", node);
    }
};

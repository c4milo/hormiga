//! One step of a run, as a thing to wait for.
const std = @import("std");
const value = @import("value.zig");
const State = @import("step_state.zig").State;

/// A step whose work is `Call`. Do not move it after its first poll.
pub fn Step(comptime TerminalErrors: type, comptime Call: type) type {
    return struct {
        const Self = @This();
        const Value = Payload(Call.WaitResult);

        pub const WaitResult = (TerminalErrors || error{Stopped})!Value;

        state: State,
        /// The call before its first poll. Each try starts with a copy of it.
        new_call: Call,
        call: Call = undefined,

        pub fn wait_poll(step: *Self) ?WaitResult {
            const state = &step.state;
            if (state.prepare()) step.call = step.new_call;
            if (state.phase == .calls) step.poll_call();
            if (state.phase == .stopped) return error.Stopped;
            return if (state.is_saved()) read_answer(TerminalErrors, Value, state) else null;
        }

        fn poll_call(step: *Self) void {
            const state = &step.state;
            state.progress.current = state;
            defer state.progress.current = null;
            const result = step.call.wait_poll() orelse return;
            finish(TerminalErrors, Value, state, result);
        }

        /// The engine stops the run first, so the next polls end the step.
        pub fn wait_stop(step: *Self) void {
            const state = &step.state;
            std.debug.assert(state.progress.stopping);
            if (state.phase != .calls) return;
            state.progress.current = state;
            defer state.progress.current = null;
            step.call.wait_stop();
        }
    };
}

/// The call has ended: asks for the save of its answer, or for a new try when it has none.
fn finish(comptime TerminalErrors: type, comptime Value: type, state: *State, result: anytype) void {
    const progress = state.progress;
    if (progress.stopping) return state.leave(.stopped);
    // A step was started inside this one, so the run pauses, and this step runs again in the next one.
    if (state.is_blocked) return state.leave(.paused);
    const ending = value.write_answer(TerminalErrors, Value, result, progress.next_text(), progress.features) catch |err|
        return state.wait_for_retry(err);
    progress.finish(state, ending);
}

/// The saved answer. The first run reads it back too, so each run sees the same.
fn read_answer(comptime TerminalErrors: type, comptime Value: type, state: *State) ?((TerminalErrors || error{Stopped})!Value) {
    const saved = &state.progress.record.steps[state.index];
    if (saved.ending == .failed) {
        if (value.terminal_error_named(TerminalErrors, saved.text.slice())) |terminal_error| return terminal_error;
        state.refuse(error.SavedErrorUnknown);
        return null;
    }
    return state.progress.read_step(Value, state.index) catch |err| {
        state.refuse(err);
        return null;
    };
}

/// What a call gives when it goes well.
pub fn Payload(comptime WaitResult: type) type {
    return switch (@typeInfo(WaitResult)) {
        .error_union => |info| info.payload,
        else => WaitResult,
    };
}

//! One step of a run, as a thing to wait for.
const std = @import("std");
const value = @import("value.zig");
const Progress = @import("progress.zig").Progress;
const State = @import("step_state.zig").State;

/// A step whose work is `Call`. A move after its first poll pauses the workflow.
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
            if (state.is_calling) step.poll_call();
            if (state.phase == .stopped) return error.Stopped;
            if (!state.is_released()) return null;
            const index = state.known.?.index;
            const result = read_answer(TerminalErrors, Value, state.progress, index) catch |err| {
                state.progress.refuse_answer(state, err);
                return null;
            };
            state.progress.remove(state.known.?, .given);
            return result;
        }

        fn poll_call(step: *Self) void {
            const state = &step.state;
            const outer = state.progress.current;
            state.progress.current = state;
            defer state.progress.current = outer;
            const result = step.call.wait_poll() orelse return;
            finish(TerminalErrors, Value, state, result);
        }

        /// The engine stops the run first, so the next polls end the step.
        pub fn wait_stop(step: *Self) void {
            const state = &step.state;
            std.debug.assert(state.progress.stopping);
            if (!state.is_calling) return;
            const outer = state.progress.current;
            state.progress.current = state;
            defer state.progress.current = outer;
            step.call.wait_stop();
        }
    };
}

/// The call has ended: asks for the save of its answer, or for a new try when it has none.
fn finish(comptime TerminalErrors: type, comptime Value: type, state: *State, result: anytype) void {
    const progress = state.progress;
    state.is_calling = false;
    if (progress.stopping) return state.leave(.stopped);
    // The run pauses, and this step runs again in the next one.
    if (state.known.?.phase != .calls) return state.leave(.paused);
    const ending = value.write_answer(TerminalErrors, Value, result, progress.next_text(), progress.features) catch |err|
        return state.wait_for_retry(err);
    progress.finish(state, ending);
}

/// The saved answer. The first run reads it back too, so each run sees the same.
fn read_answer(comptime TerminalErrors: type, comptime Value: type, progress: *Progress, index: usize) (value.ReadError || error{SavedErrorUnknown})!((TerminalErrors || error{Stopped})!Value) {
    const saved = &progress.record.steps[index];
    if (saved.ending == .completed) return try progress.read_step(Value, index);
    const answer: (TerminalErrors || error{Stopped})!Value = value.terminal_error_named(TerminalErrors, saved.text.slice()) orelse return error.SavedErrorUnknown;
    return answer;
}

/// What a call gives when it goes well.
pub fn Payload(comptime WaitResult: type) type {
    return switch (@typeInfo(WaitResult)) {
        .error_union => |info| info.payload,
        else => WaitResult,
    };
}

//! One step of a run, as a thing to wait for.
const std = @import("std");
const stdx = @import("stdx");
const value = @import("value.zig");
const Progress = @import("progress.zig").Progress;

const Uuid = stdx.uuid.Uuid;

/// A step whose work is `Call`. Do not move it after its first poll.
pub fn Step(comptime TerminalErrors: type, comptime Call: type) type {
    return struct {
        const Self = @This();
        const Value = Payload(Call.WaitResult);

        pub const WaitResult = (TerminalErrors || error{Stopped})!Value;

        state: State,
        call: Call,

        pub fn wait_poll(step: *Self) ?WaitResult {
            switch (step.state.poll()) {
                .waits => return null,
                .stopped => return error.Stopped,
                .saved => |index| return read_answer(TerminalErrors, Value, &step.state, index),
                .calls => {
                    const result = step.call.wait_poll() orelse return null;
                    finish(TerminalErrors, Value, &step.state, result);
                    // A stopped step ends now. Each other one waits for the engine.
                    return if (step.state.phase == .stopped) error.Stopped else null;
                },
            }
        }

        /// The engine stops the run first, so the next polls end the step.
        pub fn wait_stop(step: *Self) void {
            std.debug.assert(step.state.progress.stopping);
            if (step.state.phase == .calls) step.call.wait_stop();
        }
    };
}

/// Where a step is, without the types of its work.
pub const State = struct {
    progress: *Progress,
    name: []const u8,
    id: ?Uuid,
    phase: enum { new, calls, saves, paused, stopped } = .new,

    pub const Next = union(enum) {
        waits,
        stopped,
        /// Poll the call.
        calls,
        /// The index of the saved answer.
        saved: usize,
    };

    fn poll(state: *State) Next {
        const progress = state.progress;
        // A call that runs gets its stop from `wait_stop`, and ends by itself.
        if (state.phase == .calls) return .calls;
        if (state.phase == .saves) {
            if (progress.take_saved()) |index| return .{ .saved = index };
        }
        if (progress.stopping) state.phase = .stopped;
        return switch (state.phase) {
            .new => state.begin(),
            .stopped => .stopped,
            .saves, .paused => .waits,
            .calls => unreachable,
        };
    }

    fn begin(state: *State) Next {
        switch (state.progress.begin_step(state.name, state.id)) {
            .saved => |index| return .{ .saved = index },
            .paused => state.phase = .paused,
            .fresh => {
                state.phase = .calls;
                return .calls;
            },
        }
        return .waits;
    }

    fn pause(state: *State, err: anyerror) void {
        state.phase = .paused;
        state.progress.pause_with(err);
    }
};

/// The call has ended: asks for the save of its answer, or pauses the run when it has none.
fn finish(comptime TerminalErrors: type, comptime Value: type, state: *State, result: anytype) void {
    const progress = state.progress;
    if (progress.stopping) {
        state.phase = .stopped;
        return;
    }
    const text = &progress.record.steps[progress.record.step_count].text;
    const ending = value.write_answer(TerminalErrors, Value, result, text, progress.features) catch |err| return state.pause(err);
    progress.end_step(ending);
    state.phase = .saves;
}

/// The saved answer. The first run reads it back too, so each run sees the same.
fn read_answer(comptime TerminalErrors: type, comptime Value: type, state: *State, index: usize) ?((TerminalErrors || error{Stopped})!Value) {
    const progress = state.progress;
    const saved = &progress.record.steps[index];
    if (saved.ending == .failed) {
        if (value.terminal_error_named(TerminalErrors, saved.text.slice())) |terminal_error| return terminal_error;
        state.pause(error.SavedErrorUnknown);
        return null;
    }
    return progress.read_step(Value, index) catch |err| {
        state.pause(err);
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

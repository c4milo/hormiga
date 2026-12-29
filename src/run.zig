//! What a workflow holds while it runs: `Run`, which makes its steps.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const step_module = @import("step.zig");
const Progress = @import("progress.zig").Progress;

const Step = step_module.Step;
const Uuid = stdx.uuid.Uuid;

/// `TerminalErrors` are the errors that are an answer, such as `error{NameTaken}`. The library saves
/// one like a result, and the workflow handles it or ends with it. Each other error of a step means
/// that there is no answer yet, so the library tries the step again later. The workflow never sees it.
pub fn Run(comptime TerminalErrors: type) type {
    comptime check_terminal_errors(TerminalErrors);
    return struct {
        const Self = @This();

        pub const TerminalError = TerminalErrors;
        /// What a step can give, and the return type's errors of a workflow with nothing but steps.
        /// `error.Stopped` says that the program stops the run, to go on later.
        pub const Error = TerminalErrors || error{Stopped};

        progress: *Progress,

        /// Waits for `call`, unless an earlier run has saved its result. `name` is unique in the workflow,
        /// has 64 bytes or fewer, and no slash. A step cannot start inside another one.
        ///
        /// Several steps can run at the same time. Wait for each one until it ends, and do not move it after its first
        /// poll. Each try starts with a copy of `call`, so keep the state of a try in `call` itself.
        pub fn step(run: *Self, name: []const u8, call: anytype) Step(TerminalErrors, @TypeOf(call)) {
            return .{ .state = .{ .progress = run.progress, .name = name, .id = null }, .new_call = call };
        }

        /// A step inside a loop: `name` and `item` together are unique in the workflow.
        pub fn step_for(run: *Self, name: []const u8, item: Uuid, call: anytype) Step(TerminalErrors, @TypeOf(call)) {
            return .{ .state = .{ .progress = run.progress, .name = name, .id = item }, .new_call = call };
        }

        /// A text that is the same each time that this step runs, and that no other step has. Give it to
        /// a service that takes idempotency keys. Only the call of a step may ask for it,
        /// and only inside `wait_poll` or `wait_stop`, because several steps can run. The text lives as long as that call.
        pub fn key(run: *Self) []const u8 {
            return run.progress.key();
        }

        /// The ID that the workflow was started with.
        pub fn id(run: *const Self) Uuid {
            return run.progress.record.id;
        }
    };
}

fn check_terminal_errors(comptime TerminalErrors: type) void {
    const info = @typeInfo(TerminalErrors);
    if (info != .error_set or info.error_set == null)
        @compileError("give Run the errors that are an answer, such as error{NameTaken}, or error{}");
    for (info.error_set.?) |terminal_error| {
        if (terminal_error.name.len > limits.error_name_bytes_max) @compileError("error." ++ terminal_error.name ++ " has a name that is too long to save");
        for ([_][]const u8{ "NotReady", "Stopped" }) |taken| {
            if (std.mem.eql(u8, terminal_error.name, taken)) @compileError("error." ++ taken ++ " is no terminal error: the library gives it a meaning");
        }
    }
}

//! What a workflow holds while it runs: `Run`, which makes its steps.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const step_module = @import("step.zig");
const Progress = @import("progress.zig").Progress;

const Step = step_module.Step;
const Uuid = stdx.uuid.Uuid;

/// `Refusals` are the errors that are an answer, such as `error{NameTaken}`. The library saves a
/// refusal like a result, and the workflow handles it or ends with it. Each other error of a step means
/// that there is no answer yet, so the library tries the step again later. The workflow never sees it.
pub fn Run(comptime Refusals: type) type {
    comptime check_refusals(Refusals);
    return struct {
        const Self = @This();

        pub const Refusal = Refusals;
        /// What a step can give, and the return type's errors of a workflow with nothing but steps.
        /// `error.Stopped` says that the program stops the run, to go on later.
        pub const Error = Refusals || error{Stopped};

        progress: *Progress,

        /// Waits for `call`, unless an earlier run has saved its result. `name` is unique in the workflow,
        /// has 64 bytes or fewer, and no slash. A step cannot start inside another one.
        pub fn step(run: *Self, name: []const u8, call: anytype) Step(Refusals, @TypeOf(call)) {
            return .{ .state = .{ .progress = run.progress, .name = name, .id = null }, .call = call };
        }

        /// A step inside a loop: `name` and `item` together are unique in the workflow.
        pub fn step_for(run: *Self, name: []const u8, item: Uuid, call: anytype) Step(Refusals, @TypeOf(call)) {
            return .{ .state = .{ .progress = run.progress, .name = name, .id = item }, .call = call };
        }

        /// A text that is the same each time that this step runs, and that no other step has. Give it to
        /// a service that takes idempotency keys. Only the call of a step may ask for it, and the text
        /// lives as long as that call.
        pub fn key(run: *Self) []const u8 {
            return run.progress.key();
        }

        /// The ID that the workflow was started with.
        pub fn id(run: *const Self) Uuid {
            return run.progress.record.id;
        }
    };
}

fn check_refusals(comptime Refusals: type) void {
    const info = @typeInfo(Refusals);
    if (info != .error_set or info.error_set == null)
        @compileError("give Run the errors that are an answer, such as error{NameTaken}, or error{}");
    for (info.error_set.?) |refusal| {
        if (refusal.name.len > limits.error_name_bytes_max) @compileError("error." ++ refusal.name ++ " has a name that is too long to save");
        for ([_][]const u8{ "NotReady", "Stopped" }) |taken| {
            if (std.mem.eql(u8, refusal.name, taken)) @compileError("error." ++ taken ++ " is no refusal: the library gives it a meaning");
        }
    }
}

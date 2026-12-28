//! What a program registers: a function with the kind and the version that the storage knows it by.
const std = @import("std");
const limits = @import("limits.zig");
const storage = @import("storage.zig");
const step_module = @import("step.zig");
const value = @import("value.zig");
const Progress = @import("progress.zig").Progress;

/// One run of a function, without its types.
pub const Job = struct {
    /// Of the size and the alignment that `calls` names. It holds the function's variables.
    memory: *anyopaque,
    calls: *const Calls,

    pub const Calls = struct {
        size: usize,
        alignment: usize,
        begin: *const fn (memory: *anyopaque, context: *anyopaque, progress: *Progress) value.ReadError!void,
        /// Null while the function waits. An error says that it has no answer yet.
        poll: *const fn (memory: *anyopaque, progress: *Progress, outcome: *storage.Json) ?anyerror!storage.Ending,
        stop: *const fn (memory: *anyopaque) void,
    };
};

/// `function` takes a pointer to the program's context, a `*Run(...)` and an input, and gives a thing to
/// wait for, as each function does that oruga translates. Change `version` with each change that a
/// workflow in the middle cannot take, and keep the old function registered until none of its version
/// is left.
pub fn Workflow(comptime kind_name: []const u8, comptime version_number: u32, comptime function: anytype) type {
    const info = @typeInfo(@TypeOf(function)).@"fn";
    comptime check_function(kind_name, info);
    return struct {
        const Self = @This();

        pub const kind = kind_name;
        pub const version = version_number;
        pub const Context = info.params[0].type.?;
        pub const Run = @typeInfo(info.params[1].type.?).pointer.child;
        pub const Input = info.params[2].type.?;
        pub const Call = info.return_type.?;
        pub const Result = step_module.Payload(Call.WaitResult);

        pub const calls: Job.Calls = .{
            .size = @sizeOf(Self),
            .alignment = @alignOf(Self),
            .begin = begin,
            .poll = poll,
            .stop = stop,
        };

        run: Run,
        call: Call,

        fn begin(memory: *anyopaque, context: *anyopaque, progress: *Progress) value.ReadError!void {
            const self: *Self = @ptrCast(@alignCast(memory));
            const input = try progress.read_input(Input);
            self.run = .{ .progress = progress };
            self.call = function(@ptrCast(@alignCast(context)), &self.run, input);
        }

        fn poll(memory: *anyopaque, progress: *Progress, outcome: *storage.Json) ?anyerror!storage.Ending {
            const self: *Self = @ptrCast(@alignCast(memory));
            const result = self.call.wait_poll() orelse return null;
            return value.write_answer(Run.TerminalError, Result, result, outcome, progress.features);
        }

        fn stop(memory: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(memory));
            self.call.wait_stop();
        }
    };
}

fn check_function(comptime kind: []const u8, comptime info: std.builtin.Type.Fn) void {
    if (kind.len == 0 or kind.len > limits.kind_bytes_max) @compileError("the kind '" ++ kind ++ "' is empty or too long");
    if (std.mem.findScalar(u8, kind, '/') != null) @compileError("the kind '" ++ kind ++ "' has a slash, which separates the parts of a key");
    if (info.params.len != 3) @compileError("the workflow '" ++ kind ++ "' must take a context, a run and an input");
    for (info.params[0..2]) |param| {
        const T = param.type orelse @compileError("the workflow '" ++ kind ++ "' must name the type of each parameter");
        if (@typeInfo(T) != .pointer or @typeInfo(T).pointer.size != .one or @typeInfo(T).pointer.is_const)
            @compileError("the workflow '" ++ kind ++ "' must take pointers to its context and its run");
    }
}

//! Whether a workflow has ended, and with what, in the types of the program.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const storage = @import("storage.zig");
const value = @import("value.zig");

pub fn Status(comptime Workflow: type) type {
    return union(enum) {
        /// No workflow has this kind and ID.
        not_found,
        /// It has not ended. It can wait for a new try, or for a process to claim it.
        running,
        done: Workflow.Result,
        /// The final error that ended it.
        refused: Workflow.Run.Refusal,
    };
}

/// The call `Engine.status`.
pub fn FindStatus(comptime Storage: type, comptime Workflow: type) type {
    return struct {
        call: storage.Pending(Storage, "find_status"),
        strings: *[limits.json_bytes_max]u8,
        features: stdx.platform.CpuFeatures,

        pub const WaitResult = (Storage.Error || value.ReadError)!Status(Workflow);

        pub fn wait_poll(pending: *@This()) ?WaitResult {
            const answer = pending.call.wait_poll() orelse return null;
            const found = answer catch |err| return err;
            return switch (found) {
                .not_found => .not_found,
                .running => .running,
                .ended => |*outcome| read(Workflow, outcome, pending.strings, pending.features),
            };
        }

        pub fn wait_stop(pending: *@This()) void {
            pending.call.wait_stop();
        }
    };
}

fn read(comptime Workflow: type, outcome: *const storage.Outcome, strings: *[limits.json_bytes_max]u8, features: stdx.platform.CpuFeatures) value.ReadError!Status(Workflow) {
    const text = outcome.text.slice();
    return switch (outcome.ending) {
        .done => .{ .done = try value.read(Workflow.Result, text, strings, features) },
        // A changed function can lack an error that an older version of it gave.
        .refused => .{ .refused = value.refusal_named(Workflow.Run.Refusal, text) orelse return error.SavedValueUnreadable },
    };
}

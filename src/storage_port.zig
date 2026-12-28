//! The calls of a storage behind plain functions, so the rules of the engine know no storage's types.
const std = @import("std");
const storage = @import("storage.zig");

/// One kind of call, one at a time.
pub fn Port(comptime Request: type, comptime Answer: type) type {
    return struct {
        const Self = @This();

        memory: *anyopaque,
        begin_call: *const fn (memory: *anyopaque, request: Request) void,
        poll_call: *const fn (memory: *anyopaque) ?anyerror!Answer,
        /// Null for a call that ends soon by itself.
        stop_call: ?*const fn (memory: *anyopaque) void = null,
        is_busy: bool = false,
        is_stopping: bool = false,

        pub fn begin(port: *Self, request: Request) void {
            std.debug.assert(!port.is_busy);
            port.begin_call(port.memory, request);
            port.is_busy = true;
            port.is_stopping = false;
        }

        /// Asks the call to end early. Poll on until it gives an answer.
        pub fn stop(port: *Self) void {
            if (!port.is_busy or port.is_stopping) return;
            port.stop_call.?(port.memory);
            port.is_stopping = true;
        }

        pub fn poll(port: *Self) ?anyerror!Answer {
            std.debug.assert(port.is_busy);
            const answer = port.poll_call(port.memory) orelse return null;
            port.is_busy = false;
            return answer;
        }
    };
}

pub const ClaimArguments = struct { storage.ClaimRequest, *storage.Record };
/// The lease, and its new end.
pub const RenewLease = struct { storage.Lease, u64 };
/// The time before which an abandoned workflow was due.
pub const FindAbandoned = struct { u64 };

pub const Write = struct {
    lease: storage.Lease,
    what: union(enum) {
        save_step: storage.Step,
        retry: storage.Retry,
        end: storage.End,
    },
};

/// The memory of the calls `name` of `Storage`. `Request` holds the arguments.
pub fn Call(comptime Storage: type, comptime name: []const u8, comptime Request: type, comptime Answer: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        pending: storage.Pending(Storage, name) = undefined,

        pub fn port(self: *Self) Port(Request, Answer) {
            return .{ .memory = self, .begin_call = begin, .poll_call = poll, .stop_call = stop };
        }

        fn begin(memory: *anyopaque, request: Request) void {
            const self: *Self = @ptrCast(@alignCast(memory));
            self.pending = @call(.auto, @field(Storage, name), .{self.storage} ++ request);
        }

        fn poll(memory: *anyopaque) ?anyerror!Answer {
            const self: *Self = @ptrCast(@alignCast(memory));
            return self.pending.wait_poll() orelse return null;
        }

        fn stop(memory: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(memory));
            self.pending.wait_stop();
        }
    };
}

/// The memory of the writes of `Storage` that end a step or a run. No two of them run at once.
pub fn WriteCall(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        pending: union(enum) {
            save_step: storage.Pending(Storage, "save_step"),
            retry: storage.Pending(Storage, "retry"),
            end: storage.Pending(Storage, "end"),
        } = undefined,

        pub fn port(self: *Self) Port(Write, storage.Saved) {
            return .{ .memory = self, .begin_call = begin, .poll_call = poll };
        }

        fn begin(memory: *anyopaque, write: Write) void {
            const self: *Self = @ptrCast(@alignCast(memory));
            self.pending = switch (write.what) {
                .save_step => |step| .{ .save_step = self.storage.save_step(write.lease, step) },
                .retry => |next_try| .{ .retry = self.storage.retry(write.lease, next_try) },
                .end => |end| .{ .end = self.storage.end(write.lease, end) },
            };
        }

        fn poll(memory: *anyopaque) ?anyerror!storage.Saved {
            const self: *Self = @ptrCast(@alignCast(memory));
            return switch (self.pending) {
                .save_step => |*pending| pending.wait_poll() orelse return null,
                inline else => |*pending| as_saved(pending.wait_poll() orelse return null),
            };
        }
    };
}

fn as_saved(answer: anyerror!storage.LeaseStatus) anyerror!storage.Saved {
    return switch (try answer) {
        .held => .saved,
        .lost => .lost,
    };
}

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
        is_busy: bool = false,

        pub fn begin(port: *Self, request: Request) void {
            std.debug.assert(!port.is_busy);
            port.begin_call(port.memory, request);
            port.is_busy = true;
        }

        pub fn poll(port: *Self) ?anyerror!Answer {
            std.debug.assert(port.is_busy);
            const answer = port.poll_call(port.memory) orelse return null;
            port.is_busy = false;
            return answer;
        }
    };
}

pub const Take = struct { storage.Look, *storage.Record };
/// The lease, and its new end.
pub const Keep = struct { storage.Lease, u64 };
/// The time before which an abandoned workflow was due.
pub const FindAbandoned = struct { u64 };

pub const Write = struct {
    lease: storage.Lease,
    what: union(enum) {
        save_step: storage.Step,
        try_later: storage.Later,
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
            return .{ .memory = self, .begin_call = begin, .poll_call = poll };
        }

        fn begin(memory: *anyopaque, request: Request) void {
            const self: *Self = @ptrCast(@alignCast(memory));
            self.pending = @call(.auto, @field(Storage, name), .{self.storage} ++ request);
        }

        fn poll(memory: *anyopaque) ?anyerror!Answer {
            const self: *Self = @ptrCast(@alignCast(memory));
            return self.pending.wait_poll() orelse return null;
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
            try_later: storage.Pending(Storage, "try_later"),
            end: storage.Pending(Storage, "end"),
        } = undefined,

        pub fn port(self: *Self) Port(Write, storage.Saved) {
            return .{ .memory = self, .begin_call = begin, .poll_call = poll };
        }

        fn begin(memory: *anyopaque, write: Write) void {
            const self: *Self = @ptrCast(@alignCast(memory));
            self.pending = switch (write.what) {
                .save_step => |step| .{ .save_step = self.storage.save_step(write.lease, step) },
                .try_later => |later| .{ .try_later = self.storage.try_later(write.lease, later) },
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

fn as_saved(answer: anyerror!storage.Held) anyerror!storage.Saved {
    return switch (try answer) {
        .held => .saved,
        .lost => .lost,
    };
}

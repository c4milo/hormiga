//! Waits for several calls at the same time.
const std = @import("std");

/// What a function gives when it is called without `await`.
pub fn Call(comptime function: anytype) type {
    return @typeInfo(@TypeOf(function)).@"fn".return_type.?;
}

/// Waits until each call has ended, also after one failed. Then it gives the first error in the order of `calls`.
/// `calls` must stay where they are until then.
pub fn all(calls: anytype) All(std.meta.Elem(@TypeOf(calls))) {
    std.debug.assert(calls.len <= calls_max);
    return .{ .calls = calls };
}

pub const calls_max = 255;

fn first_error(results: anytype) @TypeOf(results[0].?) {
    for (results) |result| try result.?;
}

fn All(comptime EachCall: type) type {
    const EachResult = EachCall.WaitResult;
    return struct {
        const Self = @This();

        calls: []EachCall,
        results: [calls_max]?EachResult = @splat(null),

        pub const WaitResult = EachResult;

        pub fn wait_poll(self: *Self) ?WaitResult {
            const results = self.results[0..self.calls.len];
            var ended: usize = 0;
            for (self.calls, results) |*call, *result| {
                result.* = result.* orelse call.wait_poll();
                ended += @intFromBool(result.* != null);
            }
            return if (ended == results.len) first_error(results) else null;
        }

        pub fn wait_stop(self: *Self) void {
            for (self.calls, self.results[0..self.calls.len]) |*call, *result| {
                if (result.* == null) call.wait_stop();
            }
        }
    };
}

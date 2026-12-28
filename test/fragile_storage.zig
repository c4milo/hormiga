//! A storage whose calls can take long, end the process, or fail, before or after their work.
const std = @import("std");
const hormiga = @import("hormiga");
const world_module = @import("world");

const World = world_module.World;
const storage = hormiga.storage;

pub const Operation = enum { start, claim, save_step, retry, renew_lease, end, find_abandoned, find_status };

pub fn FragileStorage(comptime Inner: type) type {
    return struct {
        const Self = @This();

        inner: *Inner,
        world: *World,
        /// How long each call takes, on the clock of the world. The work is done at the end of it.
        delays_ms: std.enums.EnumArray(Operation, u64) = .initFill(0),
        calls: std.enums.EnumArray(Operation, u32) = .initFill(0),
        /// From the last `ClaimRequest`.
        resume_scan: bool = false,

        pub const Error = Inner.Error || error{ConnectionLost};

        pub fn start(self: *Self, new: storage.StartRequest) Call(.start, storage.Started) {
            return .{ .storage = self, .call = self.inner.start(new) };
        }

        pub fn claim(self: *Self, request: storage.ClaimRequest, record: *storage.Record) Call(.claim, storage.Claimed) {
            self.resume_scan = request.resume_scan;
            return .{ .storage = self, .call = self.inner.claim(request, record) };
        }

        pub fn save_step(self: *Self, lease: storage.Lease, step: storage.Step) Call(.save_step, storage.Saved) {
            return .{ .storage = self, .call = self.inner.save_step(lease, step) };
        }

        pub fn retry(self: *Self, lease: storage.Lease, next_try: storage.Retry) Call(.retry, storage.LeaseStatus) {
            return .{ .storage = self, .call = self.inner.retry(lease, next_try) };
        }

        pub fn renew_lease(self: *Self, lease: storage.Lease, until_ms: u64) Call(.renew_lease, storage.LeaseStatus) {
            return .{ .storage = self, .call = self.inner.renew_lease(lease, until_ms) };
        }

        pub fn end(self: *Self, lease: storage.Lease, ended: storage.End) Call(.end, storage.LeaseStatus) {
            return .{ .storage = self, .call = self.inner.end(lease, ended) };
        }

        pub fn find_abandoned(self: *Self, due_before_ms: u64) Call(.find_abandoned, ?storage.Abandoned) {
            return .{ .storage = self, .call = self.inner.find_abandoned(due_before_ms) };
        }

        pub fn find_status(self: *Self, wanted: storage.StatusRequest) Call(.find_status, storage.Status) {
            return .{ .storage = self, .call = self.inner.find_status(wanted) };
        }

        fn Call(comptime operation: Operation, comptime Answer: type) type {
            return struct {
                storage: *Self,
                call: storage.Pending(Inner, @tagName(operation)),
                state: enum { new, sent, answered, ended } = .new,
                answer_at_ms: u64 = 0,
                answer: WaitResult = undefined,

                pub const WaitResult = Error!Answer;

                /// The first poll sends the call. A later one has the answer.
                pub fn wait_poll(self: *@This()) ?WaitResult {
                    const world = self.storage.world;
                    switch (self.state) {
                        .new => return self.send(),
                        .sent => {
                            if (world.now_ms < self.answer_at_ms) return null;
                            self.answer = self.call.wait_poll() orelse return null;
                            self.state = .answered;
                        },
                        .answered => {},
                        .ended => @panic("a call was polled after its end"),
                    }
                    switch (world.fuse.pass()) {
                        .ends => return null,
                        .fails => self.answer = error.ConnectionLost,
                        .goes_on => {},
                    }
                    self.state = .ended;
                    return self.answer;
                }

                fn send(self: *@This()) ?WaitResult {
                    const world = self.storage.world;
                    self.storage.calls.getPtr(operation).* += 1;
                    switch (world.fuse.pass()) {
                        .ends => return null,
                        .fails => {
                            self.state = .ended;
                            return error.ConnectionLost;
                        },
                        .goes_on => {},
                    }
                    self.state = .sent;
                    self.answer_at_ms = world.now_ms + self.storage.delays_ms.get(operation);
                    return null;
                }

                pub fn wait_stop(self: *@This()) void {
                    self.call.wait_stop();
                }
            };
        }
    };
}

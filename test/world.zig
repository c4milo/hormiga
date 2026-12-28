//! What the workflows of the tests act on: a shop with a few services, a clock, and a fuse that ends the
//! process at a chosen point.
const std = @import("std");
const hormiga = @import("hormiga");

pub const Uuid = hormiga.Uuid;

/// Counts the points at which a process can end. A storage call and a service call have two points each:
/// before the work, and after it but before anyone hears the answer.
pub const Fuse = struct {
    /// The points that are left. Null is a process that does not end.
    left: ?u32 = null,
    /// True for a storage whose call fails there, in place of a process that ends.
    only_fails: bool = false,
    /// True for a storage that goes on to fail.
    stays_burnt: bool = false,
    is_burnt: bool = false,
    passed: u32 = 0,

    pub const Point = enum { goes_on, ends, fails };

    pub fn pass(fuse: *Fuse) Point {
        if (fuse.is_burnt) return if (!fuse.only_fails) .ends else if (fuse.stays_burnt) .fails else .goes_on;
        fuse.passed += 1;
        const left = fuse.left orelse return .goes_on;
        if (left > 0) {
            fuse.left = left - 1;
            return .goes_on;
        }
        fuse.is_burnt = true;
        return if (fuse.only_fails) .fails else .ends;
    }
};

const Key = hormiga.storage.Bounded(hormiga.limits.key_bytes_max);

/// What the outside services did for one key.
const Effect = struct { key: Key, amount: u32 };

pub const Answer = enum { works, not_ready, no_answer, hangs };

pub const ServiceError = error{ NotReady, ConnectionLost, CardDeclined, Stopped };

pub const World = struct {
    now_ms: u64 = 1_000_000,
    fuse: Fuse = .{},
    effects: [200]Effect = undefined,
    effect_count: usize = 0,
    /// Another number at each quote, so a run that loses a saved result goes another way.
    quotes: u32 = 0,
    /// What each service answers.
    answer: Answer = .works,
    /// What each service answers after the first call.
    later_answer: ?Answer = null,
    calls: u32 = 0,
    /// The end of the key that the bank always declines.
    declined: ?[]const u8 = null,
    events: std.enums.EnumArray(hormiga.Event.Name, u32) = .initFill(0),
    last_wait_ms: u64 = 0,
    last_attempts: u32 = 0,
    last_error: hormiga.storage.ErrorName = .{},

    pub fn observe(world: *World, event: *const hormiga.Event) void {
        world.events.getPtr(event.name).* += 1;
        world.last_error = .cut(event.error_name);
        if (event.name != .retry_scheduled) return;
        world.last_wait_ms = event.retry_delay_ms;
        world.last_attempts = event.failed_attempts;
    }

    /// The price of an order. It gives another one each time.
    pub fn quote(world: *World) Quote {
        return .{ .world = world };
    }

    /// Does the work that `key` names. A second call with one key must ask for the same amount.
    pub fn act(world: *World, run: anytype, amount: u32) Act(@TypeOf(run)) {
        return .{ .world = world, .run = run, .amount = amount };
    }

    fn is_declined(world: *const World, key: []const u8) bool {
        return std.mem.endsWith(u8, key, world.declined orelse return false);
    }

    fn next_answer(world: *World) Answer {
        world.calls += 1;
        if (world.calls > 1) world.answer = world.later_answer orelse world.answer;
        return world.answer;
    }

    fn apply(world: *World, key: []const u8, amount: u32) void {
        if (world.find(key)) |effect| {
            return std.debug.assert(effect.amount == amount);
        }
        world.effects[world.effect_count] = .{ .key = Key.from(key).?, .amount = amount };
        world.effect_count += 1;
    }

    fn find(world: *World, key: []const u8) ?*Effect {
        for (world.effects[0..world.effect_count]) |*effect| {
            if (std.mem.eql(u8, effect.key.slice(), key)) return effect;
        }
        return null;
    }

    /// The amount of the one effect whose key ends with `name`.
    pub fn amount_of(world: *World, name: []const u8) ?u32 {
        for (world.effects[0..world.effect_count]) |*effect| {
            if (std.mem.endsWith(u8, effect.key.slice(), name)) return effect.amount;
        }
        return null;
    }
};

const Quote = struct {
    world: *World,
    price: ?u32 = null,

    pub const WaitResult = ServiceError!u32;

    pub fn wait_poll(quote: *Quote) ?WaitResult {
        if (quote.price) |price| return price;
        if (quote.world.fuse.pass() == .ends) return null;
        quote.world.quotes += 1;
        quote.price = 100 + quote.world.quotes;
        return null;
    }

    pub fn wait_stop(_: *Quote) void {}
};

fn Act(comptime RunPointer: type) type {
    return struct {
        world: *World,
        run: RunPointer,
        amount: u32,
        state: enum { new, sent, hangs, stopped } = .new,

        pub const WaitResult = ServiceError!void;

        /// The first poll sends the call, and the second one has the answer.
        pub fn wait_poll(self: *@This()) ?WaitResult {
            switch (self.state) {
                .stopped => return error.Stopped,
                .hangs => return null,
                .sent => return if (self.world.fuse.pass() == .ends) null else {},
                .new => {},
            }
            if (self.world.fuse.pass() == .ends) return null;
            if (self.world.is_declined(self.run.key())) return error.CardDeclined;
            switch (self.world.next_answer()) {
                .works => self.world.apply(self.run.key(), self.amount),
                .not_ready => return error.NotReady,
                .no_answer => return error.ConnectionLost,
                .hangs => {
                    self.state = .hangs;
                    return null;
                },
            }
            self.state = .sent;
            return null;
        }

        pub fn wait_stop(self: *@This()) void {
            self.state = .stopped;
        }
    };
}

//! What the workflows of the tests act on: a shop with a few services, a clock, and a fuse that ends the
//! process at a chosen point.
const std = @import("std");
const hormiga = @import("hormiga");
const all_module = @import("all.zig");

pub const Uuid = hormiga.Uuid;
pub const all = all_module.all;
pub const all_max = all_module.calls_max;
pub const Call = all_module.Call;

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

/// A call that takes long.
const Slow = struct { key: []const u8, until_ms: u64 };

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
    /// The end of the key that gets no answer.
    unanswered: ?[]const u8 = null,
    slow: ?Slow = null,
    /// A call that was told to stop ends at this time.
    stop_at_ms: u64 = 0,
    /// The calls that were sent and have not ended, and the most of them at once.
    running: u32 = 0,
    running_max: u32 = 0,
    events: std.enums.EnumArray(hormiga.Event.Name, u32) = .initFill(0),
    last_wait_ms: u64 = 0,
    /// When the next try comes, as the last event of a try says.
    next_try_ms: u64 = 0,
    last_attempts: u32 = 0,
    last_error: hormiga.storage.ErrorName = .{},
    /// The ID of the step in the last event, if it has one.
    last_step: ?Uuid = null,

    pub fn observe(world: *World, event: *const hormiga.Event) void {
        world.events.getPtr(event.name).* += 1;
        world.last_error = .cut(event.error_name);
        world.last_step = event.step_id;
        if (event.name != .retry_scheduled) return;
        world.last_wait_ms = event.retry_delay_ms;
        world.next_try_ms = world.now_ms + event.retry_delay_ms;
        world.last_attempts = event.failed_attempts;
    }

    /// The price of an order. It gives another one each time.
    pub fn quote(world: *World) Quote {
        return .{ .world = world };
    }

    /// Does the work that `key` names. A second call with one key must ask for the same amount.
    pub fn act(world: *World, run: anytype, amount: u32) Act(@TypeOf(run)) {
        return .{ .run = run, .request = .{ .world = world, .amount = amount } };
    }

    fn is_declined(world: *const World, key: []const u8) bool {
        return ends_with(key, world.declined);
    }

    fn is_unanswered(world: *const World, key: []const u8) bool {
        return ends_with(key, world.unanswered);
    }

    fn is_slow(world: *const World, key: []const u8) bool {
        const slow = world.slow orelse return false;
        return world.now_ms < slow.until_ms and std.mem.endsWith(u8, key, slow.key);
    }

    /// Gives false for a call that never gets an answer.
    fn send(world: *World, key: []const u8, amount: u32) ServiceError!bool {
        if (world.is_declined(key)) return error.CardDeclined;
        switch (world.next_answer(key)) {
            .works => world.apply(key, amount),
            .not_ready => return error.NotReady,
            .no_answer => if (!world.is_slow(key)) return error.ConnectionLost,
            .hangs => return false,
        }
        world.running += 1;
        world.running_max = @max(world.running_max, world.running);
        return true;
    }

    /// False while the call has no answer.
    fn end_call(world: *World, key: []const u8) bool {
        if (world.is_slow(key) or world.fuse.pass() == .ends) return false;
        world.running -= 1;
        return true;
    }

    fn next_answer(world: *World, key: []const u8) Answer {
        world.calls += 1;
        if (world.is_unanswered(key)) return .no_answer;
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

fn ends_with(key: []const u8, end: ?[]const u8) bool {
    return std.mem.endsWith(u8, key, end orelse return false);
}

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
        run: RunPointer,
        request: Request,

        pub const WaitResult = ServiceError!void;

        pub fn wait_poll(act: *@This()) ?WaitResult {
            const result = act.request.poll(act.run.key()) orelse return null;
            act.request.state = .ended;
            return result;
        }

        pub fn wait_stop(act: *@This()) void {
            if (act.request.state == .sent) act.request.world.running -= 1;
            act.request.state = .stopped;
        }
    };
}

/// The first poll sends it, and the second one has the answer.
const Request = struct {
    world: *World,
    amount: u32,
    state: enum { new, sent, hangs, ended, stopped } = .new,

    fn poll(request: *Request, key: []const u8) ?ServiceError!void {
        const world = request.world;
        switch (request.state) {
            // A new try needs a new call.
            .ended => unreachable,
            .stopped => return if (world.now_ms < world.stop_at_ms) null else error.Stopped,
            .hangs => return null,
            .sent => return if (!world.end_call(key)) null else if (world.is_unanswered(key)) error.ConnectionLost else {},
            .new => {},
        }
        if (world.fuse.pass() == .ends) return null;
        const is_answered = world.send(key, request.amount) catch |err| return err;
        request.state = if (is_answered) .sent else .hangs;
        return null;
    }
};

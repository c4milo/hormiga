//! A shop whose bank and whose post answer one poll after the call. They stand for calls over a network.
const std = @import("std");
const hormiga = @import("hormiga");

/// A declined card is an answer, which hormiga saves. Each other error means that there is no answer
/// yet, so hormiga tries the step again later.
pub const Run = hormiga.Run(error{CardDeclined});
pub const Error = Run.Error || error{NoAnswer};

const cents_for_book = 1_200;

/// What the workflow works with. hormiga gives it to each run.
pub const Shop = struct {
    out: *std.Io.Writer,
    post_answers: bool = false,
    is_done: bool = false,
    /// Whether the bank has a call without an answer. The first program crashes there.
    is_charging: bool = false,

    pub fn find_price(shop: *Shop, run: *Run, books: u32) Call {
        return .{ .shop = shop, .run = run, .work = .{ .find_price = books } };
    }

    pub fn charge(shop: *Shop, run: *Run, cents: u32) Call {
        return .{ .shop = shop, .run = run, .work = .{ .charge = cents } };
    }

    pub fn send(shop: *Shop, run: *Run, customer: []const u8) Call {
        return .{ .shop = shop, .run = run, .work = .{ .send = customer } };
    }

    /// Hears what happens. A real program writes a log line and counts a metric.
    pub fn observe(shop: *Shop, event: *const hormiga.Event) void {
        switch (event.name) {
            .step_completed => shop.print("  saved \"{s}\"\n", .{event.step}),
            .retry_scheduled => shop.print("  \"{s}\" got {s}, and is tried again later\n", .{ event.step, event.error_name }),
            .completed => shop.is_done = true,
            else => {},
        }
    }

    pub fn print(shop: *Shop, comptime format: []const u8, arguments: anytype) void {
        shop.out.print(format, arguments) catch @panic("cannot print");
    }
};

/// A thing to wait for. The first poll sends the call, and the second one has the answer.
const Call = struct {
    shop: *Shop,
    run: *Run,
    work: union(enum) { find_price: u32, charge: u32, send: []const u8 },
    is_sent: bool = false,

    pub const WaitResult = Error!u32;
    /// For steps in parallel: this call does not wait for the result of another call.
    pub const waits_for_promise = false;

    pub fn wait_poll(call: *Call) ?WaitResult {
        if (call.is_sent) return call.answer();
        call.is_sent = true;
        // The key is the same each time that this step runs, so the bank takes the money once.
        switch (call.work) {
            .find_price => |books| call.shop.print("ask for the price of {d} books\n", .{books}),
            .charge => |cents| {
                call.shop.is_charging = true;
                call.shop.print("ask the bank for {d} cents, key {s}\n", .{ cents, call.run.key() });
            },
            .send => |customer| call.shop.print("ask the post to send the parcel to {s}\n", .{customer}),
        }
        return null;
    }

    fn answer(call: *Call) WaitResult {
        switch (call.work) {
            .find_price => |books| return books * cents_for_book,
            .charge => |cents| return cents,
            .send => {},
        }
        defer call.shop.post_answers = true;
        return if (call.shop.post_answers) 0 else error.NoAnswer;
    }

    pub fn wait_stop(_: *Call) void {}
};

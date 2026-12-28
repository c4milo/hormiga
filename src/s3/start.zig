//! The start of a workflow, and the read of how it ended.
const std = @import("std");
const hormiga = @import("hormiga");
const limits = @import("limits.zig");
const keys = @import("keys.zig");
const document_module = @import("document.zig");
const exchange_module = @import("exchange.zig");

const Error = exchange_module.Error;
const Exchange = exchange_module.Exchange;
const storage = hormiga.storage;

/// Marks the workflow as unfinished, and then writes it. In the other order, a process that ends between the two would
/// leave a workflow that no process finds.
pub const Start = struct {
    pub const Answer = storage.Started;

    new: storage.New,
    name: keys.Name,
    write_id: hormiga.Uuid,
    tries: u32 = 0,
    sent: enum { get, put_mark, put } = .get,

    pub fn begin(start: *Start, exchange: *Exchange) void {
        start.sent = .get;
        exchange.get(&start.name, start.new.now_ms);
    }

    pub fn go_on(start: *Start, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        switch (answer) {
            .refused => return error.StoreRefused,
            .unavailable => return start.try_again(exchange),
            else => {},
        }
        switch (start.sent) {
            .get => {
                if (answer == .done) return try start.started(exchange);
                // The object is larger than any that hormiga writes, but it is there.
                if (answer == .too_large) return .exists;
                start.sent = .put_mark;
                exchange.put_mark(&start.name, start.new.now_ms);
            },
            .put_mark => {
                if (answer != .done) return error.StoreRefused;
                try start.put(exchange);
            },
            .put => return if (answer == .done) .started else start.try_again(exchange),
        }
        return null;
    }

    fn try_again(start: *Start, exchange: *Exchange) Error!?Answer {
        start.tries += 1;
        if (start.tries == limits.tries_max) return error.StoreUnavailable;
        start.begin(exchange);
        return null;
    }

    /// The object is there. It is from this start when its answer was lost.
    fn started(start: *const Start, exchange: *Exchange) Error!Answer {
        var strings: document_module.Strings = undefined;
        const head = try exchange.document.read_head(exchange.received().len, &strings, exchange.store.features());
        return if (std.mem.eql(u8, head.write_id, &start.write_id.write_text())) .started else .exists;
    }

    fn put(start: *Start, exchange: *Exchange) Error!void {
        const new = &start.new;
        const write_id = start.write_id.write_text();
        exchange.document.clear();
        try exchange_module.check_write(exchange.document.write_head(&.{
            .version = new.version,
            .fence = 0,
            .due_ms = new.now_ms,
            .waits = 0,
            .attempts = 0,
            .last_step_ms = new.now_ms,
            .last_error = "",
            .ending = null,
            .outcome = "",
            .input = new.input,
            .write_id = &write_id,
        }, exchange.store.features()));
        start.sent = .put;
        exchange.put(&start.name, .absent, new.now_ms);
    }
};

pub const FindStatus = struct {
    pub const Answer = storage.Status;

    name: keys.Name,
    now_ms: u64,

    pub fn begin(find: *FindStatus, exchange: *Exchange) void {
        exchange.get(&find.name, find.now_ms);
    }

    pub fn go_on(_: *FindStatus, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        switch (answer) {
            .done => {},
            .absent => return .absent,
            .unavailable => return error.StoreUnavailable,
            .too_large => return error.Malformed,
            .conflict, .refused => return error.StoreRefused,
        }
        var strings: document_module.Strings = undefined;
        const head = try exchange.document.read_head(exchange.received().len, &strings, exchange.store.features());
        const ending = head.ending orelse return .unfinished;
        return .{ .ended = .{ .ending = ending, .text = storage.Json.from(head.outcome).? } };
    }
};

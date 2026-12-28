//! The looks through the unfinished workflows. A look lists their marks, and reads the object of each one.
const std = @import("std");
const hormiga = @import("hormiga");
const limits = @import("limits.zig");
const keys = @import("keys.zig");
const document_module = @import("document.zig");
const exchange_module = @import("exchange.zig");

const Error = exchange_module.Error;
const Exchange = exchange_module.Exchange;
const Head = document_module.Head;
const Name = keys.Name;
const storage = hormiga.storage;

/// One pass through all marks, in the order of their keys. It starts after the workflow that was taken last. After the last
/// mark it goes on with the first one, and it ends where it started. So a workflow that is often due does not hold up the
/// others. A round can take several looks, so the storage keeps it.
pub const Round = struct {
    /// The next mark comes after this key. Empty for the first mark.
    after: keys.Key = .{},
    /// Where the round started.
    first: keys.Key = .{},
    is_past_end: bool = false,
    /// The earliest time at which a workflow of this round is due.
    next_due_ms: ?u64 = null,

    /// Makes the round go through each mark again, from where it is.
    pub fn restart(round: *Round) void {
        round.first = round.after;
        round.is_past_end = false;
        round.next_due_ms = null;
    }

    fn is_over_at(round: *const Round, key: []const u8) bool {
        return round.is_past_end and std.mem.lessThan(u8, round.first.slice(), key);
    }
};

/// Takes the first workflow that is due.
pub const Take = struct {
    pub const Answer = storage.Taken;

    look: storage.Look,
    record: *storage.Record,
    write_id: hormiga.Uuid,
    round: *Round,
    requests: u32 = 0,
    /// The workflow that the look reads or writes now.
    name: Name = undefined,
    tries: u32 = 0,
    sent: enum { list, get, put, delete_mark } = .list,

    pub fn begin(take: *Take, exchange: *Exchange) void {
        take.list(exchange);
    }

    pub fn go_on(take: *Take, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        switch (take.sent) {
            .list => {
                try check_list(answer);
                try exchange.read_page();
                return take.next(exchange);
            },
            .get => return switch (answer) {
                .done => take.examine(exchange),
                // Its start is between its two writes, or ended there.
                .absent => take.next(exchange),
                .unavailable, .too_large, .conflict, .refused => exchange_module.error_of(answer),
            },
            .put => switch (answer) {
                .done => return take.taken(),
                .refused => return error.StoreRefused,
                // Another process was first, or this one was and its answer is lost. Read the object again to know which.
                .absent, .conflict, .unavailable, .too_large => {
                    try exchange_module.count_try(&take.tries);
                    take.get(exchange);
                    return null;
                },
            },
            // A mark that stays costs a read in each round, so report it.
            .delete_mark => return if (answer == .refused) error.StoreRefused else take.next(exchange),
        }
    }

    fn list(take: *Take, exchange: *Exchange) void {
        take.sent = .list;
        take.requests += 1;
        exchange.list(take.round.after.slice(), take.look.now_ms);
    }

    fn get(take: *Take, exchange: *Exchange) void {
        take.sent = .get;
        take.requests += 1;
        exchange.get(&take.name, take.look.now_ms);
    }

    /// Goes to the next mark of a kind that this process knows.
    fn next(take: *Take, exchange: *Exchange) ?Answer {
        const round = take.round;
        for (0..limits.page_keys_max) |_| {
            if (take.requests >= limits.take_requests_max) return take.look_again();
            const name = exchange.page.next() orelse break;
            var buffer: keys.Buffer = undefined;
            const key = keys.unfinished(&buffer, exchange.store.prefix, name);
            if (round.is_over_at(key)) return take.end_round();
            // The round goes on after it, also when the store gives an error for it.
            round.after.set(key);
            if (!take.is_known(name.kind.slice(), null)) continue;
            take.name = name.*;
            take.tries = 0;
            take.get(exchange);
            return null;
        }
        return take.next_page(exchange);
    }

    fn next_page(take: *Take, exchange: *Exchange) ?Answer {
        const round = take.round;
        if (exchange.page.has_more) {
            round.after = exchange.page.last;
        } else {
            if (round.is_past_end or round.first.len == 0) return take.end_round();
            round.is_past_end = true;
            round.after.set("");
        }
        if (take.requests >= limits.take_requests_max) return take.look_again();
        take.list(exchange);
        return null;
    }

    fn look_again(take: *const Take) Answer {
        return .{ .nothing = take.look.now_ms };
    }

    /// Nothing was due, so the next round can start at the first mark. That takes one listing, and another start takes two.
    fn end_round(take: *Take) Answer {
        const due_ms = take.round.next_due_ms;
        take.round.* = .{};
        return .{ .nothing = due_ms };
    }

    /// Without a version, whether this process knows any version of the kind.
    fn is_known(take: *const Take, kind: []const u8, version: ?u32) bool {
        for (take.look.known) |known| {
            if (std.mem.eql(u8, known.kind, kind) and known.version == (version orelse known.version)) return true;
        }
        return false;
    }

    /// Takes the workflow whose object the store gave, or goes on to the next one.
    fn examine(take: *Take, exchange: *Exchange) Error!?Answer {
        const features = exchange.store.features();
        const document = &exchange.document;
        var strings: document_module.Strings = undefined;
        var head = try exchange.read_head(&strings);
        const write_id = take.write_id.write_text();
        const is_ours = std.mem.eql(u8, head.write_id, &write_id);
        if (!is_ours) {
            if (head.ending != null) return take.delete_mark(exchange);
            if (!take.is_known(take.name.kind.slice(), head.version)) return take.next(exchange);
            if (head.due_ms > take.look.now_ms) {
                take.round.next_due_ms = @min(take.round.next_due_ms orelse head.due_ms, head.due_ms);
                return take.next(exchange);
            }
            head.fence += 1;
        }
        // The steps are read before the write, so a workflow that hormiga cannot read is not taken.
        try write_record(take.record, &take.name, &head, document.steps(features));
        if (is_ours) return take.taken();
        if (!exchange.keep_entity_tag()) return error.StoreRefused;
        head.due_ms = take.look.lease_until_ms;
        head.write_id = &write_id;
        try exchange_module.check_write(document.write_head(&head, features));
        take.sent = .put;
        exchange.put(&take.name, .unchanged, take.look.now_ms);
        return null;
    }

    fn delete_mark(take: *Take, exchange: *Exchange) ?Answer {
        take.sent = .delete_mark;
        take.requests += 1;
        exchange.delete_mark(&take.name, take.look.now_ms);
        return null;
    }

    fn taken(take: *Take) Answer {
        take.round.restart();
        return .taken;
    }
};

fn write_record(record: *storage.Record, name: *const Name, head: *const Head, steps: document_module.Steps) Error!void {
    record.kind = name.kind;
    record.id = name.id;
    record.version = head.version;
    record.fence = head.fence;
    record.input = storage.Json.from(head.input).?;
    record.waits = head.waits;
    record.attempts = head.attempts;
    record.last_step_ms = head.last_step_ms;
    record.last_error = storage.ErrorName.from(head.last_error).?;
    record.step_count = 0;
    var each = steps;
    for (&record.steps) |*step| {
        if (!try each.next(step)) return;
        record.step_count += 1;
    }
    if (each.rest.len > 0) return error.Malformed;
}

/// Reads each unfinished workflow, because the one that has been due for the longest time can be the last.
pub const FindAbandoned = struct {
    pub const Answer = ?storage.Abandoned;

    due_before_ms: u64,
    now_ms: u64,
    pages: usize = 0,
    name: Name = undefined,
    tries: u32 = 0,
    oldest: ?storage.Abandoned = null,
    is_stopping: bool = false,
    sent: enum { list, get } = .list,

    pub fn begin(find: *FindAbandoned, exchange: *Exchange) void {
        exchange.list("", find.now_ms);
    }

    pub fn go_on(find: *FindAbandoned, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        if (find.is_stopping) return find.oldest;
        switch (find.sent) {
            .list => {
                try check_list(answer);
                try exchange.read_page();
            },
            .get => switch (answer) {
                .done => find.examine(exchange),
                .absent, .too_large => {},
                .unavailable => {
                    try exchange_module.count_try(&find.tries);
                    exchange.get_head(&find.name, find.now_ms);
                    return null;
                },
                .conflict, .refused => return exchange_module.error_of(answer),
            },
        }
        if (exchange.page.next()) |name| {
            find.name = name.*;
            find.tries = 0;
            find.sent = .get;
            exchange.get_head(&find.name, find.now_ms);
            return null;
        }
        find.pages += 1;
        if (!exchange.page.has_more or find.pages == limits.abandoned_pages_max) return find.oldest;
        find.sent = .list;
        exchange.list(exchange.page.last.slice(), find.now_ms);
        return null;
    }

    fn examine(find: *FindAbandoned, exchange: *Exchange) void {
        var strings: document_module.Strings = undefined;
        // `take` reports an object that hormiga cannot read.
        const head = exchange.read_head(&strings) catch return;
        if (head.ending != null or head.due_ms >= find.due_before_ms) return;
        if (find.oldest) |*oldest| if (oldest.due_ms <= head.due_ms) return;
        find.oldest = .{ .kind = find.name.kind, .id = find.name.id, .version = head.version, .due_ms = head.due_ms };
    }
};

fn check_list(answer: exchange_module.Answer) Error!void {
    if (answer != .done) return exchange_module.error_of(answer);
}

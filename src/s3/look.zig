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

/// One pass through all marks, in the order of their keys. It starts after the last mark that a look read. After the last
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
    /// The last error of a workflow that a look went past. It comes at the end of a round that finds nothing due, so
    /// that it does not hold up the other workflows.
    failure: ?Error = null,

    /// Makes the round go through each mark again, from where it is.
    fn restart(round: *Round) void {
        round.* = .{ .after = round.after, .first = round.after, .failure = round.failure };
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
        if (!take.look.is_continued) take.round.restart();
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
                .unavailable => take.fail(),
                .malformed => take.go_past(exchange, error.Malformed),
                .conflict, .refused => take.put_off(exchange),
            },
            .put => switch (answer) {
                .done => return take.taken(),
                .refused => return take.put_off(exchange),
                // Another process was first, or this one was and its answer is lost. Read the object again to know which.
                .absent, .conflict, .unavailable, .malformed => {
                    exchange_module.count_try(&take.tries) catch return take.fail();
                    take.get(exchange);
                    return null;
                },
            },
            // A mark that stays costs a read in each round, so report it.
            .delete_mark => return if (answer == .refused) take.go_past(exchange, error.StoreRefused) else take.next(exchange),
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

    /// The round is past this workflow, which can be due, so the next look must see it again.
    fn fail(take: *Take) Error {
        take.round.restart();
        return error.StoreUnavailable;
    }

    /// The workflow can be due, but the store refused a request for it. That can end without a change to the workflow.
    fn put_off(take: *Take, exchange: *Exchange) Error!?Answer {
        take.note_due(take.look.now_ms + limits.refused_retry_ms);
        return take.go_past(exchange, error.StoreRefused);
    }

    fn note_due(take: *Take, due_ms: u64) void {
        take.round.next_due_ms = @min(take.round.next_due_ms orelse due_ms, due_ms);
    }

    fn go_past(take: *Take, exchange: *Exchange, failure: Error) Error!?Answer {
        take.round.failure = failure;
        return take.next(exchange);
    }

    /// Goes to the next mark of a kind that this process knows.
    fn next(take: *Take, exchange: *Exchange) Error!?Answer {
        const round = take.round;
        for (0..limits.page_keys_max) |_| {
            if (take.requests >= limits.take_requests_max) return take.look_again();
            const name = exchange.page.next() orelse break;
            var buffer: keys.Buffer = undefined;
            const key = keys.unfinished(&buffer, exchange.store.prefix, name);
            if (round.is_over_at(key)) return try take.end_round();
            round.after.set(key);
            if (!take.is_known(name.kind.slice(), null)) continue;
            take.name = name.*;
            take.tries = 0;
            take.get(exchange);
            return null;
        }
        return take.next_page(exchange);
    }

    fn next_page(take: *Take, exchange: *Exchange) Error!?Answer {
        const round = take.round;
        if (exchange.page.has_more) {
            round.after = exchange.page.last;
        } else {
            if (round.is_past_end or round.first.len == 0) return try take.end_round();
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
    fn end_round(take: *Take) Error!Answer {
        if (take.round.failure) |failure| {
            // The round stays at its end, so the look after the error ends it with one listing.
            take.round.failure = null;
            return failure;
        }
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
        const found = take.read(exchange) catch |err| return take.go_past(exchange, err);
        switch (found) {
            .ours => return take.taken(),
            .ended => return take.delete_mark(exchange),
            .other => return take.next(exchange),
            .due => {},
        }
        take.sent = .put;
        take.requests += 1;
        exchange.put(&take.name, .unchanged, take.look.now_ms);
        return null;
    }

    /// Reads the object. If its workflow is due, writes the record and the new object.
    fn read(take: *Take, exchange: *Exchange) Error!enum { ours, ended, other, due } {
        const features = exchange.store.features();
        const document = &exchange.document;
        var strings: document_module.Strings = undefined;
        var head = try exchange.read_head(&strings);
        const write_id = take.write_id.write_text();
        const is_ours = std.mem.eql(u8, head.write_id, &write_id);
        if (!is_ours) {
            if (head.ending != null) return .ended;
            if (!take.is_known(take.name.kind.slice(), head.version)) return .other;
            if (head.due_ms > take.look.now_ms) {
                take.note_due(head.due_ms);
                return .other;
            }
            head.fence += 1;
        }
        // The steps are read before the write, so a workflow that hormiga cannot read is not taken.
        try write_record(take.record, &take.name, &head, document.steps(features));
        if (is_ours) return .ours;
        if (!exchange.keep_entity_tag()) return error.StoreRefused;
        head.due_ms = take.look.lease_until_ms;
        head.write_id = &write_id;
        try exchange_module.check_write(document.write_head(&head, features));
        return .due;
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
                .absent, .malformed => {},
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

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

/// Takes the first workflow that is due. A look starts after the workflow that the last one stopped at, and goes on from
/// the first mark until it is there again. So a workflow that is often due does not hold up the ones after it.
pub const Take = struct {
    pub const Answer = storage.Taken;

    look: storage.Look,
    record: *storage.Record,
    write_id: hormiga.Uuid,
    /// The storage's own, where the next look starts.
    cursor: *?Name,
    /// Where this look started. Null when that is the first mark.
    first: ?Name = null,
    is_past_end: bool = false,
    pages: usize = 0,
    /// The workflow that the look reads or writes now.
    name: Name = undefined,
    tries: u32 = 0,
    next_due_ms: ?u64 = null,
    sent: enum { list, get, put, delete_mark } = .list,

    pub fn begin(take: *Take, exchange: *Exchange) void {
        take.first = take.cursor.*;
        var key: keys.Buffer = undefined;
        const after = if (take.first) |*first| keys.unfinished(&key, exchange.store.prefix, first) else "";
        exchange.list(after, take.look.now_ms);
    }

    pub fn go_on(take: *Take, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        switch (take.sent) {
            .list => {
                try check_list(answer);
                try exchange.read_page();
                return take.next(exchange);
            },
            .get => {
                errdefer take.cursor.* = take.name;
                return switch (answer) {
                    .done => take.examine(exchange),
                    // Its start is between its two writes, or ended there.
                    .absent => take.next(exchange),
                    .unavailable => error.StoreUnavailable,
                    .too_large => error.Malformed,
                    .conflict, .refused => error.StoreRefused,
                };
            },
            .put => switch (answer) {
                .done => return take.taken(),
                .refused => return error.StoreRefused,
                // Another process was first, or this one was and its answer is lost. The object tells.
                .absent, .conflict, .unavailable, .too_large => {
                    take.tries += 1;
                    if (take.tries == limits.tries_max) return error.StoreUnavailable;
                    take.get(exchange);
                    return null;
                },
            },
            // A mark that is still there does no harm.
            .delete_mark => return take.next(exchange),
        }
    }

    fn get(take: *Take, exchange: *Exchange) void {
        take.sent = .get;
        exchange.get(&take.name, take.look.now_ms);
    }

    /// Goes to the next mark of a kind that this process knows.
    fn next(take: *Take, exchange: *Exchange) ?Answer {
        for (0..limits.page_keys_max) |_| {
            const name = exchange.page.next() orelse break;
            if (take.is_past_end and take.first.?.is_before(name)) return .{ .nothing = take.next_due_ms };
            if (!take.is_kind_known(name.kind.slice())) continue;
            take.name = name.*;
            take.tries = 0;
            take.get(exchange);
            return null;
        }
        return take.next_page(exchange);
    }

    fn next_page(take: *Take, exchange: *Exchange) ?Answer {
        const has_more = exchange.page.has_more;
        take.pages += 1;
        const is_whole = !has_more and (take.first == null or take.is_past_end);
        if (is_whole) return .{ .nothing = take.next_due_ms };
        if (take.pages == limits.pages_max) {
            // The next look goes on from here.
            if (exchange.page.count > 0) take.cursor.* = exchange.page.names[exchange.page.count - 1];
            return .{ .nothing = take.next_due_ms };
        }
        if (!has_more) take.is_past_end = true;
        take.sent = .list;
        exchange.list(if (has_more) exchange.page.last.slice() else "", take.look.now_ms);
        return null;
    }

    fn is_kind_known(take: *const Take, kind: []const u8) bool {
        for (take.look.known) |known| if (std.mem.eql(u8, known.kind, kind)) return true;
        return false;
    }

    fn is_known(take: *const Take, version: u32) bool {
        for (take.look.known) |known| {
            if (known.version == version and std.mem.eql(u8, known.kind, take.name.kind.slice())) return true;
        }
        return false;
    }

    /// Takes the workflow whose object the store gave, or goes on to the next one.
    fn examine(take: *Take, exchange: *Exchange) Error!?Answer {
        const features = exchange.store.features();
        const document = &exchange.document;
        var strings: document_module.Strings = undefined;
        var head = try document.read_head(exchange.received().len, &strings, features);
        const write_id = take.write_id.write_text();
        const is_ours = std.mem.eql(u8, head.write_id, &write_id);
        if (!is_ours) {
            if (head.ending != null) return take.delete_mark(exchange);
            if (!take.is_known(head.version)) return take.next(exchange);
            if (head.due_ms > take.look.now_ms) {
                take.next_due_ms = @min(take.next_due_ms orelse head.due_ms, head.due_ms);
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
        exchange.delete_mark(&take.name, take.look.now_ms);
        return null;
    }

    fn taken(take: *Take) Answer {
        take.cursor.* = take.name;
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
    oldest: ?storage.Abandoned = null,
    sent: enum { list, get } = .list,

    pub fn begin(find: *FindAbandoned, exchange: *Exchange) void {
        exchange.list("", find.now_ms);
    }

    pub fn go_on(find: *FindAbandoned, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        switch (find.sent) {
            .list => {
                try check_list(answer);
                try exchange.read_page();
            },
            .get => switch (answer) {
                .done => find.examine(exchange),
                .absent, .too_large => {},
                .unavailable => return error.StoreUnavailable,
                .conflict, .refused => return error.StoreRefused,
            },
        }
        if (exchange.page.next()) |name| {
            find.name = name.*;
            find.sent = .get;
            exchange.get(&find.name, find.now_ms);
            return null;
        }
        find.pages += 1;
        if (!exchange.page.has_more or find.pages == limits.pages_max) return find.oldest;
        find.sent = .list;
        exchange.list(exchange.page.last.slice(), find.now_ms);
        return null;
    }

    fn examine(find: *FindAbandoned, exchange: *Exchange) void {
        var strings: document_module.Strings = undefined;
        // `take` reports an object that hormiga cannot read.
        const head = exchange.document.read_head(exchange.received().len, &strings, exchange.store.features()) catch return;
        if (head.ending != null or head.due_ms >= find.due_before_ms) return;
        if (find.oldest) |*oldest| if (oldest.due_ms <= head.due_ms) return;
        find.oldest = .{ .kind = find.name.kind, .id = find.name.id, .version = head.version, .due_ms = head.due_ms };
    }
};

fn check_list(answer: exchange_module.Answer) Error!void {
    return switch (answer) {
        .done => {},
        .unavailable => error.StoreUnavailable,
        .too_large => error.Malformed,
        .absent, .conflict, .refused => error.StoreRefused,
    };
}

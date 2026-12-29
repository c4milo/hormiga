//! The scan of the unfinished workflows. It lists their marks, and reads the object of each one.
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

/// One pass through all marks, in the order of their keys. It starts after the last mark that a claim read. After the last
/// mark it goes on with the first one, and it ends where it started. So a workflow that is often due does not hold up the
/// others. A scan can take several claims, so the storage keeps it.
pub const Scan = struct {
    /// The next mark comes after this key. Empty for the first mark.
    after: keys.Key = .{},
    /// Where the scan started.
    first: keys.Key = .{},
    is_past_end: bool = false,
    /// The earliest time at which a workflow of this scan is due.
    next_due_ms: ?u64 = null,
    /// The last error of a workflow that a claim skipped. It comes at the end of a scan that finds nothing due, so
    /// that it does not hold up the other workflows.
    failure: ?Error = null,

    /// Makes the scan go through each mark again, from where it is.
    fn restart(scan: *Scan) void {
        scan.* = .{ .after = scan.after, .first = scan.after, .failure = scan.failure };
    }

    fn is_over_at(scan: *const Scan, key: []const u8) bool {
        return scan.is_past_end and std.mem.lessThan(u8, scan.first.slice(), key);
    }
};

/// Claims the first workflow that is due.
pub const Claim = struct {
    pub const Answer = storage.Claimed;

    request: storage.ClaimRequest,
    record: *storage.Record,
    write_id: hormiga.Uuid,
    scan: *Scan,
    requests: u32 = 0,
    /// The workflow that the claim reads or writes now.
    name: Name = undefined,
    tries: u32 = 0,
    sent: enum { list, get, put, delete_mark } = .list,

    pub fn begin(claim: *Claim, exchange: *Exchange) void {
        if (!claim.request.resume_scan) claim.scan.restart();
        claim.list(exchange);
    }

    pub fn go_on(claim: *Claim, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        switch (claim.sent) {
            .list => {
                try check_list(answer);
                try exchange.read_page();
                return claim.next(exchange);
            },
            .get => return switch (answer) {
                .done => claim.examine(exchange),
                // Its start is between its two writes, or ended there.
                .absent => claim.next(exchange),
                .unavailable => claim.fail(),
                .malformed => claim.skip(exchange, error.Malformed),
                .conflict, .refused => claim.put_off(exchange),
            },
            .put => switch (answer) {
                .done => return claim.finish_claimed(),
                .refused => return claim.put_off(exchange),
                // Another process was first, or this one was and its answer is lost. Read the object again to know which.
                .absent, .conflict, .unavailable, .malformed => {
                    exchange_module.count_try(&claim.tries) catch return claim.fail();
                    claim.get(exchange);
                    return null;
                },
            },
            // A mark that stays costs a read in each scan, so report it.
            .delete_mark => return if (answer == .refused) claim.skip(exchange, error.StoreRefused) else claim.next(exchange),
        }
    }

    fn list(claim: *Claim, exchange: *Exchange) void {
        claim.sent = .list;
        claim.requests += 1;
        exchange.list(claim.scan.after.slice(), claim.request.now_ms);
    }

    fn get(claim: *Claim, exchange: *Exchange) void {
        claim.sent = .get;
        claim.requests += 1;
        exchange.get(&claim.name, claim.request.now_ms);
    }

    /// The scan has passed this workflow, which can be due, so the next claim must read it again.
    fn fail(claim: *Claim) Error {
        claim.scan.restart();
        return error.StoreUnavailable;
    }

    /// The workflow can be due, but the store refused a request for it. That can end without a change to the workflow.
    fn put_off(claim: *Claim, exchange: *Exchange) Error!?Answer {
        claim.note_due(claim.request.now_ms + limits.refused_retry_ms);
        return claim.skip(exchange, error.StoreRefused);
    }

    fn note_due(claim: *Claim, due_ms: u64) void {
        claim.scan.next_due_ms = @min(claim.scan.next_due_ms orelse due_ms, due_ms);
    }

    fn skip(claim: *Claim, exchange: *Exchange, failure: Error) Error!?Answer {
        claim.scan.failure = failure;
        return claim.next(exchange);
    }

    /// Goes to the next mark of a kind that this process knows.
    fn next(claim: *Claim, exchange: *Exchange) Error!?Answer {
        const scan = claim.scan;
        for (0..limits.page_keys_max) |_| {
            if (claim.requests >= limits.claim_requests_max) return claim.claim_again();
            const name = exchange.page.next() orelse break;
            var buffer: keys.Buffer = undefined;
            const key = keys.unfinished(&buffer, exchange.store.prefix, name);
            if (scan.is_over_at(key)) return try claim.end_scan();
            scan.after.set(key);
            if (!claim.is_registered(name.kind.slice(), null)) continue;
            claim.name = name.*;
            claim.tries = 0;
            claim.get(exchange);
            return null;
        }
        return claim.next_page(exchange);
    }

    fn next_page(claim: *Claim, exchange: *Exchange) Error!?Answer {
        const scan = claim.scan;
        if (exchange.page.has_more) {
            scan.after = exchange.page.last;
        } else {
            if (scan.is_past_end or scan.first.len == 0) return try claim.end_scan();
            scan.is_past_end = true;
            scan.after.set("");
        }
        if (claim.requests >= limits.claim_requests_max) return claim.claim_again();
        claim.list(exchange);
        return null;
    }

    fn claim_again(claim: *const Claim) Answer {
        return .{ .none_due = claim.request.now_ms };
    }

    /// Nothing was due, so the next scan can start at the first mark. That takes one listing, and another start takes two.
    fn end_scan(claim: *Claim) Error!Answer {
        if (claim.scan.failure) |failure| {
            // The scan stays at its end, so the claim after the error ends it with one listing.
            claim.scan.failure = null;
            return failure;
        }
        const due_ms = claim.scan.next_due_ms;
        claim.scan.* = .{};
        return .{ .none_due = due_ms };
    }

    /// Without a version, whether this process knows any version of the kind.
    fn is_registered(claim: *const Claim, kind: []const u8, version: ?u32) bool {
        for (claim.request.registered_workflows) |registered| {
            if (std.mem.eql(u8, registered.kind, kind) and registered.version == (version orelse registered.version)) return true;
        }
        return false;
    }

    /// Claims the workflow whose object the store gave, or goes on to the next one.
    fn examine(claim: *Claim, exchange: *Exchange) Error!?Answer {
        const found = claim.read(exchange) catch |err| return claim.skip(exchange, err);
        switch (found) {
            .ours => return claim.finish_claimed(),
            .ended => return claim.delete_mark(exchange),
            .other => return claim.next(exchange),
            .due => {},
        }
        claim.sent = .put;
        claim.requests += 1;
        exchange.put(&claim.name, .unchanged, claim.request.now_ms);
        return null;
    }

    /// Reads the object. If its workflow is due, writes the record and the new object.
    fn read(claim: *Claim, exchange: *Exchange) Error!enum { ours, ended, other, due } {
        const features = exchange.store.features();
        const document = &exchange.document;
        var strings: document_module.Strings = undefined;
        var head = try exchange.read_head(&strings);
        const write_id = claim.write_id.write_text();
        const is_ours = std.mem.eql(u8, head.write_id, &write_id);
        if (!is_ours) {
            if (head.ending != null) return .ended;
            if (!claim.is_registered(claim.name.kind.slice(), head.version)) return .other;
            if (head.due_ms > claim.request.now_ms) {
                claim.note_due(head.due_ms);
                return .other;
            }
            head.fence += 1;
        }
        // The steps are read before the write, so a workflow that hormiga cannot read is not claimed.
        try write_record(claim.record, &claim.name, &head, document.steps(features));
        if (is_ours) return .ours;
        if (!exchange.keep_entity_tag()) return error.StoreRefused;
        head.due_ms = claim.request.lease_until_ms;
        head.write_id = &write_id;
        try exchange_module.check_write(document.write_head(&head, features));
        return .due;
    }

    fn delete_mark(claim: *Claim, exchange: *Exchange) ?Answer {
        claim.sent = .delete_mark;
        claim.requests += 1;
        exchange.delete_mark(&claim.name, claim.request.now_ms);
        return null;
    }

    fn finish_claimed(claim: *Claim) Answer {
        claim.scan.restart();
        return .claimed;
    }
};

fn write_record(record: *storage.Record, name: *const Name, head: *const Head, steps: document_module.Steps) Error!void {
    record.kind = name.kind;
    record.id = name.id;
    record.version = head.version;
    record.fence = head.fence;
    record.input = storage.Json.from(head.input).?;
    record.retries = head.retries;
    record.failed_attempts = head.failed_attempts;
    record.last_step_ms = head.last_step_ms;
    record.last_error = storage.ErrorName.from(head.last_error).?;
    record.step_count = 0;
    var each = steps;
    for (record.steps) |*step| {
        if (!try each.next(step)) return;
        record.step_count += 1;
    }
    if (each.rest.len > 0) return error.TooManySteps;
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
        // `claim` reports an object that hormiga cannot read.
        const head = exchange.read_head(&strings) catch return;
        if (head.ending != null or head.due_ms >= find.due_before_ms) return;
        if (find.oldest) |*oldest| if (oldest.due_ms <= head.due_ms) return;
        find.oldest = .{ .kind = find.name.kind, .id = find.name.id, .version = head.version, .due_ms = head.due_ms };
    }
};

fn check_list(answer: exchange_module.Answer) Error!void {
    if (answer != .done) return exchange_module.error_of(answer);
}

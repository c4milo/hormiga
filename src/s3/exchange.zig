//! One request to the store and its answer, with the memory of both.
const std = @import("std");
const hormiga = @import("hormiga");
const colibri = @import("colibri");
const limits = @import("limits.zig");
const keys = @import("keys.zig");
const document_module = @import("document.zig");

const client = colibri.client;
const s3 = colibri.s3;

/// The engine tells each of them in a `storage_failed` event.
pub const Error = error{
    /// No answer came, the store is too busy, or other processes changed the workflow each time. A write may have
    /// happened.
    StoreUnavailable,
    /// The store refused the request. Often the bucket is not there, or the key may not read or write it.
    StoreRefused,
    /// A person changed an object to something that hormiga cannot read.
    Malformed,
    /// A kind, a name or an error to save is not UTF-8.
    TextNotUtf8,
};

/// A step that does not fit beside the saved ones follows steps that hormiga did not write.
pub fn check_write(result: document_module.WriteError!void) Error!void {
    result catch |err| return switch (err) {
        error.InvalidUtf8 => error.TextNotUtf8,
        error.NoSpaceLeft => error.Malformed,
    };
}

pub const Answer = enum {
    done,
    /// The object is not there.
    absent,
    /// The condition of a write does not hold.
    conflict,
    /// Nobody knows whether a write happened.
    unavailable,
    refused,
    /// The response is larger than anything that hormiga writes.
    too_large,
};

/// The bucket, and how a request gets there. The calls of a storage share it.
pub const Store = struct {
    context: *anyopaque,
    /// Gives false when the client takes no request.
    send: *const fn (context: *anyopaque, request: *const client.Request, response: *client.Response) bool,
    endpoint: s3.Endpoint,
    prefix: []const u8,

    pub fn features(store: *const Store) hormiga.CpuFeatures {
        return store.endpoint.crypto.features;
    }
};

/// A page of the workflows that have not ended.
const Page = struct {
    names: [limits.page_keys_max]keys.Name,
    count: usize,
    read: usize,
    /// The last key of the page, after which the next page starts.
    last: hormiga.storage.Bounded(limits.key_bytes_max),
    has_more: bool,

    pub fn next(page: *Page) ?*const keys.Name {
        if (page.read == page.count) return null;
        page.read += 1;
        return &page.names[page.read - 1];
    }
};

/// It has one place in memory, because its parts point to each other.
pub const Exchange = struct {
    store: *const Store,
    /// A call has it.
    is_taken: bool = false,
    /// `ends` says that the client gave the memory of the request back.
    state: enum { idle, waits, ends, not_sent, invalid } = .idle,
    signed: s3.Request,
    request: client.Request,
    response: client.Response,
    headers: [limits.headers_bytes_max]u8,
    /// Where the response of a write goes, because the document is the body of its request.
    scratch: [limits.write_response_bytes_max]u8,
    key: keys.Buffer,
    /// The version of the object that the last `get` read.
    entity_tag: hormiga.storage.Bounded(limits.entity_tag_bytes_max),
    document: document_module.Document,
    page: Page,

    /// Reads the object of a workflow.
    pub fn get(exchange: *Exchange, name: *const keys.Name, now_ms: u64) void {
        const key = keys.workflow(&exchange.key, exchange.store.prefix, name);
        const signed = exchange.signed.get(&exchange.store.endpoint, seconds(now_ms), key, null);
        exchange.begin(signed, "", exchange.document.space());
    }

    /// Writes the text of the document as the object of a workflow.
    pub fn put(exchange: *Exchange, name: *const keys.Name, condition: enum { absent, unchanged }, now_ms: u64) void {
        const key = keys.workflow(&exchange.key, exchange.store.prefix, name);
        const text = exchange.document.text();
        const signed = exchange.signed.put(&exchange.store.endpoint, seconds(now_ms), key, text.len, switch (condition) {
            .absent => .absent,
            .unchanged => .{ .matches = exchange.entity_tag.slice() },
        });
        exchange.begin(signed, text, &exchange.scratch);
    }

    /// Marks a workflow as one that has not ended.
    pub fn put_mark(exchange: *Exchange, name: *const keys.Name, now_ms: u64) void {
        const key = keys.unfinished(&exchange.key, exchange.store.prefix, name);
        // A body without a byte has no length in some clients, and S3 needs one.
        const newline = "\n";
        const signed = exchange.signed.put(&exchange.store.endpoint, seconds(now_ms), key, newline.len, .none);
        exchange.begin(signed, newline, &exchange.scratch);
    }

    pub fn delete_mark(exchange: *Exchange, name: *const keys.Name, now_ms: u64) void {
        const key = keys.unfinished(&exchange.key, exchange.store.prefix, name);
        const signed = exchange.signed.delete(&exchange.store.endpoint, seconds(now_ms), key);
        exchange.begin(signed, "", exchange.document.space());
    }

    /// Lists the marks after this key, or from the first one.
    pub fn list(exchange: *Exchange, after: []const u8, now_ms: u64) void {
        const signed = exchange.signed.list(&exchange.store.endpoint, seconds(now_ms), .{
            .prefix = keys.unfinished_prefix(&exchange.key, exchange.store.prefix),
            .start_after = after,
            .keys_max = limits.page_keys_max,
        });
        exchange.begin(signed, "", exchange.document.space());
    }

    fn begin(exchange: *Exchange, signed: s3.Request.Error!void, body: []const u8, into: []u8) void {
        std.debug.assert(exchange.state != .waits);
        signed catch {
            exchange.state = .invalid;
            return;
        };
        exchange.request = .{
            .method = exchange.signed.method,
            .path = exchange.signed.target(),
            .headers = exchange.signed.client_headers(),
            .body = body,
        };
        exchange.response = .{ .headers = .{ .buffer = &exchange.headers }, .body = into };
        exchange.state = .waits;
        if (!exchange.store.send(exchange.store.context, &exchange.request, &exchange.response)) exchange.state = .not_sent;
    }

    /// Null until the answer is there.
    pub fn poll(exchange: *Exchange) ?Answer {
        const answer: Answer = switch (exchange.state) {
            .idle => unreachable,
            .waits => return null,
            .ends => answer_of(&exchange.response),
            .not_sent => .unavailable,
            .invalid => .refused,
        };
        exchange.state = .idle;
        return answer;
    }

    /// The bytes of the last response.
    pub fn received(exchange: *const Exchange) []const u8 {
        return exchange.response.body[0..exchange.response.body_len];
    }

    /// Keeps the version of the object that `get` read. Gives false when the store gave none that a write can name.
    pub fn keep_entity_tag(exchange: *Exchange) bool {
        const tag = exchange.response.headers.get("etag") orelse return false;
        if (!s3.response.is_entity_tag(tag)) return false;
        exchange.entity_tag = hormiga.storage.Bounded(limits.entity_tag_bytes_max).from(tag) orelse return false;
        return true;
    }

    /// Reads the response of `list`.
    pub fn read_page(exchange: *Exchange) Error!void {
        const page = &exchange.page;
        page.count = 0;
        page.read = 0;
        page.last.set("");
        page.has_more = s3.response.is_truncated(exchange.received()) orelse return error.Malformed;
        var listed: s3.ListedKeys = .init(exchange.received());
        var buffer: keys.Buffer = undefined;
        for (0..limits.page_keys_max) |_| {
            const key = (listed.next(&buffer) catch return error.Malformed) orelse break;
            page.last.set(key);
            page.names[page.count] = keys.parse_unfinished(exchange.store.prefix, key) orelse continue;
            page.count += 1;
        }
        // Without a key to start after, the next page would be this one.
        if (page.has_more and page.last.len == 0) return error.Malformed;
    }
};

fn seconds(ms: u64) u64 {
    return ms / 1_000;
}

fn answer_of(response: *const client.Response) Answer {
    return switch (response.result) {
        .response => answer_of_status(@intFromEnum(response.status), response.body_received()),
        .pending, .refused, .reset, .closed, .malformed => .unavailable,
        .invalid => .refused,
        .too_large => .too_large,
    };
}

fn answer_of_status(status: u16, body: []const u8) Answer {
    return switch (status) {
        200...299 => .done,
        // Without the bucket, nobody knows what is in it.
        404 => if (std.mem.eql(u8, s3.response.error_code(body) orelse "", "NoSuchBucket")) .refused else .absent,
        // A store gives 409 when two writes with a condition arrive together.
        409, 412 => .conflict,
        408, 429, 500...599 => .unavailable,
        else => .refused,
    };
}

test "a status is an answer, a doubt or a refusal" {
    try std.testing.expectEqual(.done, answer_of_status(204, ""));
    try std.testing.expectEqual(.absent, answer_of_status(404, "<Error><Code>NoSuchKey</Code></Error>"));
    try std.testing.expectEqual(.absent, answer_of_status(404, ""));
    try std.testing.expectEqual(.refused, answer_of_status(404, "<Error><Code>NoSuchBucket</Code></Error>"));
    try std.testing.expectEqual(.conflict, answer_of_status(412, ""));
    try std.testing.expectEqual(.conflict, answer_of_status(409, ""));
    try std.testing.expectEqual(.unavailable, answer_of_status(503, ""));
    try std.testing.expectEqual(.refused, answer_of_status(403, ""));
    try std.testing.expectEqual(.refused, answer_of_status(301, ""));
}

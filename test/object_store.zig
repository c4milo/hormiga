//! A store in memory that speaks as much of S3 as hormiga needs, and a client of it that can lose, delay and repeat each
//! request. The store checks each write to a workflow against the rules of src/storage.zig.
const std = @import("std");
const colibri = @import("colibri");
const hormiga = @import("hormiga");

const client_module = colibri.client;
const gpa = std.testing.allocator;

const Object = struct { key: []const u8, bytes: []const u8 };

/// What the store or the way to it does with one request.
pub const Fault = enum {
    none,
    /// It never arrives.
    lost_before,
    /// The store does the work, and the answer is lost.
    lost_after,
    /// The answer is lost, and the store does the work some rounds later.
    lost_and_late,
    /// The client sends it again, because the first answer was lost. The program sees the second answer.
    sent_twice,
    /// The store is too busy.
    busy,
    /// The answer comes some rounds later.
    slow,
};

const Reply = struct { status: u16, body: []const u8 = "", entity_tag: ?u64 = null };

pub const ObjectStore = struct {
    /// In the order of the keys.
    objects: std.ArrayList(Object) = .empty,
    /// The body of the last listing.
    page: std.ArrayList(u8) = .empty,
    /// In place of each answer.
    outage: ?Reply = null,
    /// The key of the program may not delete.
    refuses_delete: bool = false,
    /// The key of the program may not write an object that is there.
    refuses_replace: bool = false,

    pub fn deinit(store: *ObjectStore) void {
        for (store.objects.items) |object| {
            gpa.free(object.key);
            gpa.free(object.bytes);
        }
        store.objects.deinit(gpa);
        store.page.deinit(gpa);
    }

    pub fn find(store: *const ObjectStore, key: []const u8) ?[]const u8 {
        const index = store.index_of(key);
        return if (store.holds(index, key)) store.objects.items[index].bytes else null;
    }

    /// Writes without a condition and without a check, as a person can.
    pub fn write(store: *ObjectStore, key: []const u8, bytes: []const u8) !void {
        const index = store.index_of(key);
        const copy = try gpa.dupe(u8, bytes);
        if (store.holds(index, key)) {
            gpa.free(store.objects.items[index].bytes);
            store.objects.items[index].bytes = copy;
        } else {
            try store.objects.insert(gpa, index, .{ .key = try gpa.dupe(u8, key), .bytes = copy });
        }
    }

    /// The keys that start with this.
    pub fn count(store: *const ObjectStore, prefix: []const u8) usize {
        var found: usize = 0;
        for (store.objects.items) |object| found += @intFromBool(std.mem.startsWith(u8, object.key, prefix));
        return found;
    }

    /// Where the key is, or would be.
    fn index_of(store: *const ObjectStore, key: []const u8) usize {
        for (store.objects.items, 0..) |object, index| {
            if (!std.mem.lessThan(u8, object.key, key)) return index;
        }
        return store.objects.items.len;
    }

    fn holds(store: *const ObjectStore, index: usize, key: []const u8) bool {
        return index < store.objects.items.len and std.mem.eql(u8, store.objects.items[index].key, key);
    }

    const denied: Reply = .{ .status = 403, .body = "<Error><Code>AccessDenied</Code></Error>" };

    fn answer(store: *ObjectStore, message: *const Message) !Reply {
        if (store.outage) |outage| return outage;
        const target = message.target;
        if (std.mem.startsWith(u8, target, "/?")) return store.list(target);
        var buffer: [1024]u8 = undefined;
        const key = std.Uri.percentDecodeBackwards(&buffer, target[1..]);
        const bytes = store.find(key);
        const is_put = std.mem.eql(u8, message.method, "PUT");
        if (is_put and store.refuses_replace and bytes != null) return denied;
        if (is_put) return store.put(key, message);
        if (std.mem.eql(u8, message.method, "GET")) {
            const found = bytes orelse return .{ .status = 404, .body = "<Error><Code>NoSuchKey</Code></Error>" };
            return .{ .status = 200, .body = found, .entity_tag = tag_of(found) };
        }
        std.debug.assert(std.mem.eql(u8, message.method, "DELETE"));
        if (store.refuses_delete) return denied;
        if (bytes != null) {
            const object = store.objects.orderedRemove(store.index_of(key));
            gpa.free(object.key);
            gpa.free(object.bytes);
        }
        return .{ .status = 204 };
    }

    fn put(store: *ObjectStore, key: []const u8, message: *const Message) !Reply {
        const old = store.find(key);
        const holds_condition = switch (message.condition) {
            .none => true,
            .absent => old == null,
            .matches => |tag| old != null and tag_of(old.?) == tag,
        };
        if (!holds_condition) return .{ .status = 412, .body = "<Error><Code>PreconditionFailed</Code></Error>" };
        if (std.mem.find(u8, key, "workflows/") != null) try check_change(old, message.body);
        try store.write(key, message.body);
        return .{ .status = 200 };
    }

    fn list(store: *ObjectStore, target: []const u8) !Reply {
        var buffers: [2][1024]u8 = undefined;
        const prefix = parameter(target, "prefix=", &buffers[0]);
        const after = parameter(target, "start-after=", &buffers[1]);
        var digits: [8]u8 = undefined;
        const keys_max = try std.fmt.parseInt(usize, parameter(target, "max-keys=", &digits), 10);
        const page = &store.page;
        page.clearRetainingCapacity();
        try page.appendSlice(gpa, "<ListBucketResult>");
        var listed: usize = 0;
        const has_more = for (store.objects.items) |object| {
            if (!std.mem.startsWith(u8, object.key, prefix) or !std.mem.lessThan(u8, after, object.key)) continue;
            if (listed == keys_max) break true;
            try page.print(gpa, "<Contents><Key>{s}</Key></Contents>", .{object.key});
            listed += 1;
        } else false;
        try page.print(gpa, "<IsTruncated>{}</IsTruncated></ListBucketResult>", .{has_more});
        return .{ .status = 200, .body = page.items };
    }
};

fn parameter(target: []const u8, name: []const u8, buffer: []u8) []const u8 {
    const start = (std.mem.find(u8, target, name) orelse return "") + name.len;
    const end = std.mem.findScalarPos(u8, target, start, '&') orelse target.len;
    return std.Uri.percentDecodeBackwards(buffer, target[start..end]);
}

/// Equal bytes have one tag, as in S3.
fn tag_of(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

const Head = struct { fence: u64, ending: ?enum { completed, failed } };

fn read_head(line: []const u8) !Head {
    var memory: [32 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    return std.json.parseFromSliceLeaky(Head, fixed.allocator(), line, .{ .ignore_unknown_fields = true });
}

/// A fence never goes back, a saved step never changes, and an ended workflow stays as it is.
fn check_change(old: ?[]const u8, new: []const u8) !void {
    const before = old orelse return;
    const old_line, const old_steps = std.mem.cutScalar(u8, before, '\n').?;
    const new_line, const new_steps = std.mem.cutScalar(u8, new, '\n').?;
    const old_head = try read_head(old_line);
    const new_head = try read_head(new_line);
    if (old_head.ending != null) return error.EndedWorkflowChanged;
    if (new_head.fence < old_head.fence) return error.FenceWentBack;
    if (new_head.fence > old_head.fence + 1) return error.FenceJumped;
    if (!std.mem.startsWith(u8, new_steps, old_steps)) return error.SavedStepChanged;
}

/// A copy of a request, which can arrive after the program took the memory back.
const Message = struct {
    method: []const u8,
    target: []const u8,
    body: []const u8,
    condition: union(enum) { none, absent, matches: u64 } = .none,

    fn copy(request: *const client_module.Request) !Message {
        // A field in `headers` can stay in the compression table of a proxy, and the session token is a secret.
        try std.testing.expectEqual(0, request.headers.len);
        var message: Message = .{
            .method = try gpa.dupe(u8, request.method),
            .target = try gpa.dupe(u8, request.path),
            .body = try gpa.dupe(u8, request.body),
        };
        for (request.never_indexed.headers) |header| {
            if (std.mem.eql(u8, header.name, "if-none-match")) message.condition = .absent;
            if (std.mem.eql(u8, header.name, "if-match"))
                message.condition = .{ .matches = try std.fmt.parseInt(u64, std.mem.trim(u8, header.value, "\""), 16) };
        }
        return message;
    }

    fn deinit(message: *const Message) void {
        gpa.free(message.method);
        gpa.free(message.target);
        gpa.free(message.body);
    }
};

/// What a client has on its way.
const Pending = struct {
    message: Message,
    /// Null when the program has its answer already.
    waiting: ?struct { request: *const client_module.Request, response: *client_module.Response },
    fault: Fault,
    /// The rounds until it arrives.
    delay: u32,
};

/// The client of one process, with the one call that a storage needs.
pub const Client = struct {
    store: *ObjectStore,
    handler: *anyopaque,
    on_finished: *const fn (handler: *anyopaque, client: *Client, finished: client_module.Finished) void,
    pending: std.ArrayList(Pending) = .empty,
    sent: u32 = 0,
    /// The fault of the request with this number.
    fault_at: u32 = 0,
    fault: Fault = .none,
    /// Gives each request a fault by chance.
    random: ?std.Random = null,
    is_full: bool = false,

    /// `storage` is a `hormiga_s3.Storage` of this client.
    pub fn init(client: *Client, store: *ObjectStore, storage: anytype) void {
        const Storage = @TypeOf(storage.*);
        const Handler = struct {
            fn on_finished(handler: *anyopaque, from: *Client, finished: client_module.Finished) void {
                const self: *Storage = @ptrCast(@alignCast(handler));
                self.on_finished(from, finished);
            }
        };
        client.* = .{ .store = store, .handler = storage, .on_finished = Handler.on_finished };
    }

    pub fn deinit(client: *Client) void {
        for (client.pending.items) |*pending| pending.message.deinit();
        client.pending.deinit(gpa);
    }

    pub fn request(client: *Client, message: *const client_module.Request, response: *client_module.Response) !client_module.RequestId {
        if (client.is_full) return error.Full;
        client.sent += 1;
        const fault = client.next_fault();
        try client.pending.append(gpa, .{
            .message = try .copy(message),
            .waiting = .{ .request = message, .response = response },
            .fault = fault,
            .delay = if (fault == .slow) client.some_rounds() else 0,
        });
        return @enumFromInt(client.sent);
    }

    fn next_fault(client: *Client) Fault {
        if (client.random) |random| return if (random.uintLessThan(u32, 4) == 0) random.enumValue(Fault) else .none;
        return if (client.sent == client.fault_at) client.fault else .none;
    }

    fn some_rounds(client: *Client) u32 {
        const random = client.random orelse return 5;
        return random.uintAtMost(u32, 30);
    }

    /// Lets each request arrive that has waited long enough.
    pub fn turn(client: *Client) !void {
        // An answer can begin the next request, which waits for the next turn.
        var left = client.pending.items.len;
        var index: usize = 0;
        while (left > 0) : (left -= 1) {
            const pending = &client.pending.items[index];
            if (pending.delay > 0) {
                pending.delay -= 1;
                index += 1;
                continue;
            }
            if (pending.fault == .lost_and_late and pending.waiting != null) {
                pending.delay = client.some_rounds();
                const waiting = pending.waiting.?;
                pending.waiting = null;
                client.end(waiting.request, waiting.response, null);
                index += 1;
                continue;
            }
            var arrived = client.pending.orderedRemove(index);
            defer arrived.message.deinit();
            try client.arrive(&arrived);
        }
    }

    fn arrive(client: *Client, pending: *const Pending) !void {
        const reply: ?Reply = switch (pending.fault) {
            .none, .slow, .lost_and_late => try client.store.answer(&pending.message),
            .lost_before => null,
            .busy => .{ .status = 503, .body = "<Error><Code>SlowDown</Code></Error>" },
            .lost_after => lost: {
                _ = try client.store.answer(&pending.message);
                break :lost null;
            },
            .sent_twice => second: {
                _ = try client.store.answer(&pending.message);
                break :second try client.store.answer(&pending.message);
            },
        };
        const waiting = pending.waiting orelse return;
        client.end(waiting.request, waiting.response, reply);
    }

    /// Null is a connection that closed.
    fn end(client: *Client, message: *const client_module.Request, response: *client_module.Response, reply: ?Reply) void {
        response.result = .closed;
        if (reply) |given| write_reply(response, &given);
        client.on_finished(client.handler, client, .{ .id = @enumFromInt(client.sent), .request = message, .response = response });
    }
};

fn write_reply(response: *client_module.Response, reply: *const Reply) void {
    response.result = .too_large;
    response.status = @enumFromInt(reply.status);
    if (reply.body.len > response.body.len) return;
    @memcpy(response.body[0..reply.body.len], reply.body);
    response.body_len = reply.body.len;
    response.result = .response;
    const tag = reply.entity_tag orelse return;
    // As `client.Headers` holds a line: the two lengths, the name and the value.
    const line = std.fmt.bufPrint(response.headers.buffer, "\x00\x04\x00\x12ETag\"{x:0>16}\"", .{tag}) catch unreachable;
    response.headers.len = line.len;
}

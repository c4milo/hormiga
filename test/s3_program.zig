//! A program with a loop and a client of its own, against the MinIO server that test/s3.sh starts.
const std = @import("std");
const colibri = @import("colibri");
const hormiga_s3 = @import("hormiga_s3");
const rotor = @import("rotor");
const settings = @import("settings");
const s3_shop = @import("s3_shop.zig");

const client = colibri.client;

const connections = 4;
pub const Client = colibri.Client(.{ .quic = false, .tcp_connections = connections, .requests = 64, .reactor = .attached });
pub const Storage = hormiga_s3.Storage(Client);

const Reactor = rotor.Reactor(rotor.Loop);
const reactor_options: Reactor.Options = .{ .loop = .{ .operations = Client.operations_max } };
const tick_wait_ns = 10 * std.time.ns_per_ms;
/// How long the server has for the requests of one turn.
const turn_ns_max = 30 * std.time.ns_per_s;
const read_timeout_ns = 10 * std.time.ns_per_s;

/// test/s3.sh makes the bucket. The server takes the first name of the host as the bucket.
const bucket = "hormiga";
/// The client sends its authority as the host, which the signature holds.
const bucket_host = host_of(bucket);
const ipv4_loopback = [_]u8{ 127, 0, 0, 1 };

fn host_of(comptime name: []const u8) []const u8 {
    return std.fmt.comptimePrint("{s}.localhost:{d}", .{ name, settings.port });
}

pub fn endpoint() colibri.s3.Endpoint {
    return .{
        .host = bucket_host,
        .region = "us-east-1",
        .access_key_id = "hormiga-test",
        .secret_access_key = "hormiga-test-secret",
        .crypto = s3_shop.crypto(),
    };
}

/// Each test uses this one. The alignment is stated, because Zig 0.16 does not always give the one of the type to a
/// variable on x86-64.
pub var program: Program align(@alignOf(Program)) = .{};

pub const Program = struct {
    memory: [Reactor.memory_bytes(&reactor_options)]u8 align(rotor.memory_alignment) = undefined,
    reactor: Reactor align(@alignOf(Reactor)) = undefined,
    events: [reactor_options.loop.operations]rotor.Event = undefined,
    client: Client align(@alignOf(Client)) = undefined,
    addresses: [1]client.Address = .{.init(&ipv4_loopback, 0)},
    is_open: bool = false,
    /// The storages whose requests the client has.
    storages: [2]?*Storage = @splat(null),
    /// Whether the request of `read` has ended.
    is_read: bool = false,

    /// Opens the client once.
    pub fn open(self: *Program) !void {
        if (self.is_open) return;
        try self.reactor.init(&self.memory, &reactor_options);
        _ = try self.reactor.tick(&self.events, 0);
        try self.client.init(&.{
            .loop = self.reactor.shared(),
            .group = try self.reactor.reserve_scheduling_group(1),
            .destination = .{ .addresses = &self.addresses, .port = settings.port },
            .pool = .{
                .cpu_features = .target(),
                .authority = bucket_host,
                .protocols = .{ .h2 = false, .h3 = false },
                .timeouts = .{ .read_ns = read_timeout_ns },
            },
            .unix_seconds = now_ms() / std.time.ms_per_s,
        }, self);
        self.is_open = true;
    }

    pub fn on_finished(self: *Program, _: *Client, finished: client.Finished) void {
        for (self.storages) |held| if (held) |storage| {
            if (storage.handle_finished(finished)) return;
        };
        self.is_read = true;
    }

    /// Runs the loop until no storage waits for a request.
    pub fn settle(self: *Program) !void {
        const start_ns = self.reactor.now_ns();
        while (self.waits()) try self.turn(start_ns);
    }

    fn waits(self: *const Program) bool {
        for (self.storages) |held| if (held) |storage| {
            for (storage.shared.exchanges) |*exchange| if (exchange.state == .pending) return true;
        };
        return false;
    }

    fn turn(self: *Program, start_ns: u64) !void {
        if (self.reactor.now_ns() - start_ns > turn_ns_max) return error.NoAnswer;
        _ = try self.reactor.tick(&self.events, tick_wait_ns);
    }

    /// The text of an object, without the storage. Null when it is not there.
    pub fn read(self: *Program, key: []const u8, into: []u8) !?[]const u8 {
        const store = endpoint();
        var signed: colibri.s3.Request = undefined;
        try signed.get(&store, now_ms() / std.time.ms_per_s, key, null);
        var headers: [hormiga_s3.limits.headers_bytes_max]u8 = undefined;
        const request: client.Request = .{ .method = signed.method, .path = signed.target(), .never_indexed = .{ .headers = signed.client_headers() } };
        var response: client.Response = .{ .headers = .{ .buffer = &headers }, .body = into };
        self.is_read = false;
        _ = try self.client.request(&request, &response);
        const start_ns = self.reactor.now_ns();
        while (!self.is_read) try self.turn(start_ns);
        if (response.result != .response) return error.NoResponse;
        return switch (@intFromEnum(response.status)) {
            200 => response.body_received(),
            404 => null,
            else => error.ReadRefused,
        };
    }
};

pub fn now_ms() u64 {
    return @intCast(std.Io.Timestamp.now(std.testing.io, .real).toMilliseconds());
}

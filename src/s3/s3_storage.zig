//! The calls of a storage, as requests of S3.
const std = @import("std");
const colibri = @import("colibri");
const hormiga = @import("hormiga");
const call_module = @import("call.zig");
const exchange_module = @import("exchange.zig");
const limits = @import("limits.zig");
const scan_module = @import("scan.zig");
const start_module = @import("start.zig");
const update_module = @import("update.zig");

const Call = call_module.Call;
const client_module = colibri.client;
const storage = hormiga.storage;

/// A storage in a bucket. `Client` is a `colibri.Client`, or a type with its `request`.
pub fn Storage(comptime Client: type) type {
    return struct {
        const Self = @This();

        shared: call_module.Shared,
        /// The documents of all exchanges.
        document_bytes: []u8,
        steps_max: usize,

        pub const Error = exchange_module.Error;

        pub const Options = struct {
            /// Its `init` can come after that of the storage, but before the first call.
            client: *Client,
            /// The bucket, and the access key that signs the requests. Its strings must stay valid as long as the storage.
            endpoint: colibri.s3.Endpoint,
            /// How the key of each object starts. Two programs with one bucket each have their own.
            prefix: []const u8 = "hormiga/",
            /// From a random source, and another one in each process and at each start. Two processes with one seed could
            /// both claim one workflow.
            seed: u64,
            /// The most calls at once, `limits.calls_min` or more. Each takes about 640 KiB with the default `steps_max`,
            /// and one more call waits.
            calls_max: usize = 8,
            /// The most steps of one workflow, as many as the engine takes or more. Each takes about 9 KiB in each
            /// call. Every save writes the whole object of the workflow again.
            steps_max: usize = hormiga.limits.steps_max,
        };

        pub const InitError = error{
            OutOfMemory,
            /// `Options.prefix` is longer than `limits.prefix_bytes_max`.
            PrefixTooLong,
        };

        /// Allocates all that the storage ever uses. Do not move the storage once its client has it as the handler, or after
        /// the first call.
        pub fn init(gpa: std.mem.Allocator, options: Options) InitError!Self {
            std.debug.assert(options.calls_max >= limits.calls_min);
            if (options.prefix.len > limits.prefix_bytes_max) return error.PrefixTooLong;
            const exchanges = try gpa.alloc(exchange_module.Exchange, options.calls_max);
            errdefer gpa.free(exchanges);
            const each_len = limits.document_bytes(options.steps_max);
            const document_bytes = try gpa.alloc(u8, options.calls_max * each_len);
            for (exchanges, 0..) |*exchange, index| {
                exchange.document.bytes = document_bytes[index * each_len ..][0..each_len];
                exchange.is_acquired = false;
                exchange.state = .idle;
            }
            return .{
                .shared = .{
                    .store = .{ .context = options.client, .send = send, .endpoint = options.endpoint, .prefix = options.prefix },
                    .exchanges = exchanges,
                    .seed = options.seed,
                },
                .document_bytes = document_bytes,
                .steps_max = options.steps_max,
            };
        }

        /// The client must have no request of the storage left.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.document_bytes);
            gpa.free(self.shared.exchanges);
            self.* = undefined;
        }

        /// The client calls this when a request has ended. So the storage is the handler of its client, or the program's
        /// handler calls it. Poll the engine after it.
        pub fn on_finished(self: *Self, _: *Client, finished: client_module.Finished) void {
            _ = self.handle_finished(finished);
        }

        /// The same, for a client with requests of the program too. Gives false when the request is not the storage's.
        pub fn handle_finished(self: *Self, finished: client_module.Finished) bool {
            for (self.shared.exchanges) |*exchange| {
                if (finished.request != &exchange.request) continue;
                exchange.state = .finished;
                return true;
            }
            return false;
        }

        fn send(context: *anyopaque, request: *const client_module.Request, response: *client_module.Response) exchange_module.Sent {
            const client: *Client = @ptrCast(@alignCast(context));
            _ = client.request(request, response) catch |err| return if (err == error.Full) .full else .refused;
            return .sent;
        }

        pub fn start(self: *Self, new: storage.StartRequest) Call(start_module.Start) {
            return self.call(start_module.Start, .{ .new = new, .name = .of(new.kind, new.id), .write_id = self.shared.next_write_id() });
        }

        pub fn claim(self: *Self, request: storage.ClaimRequest, record: *storage.Record) Call(scan_module.Claim) {
            return self.call(scan_module.Claim, .{ .request = request, .record = record, .scan = &self.shared.scan, .write_id = self.shared.next_write_id() });
        }

        pub fn save_step(self: *Self, lease: storage.Lease, step: storage.Step) Call(update_module.Update) {
            return self.call(update_module.Update, self.update(lease, .{ .save_step = step }));
        }

        pub fn retry(self: *Self, lease: storage.Lease, next_try: storage.Retry) Call(update_module.Hold) {
            return self.call(update_module.Hold, .{ .update = self.update(lease, .{ .retry = next_try }) });
        }

        pub fn renew_lease(self: *Self, lease: storage.Lease, until_ms: u64) Call(update_module.Hold) {
            return self.call(update_module.Hold, .{ .update = self.update(lease, .{ .renew_lease = until_ms }) });
        }

        pub fn end(self: *Self, lease: storage.Lease, ended: storage.End) Call(update_module.Hold) {
            return self.call(update_module.Hold, .{ .update = self.update(lease, .{ .end = ended }) });
        }

        /// The engine asks for what was due `limits.stuck_ms` ago, so the time of the requests is that much later.
        pub fn find_abandoned(self: *Self, due_before_ms: u64) Call(scan_module.FindAbandoned) {
            return self.call(scan_module.FindAbandoned, .{ .due_before_ms = due_before_ms, .now_ms = due_before_ms +| hormiga.limits.stuck_ms });
        }

        pub fn find_status(self: *Self, wanted: storage.StatusRequest) Call(start_module.FindStatus) {
            return self.call(start_module.FindStatus, .{ .name = .of(wanted.kind, wanted.id), .now_ms = wanted.now_ms });
        }

        fn update(self: *Self, lease: storage.Lease, change: update_module.Change) update_module.Update {
            return .{ .name = .of(lease.kind, lease.id), .fence = lease.fence, .change = change, .write_id = self.shared.next_write_id() };
        }

        fn call(self: *Self, comptime Work: type, work: Work) Call(Work) {
            return .{ .shared = &self.shared, .work = work };
        }
    };
}

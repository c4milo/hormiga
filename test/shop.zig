//! A shop with a storage in memory, and processes that run its workflows.
const std = @import("std");
const hormiga = @import("hormiga");
const world_module = @import("world");
const workflows = @import("workflows");
const FragileStorage = @import("fragile_storage.zig").FragileStorage;

pub const World = world_module.World;
pub const Uuid = world_module.Uuid;

pub const ShipOrder = hormiga.Workflow("ship order", 1, workflows.ship_order);
pub const ShipOrder2 = hormiga.Workflow("ship order", 2, workflows.ship_order_2);
pub const Count = hormiga.Workflow("count", 1, workflows.count);
pub const SameName = hormiga.Workflow("same name", 1, workflows.same_name);
pub const NamedStep = hormiga.Workflow("named step", 1, workflows.named_step);
pub const NestedStep = hormiga.Workflow("nested step", 1, workflows.nested_step);
pub const NoStep = hormiga.Workflow("no step", 1, workflows.no_step);

/// The tests of the engine use the storage in memory.
pub const Shop = ShopOn(MemoryBacking);
pub const Engine = Shop.Engine;
/// A process that was not upgraded.
pub const OldEngine = hormiga.Engine(Shop.Storage, &.{ShipOrder});

pub const order: workflows.Order = .{ .customer = "Ana \"Hormiga\"", .parcels = "ab" };
pub const id = workflows.parcel_id;
pub const gpa = std.testing.allocator;

/// More rounds than any workflow of a test takes.
const rounds_max = 10_000;

/// What a workflow looks like from outside.
pub const Saved = struct {
    input: hormiga.storage.Json,
    ending: ?hormiga.storage.Ending,
    outcome: hormiga.storage.Json,
    fence: u64,
    due_ms: u64,
    attempts: u32,
    last_error: hormiga.storage.ErrorName,
    step_count: usize,
    has_refusal: bool,
};

/// The storage in memory, and how a test looks into it.
pub const MemoryBacking = struct {
    pub const Inner = hormiga.Memory;

    inner: hormiga.Memory,

    pub fn init(backing: *MemoryBacking) !void {
        backing.inner = try .init(gpa, .{ .workflows_max = 8, .steps_max = 200 });
    }

    pub fn deinit(backing: *MemoryBacking) void {
        backing.inner.deinit(gpa);
    }

    /// Each call has its answer at once.
    pub fn settle(_: *MemoryBacking) !void {}

    pub fn find(backing: *MemoryBacking, kind: []const u8, workflow_id: Uuid) !Saved {
        const memory = &backing.inner;
        const workflow = memory.find(kind, workflow_id).?;
        const index = workflow - memory.workflows.ptr;
        var saved: Saved = .{
            .input = workflow.input,
            .ending = workflow.ending,
            .outcome = workflow.outcome,
            .fence = workflow.fence,
            .due_ms = workflow.due_ms,
            .attempts = workflow.attempts,
            .last_error = workflow.last_error,
            .step_count = 0,
            .has_refusal = false,
        };
        for (memory.steps[0..memory.step_count]) |*step| {
            if (step.workflow != index) continue;
            saved.step_count += 1;
            if (step.record.ending == .refused) saved.has_refusal = true;
        }
        return saved;
    }
};

/// A real store refuses a request whose time is far from its own, so its backing gives the time.
fn start_ms(comptime Backing: type, default_ms: u64) u64 {
    return if (@hasDecl(Backing, "now_ms")) Backing.now_ms() else default_ms;
}

/// A shop whose workflows are in the storage `Backing.Inner`.
pub fn ShopOn(comptime Backing: type) type {
    return struct {
        const Self = @This();
        pub const Storage = FragileStorage(Backing.Inner);
        pub const Engine = hormiga.Engine(Storage, &.{ ShipOrder, ShipOrder2, Count, SameName, NamedStep, NestedStep, NoStep });

        backing: Backing,
        world: World = .{},
        storage: Storage = undefined,
        /// The time until an outside service answers. The engine may ask for a later poll than that.
        jump_ms_max: u64 = 20,

        pub fn init(shop: *Self) !void {
            shop.* = .{ .backing = undefined };
            try shop.backing.init();
            shop.world.now_ms = start_ms(Backing, shop.world.now_ms);
            shop.storage = .{ .inner = &shop.backing.inner, .world = &shop.world };
        }

        pub fn deinit(shop: *Self) void {
            shop.backing.deinit();
        }

        pub fn open(shop: *Self, comptime AnyEngine: type, runs_max: usize) !AnyEngine {
            return .init(gpa, .{
                .context = &shop.world,
                .storage = &shop.storage,
                .runs_max = runs_max,
                .seed = shop.world.now_ms,
                .features = .target(),
                .observe = World.observe,
            });
        }

        pub fn start(shop: *Self, engine: anytype, comptime Workflow: type, workflow_id: Uuid, input: Workflow.Input) !hormiga.storage.Started {
            var call = engine.start(Workflow, workflow_id, input, shop.world.now_ms);
            for (0..rounds_max) |_| {
                if (call.wait_poll()) |answer| return answer;
                try shop.backing.settle();
                shop.world.now_ms += 1;
            }
            return error.NeverEnds;
        }

        /// The strings of a result lie in `strings`.
        pub fn status(shop: *Self, engine: anytype, comptime Workflow: type, workflow_id: Uuid, strings: *[hormiga.limits.json_bytes_max]u8) !hormiga.Status(Workflow) {
            var call = engine.status(Workflow, workflow_id, shop.world.now_ms, strings);
            for (0..rounds_max) |_| {
                if (call.wait_poll()) |answer| return answer;
                try shop.backing.settle();
                shop.world.now_ms += 1;
            }
            return error.NeverEnds;
        }

        /// One round of the event loop. Then the clock goes on to when the engine asks to be called.
        pub fn round(shop: *Self, engine: anytype) !void {
            const next_ms = engine.poll(shop.world.now_ms);
            std.debug.assert(next_ms >= shop.world.now_ms);
            shop.world.now_ms = @max(shop.world.now_ms + 1, @min(next_ms, shop.world.now_ms + shop.jump_ms_max));
            try shop.backing.settle();
        }

        /// Rounds until `count` events of this kind were seen.
        pub fn round_until(shop: *Self, engine: anytype, what: hormiga.Event.Name, count: u32) !void {
            for (0..rounds_max) |_| {
                if (shop.world.events.get(what) >= count) return;
                try shop.round(engine);
            }
            return error.NeverHappens;
        }

        pub fn saved(shop: *Self, comptime Workflow: type, workflow_id: Uuid) !Saved {
            return shop.backing.find(Workflow.kind, workflow_id);
        }
    };
}

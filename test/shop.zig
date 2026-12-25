//! A shop with a storage in memory, and processes that run its workflows.
const std = @import("std");
const hormiga = @import("hormiga");
const world_module = @import("world");
const workflows = @import("workflows");
const FragileStorage = @import("fragile_storage.zig").FragileStorage;

pub const World = world_module.World;
pub const Uuid = world_module.Uuid;
pub const Storage = FragileStorage(hormiga.Memory);

pub const ShipOrder = hormiga.Workflow("ship order", 1, workflows.ship_order);
pub const ShipOrder2 = hormiga.Workflow("ship order", 2, workflows.ship_order_2);
pub const Count = hormiga.Workflow("count", 1, workflows.count);
pub const SameName = hormiga.Workflow("same name", 1, workflows.same_name);
pub const NamedStep = hormiga.Workflow("named step", 1, workflows.named_step);
pub const NestedStep = hormiga.Workflow("nested step", 1, workflows.nested_step);
pub const NoStep = hormiga.Workflow("no step", 1, workflows.no_step);

pub const Engine = hormiga.Engine(Storage, &.{ ShipOrder, ShipOrder2, Count, SameName, NamedStep, NestedStep, NoStep });
/// A process that was not upgraded.
pub const OldEngine = hormiga.Engine(Storage, &.{ShipOrder});

pub const order: workflows.Order = .{ .customer = "Ana \"Hormiga\"", .parcels = "ab" };
pub const id = workflows.parcel_id;
pub const gpa = std.testing.allocator;

/// More rounds than any workflow of a test takes.
const rounds_max = 10_000;

pub const Shop = struct {
    memory: hormiga.Memory,
    world: World = .{},
    storage: Storage = undefined,
    /// The time until an outside service answers. The engine may ask for a later poll than that.
    jump_ms_max: u64 = 20,

    pub fn init(shop: *Shop) !void {
        shop.* = .{ .memory = try .init(gpa, .{ .workflows_max = 8, .steps_max = 200 }) };
        shop.storage = .{ .inner = &shop.memory, .world = &shop.world };
    }

    pub fn deinit(shop: *Shop) void {
        shop.memory.deinit(gpa);
    }

    pub fn open(shop: *Shop, comptime AnyEngine: type, runs_max: usize) !AnyEngine {
        return .init(gpa, .{
            .context = &shop.world,
            .storage = &shop.storage,
            .runs_max = runs_max,
            .seed = shop.world.now_ms,
            .features = .target(),
            .observe = World.observe,
        });
    }

    pub fn start(shop: *Shop, engine: anytype, comptime Workflow: type, workflow_id: Uuid, input: Workflow.Input) !hormiga.storage.Started {
        var call = engine.start(Workflow, workflow_id, input, shop.world.now_ms);
        for (0..rounds_max) |_| {
            if (call.wait_poll()) |answer| return answer;
            shop.world.now_ms += 1;
        }
        return error.NeverEnds;
    }

    /// One round of the event loop. Then the clock goes on to when the engine asks to be called.
    pub fn round(shop: *Shop, engine: anytype) void {
        const next_ms = engine.poll(shop.world.now_ms);
        std.debug.assert(next_ms >= shop.world.now_ms);
        shop.world.now_ms = @max(shop.world.now_ms + 1, @min(next_ms, shop.world.now_ms + shop.jump_ms_max));
    }

    /// Rounds until `count` events of this kind were seen.
    pub fn round_until(shop: *Shop, engine: anytype, what: hormiga.Event.What, count: u32) !void {
        for (0..rounds_max) |_| {
            if (shop.world.events.get(what) >= count) return;
            shop.round(engine);
        }
        return error.NeverHappens;
    }

    pub fn saved(shop: *Shop, comptime Workflow: type, workflow_id: Uuid) *const @typeInfo(@FieldType(hormiga.Memory, "workflows")).pointer.child {
        return shop.memory.find(Workflow.kind, workflow_id).?;
    }
};

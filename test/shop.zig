//! A shop with a storage in memory, and processes that run its workflows.
const std = @import("std");
const hormiga = @import("hormiga");
const world_module = @import("world");
const workflows = @import("workflows");
const FragileStorage = @import("fragile_storage.zig").FragileStorage;

pub const World = world_module.World;
pub const Uuid = world_module.Uuid;

pub const ShipOrder = hormiga.Workflow("ship order", 1, workflows.ship_order);
pub const ShipOrderInParallel = hormiga.Workflow("ship order in parallel", 1, workflows.ship_order_in_parallel);
pub const ShipOrder2 = hormiga.Workflow("ship order", 2, workflows.ship_order_2);
pub const Count = hormiga.Workflow("count", 1, workflows.count);
pub const CountInParallel = hormiga.Workflow("count in parallel", 1, workflows.count_in_parallel);
pub const Chain = hormiga.Workflow("chain", 1, workflows.chain);
pub const Deadlock = hormiga.Workflow("deadlock", 1, workflows.deadlock);
pub const SameNameInParallel = hormiga.Workflow("same name in parallel", 1, workflows.same_name_in_parallel);
pub const SameNameLate = hormiga.Workflow("same name late", 1, workflows.same_name_late);
pub const SameName = hormiga.Workflow("same name", 1, workflows.same_name);
pub const NamedStep = hormiga.Workflow("named step", 1, workflows.named_step);
pub const NestedStep = hormiga.Workflow("nested step", 1, workflows.nested_step);
pub const NestedStepsInParallel = hormiga.Workflow("nested steps in parallel", 1, workflows.nested_steps_in_parallel);
pub const UnfinishedInnerStep = hormiga.Workflow("unfinished inner step", 1, workflows.unfinished_inner_step);
pub const DroppedStep = hormiga.Workflow("dropped step", 1, workflows.dropped_step);
pub const UnawaitedStep = hormiga.Workflow("unawaited step", 1, workflows.unawaited_step);
pub const UnawaitedStepBeforeAnother = hormiga.Workflow("unawaited step before another", 1, workflows.unawaited_step_before_another);
pub const UnawaitedStepForever = hormiga.Workflow("unawaited step forever", 1, workflows.unawaited_step_forever);
pub const SkippedStep = hormiga.Workflow("skipped step", 1, workflows.skipped_step);
pub const MovedStep = hormiga.Workflow("moved step", 1, workflows.moved_step);
pub const BorrowedStep = hormiga.Workflow("borrowed step", 1, workflows.borrowed_step);
pub const SharedName = hormiga.Workflow("shared name", 1, workflows.shared_name);
pub const Race = hormiga.Workflow("race", 1, workflows.race);
pub const LateRace = hormiga.Workflow("late race", 1, workflows.late_race);
pub const OneNameBuffer = hormiga.Workflow("one name buffer", 1, workflows.one_name_buffer);
pub const NoStep = hormiga.Workflow("no step", 1, workflows.no_step);

/// The tests of the engine use the storage in memory.
pub const Shop = ShopOn(MemoryBacking);
pub const Engine = Shop.Engine;
/// A process that was not upgraded.
pub const OldEngine = hormiga.Engine(Shop.Storage, &.{ShipOrder});
/// A process with a changed workflow that did not get a new version.
pub const ChangedEngine = hormiga.Engine(Shop.Storage, &.{hormiga.Workflow("count", 1, workflows.count_without_first)});

pub const order: workflows.Order = .{ .customer = "Ana \"Hormiga\"", .parcels = "ab" };
pub const id = workflows.parcel_id;
pub const gpa = std.testing.allocator;

/// More rounds than any workflow of a test takes.
const rounds_max = 10_000;

/// A workflow as the storage has it.
pub const Saved = struct {
    input: hormiga.storage.Json,
    ending: ?hormiga.storage.Ending,
    outcome: hormiga.storage.Json,
    fence: u64,
    due_ms: u64,
    failed_attempts: u32,
    last_error: hormiga.storage.ErrorName,
    step_count: usize,
    has_failed_step: bool,
};

/// The storage in memory, and how a test reads it.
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
            .failed_attempts = workflow.failed_attempts,
            .last_error = workflow.last_error,
            .step_count = 0,
            .has_failed_step = false,
        };
        for (memory.steps[0..memory.step_count]) |*step| {
            if (step.workflow != index) continue;
            saved.step_count += 1;
            if (step.record.ending == .failed) saved.has_failed_step = true;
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
        pub const Engine = hormiga.Engine(Storage, &.{
            ShipOrder,
            ShipOrderInParallel,
            ShipOrder2,
            Count,
            CountInParallel,
            Chain,
            Deadlock,
            SameNameInParallel,
            SameNameLate,
            SameName,
            NamedStep,
            NestedStep,
            NestedStepsInParallel,
            OneNameBuffer,
            DroppedStep,
            UnawaitedStep,
            UnawaitedStepBeforeAnother,
            UnawaitedStepForever,
            SkippedStep,
            MovedStep,
            BorrowedStep,
            SharedName,
            Race,
            LateRace,
            UnfinishedInnerStep,
            NoStep,
        });

        backing: Backing,
        world: World = .{},
        storage: Storage = undefined,
        /// The time until an outside service answers. The engine may ask for a later poll than that.
        jump_ms_max: u64 = 20,
        steps_max: usize = hormiga.limits.steps_max,
        concurrent_steps_max: usize = hormiga.limits.concurrent_steps_max,
        storage_poll_interval_ms: u64 = hormiga.limits.storage_poll_interval_ms,

        pub fn init(shop: *Self) !void {
            shop.* = .{ .backing = undefined };
            try shop.backing.init();
            shop.world.now_ms = start_ms(Backing, shop.world.now_ms);
            shop.storage = .{ .inner = &shop.backing.inner, .world = &shop.world };
        }

        pub fn deinit(shop: *Self) void {
            shop.backing.deinit();
        }

        pub fn open(shop: *Self, comptime AnyEngine: type, concurrent_workflows_max: usize) !AnyEngine {
            return .init(gpa, .{
                .context = &shop.world,
                .storage = &shop.storage,
                .concurrent_workflows_max = concurrent_workflows_max,
                .steps_max = shop.steps_max,
                .concurrent_steps_max = shop.concurrent_steps_max,
                .storage_poll_interval_ms = shop.storage_poll_interval_ms,
                .seed = shop.world.now_ms,
                .features = .target(),
                .observe = World.observe,
            });
        }

        pub fn start(shop: *Self, engine: anytype, comptime Workflow: type, workflow_id: Uuid, input: Workflow.Input) !hormiga.storage.Started {
            return shop.wait(engine.start(Workflow, workflow_id, input, shop.world.now_ms));
        }

        /// The strings of a result lie in `strings`.
        pub fn status(shop: *Self, engine: anytype, comptime Workflow: type, workflow_id: Uuid, strings: *[hormiga.limits.json_bytes_max]u8) !hormiga.Status(Workflow) {
            return shop.wait(engine.status(Workflow, workflow_id, shop.world.now_ms, strings));
        }

        fn wait(shop: *Self, call: anytype) !@typeInfo(@TypeOf(call).WaitResult).error_union.payload {
            var pending = call;
            for (0..rounds_max) |_| {
                if (pending.wait_poll()) |answer| return answer;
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

//! The engine that a program makes: it joins a storage, the program's workflows and the scheduler.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const storage_module = @import("storage.zig");
const storage_port = @import("storage_port.zig");
const status_module = @import("status.zig");
const value = @import("value.zig");
const Event = @import("event.zig").Event;
const Execution = @import("execution.zig").Execution;
const Job = @import("workflow.zig").Job;
const Scheduler = @import("scheduler.zig").Scheduler;
const RunMemory = @import("progress.zig").Memory;

/// `workflows` are types that `Workflow` made. One kind can be there with several versions.
pub fn Engine(comptime Storage: type, comptime workflows: []const type) type {
    comptime storage_module.check(Storage);
    comptime check_workflows(workflows);
    comptime check_count(Storage, workflows.len);
    return struct {
        const Self = @This();
        const RenewLeaseCall = storage_port.Call(Storage, "renew_lease", storage_port.RenewLease, storage_module.LeaseStatus);
        const ClaimCall = storage_port.Call(Storage, "claim", storage_port.ClaimArguments, storage_module.Claimed);
        const FindAbandonedCall = storage_port.Call(Storage, "find_abandoned", storage_port.FindAbandoned, ?storage_module.Abandoned);

        /// What each workflow takes as its first argument.
        pub const Context = workflows[0].Context;

        pub const Options = struct {
            context: Context,
            storage: *Storage,
            /// The most workflows that run at once in this process. Each takes about 540 KiB with the default `steps_max`.
            concurrent_workflows_max: usize = 16,
            /// The most steps of one workflow. Each takes about 8 KiB for each of `concurrent_workflows_max`. The engine
            /// cannot run a saved workflow with more steps, and gets `TooManySteps`. So raise the number in each process
            /// before a workflow needs it, and do not lower it while such a workflow is unfinished.
            steps_max: usize = limits.steps_max,
            /// The most steps of one workflow that run at once. A workflow can start more, and the others wait. A step that
            /// waits for a new try does not count.
            concurrent_steps_max: usize = limits.concurrent_steps_max,
            /// From a random source, and another one in each process. It spreads the tries.
            seed: u64,
            /// From `stdx.platform.CpuFeatures.detect()`, once when the program starts.
            features: stdx.platform.CpuFeatures,
            /// How often an idle engine polls the storage for due workflows. Use a longer time if the storage charges for each
            /// request.
            storage_poll_interval_ms: u64 = limits.storage_poll_interval_ms,
            /// Hears each event. It must not call the engine.
            observe: *const fn (Context, *const Event) void = ignore,
        };

        /// What an execution needs beside its rules.
        const Memory = struct {
            job: [job_size]u8 align(job_alignment),
            write: storage_port.WriteCall(Storage),
            renew_lease: RenewLeaseCall,
        };

        /// It has one place in memory, because its parts point to each other.
        const Home = struct {
            scheduler: Scheduler,
            storage: *Storage,
            context: Context,
            observe: *const fn (Context, *const Event) void,
            claim: ClaimCall,
            find_abandoned: FindAbandonedCall,
            memories: []Memory,
            run_memory: RunMemory,
        };

        const registered = registered_of(workflows);
        const jobs = jobs_of(workflows);
        const job_size = largest(workflows, "size");
        const job_alignment = largest(workflows, "alignment");

        home: *Home,

        /// Allocates all that the engine ever uses.
        pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Self {
            std.debug.assert(options.concurrent_workflows_max > 0 and options.storage_poll_interval_ms > 0);
            std.debug.assert(options.steps_max > 0 and options.concurrent_steps_max > 0);
            if (@hasField(Storage, "steps_max")) std.debug.assert(options.steps_max <= options.storage.steps_max);
            const home = try gpa.create(Home);
            errdefer gpa.destroy(home);
            const executions = try gpa.alloc(Execution, options.concurrent_workflows_max);
            errdefer gpa.free(executions);
            const memories = try gpa.alloc(Memory, options.concurrent_workflows_max);
            errdefer gpa.free(memories);
            const run_memory: RunMemory = try .init(gpa, options.concurrent_workflows_max, options.steps_max);
            for (executions, memories, 0..) |*execution, *memory, index| {
                memory.write = .{ .storage = options.storage };
                memory.renew_lease = .{ .storage = options.storage };
                execution.init(&home.scheduler.shared, .{ .job = &memory.job, .run = run_memory.part(index, options.steps_max) }, memory.write.port(), memory.renew_lease.port());
            }
            home.storage = options.storage;
            home.context = options.context;
            home.observe = options.observe;
            home.claim = .{ .storage = options.storage };
            home.find_abandoned = .{ .storage = options.storage };
            home.memories = memories;
            home.run_memory = run_memory;
            home.scheduler = .{
                .shared = .{
                    .context = @ptrCast(options.context),
                    .listener = .{ .context = home, .on_event = on_event },
                    .features = options.features,
                    .seed = options.seed,
                    .concurrent_steps_max = options.concurrent_steps_max,
                },
                .executions = executions,
                .registered_workflows = &registered,
                .jobs = &jobs,
                .storage_poll_interval_ms = options.storage_poll_interval_ms,
                .claim = home.claim.port(),
                .find_abandoned = home.find_abandoned.port(),
            };
            return .{ .home = home };
        }

        /// Call `stop` and poll until `is_idle` first. If not, a call of the storage may still use the
        /// memory, and each workflow waits until its lease ends.
        pub fn deinit(engine: *Self, gpa: std.mem.Allocator) void {
            engine.home.run_memory.deinit(gpa);
            gpa.free(engine.home.scheduler.executions);
            gpa.free(engine.home.memories);
            gpa.destroy(engine.home);
            engine.* = undefined;
        }

        /// Saves a new workflow, and wakes this engine for it. It is a thing to wait for, and does
        /// nothing until its first poll. A second start with the same kind and ID gives `.exists` and
        /// changes nothing.
        pub fn start(engine: Self, comptime Workflow: type, id: stdx.uuid.Uuid, input: Workflow.Input, now_ms: u64) Start {
            comptime check_registered(workflows, Workflow);
            var pending: Start = .{ .home = engine.home, .kind = Workflow.kind, .version = Workflow.version, .id = id, .now_ms = now_ms };
            pending.is_too_long = std.meta.isError(value.write(Workflow.Input, &input, &pending.input, engine.home.scheduler.shared.features));
            return pending;
        }

        pub const Start = struct {
            home: *Home,
            kind: []const u8,
            version: u32,
            id: stdx.uuid.Uuid,
            now_ms: u64,
            input: storage_module.Json = .{},
            is_too_long: bool = false,
            call: ?storage_module.Pending(Storage, "start") = null,

            pub const WaitResult = (Storage.Error || value.WriteError)!storage_module.Started;
            /// For oruga. A storage waits for no promise.
            pub const waits_for_promise = false;

            pub fn wait_poll(pending: *Start) ?WaitResult {
                if (pending.is_too_long) return error.ValueUnwritable;
                if (pending.call == null) pending.call = pending.home.storage.start(.{
                    .kind = pending.kind,
                    .id = pending.id,
                    .version = pending.version,
                    .input = pending.input.slice(),
                    .now_ms = pending.now_ms,
                });
                const answer = pending.call.?.wait_poll() orelse return null;
                pending.home.scheduler.request_storage_poll(0);
                return answer;
            }

            pub fn wait_stop(pending: *Start) void {
                if (pending.call) |*call| call.wait_stop();
            }
        };

        /// Reads whether a workflow has ended, and with what. It is a thing to wait for, and does nothing until its
        /// first poll. It reads the result as the type that `Workflow` gives, whatever the version that saved it, and
        /// gives `error.SavedValueUnreadable` if that does not fit. The strings of the result lie in `strings`.
        pub fn status(engine: Self, comptime Workflow: type, id: stdx.uuid.Uuid, now_ms: u64, strings: *[limits.json_bytes_max]u8) status_module.FindStatus(Storage, Workflow) {
            return .{
                .call = engine.home.storage.find_status(.{ .kind = Workflow.kind, .id = id, .now_ms = now_ms }),
                .strings = strings,
                .features = engine.home.scheduler.shared.features,
            };
        }

        /// Makes the next call of `poll` claim due workflows. `start` does this by itself. Call it when the program
        /// started a workflow in another way.
        pub fn wake(engine: Self) void {
            engine.home.scheduler.request_storage_poll(0);
        }

        /// Goes on with each workflow. Call it in each round of the event loop, with the time in
        /// milliseconds since 1970. It gives the time at which to call it if nothing happens before.
        pub fn poll(engine: Self, now_ms: u64) u64 {
            return engine.home.scheduler.poll(now_ms);
        }

        /// Claims no more work, and stops each function at its current wait. Poll on until `is_idle`. Then
        /// another process can go on with the workflows at once.
        pub fn stop(engine: Self) void {
            engine.home.scheduler.shared.stopping = true;
        }

        pub fn is_idle(engine: Self) bool {
            return engine.home.scheduler.is_idle();
        }

        fn on_event(context: *anyopaque, event: *const Event) void {
            const home: *Home = @ptrCast(@alignCast(context));
            home.observe(home.context, event);
        }

        fn ignore(_: Context, _: *const Event) void {}
    };
}

fn registered_of(comptime workflows: []const type) [workflows.len]storage_module.RegisteredWorkflow {
    var registered: [workflows.len]storage_module.RegisteredWorkflow = undefined;
    for (workflows, &registered) |Workflow, *name| name.* = .{ .kind = Workflow.kind, .version = Workflow.version };
    return registered;
}

fn jobs_of(comptime workflows: []const type) [workflows.len]*const Job.Calls {
    var jobs: [workflows.len]*const Job.Calls = undefined;
    for (workflows, &jobs) |Workflow, *calls| calls.* = &Workflow.calls;
    return jobs;
}

fn largest(comptime workflows: []const type, comptime name: []const u8) usize {
    var size: usize = 1;
    for (workflows) |Workflow| size = @max(size, @field(Workflow.calls, name));
    return size;
}

fn check_registered(comptime workflows: []const type, comptime Workflow: type) void {
    for (workflows) |other| if (other == Workflow) return;
    @compileError("the engine does not have the workflow '" ++ Workflow.kind ++ "'");
}

/// A storage can have a limit of its own, as `registered_workflows_max`.
fn check_count(comptime Storage: type, comptime count: usize) void {
    if (@hasDecl(Storage, "registered_workflows_max") and count > Storage.registered_workflows_max)
        @compileError(@typeName(Storage) ++ " takes fewer workflows in one engine, see its `registered_workflows_max`");
}

fn check_workflows(comptime workflows: []const type) void {
    if (workflows.len == 0) @compileError("an engine needs a workflow");
    for (workflows, 0..) |Workflow, index| {
        if (Workflow.Context != workflows[0].Context)
            @compileError("the workflow '" ++ Workflow.kind ++ "' takes another context than '" ++ workflows[0].kind ++ "'");
        for (workflows[0..index]) |other| {
            if (std.mem.eql(u8, other.kind, Workflow.kind) and other.version == Workflow.version)
                @compileError("two workflows are '" ++ Workflow.kind ++ "' with the same version");
        }
    }
}

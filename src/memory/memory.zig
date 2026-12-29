//! A storage in memory, for tests and for a program that you run while you write it. A workflow in it
//! survives a stop of the engine, and not the end of the process.
//!
//! Each call ends at its first poll. It keeps ended workflows, so it is full after
//! `Options.workflows_max` of them.
const std = @import("std");
const stdx = @import("stdx");
const storage = @import("../storage.zig");

const Uuid = stdx.uuid.Uuid;

pub const Options = struct {
    /// Each takes about 8 KiB.
    workflows_max: usize,
    /// The finished steps of all workflows together. Each takes about 4 KiB.
    steps_max: usize,
};

pub const Workflow = struct {
    kind: storage.Kind,
    id: Uuid,
    version: u32,
    input: storage.Json,
    /// Null until the workflow ends.
    ending: ?storage.Ending,
    /// The result, or the name of the terminal error.
    outcome: storage.Json,
    fence: u64,
    /// When a process may claim it: the next try, or the end of the lease of the process that has it.
    due_ms: u64,
    retries: u32,
    failed_attempts: u32,
    last_step_ms: u64,
    last_error: storage.ErrorName,
};

const Step = struct { workflow: usize, record: storage.StepRecord };

pub const Memory = struct {
    workflows: []Workflow,
    workflow_count: usize = 0,
    steps: []Step,
    step_count: usize = 0,

    /// `NoSpaceLeft` says that `Options.workflows_max` or `Options.steps_max` is reached. `TooManySteps` says
    /// that a workflow has more saved steps than the engine's `steps_max`.
    pub const Error = error{ NoSpaceLeft, TooManySteps };

    const ClaimArguments = struct { storage.ClaimRequest, *storage.Record };
    const SaveArguments = struct { storage.Lease, storage.Step };
    const RetryArguments = struct { storage.Lease, storage.Retry };
    const RenewLeaseArguments = struct { storage.Lease, u64 };
    const EndArguments = struct { storage.Lease, storage.End };

    pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Memory {
        const workflows = try gpa.alloc(Workflow, options.workflows_max);
        errdefer gpa.free(workflows);
        return .{ .workflows = workflows, .steps = try gpa.alloc(Step, options.steps_max) };
    }

    pub fn deinit(memory: *Memory, gpa: std.mem.Allocator) void {
        gpa.free(memory.steps);
        gpa.free(memory.workflows);
        memory.* = undefined;
    }

    pub fn start(memory: *Memory, new: storage.StartRequest) Call(apply_start) {
        return .{ .memory = memory, .arguments = new };
    }

    pub fn claim(memory: *Memory, request: storage.ClaimRequest, record: *storage.Record) Call(apply_claim) {
        return .{ .memory = memory, .arguments = .{ request, record } };
    }

    pub fn save_step(memory: *Memory, lease: storage.Lease, step: storage.Step) Call(apply_save_step) {
        return .{ .memory = memory, .arguments = .{ lease, step } };
    }

    pub fn retry(memory: *Memory, lease: storage.Lease, next_try: storage.Retry) Call(apply_retry) {
        return .{ .memory = memory, .arguments = .{ lease, next_try } };
    }

    pub fn renew_lease(memory: *Memory, lease: storage.Lease, until_ms: u64) Call(apply_renew_lease) {
        return .{ .memory = memory, .arguments = .{ lease, until_ms } };
    }

    pub fn end(memory: *Memory, lease: storage.Lease, ended: storage.End) Call(apply_end) {
        return .{ .memory = memory, .arguments = .{ lease, ended } };
    }

    pub fn find_abandoned(memory: *Memory, due_before_ms: u64) Call(apply_find_abandoned) {
        return .{ .memory = memory, .arguments = due_before_ms };
    }

    pub fn find_status(memory: *Memory, wanted: storage.StatusRequest) Call(apply_find_status) {
        return .{ .memory = memory, .arguments = wanted };
    }

    /// The workflow with this kind and ID, as it is saved now. It is valid until the next change.
    pub fn find(memory: *const Memory, kind: []const u8, id: Uuid) ?*const Workflow {
        return &memory.workflows[memory.index_of(kind, id) orelse return null];
    }

    fn index_of(memory: *const Memory, kind: []const u8, id: Uuid) ?usize {
        for (memory.workflows[0..memory.workflow_count], 0..) |*workflow, index| {
            if (std.meta.eql(workflow.id, id) and std.mem.eql(u8, workflow.kind.slice(), kind)) return index;
        }
        return null;
    }

    /// The workflow that this lease may write to.
    fn index_held(memory: *const Memory, lease: storage.Lease) ?usize {
        const index = memory.index_of(lease.kind, lease.id) orelse return null;
        const workflow = &memory.workflows[index];
        return if (workflow.ending == null and workflow.fence == lease.fence) index else null;
    }

    fn apply_start(memory: *Memory, new: storage.StartRequest) Error!storage.Started {
        if (memory.index_of(new.kind, new.id) != null) return .exists;
        if (memory.workflow_count == memory.workflows.len) return error.NoSpaceLeft;
        memory.workflows[memory.workflow_count] = .{
            .kind = storage.Kind.from(new.kind).?,
            .id = new.id,
            .version = new.version,
            .input = storage.Json.from(new.input).?,
            .ending = null,
            .outcome = .{},
            .fence = 0,
            .due_ms = new.now_ms,
            .retries = 0,
            .failed_attempts = 0,
            .last_step_ms = new.now_ms,
            .last_error = .{},
        };
        memory.workflow_count += 1;
        return .started;
    }

    fn apply_claim(memory: *Memory, arguments: ClaimArguments) Error!storage.Claimed {
        const request, const record = arguments;
        const index = memory.first_due(request.registered_workflows) orelse return .{ .none_due = null };
        const workflow = &memory.workflows[index];
        if (workflow.due_ms > request.now_ms) return .{ .none_due = workflow.due_ms };
        workflow.fence += 1;
        workflow.due_ms = request.lease_until_ms;
        record.kind = workflow.kind;
        record.id = workflow.id;
        record.version = workflow.version;
        record.fence = workflow.fence;
        record.input = workflow.input;
        record.retries = workflow.retries;
        record.failed_attempts = workflow.failed_attempts;
        record.last_step_ms = workflow.last_step_ms;
        record.last_error = workflow.last_error;
        record.step_count = 0;
        for (memory.steps[0..memory.step_count]) |*step| {
            if (step.workflow != index) continue;
            if (record.step_count == record.steps.len) return error.TooManySteps;
            record.steps[record.step_count] = step.record;
            record.step_count += 1;
        }
        return .claimed;
    }

    fn first_due(memory: *const Memory, registered: []const storage.RegisteredWorkflow) ?usize {
        var first: ?usize = null;
        for (memory.workflows[0..memory.workflow_count], 0..) |*workflow, index| {
            if (workflow.ending != null or !is_registered(workflow, registered)) continue;
            if (first == null or workflow.due_ms < memory.workflows[first.?].due_ms) first = index;
        }
        return first;
    }

    fn is_registered(workflow: *const Workflow, registered: []const storage.RegisteredWorkflow) bool {
        for (registered) |name| {
            if (workflow.version == name.version and std.mem.eql(u8, workflow.kind.slice(), name.kind)) return true;
        }
        return false;
    }

    fn apply_save_step(memory: *Memory, arguments: SaveArguments) Error!storage.Saved {
        const lease, const step = arguments;
        const index = memory.index_held(lease) orelse return .lost;
        for (memory.steps[0..memory.step_count]) |*other| {
            if (other.workflow != index or !std.meta.eql(other.record.id, step.id)) continue;
            if (std.mem.eql(u8, other.record.name.slice(), step.name)) return .exists;
        }
        if (memory.step_count == memory.steps.len) return error.NoSpaceLeft;
        memory.steps[memory.step_count] = .{ .workflow = index, .record = .{
            .name = storage.StepName.from(step.name).?,
            .id = step.id,
            .ending = step.ending,
            .text = storage.Json.from(step.text).?,
        } };
        memory.step_count += 1;
        const workflow = &memory.workflows[index];
        workflow.retries = 0;
        workflow.failed_attempts = 0;
        workflow.last_step_ms = step.now_ms;
        workflow.last_error = .{};
        return .saved;
    }

    fn apply_retry(memory: *Memory, arguments: RetryArguments) Error!storage.LeaseStatus {
        const lease, const next_try = arguments;
        const workflow = &memory.workflows[memory.index_held(lease) orelse return .lost];
        workflow.due_ms = next_try.due_ms;
        workflow.retries = next_try.retries;
        workflow.failed_attempts = next_try.failed_attempts;
        workflow.last_error = .cut(next_try.last_error);
        return .held;
    }

    fn apply_renew_lease(memory: *Memory, arguments: RenewLeaseArguments) Error!storage.LeaseStatus {
        const lease, const until_ms = arguments;
        memory.workflows[memory.index_held(lease) orelse return .lost].due_ms = until_ms;
        return .held;
    }

    fn apply_end(memory: *Memory, arguments: EndArguments) Error!storage.LeaseStatus {
        const lease, const ended = arguments;
        const workflow = &memory.workflows[memory.index_held(lease) orelse return .lost];
        workflow.ending = ended.ending;
        workflow.outcome = storage.Json.from(ended.text).?;
        return .held;
    }

    fn apply_find_abandoned(memory: *Memory, due_before_ms: u64) Error!?storage.Abandoned {
        var oldest: ?*const Workflow = null;
        for (memory.workflows[0..memory.workflow_count]) |*workflow| {
            if (workflow.ending != null or workflow.due_ms >= due_before_ms) continue;
            if (oldest == null or workflow.due_ms < oldest.?.due_ms) oldest = workflow;
        }
        const workflow = oldest orelse return null;
        return .{ .kind = workflow.kind, .id = workflow.id, .version = workflow.version, .due_ms = workflow.due_ms };
    }

    fn apply_find_status(memory: *Memory, wanted: storage.StatusRequest) Error!storage.Status {
        const workflow = memory.find(wanted.kind, wanted.id) orelse return .not_found;
        const ending = workflow.ending orelse return .running;
        return .{ .ended = .{ .ending = ending, .text = workflow.outcome } };
    }
};

/// A call that is done at its first poll. `apply` does its work.
fn Call(comptime apply: anytype) type {
    const info = @typeInfo(@TypeOf(apply)).@"fn";
    return struct {
        memory: *Memory,
        arguments: info.params[1].type.?,

        pub const WaitResult = info.return_type.?;

        pub fn wait_poll(call: *@This()) ?WaitResult {
            return apply(call.memory, call.arguments);
        }

        pub fn wait_stop(_: *@This()) void {}
    };
}

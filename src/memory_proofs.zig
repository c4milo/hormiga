//! The proofs of the storage in memory (`zig build prove -Dsapo`).
//!
//! The storage holds one workflow in any state, with one saved step or none. Each proof makes one call, which
//! can be any, with any fence and any time. What holds for one call from any state holds for any number of
//! calls. The kind, the ID and the name of the step are fixed, and a text has one byte.
//! The limit of a JSON text is smaller here, as build/prove.zig says.
const sapo = @import("sapo");
const storage = @import("storage.zig");
const Memory = @import("memory/memory.zig").Memory;
const Workflow = @import("memory/memory.zig").Workflow;

const kind = "k";
const registered = [_]storage.RegisteredWorkflow{.{ .kind = kind, .version = 1 }};

/// The parts of the storage that a call could change.
const Seen = struct {
    fence: u64,
    due_ms: u64,
    retries: u32,
    ending: ?storage.Ending,
    outcome: ?u8,
    step: ?u8,

    fn of(memory: *const Memory) Seen {
        const workflow = &memory.workflows[0];
        return .{
            .fence = workflow.fence,
            .due_ms = workflow.due_ms,
            .retries = workflow.retries,
            .ending = workflow.ending,
            .outcome = if (workflow.outcome.len == 0) null else workflow.outcome.bytes[0],
            .step = if (memory.step_count == 0) null else memory.steps[0].record.text.bytes[0],
        };
    }
};

var workflows: [1]Workflow = undefined;
var steps: [1]@typeInfo(@FieldType(Memory, "steps")).pointer.child = undefined;
var record: storage.Record = undefined;
var record_steps: [1]storage.StepRecord = undefined;

fn any_state(step_count: u1) Memory {
    workflows[0] = .{
        .kind = storage.Kind.from(kind).?,
        .id = .nil,
        .version = 1,
        .input = any_text(),
        .ending = sapo.any(?storage.Ending),
        .outcome = .{},
        .fence = sapo.any(u64),
        .due_ms = sapo.any(u64),
        .retries = sapo.any(u32),
        .failed_attempts = sapo.any(u32),
        .last_step_ms = sapo.any(u64),
        .last_error = .{},
    };
    if (workflows[0].ending != null) workflows[0].outcome = any_text();
    // It would take a process 584 million years to get there, with a claim in each nanosecond.
    sapo.assume(workflows[0].fence < 0xffff_ffff_ffff_ffff);
    steps[0] = .{ .workflow = 0, .record = .{ .name = storage.StepName.from("s").?, .id = null, .ending = .completed, .text = any_text() } };
    return .{ .workflows = &workflows, .workflow_count = 1, .steps = &steps, .step_count = step_count };
}

fn any_text() storage.Json {
    var text: storage.Json = .{ .len = 1 };
    text.bytes[0] = sapo.any(u8);
    return text;
}

const Write = enum { save_step, retry, renew_lease, end };

/// True when the storage refused the write because of its fence.
fn write_any(memory: *Memory, comptime write: Write, fence: u64) bool {
    const lease: storage.Lease = .{ .kind = kind, .id = .nil, .fence = fence };
    const text = [1]u8{sapo.any(u8)};
    var call = switch (write) {
        .save_step => memory.save_step(lease, .{ .name = "s", .id = null, .ending = .completed, .text = &text, .now_ms = sapo.any(u64) }),
        .retry => memory.retry(lease, .{ .due_ms = sapo.any(u64), .retries = sapo.any(u32), .failed_attempts = sapo.any(u32), .last_error = "E" }),
        .renew_lease => memory.renew_lease(lease, sapo.any(u64)),
        .end => memory.end(lease, .{ .ending = sapo.any(storage.Ending), .text = &text, .now_ms = sapo.any(u64) }),
    };
    return (call.wait_poll().? catch return false) == .lost;
}

fn is_same(before: Seen, after: Seen) bool {
    return before.fence == after.fence and before.due_ms == after.due_ms and before.retries == after.retries and
        before.ending == after.ending and before.outcome == after.outcome and before.step == after.step;
}

/// What must hold for each write, from any state and with any fence.
fn check_write(comptime write: Write, step_count: u1) void {
    var memory = any_state(step_count);
    const before: Seen = .of(&memory);
    const fence = sapo.any(u64);
    const is_lost = write_any(&memory, write, fence);
    const after: Seen = .of(&memory);
    sapo.cover(!is_lost, "a write is taken");
    sapo.cover(is_lost, "a write is refused");
    sapo.assert(after.fence == before.fence, "a write leaves the fence");
    if (fence != before.fence) sapo.assert(is_lost, "only the last process that claimed the workflow writes");
    if (is_lost) sapo.assert(is_same(before, after), "a refused write changes nothing");
    sapo.assert(before.step == null or after.step == before.step, "a saved result never changes");
    if (before.ending != null) sapo.assert(is_same(before, after), "nothing changes an ended workflow");
}
const write_options: sapo.Options = .{ .unwind = 18 };

/// Two proofs for `save_step`, because one of both states takes too much memory.
pub fn proof_a_first_save_keeps_what_is_saved() void {
    check_write(.save_step, 0);
}
pub const proof_a_first_save_keeps_what_is_saved_options: sapo.Options = write_options;

pub fn proof_a_second_save_keeps_what_is_saved() void {
    check_write(.save_step, 1);
}
pub const proof_a_second_save_keeps_what_is_saved_options: sapo.Options = write_options;

pub fn proof_retry_keeps_what_is_saved() void {
    check_write(.retry, sapo.any(u1));
}
pub const proof_retry_keeps_what_is_saved_options: sapo.Options = write_options;

pub fn proof_renew_lease_keeps_what_is_saved() void {
    check_write(.renew_lease, sapo.any(u1));
}
pub const proof_renew_lease_keeps_what_is_saved_options: sapo.Options = write_options;

pub fn proof_end_keeps_what_is_saved() void {
    check_write(.end, sapo.any(u1));
}
pub const proof_end_keeps_what_is_saved_options: sapo.Options = write_options;

pub fn proof_a_claim_gives_a_higher_fence() void {
    var memory = any_state(sapo.any(u1));
    const before: Seen = .of(&memory);
    record.steps = &record_steps;
    var call = memory.claim(.{ .registered_workflows = &registered, .now_ms = sapo.any(u64), .lease_until_ms = sapo.any(u64) }, &record);
    const claimed = (call.wait_poll().? catch unreachable) == .claimed;
    const after: Seen = .of(&memory);
    sapo.cover(claimed and before.step != null, "a process claims a workflow with a step");
    if (!claimed) return sapo.assert(is_same(before, after), "a claim of nothing changes nothing");
    sapo.assert(before.ending == null, "no process claims an ended workflow");
    sapo.assert(after.fence == before.fence + 1 and record.fence == after.fence, "the fence is one higher");
    sapo.assert(after.step == before.step and after.ending == null, "a claim leaves what is saved");
    sapo.assert(record.step_count == memory.step_count, "the process gets each saved step");
    if (before.step) |step| sapo.assert(record.steps[0].text.bytes[0] == step, "the process gets the saved result");
}
pub const proof_a_claim_gives_a_higher_fence_options: sapo.Options = .{ .unwind = 18 };

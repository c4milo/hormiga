//! Where one run of a workflow is: its finished steps, the steps that run now, and what they ask of the
//! engine. A step and the engine talk through this struct alone, so a step knows no storage.
const std = @import("std");
const stdx = @import("stdx");
const key_module = @import("key.zig");
const limits = @import("limits.zig");
const retry = @import("retry.zig");
const storage = @import("storage.zig");
const value = @import("value.zig");
const known_step = @import("known_step.zig");
const State = @import("step_state.zig").State;

const KnownStep = known_step.KnownStep;
const Names = known_step.Names;
const Uuid = stdx.uuid.Uuid;

/// The memory of all runs, which the engine allocates once, or the part of one run, which `part` gives.
pub const Memory = struct {
    steps: []storage.StepRecord,
    /// The saved steps, and those that this run started. Each one keeps its place until the run ends.
    known: []KnownStep,
    /// Where the strings of each result lie. The first is the input's.
    strings: [][limits.json_bytes_max]u8,

    pub fn init(gpa: std.mem.Allocator, runs_max: usize, steps_max: usize) error{OutOfMemory}!Memory {
        const steps = try gpa.alloc(storage.StepRecord, runs_max * steps_max);
        errdefer gpa.free(steps);
        const known = try gpa.alloc(KnownStep, runs_max * steps_max);
        errdefer gpa.free(known);
        return .{ .steps = steps, .known = known, .strings = try gpa.alloc([limits.json_bytes_max]u8, runs_max * (steps_max + 1)) };
    }

    pub fn deinit(memory: *const Memory, gpa: std.mem.Allocator) void {
        gpa.free(memory.strings);
        gpa.free(memory.known);
        gpa.free(memory.steps);
    }

    /// The memory of one run.
    pub fn part(memory: *const Memory, index: usize, steps_max: usize) Memory {
        return .{
            .steps = memory.steps[index * steps_max ..][0..steps_max],
            .known = memory.known[index * steps_max ..][0..steps_max],
            .strings = memory.strings[index * (steps_max + 1) ..][0 .. steps_max + 1],
        };
    }
};

pub const Progress = struct {
    /// The first `step_count` steps are saved. Those after them, up to `finished_count`, wait for the engine to save them.
    record: *storage.Record,
    finished_count: u32,
    /// The answers that the function may have. They are the first ones of the record.
    released_count: u32 = 0,
    /// The steps that have an answer, and those that this run started.
    known_count: usize,
    memory: *const Memory,
    features: stdx.platform.CpuFeatures,
    seed: u64,
    concurrent_steps_max: usize,
    /// The time of the engine's last poll.
    now_ms: u64 = 0,

    /// The steps that the function polled and whose answer it does not have yet, the oldest first.
    active: std.DoublyLinkedList = .{},
    /// The steps whose call runs, without those that polled another step, that moved, or that the function no longer polls.
    running_count: usize = 0,
    /// Since when the function waits for a later answer than that of `missing_step`.
    missing_since_ms: ?u64 = null,
    /// The step whose call is polled now.
    current: ?*State = null,
    /// A step could not start in the last poll, because too many others ran.
    is_slot_wanted: bool = false,
    /// The first error that pauses this run. No step starts after it.
    pause_error: ?PauseError = null,
    /// The engine stops the run: no step may start.
    stopping: bool = false,

    pub const PauseError = struct { err: anyerror, step: ?Names };
    pub const Options = struct { features: stdx.platform.CpuFeatures, seed: u64, concurrent_steps_max: usize };

    pub fn init(record: *storage.Record, memory: *const Memory, options: Options) Progress {
        for (record.steps[0..record.step_count], memory.known[0..record.step_count], 0..) |*step, *known, index|
            known.* = .{ .names = .{ .name = step.name, .id = step.id }, .phase = .saved, .index = index };
        return .{
            .record = record,
            .finished_count = record.step_count,
            .known_count = record.step_count,
            .memory = memory,
            .features = options.features,
            .seed = options.seed,
            .concurrent_steps_max = options.concurrent_steps_max,
        };
    }

    /// Gives the function the next saved answer if it waits for it. One at a time and in the order of the saves, as the
    /// function got them when they were new. So each run takes the same path, and a step gets its own result, even if the
    /// function starts two steps with one name.
    pub fn begin_poll(progress: *Progress, now_ms: u64) void {
        progress.now_ms = now_ms;
        progress.is_slot_wanted = false;
        progress.released_count += @intFromBool(progress.can_release());
    }

    /// The function must poll each step that it started until it has the answer. Otherwise the step can never end, or
    /// its answer is lost, so the run pauses.
    pub fn end_poll(progress: *Progress) void {
        var node = progress.active.first;
        while (node) |this| {
            node = this.next;
            const step: *KnownStep = @fieldParentPtr("node", this);
            if (!step.is_polled) progress.pause_unawaited(step);
            step.is_polled = false;
        }
        progress.check_missing_step();
    }

    /// The function may wait for something else before it polls that step, but not for long: a workflow that was changed
    /// never polls it, and would keep other workflows out of the engine.
    fn check_missing_step(progress: *Progress) void {
        const step = progress.missing_step() orelse {
            progress.missing_since_ms = null;
            return;
        };
        // A clock that steps back must not put this off.
        const since_ms = @min(progress.missing_since_ms orelse progress.now_ms, progress.now_ms);
        progress.missing_since_ms = since_ms;
        if (progress.now_ms >= since_ms + limits.missing_step_timeout_ms) progress.pause(error.StepNotAwaited, step.names);
    }

    /// The function has ended. Pauses the run if the function has not taken the answer of a step that it started. Gives
    /// false when the run must pause.
    pub fn check_end(progress: *Progress) bool {
        if (progress.active.first) |first| progress.pause_unawaited(@fieldParentPtr("node", first));
        return progress.pause_error == null;
    }

    fn pause_unawaited(progress: *Progress, step: *KnownStep) void {
        progress.remove(step, .gone);
        progress.pause(error.StepNotAwaited, step.names);
    }

    /// The function no longer has to poll the step.
    pub fn remove(progress: *Progress, step: *KnownStep, phase: KnownStep.Phase) void {
        if (step.phase == .given or step.phase == .gone) return;
        if (step.phase == .calls) progress.running_count -= 1;
        progress.active.remove(&step.node);
        step.phase = phase;
    }

    /// Finds the saved answer of a new step, or puts the step into the queue.
    pub fn find_saved(progress: *Progress, state: *State) void {
        // The names and the order of the steps can come from an input, so an error there must not end
        // the process. It would also end each process that claims the workflow next.
        if (progress.pause_error != null) return state.leave(.paused);
        progress.admit(state) catch |err| {
            state.leave(.paused);
            progress.pause(err, if (storage.StepName.from(state.name)) |name| .{ .name = name, .id = state.id } else null);
        };
    }

    /// The step made a mistake that pauses the run, so an answer of its call must not be saved.
    pub fn block(progress: *Progress, step: *KnownStep, err: anyerror) void {
        if (step.phase == .calls) {
            progress.running_count -= 1;
            step.phase = .blocked;
        }
        progress.pause(err, step.names);
    }

    /// The first of two steps with one name goes on, and it is the same one in each run. The second one would share its result.
    fn admit(progress: *Progress, state: *State) error{ StepNameInvalid, StepNameUsedTwice, TooManySteps }!void {
        if (!key_module.is_part(state.name, limits.step_name_bytes_max)) return error.StepNameInvalid;
        const known = if (progress.find(state.name, state.id)) |saved| saved: {
            if (saved.phase != .saved) return error.StepNameUsedTwice;
            saved.phase = .finished;
            break :saved saved;
        } else new: {
            if (progress.known_count == progress.record.steps.len) return error.TooManySteps;
            const new = &progress.memory.known[progress.known_count];
            new.* = .{ .names = .{ .name = storage.StepName.from(state.name).?, .id = state.id } };
            progress.known_count += 1;
            break :new new;
        };
        progress.active.append(&known.node);
        state.known = known;
        state.phase = .active;
    }

    /// Gives true when the call of the step may start.
    pub fn start(progress: *Progress, step: *KnownStep) bool {
        if (progress.running_count == progress.concurrent_steps_max) {
            progress.is_slot_wanted = true;
            return false;
        }
        if (progress.pause_error != null) return false;
        if (step.phase == .queued) {
            step.retries = progress.record.retries;
            step.failed_attempts = progress.record.failed_attempts;
        }
        step.phase = .calls;
        progress.running_count += 1;
        return true;
    }

    /// Where a step writes its answer before `finish`.
    pub fn next_text(progress: *Progress) *storage.Json {
        return &progress.record.steps[progress.finished_count].text;
    }

    /// The step has its answer in `next_text`, and waits for the engine to save it.
    pub fn finish(progress: *Progress, state: *State, ending: storage.Ending) void {
        const known = state.known.?;
        known.index = progress.finished_count;
        const step = &progress.record.steps[known.index];
        step.name = known.names.name;
        step.id = known.names.id;
        step.ending = ending;
        progress.finished_count += 1;
        progress.running_count -= 1;
        known.phase = .finished;
    }

    /// The result of a finished step. Its strings live as long as the run.
    pub fn read_step(progress: *Progress, comptime T: type, index: usize) value.ReadError!T {
        return value.read(T, progress.record.steps[index].text.slice(), &progress.memory.strings[index + 1], progress.features);
    }

    pub fn read_input(progress: *Progress, comptime T: type) value.ReadError!T {
        return value.read(T, progress.record.input.slice(), &progress.memory.strings[0], progress.features);
    }

    /// The key of the step whose call is polled now.
    pub fn key(progress: *Progress) []const u8 {
        const state = progress.current orelse @panic("run.key() was called outside wait_poll and wait_stop of a step's call");
        return state.key();
    }

    /// Another number for each name, process and claim.
    pub fn random(progress: *const Progress, name: []const u8) u64 {
        return stdx.hash.xxh64(.scalar, progress.seed ^ progress.record.fence, name);
    }

    /// The run cannot go on with a saved answer, so it pauses.
    pub fn refuse_answer(progress: *Progress, state: *State, err: anyerror) void {
        progress.pause(err, state.known.?.names);
        state.leave(.paused);
    }

    pub fn has_unsaved(progress: *const Progress) bool {
        return progress.finished_count > progress.record.step_count;
    }

    /// Whether the function waits for the next saved answer. If it does not, it may still be on its way to that step, and
    /// must not get a later answer first.
    pub fn can_release(progress: *const Progress) bool {
        return progress.released_count < progress.record.step_count and progress.waits_for(progress.released_count, progress.released_count + 1);
    }

    /// Whether the function waits for one of the finished steps from `first` to before `end`.
    fn waits_for(progress: *const Progress, first: usize, end: usize) bool {
        var node = progress.active.first;
        while (node) |this| : (node = this.next) {
            const step: *const KnownStep = @fieldParentPtr("node", this);
            if (step.phase == .finished and step.index >= first and step.index < end) return true;
        }
        return false;
    }

    /// The saved step that the function must poll before it gets a later answer, which it waits for already.
    fn missing_step(progress: *const Progress) ?*const KnownStep {
        if (progress.released_count == progress.record.step_count) return null;
        // A step that an earlier run saved has the same place in both lists.
        const next = &progress.memory.known[progress.released_count];
        return if (next.phase == .saved and progress.waits_for(progress.released_count + 1, progress.record.step_count)) next else null;
    }

    /// Whether another poll would start a step at once.
    pub fn can_start(progress: *const Progress) bool {
        return progress.is_slot_wanted and progress.pause_error == null and progress.running_count < progress.concurrent_steps_max;
    }

    /// Whether no step can go on before a later try, so another process could have the workflow until then.
    pub fn is_stalled(progress: *const Progress) bool {
        if (progress.running_count > 0 or progress.has_unsaved() or progress.can_release() or progress.can_start()) return false;
        return progress.pause_error != null or (progress.active.first != null and progress.missing_step() == null);
    }

    /// Each active step starts to count its failed tries again, because another step has finished.
    pub fn forget_failures(progress: *const Progress) void {
        var steps = progress.tried_steps();
        while (steps.next()) |step| step.failed_attempts = 0;
    }

    pub fn pause(progress: *Progress, err: anyerror, step: ?Names) void {
        if (progress.pause_error == null) progress.pause_error = .{ .err = err, .step = step };
    }

    /// The step with the most failed tries, or the oldest one if none has more.
    pub fn most_failed_step(progress: *const Progress) ?*KnownStep {
        var most_failed = progress.oldest() orelse return null;
        var steps = progress.tried_steps();
        while (steps.next()) |step| {
            if (step.failed_attempts > most_failed.failed_attempts) most_failed = step;
        }
        return most_failed;
    }

    /// The next run goes on with the counts of the step that failed most often, and with the longest wait of a step.
    pub fn keep_counts(progress: *const Progress) void {
        const step = progress.most_failed_step() orelse return;
        const record = progress.record;
        record.retries = @max(record.retries, progress.most_retries());
        record.failed_attempts = @max(record.failed_attempts, step.failed_attempts);
        if (progress.pause_error != null) return;
        // The last try decides, so a step that was not tried in this run changes nothing.
        if (step.phase == .waits or step.has_failed()) record.last_error = retry.failure_name(step.last_error);
    }

    /// The retries of the step without an answer that has the most, also if the function no longer polls it.
    pub fn most_retries(progress: *const Progress) u32 {
        var retries: u32 = 0;
        for (progress.memory.known[0..progress.known_count]) |*step| {
            if (step.phase != .finished and step.phase != .given) retries = @max(retries, step.retries);
        }
        return retries;
    }

    pub fn oldest(progress: *const Progress) ?*KnownStep {
        var steps = progress.tried_steps();
        return steps.next();
    }

    /// The active steps that call or wait for a new try, the oldest first.
    pub fn tried_steps(progress: *const Progress) known_step.TriedSteps {
        return .{ .node = progress.active.first };
    }

    /// When the next step tries again, or the highest number if no step does.
    pub fn next_retry_ms(progress: *const Progress) u64 {
        var next_ms: u64 = std.math.maxInt(u64);
        // The end of a step that runs polls the workflow again.
        if (progress.running_count == progress.concurrent_steps_max or progress.pause_error != null) return next_ms;
        var steps = progress.tried_steps();
        while (steps.next()) |step| {
            if (step.phase == .waits) next_ms = @min(next_ms, step.retry_at_ms);
        }
        return next_ms;
    }

    fn find(progress: *const Progress, name: []const u8, id: ?Uuid) ?*KnownStep {
        for (progress.memory.known[0..progress.known_count]) |*step| if (step.names.eql(name, id)) return step;
        return null;
    }
};

test "a step that has left does not change the list when it leaves again" {
    var progress: Progress = undefined;
    progress.active = .{};
    var steps: [3]KnownStep = @splat(.{ .names = .{ .name = .{}, .id = null } });
    for (&steps) |*step| progress.active.append(&step.node);
    for ([_]usize{ 0, 1, 0 }) |index| progress.remove(&steps[index], .gone);
    try std.testing.expectEqual(&steps[2].node, progress.active.first);
    try std.testing.expectEqual(&steps[2].node, progress.active.last);
}

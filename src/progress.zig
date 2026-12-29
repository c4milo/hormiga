//! Where one run of a workflow is: its finished steps, the steps that run now, and what they ask of the
//! engine. A step and the engine talk through this struct alone, so a step knows no storage.
const std = @import("std");
const stdx = @import("stdx");
const key_module = @import("key.zig");
const limits = @import("limits.zig");
const retry = @import("retry.zig");
const storage = @import("storage.zig");
const value = @import("value.zig");
const step_state = @import("step_state.zig");

const Names = step_state.Names;
const State = step_state.State;
const Uuid = stdx.uuid.Uuid;

/// The memory of all runs, which the engine allocates once, or the part of one run, which `part` gives.
pub const Memory = struct {
    steps: []storage.StepRecord,
    /// Whether this run asked for each finished step.
    used: []bool,
    /// Where the strings of each result lie. The first is the input's.
    strings: [][limits.json_bytes_max]u8,

    pub fn init(gpa: std.mem.Allocator, runs_max: usize, steps_max: usize) error{OutOfMemory}!Memory {
        const steps = try gpa.alloc(storage.StepRecord, runs_max * steps_max);
        errdefer gpa.free(steps);
        const used = try gpa.alloc(bool, runs_max * steps_max);
        errdefer gpa.free(used);
        return .{ .steps = steps, .used = used, .strings = try gpa.alloc([limits.json_bytes_max]u8, runs_max * (steps_max + 1)) };
    }

    pub fn deinit(memory: *const Memory, gpa: std.mem.Allocator) void {
        gpa.free(memory.strings);
        gpa.free(memory.used);
        gpa.free(memory.steps);
    }

    /// The memory of one run.
    pub fn part(memory: *const Memory, index: usize, steps_max: usize) Memory {
        return .{
            .steps = memory.steps[index * steps_max ..][0..steps_max],
            .used = memory.used[index * steps_max ..][0..steps_max],
            .strings = memory.strings[index * (steps_max + 1) ..][0 .. steps_max + 1],
        };
    }
};

pub const Progress = struct {
    /// The first `step_count` steps are saved. Those after them, up to `finished_count`, wait for the engine to save them.
    record: *storage.Record,
    finished_count: u32,
    memory: *const Memory,
    features: stdx.platform.CpuFeatures,
    seed: u64,
    concurrent_steps_max: usize,
    /// The time of the engine's last poll.
    now_ms: u64 = 0,

    /// The steps that call or wait for a new try, the oldest first.
    active: std.DoublyLinkedList = .{},
    /// The steps whose call runs, without those that started a step inside them.
    running_count: usize = 0,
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
        @memset(memory.used[0..record.step_count], false);
        return .{
            .record = record,
            .finished_count = record.step_count,
            .memory = memory,
            .features = options.features,
            .seed = options.seed,
            .concurrent_steps_max = options.concurrent_steps_max,
        };
    }

    pub fn begin_poll(progress: *Progress, now_ms: u64) void {
        progress.now_ms = now_ms;
        progress.is_slot_wanted = false;
    }

    /// Finds the saved answer of a new step, or puts the step into the queue.
    pub fn find_saved(progress: *Progress, state: *State) void {
        // The names and the order of the steps can come from an input, so an error there must not end
        // the process. It would also end each process that claims the workflow next.
        if (progress.current) |outer| {
            if (!outer.is_blocked) progress.running_count -= 1;
            outer.is_blocked = true;
            progress.pause(error.StepInsideStep, outer.names());
            return state.leave(.paused);
        }
        if (progress.pause_error != null) return state.leave(.paused);
        if (!key_module.is_part(state.name, limits.step_name_bytes_max)) return state.refuse(error.StepNameInvalid);
        state.keep_name();
        const index = progress.find(state.name, state.id) orelse {
            state.phase = .queued;
            return;
        };
        // Two steps with one name would share one result.
        if (progress.memory.used[index]) return state.refuse(error.StepNameUsedTwice);
        progress.memory.used[index] = true;
        state.index = index;
        state.phase = .finished;
    }

    /// Gives true when the call of the step may start.
    pub fn start(progress: *Progress, state: *State) bool {
        if (progress.running_count == progress.concurrent_steps_max) {
            progress.is_slot_wanted = true;
            return false;
        }
        if (state.phase == .queued and !progress.admit(state)) return false;
        if (progress.pause_error != null) return false;
        state.phase = .calls;
        progress.running_count += 1;
        return true;
    }

    /// Checks the first try of a step. Another step with its name can have started since `find_saved`.
    fn admit(progress: *Progress, state: *State) bool {
        progress.find_saved(state);
        if (state.phase != .queued) return false;
        var active_count: usize = 0;
        var steps = progress.active_steps();
        while (steps.next()) |active| : (active_count += 1) {
            if (!active.is_named(state.name, state.id)) continue;
            state.refuse(error.StepNameUsedTwice);
            return false;
        }
        if (progress.finished_count + active_count == progress.record.steps.len) {
            state.refuse(error.TooManySteps);
            return false;
        }
        state.retries = progress.record.retries;
        state.failed_attempts = progress.record.failed_attempts;
        progress.active.append(&state.node);
        return true;
    }

    /// Where a step writes its answer before `finish`.
    pub fn next_text(progress: *Progress) *storage.Json {
        return &progress.record.steps[progress.finished_count].text;
    }

    /// The step has its answer in `next_text`, and waits for the engine to save it.
    pub fn finish(progress: *Progress, state: *State, ending: storage.Ending) void {
        const index = progress.finished_count;
        const step = &progress.record.steps[index];
        step.name.set(state.name);
        step.id = state.id;
        step.ending = ending;
        progress.memory.used[index] = true;
        progress.finished_count += 1;
        state.index = index;
        state.leave(.finished);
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
        return progress.current.?.key();
    }

    /// Another number for each name, process and claim.
    pub fn random(progress: *const Progress, name: []const u8) u64 {
        return stdx.hash.xxh64(.scalar, progress.seed ^ progress.record.fence, name);
    }

    pub fn has_unsaved(progress: *const Progress) bool {
        return progress.finished_count > progress.record.step_count;
    }

    /// Whether another poll would start a step at once.
    pub fn can_start(progress: *const Progress) bool {
        return progress.is_slot_wanted and progress.pause_error == null and progress.running_count < progress.concurrent_steps_max;
    }

    /// Whether no step can go on before a later try, so another process could have the workflow until then.
    pub fn is_stalled(progress: *const Progress) bool {
        if (progress.running_count > 0 or progress.has_unsaved() or progress.can_start()) return false;
        return progress.pause_error != null or progress.active.first != null;
    }

    /// Each active step starts to count its failed tries again, because another step has finished.
    pub fn forget_failures(progress: *const Progress) void {
        var steps = progress.active_steps();
        while (steps.next()) |state| state.failed_attempts = 0;
    }

    pub fn pause(progress: *Progress, err: anyerror, step: ?Names) void {
        if (progress.pause_error == null) progress.pause_error = .{ .err = err, .step = step };
    }

    /// The step with the most failed tries, or the oldest one if none has more.
    pub fn most_failed_step(progress: *const Progress) ?*State {
        var most_failed = progress.oldest() orelse return null;
        var steps = progress.active_steps();
        while (steps.next()) |state| {
            if (state.failed_attempts > most_failed.failed_attempts) most_failed = state;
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

    /// The retries of the step that has the most.
    pub fn most_retries(progress: *const Progress) u32 {
        var retries: u32 = 0;
        var steps = progress.active_steps();
        while (steps.next()) |state| retries = @max(retries, state.retries);
        return retries;
    }

    pub fn oldest(progress: *const Progress) ?*State {
        var steps = progress.active_steps();
        return steps.next();
    }

    pub fn active_steps(progress: *const Progress) ActiveSteps {
        return .{ .node = progress.active.first };
    }

    /// When the next step tries again, or the highest number if no step does.
    pub fn next_retry_ms(progress: *const Progress) u64 {
        var next_ms: u64 = std.math.maxInt(u64);
        // The end of a step that runs polls the workflow again.
        if (progress.running_count == progress.concurrent_steps_max or progress.pause_error != null) return next_ms;
        var steps = progress.active_steps();
        while (steps.next()) |state| {
            // The time of a step that the function no longer polls stays in the past.
            if (state.phase == .waits and state.retry_at_ms > progress.now_ms) next_ms = @min(next_ms, state.retry_at_ms);
        }
        return next_ms;
    }

    fn find(progress: *const Progress, name: []const u8, id: ?Uuid) ?usize {
        for (progress.record.steps[0..progress.finished_count], 0..) |*step, index| {
            if (std.meta.eql(step.id, id) and std.mem.eql(u8, step.name.slice(), name)) return index;
        }
        return null;
    }
};

const ActiveSteps = struct {
    node: ?*std.DoublyLinkedList.Node,

    pub fn next(steps: *ActiveSteps) ?*State {
        const node = steps.node orelse return null;
        steps.node = node.next;
        return State.from(node);
    }
};

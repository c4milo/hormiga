//! Where one run of a workflow is: its finished steps, the step that runs now, and what the step asks
//! of the engine. A step and the engine talk through this struct alone, so a step knows no storage.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const storage = @import("storage.zig");
const value = @import("value.zig");

const Uuid = stdx.uuid.Uuid;

pub const Progress = struct {
    record: *storage.Record,
    features: stdx.platform.CpuFeatures,
    /// Whether this run asked for each finished step.
    used: [limits.steps_max]bool = @splat(false),
    /// Where the strings of each result lie. The first is the input's.
    strings: *[limits.steps_max + 1][limits.json_bytes_max]u8,
    /// The step at `record.steps[record.step_count]` runs now.
    has_step: bool = false,
    /// Why the run stops before its end, to go on later.
    pause: ?anyerror = null,
    save: enum { none, wanted, saved } = .none,
    /// The engine stops the run: no step may start.
    stopping: bool = false,
    key_bytes: [limits.key_bytes_max]u8 = undefined,

    pub const Begin = union(enum) {
        /// The index of the saved step.
        saved: usize,
        /// The step has no saved result, so its call may start.
        fresh,
        /// The run cannot go on.
        paused,
    };

    pub fn begin_step(progress: *Progress, name: []const u8, id: ?Uuid) Begin {
        std.debug.assert(!progress.stopping);
        // The names and the order of the steps can come from an input, so a mistake there must not end
        // the process. It would also end each process that takes the workflow next.
        if (progress.pause != null) return .paused;
        if (progress.has_step) return progress.stop_with(error.StepInsideStep);
        if (!is_name(name)) return progress.stop_with(error.StepNameInvalid);
        const record = progress.record;
        if (find(record, name, id)) |index| {
            // Two steps with one name would share one result.
            if (progress.used[index]) return progress.stop_with(error.StepNameUsedTwice);
            progress.used[index] = true;
            return .{ .saved = index };
        }
        if (record.step_count == limits.steps_max) return progress.stop_with(error.TooManySteps);
        const step = &record.steps[record.step_count];
        step.name.set(name);
        step.id = id;
        progress.has_step = true;
        return .fresh;
    }

    /// The step that runs now has ended, and waits for the engine to save it.
    pub fn end_step(progress: *Progress, ending: storage.Ending) void {
        std.debug.assert(progress.has_step and progress.save == .none);
        progress.record.steps[progress.record.step_count].ending = ending;
        progress.save = .wanted;
    }

    /// Takes the step that the engine has saved.
    pub fn take_saved(progress: *Progress) ?usize {
        if (progress.save != .saved) return null;
        const index = progress.record.step_count;
        progress.save = .none;
        progress.has_step = false;
        progress.used[index] = true;
        progress.record.step_count += 1;
        return index;
    }

    pub fn pause_with(progress: *Progress, err: anyerror) void {
        // The first reason is the one to tell.
        if (progress.pause == null) progress.pause = err;
    }

    fn stop_with(progress: *Progress, err: anyerror) Begin {
        progress.pause_with(err);
        return .paused;
    }

    /// The result of a finished step. Its strings live as long as the run.
    pub fn read_step(progress: *Progress, comptime T: type, index: usize) value.ReadError!T {
        return value.read(T, progress.record.steps[index].text.slice(), &progress.strings[index + 1], progress.features);
    }

    pub fn read_input(progress: *Progress, comptime T: type) value.ReadError!T {
        return value.read(T, progress.record.input.slice(), &progress.strings[0], progress.features);
    }

    /// The key of the step that runs now.
    pub fn key(progress: *Progress) []const u8 {
        std.debug.assert(progress.has_step);
        const record = progress.record;
        const step = &record.steps[record.step_count];
        var writer: std.Io.Writer = .fixed(&progress.key_bytes);
        writer.print("{s}/{s}/{s}", .{ record.kind.slice(), &record.id.write_text(), step.name.slice() }) catch unreachable;
        if (step.id) |id| writer.print("/{s}", .{&id.write_text()}) catch unreachable;
        return writer.buffered();
    }
};

/// A slash would let two steps have one key.
fn is_name(name: []const u8) bool {
    if (name.len == 0 or name.len > limits.step_name_bytes_max) return false;
    return std.mem.findScalar(u8, name, '/') == null;
}

fn find(record: *const storage.Record, name: []const u8, id: ?Uuid) ?usize {
    for (record.steps[0..record.step_count], 0..) |*step, index| {
        if (std.mem.eql(u8, step.name.slice(), name) and std.meta.eql(step.id, id)) return index;
    }
    return null;
}

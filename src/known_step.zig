//! What the engine knows about a step of a run.
const std = @import("std");
const stdx = @import("stdx");
const retry = @import("retry.zig");
const storage = @import("storage.zig");

const Uuid = stdx.uuid.Uuid;

/// A copy of the name and the ID of a step, which stays valid after the function of the workflow has ended.
pub const Names = struct {
    name: storage.StepName,
    id: ?Uuid,

    pub fn eql(names: *const Names, name: []const u8, id: ?Uuid) bool {
        return std.meta.eql(names.id, id) and std.mem.eql(u8, names.name.slice(), name);
    }
};

/// The engine reads this and never the step itself, because the function can use the memory of a step again once it
/// no longer waits for it.
pub const KnownStep = struct {
    names: Names,
    phase: Phase = .queued,
    /// The place of the answer in `Progress.record`, once the step has finished.
    index: usize = 0,
    /// The function polled the step since the engine last looked.
    is_polled: bool = true,
    /// The tries without an answer. They start with those that the workflow has saved.
    retries: u32 = 0,
    /// The tries that failed since the last finished step of the workflow.
    failed_attempts: u32 = 0,
    last_error: anyerror = error.NotReady,
    retry_at_ms: u64 = 0,
    retry_delay_ms: u64 = 0,
    /// The program has the event of the last try.
    is_reported: bool = false,
    /// In `Progress.active` from the first poll of the step until the function has its answer or the step is `gone`.
    node: std.DoublyLinkedList.Node = .{},

    pub const Phase = enum {
        /// An earlier run saved its answer, and this run has not asked for it.
        saved,
        /// Waits until fewer steps run.
        queued,
        /// Its call runs.
        calls,
        /// Its call runs, but polled another step or moved. So the run pauses, and an answer is not saved.
        blocked,
        /// The last try gave no answer. The next one starts at `retry_at_ms`.
        waits,
        /// It has an answer, which the function does not have yet.
        finished,
        /// The function has its answer.
        given,
        /// It has paused or stopped, or the function no longer waits for it.
        gone,
    };

    pub fn has_failed(step: *const KnownStep) bool {
        return retry.is_failure(step.last_error);
    }

    pub fn is_due(step: *KnownStep, now_ms: u64) bool {
        // A clock that steps back must not put this off.
        step.retry_at_ms = @min(step.retry_at_ms, now_ms + step.retry_delay_ms);
        return now_ms >= step.retry_at_ms;
    }
};

/// The steps of a list that call or wait for a new try, the oldest first.
pub const TriedSteps = struct {
    node: ?*std.DoublyLinkedList.Node,

    pub fn next(steps: *TriedSteps) ?*KnownStep {
        while (steps.node) |node| {
            const step: *KnownStep = @fieldParentPtr("node", node);
            steps.node = node.next;
            if (step.phase != .queued and step.phase != .finished) return step;
        }
        return null;
    }
};

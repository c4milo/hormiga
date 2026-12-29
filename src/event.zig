//! The events that the engine sends to the program, for its log, its metrics and its alerts.
const stdx = @import("stdx");
const storage = @import("storage.zig");

pub const Event = struct {
    name: Name,
    /// Empty when the event is about no workflow, as `storage_failed` can be.
    kind: []const u8 = "",
    id: stdx.uuid.Uuid = .nil,
    version: u32 = 0,
    /// The step that the event is about, such as the one that ended, is tried again or caused the error. If there is no such
    /// step, it is the oldest one that runs or waits. Empty when there is none.
    step: []const u8 = "",
    step_id: ?stdx.uuid.Uuid = null,
    error_name: []const u8 = "",
    /// The failed tries of the step, or the pauses of the workflow by an error, since it last finished a step. The
    /// storage keeps one number for each workflow, the highest, and each step starts with it when a process claims the
    /// workflow again.
    failed_attempts: u32 = 0,
    /// The wait before the next try.
    retry_delay_ms: u64 = 0,
    /// How long an abandoned workflow has been due.
    overdue_ms: u64 = 0,

    pub const Name = enum {
        /// This process claimed the workflow.
        claimed,
        step_completed,
        /// The step ended with a terminal error, which is saved. The workflow can handle it. A try that fails gives
        /// `retry_scheduled`.
        step_failed,
        /// The workflow waits, and then goes on. `error_name` says why. If other steps still run, only the step waits.
        retry_scheduled,
        /// A step had too many failed tries, an error paused the workflow too many times, or no step finished for too
        /// long. The library goes on with it. While this is so, the event comes again each time that a process claims the
        /// workflow, and each 15 minutes while a process holds it.
        stuck,
        completed,
        /// The workflow ended with a terminal error, `error_name`.
        failed,
        /// This process lost its lease. Another process can have the workflow.
        lease_lost,
        /// A call of the storage failed. The engine tries again, or leaves the workflow until its lease ends.
        storage_failed,
        /// No process claims the workflow. Often no running program has its kind or its version.
        abandoned,
    };
};

/// Who receives the events.
pub const Listener = struct {
    context: *anyopaque,
    on_event: *const fn (context: *anyopaque, event: *const Event) void,

    pub fn emit(listener: Listener, event: Event) void {
        listener.on_event(listener.context, &event);
    }
};

//! The events that the engine sends to the program, for its log, its metrics and its alerts.
const stdx = @import("stdx");
const storage = @import("storage.zig");

pub const Event = struct {
    name: Name,
    /// Empty when the event is about no workflow, as `storage_failed` can be.
    kind: []const u8 = "",
    id: stdx.uuid.Uuid = .nil,
    version: u32 = 0,
    /// The step that ended, or that the workflow waits for. Empty when there is none.
    step: []const u8 = "",
    step_id: ?stdx.uuid.Uuid = null,
    error_name: []const u8 = "",
    /// The tries without an answer since the last finished step.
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
        /// The workflow waits, and then goes on. `error_name` says why.
        retry_scheduled,
        /// The workflow had too many tries or too long a time with no finished step. The library goes
        /// on with it. This event comes again at each try, or each 15 minutes while a step
        /// runs.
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

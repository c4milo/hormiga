//! What the engine tells the program, for its log, its metrics and its alerts.
const stdx = @import("stdx");
const storage = @import("storage.zig");

pub const Event = struct {
    what: What,
    /// Empty when the event is about no workflow, as `storage_failed` can be.
    kind: []const u8 = "",
    id: stdx.uuid.Uuid = .nil,
    version: u32 = 0,
    /// The step that ended, or that the workflow waits for. Empty when there is none.
    step: []const u8 = "",
    step_id: ?stdx.uuid.Uuid = null,
    error_name: []const u8 = "",
    /// The tries without an answer since the last finished step.
    attempts: u32 = 0,
    /// The wait before the next try.
    wait_ms: u64 = 0,
    /// How long an abandoned workflow has been due.
    late_ms: u64 = 0,

    pub const What = enum {
        /// This process took the workflow.
        taken,
        step_done,
        step_refused,
        /// The workflow waits, and then goes on. `error_name` says why.
        waits,
        /// The workflow had too many tries or too long a time with no finished step. The library goes
        /// on with it. This event comes again at each try, or each 15 minutes while a step
        /// runs.
        stuck,
        done,
        refused,
        /// Another process took the workflow, because this one kept no lease.
        lost,
        /// A call of the storage failed. The engine tries again, or leaves the workflow until its lease ends.
        storage_failed,
        /// No process takes the workflow. Often no running program has its kind or its version.
        abandoned,
    };
};

/// Who hears the events.
pub const Listener = struct {
    context: *anyopaque,
    hear: *const fn (context: *anyopaque, event: *const Event) void,

    pub fn tell(listener: Listener, event: Event) void {
        listener.hear(listener.context, &event);
    }
};

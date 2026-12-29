//! Every limit of hormiga. Times are in milliseconds.

const stdx = @import("stdx");

/// The bytes of a workflow's kind.
pub const kind_bytes_max: usize = 64;
/// The bytes of a step's name.
pub const step_name_bytes_max: usize = 64;
/// The bytes of an error's name. A longer one is cut where it only informs, and refused where the
/// library must find the error again.
pub const error_name_bytes_max: usize = 64;
/// The bytes of an input or a result, as JSON.
pub const json_bytes_max: usize = 4096;
/// The steps of one workflow, if `Engine.Options.steps_max` gives no other number.
pub const steps_max: usize = 64;
/// The steps of one workflow that run at once, if `Engine.Options.concurrent_steps_max` gives no other number.
pub const concurrent_steps_max: usize = 16;

/// The first wait before a new try. Each next one is twice as long.
pub const retry_initial_interval_ms: u64 = 50;
/// The longest wait before a new try.
pub const retry_max_interval_ms: u64 = 30_000;

/// How long a process holds a workflow without a word to the storage.
pub const lease_ms: u64 = 30_000;
/// How often a process renews its lease: three times in each lease, so one lost answer is no harm.
pub const lease_renew_interval_ms: u64 = 10_000;

/// The failed tries of one step, or the pauses of the workflow by an error, that make it stuck. A finished step starts the
/// count again.
pub const stuck_failed_attempts: u32 = 10;
/// The time without a finished step that makes a workflow stuck.
pub const stuck_ms: u64 = 900_000;
/// How long a run waits until its function polls the next saved step, if the function waits for a later step already.
pub const missing_step_timeout_ms: u64 = 60_000;

/// How often one poll lets a workflow go on, so that none of them holds the event loop.
pub const turns_per_poll_max: usize = 64;

/// How often an idle engine polls the storage for due workflows.
pub const storage_poll_interval_ms: u64 = 1_000;
/// How often an engine polls the storage for workflows that no process claims.
pub const abandoned_poll_interval_ms: u64 = 60_000;

/// The bytes of a step's key: the kind, the workflow's ID, the step's name and its ID, with a slash
/// between two of them. Stripe takes keys of up to 255 bytes.
pub const key_bytes_max: usize = kind_bytes_max + 1 + stdx.uuid.constants.text_len + 1 + step_name_bytes_max + 1 + stdx.uuid.constants.text_len;

comptime {
    if (key_bytes_max > 255) @compileError("a key must fit where Stripe takes it");
    if (lease_renew_interval_ms * 2 >= lease_ms) @compileError("a lease must live through one lost answer");
    if (retry_initial_interval_ms < 2) @compileError("half of the first wait must not be zero");
}

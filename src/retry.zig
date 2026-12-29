//! How long a step or a workflow waits before a new try, and which errors count as failed tries.
const limits = @import("limits.zig");
const storage = @import("storage.zig");

/// A call that is only not ready yet has not failed.
pub fn is_failure(err: anyerror) bool {
    return err != error.NotReady;
}

/// The error to save, which is empty when nothing failed.
pub fn failure_name(err: anyerror) storage.ErrorName {
    return if (is_failure(err)) .cut(@errorName(err)) else .{};
}

/// Twice as long after each wait, up to the longest one. `random` takes up to half of it off, so that
/// steps or workflows that failed together do not all come back together.
pub fn delay_ms(retries: u32, random: u64) u64 {
    var whole = limits.retry_initial_interval_ms;
    for (0..retries) |_| {
        if (whole >= limits.retry_max_interval_ms) break;
        whole *= 2;
    }
    whole = @min(whole, limits.retry_max_interval_ms);
    return whole - random % (whole / 2 + 1);
}

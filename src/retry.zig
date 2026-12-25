//! How long a workflow waits before a new try.
const limits = @import("limits.zig");

/// Twice as long after each wait, up to the longest one. `random` takes up to half of it off, so that
/// workflows that failed together do not all come back together.
pub fn wait_ms(waits: u32, random: u64) u64 {
    var whole = limits.wait_first_ms;
    for (0..waits) |_| {
        if (whole >= limits.wait_last_ms) break;
        whole *= 2;
    }
    whole = @min(whole, limits.wait_last_ms);
    return whole - random % (whole / 2 + 1);
}

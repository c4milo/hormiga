//! The proofs of the waits, for any number of retries and any random number (`zig build prove -Dsapo`).
const sapo = @import("sapo");
const limits = @import("limits.zig");
const retry = @import("retry.zig");

/// The passes of the loop before the wait is the longest one, and one more to see that it ends.
const loop_passes = 12;

pub fn proof_a_wait_is_in_its_bounds() void {
    const retries = sapo.any(u32);
    const delay_ms = retry.delay_ms(retries, sapo.any(u64));
    sapo.cover(delay_ms == limits.retry_max_interval_ms, "the longest wait happens");
    sapo.cover(delay_ms == limits.retry_initial_interval_ms / 2, "the shortest wait happens");
    sapo.assert(delay_ms >= limits.retry_initial_interval_ms / 2, "no wait is shorter than half of the first one");
    sapo.assert(delay_ms <= limits.retry_max_interval_ms, "no wait is longer than the last one");
}
pub const proof_a_wait_is_in_its_bounds_options: sapo.Options = .{ .unwind = loop_passes };

/// The longest wait after one more failure is not shorter.
pub fn proof_a_wait_does_not_get_shorter() void {
    const retries = sapo.any(u32);
    sapo.assume(retries < 0xffff_ffff);
    sapo.assert(retry.delay_ms(retries + 1, 0) >= retry.delay_ms(retries, 0), "the next wait is as long, or longer");
}
pub const proof_a_wait_does_not_get_shorter_options: sapo.Options = .{ .unwind = loop_passes };

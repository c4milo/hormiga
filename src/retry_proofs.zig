//! The proofs of the waits, for any number of waits and any random number (`zig build prove -Dsapo`).
const sapo = @import("sapo");
const limits = @import("limits.zig");
const retry = @import("retry.zig");

/// The passes of the loop before the wait is the longest one, and one more to see that it ends.
const loop_passes = 12;

pub fn proof_a_wait_is_in_its_bounds() void {
    const waits = sapo.any(u32);
    const wait_ms = retry.wait_ms(waits, sapo.any(u64));
    sapo.cover(wait_ms == limits.wait_last_ms, "the longest wait happens");
    sapo.cover(wait_ms == limits.wait_first_ms / 2, "the shortest wait happens");
    sapo.assert(wait_ms >= limits.wait_first_ms / 2, "no wait is shorter than half of the first one");
    sapo.assert(wait_ms <= limits.wait_last_ms, "no wait is longer than the last one");
}
pub const proof_a_wait_is_in_its_bounds_options: sapo.Options = .{ .unwind = loop_passes };

/// The longest wait after one more failure is not shorter.
pub fn proof_a_wait_does_not_get_shorter() void {
    const waits = sapo.any(u32);
    sapo.assume(waits < 0xffff_ffff);
    sapo.assert(retry.wait_ms(waits + 1, 0) >= retry.wait_ms(waits, 0), "the next wait is as long, or longer");
}
pub const proof_a_wait_does_not_get_shorter_options: sapo.Options = .{ .unwind = loop_passes };

//! The tests that need whole workflows or a storage.
test {
    _ = @import("parallel_steps_test.zig");
    _ = @import("replay_test.zig");
    _ = @import("memory_crash_test.zig");
    _ = @import("engine_test.zig");
    _ = @import("slow_storage_test.zig");
    _ = @import("storage_test.zig");
    _ = @import("status_test.zig");
    _ = @import("storage_poll_test.zig");
}

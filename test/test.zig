//! The tests that need whole workflows or a storage.
test {
    _ = @import("crash_test.zig");
    _ = @import("engine_test.zig");
    _ = @import("slow_storage_test.zig");
    _ = @import("storage_test.zig");
    _ = @import("status_test.zig");
}

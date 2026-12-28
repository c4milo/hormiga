//! The checks of crash_test.zig with the storage in memory.
const crash_test = @import("crash_test.zig");
const shop_module = @import("shop.zig");

test "a crash at each point, and a second one at each point of the next process" {
    try crash_test.check_two_crashes(shop_module.Shop);
}

test "a workflow ends with the same terminal error after a crash at each point" {
    try crash_test.check_crash_after_terminal_error(shop_module.Shop);
}

test "a storage call that fails at each point does no harm" {
    try crash_test.check_failures(shop_module.Shop);
}

test "a process that sleeps past its lease writes nothing more" {
    try crash_test.check_sleeper(shop_module.Shop);
}

test "two processes with clocks that jump still do the work once" {
    try crash_test.check_two_processes(shop_module.Shop);
}

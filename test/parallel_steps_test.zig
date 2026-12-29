//! Several steps of one workflow that run at the same time.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");
const Case = @import("engine_test.zig").Case;

const CountInParallel = shop_module.CountInParallel;
const gpa = shop_module.gpa;
const id = shop_module.id;
const limits = hormiga.limits;

/// The end of the key of a step.
fn key_of(comptime index: u8) []const u8 {
    return "/step/" ++ comptime &id(index).write_text();
}

/// Rounds until the workflow has left the process to wait for its next try.
fn leave(case: *Case) !void {
    while (case.shop.storage.calls.get(.retry) == 0) try case.shop.round(&case.engine);
    // The storage does the work a round after it got the call.
    try case.shop.round(&case.engine);
}

test "the steps of one workflow run at once, up to the limit" {
    for ([_]u32{ 1, 3, limits.concurrent_steps_max }) |concurrent_steps_max| {
        errdefer std.debug.print("{d} steps at once\n", .{concurrent_steps_max});
        var case: Case = undefined;
        try case.init_with(CountInParallel, .{ .steps = 40 }, .{ .concurrent_steps_max = concurrent_steps_max });
        defer case.deinit();
        try case.shop.round_until(&case.engine, .completed, 1);
        try std.testing.expectEqual(concurrent_steps_max, case.shop.world.running_max);
        try std.testing.expectEqual(40, case.shop.world.effect_count);
        try std.testing.expectEqual(40, case.shop.world.events.get(.step_completed));
    }
}

test "a workflow has as many steps as the engine takes, and no more" {
    var case: Case = undefined;
    const steps_max = @import("crash_test.zig").many_steps;
    try case.init_with(CountInParallel, .{ .steps = steps_max }, .{ .steps_max = steps_max });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .completed, 1);
    _ = try case.shop.start(&case.engine, CountInParallel, id(2), .{ .steps = steps_max + 1 });
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    const workflow = try case.shop.saved(CountInParallel, id(2));
    try std.testing.expectEqualStrings("TooManySteps", workflow.last_error.slice());
    // Those that ran beside the last one are saved.
    try std.testing.expectEqual(case.shop.world.effect_count - steps_max, workflow.step_count);
}

test "a step without an answer is tried again while another one runs" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    const start_ms = world.now_ms;
    world.slow = .{ .key = key_of(1), .until_ms = start_ms + 5_000 };
    world.unanswered = key_of(0);
    try case.shop.round_until(&case.engine, .retry_scheduled, 4);
    try std.testing.expectEqual(4, world.last_attempts);
    try std.testing.expect(world.now_ms < start_ms + 5_000);
    // The tries came as fast as those of a workflow that waits, and nothing left the process.
    try std.testing.expect(world.now_ms >= start_ms + 7 * limits.retry_initial_interval_ms / 2);
    try std.testing.expectEqual(0, case.shop.storage.calls.get(.retry));
    try std.testing.expectEqual(1, (try case.shop.saved(CountInParallel, id(1))).fence);
    try case.shop.round_until(&case.engine, .step_completed, 1);
    // Now nothing else runs, so the workflow leaves the process until the next try.
    try leave(&case);
    world.unanswered = null;
    try case.shop.round_until(&case.engine, .completed, 1);
    try std.testing.expectEqual(2, world.effect_count);
}

test "a step that finishes starts the count of the failed tries again, but not the waits" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    // The slow step ends between two tries of the other one.
    case.shop.jump_ms_max = 1;
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(1), .until_ms = world.now_ms + 5_000 };
    world.unanswered = key_of(0);
    try leave(&case);
    const attempts = world.events.get(.retry_scheduled);
    try std.testing.expectEqual(attempts, world.last_attempts);
    // The workflow left with the wait that the program knows, so there was nothing to tell.
    try std.testing.expectEqual(attempts, world.calls - 1);
    const wait_ms = world.last_wait_ms;
    const workflow = try case.shop.saved(CountInParallel, id(1));
    try std.testing.expectEqual(0, workflow.failed_attempts);
    try std.testing.expectEqual(world.next_try_ms, workflow.due_ms);
    try case.shop.round_until(&case.engine, .retry_scheduled, attempts + 1);
    try std.testing.expectEqual(1, world.last_attempts);
    try std.testing.expect(world.last_wait_ms >= wait_ms);
}

test "the failed tries in one run make the workflow stuck, and count for the next run" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    const until_ms = world.now_ms + 100_000;
    world.slow = .{ .key = key_of(1), .until_ms = until_ms };
    world.unanswered = "";
    try case.shop.round_until(&case.engine, .retry_scheduled, limits.stuck_failed_attempts - 1);
    try std.testing.expectEqual(0, world.events.get(.stuck));
    try case.shop.round_until(&case.engine, .retry_scheduled, limits.stuck_failed_attempts);
    try std.testing.expectEqual(1, world.events.get(.stuck));
    try std.testing.expect(world.now_ms < until_ms);
    try leave(&case);
    try std.testing.expectEqual(1, world.events.get(.stuck));
    const workflow = try case.shop.saved(CountInParallel, id(1));
    // The other step failed once, at the end.
    try std.testing.expectEqual(world.calls - 1, workflow.failed_attempts);
}

test "a long run says which step fails" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    const start_ms = world.now_ms;
    world.slow = .{ .key = key_of(1), .until_ms = start_ms + 2 * limits.stuck_ms };
    world.unanswered = key_of(0);
    try case.shop.round_until(&case.engine, .stuck, 2);
    try std.testing.expect(world.now_ms >= start_ms + limits.stuck_ms);
    try std.testing.expectEqual(id(0), world.last_step);
    try std.testing.expectEqualStrings("ConnectionLost", world.last_error.slice());
}

test "a workflow whose steps all wait leaves with the error of one that failed" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 3 });
    defer case.deinit();
    case.shop.world.answer = .not_ready;
    case.shop.world.unanswered = key_of(1);
    // Each step has its event, and the one that failed has the last.
    try case.shop.round_until(&case.engine, .retry_scheduled, 3);
    try std.testing.expectEqualStrings("ConnectionLost", case.shop.world.last_error.slice());
    const workflow = try case.shop.saved(CountInParallel, id(1));
    try std.testing.expectEqualStrings("ConnectionLost", workflow.last_error.slice());
    try std.testing.expectEqual(1, workflow.failed_attempts);
}

test "a step that waits for its turn is tried before the workflow leaves" {
    var case: Case = undefined;
    try case.init_with(CountInParallel, .{ .steps = 2 }, .{ .concurrent_steps_max = 1 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = "";
    world.slow = .{ .key = key_of(1), .until_ms = world.now_ms + 5_000 };
    try leave(&case);
    // Step 0 failed, then step 1 did, and step 0 had waited for that.
    try std.testing.expectEqual(3, world.calls);
}

test "a workflow stays while a save runs, and tries no step too early" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 6 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of(0);
    case.shop.storage.delays_ms.set(.save_step, 5);
    case.shop.jump_ms_max = 1;
    try case.shop.round_until(&case.engine, .step_completed, 4);
    try std.testing.expectEqual(0, case.shop.storage.calls.get(.retry));
    // Each save polled the workflow, and the next try was not due.
    try std.testing.expectEqual(6, world.calls);
}

test "a slow save does not hold up the other steps" {
    var case: Case = undefined;
    try case.init_with(CountInParallel, .{ .steps = 6 }, .{ .concurrent_steps_max = 2 });
    defer case.deinit();
    case.shop.storage.delays_ms.set(.save_step, 1_000);
    try case.shop.round_until(&case.engine, .step_completed, 1);
    // One save has ended, and each step has done its work.
    try std.testing.expectEqual(6, case.shop.world.effect_count);
    try case.shop.round_until(&case.engine, .completed, 1);
    try std.testing.expectEqual(6, case.shop.world.effect_count);
}

test "a program that stops saves the steps that have finished, and hands the workflow over" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 6 });
    defer case.deinit();
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(3), .until_ms = world.now_ms + 1_000_000 };
    case.shop.storage.delays_ms.set(.save_step, 1_000);
    try case.shop.round_until(&case.engine, .step_completed, 1);
    case.engine.stop();
    while (!case.engine.is_idle()) try case.shop.round(&case.engine);
    const workflow = try case.shop.saved(CountInParallel, id(1));
    try std.testing.expectEqual(null, workflow.ending);
    try std.testing.expectEqual(5, workflow.step_count);
    try std.testing.expect(workflow.due_ms <= world.now_ms);
}

test "a call that is slow to stop does not hold up the saves" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 16 });
    defer case.deinit();
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(15), .until_ms = world.now_ms + 1_000_000 };
    while (case.shop.storage.calls.get(.save_step) == 0) try case.shop.round(&case.engine);
    // From here, each round takes a millisecond, and each save takes one round.
    case.shop.jump_ms_max = 1;
    const start_ms = world.now_ms;
    world.stop_at_ms = start_ms + 10_000;
    case.engine.stop();
    try case.shop.round_until(&case.engine, .step_completed, 15);
    try std.testing.expect(world.now_ms < start_ms + 20);
    while (!case.engine.is_idle()) try case.shop.round(&case.engine);
    try std.testing.expect(world.now_ms >= world.stop_at_ms);
}

test "a save that another process made first hands the workflow over" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 4 });
    defer case.deinit();
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(3), .until_ms = world.now_ms + 10_000 };
    while (world.effect_count < 4) try case.shop.round(&case.engine);
    const lease: hormiga.storage.Lease = .{ .kind = CountInParallel.kind, .id = id(1), .fence = 1 };
    var save = case.shop.backing.inner.save_step(lease, .{ .name = "step", .id = id(3), .ending = .completed, .text = "null", .now_ms = 0 });
    try std.testing.expectEqual(.saved, try save.wait_poll().?);
    try case.shop.round_until(&case.engine, .completed, 1);
    const workflow = try case.shop.saved(CountInParallel, id(1));
    try std.testing.expectEqual(2, workflow.fence);
    try std.testing.expectEqual(4, workflow.step_count);
}

test "a save that fails names its step, and not one that still runs" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(0), .until_ms = world.now_ms + 60_000 };
    // The other claim is slow, so the next call that ends is the save.
    case.shop.storage.delays_ms.set(.claim, 10_000);
    while (case.shop.storage.calls.get(.save_step) == 0) try case.shop.round(&case.engine);
    world.fuse = .{ .left = 0, .only_fails = true };
    try case.shop.round_until(&case.engine, .storage_failed, 1);
    try std.testing.expectEqual(0, world.events.get(.step_completed));
    try std.testing.expectEqual(id(1), world.last_step);
}

test "the next run goes on with the most failed tries of a step" {
    for ([_]u8{ 0, 1 }) |slow_step| for ([_]bool{ false, true }) |is_stopped| {
        errdefer std.debug.print("step {d} is slow, stopped {}\n", .{ slow_step, is_stopped });
        var case: Case = undefined;
        try case.init(CountInParallel, .{ .steps = 2 });
        defer case.deinit();
        const world = &case.shop.world;
        world.slow = .{ .key = if (slow_step == 0) key_of(0) else key_of(1), .until_ms = world.now_ms + 5_000 };
        world.unanswered = "";
        try case.shop.round_until(&case.engine, .retry_scheduled, 5);
        if (is_stopped) case.engine.stop();
        try leave(&case);
        const workflow = try case.shop.saved(CountInParallel, id(1));
        try std.testing.expect(workflow.failed_attempts >= 5);
        try std.testing.expectEqualStrings("ConnectionLost", workflow.last_error.slice());
    };
}

test "the next run goes on with the longest wait of a step" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(1), .until_ms = world.now_ms + 5_000 };
    // Step 0 is not ready many times, and then step 1 fails once.
    world.answer = .not_ready;
    world.unanswered = key_of(1);
    try leave(&case);
    try std.testing.expectEqual(1, (try case.shop.saved(CountInParallel, id(1))).failed_attempts);
    try case.shop.round_until(&case.engine, .retry_scheduled, world.events.get(.retry_scheduled) + 1);
    try std.testing.expect(world.last_wait_ms > 1_000);
}

test "saves in a row wait for a lease renewal, without a busy loop" {
    try check_saves_in_a_row(.completed);
    // A program that stops saves them too.
    try check_saves_in_a_row(null);
}

test "a lease renewal without an answer does not hold up a save until the lease ends" {
    var case: Case = undefined;
    // No poll of the storage wakes the workflow in time.
    try case.init_with(CountInParallel, .{ .steps = 1 }, .{ .storage_poll_interval_ms = limits.lease_ms });
    defer case.deinit();
    const world = &case.shop.world;
    case.shop.storage.delays_ms.set(.renew_lease, 100_000);
    world.slow = .{ .key = key_of(0), .until_ms = world.now_ms + limits.lease_renew_interval_ms + 1_000 };
    while (world.now_ms <= world.slow.?.until_ms) try case.shop.round(&case.engine);
    try case.shop.round(&case.engine);
    // Now nothing but the engine says when to poll.
    case.shop.jump_ms_max = limits.lease_ms;
    try case.shop.round(&case.engine);
    case.shop.jump_ms_max = 20;
    try case.shop.round_until(&case.engine, .step_completed, 1);
    try std.testing.expectEqual(0, world.events.get(.lease_lost));
}

test "a workflow that waits for none of its steps leaves, and runs again" {
    var case: Case = undefined;
    try case.init(shop_module.DroppedStep, .{ .steps = 0 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of(1);
    // The next try of step 1 is due before the save of step 2 ends.
    case.shop.storage.delays_ms.set(.save_step, 5_000);
    try case.shop.round_until(&case.engine, .claimed, 2);
}

test "a step that starts another one is not saved when it ends without it" {
    var case: Case = undefined;
    try case.init(shop_module.UnfinishedInnerStep, .{ .steps = 0 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 2);
    const workflow = try case.shop.saved(shop_module.UnfinishedInnerStep, id(1));
    try std.testing.expectEqualStrings("StepInsideStep", workflow.last_error.slice());
    try std.testing.expectEqual(0, workflow.step_count);
}

test "a step that runs long does not hide the error that pauses its workflow" {
    var case: Case = undefined;
    try case.init_with(CountInParallel, .{ .steps = 3 }, .{ .steps_max = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.slow = .{ .key = key_of(0), .until_ms = world.now_ms + 2 * limits.stuck_ms };
    try case.shop.round_until(&case.engine, .stuck, 1);
    try std.testing.expectEqualStrings("TooManySteps", world.last_error.slice());
    try std.testing.expectEqual(id(2), world.last_step);
}

test "a step that the workflow no longer waits for does not make the engine spin" {
    var case: Case = undefined;
    try case.init(shop_module.DroppedStep, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of(1);
    world.slow = .{ .key = key_of(2), .until_ms = world.now_ms + 1_000_000 };
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    var urgent_polls: u32 = 0;
    for (0..100) |_| {
        world.now_ms += 10;
        urgent_polls += @intFromBool(case.engine.poll(world.now_ms) <= world.now_ms);
    }
    try std.testing.expect(urgent_polls <= 1);
}

/// Without an event to wait for, the engine stops during the lease renewal.
fn check_saves_in_a_row(last_event: ?hormiga.Event.Name) !void {
    var case: Case = undefined;
    try case.init_with(CountInParallel, .{ .steps = 40 }, .{ .concurrent_steps_max = 40 });
    defer case.deinit();
    const storage = &case.shop.storage;
    case.shop.jump_ms_max = 100;
    storage.delays_ms.set(.save_step, 1_000);
    storage.delays_ms.set(.renew_lease, 2_000);
    while (storage.calls.get(.renew_lease) == 0) try case.shop.round(&case.engine);
    const saves = storage.calls.get(.save_step);
    if (last_event == null) case.engine.stop();
    const end_ms = case.shop.world.now_ms + 1_800;
    var urgent_polls: u32 = 0;
    while (case.shop.world.now_ms < end_ms) {
        const now_ms = case.shop.world.now_ms;
        urgent_polls += @intFromBool(case.engine.poll(now_ms) <= now_ms);
        case.shop.world.now_ms += 100;
    }
    try std.testing.expectEqual(saves, storage.calls.get(.save_step));
    try std.testing.expect(urgent_polls <= 1);
    if (last_event) |event| try case.shop.round_until(&case.engine, event, 1);
    if (last_event == null) while (!case.engine.is_idle()) try case.shop.round(&case.engine);
    try std.testing.expectEqual(40, (try case.shop.saved(CountInParallel, id(1))).step_count);
    try std.testing.expectEqual(0, case.shop.world.events.get(.lease_lost));
}

test "two steps with one name at once pause the workflow, and the step beside them is saved" {
    var case: Case = undefined;
    try case.init(shop_module.SameNameInParallel, .{ .steps = 0 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    const workflow = try case.shop.saved(shop_module.SameNameInParallel, id(1));
    try std.testing.expectEqualStrings("StepNameUsedTwice", workflow.last_error.slice());
    try std.testing.expectEqual(id(1), case.shop.world.last_step);
    try std.testing.expectEqual(2, workflow.step_count);
    try std.testing.expectEqual(2, case.shop.world.calls);
}

test "two steps with a step inside each pause the workflow" {
    var case: Case = undefined;
    try case.init(shop_module.NestedStepsInParallel, .{ .steps = 0 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    const workflow = try case.shop.saved(shop_module.NestedStepsInParallel, id(1));
    try std.testing.expectEqualStrings("StepInsideStep", workflow.last_error.slice());
}

test "a run counts once when a step fails beside an error that pauses the workflow" {
    var case: Case = undefined;
    try case.init(shop_module.SameNameInParallel, .{ .steps = 0 });
    defer case.deinit();
    case.shop.world.unanswered = key_of(2);
    try case.shop.round_until(&case.engine, .claimed, 4);
    // Four runs reported the failed step, and three of them have paused.
    try std.testing.expectEqual(4 + 3, case.shop.world.events.get(.retry_scheduled));
    const workflow = try case.shop.saved(shop_module.SameNameInParallel, id(1));
    try std.testing.expectEqual(3, workflow.failed_attempts);
    try std.testing.expectEqualStrings("StepNameUsedTwice", workflow.last_error.slice());
}

test "an error that pauses the workflow waits as long as the step that waited longest" {
    var case: Case = undefined;
    try case.init(shop_module.SameNameLate, .{ .steps = 0 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of(0);
    world.slow = .{ .key = key_of(1), .until_ms = world.now_ms + 5_000 };
    while (!std.mem.eql(u8, world.last_error.slice(), "StepNameUsedTwice")) try case.shop.round(&case.engine);
    try std.testing.expect(world.last_wait_ms > 1_000);
}

test "a program that stops during a save keeps the long wait of a step" {
    var case: Case = undefined;
    try case.init(CountInParallel, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of(0);
    world.slow = .{ .key = key_of(1), .until_ms = world.now_ms + 5_000 };
    case.shop.jump_ms_max = 1;
    case.shop.storage.delays_ms.set(.save_step, 1_000);
    while (case.shop.storage.calls.get(.save_step) == 0) try case.shop.round(&case.engine);
    case.engine.stop();
    try case.shop.round(&case.engine);
    try std.testing.expectEqual(0, world.events.get(.step_completed));
    while (!case.engine.is_idle()) try case.shop.round(&case.engine);
    try std.testing.expectEqual(1, world.events.get(.step_completed));
    case.engine.deinit(gpa);
    case.engine = try case.shop.open(shop_module.Engine, 2);
    try case.shop.round_until(&case.engine, .retry_scheduled, world.events.get(.retry_scheduled) + 1);
    try std.testing.expect(world.last_wait_ms > 1_000);
}

test "a program that stops during a save forgets the waits of the saved step" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of(0);
    try case.shop.round_until(&case.engine, .retry_scheduled, 6);
    world.unanswered = null;
    case.shop.jump_ms_max = 1;
    case.shop.storage.delays_ms.set(.save_step, 1_000);
    while (case.shop.storage.calls.get(.save_step) == 0) try case.shop.round(&case.engine);
    case.engine.stop();
    while (!case.engine.is_idle()) try case.shop.round(&case.engine);
    try std.testing.expectEqual(1, world.events.get(.step_completed));
    world.unanswered = key_of(1);
    case.engine.deinit(gpa);
    case.engine = try case.shop.open(shop_module.Engine, 2);
    try case.shop.round_until(&case.engine, .retry_scheduled, world.events.get(.retry_scheduled) + 1);
    try std.testing.expect(world.last_wait_ms <= limits.retry_initial_interval_ms);
}

test "a step keeps its name when the program uses the bytes again" {
    var case: Case = undefined;
    try case.init(shop_module.OneNameBuffer, .{ .steps = 0 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .completed, 1);
    try std.testing.expectEqual(3, case.shop.world.effect_count);
    for ("abc") |letter| try std.testing.expectEqual(letter, case.shop.world.amount_of(&.{ '/', letter }));
}

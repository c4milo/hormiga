//! Each run of a workflow takes the path of the first one, and a mistake that could change it pauses the workflow.
const std = @import("std");
const hormiga = @import("hormiga");
const shop_module = @import("shop.zig");
const crash_test = @import("crash_test.zig");
const Case = @import("engine_test.zig").Case;

const gpa = shop_module.gpa;
const id = shop_module.id;

fn key_of(comptime step: []const u8, comptime index: u8) []const u8 {
    return step ++ "/" ++ comptime &id(index).write_text();
}

fn start(comptime Workflow: type, shop: *shop_module.Shop, input: Workflow.Input) !void {
    var engine = try shop.open(shop_module.Engine, 1);
    defer engine.deinit(gpa);
    try std.testing.expectEqual(.started, try shop.start(&engine, Workflow, id(1), input));
}

fn restart(case: *Case) !void {
    case.engine.deinit(gpa);
    case.engine = try case.shop.open(shop_module.Engine, 2);
}

/// The workflow paused with this error, and has no result.
fn expect_pause(case: *Case, comptime Workflow: type, error_name: []const u8, step: ?hormiga.Uuid) !void {
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    try std.testing.expectEqualStrings(error_name, case.shop.world.last_error.slice());
    try std.testing.expectEqual(step, case.shop.world.last_step);
    try case.shop.round_until(&case.engine, .retry_scheduled, 4);
    const workflow = try case.shop.saved(Workflow, id(1));
    try std.testing.expectEqualStrings(error_name, workflow.last_error.slice());
    try std.testing.expectEqual(null, workflow.ending);
}

test "a step never gets the result of another one with its name, in any run" {
    // Branch 0 asks for the name after the charge of branch 1 is saved, or before that.
    for ([_][]const u8{ "/check", "/charge" }) |slow_step| {
        errdefer std.debug.print("{s} is slow\n", .{slow_step});
        var case: Case = undefined;
        try case.init(shop_module.SharedName, .{ .steps = 0 });
        defer case.deinit();
        const world = &case.shop.world;
        world.slow = .{ .key = slow_step, .until_ms = world.now_ms + 100 };
        case.shop.jump_ms_max = 1;
        for (1..6) |runs| {
            try case.shop.round_until(&case.engine, .retry_scheduled, @intCast(runs));
            try std.testing.expectEqualStrings("StepNameUsedTwice", world.last_error.slice());
            try restart(&case);
        }
        try std.testing.expectEqual(1, world.amount_of("/charge"));
        try std.testing.expectEqual(null, world.amount_of(key_of("/ship", 0)));
    }
}

test "a run after a crash at each point gives the steps their results in the first order" {
    try check_race(shop_module.Race);
    try check_race(shop_module.LateRace);
}

fn check_race(comptime Workflow: type) !void {
    const steps = 4;
    var point: u32 = 0;
    while (true) : (point += 1) {
        errdefer std.debug.print("{s}, a crash at point {d}\n", .{ Workflow.kind, point });
        var shop: shop_module.Shop = undefined;
        try shop.init();
        defer shop.deinit();
        try start(Workflow, &shop, .{ .steps = steps });
        const world = &shop.world;
        // The first step ends last.
        world.slow = .{ .key = key_of("/run", 0), .until_ms = world.now_ms + 50 };
        shop.jump_ms_max = 1;
        try crash_test.run_process(shop_module.Shop, Workflow, &shop, point);
        const has_crashed = world.fuse.is_burnt;
        // The world stops the test when a step asks for another place than before the crash.
        shop.jump_ms_max = 1_000;
        try crash_test.run_process(shop_module.Shop, Workflow, &shop, null);
        try std.testing.expectEqual(2 * steps, world.effect_count);
        if (!has_crashed) break;
    }
    try std.testing.expect(point > 4 * steps);
}

test "a second step with one name is refused at once, also when it would have to wait for its turn" {
    var case: Case = undefined;
    try case.init_with(shop_module.SameNameInParallel, .{ .steps = 0 }, .{ .concurrent_steps_max = 1 });
    defer case.deinit();
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    try std.testing.expectEqualStrings("StepNameUsedTwice", case.shop.world.last_error.slice());
    // The third step was refused before the second one had its turn.
    try std.testing.expectEqual(1, case.shop.world.calls);
}

test "a workflow that does not take the answer of a step pauses" {
    inline for ([_]type{ shop_module.UnawaitedStep, shop_module.UnawaitedStepBeforeAnother, shop_module.UnawaitedStepForever }) |Workflow| {
        // The second step still runs, or its result is not saved yet, or it is.
        for ([_]u64{ 1_000_000, 0, 0 }, [_]u64{ 100, 100, 0 }) |slow_ms, save_ms| {
            errdefer std.debug.print("{s}, slow {d}, save {d}\n", .{ Workflow.kind, slow_ms, save_ms });
            var case: Case = undefined;
            try case.init(Workflow, .{ .steps = 0 });
            defer case.deinit();
            const world = &case.shop.world;
            world.slow = .{ .key = key_of("/step", 2), .until_ms = world.now_ms + slow_ms };
            case.shop.storage.delays_ms.set(.save_step, save_ms);
            try expect_pause(&case, Workflow, "StepNotAwaited", id(2));
        }
    }
}

test "a pause waits as long as the step that the workflow no longer awaits" {
    inline for ([_]type{ shop_module.UnawaitedStep, shop_module.UnawaitedStepForever }) |Workflow| {
        errdefer std.debug.print("{s}\n", .{Workflow.kind});
        var case: Case = undefined;
        try case.init(Workflow, .{ .steps = 0 });
        defer case.deinit();
        const world = &case.shop.world;
        world.unanswered = key_of("/step", 2);
        // Step 2 fails while step 1 is saved. When the function has that result, step 3 is still not saved.
        case.shop.storage.delays_ms.set(.save_step, 5_000);
        case.shop.jump_ms_max = 1;
        while (!std.mem.eql(u8, world.last_error.slice(), "StepNotAwaited")) try case.shop.round(&case.engine);
        const workflow = try case.shop.saved(Workflow, id(1));
        try std.testing.expect(workflow.due_ms > world.now_ms + 1_000);
    }
}

test "a workflow that skips a poll of a step pauses" {
    var case: Case = undefined;
    try case.init(shop_module.SkippedStep, .{ .steps = 0 });
    defer case.deinit();
    try expect_pause(&case, shop_module.SkippedStep, "StepNotAwaited", id(1));
}

test "a workflow that no longer polls a step pauses, also while the call of that step runs" {
    var case: Case = undefined;
    try case.init(shop_module.DroppedStep, .{ .steps = 0 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of("/step", 2);
    world.slow = .{ .key = key_of("/step", 1), .until_ms = world.now_ms + 1_000_000 };
    while (!std.mem.eql(u8, world.last_error.slice(), "StepNotAwaited")) try case.shop.round(&case.engine);
    try std.testing.expectEqual(id(1), world.last_step);
}

test "a changed workflow that no longer polls a saved step pauses" {
    var case: Case = undefined;
    try case.init(shop_module.Count, .{ .steps = 4 });
    defer case.deinit();
    const world = &case.shop.world;
    try case.shop.round_until(&case.engine, .step_completed, 2);
    try restart(&case);
    var changed = try case.shop.open(shop_module.ChangedEngine, 1);
    defer changed.deinit(gpa);
    const calls = world.calls;
    try case.shop.round_until(&changed, .claimed, 2);
    const claimed_ms = world.now_ms;
    try case.shop.round_until(&changed, .retry_scheduled, 1);
    try std.testing.expectEqualStrings("StepNotAwaited", world.last_error.slice());
    // Until then, it could have been on its way to the first step.
    try std.testing.expect(world.now_ms >= claimed_ms - case.shop.jump_ms_max + hormiga.limits.missing_step_timeout_ms);
    try std.testing.expect(world.now_ms <= claimed_ms + 2 * hormiga.limits.missing_step_timeout_ms);
    try std.testing.expectEqual(calls, world.calls);
}

test "a step that moves pauses the workflow" {
    var case: Case = undefined;
    try case.init(shop_module.MovedStep, .{ .steps = 0 });
    defer case.deinit();
    try expect_pause(&case, shop_module.MovedStep, "StepMoved", id(1));
    // The call has ended, but what it gave can be wrong.
    try std.testing.expectEqual(0, (try case.shop.saved(shop_module.MovedStep, id(1))).step_count);
}

test "a new run gives the saved results before it waits for a step that fails" {
    var case: Case = undefined;
    try case.init(shop_module.Race, .{ .steps = 2 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of("/run", 0);
    try case.shop.round_until(&case.engine, .step_completed, 1);
    try restart(&case);
    const calls = world.calls;
    try case.shop.round_until(&case.engine, .claimed, 2);
    // Step 0 has failed again, and step 1 goes on after its saved result, in one poll of the engine.
    try std.testing.expectEqual(calls + 2, world.calls);
    while (case.shop.storage.calls.get(.retry) == 0) try case.shop.round(&case.engine);
    try std.testing.expectEqual(2, world.events.get(.step_completed));
}

test "a workflow that is about to pause does not make the engine spin" {
    var case: Case = undefined;
    try case.init(shop_module.SameNameInParallel, .{ .steps = 0 });
    defer case.deinit();
    const world = &case.shop.world;
    world.unanswered = key_of("/step", 2);
    world.slow = .{ .key = key_of("/step", 1), .until_ms = world.now_ms + 1_000_000 };
    try case.shop.round_until(&case.engine, .retry_scheduled, 1);
    var urgent_polls: u32 = 0;
    for (0..100) |_| {
        world.now_ms += 10;
        urgent_polls += @intFromBool(case.engine.poll(world.now_ms) <= world.now_ms);
    }
    try std.testing.expect(urgent_polls <= 1);
}

test "a step whose call waits for another step pauses the workflow" {
    var case: Case = undefined;
    try case.init(shop_module.BorrowedStep, .{ .steps = 0 });
    defer case.deinit();
    try expect_pause(&case, shop_module.BorrowedStep, "StepInsideStep", null);
}

test "each failed step has its event when they all fail in the poll that finds a mistake" {
    var case: Case = undefined;
    try case.init(shop_module.SameNameInParallel, .{ .steps = 0 });
    defer case.deinit();
    case.shop.world.unanswered = "";
    try case.shop.round_until(&case.engine, .claimed, 2);
    // Each of the two runs reported two steps, and the first one has paused.
    try std.testing.expectEqual(2 * 2 + 1, case.shop.world.events.get(.retry_scheduled));
}

test "a step that needs the result of another step gets the same one in each run" {
    const steps = 4;
    var point: u32 = 0;
    while (true) : (point += 1) {
        errdefer std.debug.print("a crash at point {d}\n", .{point});
        var shop: shop_module.Shop = undefined;
        try shop.init();
        defer shop.deinit();
        try start(shop_module.Chain, &shop, .{ .steps = steps });
        try crash_test.run_process(shop_module.Shop, shop_module.Chain, &shop, point);
        const crashed = shop.world.fuse.is_burnt;
        try crash_test.run_process(shop_module.Shop, shop_module.Chain, &shop, null);
        const workflow = try shop.saved(shop_module.Chain, id(1));
        try std.testing.expectEqual(.completed, workflow.ending.?);
        try std.testing.expectEqual(steps, workflow.step_count);
        try std.testing.expectEqual(steps, shop.world.effect_count);
        // A process that ends leaves its call behind, so only a whole run says how many ran at once.
        if (!crashed) return std.testing.expectEqual(1, shop.world.running_max);
    }
}

test "branches that wait for each other pause the workflow, and their steps are saved" {
    var case: Case = undefined;
    try case.init(shop_module.Deadlock, .{ .steps = 0 });
    defer case.deinit();
    try expect_pause(&case, shop_module.Deadlock, "Deadlock", null);
    const workflow = try case.shop.saved(shop_module.Deadlock, id(1));
    try std.testing.expectEqual(2, workflow.step_count);
    try std.testing.expectEqual(2, case.shop.world.calls);
    try std.testing.expect(workflow.failed_attempts >= 3);
}

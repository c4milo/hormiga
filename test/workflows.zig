//! The workflows of the tests. oruga translates this file.
const hormiga = @import("hormiga");
const oruga = @import("oruga");
const await = oruga.await;
const world_module = @import("world");

const World = world_module.World;
pub const Run = hormiga.Run(error{CardDeclined});
const Error = Run.Error || world_module.ServiceError || error{Deadlock};

/// The most calls that one `all` of these workflows runs.
const calls_max = 255;

pub const Order = struct { customer: []const u8, parcels: []const u8 };
pub const Receipt = struct { price: u32, parcels: u32 };

/// Each kind of step: one that gives a value, one that uses it, a step in a loop, and an undo.
pub fn ship_order(world: *World, run: *Run, order: Order) Error!Receipt {
    const price = try await(run.step("price", world.quote()));
    try await(pay(world, run, price));
    var parcel: u8 = 0;
    while (parcel < order.parcels.len) : (parcel += 1) {
        try await(run.step_for("ship", parcel_id(order.parcels[parcel]), world.act(run, price + parcel)));
    }
    return .{ .price = price, .parcels = parcel };
}

/// As `ship_order`, but it pays and ships each parcel at the same time.
pub fn ship_order_in_parallel(world: *World, run: *Run, order: Order) Error!Receipt {
    const price = try await(run.step("price", world.quote()));
    var parts: [calls_max]oruga.Call(ship_part) = undefined;
    const count_of_parts = order.parcels.len + 1;
    for (parts[0..count_of_parts], 0..) |*part, index| part.* = ship_part(world, run, order, price, index);
    var promises: [calls_max]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(parts[0..count_of_parts], promises[0..count_of_parts]));
    return .{ .price = price, .parcels = @intCast(order.parcels.len) };
}

/// The first part is the payment, and each other one is a parcel.
fn ship_part(world: *World, run: *Run, order: Order, price: u32, index: usize) Error!void {
    if (index > 0) {
        const parcel: u8 = @intCast(index - 1);
        return try await(run.step_for("ship", parcel_id(order.parcels[parcel]), world.act(run, price + parcel)));
    }
    try await(pay(world, run, price));
}

fn pay(world: *World, run: *Run, price: u32) Error!void {
    try await(run.step("reserve", world.act(run, price)));
    await(run.step("charge", world.act(run, price))) catch |err| {
        if (err != error.CardDeclined) return err;
        try await(run.step("release", world.act(run, price)));
        return error.CardDeclined;
    };
}

/// The same kind, as a later version of the program has it.
pub fn ship_order_2(world: *World, run: *Run, order: Order) Error!Receipt {
    const price = try await(run.step("price in euros", world.quote()));
    return .{ .price = price, .parcels = @intCast(order.parcels.len) };
}

pub const Count = struct { steps: u8 };

pub fn count(world: *World, run: *Run, input: Count) Error!void {
    var step: u8 = 0;
    while (step < input.steps) : (step += 1) try await(run.step_for("step", parcel_id(step), world.act(run, 1)));
}

/// As `count`, but it was changed under the same version: it has no first step.
pub fn count_without_first(world: *World, run: *Run, input: Count) Error!void {
    var step: u8 = 1;
    while (step < input.steps) : (step += 1) try await(run.step_for("step", parcel_id(step), world.act(run, 1)));
}

/// Starts each step at once.
pub fn count_in_parallel(world: *World, run: *Run, input: Count) Error!void {
    var steps: [calls_max]oruga.Call(one_step) = undefined;
    for (steps[0..input.steps], 0..) |*step, index| step.* = one_step(world, run, @intCast(index));
    var promises: [calls_max]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(steps[0..input.steps], promises[0..input.steps]));
}

fn one_step(world: *World, run: *Run, index: u8) Error!void {
    try await(run.step_for("step", parcel_id(index), world.act(run, 1)));
}

fn repeated_step(world: *World, run: *Run, index: u8) Error!void {
    for (0..2) |_| try await(run.step_for("step", parcel_id(index), world.act(run, 1)));
}

/// Writes the names of all steps to the same bytes.
pub fn one_name_buffer(world: *World, run: *Run, _: Count) Error!void {
    var name: [1]u8 = undefined;
    var steps: [3]oruga.Call(lettered_step) = .{
        lettered_step(world, run, &name, 'a'),
        lettered_step(world, run, &name, 'b'),
        lettered_step(world, run, &name, 'c'),
    };
    var promises: [3]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(&steps, &promises));
}

fn lettered_step(world: *World, run: *Run, name: *[1]u8, letter: u8) Error!void {
    name[0] = letter;
    try await(run.step(name, world.act(run, letter)));
}

/// Each step after the first one waits for the place of the step before it, so they run one after another.
pub fn chain(world: *World, run: *Run, input: Count) Error!void {
    var steps: [calls_max]oruga.Call(take_place_after) = undefined;
    var places: [calls_max]oruga.Promise(Error!u8) = @splat(.{});
    for (steps[0..input.steps], 0..) |*step, index| {
        step.* = take_place_after(world, run, if (index == 0) null else &places[index - 1]);
    }
    try await(oruga.all(steps[0..input.steps], places[0..input.steps]));
}

fn take_place_after(world: *World, run: *Run, before: ?*oruga.Promise(Error!u8)) Error!u8 {
    var place: u8 = 0;
    if (before) |promise| place = 1 + try await(promise);
    try await(run.step_for("step", parcel_id(place), world.act(run, 1)));
    return place;
}

/// Two branches that wait for each other after their step, which is a mistake.
pub fn deadlock(world: *World, run: *Run, _: Count) Error!void {
    var promises: [2]oruga.Promise(Error!void) = @splat(.{});
    var branches: [2]oruga.Call(step_and_wait) = .{ step_and_wait(world, run, 0, &promises[1]), step_and_wait(world, run, 1, &promises[0]) };
    try await(oruga.all(&branches, &promises));
}

fn step_and_wait(world: *World, run: *Run, index: u8, other: *oruga.Promise(Error!void)) Error!void {
    try await(one_step(world, run, index));
    try await(other);
}

/// Two steps with one name at once, which is a mistake, beside a third one.
pub fn same_name_in_parallel(world: *World, run: *Run, _: Count) Error!void {
    var steps: [3]oruga.Call(one_step) = .{ one_step(world, run, 1), one_step(world, run, 2), one_step(world, run, 1) };
    var promises: [3]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(&steps, &promises));
}

/// Two branches at once. Each one does its step twice under one name, which is a mistake.
pub fn same_name_late(world: *World, run: *Run, _: Count) Error!void {
    var branches: [2]oruga.Call(repeated_step) = .{ repeated_step(world, run, 0), repeated_step(world, run, 1) };
    var promises: [2]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(&branches, &promises));
}

/// Two steps with one name, which is a mistake.
pub fn same_name(world: *World, run: *Run, _: Count) Error!void {
    try await(run.step("step", world.act(run, 1)));
    try await(run.step("step", world.act(run, 2)));
}

pub const Name = struct { name: []const u8 };

/// A step whose name comes from the input.
pub fn named_step(world: *World, run: *Run, input: Name) Error!void {
    try await(run.step(input.name, world.act(run, 1)));
}

/// A step inside another one, which is a mistake.
pub fn nested_step(world: *World, run: *Run, input: Count) Error!void {
    try await(run.step("outer", count(world, run, input)));
}

/// Two steps at once, each with a step inside it that starts late.
pub fn nested_steps_in_parallel(world: *World, run: *Run, _: Count) Error!void {
    var steps: [2]oruga.Call(outer_step) = .{ outer_step(world, run, 1), outer_step(world, run, 2) };
    var promises: [2]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(&steps, &promises));
}

fn outer_step(world: *World, run: *Run, index: u8) Error!void {
    try await(run.step_for("outer", parcel_id(index), inner_step(world, run, index)));
}

fn inner_step(world: *World, run: *Run, index: u8) Error!void {
    _ = try await(world.quote());
    try await(run.step_for("inner", parcel_id(index), world.act(run, 1)));
}

/// The outer step starts a step inside it, and gives a result without it.
pub fn unfinished_inner_step(world: *World, run: *Run, _: Count) Error!void {
    try await(run.step("outer", UnfinishedInnerStep{ .inner = one_step(world, run, 1) }));
}

const UnfinishedInnerStep = struct {
    inner: oruga.Call(one_step),

    pub const WaitResult = Error!void;

    pub fn wait_poll(outer: *UnfinishedInnerStep) ?WaitResult {
        _ = outer.inner.wait_poll();
        return {};
    }

    pub fn wait_stop(outer: *UnfinishedInnerStep) void {
        outer.inner.wait_stop();
    }
};

/// Waits for two steps until a step has failed. Then it waits for the second one only.
pub fn dropped_step(world: *World, run: *Run, _: Count) Error!void {
    try await(DroppedStep{ .world = world, .steps = .{ one_step(world, run, 1), one_step(world, run, 2) } });
}

const DroppedStep = struct {
    world: *World,
    steps: [2]oruga.Call(one_step),

    pub const WaitResult = Error!void;

    pub fn wait_poll(dropped: *DroppedStep) ?WaitResult {
        if (dropped.world.events.get(.retry_scheduled) == 0) _ = dropped.steps[0].wait_poll();
        return dropped.steps[1].wait_poll();
    }

    pub fn wait_stop(dropped: *DroppedStep) void {
        for (&dropped.steps) |*step| step.wait_stop();
    }
};

/// Starts three steps, and ends with the result of the first one.
pub fn unawaited_step(world: *World, run: *Run, _: Count) Error!void {
    try await(FirstResult{ .steps = .{ one_step(world, run, 1), one_step(world, run, 2), one_step(world, run, 3) } });
}

/// As `unawaited_step`, but it goes on with another step.
pub fn unawaited_step_before_another(world: *World, run: *Run, _: Count) Error!void {
    try await(FirstResult{ .steps = .{ one_step(world, run, 1), one_step(world, run, 2), one_step(world, run, 3) } });
    try await(one_step(world, run, 4));
}

/// As `unawaited_step`, but it never ends.
pub fn unawaited_step_forever(world: *World, run: *Run, _: Count) Error!void {
    try await(FirstResult{ .steps = .{ one_step(world, run, 1), one_step(world, run, 2), one_step(world, run, 3) } });
    try await(Forever{});
}

const Forever = struct {
    is_stopped: bool = false,

    pub const WaitResult = Error!void;

    pub fn wait_poll(forever: *Forever) ?WaitResult {
        return if (forever.is_stopped) error.Stopped else null;
    }

    pub fn wait_stop(forever: *Forever) void {
        forever.is_stopped = true;
    }
};

const FirstResult = struct {
    steps: [3]oruga.Call(one_step),

    pub const WaitResult = Error!void;

    pub fn wait_poll(first: *FirstResult) ?WaitResult {
        const result = first.steps[0].wait_poll();
        if (result == null) for (first.steps[1..]) |*step| {
            _ = step.wait_poll();
        };
        return result;
    }

    pub fn wait_stop(first: *FirstResult) void {
        for (&first.steps) |*step| step.wait_stop();
    }
};

/// Polls its first step in each second poll only.
pub fn skipped_step(world: *World, run: *Run, _: Count) Error!void {
    try await(SkippedStep{ .steps = .{ one_step(world, run, 1), one_step(world, run, 2) } });
}

const SkippedStep = struct {
    polls: u32 = 0,
    steps: [2]oruga.Call(one_step),
    results: [2]?Error!void = @splat(null),

    pub const WaitResult = Error!void;

    pub fn wait_poll(skipped: *SkippedStep) ?WaitResult {
        skipped.polls += 1;
        for (&skipped.steps, &skipped.results, 0..) |*step, *result, index| {
            if (index == 0 and skipped.polls % 2 == 0) continue;
            result.* = result.* orelse step.wait_poll();
        }
        for (skipped.results) |result| try (result orelse return null);
        return {};
    }

    pub fn wait_stop(skipped: *SkippedStep) void {
        for (&skipped.steps, skipped.results) |*step, result| if (result == null) step.wait_stop();
    }
};

/// Moves its step after the first poll.
pub fn moved_step(world: *World, run: *Run, _: Count) Error!void {
    try await(MovedStep{ .step = one_step(world, run, 1) });
}

const MovedStep = struct {
    is_moved: bool = false,
    step: oruga.Call(one_step),
    moved: oruga.Call(one_step) = undefined,

    pub const WaitResult = Error!void;

    pub fn wait_poll(mover: *MovedStep) ?WaitResult {
        if (mover.is_moved) return mover.moved.wait_poll();
        const result = mover.step.wait_poll();
        mover.moved = mover.step;
        mover.is_moved = true;
        return result;
    }

    pub fn wait_stop(mover: *MovedStep) void {
        (if (mover.is_moved) &mover.moved else &mover.step).wait_stop();
    }
};

/// The call of a step waits for a step that started before it, which is a mistake, and then asks for its own key.
pub fn borrowed_step(world: *World, run: *Run, _: Count) Error!void {
    var first = one_step(world, run, 1);
    _ = first.wait_poll();
    try await(run.step("outer", Borrower{ .run = run, .step = &first }));
}

const Borrower = struct {
    run: *Run,
    step: *oruga.Call(one_step),

    pub const WaitResult = Error!void;

    pub fn wait_poll(borrower: *Borrower) ?WaitResult {
        const result = borrower.step.wait_poll();
        _ = borrower.run.key();
        return result;
    }

    pub fn wait_stop(borrower: *Borrower) void {
        borrower.step.wait_stop();
    }
};

/// Two branches charge under one name, which is a mistake. The first branch does another step before that.
pub fn shared_name(world: *World, run: *Run, _: Count) Error!void {
    var branches: [2]oruga.Call(charge_and_ship) = .{ charge_and_ship(world, run, 0), charge_and_ship(world, run, 1) };
    var promises: [2]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(&branches, &promises));
}

fn charge_and_ship(world: *World, run: *Run, index: u8) Error!void {
    if (index == 0) try await(run.step("check", world.act(run, 1)));
    try await(run.step("charge", world.act(run, index)));
    try await(run.step_for("ship", parcel_id(index), world.act(run, index)));
}

/// Gives a place to each step in the order in which they end.
pub fn race(world: *World, run: *Run, input: Count) Error!void {
    var places: u8 = 0;
    var steps: [calls_max]oruga.Call(take_place) = undefined;
    for (steps[0..input.steps], 0..) |*step, index| step.* = take_place(world, run, &places, @intCast(index));
    var promises: [calls_max]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(steps[0..input.steps], promises[0..input.steps]));
}

/// As `race`, but in each run one of the branches needs a few polls until it comes to its step.
pub fn late_race(world: *World, run: *Run, input: Count) Error!void {
    var places: u8 = 0;
    var steps: [calls_max]oruga.Call(take_place_late) = undefined;
    for (steps[0..input.steps], 0..) |*step, index| step.* = take_place_late(world, run, &places, @intCast(index));
    var promises: [calls_max]oruga.Promise(Error!void) = @splat(.{});
    try await(oruga.all(steps[0..input.steps], promises[0..input.steps]));
}

fn take_place_late(world: *World, run: *Run, places: *u8, index: u8) Error!void {
    if (index == 1) for (0..5) |_| {
        _ = try await(world.quote());
    };
    try await(take_place(world, run, places, index));
}

fn take_place(world: *World, run: *Run, places: *u8, index: u8) Error!void {
    try await(run.step_for("run", parcel_id(index), world.act(run, 1)));
    const place = places.*;
    places.* += 1;
    try await(run.step_for("place", parcel_id(place), world.act(run, index)));
}

/// Asks a service with no step around the call.
pub fn no_step(world: *World, _: *Run, _: Count) Error!void {
    _ = try await(world.quote());
    return error.ConnectionLost;
}

pub fn parcel_id(name: u8) world_module.Uuid {
    var id: world_module.Uuid = .nil;
    id.bytes[id.bytes.len - 1] = name;
    return id;
}

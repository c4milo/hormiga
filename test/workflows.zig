//! The workflows of the tests. oruga translates this file.
const hormiga = @import("hormiga");
const await = @import("oruga").await;
const world_module = @import("world");

const World = world_module.World;
pub const Run = hormiga.Run(error{CardDeclined});
const Error = Run.Error || world_module.ServiceError;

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
    var parts: [world_module.all_max]world_module.Call(ship_part) = undefined;
    const count_of_parts = order.parcels.len + 1;
    for (parts[0..count_of_parts], 0..) |*part, index| part.* = ship_part(world, run, order, price, index);
    try await(world_module.all(parts[0..count_of_parts]));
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

/// Starts each step at once.
pub fn count_in_parallel(world: *World, run: *Run, input: Count) Error!void {
    var steps: [world_module.all_max]world_module.Call(one_step) = undefined;
    for (steps[0..input.steps], 0..) |*step, index| step.* = one_step(world, run, @intCast(index));
    try await(world_module.all(steps[0..input.steps]));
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
    var steps: [3]world_module.Call(lettered_step) = .{
        lettered_step(world, run, &name, 'a'),
        lettered_step(world, run, &name, 'b'),
        lettered_step(world, run, &name, 'c'),
    };
    try await(world_module.all(&steps));
}

fn lettered_step(world: *World, run: *Run, name: *[1]u8, letter: u8) Error!void {
    name[0] = letter;
    try await(run.step(name, world.act(run, letter)));
}

/// Two steps with one name at once, which is a mistake, beside a third one.
pub fn same_name_in_parallel(world: *World, run: *Run, _: Count) Error!void {
    var steps: [3]world_module.Call(one_step) = .{ one_step(world, run, 1), one_step(world, run, 2), one_step(world, run, 1) };
    try await(world_module.all(&steps));
}

/// Two branches at once. Each one does its step twice under one name, which is a mistake.
pub fn same_name_late(world: *World, run: *Run, _: Count) Error!void {
    var branches: [2]world_module.Call(repeated_step) = .{ repeated_step(world, run, 0), repeated_step(world, run, 1) };
    try await(world_module.all(&branches));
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
    var steps: [2]world_module.Call(outer_step) = .{ outer_step(world, run, 1), outer_step(world, run, 2) };
    try await(world_module.all(&steps));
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
    inner: world_module.Call(one_step),

    pub const WaitResult = Error!void;

    pub fn wait_poll(outer: *UnfinishedInnerStep) ?WaitResult {
        _ = outer.inner.wait_poll();
        return {};
    }

    pub fn wait_stop(outer: *UnfinishedInnerStep) void {
        outer.inner.wait_stop();
    }
};

/// Waits for two steps until the first one has failed. Then it waits for the second one only, or polls it once more.
pub fn dropped_step(world: *World, run: *Run, input: Count) Error!void {
    try await(DroppedStep{ .world = world, .waits = input.steps > 0, .steps = .{ one_step(world, run, 1), one_step(world, run, 2) } });
}

const DroppedStep = struct {
    world: *World,
    waits: bool,
    is_stopped: bool = false,
    polls_left: u32 = 1,
    steps: [2]world_module.Call(one_step),

    pub const WaitResult = Error!void;

    pub fn wait_poll(dropped: *DroppedStep) ?WaitResult {
        if (dropped.is_stopped and !dropped.waits) return error.Stopped;
        if (dropped.polls_left == 0) return null;
        const has_failed = dropped.world.events.get(.retry_scheduled) > 0;
        if (!has_failed) _ = dropped.steps[0].wait_poll();
        if (has_failed and !dropped.waits) dropped.polls_left -= 1;
        return dropped.steps[1].wait_poll();
    }

    pub fn wait_stop(dropped: *DroppedStep) void {
        dropped.is_stopped = true;
        for (&dropped.steps) |*step| step.wait_stop();
    }
};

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

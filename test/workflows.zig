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
    try await(run.step("reserve", world.act(run, price)));
    await(run.step("charge", world.act(run, price))) catch |err| {
        if (err != error.CardDeclined) return err;
        try await(run.step("release", world.act(run, price)));
        return error.CardDeclined;
    };
    var parcel: u8 = 0;
    while (parcel < order.parcels.len) : (parcel += 1) {
        try await(run.step_for("ship", parcel_id(order.parcels[parcel]), world.act(run, price + parcel)));
    }
    return .{ .price = price, .parcels = parcel };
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

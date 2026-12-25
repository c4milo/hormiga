//! An order that survives a crash. `zig build run` ships it, and `zig build test` compares what it
//! prints with expected.txt.
//!
//! With `-Dpostgres`, `zig build run-postgres` ships it with a storage in PostgreSQL. The workflow and the shop are the same.
const std = @import("std");
const oruga_build = @import("oruga");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const has_postgres = b.option(bool, "postgres", "Build the program with a storage in PostgreSQL") orelse false;
    const hormiga_dependency = b.dependency("hormiga", .{ .target = target, .optimize = optimize, .postgres = has_postgres });
    const hormiga = hormiga_dependency.module("hormiga");
    // The generator runs on the machine that builds, so it takes the target of the host.
    const oruga = b.dependency("oruga", .{ .target = b.graph.host });

    const shop = b.createModule(.{ .root_source_file = b.path("src/shop.zig") });
    shop.addImport("hormiga", hormiga);
    // oruga translates each function with an `await`. The file that it writes can import modules, and no files.
    const orders = b.createModule(.{ .root_source_file = oruga_build.generate(b, oruga, b.path("src/orders.zig")) });
    orders.addImport("oruga", oruga.module("oruga"));
    orders.addImport("shop", shop);

    const exe = b.addExecutable(.{ .name = "order", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    exe.root_module.addImport("hormiga", hormiga);
    exe.root_module.addImport("orders", orders);
    exe.root_module.addImport("shop", shop);
    b.installArtifact(exe);

    b.step("run", "Ship an order through a crash").dependOn(&b.addRunArtifact(exe).step);
    const check = b.addRunArtifact(exe);
    check.expectStdOutEqual(@embedFile("expected.txt"));
    b.step("test", "Ship it, and compare what the program prints").dependOn(&check.step);
    if (!has_postgres) return;

    const postgres = b.addExecutable(.{ .name = "order_postgres", .root_module = b.createModule(.{
        .root_source_file = b.path("src/postgres.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    postgres.root_module.addImport("hormiga", hormiga);
    postgres.root_module.addImport("orders", orders);
    postgres.root_module.addImport("shop", shop);
    for ([_][]const u8{ "hormiga_postgres", "trompa", "trompa_rotor", "rotor" }) |name|
        postgres.root_module.addImport(name, hormiga_dependency.module(name));
    b.installArtifact(postgres);
    const run = b.addRunArtifact(postgres);
    if (b.args) |arguments| run.addArgs(arguments);
    b.step("run-postgres", "Ship an order through PostgreSQL. With `-- crash`, end in the middle").dependOn(&run.step);
}

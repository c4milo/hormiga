//! An order that survives a crash. `zig build run` ships it, and `zig build test` compares what it
//! prints with expected.txt.
const std = @import("std");
const oruga_build = @import("oruga");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const hormiga = b.dependency("hormiga", .{ .target = target, .optimize = optimize }).module("hormiga");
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
}

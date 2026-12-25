//! The tests: those of `src/`, and those of `test/`, whose workflows oruga translates.
const std = @import("std");

pub const Options = struct {
    hormiga: *std.Build.Module,
    oruga: *std.Build.Module,
    /// The file that oruga made of test/workflows.zig.
    workflows: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
};

pub fn add(b: *std.Build, step: *std.Build.Step, options: Options) void {
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this text") orelse &.{};
    const units = b.addTest(.{ .name = "hormiga", .root_module = options.hormiga, .filters = filters });
    step.dependOn(&b.addRunArtifact(units).step);

    const world = create(b, options, b.path("test/world.zig"));
    const workflows = create(b, options, options.workflows);
    workflows.addImport("oruga", options.oruga);
    workflows.addImport("world", world);

    const system = create(b, options, b.path("test/test.zig"));
    system.addImport("world", world);
    system.addImport("workflows", workflows);
    const program = b.addTest(.{ .name = "test", .root_module = system, .filters = filters });
    step.dependOn(&b.addRunArtifact(program).step);
}

fn create(b: *std.Build, options: Options, root: std.Build.LazyPath) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = root, .target = options.target, .optimize = options.optimize });
    module.addImport("hormiga", options.hormiga);
    return module;
}

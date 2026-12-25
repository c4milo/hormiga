//! The tests: those of `src/`, and those of `test/`, whose workflows oruga translates.
const std = @import("std");
const postgres_build = @import("postgres.zig");

pub const Options = struct {
    hormiga: *std.Build.Module,
    oruga: *std.Build.Module,
    postgres: ?*std.Build.Module,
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
    if (options.postgres) |postgres| add_postgres(b, step, options, .{ .postgres = postgres, .world = world, .workflows = workflows }, filters);
    const program = b.addTest(.{ .name = "test", .root_module = system, .filters = filters });
    step.dependOn(&b.addRunArtifact(program).step);
}

fn create(b: *std.Build, options: Options, root: std.Build.LazyPath) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = root, .target = options.target, .optimize = options.optimize });
    module.addImport("hormiga", options.hormiga);
    return module;
}

const PostgresModules = struct { postgres: *std.Build.Module, world: *std.Build.Module, workflows: *std.Build.Module };

/// `test` runs the tests that need no server, and compiles the others. `test-postgres` runs those.
fn add_postgres(b: *std.Build, step: *std.Build.Step, options: Options, modules: PostgresModules, filters: []const []const u8) void {
    const units = b.addTest(.{ .name = "postgres", .root_module = modules.postgres, .filters = filters });
    step.dependOn(&b.addRunArtifact(units).step);

    const socket = b.option([]const u8, "postgres-socket", "The directory of the Unix socket of a server, for test-postgres");
    const settings = b.addOptions();
    settings.addOption([]const u8, "socket_directory", socket orelse "");
    const system = create(b, options, b.path("test/postgres_test.zig"));
    system.addImport("world", modules.world);
    system.addImport("workflows", modules.workflows);
    system.addImport("hormiga_postgres", modules.postgres);
    system.addOptions("settings", settings);
    postgres_build.import_trompa(b, system);
    const program = b.addTest(.{ .name = "postgres-server", .root_module = system, .filters = filters });
    step.dependOn(&program.step);
    const server_step = b.step("test-postgres", "Run the tests of hormiga_postgres against a server (needs -Dpostgres-socket)");
    const run = &b.addRunArtifact(program).step;
    server_step.dependOn(if (socket != null) run else &b.addFail("test/postgres.sh starts a server and gives -Dpostgres-socket").step);
}

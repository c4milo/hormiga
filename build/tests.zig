//! The tests: those of `src/`, and those of `test/`, whose workflows oruga translates.
const std = @import("std");
const postgres_build = @import("postgres.zig");

pub const Options = struct {
    hormiga: *std.Build.Module,
    oruga: *std.Build.Module,
    postgres: ?*std.Build.Module,
    s3: ?*std.Build.Module,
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
    if (options.postgres) |postgres| add_postgres(b, step, options, .{ .storage = postgres, .world = world, .workflows = workflows }, filters);
    if (options.s3) |s3| add_s3(b, step, options, .{ .storage = s3, .world = world, .workflows = workflows }, filters);
    const program = b.addTest(.{ .name = "test", .root_module = system, .filters = filters });
    step.dependOn(&b.addRunArtifact(program).step);
    add_refused(b, step, options);
}

/// Programs that must not compile. Each one is a file in test/refused/, with the end of the message that it must give.
const refused = [_]struct { name: []const u8, message: []const u8 }{
    .{ .name = "call_waits_for_promise", .message = "move that `all` into the workflow and make each of its calls a step" },
    .{ .name = "call_without_declaration", .message = "for a type that runs no call and polls no promise" },
    .{ .name = "deadlock_as_terminal_error", .message = "error.Deadlock is no terminal error: hormiga or oruga gives it a meaning" },
};

fn add_refused(b: *std.Build, step: *std.Build.Step, options: Options) void {
    for (refused) |mistake| {
        const root = b.path(b.fmt("test/refused/{s}.zig", .{mistake.name}));
        const compile = b.addObject(.{ .name = mistake.name, .root_module = create(b, options, root) });
        compile.root_module.addImport("oruga", options.oruga);
        compile.expect_errors = .{ .contains = mistake.message };
        step.dependOn(&compile.step);
    }
}

fn create(b: *std.Build, options: Options, root: std.Build.LazyPath) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = root, .target = options.target, .optimize = options.optimize });
    module.addImport("hormiga", options.hormiga);
    return module;
}

/// What the tests of a storage import.
const StorageModules = struct { storage: *std.Build.Module, world: *std.Build.Module, workflows: *std.Build.Module };

/// `test` runs the tests that need no server, and compiles the others. `test-postgres` runs those.
fn add_postgres(b: *std.Build, step: *std.Build.Step, options: Options, modules: StorageModules, filters: []const []const u8) void {
    const units = b.addTest(.{ .name = "postgres", .root_module = modules.storage, .filters = filters });
    step.dependOn(&b.addRunArtifact(units).step);

    const socket = b.option([]const u8, "postgres-socket", "The directory of the Unix socket of a server, for test-postgres");
    const settings = b.addOptions();
    settings.addOption([]const u8, "socket_directory", socket orelse "");
    const system = create(b, options, b.path("test/postgres_test.zig"));
    system.addImport("world", modules.world);
    system.addImport("workflows", modules.workflows);
    system.addImport("hormiga_postgres", modules.storage);
    system.addOptions("settings", settings);
    postgres_build.import_trompa(b, system);
    const program = b.addTest(.{ .name = "postgres-server", .root_module = system, .filters = filters });
    step.dependOn(&program.step);
    const server_step = b.step("test-postgres", "Run the tests of hormiga_postgres against a server (needs -Dpostgres-socket)");
    const run = &b.addRunArtifact(program).step;
    server_step.dependOn(if (socket != null) run else &b.addFail("test/postgres.sh starts a server and gives -Dpostgres-socket").step);
}

/// `test` runs the tests with the simulated store, and compiles those that need a server. `test-s3` runs these.
fn add_s3(b: *std.Build, step: *std.Build.Step, options: Options, modules: StorageModules, filters: []const []const u8) void {
    const units = b.addTest(.{ .name = "s3", .root_module = modules.storage, .filters = filters });
    step.dependOn(&b.addRunArtifact(units).step);

    const simulated = b.addTest(.{ .name = "s3-simulated", .root_module = create_s3(b, options, modules, "test/s3_test.zig"), .filters = filters });
    step.dependOn(&b.addRunArtifact(simulated).step);

    const port = b.option(u16, "s3-port", "The port of a MinIO server on this machine, for test-s3");
    const settings = b.addOptions();
    settings.addOption(u16, "port", port orelse 0);
    const system = create_s3(b, options, modules, "test/s3_server_test.zig");
    system.addOptions("settings", settings);
    system.addImport("rotor", b.modules.get("colibri_rotor").?);
    const program = b.addTest(.{ .name = "s3-server", .root_module = system, .filters = filters });
    step.dependOn(&program.step);
    const server_step = b.step("test-s3", "Run the tests of hormiga_s3 against a server (needs -Ds3-port)");
    const run = &b.addRunArtifact(program).step;
    server_step.dependOn(if (port != null) run else &b.addFail("test/s3.sh starts a server and gives -Ds3-port").step);
}

fn create_s3(b: *std.Build, options: Options, modules: StorageModules, root: []const u8) *std.Build.Module {
    const module = create(b, options, b.path(root));
    module.addImport("world", modules.world);
    module.addImport("workflows", modules.workflows);
    module.addImport("hormiga_s3", modules.storage);
    for ([_][]const u8{ "colibri", "stdx" }) |name| module.addImport(name, b.modules.get(name).?);
    return module;
}

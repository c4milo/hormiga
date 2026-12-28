//! The module `hormiga_s3`, a storage in a store that speaks S3. It needs colibri, which only a program that asks for the
//! module fetches.
const std = @import("std");

const Module = std.Build.Module;

/// `stdx` is the one of hormiga and of colibri. The program makes the crypto context of its client with it.
pub fn add(b: *std.Build, hormiga: *Module, stdx: *Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?*Module {
    const colibri = b.lazyDependency("colibri", .{ .target = target, .release = optimize != .Debug, .rotor = true }) orelse return add_empty(b);
    // colibri fetches its rotor after itself, so it has none until Zig has run the build once more.
    const rotor = colibri.module("colibri").import_table.get("rotor") orelse return add_empty(b);
    const module = b.addModule("hormiga_s3", .{ .root_source_file = b.path("src/s3/s3.zig"), .target = target, .optimize = optimize });
    module.addImport("hormiga", hormiga);
    module.addImport("stdx", stdx);
    use_colibri(module, colibri.module("colibri"));
    const program_modules = [_]struct { []const u8, *Module }{
        .{ "colibri", colibri.module("colibri") },
        // The rotor of trompa can be another version, and it has the name `rotor`.
        .{ "colibri_rotor", rotor },
        .{ "stdx", stdx },
    };
    for (program_modules) |named| b.modules.put(b.graph.arena, named[0], named[1]) catch @panic("out of memory");
    return module;
}

/// Empty modules under the same names, so that a program can name them before Zig has fetched colibri and its
/// rotor. Zig then runs the build again.
fn add_empty(b: *std.Build) ?*Module {
    for ([_][]const u8{ "hormiga_s3", "colibri", "colibri_rotor", "stdx" }) |name| _ = b.addModule(name, .{});
    return null;
}

/// Gives the module the colibri of the program, because one program needs one colibri.
pub fn use_colibri(hormiga_s3: *Module, colibri: *Module) void {
    hormiga_s3.addImport("colibri", colibri);
}

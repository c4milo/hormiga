//! The module `hormiga_postgres`, a storage in PostgreSQL. It needs trompa, which only a program that asks for the
//! module fetches.
const std = @import("std");

const Module = std.Build.Module;

/// The modules of trompa. The program makes its client with them.
const trompa_modules = [_][]const u8{ "trompa", "trompa_rotor", "rotor" };

pub fn add(b: *std.Build, hormiga: *Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?*Module {
    const trompa = b.lazyDependency("trompa", .{ .target = target, .release = optimize != .Debug }) orelse return null;
    const module = b.addModule("hormiga_postgres", .{ .root_source_file = b.path("src/postgres/postgres.zig"), .target = target, .optimize = optimize });
    module.addImport("hormiga", hormiga);
    use_trompa(module, trompa.module("trompa"), trompa.module("trompa_rotor"));
    for (trompa_modules) |name| b.modules.put(b.graph.arena, name, trompa.module(name)) catch @panic("out of memory");
    return module;
}

/// Gives the module the trompa of the program, because one program needs one trompa.
pub fn use_trompa(hormiga_postgres: *Module, trompa: *Module, trompa_rotor: *Module) void {
    hormiga_postgres.addImport("trompa", trompa);
    hormiga_postgres.addImport("trompa_rotor", trompa_rotor);
}

pub fn import_trompa(b: *std.Build, module: *Module) void {
    for (trompa_modules) |name| module.addImport(name, b.modules.get(name).?);
}

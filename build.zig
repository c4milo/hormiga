//! The build of hormiga.
//!
//! - `zig build test` runs the tests, the lint and the format check.
//! - `zig build test-postgres -Dpostgres-socket=<directory>` runs the tests of the storage in PostgreSQL against a
//!   server. test/postgres.sh starts one for it.
//! - `zig build lint` scores cognitive complexity and runs the rules of tools/lint.zig.
//! - `zig build lint-commits` checks the commit messages that this branch adds.
//! - `zig build prove -Dsapo` proves the rules that `src/*_proofs.zig` states, for every input.
//! - `zig build hooks` makes git run .githooks/pre-push, which runs `zig build pre-push`.
const std = @import("std");
const commits = @import("build/commits.zig");
const lint = @import("build/lint.zig");
const postgres = @import("build/postgres.zig");
const prove = @import("build/prove.zig");
const tests = @import("build/tests.zig");

/// What a program with a trompa of its own calls from its `build.zig`, with the module `hormiga_postgres`.
pub const use_trompa = postgres.use_trompa;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const has_postgres = b.option(bool, "postgres", "Build the module hormiga_postgres, with trompa") orelse is_root(b);
    // The options that trompa gives, so that Zig builds one stdx for both.
    const release = optimize != .Debug;
    const stdx = if (has_postgres) b.dependency("stdx", .{ .target = target, .release = release, .crypto = true }) else b.dependency("stdx", .{ .target = target, .release = release });
    const hormiga = b.addModule("hormiga", .{ .root_source_file = b.path("src/hormiga.zig"), .target = target, .optimize = optimize });
    hormiga.addImport("stdx", stdx.module("stdx"));

    // Null until Zig has fetched trompa. Zig then runs `build` again.
    const postgres_module = if (has_postgres) postgres.add(b, hormiga, target, optimize) orelse return else null;

    // The rest is for hormiga alone: a program that depends on it fetches no tool.
    if (!is_root(b)) return;
    const test_step = b.step("test", "Run the tests, the lint and the format check");
    if (b.lazyImport(@This(), "oruga")) |oruga_build| {
        if (b.lazyDependency("oruga", .{ .target = b.graph.host })) |oruga| {
            tests.add(b, test_step, .{
                .hormiga = hormiga,
                .oruga = oruga.module("oruga"),
                .postgres = postgres_module,
                .workflows = oruga_build.generate(b, oruga, b.path("test/workflows.zig")),
                .target = target,
                .optimize = optimize,
            });
        }
    }
    prove.add(b, @This(), stdx.module("stdx"));
    const pepegrillo = b.lazyDependency("pepegrillo", .{}) orelse return;
    const tools = lint.add(b, pepegrillo.module("pepegrillo"));
    commits.add_lint(b, tools.commit_lint);
    commits.add_hooks(b);
    test_step.dependOn(commits.add_hook_check(b, pepegrillo));
    test_step.dependOn(tools.step);
    b.step("pre-push", "Run the quick checks that .githooks/pre-push runs").dependOn(tools.step);
}

fn is_root(b: *std.Build) bool {
    return b.pkg_hash.len == 0;
}

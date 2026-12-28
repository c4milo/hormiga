//! The build of hormiga.
//!
//! - `zig build test` runs the tests, the lint and the format check.
//! - `zig build test-postgres -Dpostgres-socket=<directory>` runs the tests of the storage in PostgreSQL against a
//!   server. test/postgres.sh starts one for it.
//! - `zig build test-s3 -Ds3-port=<port>` runs the tests of the storage in S3 against a server. test/s3.sh starts one for
//!   it.
//! - `zig build lint` scores cognitive complexity and runs the rules of tools/lint.zig.
//! - `zig build lint-commits` checks the commit messages that this branch adds.
//! - `zig build prove -Dsapo` proves the rules that `src/*_proofs.zig` states, for every input.
//! - `zig build hooks` makes git run .githooks/pre-push, which runs `zig build pre-push`.
const std = @import("std");
const commits = @import("build/commits.zig");
const lint = @import("build/lint.zig");
const postgres = @import("build/postgres.zig");
const prove = @import("build/prove.zig");
const s3 = @import("build/s3.zig");
const tests = @import("build/tests.zig");

/// What a program with a trompa of its own calls from its `build.zig`, with the module `hormiga_postgres`.
pub const use_trompa = postgres.use_trompa;
/// The same for a colibri of its own, with the module `hormiga_s3`.
pub const use_colibri = s3.use_colibri;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const has_postgres = b.option(bool, "postgres", "Build the module hormiga_postgres, with trompa") orelse is_root(b);
    const has_s3 = b.option(bool, "s3", "Build the module hormiga_s3, with colibri") orelse is_root(b);
    // The options that trompa and colibri give, so that Zig builds one stdx for all.
    const release = optimize != .Debug;
    const stdx = add_stdx(b, target, release, has_postgres or has_s3);
    const hormiga = b.addModule("hormiga", .{ .root_source_file = b.path("src/hormiga.zig"), .target = target, .optimize = optimize });
    hormiga.addImport("stdx", stdx.module("stdx"));

    // Null until Zig has fetched trompa or colibri. Zig then runs `build` again.
    const postgres_module = if (has_postgres) postgres.add(b, hormiga, target, optimize) else null;
    const s3_module = if (has_s3) s3.add(b, hormiga, stdx.module("stdx"), target, optimize) else null;
    if (has_postgres != (postgres_module != null) or has_s3 != (s3_module != null)) return;

    // The rest is for hormiga alone: a program that depends on it fetches no tool.
    if (!is_root(b)) return;
    const test_step = b.step("test", "Run the tests, the lint and the format check");
    if (b.lazyImport(@This(), "oruga")) |oruga_build| {
        if (b.lazyDependency("oruga", .{ .target = b.graph.host })) |oruga| {
            tests.add(b, test_step, .{
                .hormiga = hormiga,
                .oruga = oruga.module("oruga"),
                .postgres = postgres_module,
                .s3 = s3_module,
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

/// A program that asks for neither module builds no crypto.
fn add_stdx(b: *std.Build, target: std.Build.ResolvedTarget, release: bool, has_crypto: bool) *std.Build.Dependency {
    if (has_crypto) return b.dependency("stdx", .{ .target = target, .release = release, .crypto = true });
    return b.dependency("stdx", .{ .target = target, .release = release });
}

fn is_root(b: *std.Build) bool {
    return b.pkg_hash.len == 0;
}

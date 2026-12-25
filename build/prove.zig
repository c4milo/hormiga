//! `zig build prove -Dsapo [-- <part of a name>]`: the proofs of `src/`, which sapo checks for every input
//! inside their bounds. It is not part of `zig build test`, because it fetches sapo and CBMC.
const std = @import("std");

const proof_files = [_][]const u8{ "key_proofs.zig", "memory_proofs.zig", "retry_proofs.zig" };

/// CBMC follows each byte, and a workflow has 64 steps of 4 KiB. The rules of the storage do not depend on
/// these sizes, so the proofs read a copy of `src/` where the two are small.
const small_limits = [_][2][]const u8{
    .{ "json_bytes_max: usize = 4096;", "json_bytes_max: usize = 4;" },
    .{ "steps_max: usize = 64;", "steps_max: usize = 2;" },
};

/// `build_file` is `build.zig` itself, whose manifest names sapo.
pub fn add(b: *std.Build, comptime build_file: type, stdx: *std.Build.Module) void {
    const is_wanted = b.option(bool, "sapo", "Fetch sapo and CBMC, for the step prove") orelse false;
    const step = b.step("prove", "Prove the keys, the waits and the storage in memory (needs -Dsapo)");
    if (!is_wanted) return step.dependOn(&b.addFail("this step fetches sapo and CBMC, so it needs -Dsapo").step);
    const sapo = b.lazyImport(build_file, "sapo") orelse return;
    const dependency = b.lazyDependency("sapo", .{}) orelse return;
    const sources = copy_with_small_limits(b);
    for (proof_files) |file| {
        step.dependOn(&sapo.add_proofs(b, dependency, .{
            .root_source_file = sources.path(b, file),
            .imports = &.{.{ .name = "stdx", .module = stdx }},
        }).step);
    }
}

fn copy_with_small_limits(b: *std.Build) std.Build.LazyPath {
    var limits: []const u8 = @embedFile("../src/limits.zig");
    for (small_limits) |change| {
        std.debug.assert(std.mem.count(u8, limits, change[0]) == 1);
        limits = std.mem.replaceOwned(u8, b.allocator, limits, change[0], change[1]) catch @panic("out of memory");
    }
    const copy = b.addWriteFiles();
    _ = copy.addCopyDirectory(b.path("src"), "src", .{ .exclude_extensions = &.{"limits.zig"} });
    _ = copy.add("src/limits.zig", limits);
    return copy.getDirectory().path(b, "src");
}

//! The commit-message linter: Conventional Commits, by pepegrillo's default limits.
const std = @import("std");
const pepegrillo = @import("pepegrillo");

pub fn main(init: std.process.Init) !void {
    return pepegrillo.commit.main(init, .{
        .scope_admits_digits = false,
        .trailer_keys = &.{ "Signed-off-by", "Reviewed-by", "Refs", "Closes" },
        .third_person_forms = &.{ "adds", "fixes", "updates", "removes", "makes", "moves", "renames", "drops", "keeps" },
        .imperative_exceptions = &.{ "embed", "feed", "speed", "bring", "string" },
    });
}

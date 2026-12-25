//! The cognitive complexity check: a function and a test each stay at 15 or less.
//! The scorer is pepegrillo's. `zig build lint` gives it the limit and the paths.
const std = @import("std");
const pepegrillo = @import("pepegrillo");

pub fn main(init: std.process.Init) !void {
    return pepegrillo.complexity.main(init);
}

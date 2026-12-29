//! Inputs and results as JSON, through stdx. Its encoder takes no `void`, so a step that gives nothing
//! saves `null`.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");
const storage = @import("storage.zig");

const json = stdx.encoding.json;

pub const ReadError = error{
    /// The saved JSON does not fit the type. A changed type needs a new version of the workflow.
    SavedValueUnreadable,
};

pub const WriteError = error{
    /// The value takes more than `limits.json_bytes_max` as JSON, or JSON cannot hold it.
    ValueUnwritable,
};

pub fn write(comptime T: type, value: *const T, into: *storage.Json, features: stdx.platform.CpuFeatures) WriteError!void {
    if (T == void) return into.set("null");
    const text = json.encode_value(T, value, &into.bytes, .{
        .framing = .text,
        .whitespace = .minified,
        .null_members = .written,
        .escapes = .required,
    }, features) catch return error.ValueUnwritable;
    into.len = @intCast(text.len);
}

/// Writes how a step or a workflow ended: its value, or the name of its terminal error. Each other error is no
/// answer, and comes back.
pub fn write_answer(comptime TerminalErrors: type, comptime T: type, result: anytype, into: *storage.Json, features: stdx.platform.CpuFeatures) anyerror!storage.Ending {
    const answer = as_error_union(T, result) catch |err| {
        const terminal_error = terminal_error_named(TerminalErrors, @errorName(err)) orelse return err;
        into.set(@errorName(terminal_error));
        return .failed;
    };
    try write(T, &answer, into, features);
    return .completed;
}

/// Lets a call that cannot fail end like one that can.
fn as_error_union(comptime T: type, result: anytype) anyerror!T {
    return result;
}

/// The terminal error with this name, if there is one.
pub fn terminal_error_named(comptime TerminalErrors: type, name: []const u8) ?TerminalErrors {
    inline for (@typeInfo(TerminalErrors).error_set.?) |terminal_error| {
        if (std.mem.eql(u8, terminal_error.name, name)) return @field(TerminalErrors, terminal_error.name);
    }
    return null;
}

/// The strings of the value lie in `strings`.
pub fn read(comptime T: type, text: []const u8, strings: *[limits.json_bytes_max]u8, features: stdx.platform.CpuFeatures) ReadError!T {
    if (T == void) return if (std.mem.eql(u8, text, "null")) {} else error.SavedValueUnreadable;
    return json.decode_value(T, text, strings, .text, features) catch error.SavedValueUnreadable;
}

test "a value comes back as it was, and a changed type is refused" {
    const features: stdx.platform.CpuFeatures = .target();
    const Branch = struct { name: []const u8, size: u32 = 1 };
    var text: storage.Json = .{};
    var strings: [limits.json_bytes_max]u8 = undefined;
    try write(Branch, &.{ .name = "new \"api\"", .size = 7 }, &text, features);
    const back = try read(Branch, text.slice(), &strings, features);
    try std.testing.expectEqualStrings("new \"api\"", back.name);
    try std.testing.expectEqual(7, back.size);
    try std.testing.expectError(error.SavedValueUnreadable, read(struct { name: []const u8 }, text.slice(), &strings, features));
    // A new field with a default is safe.
    const Next = struct { name: []const u8, size: u32, zone: []const u8 = "a" };
    try std.testing.expectEqualStrings("a", (try read(Next, text.slice(), &strings, features)).zone);
}

test "a value over the limit is an error, and is never cut" {
    const features: stdx.platform.CpuFeatures = .target();
    const long: []const u8 = &@as([limits.json_bytes_max]u8, @splat('a'));
    var text: storage.Json = .{};
    try std.testing.expectError(error.ValueUnwritable, write([]const u8, &long, &text, features));
}

test "nothing is saved as null" {
    const features: stdx.platform.CpuFeatures = .target();
    var text: storage.Json = .{};
    var strings: [limits.json_bytes_max]u8 = undefined;
    try write(void, &{}, &text, features);
    try std.testing.expectEqualStrings("null", text.slice());
    try read(void, text.slice(), &strings, features);
}

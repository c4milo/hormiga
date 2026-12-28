//! The keys of the objects.
//!
//! `<prefix>workflows/<kind>/<id>.jsonl` holds one workflow, and `<prefix>unfinished/<kind>/<id>` marks one that has
//! not ended.
const std = @import("std");
const hormiga = @import("hormiga");
const stdx = @import("stdx");
const limits = @import("limits.zig");

const storage = hormiga.storage;

const workflows_directory = "workflows/";
const unfinished_directory = "unfinished/";
const extension = ".jsonl";
const uuid_bytes = stdx.uuid.constants.text_len;

comptime {
    const longest = limits.prefix_bytes_max + unfinished_directory.len + hormiga.limits.kind_bytes_max + "/".len + uuid_bytes + extension.len;
    std.debug.assert(longest <= limits.key_bytes_max);
}

pub const Buffer = [limits.key_bytes_max]u8;
pub const Key = storage.Bounded(limits.key_bytes_max);

/// The name of a workflow.
pub const Name = struct {
    kind: storage.Kind,
    id: hormiga.Uuid,

    /// `kind` is that of a workflow, so it has a limit.
    pub fn of(kind: []const u8, id: hormiga.Uuid) Name {
        return .{ .kind = storage.Kind.from(kind).?, .id = id };
    }
};

pub fn workflow(buffer: *Buffer, prefix: []const u8, name: *const Name) []const u8 {
    return join(buffer, &.{ prefix, workflows_directory, name.kind.slice(), "/", &name.id.write_text(), extension });
}

pub fn unfinished(buffer: *Buffer, prefix: []const u8, name: *const Name) []const u8 {
    return join(buffer, &.{ prefix, unfinished_directory, name.kind.slice(), "/", &name.id.write_text() });
}

/// How each key of an unfinished workflow starts.
pub fn unfinished_prefix(buffer: *Buffer, prefix: []const u8) []const u8 {
    return join(buffer, &.{ prefix, unfinished_directory });
}

/// The workflow that a key of `unfinished` names. Null for the key of something else.
pub fn parse_unfinished(prefix: []const u8, key: []const u8) ?Name {
    const rest = std.mem.cutPrefix(u8, key, prefix) orelse return null;
    const name = std.mem.cutPrefix(u8, rest, unfinished_directory) orelse return null;
    // No kind holds a slash.
    const kind, const id = std.mem.cutScalar(u8, name, '/') orelse return null;
    if (kind.len == 0) return null;
    return .{
        .kind = storage.Kind.from(kind) orelse return null,
        .id = hormiga.Uuid.parse(id) catch return null,
    };
}

fn join(buffer: *Buffer, parts: []const []const u8) []const u8 {
    var len: usize = 0;
    for (parts) |part| {
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    return buffer[0..len];
}

test "a key gives its workflow back, and another key gives none" {
    const name: Name = .of("ship order", try .parse("0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001"));
    var buffer: Buffer = undefined;
    try std.testing.expectEqualStrings("a/workflows/ship order/0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001.jsonl", workflow(&buffer, "a/", &name));
    const key = unfinished(&buffer, "a/", &name);
    try std.testing.expectEqualStrings("a/unfinished/ship order/0195d2c8-7a10-7c3e-9b1f-3f6a52d0c001", key);
    const back = parse_unfinished("a/", key).?;
    try std.testing.expectEqualStrings("ship order", back.kind.slice());
    try std.testing.expectEqual(name.id, back.id);
    try std.testing.expectEqual(null, parse_unfinished("b/", key));
    for ([_][]const u8{ "a/unfinished/", "a/unfinished/ship order", "a/unfinished/ship order/7", "a/workflows/ship order/x", "" }) |other|
        try std.testing.expectEqual(null, parse_unfinished("a/", other));
}

//! The key of a step, which a service uses to do the same request once.
const std = @import("std");
const stdx = @import("stdx");
const limits = @import("limits.zig");

const Uuid = stdx.uuid.Uuid;

/// What a key names. No kind and no name holds a slash, so no two steps have one key.
pub const Parts = struct { kind: []const u8, workflow: Uuid, name: []const u8, step: ?Uuid };

/// The parts with a slash between two of them. `key_proofs.zig` proves that a key fits, and that two
/// different steps have two different keys.
pub fn write(bytes: *[limits.key_bytes_max]u8, parts: Parts) []const u8 {
    var len: usize = 0;
    append(bytes, &len, parts.kind);
    append(bytes, &len, "/");
    append(bytes, &len, &parts.workflow.write_text());
    append(bytes, &len, "/");
    append(bytes, &len, parts.name);
    if (parts.step) |step| {
        append(bytes, &len, "/");
        append(bytes, &len, &step.write_text());
    }
    return bytes[0..len];
}

/// Public for its proof alone.
pub fn append(bytes: *[limits.key_bytes_max]u8, len: *usize, text: []const u8) void {
    @memcpy(bytes[len.*..][0..text.len], text);
    len.* += text.len;
}

/// Whether `text` can be a kind or a name in a key.
pub fn is_part(text: []const u8, bytes_max: usize) bool {
    return text.len > 0 and text.len <= bytes_max and std.mem.findScalar(u8, text, '/') == null;
}

test "the longest key has each part whole" {
    const kind: [limits.kind_bytes_max]u8 = @splat('k');
    const name: [limits.step_name_bytes_max]u8 = @splat('n');
    const id: Uuid = .{ .bytes = @splat(0xab) };
    const id_text = "abababab-abab-abab-abab-abababababab";
    var bytes: [limits.key_bytes_max]u8 = undefined;
    const longest = write(&bytes, .{ .kind = &kind, .workflow = id, .name = &name, .step = id });
    try std.testing.expectEqual(limits.key_bytes_max, longest.len);
    try std.testing.expectEqualStrings(&kind ++ "/" ++ id_text ++ "/" ++ &name ++ "/" ++ id_text, longest);
    try std.testing.expectEqualStrings("k/" ++ id_text ++ "/n", write(&bytes, .{ .kind = "k", .workflow = id, .name = "n", .step = null }));
}

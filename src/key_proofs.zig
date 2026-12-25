//! The proofs of the keys, for any kind, name and ID that hormiga takes (`zig build prove -Dsapo`).
const stdx = @import("stdx");
const sapo = @import("sapo");
const key = @import("key.zig");
const limits = @import("limits.zig");

const Uuid = stdx.uuid.Uuid;
const uuid_bytes = stdx.uuid.constants.text_len;
const text_bytes_max = @max(limits.kind_bytes_max, limits.step_name_bytes_max);
const Texts = struct { kind: [limits.kind_bytes_max]u8, name: [limits.step_name_bytes_max]u8 };

/// Any parts that `key.is_part` lets through. The build and `Progress.begin_step` refuse others.
fn any_parts(texts: *const Texts) key.Parts {
    return .{
        .kind = any_part(&texts.kind),
        .workflow = .{ .bytes = sapo.any([16]u8) },
        .name = any_part(&texts.name),
        .step = if (sapo.any(bool)) .{ .bytes = sapo.any([16]u8) } else null,
    };
}

fn any_part(bytes: []const u8) []const u8 {
    for (bytes) |byte| sapo.assume(byte != '/');
    const len = sapo.any(usize);
    sapo.assume(len > 0 and len <= bytes.len);
    return bytes[0..len];
}

/// A write past the end of the buffer fails the proof too.
pub fn proof_a_key_fits() void {
    const texts = sapo.any(Texts);
    var bytes: [limits.key_bytes_max]u8 = undefined;
    const written = key.write(&bytes, any_parts(&texts));
    sapo.cover(written.len == limits.key_bytes_max, "the longest key is written");
    sapo.assert(written.len <= limits.key_bytes_max, "the key fits");
}
pub const proof_a_key_fits_options: sapo.Options = layout_options;

/// `append` puts each byte of the text at its place, and changes no other byte. The text has up to 8 bytes,
/// because a longer one takes CBMC minutes. The test of `write` has the longest texts.
pub fn proof_append_writes_its_text_alone() void {
    var bytes = sapo.any([limits.key_bytes_max]u8);
    var text_bytes: [8]u8 = undefined;
    const text = sapo.any_slice(u8, &text_bytes);
    const start = sapo.any(usize);
    sapo.assume(start <= bytes.len - text.len);
    const index = sapo.any(usize);
    sapo.assume(index < bytes.len);
    const before = bytes[index];
    var len = start;
    key.append(&bytes, &len, text);
    sapo.assert(len == start + text.len, "the length grows by the text");
    const is_inside = index >= start and index - start < text.len;
    sapo.assert(bytes[index] == if (is_inside) text[index - start] else before, "each byte is right");
}
pub const proof_append_writes_its_text_alone_options: sapo.Options = .{ .unwind = 10, .copy_len_max = 8 };

/// One place in a key, which can be any, and the byte that `append` writes there.
var probe: struct { index: usize, byte: u8 } = undefined;

/// What the proof above says of `append`, for the byte at `probe` alone. A key is too large for CBMC to
/// follow all its bytes through each call.
fn append_at_probe(_: *[limits.key_bytes_max]u8, len: *usize, text: []const u8) void {
    if (probe.index >= len.* and probe.index - len.* < text.len) probe.byte = text[probe.index - len.*];
    len.* += text.len;
}

/// A key is the kind, a slash, the ID of the workflow, a slash and the name. The ID of the step follows
/// after one more slash. The kind and the name hold no slash, and an ID has one length, so the slashes of
/// a key say where each part ends. Two steps with one key would therefore have the same parts.
pub fn proof_a_key_holds_each_part_whole() void {
    const texts = sapo.any(Texts);
    const parts = any_parts(&texts);
    probe = .{ .index = sapo.any(usize), .byte = sapo.any(u8) };
    var bytes: [limits.key_bytes_max]u8 = undefined;
    const written = key.write(&bytes, parts);
    sapo.assume(probe.index < written.len);
    var end: usize = 0;
    assert_part(&end, parts.kind);
    assert_part(&end, "/");
    assert_part(&end, &parts.workflow.write_text());
    assert_part(&end, "/");
    assert_part(&end, parts.name);
    if (parts.step) |step| {
        assert_part(&end, "/");
        assert_part(&end, &step.write_text());
    }
    sapo.assert(written.len == end, "the key holds nothing else");
}
pub const proof_a_key_holds_each_part_whole_options: sapo.Options = .{
    .unwind = text_bytes_max + 2,
    .copy_len_max = text_bytes_max,
    .solver = .cadical,
    .stubs = &.{sapo.stub(key.append, append_at_probe)},
};

/// The part starts at `end`. The byte at `probe`, when it is in the part, is the part's.
fn assert_part(end: *usize, part: []const u8) void {
    if (probe.index >= end.* and probe.index - end.* < part.len) {
        sapo.assert(probe.byte == part[probe.index - end.*], "the part is whole");
    }
    end.* += part.len;
}

const layout_options: sapo.Options = .{ .unwind = text_bytes_max + 2, .copy_len_max = text_bytes_max };

/// The proof above compares the texts of the IDs, so two IDs must not share one.
pub fn proof_the_text_of_an_id_gives_it_back() void {
    const id: Uuid = .{ .bytes = sapo.any([16]u8) };
    const read = Uuid.parse(&id.write_text()) catch return sapo.assert(false, "the text is an ID");
    const index = sapo.any(usize);
    sapo.assume(index < id.bytes.len);
    sapo.assert(read.bytes[index] == id.bytes[index], "the ID is the same");
}
pub const proof_the_text_of_an_id_gives_it_back_options: sapo.Options = .{ .unwind = uuid_bytes + 2 };

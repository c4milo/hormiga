//! The object of a workflow, as JSON Lines: one line for the workflow, and then one for each finished step.
//!
//! A write puts a new first line before the steps, and can add a step after them. The lines of the saved steps stay as
//! they are, byte for byte.
const std = @import("std");
const hormiga = @import("hormiga");
const stdx = @import("stdx");
const limits = @import("limits.zig");

const json = stdx.encoding.json;
const storage = hormiga.storage;
const Features = hormiga.CpuFeatures;

pub const Error = error{
    /// A person changed the object to something that hormiga cannot read.
    Malformed,
};

pub const WriteError = error{
    /// The workflow has more steps than fit.
    NoSpaceLeft,
    /// A text is not UTF-8.
    InvalidUtf8,
};

/// The first line.
pub const Head = struct {
    version: u32,
    fence: u64,
    due_ms: u64,
    retries: u32,
    failed_attempts: u32,
    last_step_ms: u64,
    last_error: []const u8,
    /// Null until the workflow ends.
    ending: ?storage.Ending,
    /// The result as JSON, or the name of the terminal error.
    outcome: []const u8,
    /// JSON.
    input: []const u8,
    /// The write ID of the start. No later write changes it.
    start_id: []const u8,
    /// The ID of the write that made this object. No two writes have the same one, so a process knows its own.
    write_id: []const u8,

    /// Refuses what no part of hormiga writes.
    fn check(head: *const Head) Error!void {
        const is_short = head.last_error.len <= hormiga.limits.error_name_bytes_max and
            head.outcome.len <= hormiga.limits.json_bytes_max and head.input.len <= hormiga.limits.json_bytes_max;
        if (!is_short) return error.Malformed;
    }
};

/// The line of a step.
const StepLine = struct {
    name: []const u8,
    id: ?[]const u8,
    ending: storage.Ending,
    text: []const u8,
    finished_ms: u64,
};

/// Where the strings of a line lie.
pub const Strings = [limits.head_bytes_max]u8;

/// The bytes of one object.
pub const Document = struct {
    /// A response goes after the first `head_bytes_max` bytes, so that a longer first line has space.
    bytes: []u8,
    start: usize,
    steps_start: usize,
    end: usize,

    /// Where the next response goes.
    pub fn space(document: *Document) []u8 {
        return document.bytes[limits.head_bytes_max..];
    }

    /// An object with no line, for a new workflow.
    pub fn clear(document: *Document) void {
        document.start = limits.head_bytes_max;
        document.steps_start = document.start;
        document.end = document.start;
    }

    pub fn text(document: *const Document) []const u8 {
        return document.bytes[document.start..document.end];
    }

    /// Reads the first line of the `len` bytes that a response wrote to `space`.
    pub fn read_head(document: *Document, len: usize, strings: *Strings, features: Features) Error!Head {
        document.clear();
        document.end += len;
        const line = next_line(document.text()) orelse return error.Malformed;
        document.steps_start += line.len + 1;
        const head = json.decode_value(Head, line, strings, .text, features) catch return error.Malformed;
        try head.check();
        return head;
    }

    /// Replaces the first line. The strings of `head` do not lie in the document.
    pub fn write_head(document: *Document, head: *const Head, features: Features) WriteError!void {
        const line = try encode(Head, head, document.bytes[0 .. limits.head_bytes_max - 1], features);
        // The steps never start before `head_bytes_max`, so the longest first line fits in front of them.
        document.start = document.steps_start - line.len - 1;
        @memmove(document.bytes[document.start..][0..line.len], line);
        document.bytes[document.steps_start - 1] = '\n';
    }

    pub fn add_step(document: *Document, step: *const storage.Step, features: Features) WriteError!void {
        const id = if (step.id) |id| id.write_text() else undefined;
        const line: StepLine = .{
            .name = step.name,
            .id = if (step.id != null) &id else null,
            .ending = step.ending,
            .text = step.text,
            .finished_ms = step.now_ms,
        };
        const free = document.bytes[document.end..];
        if (free.len == 0) return error.NoSpaceLeft;
        const written = try encode(StepLine, &line, free[0 .. free.len - 1], features);
        free[written.len] = '\n';
        document.end += written.len + 1;
    }

    pub fn steps(document: *const Document, features: Features) Steps {
        return .{ .rest = document.bytes[document.steps_start..document.end], .features = features };
    }

    pub fn has_step(document: *const Document, name: []const u8, id: ?hormiga.Uuid, features: Features) Error!bool {
        var each = document.steps(features);
        var step: storage.StepRecord = undefined;
        // A line has at least one byte, so there are no more lines than bytes.
        for (0..document.bytes.len) |_| {
            if (!try each.next(&step)) return false;
            if (std.mem.eql(u8, step.name.slice(), name) and std.meta.eql(step.id, id)) return true;
        }
        return false;
    }
};

pub const Steps = struct {
    rest: []const u8,
    features: Features,

    /// Writes the next step to `step`, and gives false after the last one.
    pub fn next(steps: *Steps, step: *storage.StepRecord) Error!bool {
        if (steps.rest.len == 0) return false;
        const text = next_line(steps.rest) orelse return error.Malformed;
        steps.rest = steps.rest[text.len + 1 ..];
        var strings: Strings = undefined;
        const line = json.decode_value(StepLine, text, &strings, .text, steps.features) catch return error.Malformed;
        step.* = .{
            .name = storage.StepName.from(line.name) orelse return error.Malformed,
            .id = if (line.id) |id| hormiga.Uuid.parse(id) catch return error.Malformed else null,
            .ending = line.ending,
            .text = storage.Json.from(line.text) orelse return error.Malformed,
        };
        return true;
    }
};

/// Each line has its end, so an object that someone cut is malformed.
fn next_line(text: []const u8) ?[]const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse return null];
}

fn encode(comptime Line: type, line: *const Line, into: []u8, features: Features) WriteError![]const u8 {
    return json.encode_value(Line, line, into, .{
        .framing = .text,
        .whitespace = .minified,
        .null_members = .written,
        .escapes = .required,
    }, features) catch |err| switch (err) {
        error.InvalidUtf8 => error.InvalidUtf8,
        else => error.NoSpaceLeft,
    };
}

const testing = std.testing;
const features_of_test: Features = .target();
var test_bytes: [limits.document_bytes(hormiga.limits.steps_max)]u8 = undefined;
var test_document: Document = .{ .bytes = &test_bytes, .start = 0, .steps_start = 0, .end = 0 };
var test_strings: Strings = undefined;

fn test_head(input: []const u8, outcome: []const u8) Head {
    return .{
        .version = 1,
        .fence = std.math.maxInt(u64),
        .due_ms = std.math.maxInt(u64),
        .retries = std.math.maxInt(u32),
        .failed_attempts = std.math.maxInt(u32),
        .last_step_ms = std.math.maxInt(u64),
        .last_error = &@as([hormiga.limits.error_name_bytes_max]u8, @splat(1)),
        .ending = .failed,
        .outcome = outcome,
        .input = input,
        .start_id = &comptime hormiga.Uuid.nil.write_text(),
        .write_id = &comptime hormiga.Uuid.nil.write_text(),
    };
}

/// Copies the text to where a response goes, as a store gives it back.
fn read_back(document: *Document) Error!Head {
    const len = document.text().len;
    @memmove(document.space()[0..len], document.text());
    return document.read_head(len, &test_strings, features_of_test);
}

test "a workflow of the largest size fits, and comes back" {
    const document = &test_document;
    const quotes: [hormiga.limits.json_bytes_max]u8 = @splat('"');
    document.clear();
    const largest = test_head(&quotes, &quotes);
    try document.write_head(&largest, features_of_test);
    for (0..hormiga.limits.steps_max) |index| {
        const name: [hormiga.limits.step_name_bytes_max]u8 = @splat(@intCast(index % 31 + 1));
        const id: hormiga.Uuid = .{ .bytes = @splat(@intCast(index)) };
        try document.add_step(&.{ .name = &name, .id = id, .ending = .failed, .text = &quotes, .now_ms = std.math.maxInt(u64) }, features_of_test);
    }
    try testing.expect(document.text().len <= limits.object_bytes(hormiga.limits.steps_max));
    const head = try read_back(document);
    try testing.expectEqualStrings(&quotes, head.input);
    try testing.expectEqual(largest.fence, head.fence);
    var each = document.steps(features_of_test);
    var step: storage.StepRecord = undefined;
    for (0..hormiga.limits.steps_max) |index| {
        try testing.expect(try each.next(&step));
        try testing.expectEqual(@as(u8, @intCast(index)), step.id.?.bytes[0]);
    }
    try testing.expect(!try each.next(&step));
}

test "a longer first line and a shorter one leave the steps as they are" {
    const document = &test_document;
    document.clear();
    try document.write_head(&test_head("{}", ""), features_of_test);
    try document.add_step(&.{ .name = "charge", .id = null, .ending = .completed, .text = "{\"cents\":3}", .now_ms = 7 }, features_of_test);
    const long: [hormiga.limits.json_bytes_max]u8 = @splat('"');
    for ([_][]const u8{ &long, "", &long, "null" }) |outcome| {
        _ = try read_back(document);
        try document.write_head(&test_head("{}", outcome), features_of_test);
        try testing.expectEqualStrings(outcome, (try read_back(document)).outcome);
        try testing.expect(try document.has_step("charge", null, features_of_test));
        try testing.expect(!try document.has_step("charge", .nil, features_of_test));
        try testing.expect(!try document.has_step("send", null, features_of_test));
    }
}

test "an object that is cut or that a person broke is malformed" {
    const document = &test_document;
    document.clear();
    try document.write_head(&test_head("{}", ""), features_of_test);
    const len = document.text().len;
    @memmove(document.space()[0..len], document.text());
    for (0..len) |cut| try testing.expectError(error.Malformed, document.read_head(cut, &test_strings, features_of_test));
    _ = try document.read_head(len, &test_strings, features_of_test);
    document.bytes[document.end] = '{';
    document.end += 1;
    try testing.expectError(error.Malformed, document.has_step("charge", null, features_of_test));
}

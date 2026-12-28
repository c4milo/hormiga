//! The limits of the storage in S3.
const hormiga = @import("hormiga");

const core = hormiga.limits;

/// The bytes of the start of each key, which `Options.prefix` gives.
pub const prefix_bytes_max: usize = 256;
/// The bytes of a key. S3 takes no longer one.
pub const key_bytes_max: usize = 1024;
/// The bytes of an entity tag, with its quotes.
pub const entity_tag_bytes_max: usize = 128;
/// The bytes of the headers of a response, which is as much as colibri reads.
pub const headers_bytes_max: usize = 16_384;

/// The bytes of the response of a write, which is empty or an error in XML.
pub const write_response_bytes_max: usize = 16_384;

/// The bytes of a UUID as text.
pub const uuid_bytes: usize = 36;
/// JSON writes one byte of a text as six at most, such as `\u0001`.
const escaped_byte_max: usize = 6;
/// An input or a result is JSON already, so at most each of its bytes is a quote or a backslash, which takes two.
const escaped_json_bytes_max: usize = 2 * core.json_bytes_max;
/// The names of the members of one line, its numbers and its UUID.
const line_members_bytes_max: usize = 512;

/// The bytes of the first line of a workflow's object, with the end of the line.
pub const head_bytes_max: usize = 2 * escaped_json_bytes_max + escaped_byte_max * core.error_name_bytes_max + line_members_bytes_max;
/// The bytes of the line of a step.
pub const step_bytes_max: usize = escaped_json_bytes_max + escaped_byte_max * core.step_name_bytes_max + line_members_bytes_max;
/// The bytes of the object of a workflow.
pub const object_bytes_max: usize = head_bytes_max + core.steps_max * step_bytes_max;

/// The keys that one listing asks for.
pub const page_keys_max: usize = 100;
/// The listings of one look. A store with more unfinished workflows than they hold gets more looks.
pub const pages_max: usize = 100;

/// How often one call reads an object and writes it. A write can meet one of another process, or get no answer.
pub const tries_max: u32 = 4;
/// How many requests one poll begins, when each one has its answer at once.
pub const requests_per_poll_max: usize = 64;

/// S3 refuses a request whose time is this far from its own.
const time_skew_max_ms: u64 = 900_000;

comptime {
    // `retry` and `renew_lease` give no time but one that is this much later, and it signs their requests.
    if (core.lease_ms * 2 > time_skew_max_ms or core.wait_last_ms * 2 > time_skew_max_ms) @compileError("a request must have a time that S3 takes");
}

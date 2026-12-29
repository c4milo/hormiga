//! The limits of the storage in S3.
const colibri = @import("colibri");
const hormiga = @import("hormiga");

const core = hormiga.limits;

/// The bytes of the start of each key, which `Options.prefix` gives.
pub const prefix_bytes_max: usize = 256;
/// The bytes of a key. S3 takes no longer one.
pub const key_bytes_max: usize = colibri.s3.constants.protocol.key_len_max;
/// The bytes of an entity tag, with its quotes.
pub const entity_tag_bytes_max: usize = colibri.s3.constants.limits.entity_tag_len_max;
/// The bytes of the headers of a response, which is as much as colibri reads.
pub const headers_bytes_max: usize = 16_384;

/// The bytes of the response of a write, which is empty or an error in XML.
pub const write_response_bytes_max: usize = 16_384;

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
/// The bytes of the largest object of a workflow with this many steps.
pub fn object_bytes(steps_max: usize) usize {
    return head_bytes_max + steps_max * step_bytes_max;
}
/// The bytes of a `Document` for such an object. A listing goes into the same memory.
pub fn document_bytes(steps_max: usize) usize {
    return head_bytes_max + @max(object_bytes(steps_max), page_bytes_max);
}

/// The keys that one listing asks for.
pub const page_keys_max: usize = 100;
/// The bytes of a listing. A byte of a key can take three, and each key has a time, an entity tag and an owner.
const page_bytes_max: usize = page_keys_max * (3 * key_bytes_max + 512);
/// After this many requests, a `claim` goes on to no other workflow. The write that claims one, and its new tries, can
/// still follow. The lease starts with the first request, so most of it must be left after the last.
pub const claim_requests_max: u32 = 32;
/// After the store refused a request for a workflow that can be due, the time until a claim reads it again.
pub const refused_retry_ms: u64 = 60_000;
/// The listings of one search for an abandoned workflow. It does not see the unfinished workflows after them.
pub const abandoned_pages_max: usize = 100;

/// A `claim` and a `find_abandoned` each hold the memory of a call for long, and a save must not wait for them.
pub const calls_min: usize = 3;

/// How often one call reads an object and writes it. A write can meet one of another process, or get no answer.
pub const tries_max: u32 = 4;
/// How many requests one poll begins, when each one has its answer at once.
pub const requests_per_poll_max: usize = 64;

/// S3 refuses a request whose time is this far from its own.
const time_skew_max_ms: u64 = 900_000;

comptime {
    // `retry` and `renew_lease` do not get the current time. The time of the next try, or the new end of the lease, signs
    // their requests.
    if (core.lease_ms * 2 > time_skew_max_ms or core.retry_max_interval_ms * 2 > time_skew_max_ms) @compileError("a request must have a time that S3 takes");
}

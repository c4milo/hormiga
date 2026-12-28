//! The limits of the storage in PostgreSQL. Times are in milliseconds.

/// The kinds and versions that one engine can run. They go into one request, so a program with a hundred of them
/// gives its client more `request_bytes`. If not, each claim ends with `RequestTooLarge`.
pub const registered_workflows_max: usize = 256;

/// How long one query may take, with the wait for a connection. It is well under the lease of 30 seconds, so a
/// process that gets no answer to a lease renewal can ask again.
pub const query_ms: i64 = 5_000;

/// The last time that the storage writes, which is the end of the year 9999.
pub const time_last_ms: u64 = 253_402_300_799_999;

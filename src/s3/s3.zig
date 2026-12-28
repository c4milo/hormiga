//! A storage of hormiga in a bucket of a store that speaks S3, such as Amazon S3 or MinIO, through
//! colibri. Each request runs on the event loop of the program.
//!
//! The store must refuse a write whose condition, `If-None-Match: *` or `If-Match`, does not hold. A read and a listing must
//! see each write that ended before them, and a listing must be in the order of the keys.
//!
//! One object holds one workflow. Each write replaces the object only if nobody changed it since it was read, so of two
//! processes that write at once, the store refuses one.
pub const limits = @import("limits.zig");
pub const Storage = @import("s3_storage.zig").Storage;

test {
    _ = @import("keys.zig");
    _ = @import("document.zig");
    _ = @import("exchange.zig");
}

//! A storage of hormiga in PostgreSQL 15 or later, through trompa. Each query runs on the event loop of the program.
//!
//! - `statements` go into the options of the program's client.
//! - `Migrations` makes the tables. A program with a tool for its migrations takes `schema_versions` in its place.
//! - `Storage` goes to the engine, and `Queries.take` gets each event of the client.
//!
//! The tables are in the first schema of the client's search path.
const trompa_rotor = @import("trompa_rotor");
const statements_module = @import("statements.zig");

pub const limits = @import("limits.zig");
pub const Queries = @import("queries.zig").Queries;
pub const Storage = @import("postgres_storage.zig").Storage;

pub const statements = statements_module.all;
pub const schema_versions = statements_module.schema_versions;
pub const Migrations = trompa_rotor.SchemaVersions(&schema_versions, .{ .table = "hormiga_versions" });

test {
    _ = @import("queries.zig");
    _ = @import("rows.zig");
}

//! What a failure of PostgreSQL means to hormiga, for a program that has no rules of its own.
const std = @import("std");
const trompa = @import("trompa");
const trompa_rotor = @import("trompa_rotor");

/// The queries of `Client`, a client of trompa. They give the program the event of each query that ends.
pub fn Queries(comptime Client: type) type {
    return trompa_rotor.PolledQueries(Client, Rules);
}

const Rules = struct {
    /// The engine tells each of them in a `storage_failed` event.
    pub const Error = error{
        /// No answer came in time, the connection ended, or the server stops, starts or is full. A write may have
        /// happened.
        DatabaseUnavailable,
        /// PostgreSQL refused the statement. Often the tables are not there, or the user may not write to them.
        DatabaseRefused,
        /// The write is on the primary, and no standby has said that it has it.
        NotOnStandby,
        /// A workflow has more saved steps than the engine's `steps_max`.
        TooManySteps,
    };

    pub fn error_of(failure: *const trompa.Failure) Error {
        return switch (failure.cause) {
            .connection, .deadline, .canceled, .closed => error.DatabaseUnavailable,
            .server => if (passes(failure.server.?.sqlstate)) error.DatabaseUnavailable else error.DatabaseRefused,
            else => error.DatabaseRefused,
        };
    }

    /// Without a standby, the write could go with the primary. hormiga treats it as a write that may not have happened.
    /// Another warning, such as one of a trigger, says nothing about the write.
    pub fn warning_error_of(warning: *const trompa.ServerError) ?Error {
        return if (is_about_standby(warning)) error.NotOnStandby else null;
    }
};

/// The first two characters of the codes that go away with time: a broken connection, a conflict with another
/// transaction, a lack of space or connections, and a server that an operator stops.
const passing_classes = [_][2]u8{ "08".*, "40".*, "53".*, "57".* };

fn passes(state: trompa.SqlState) bool {
    const class = state.class();
    for (passing_classes) |passing| if (std.mem.eql(u8, &class, &passing)) return true;
    return false;
}

/// PostgreSQL gives the end of the wait for a standby no code of its own, so its text decides. A server that stops has a
/// code, and it ends the wait too. A server whose `lc_messages` is not English translates the text, and then nothing tells
/// this warning.
fn is_about_standby(warning: *const trompa.ServerError) bool {
    if (warning.sqlstate == .admin_shutdown) return true;
    return std.mem.find(u8, warning.message, "synchronous replication") != null;
}

test "a server that stops is not a server that refuses" {
    try std.testing.expect(passes(.admin_shutdown));
    try std.testing.expect(passes(.too_many_connections));
    try std.testing.expect(!passes(.undefined_table));
    try std.testing.expect(!passes(.insufficient_privilege));
}

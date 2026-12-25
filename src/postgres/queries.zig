//! What a failure of PostgreSQL means to hormiga, for a program that has no rules of its own.
const trompa = @import("trompa");
const trompa_rotor = @import("trompa_rotor");

/// The queries of `Client`, a client of trompa. They give the program the event of each query that ends.
pub fn Queries(comptime Client: type) type {
    return trompa_rotor.PolledQueries(Client, Rules);
}

const Rules = struct {
    /// The engine tells each of them in a `storage_failed` event.
    pub const Error = error{
        /// No answer came in time, or the connection ended. A write may have happened.
        DatabaseUnavailable,
        /// PostgreSQL refused the statement. Often the tables are not there, or the user may not write to them.
        DatabaseRefused,
        /// The write is on the primary, and no standby has said that it has it.
        NotOnStandby,
    };

    pub fn error_of(failure: *const trompa.Failure) Error {
        return switch (failure.cause) {
            .connection, .deadline, .canceled, .closed => error.DatabaseUnavailable,
            else => error.DatabaseRefused,
        };
    }

    /// The write could go with the primary. hormiga treats it as a write that may not have happened.
    pub fn warning_error_of(_: *const trompa.ServerError) ?Error {
        return error.NotOnStandby;
    }
};

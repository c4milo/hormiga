//! A deadlock is a mistake in the workflow, so it must not be saved as an answer.
const hormiga = @import("hormiga");

comptime {
    _ = hormiga.Run(error{Deadlock});
}

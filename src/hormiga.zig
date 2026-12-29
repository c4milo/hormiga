//! hormiga: durable execution. A program writes a long job as one function made of named steps. The
//! library saves the result of each step, so after a crash another process runs only the steps that
//! have no saved result.
//!
//! `Workflow` names a function, `Run` makes its steps, and `Engine` runs the workflows on the event loop
//! of the program. A storage keeps them: `Memory`, or a type with the calls of `storage`.
//!
//! The library opens no socket, starts no thread, reads no clock, and allocates only in `init`.
const stdx = @import("stdx");

pub const limits = @import("limits.zig");
pub const storage = @import("storage.zig");
pub const Engine = @import("engine.zig").Engine;
pub const Event = @import("event.zig").Event;
pub const Memory = @import("memory/memory.zig").Memory;
pub const Run = @import("run.zig").Run;
pub const Status = @import("status.zig").Status;
pub const Workflow = @import("workflow.zig").Workflow;

/// stdx's types that this library takes, so a program needs no stdx of its own.
pub const CpuFeatures = stdx.platform.CpuFeatures;
pub const Uuid = stdx.uuid.Uuid;

test {
    _ = @import("key.zig");
    _ = @import("progress.zig");
    _ = @import("storage.zig");
    _ = @import("value.zig");
}

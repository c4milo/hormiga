//! The writes of the process that has a workflow: it reads the object, checks the fence, and replaces the object if nobody
//! changed it in between.
const std = @import("std");
const hormiga = @import("hormiga");
const keys = @import("keys.zig");
const document_module = @import("document.zig");
const exchange_module = @import("exchange.zig");

const Error = exchange_module.Error;
const Exchange = exchange_module.Exchange;
const Head = document_module.Head;
const storage = hormiga.storage;

pub const Change = union(enum) {
    save_step: storage.Step,
    retry: storage.Retry,
    /// The new end of the lease.
    renew_lease: u64,
    end: storage.End,

    /// The time of the requests. Two of the changes have only a time that is a little later.
    fn time_ms(change: *const Change) u64 {
        return switch (change.*) {
            .save_step => |step| step.now_ms,
            .retry => |next_try| next_try.due_ms,
            .renew_lease => |until_ms| until_ms,
            .end => |ended| ended.now_ms,
        };
    }
};

pub const Update = struct {
    pub const Answer = storage.Saved;

    name: keys.Name,
    fence: u64,
    change: Change,
    write_id: hormiga.Uuid,
    tries: u32 = 0,
    sent: enum { get, put, delete_mark } = .get,

    pub fn begin(update: *Update, exchange: *Exchange) void {
        update.sent = .get;
        exchange.get(&update.name, update.change.time_ms());
    }

    pub fn go_on(update: *Update, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        return switch (update.sent) {
            .get => switch (answer) {
                .done => update.apply(exchange),
                .absent => .lost,
                .unavailable => update.try_again(exchange),
                .too_large, .conflict, .refused => exchange_module.error_of(answer),
            },
            .put => switch (answer) {
                .done => update.finish(exchange),
                // Another write was first, or this one was and its answer is lost. Read the object again to know which.
                .absent, .conflict, .unavailable, .too_large => update.try_again(exchange),
                .refused => error.StoreRefused,
            },
            // The workflow has ended, whatever the store says. The next look deletes a mark that is still there.
            .delete_mark => .saved,
        };
    }

    fn try_again(update: *Update, exchange: *Exchange) Error!?Answer {
        try exchange_module.count_try(&update.tries);
        update.begin(exchange);
        return null;
    }

    /// The object has the change.
    fn finish(update: *Update, exchange: *Exchange) ?Answer {
        if (update.change != .end) return .saved;
        update.sent = .delete_mark;
        exchange.delete_mark(&update.name, update.change.time_ms());
        return null;
    }

    fn apply(update: *Update, exchange: *Exchange) Error!?Answer {
        const features = exchange.store.features();
        const document = &exchange.document;
        var strings: document_module.Strings = undefined;
        var head = try exchange.read_head(&strings);
        const write_id = update.write_id.write_text();
        if (std.mem.eql(u8, head.write_id, &write_id)) return update.finish(exchange);
        if (head.ending != null or head.fence != update.fence) return .lost;
        if (!exchange.keep_entity_tag()) return error.StoreRefused;
        if (update.change == .save_step) {
            const step = &update.change.save_step;
            if (try document.has_step(step.name, step.id, features)) return .exists;
            try exchange_module.check_write(document.add_step(step, features));
        }
        change_head(&head, &update.change);
        head.write_id = &write_id;
        try exchange_module.check_write(document.write_head(&head, features));
        update.sent = .put;
        exchange.put(&update.name, .unchanged, update.change.time_ms());
        return null;
    }
};

/// The writes that save no step.
pub const Hold = struct {
    pub const Answer = storage.Held;

    update: Update,

    pub fn begin(hold: *Hold, exchange: *Exchange) void {
        hold.update.begin(exchange);
    }

    pub fn go_on(hold: *Hold, exchange: *Exchange, answer: exchange_module.Answer) Error!?Answer {
        const saved = try hold.update.go_on(exchange, answer) orelse return null;
        return if (saved == .lost) .lost else .held;
    }

    /// The round knows the end of the lease as the due time, and the next try is before it.
    pub fn makes_due(hold: *const Hold, answer: Answer) bool {
        return answer == .held and hold.update.change == .retry;
    }
};

fn change_head(head: *Head, change: *const Change) void {
    switch (change.*) {
        .save_step => |step| {
            head.waits = 0;
            head.attempts = 0;
            head.last_error = "";
            head.last_step_ms = step.now_ms;
        },
        .retry => |next_try| {
            head.due_ms = next_try.due_ms;
            head.waits = next_try.waits;
            head.attempts = next_try.attempts;
            head.last_error = next_try.last_error;
        },
        .renew_lease => |until_ms| head.due_ms = until_ms,
        .end => |ended| {
            head.ending = ended.ending;
            head.outcome = ended.text;
        },
    }
}

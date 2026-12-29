//! The scan of the storage in S3 through the marks of the unfinished workflows, against a simulated store.
const std = @import("std");
const hormiga = @import("hormiga");
const hormiga_s3 = @import("hormiga_s3");
const s3_shop = @import("s3_shop.zig");
const shop_module = @import("shop.zig");
const storage_contract = @import("storage_contract.zig");

const Case = s3_shop.Case;
const id = shop_module.id;
const kind = storage_contract.kind;

const workflows = s3_shop.prefix ++ "workflows/";
const unfinished = s3_shop.prefix ++ "unfinished/";

var record_steps: [hormiga.limits.steps_max]hormiga.storage.StepRecord = undefined;
var record: hormiga.storage.Record = storage_contract.empty_record(&record_steps);

fn start_many(case: *Case, count: u32) !void {
    for (0..count) |index| {
        const new: hormiga.storage.StartRequest = .{ .kind = kind, .id = id(@intCast(index + 1)), .version = 1, .input = "{}", .now_ms = 10 };
        try std.testing.expectEqual(.started, try case.contract().wait(case.process.storage.start(new)));
    }
}

test "a claim goes through more workflows than one listing gives, and each one gets its turn" {
    const count = 230;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    const storage = &case.process.storage;
    try start_many(&case, count);
    // A lease ends before the next claim, so each workflow is always due.
    var claims: [count]u32 = @splat(0);
    for (0..2 * count) |round| {
        try std.testing.expectEqual(.claimed, try contract.claim(1_000 * (round + 1), &record));
        for (0..count) |index| claims[index] += @intFromBool(std.meta.eql(record.id, id(@intCast(index + 1))));
    }
    for (claims) |claimed| try std.testing.expectEqual(2, claimed);
    // The last lease of all is the last to end.
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 1_000 * (count + 1) + 100 }, try contract.claim(1_000 * count, &record));
    const abandoned = (try contract.wait(storage.find_abandoned(1_000_000))).?;
    try std.testing.expectEqual(1_000 * (count + 1) + 100, abandoned.due_ms);
}

test "a mark without a workflow stays, and that of an ended workflow goes" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    const nil = "/00000000-0000-0000-0000-000000000000";
    const mark = unfinished ++ kind ++ nil;
    // A start of another process is between its two writes.
    try case.store.write(mark, "\n");
    try case.store.write(unfinished ++ "no workflow", "\n");
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = null }, try contract.claim(10, &record));
    try std.testing.expect(case.store.find(mark) != null);
    _ = try contract.start(kind, 1);
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(.held, try contract.end(record.lease()));
    try std.testing.expectEqual(null, case.store.find(mark));
    // The process ended before it deleted the mark.
    try case.store.write(mark, "\n");
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = null }, try contract.claim(10, &record));
    try std.testing.expectEqual(null, case.store.find(mark));
    try std.testing.expect(case.store.find(workflows ++ kind ++ nil ++ ".jsonl") != null);
}

test "an object that a person broke is reported, and does not hold up the others" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    try start_many(&case, 3);
    var buffer: [128]u8 = undefined;
    const key = try std.fmt.bufPrint(&buffer, workflows ++ kind ++ "/{s}.jsonl", .{id(2).write_text()});
    try case.store.write(key, "{\"fence\":1}\n");
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(id(3), record.id);
    try std.testing.expectError(error.Malformed, contract.claim(10, &record));
    // The claim after the error ends the scan, so an idle engine can sleep again.
    const sent = case.process.client.sent;
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 110 }, try contract.claim_once(10, &record, true));
    try std.testing.expectEqual(1, case.process.client.sent - sent);
}

test "a scan reads no workflow twice because of a broken one" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    try start_many(&case, 3);
    for (0..3) |_| try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    var buffer: [128]u8 = undefined;
    const key = try std.fmt.bufPrint(&buffer, workflows ++ kind ++ "/{s}.jsonl", .{id(2).write_text()});
    try case.store.write(key, "");
    const sent = case.process.client.sent;
    try std.testing.expectError(error.Malformed, contract.claim_once(10, &record, false));
    // Two listings and a read of each workflow, and at most one read more where the scan started.
    try std.testing.expect(case.process.client.sent - sent <= 6);
}

test "a claim that finds nothing due sends a limited number of requests" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try start_many(&case, 100);
    // None of them is due, so a claim reads as many as it may.
    var claims: usize = 0;
    while (true) : (claims += 1) {
        const sent = case.process.client.sent;
        const claimed = try case.contract().claim_once(9, &record, claims > 0);
        try std.testing.expect(case.process.client.sent - sent <= hormiga_s3.limits.claim_requests_max);
        if (claimed.none_due.? == 10) break;
        // The next claim goes on at once.
        try std.testing.expectEqual(9, claimed.none_due.?);
    }
    try std.testing.expect(claims >= 3);
}

test "a workflow that starts where the scan has already been is found by the next claims" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try start_many(&case, 100);
    for (0..100) |_| try std.testing.expectEqual(.claimed, try case.contract().claim(10, &record));
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 20 }, try case.contract().claim_once(20, &record, false));
    // Its key comes before each other one.
    try std.testing.expectEqual(.started, try case.contract().start(kind, 1));
    try std.testing.expectEqual(.claimed, try case.contract().claim(20, &record));
    try std.testing.expectEqual(hormiga.Uuid.nil, record.id);
}

test "a workflow that waits for a new try where the scan has already been is found by the next claims" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    try start_many(&case, 100);
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    const first: hormiga.storage.Lease = .{ .kind = kind, .id = record.id, .fence = record.fence };
    for (1..100) |_| try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 20 }, try case.contract().claim_once(20, &record, false));
    const next_try: hormiga.storage.Retry = .{ .due_ms = 20, .retries = 1, .failed_attempts = 1, .last_error = "" };
    try std.testing.expectEqual(.held, try contract.wait(case.process.storage.retry(first, next_try)));
    try std.testing.expectEqual(.claimed, try contract.claim(20, &record));
    try std.testing.expectEqual(first.id, record.id);
}

test "an idle claim is one listing, also after a workflow was claimed" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    _ = try contract.start(kind, 1);
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(.held, try contract.end(record.lease()));
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = null }, try contract.claim(10, &record));
    const sent = case.process.client.sent;
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = null }, try contract.claim(10, &record));
    try std.testing.expectEqual(sent + 1, case.process.client.sent);
}

test "a mark that the store does not delete is reported" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    try start_many(&case, 2);
    case.store.refuses_delete = true;
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(.held, try contract.end(record.lease()));
    // The round goes on after the workflow, so it meets the other one first.
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectError(error.StoreRefused, contract.claim(10, &record));
    case.store.refuses_delete = false;
    try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 110 }, try contract.claim(10, &record));
}

test "one busy answer does not end the search for an abandoned workflow, and a stop does" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    try start_many(&case, 50);
    const client = &case.process.client;
    const storage = &case.process.storage;
    client.fault = .busy;
    client.fault_at = client.sent + 20;
    try std.testing.expect(try case.contract().wait(storage.find_abandoned(100)) != null);

    const sent = client.sent;
    var find = storage.find_abandoned(100);
    try std.testing.expectEqual(null, find.wait_poll());
    find.wait_stop();
    try client.turn();
    try std.testing.expect(find.wait_poll() != null);
    try std.testing.expectEqual(sent + 1, client.sent);
}

test "a workflow whose read got no answer is claimed by the next claim" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    try start_many(&case, 2);
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    const client = &case.process.client;
    client.fault = .busy;
    client.fault_at = client.sent + 2;
    try std.testing.expectError(error.StoreUnavailable, contract.claim(10, &record));
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    try std.testing.expectEqual(id(2), record.id);
}

test "a start whose answer is lost is a start, also when another process has claimed the workflow" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var other: s3_shop.Process = undefined;
    try other.init(&case.store, 2);
    defer other.deinit();
    const client = &case.process.client;
    client.fault = .lost_after;
    client.fault_at = 3;
    var start = case.process.storage.start(.{ .kind = kind, .id = .nil, .version = 1, .input = "{}", .now_ms = 10 });
    while (client.sent < 3) {
        try std.testing.expectEqual(null, start.wait_poll());
        if (client.sent < 3) try client.turn();
    }
    // The third request writes the workflow.
    try client.turn();
    s3_shop.current = &other.client;
    const contract: storage_contract.Contract(s3_shop.Storage) = .{ .storage = &other.storage, .settle = s3_shop.settle };
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
    s3_shop.current = client;
    try std.testing.expectEqual(.started, try case.contract().wait(start));
}

test "a due workflow that the store does not let hormiga write is tried again after a minute" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const contract = case.contract();
    try start_many(&case, 100);
    case.store.refuses_replace = true;
    var resume_scan = false;
    while (true) {
        const sent = case.process.client.sent;
        const claimed = contract.claim_once(10, &record, resume_scan) catch |err| {
            try std.testing.expectEqual(error.StoreRefused, err);
            break;
        };
        try std.testing.expectEqual(hormiga.storage.Claimed{ .none_due = 10 }, claimed);
        try std.testing.expect(case.process.client.sent - sent <= hormiga_s3.limits.claim_requests_max + 1);
        resume_scan = true;
    }
    const again: hormiga.storage.Claimed = .{ .none_due = 10 + hormiga_s3.limits.refused_retry_ms };
    try std.testing.expectEqual(again, try contract.claim_once(10, &record, true));
    case.store.refuses_replace = false;
    try std.testing.expectEqual(.claimed, try contract.claim(10, &record));
}

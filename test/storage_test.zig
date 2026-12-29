//! The storage in memory.
const std = @import("std");
const hormiga = @import("hormiga");
const storage_contract = @import("storage_contract.zig");

const Memory = hormiga.Memory;
const gpa = std.testing.allocator;

test "the storage in memory holds the contract" {
    var memory: Memory = try .init(gpa, .{ .workflows_max = 2, .steps_max = 2 });
    defer memory.deinit(gpa);
    try storage_contract.check_contract(Memory, .{ .storage = &memory });
}

test "a full storage says so" {
    var memory: Memory = try .init(gpa, .{ .workflows_max = 1, .steps_max = 0 });
    defer memory.deinit(gpa);
    const contract: storage_contract.Contract(Memory) = .{ .storage = &memory };
    const two: *storage_contract.TwoRecords = try .create();
    defer gpa.destroy(two);
    const record = &two.records[0];
    _ = try contract.start(storage_contract.kind, 1);
    try std.testing.expectError(error.NoSpaceLeft, contract.start("another kind", 1));
    _ = try contract.claim(10, record);
    try std.testing.expectError(error.NoSpaceLeft, contract.save(record.lease(), null, "One"));
}

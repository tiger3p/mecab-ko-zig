// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Costs = @import("../lexicon/costs.zig").Costs;
const f = @import("candidate_test_support.zig");

fn cycle(a: Allocator) !void {
    const bytes = try a.dupe(u8, &f.matrix());
    const address = @intFromPtr(bytes.ptr);
    var costs = try Costs.initOwned(a, bytes, "42,6000,42,9,43,-100");
    defer costs.deinit();
    try t.expectEqual(address, @intFromPtr(costs.values.ptr));
    try t.expectEqualDeep(&[_]i16{ 0, 13, -4, 11, 7, 19 }, costs.values);
    try t.expectEqual(@as(u16, 3), costs.right_count);
    try t.expectEqual(@as(u16, 2), costs.left_count);
    try t.expectEqual(@as(i16, 11), try costs.transition(0, 1));
    try t.expectEqual(@as(i32, 6000), costs.spacePenalty(42, true));
}

test "owned matrix adopts its allocation and handles every allocation failure" {
    try cycle(t.allocator);
    try t.checkAllAllocationFailures(t.allocator, cycle, .{});
}

test "owned matrix consumes malformed shapes and invalid penalties" {
    const matrix = f.matrix();
    for (0..matrix.len) |len| {
        const bytes = try t.allocator.dupe(u8, matrix[0..len]);
        try t.expectError(error.InvalidMatrix, Costs.initOwned(t.allocator, bytes, ""));
    }
    const bytes = try t.allocator.dupe(u8, &matrix);
    try t.expectError(error.InvalidPenalty, Costs.initOwned(t.allocator, bytes, "42"));
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    const buffer = try failing.allocator().dupe(u8, &matrix);
    try t.expectError(error.OutOfMemory, Costs.initOwned(failing.allocator(), buffer, "42,6000"));
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "owned matrix retains signed extremes after overlapping forward decode" {
    var image = f.matrix();
    const expected = [_]i16{ -32768, 32767, -1, 0, 1, -32767 };
    for (expected, 0..) |value, i| f.put(i16, &image, 4 + i * 2, value);
    var costs = try Costs.initOwned(t.allocator, try t.allocator.dupe(u8, &image), "");
    defer costs.deinit();
    try t.expectEqualDeep(&expected, costs.values);
}

// Deliberately returns odd-address byte allocations; typed allocations still satisfy alignment.
const Unaligned = struct {
    backing: Allocator,
    fn allocator(self: *Unaligned) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const self: *Unaligned = @ptrCast(@alignCast(ctx));
        if (alignment == .@"1") {
            const pointer = self.backing.rawAlloc(len + 1, .@"2", ret) orelse return null;
            return pointer + 1;
        }
        return self.backing.rawAlloc(len, alignment, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret: usize) void {
        const self: *Unaligned = @ptrCast(@alignCast(ctx));
        if (alignment == .@"1") {
            self.backing.rawFree((memory.ptr - 1)[0 .. memory.len + 1], .@"2", ret);
        } else self.backing.rawFree(memory, alignment, ret);
    }
};

fn unalignedCycle(backing: Allocator) !void {
    var unaligned = Unaligned{ .backing = backing };
    const a = unaligned.allocator();
    const buffer = try a.dupe(u8, &f.matrix());
    try t.expect(@intFromPtr(buffer.ptr) % @alignOf(i16) != 0);
    var costs = try Costs.initOwned(a, buffer, "42,6000");
    defer costs.deinit();
    try t.expect(costs.owned_matrix_bytes == null);
    try t.expectEqualDeep(&[_]i16{ 0, 13, -4, 11, 7, 19 }, costs.values);
}

test "unaligned owned matrix falls back to a decoded copy and consumes failures" {
    try unalignedCycle(t.allocator);
    try t.checkAllAllocationFailures(t.allocator, unalignedCycle, .{});
    var unaligned = Unaligned{ .backing = t.allocator };
    const a = unaligned.allocator();
    const malformed = try a.dupe(u8, &.{ 1, 0, 2 });
    try t.expectError(error.InvalidMatrix, Costs.initOwned(a, malformed, ""));
}

fn borrowedCycle(a: Allocator) !void {
    const image = try a.alignedAlloc(u8, .@"2", f.matrix().len);
    defer a.free(image);
    @memcpy(image, &f.matrix());
    var costs = try Costs.initBorrowed(a, image, "42,6000,42,9");
    defer costs.deinit();
    try t.expect(costs.borrows_values);
    try t.expectEqual(@intFromPtr(image.ptr) + 4, @intFromPtr(costs.values.ptr));
    try t.expectEqualDeep(&[_]i16{ 0, 13, -4, 11, 7, 19 }, costs.values);
    try t.expectEqualSlices(u8, &f.matrix(), image);
    try t.expectEqual(@as(i32, 6000), costs.spacePenalty(42, true));
}

test "borrowed costs retain original bytes and every allocation failure" {
    try borrowedCycle(t.allocator);
    try t.checkAllAllocationFailures(t.allocator, borrowedCycle, .{});
    try t.expectError(error.InvalidMatrix, Costs.initBorrowed(t.allocator, &.{ 1, 0, 2 }, ""));
    try t.expectError(error.InvalidPenalty, Costs.initBorrowed(t.allocator, &f.matrix(), "42"));
}

test "unaligned borrowed matrix makes a safe copy without consuming its source" {
    var unaligned = Unaligned{ .backing = t.allocator };
    const a = unaligned.allocator();
    const image = try a.dupe(u8, &f.matrix());
    defer a.free(image);
    var costs = try Costs.initBorrowed(a, image, "");
    defer costs.deinit();
    try t.expect(!costs.borrows_values);
    try t.expectEqualDeep(&[_]i16{ 0, 13, -4, 11, 7, 19 }, costs.values);
    try t.expectEqualSlices(u8, &f.matrix(), image);
}

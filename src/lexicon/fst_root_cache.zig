// SPDX-License-Identifier: BSD-3-Clause
// Immutable first-Hangul root transitions (after Apache Lucene Nori) for a validated byte FST.
const std = @import("std");
const fst = @import("fst.zig");

pub const first = 0xac00;
pub const last = 0xd7a3;
pub const missing = std.math.maxInt(u32);

/// Owns the returned table; the dictionary frees it. Empty means no useful
/// Hangul root arc. Targets are offsets, so FST/image relocation stays valid.
pub fn build(a: std.mem.Allocator, encoded: fst.Result) ![]const fst.Transition {
    const root = fst.State.init(encoded.bytes, encoded.root);
    var possible = false;
    for ([_]u8{ 0xea, 0xeb, 0xec, 0xed }) |byte| possible = possible or root.transition(encoded.bytes, byte) != null;
    if (!possible) return &.{};
    const table = try a.alloc(fst.Transition, last - first + 1);
    for (table, 0..) |*slot, index| {
        var utf8: [3]u8 = undefined;
        _ = std.unicode.utf8Encode(@intCast(first + index), &utf8) catch unreachable;
        slot.* = .{ .target = encoded.root, .output = 0 };
        for (utf8) |byte| {
            const arc = fst.State.init(encoded.bytes, slot.target).transition(encoded.bytes, byte) orelse {
                slot.target = missing;
                break;
            };
            slot.target = arc.target;
            slot.output += arc.output;
        }
    }
    return table;
}

/// The caller supplies one already validated three-byte UTF-8 character.
/// null means outside the cached range; missing means an absent root path.
pub fn lookup(table: []const fst.Transition, utf8: [3]u8) ?fst.Transition {
    if (table.len == 0) return null;
    const scalar = std.unicode.utf8Decode3(utf8) catch unreachable;
    if (scalar < first or scalar > last) return null;
    return table[scalar - first];
}

fn allocationCycle(a: std.mem.Allocator, encoded: fst.Result) !void {
    const table = try build(a, encoded);
    defer a.free(table);
    try std.testing.expectEqual(@as(u32, 0), lookup(table, "가".*).?.target);
}

test "first Hangul cache sums only arcs and distinguishes target zero missing and outside range" {
    const t = std.testing;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    const leaf = try fst.appendState(&bytes, t.allocator, 7, &.{});
    const ga3 = try fst.appendState(&bytes, t.allocator, 101, &.{.{ .label = 0x80, .target = leaf, .output = 3 }});
    const ga2 = try fst.appendState(&bytes, t.allocator, 202, &.{.{ .label = 0xb0, .target = ga3, .output = 2 }});
    const last3 = try fst.appendState(&bytes, t.allocator, null, &.{.{ .label = 0xa3, .target = leaf, .output = 7 }});
    const last2 = try fst.appendState(&bytes, t.allocator, null, &.{.{ .label = 0x9e, .target = last3, .output = 6 }});
    const root = try fst.appendState(&bytes, t.allocator, null, &.{
        .{ .label = 0xea, .target = ga2, .output = 1 },
        .{ .label = 0xed, .target = last2, .output = 5 },
    });
    const encoded: fst.Result = .{ .bytes = bytes.items, .root = root, .output = 11 };
    const table = try build(t.allocator, encoded);
    defer t.allocator.free(table);
    try t.expectEqual(@as(usize, 11172), table.len);
    try t.expectEqual(@as(u32, 0), lookup(table, "가".*).?.target);
    try t.expectEqual(@as(u32, 6), lookup(table, "가".*).?.output);
    try t.expectEqual(@as(u32, 18), lookup(table, "힣".*).?.output);
    try t.expectEqual(@as(?u32, 7), fst.State.init(bytes.items, lookup(table, "힣".*).?.target).final);
    try t.expectEqual(@as(u32, missing), lookup(table, "각".*).?.target);
    try t.expectEqual(@as(u32, missing), lookup(table, "힢".*).?.target);
    for ([_][3]u8{ "漢".*, "꯿".*, "힤".* }) |utf8| try t.expect(lookup(table, utf8) == null);
    try t.expect(lookup(&.{}, "가".*) == null);
    try t.checkAllAllocationFailures(t.allocator, allocationCycle, .{encoded});
}

test "dictionary without possible Hangul root path allocates no table" {
    const t = std.testing;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    const leaf = try fst.appendState(&bytes, t.allocator, 0, &.{});
    const root = try fst.appendState(&bytes, t.allocator, null, &.{.{ .label = 'A', .target = leaf, .output = 0 }});
    const table = try build(t.failing_allocator, .{ .bytes = bytes.items, .root = root, .output = 0 });
    try t.expectEqual(@as(usize, 0), table.len);
}

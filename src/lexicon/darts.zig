// SPDX-License-Identifier: BSD-3-Clause
// Validated internal Darts representation; logical indices and token ranges stay fixed.
// MeCab/Darts layout derived from MeCab-ko 0.996/ko-0.9.2.
// Copyright(C) 2001-2011 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
const std = @import("std");
pub const base_mask: u32 = (1 << 22) - 1;
pub const terminal_tag: u32 = 1 << 30;

fn integer(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
fn canPackBase(base: i32) bool {
    return if (base >= 0) base < (1 << 22) else -@as(i64, base) - 1 < (1 << 30);
}
fn packUnit(base: i32, check: u32, index: usize) u32 {
    if (base < 0) return terminal_tag | @as(u32, @intCast(-@as(i64, base) - 1));
    if (base == 0) return 0;
    const delta: u32 = if (index == 0) 0 else @intCast(index - check - 1);
    return @as(u32, @intCast(base)) | (delta << 22);
}

fn validateTrieUnit(darts: []const u8, index: usize, count: u32) !void {
    const base = integer(i32, darts, index * 8);
    const check = integer(u32, darts, index * 8 + 4);
    if (base > 0) {
        // Darts 0.31 reserves 257 units for every possible byte transition.
        if (@as(u32, @intCast(base)) > darts.len / 8 - 257) return error.InvalidTrie;
        if (index > 0 and (check == 0 or check >= index or index - check > 256)) return error.InvalidTrie;
    } else if (base < 0) {
        if (check != index) return error.InvalidTrie;
        const value: u32 = @intCast(-@as(i64, base) - 1);
        const start = value >> 8;
        const length = value & 255;
        if (length == 0 or start >= count or length > count - start) return error.InvalidTrie;
    } else if (check != 0) return error.InvalidTrie;
}

pub fn validate(darts: []const u8, count: u32) !bool {
    const units = darts.len / 8;
    if (units < 258 or integer(i32, darts, 0) <= 0 or integer(u32, darts, 4) != 0) return error.InvalidTrie;
    var compact = true;
    for (0..units) |index| {
        try validateTrieUnit(darts, index, count);
        compact = compact and canPackBase(integer(i32, darts, index * 8));
    }
    const root: usize = @intCast(integer(i32, darts, 0));
    if (integer(i32, darts, root * 8) < 0 and integer(u32, darts, root * 8 + 4) == root)
        return error.InvalidTrie; // The fixed compiler discards empty lexicon keys.
    return compact;
}

/// Called only after validate succeeds and before any dictionary borrow exists.
/// Forward writes never overwrite the next unread wide slot. No allocation or new validation.
pub fn compactInPlace(trie: []u8, compact: bool) usize {
    if (!compact) return trie.len;
    for (0..trie.len / 8) |index| {
        const base = integer(i32, trie, index * 8);
        const check = integer(u32, trie, index * 8 + 4);
        std.mem.writeInt(u32, trie[index * 4 ..][0..4], packUnit(base, check, index), .little);
    }
    return trie.len / 2;
}

/// Copies only the final validated representation; source remains read-only.
pub fn copyValidated(a: std.mem.Allocator, trie: []const u8, compact: bool) ![]u8 {
    if (!compact) return a.dupe(u8, trie);
    const storage = try a.alloc(u8, trie.len / 2);
    for (0..trie.len / 8) |index| {
        const base = integer(i32, trie, index * 8);
        const check = integer(u32, trie, index * 8 + 4);
        std.mem.writeInt(u32, storage[index * 4 ..][0..4], packUnit(base, check, index), .little);
    }
    return storage;
}

test "packed representability and boundary byte labels" {
    const t = std.testing;
    try t.expect(canPackBase((1 << 22) - 1));
    try t.expect(!canPackBase(1 << 22));
    try t.expect(canPackBase(-(@as(i32, 1) << 30)));
    try t.expect(!canPackBase(-(@as(i32, 1) << 30) - 1));
    try t.expectEqual(@as(u32, 7), packUnit(7, 0, 0));
    try t.expectEqual(@as(u32, 0), packUnit(0, 0, 17));
    try t.expectEqual(@as(u32, 0), (packUnit(100, 1, 2) >> 22) & 255);
    try t.expectEqual(@as(u32, 255), (packUnit(100, 1, 257) >> 22) & 255);
    try t.expectEqual(terminal_tag | 257, packUnit(-258, 99, 99));
}

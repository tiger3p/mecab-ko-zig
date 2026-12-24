// SPDX-License-Identifier: BSD-3-Clause
// L1-resident lossless UTF-8 prefix filter across user dictionaries:
//   1) exact 1-scalar terminals (256 B inline blocked-Bloom table)
//   2) exact 2-scalar terminals (first/last byte register gates + sized L1 table)
//   3) 3-scalar prefixes for >=3-scalar entries (single-word blocked-Bloom probe)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Dictionary = @import("../lexicon/dictionary.zig").Dictionary;
const fst = @import("../lexicon/fst.zig");

const single_words = 32; // 256 B inline

pub const UserPrefixFilter = struct {
    enabled: bool = false,
    has_single: bool = false,
    has_exact2: bool = false,
    has_prefix3: bool = false,
    exact2_word_mask: u32 = 0,
    prefix3_word_mask: u32 = 0,
    exact2_b0_bits: [4]u64 = @splat(0),
    exact2_b2_bits: [4]u64 = @splat(0),
    single_bits: [single_words]u64 = @splat(0),
    exact2_bits: []u64 = &.{},
    prefix3_bits: []u64 = &.{},

    pub fn init(allocator: Allocator, users: []const *const Dictionary) !UserPrefixFilter {
        if (users.len == 0) return .{};
        var counts = PrefixCounts{};
        for (users) |u| {
            const root = u.fst_root orelse return .{};
            if (!counts.scanFst(u.darts, root)) return .{};
        }
        if (counts.single == 0 and counts.exact2 == 0 and counts.prefix3 == 0) return .{};

        const e2_words = if (counts.exact2 == 0) 0 else wordsForItems(counts.exact2, 16, 4096);
        const p3_words = if (counts.prefix3 == 0) 0 else wordsForItems(counts.prefix3, 32, 65536);

        const empty_mut: []u64 = &.{};
        const e2_bits: []u64 = if (e2_words == 0) empty_mut else try allocator.alloc(u64, e2_words);
        errdefer if (e2_words != 0) allocator.free(e2_bits);
        if (e2_words != 0) @memset(e2_bits, 0);

        const p3_bits: []u64 = if (p3_words == 0) empty_mut else try allocator.alloc(u64, p3_words);
        errdefer if (p3_words != 0) allocator.free(p3_bits);
        if (p3_words != 0) @memset(p3_bits, 0);

        var filter = UserPrefixFilter{
            .enabled = true,
            .has_single = counts.single != 0,
            .has_exact2 = e2_words != 0,
            .has_prefix3 = p3_words != 0,
            .exact2_word_mask = if (e2_words == 0) 0 else @intCast(e2_words - 1),
            .prefix3_word_mask = if (p3_words == 0) 0 else @intCast(p3_words - 1),
            .exact2_bits = e2_bits,
            .prefix3_bits = p3_bits,
        };
        for (users) |u| filter.populateFromFst(u.darts, u.fst_root.?);
        return filter;
    }

    pub fn deinit(self: *UserPrefixFilter, allocator: Allocator) void {
        if (self.exact2_bits.len != 0) allocator.free(self.exact2_bits);
        if (self.prefix3_bits.len != 0) allocator.free(self.prefix3_bits);
        self.* = .{};
    }

    pub inline fn mayMatchAt(self: *const UserPrefixFilter, input: []const u8, start: usize, first_width: usize) bool {
        if (!self.enabled) return true;
        const b0 = input[start];
        const p1 = start + first_width;
        if (self.has_single) {
            if (testBlocked(&self.single_bits, single_words - 1, hashBytes(input[start..p1]))) return true;
        }
        if (p1 >= input.len) return false;
        const b_s2 = input[p1];
        const w2: usize = if (b_s2 < 0x80) 1 else if (b_s2 < 0xE0) 2 else if (b_s2 < 0xF0) 3 else 4;
        const p2 = p1 + w2;
        if (p2 > input.len) return false;

        if (self.has_exact2) {
            if ((self.exact2_b0_bits[b0 >> 6] & (@as(u64, 1) << @intCast(b0 & 63))) != 0) {
                const probe_b = input[p2 - 1];
                if ((self.exact2_b2_bits[probe_b >> 6] & (@as(u64, 1) << @intCast(probe_b & 63))) != 0) {
                    if (testBlocked(self.exact2_bits, self.exact2_word_mask, hashBytes(input[start..p2]))) return true;
                }
            }
        }
        if (!self.has_prefix3 or p2 >= input.len) return false;
        const b_s3 = input[p2];
        const w3: usize = if (b_s3 < 0x80) 1 else if (b_s3 < 0xE0) 2 else if (b_s3 < 0xF0) 3 else 4;
        const p3 = p2 + w3;
        if (p3 > input.len) return false;
        return testBlocked(self.prefix3_bits, self.prefix3_word_mask, hashBytes(input[start..p3]));
    }

    fn populateFromFst(self: *UserPrefixFilter, bytes: []const u8, root_addr: u32) void {
        const root = fst.State.init(bytes, root_addr);
        var buf: [12]u8 = undefined;
        for (0..root.count) |i| {
            const arc0 = root.arc(bytes, i);
            const w1 = utf8WidthValid(arc0.label).?;
            buf[0] = arc0.label;
            self.insertScalar1(bytes, arc0.target, &buf, 1, w1);
        }
    }

    fn insertScalar1(self: *UserPrefixFilter, bytes: []const u8, addr: u32, buf: *[12]u8, pos: usize, end1: usize) void {
        if (pos < end1) {
            const st = fst.State.init(bytes, addr);
            for (0..st.count) |i| {
                const arc = st.arc(bytes, i);
                buf[pos] = arc.label;
                self.insertScalar1(bytes, arc.target, buf, pos + 1, end1);
            }
            return;
        }
        const st1 = fst.State.init(bytes, addr);
        if (st1.final != null) {
            setBlocked(&self.single_bits, single_words - 1, hashBytes(buf[0..end1]));
        }
        for (0..st1.count) |j| {
            const arc1 = st1.arc(bytes, j);
            const w2 = utf8WidthValid(arc1.label).?;
            buf[end1] = arc1.label;
            self.insertScalar2(bytes, arc1.target, buf, end1 + 1, end1 + w2);
        }
    }

    fn insertScalar2(self: *UserPrefixFilter, bytes: []const u8, addr: u32, buf: *[12]u8, pos: usize, end2: usize) void {
        if (pos < end2) {
            const st = fst.State.init(bytes, addr);
            for (0..st.count) |i| {
                const arc = st.arc(bytes, i);
                buf[pos] = arc.label;
                self.insertScalar2(bytes, arc.target, buf, pos + 1, end2);
            }
            return;
        }
        const st2 = fst.State.init(bytes, addr);
        if (st2.final != null) {
            const b0 = buf[0];
            const last_b = buf[end2 - 1];
            self.exact2_b0_bits[b0 >> 6] |= @as(u64, 1) << @intCast(b0 & 63);
            self.exact2_b2_bits[last_b >> 6] |= @as(u64, 1) << @intCast(last_b & 63);
            setBlocked(self.exact2_bits, self.exact2_word_mask, hashBytes(buf[0..end2]));
        }
        for (0..st2.count) |k| {
            const arc2 = st2.arc(bytes, k);
            const w3 = utf8WidthValid(arc2.label).?;
            buf[end2] = arc2.label;
            self.insertScalar3(bytes, arc2.target, buf, end2 + 1, end2 + w3);
        }
    }

    fn insertScalar3(self: *UserPrefixFilter, bytes: []const u8, addr: u32, buf: *[12]u8, pos: usize, end3: usize) void {
        if (pos < end3) {
            const st = fst.State.init(bytes, addr);
            for (0..st.count) |i| {
                const arc = st.arc(bytes, i);
                buf[pos] = arc.label;
                self.insertScalar3(bytes, arc.target, buf, pos + 1, end3);
            }
            return;
        }
        setBlocked(self.prefix3_bits, self.prefix3_word_mask, hashBytes(buf[0..end3]));
    }
};

const PrefixCounts = struct {
    single: usize = 0,
    exact2: usize = 0,
    prefix3: usize = 0,

    fn scanFst(self: *PrefixCounts, bytes: []const u8, root_addr: u32) bool {
        const root = fst.State.init(bytes, root_addr);
        if (root.final != null) return false;
        for (0..root.count) |i| {
            const arc = root.arc(bytes, i);
            const w1 = utf8WidthValid(arc.label) orelse return false;
            if (!self.scanStep(bytes, arc.target, 1, w1, 1)) return false;
        }
        return true;
    }

    fn scanStep(self: *PrefixCounts, bytes: []const u8, addr: u32, pos: usize, width: usize, scalar_idx: u8) bool {
        const st = fst.State.init(bytes, addr);
        if (pos < width) {
            for (0..st.count) |i| {
                const arc = st.arc(bytes, i);
                if ((arc.label & 0xc0) != 0x80) return false;
                if (!self.scanStep(bytes, arc.target, pos + 1, width, scalar_idx)) return false;
            }
            return true;
        }
        if (scalar_idx == 1) {
            if (st.final != null) self.single += 1;
            for (0..st.count) |i| {
                const arc = st.arc(bytes, i);
                const w2 = utf8WidthValid(arc.label) orelse return false;
                if (!self.scanStep(bytes, arc.target, 1, w2, 2)) return false;
            }
            return true;
        }
        if (scalar_idx == 2) {
            if (st.final != null) self.exact2 += 1;
            for (0..st.count) |i| {
                const arc = st.arc(bytes, i);
                const w3 = utf8WidthValid(arc.label) orelse return false;
                if (!self.scanStep(bytes, arc.target, 1, w3, 3)) return false;
            }
            return true;
        }
        self.prefix3 += 1;
        return true;
    }
};

fn wordsForItems(items: usize, min_words: usize, max_words: usize) usize {
    const target_bits = items *| 20;
    const raw_words = @max(min_words, @min(max_words, (target_bits +| 63) / 64));
    return std.math.ceilPowerOfTwo(usize, raw_words) catch max_words;
}

fn utf8WidthValid(b: u8) ?usize {
    if (b < 0x80) return 1;
    if (b >= 0xC2 and b <= 0xDF) return 2;
    if (b >= 0xE0 and b <= 0xEF) return 3;
    if (b >= 0xF0 and b <= 0xF4) return 4;
    return null;
}

inline fn hashBytes(slice: []const u8) u64 {
    var lo: u64 = 0;
    var hi: u64 = @as(u64, slice.len) *% 0x9e3779b97f4a7c15;
    if (slice.len == 9) {
        lo = std.mem.readInt(u64, slice[0..8], .little);
        hi ^= slice[8];
    } else if (slice.len == 6) {
        lo = @as(u64, std.mem.readInt(u32, slice[0..4], .little)) | (@as(u64, std.mem.readInt(u16, slice[4..6], .little)) << 32);
    } else {
        for (slice, 0..) |b, idx| {
            if (idx < 8) lo |= @as(u64, b) << @intCast(idx * 8) else hi ^= @as(u64, b) << @intCast((idx - 8) * 8);
        }
    }
    var h = lo ^ (hi *% 0xbf58476d1ce4e5b9);
    h = (h ^ (h >> 30)) *% 0xbf58476d1ce4e5b9;
    h = (h ^ (h >> 27)) *% 0x94d049bb133111eb;
    return h ^ (h >> 31);
}

inline fn setBlocked(words: []u64, word_mask: u32, h: u64) void {
    const idx = @as(u32, @truncate(h >> 32)) & word_mask;
    const bit1 = @as(u64, 1) << @as(u6, @truncate(h));
    const bit2 = @as(u64, 1) << @as(u6, @truncate(h >> 8));
    const bit3 = @as(u64, 1) << @as(u6, @truncate(h >> 16));
    words[idx] |= bit1 | bit2 | bit3;
}

inline fn testBlocked(words: []const u64, word_mask: u32, h: u64) bool {
    const idx = @as(u32, @truncate(h >> 32)) & word_mask;
    const mask = (@as(u64, 1) << @as(u6, @truncate(h))) |
        (@as(u64, 1) << @as(u6, @truncate(h >> 8))) |
        (@as(u64, 1) << @as(u6, @truncate(h >> 16)));
    return (words[idx] & mask) == mask;
}

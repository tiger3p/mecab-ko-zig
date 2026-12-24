// SPDX-License-Identifier: BSD-3-Clause
// Standalone prepared dictionaries retain original Entries/features and byte FST.
const std = @import("std");
const dictionary = @import("dictionary.zig");
const fst = @import("fst.zig");
const cache = @import("fst_root_cache.zig");
const validation = @import("fst_validation.zig");
const builtin = @import("builtin");
const A = std.mem.Allocator;
const header_size = 64;
const record_size = 16;
const magic = "MKZFST01";
const format_version = 2;
const Validation = enum { full, trusted_installation };
comptime {
    if (@sizeOf(fst.Transition) != 8 or @offsetOf(fst.Transition, "target") != 0 or @offsetOf(fst.Transition, "output") != 4)
        @compileError("prepared cache wire layout requires two adjacent u32 fields");
}

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
fn write(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
pub fn isPrepared(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, magic);
}

/// Load either original MeCab bytes or a standalone prepared image. The
/// original Dictionary constructors keep their original format/error contract.
pub fn loadBorrowed(a: A, bytes: []const u8) !dictionary.Dictionary {
    return if (isPrepared(bytes)) initBorrowed(a, bytes) else dictionary.Dictionary.initBorrowed(a, bytes);
}

const Header = struct {
    kind: dictionary.Dictionary.Kind,
    count: u32,
    right: u16,
    left: u16,
    token_end: usize,
    trie_start: usize,
    trie_end: usize,
    cache_count: usize,
    root: fst.Transition,
    budget: u32,

    fn parse(bytes: []const u8) !Header {
        if (bytes.len < header_size or bytes.len > std.math.maxInt(u32) or !isPrepared(bytes)) return error.InvalidPreparedHeader;
        if (read(u32, bytes, 8) != format_version) return error.UnsupportedPreparedVersion;
        const cache_count = read(u32, bytes, 48);
        if (cache_count != 0 and cache_count != cache.last - cache.first + 1) return error.InvalidPreparedHeader;
        if (!std.mem.allEqual(u8, bytes[52..header_size], 0)) return error.InvalidPreparedHeader;
        const kind = std.enums.fromInt(dictionary.Dictionary.Kind, read(u32, bytes, 12)) orelse return error.UnsupportedKind;
        const count = read(u32, bytes, 16);
        const right = read(u32, bytes, 20);
        const left = read(u32, bytes, 24);
        const trie_len = read(u32, bytes, 28);
        const feature_len = read(u32, bytes, 32);
        if (count == 0 or right == 0 or left == 0 or right > 65535 or left > 65535 or trie_len < 2 or feature_len == 0) return error.InvalidPreparedHeader;
        const token_end = header_size + @as(u64, count) * record_size;
        const trie_start = token_end + @as(u64, cache_count) * 8;
        const trie_end = trie_start + trie_len;
        if (trie_end + feature_len != bytes.len) return error.InvalidPreparedHeader;
        return .{
            .kind = kind,
            .count = count,
            .right = @intCast(right),
            .left = @intCast(left),
            .token_end = @intCast(token_end),
            .trie_start = @intCast(trie_start),
            .trie_end = @intCast(trie_end),
            .cache_count = cache_count,
            .root = .{ .target = read(u32, bytes, 36), .output = read(u32, bytes, 40) },
            .budget = read(u32, bytes, 44),
        };
    }
};

fn validateFeatures(bytes: []const u8, header: Header, policy: Validation) !void {
    const features = bytes[header.trie_end..];
    if (policy == .full and (features[features.len - 1] != 0 or !std.unicode.utf8ValidateSlice(features))) return error.InvalidFeature;
}

// Both decoded and mapped external loads use the same record checks.
fn decodeEntry(bytes: []const u8, header: Header, index: usize, policy: Validation) !dictionary.Entry {
    const features = bytes[header.trie_end..];
    const offset = header_size + index * record_size;
    const lc = read(u16, bytes, offset);
    const rc = read(u16, bytes, offset + 2);
    if (lc >= header.left or rc >= header.right) return error.InvalidContextId;
    const stored_offset = read(u32, bytes, offset + 8);
    const minimum = header.trie_end - offset;
    if (stored_offset < minimum) return error.InvalidFeature;
    const start = stored_offset - minimum;
    const length = read(u32, bytes, offset + 12);
    if (start >= features.len or length >= features.len - start) return error.InvalidFeature;
    const feature = features[start..][0..length];
    if (policy == .full and ((start != 0 and features[start - 1] != 0) or features[start + length] != 0 or std.mem.indexOfScalar(u8, feature, 0) != null)) return error.InvalidFeature;
    return .{
        .lc = lc,
        .rc = rc,
        .pos_id = read(u16, bytes, offset + 4),
        .word_cost = read(i16, bytes, offset + 6),
        .feature = feature,
    };
}
fn entries(a: A, bytes: []const u8, header: Header, policy: Validation) ![]dictionary.Entry {
    try validateFeatures(bytes, header, policy);
    const values = try a.alloc(dictionary.Entry, header.count);
    errdefer a.free(values);
    for (values, 0..) |*entry, index| entry.* = try decodeEntry(bytes, header, index, policy);
    return values;
}

/// Borrows the immutable FST/features; owns stable decoded Entries/root cache.
/// Caller retains bytes through every dictionary/model/worker/result borrow.
/// Failure never consumes bytes. No compiler or original Darts image is needed.
pub fn initBorrowed(a: A, bytes: []const u8) !dictionary.Dictionary {
    return init(a, bytes, .full);
}

/// Installation-owner API, not an external-file validator. Caller proves that
/// encode + initBorrowed validated these exact immutable bytes at preparation,
/// and that installation/transfer retained them unchanged. Header/shape/context
/// and feature ranges are still checked; UTF-8/FST scans are not repeated.
/// Owns Entries/root cache; borrows file storage with initBorrowed's lifetime.
pub fn initTrustedBorrowed(a: A, bytes: []const u8) !dictionary.Dictionary {
    return init(a, bytes, .trusted_installation);
}

fn init(a: A, bytes: []const u8, policy: Validation) !dictionary.Dictionary {
    const header = try Header.parse(bytes);
    return initWithHeader(a, bytes, header, policy);
}
fn initWithHeader(a: A, bytes: []const u8, header: Header, policy: Validation) !dictionary.Dictionary {
    if (policy == .trusted_installation and header.root.target >= header.trie_end - header.trie_start) return error.InvalidPreparedTrie;
    const values = try entries(a, bytes, header, policy);
    errdefer a.free(values);
    const trie = bytes[header.trie_start..header.trie_end];
    if (policy == .full) try validation.validate(a, trie, header.root, header.count, header.budget);
    const hangul = try cache.build(a, .{ .bytes = @constCast(trie), .root = header.root.target, .output = header.root.output });
    errdefer a.free(hangul);
    if (policy == .full) try validateCache(bytes[header.token_end..header.trie_start], hangul);
    return .{
        .allocator = a,
        .image = bytes[header.trie_end..],
        .darts = trie,
        .fst_root = header.root.target,
        .fst_output = header.root.output,
        .fst_hangul = hangul,
        .owns_image = false,
        .owns_trie = false,
        .entries = values,
        .kind = header.kind,
        .right_context_count = header.right,
        .left_context_count = header.left,
    };
}

fn validateCache(bytes: []const u8, expected: []const fst.Transition) !void {
    if (bytes.len != expected.len * 8) return error.InvalidPreparedCache;
    for (expected, 0..) |arc, index| {
        if (read(u32, bytes, index * 8) != arc.target or read(u32, bytes, index * 8 + 4) != arc.output)
            return error.InvalidPreparedCache;
    }
}

/// Installation-owner view, not an external-file validator. Preparation fully
/// validates these exact immutable bytes, including the stored root cache.
/// Borrows records/cache/FST/features without scanning, copying or allocating.
/// entries is empty; entryCount/entryRange and lookup expose record values.
/// Public prefix/candidate adapters materialize only their requested values in
/// the calling worker. No mutable state is stored in this shared dictionary.
/// Unsupported alignment/endian uses the existing decoded loader.
/// Caller retains the complete storage through all model/worker/result borrows.
pub fn initMappedTrustedBorrowed(a: A, bytes: []const u8) !dictionary.Dictionary {
    const header = try Header.parse(bytes);
    if (builtin.cpu.arch.endian() != .little or @intFromPtr(bytes.ptr) % @alignOf(fst.Transition) != 0)
        return initWithHeader(a, bytes, header, .trusted_installation);
    if (header.root.target >= header.trie_end - header.trie_start) return error.InvalidPreparedTrie;
    return mappedView(a, bytes, header);
}

/// Full external-file validator with mapped output. One record/FST/cache
/// validation establishes the same guarantees as initBorrowed, without retained
/// decoded Entry/root-cache copies. The caller retains immutable bytes until all
/// model/worker/result borrows end. Failure does not consume the input.
pub fn initMappedBorrowed(a: A, bytes: []const u8) !dictionary.Dictionary {
    const header = try Header.parse(bytes);
    if (builtin.cpu.arch.endian() != .little or @intFromPtr(bytes.ptr) % @alignOf(fst.Transition) != 0)
        return initWithHeader(a, bytes, header, .full);
    try validateFeatures(bytes, header, .full);
    for (0..header.count) |index| _ = try decodeEntry(bytes, header, index, .full);
    const trie = bytes[header.trie_start..header.trie_end];
    try validation.validate(a, trie, header.root, header.count, header.budget);
    const expected = try cache.build(a, .{ .bytes = @constCast(trie), .root = header.root.target, .output = header.root.output });
    defer a.free(expected);
    try validateCache(bytes[header.token_end..header.trie_start], expected);
    return mappedView(a, bytes, header);
}
fn mappedView(a: A, bytes: []const u8, header: Header) dictionary.Dictionary {
    const cache_bytes = bytes[header.token_end..header.trie_start];
    const hangul = @as([*]const fst.Transition, @ptrCast(@alignCast(cache_bytes.ptr)))[0..header.cache_count];
    return .{
        .allocator = a,
        .image = bytes[header.trie_end..],
        .darts = bytes[header.trie_start..header.trie_end],
        .fst_root = header.root.target,
        .fst_output = header.root.output,
        .fst_hangul = hangul,
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = &.{},
        .mapped_records = @alignCast(bytes[header_size..header.token_end]),
        .kind = header.kind,
        .right_context_count = header.right,
        .left_context_count = header.left,
    };
}

/// Owns the returned standalone file with relative Entry references and the
/// validated root cache. Caller frees it with a. budget is the validated
/// compiler visit bound (twice the Darts unit count). Publication requires
/// initBorrowed to validate the completed bytes.
pub fn encode(a: A, source: *const dictionary.Dictionary, budget: u32) ![]u8 {
    const root = source.fst_root orelse return error.FstUnavailable;
    const features = if (source.owns_image) source.image[72 + source.darts.len ..] else source.image;
    const count = source.entryCount();
    const hangul = source.fst_hangul;
    const size = @as(u64, header_size) + @as(u64, count) * record_size + @as(u64, hangul.len) * 8 + source.darts.len + features.len;
    if (size > std.math.maxInt(u32) or budget == 0 or budget > std.math.maxInt(u32) / 4) return error.InvalidPreparedHeader;
    const token_end = header_size + count * record_size;
    const trie_start = token_end + hangul.len * 8;
    const feature_start = trie_start + source.darts.len;
    const bytes = try a.alloc(u8, @intCast(size));
    @memset(bytes[0..header_size], 0);
    @memcpy(bytes[0..magic.len], magic);
    write(u32, bytes, 8, format_version);
    write(u32, bytes, 12, @backingInt(source.kind));
    write(u32, bytes, 16, @intCast(count));
    write(u32, bytes, 20, source.right_context_count);
    write(u32, bytes, 24, source.left_context_count);
    write(u32, bytes, 28, @intCast(source.darts.len));
    write(u32, bytes, 32, @intCast(features.len));
    write(u32, bytes, 36, root);
    write(u32, bytes, 40, source.fst_output);
    write(u32, bytes, 44, budget);
    write(u32, bytes, 48, @intCast(hangul.len));
    const values = source.entryRange(0, count);
    for (0..count) |index| {
        const entry = values.at(index).value();
        const offset = header_size + index * record_size;
        write(u16, bytes, offset, entry.lc);
        write(u16, bytes, offset + 2, entry.rc);
        write(u16, bytes, offset + 4, entry.pos_id);
        write(i16, bytes, offset + 6, entry.word_cost);
        const feature_offset = @intFromPtr(entry.feature.ptr) - @intFromPtr(features.ptr);
        write(u32, bytes, offset + 8, @intCast(feature_offset + feature_start - offset));
        write(u32, bytes, offset + 12, @intCast(entry.feature.len));
    }
    for (hangul, 0..) |arc, index| {
        write(u32, bytes, token_end + index * 8, arc.target);
        write(u32, bytes, token_end + index * 8 + 4, arc.output);
    }
    @memcpy(bytes[trie_start..][0..source.darts.len], source.darts);
    @memcpy(bytes[feature_start..], features);
    return bytes;
}

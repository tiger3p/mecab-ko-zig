// SPDX-License-Identifier: BSD-3-Clause
// MeCab dictionary/Darts layout and lookup derived from MeCab-ko 0.996/ko-0.9.2.
// Copyright(C) 2001-2011 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
// Darts copyright (c) 2001-2007, Taku Kudo. See third_party/licenses/mecab-ko/BSD.
const std = @import("std");
const fst = @import("fst.zig");
const fst_root_cache = @import("fst_root_cache.zig");
const fst_compiler = @import("fst_compiler.zig");
const darts_layout = @import("darts.zig");
const Allocator = std.mem.Allocator;

pub const Span = @import("entry.zig").Span;
const entry_storage = @import("entry.zig");
pub const Entry = entry_storage.Entry;
pub const EntryRef = entry_storage.Ref;
pub const EntryRange = entry_storage.Range;

fn integer(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

/// Immutable snapshot owning decoded entries and trie storage. Do not copy it or deinit it while workers borrow it.
pub const Dictionary = struct {
    pub const Kind = enum(u32) { system = 0, user = 1, unknown = 2 };
    allocator: Allocator,
    image: []const u8,
    darts: []const u8,
    compact: bool = false,
    fst_root: ?u32 = null,
    fst_output: u32 = 0,
    fst_hangul: []const fst.Transition = &.{},
    owns_image: bool = true,
    // Prepared files borrow both immutable trie and feature pool.
    owns_trie: bool = true,
    owns_cache: bool = true,
    mapped_records: []align(2) const u8 = &.{},
    entries: []const Entry,
    kind: Kind,
    right_context_count: u32,
    left_context_count: u32,

    /// Copies caller memory; validates external bytes exactly once on the owned copy.
    pub fn init(allocator: Allocator, bytes: []const u8) !Dictionary {
        if (bytes.len < 72 or bytes.len > std.math.maxInt(u32)) return error.InvalidHeader;
        return initOwned(allocator, try allocator.dupe(u8, bytes));
    }

    /// Consumes allocator-owned bytes on success AND failure. No caller aliases
    /// may be used after entry. Retains only trie/features and decoded entries.
    pub fn initOwned(allocator: Allocator, bytes: []u8) !Dictionary {
        var image = bytes;
        errdefer allocator.free(image);
        if (image.len < 72 or image.len > std.math.maxInt(u32)) return error.InvalidHeader;
        const header = try Header.parse(image);
        const sections = try Sections.parse(image, header.count);
        const entries = try decodeEntries(allocator, image, header, sections);
        errdefer allocator.free(entries);
        const compact = try darts_layout.validate(sections.darts, header.count);
        const encoded = try fst_compiler.buildValidated(allocator, sections.darts, compact, std.mem.sliceAsBytes(entries));
        defer if (encoded) |result| allocator.free(result.bytes);
        restoreEntries(entries, image, sections);
        const cache = if (encoded) |result| try fst_root_cache.build(allocator, result) else &.{};
        errdefer allocator.free(cache);
        const trie_bytes = if (encoded) |result| result.bytes.len else sections.darts.len / (if (compact) @as(usize, 2) else 1);
        const encoding: TrieEncoding = if (encoded) |result| .{ .fst = result.bytes } else .{ .darts = compact };
        image = try compactImage(allocator, image, entries, sections, encoding);
        return .{
            .allocator = allocator,
            .image = image,
            .darts = image[72..][0..trie_bytes],
            .compact = compact,
            .fst_root = if (encoded) |result| result.root else null,
            .fst_output = if (encoded) |result| result.output else 0,
            .fst_hangul = cache,
            .entries = entries,
            .kind = header.kind,
            .right_context_count = header.right,
            .left_context_count = header.left,
        };
    }

    /// Validates external bytes once; borrows only feature storage and owns entries/trie.
    /// Caller keeps the retained feature suffix immutable/alive through all worker/result borrows.
    /// On success preceding input pages may be released; failure never consumes any source bytes.
    /// Failure never frees or changes caller bytes. image identifies the retained feature suffix.
    pub fn initBorrowed(allocator: Allocator, bytes: []const u8) !Dictionary {
        if (bytes.len < 72 or bytes.len > std.math.maxInt(u32)) return error.InvalidHeader;
        const header = try Header.parse(bytes);
        const sections = try Sections.parse(bytes, header.count);
        const entries = try decodeEntries(allocator, bytes, header, sections);
        errdefer allocator.free(entries);
        const compact = try darts_layout.validate(sections.darts, header.count);
        const encoded = try fst_compiler.buildValidated(allocator, sections.darts, compact, std.mem.sliceAsBytes(entries));
        errdefer if (encoded) |result| allocator.free(result.bytes);
        restoreEntries(entries, bytes, sections);
        const cache = if (encoded) |result| try fst_root_cache.build(allocator, result) else &.{};
        errdefer allocator.free(cache);
        const trie = if (encoded) |result| result.bytes else try darts_layout.copyValidated(allocator, sections.darts, compact);
        return .{
            .allocator = allocator,
            .image = sections.features,
            .darts = trie,
            .compact = compact,
            .fst_root = if (encoded) |result| result.root else null,
            .fst_output = if (encoded) |result| result.output else 0,
            .fst_hangul = cache,
            .owns_image = false,
            .entries = entries,
            .kind = header.kind,
            .right_context_count = header.right,
            .left_context_count = header.left,
        };
    }

    /// Load-owner-only rebinding before any worker/result/Entry borrow is published.
    /// The owner proves features has identical immutable bytes and length to image
    /// (e.g. a second mapping of the same immutable file/offset). This does not
    /// revalidate external bytes. Retains Entry/trie ownership; borrows the replacement pool.
    pub fn rebindBorrowedFeatures(self: *Dictionary, features: []const u8) void {
        std.debug.assert(!self.owns_image and self.mapped_records.len == 0 and features.len == self.image.len);
        const old_start = @intFromPtr(self.image.ptr);
        for (@constCast(self.entries)) |*entry| {
            const offset = @intFromPtr(entry.feature.ptr) - old_start;
            entry.feature = features[offset..][0..entry.feature.len];
        }
        self.image = features;
    }

    /// Load owner only, before publishing any borrow. Replacement slices must
    /// contain identical immutable bytes from the same file and offsets.
    pub fn rebindPreparedStorage(self: *Dictionary, trie: []const u8, features: []const u8) void {
        std.debug.assert(!self.owns_trie and trie.len == self.darts.len);
        self.rebindBorrowedFeatures(features);
        self.darts = trie;
    }

    pub fn deinit(self: *Dictionary) void {
        if (self.owns_cache) self.allocator.free(self.fst_hangul);
        self.allocator.free(self.entries);
        if (self.owns_image) self.allocator.free(self.image) else if (self.owns_trie) self.allocator.free(self.darts);
        self.* = undefined;
    }

    /// Legacy constructors populate entries. The opt-in mapped constructor
    /// leaves that decoded array empty and exposes values through ranges/readers.
    pub fn entryCount(self: *const Dictionary) usize {
        return if (self.mapped_records.len != 0) self.mapped_records.len / 16 else self.entries.len;
    }
    pub fn entryRange(self: *const Dictionary, start: usize, count: usize) EntryRange {
        if (self.mapped_records.len != 0) return EntryRange.mapped(@alignCast(self.mapped_records[start * 16 ..][0 .. count * 16]));
        return EntryRange.decoded(self.entries[start..][0..count]);
    }

    pub fn compatible(self: *const Dictionary, other: *const Dictionary) bool {
        return self.left_context_count == other.left_context_count and self.right_context_count == other.right_context_count;
    }

    pub fn rootBase(self: *const Dictionary) usize {
        if (self.fst_root) |root| return root;
        return if (self.compact) integer(u32, self.darts, 0) & darts_layout.base_mask else @intCast(integer(i32, self.darts, 0));
    }
};

// Parsing helpers borrow the owned image. Order is header → sections/features →
// decoded entries → trie, preserving the original error/allocation precedence.
const Header = struct {
    kind: Dictionary.Kind,
    count: u32,
    right: u32,
    left: u32,

    fn parse(image: []const u8) !Header {
        if (integer(u32, image, 0) ^ 0xef718f77 != image.len) return error.InvalidHeader;
        if (integer(u32, image, 4) != 102) return error.UnsupportedVersion;
        const kind = std.enums.fromInt(Dictionary.Kind, integer(u32, image, 8)) orelse return error.UnsupportedKind;
        const count = integer(u32, image, 12);
        const right = integer(u32, image, 16);
        const left = integer(u32, image, 20);
        if (count == 0 or left == 0 or right == 0 or left > 65535 or right > 65535 or
            integer(u32, image, 36) != 0) return error.InvalidHeader;
        const charset_buffer = image[40..72];
        const charset_end = std.mem.indexOfScalar(u8, charset_buffer, 0) orelse return error.UnsupportedCharset;
        const charset = charset_buffer[0..charset_end];
        if (!std.ascii.eqlIgnoreCase(charset, "UTF-8") and !std.ascii.eqlIgnoreCase(charset, "UTF8"))
            return error.UnsupportedCharset;
        return .{ .kind = kind, .count = count, .right = right, .left = left };
    }
};

const Sections = struct {
    darts: []const u8,
    features: []const u8,
    token_offset: usize,

    fn parse(image: []const u8, count: u32) !Sections {
        const dsize = integer(u32, image, 24);
        const tsize = integer(u32, image, 28);
        const fsize = integer(u32, image, 32);
        if (dsize < 8 or dsize % 8 != 0 or tsize % 16 != 0 or tsize / 16 != count or fsize == 0)
            return error.InvalidSections;
        // Subtract before advancing so malicious lengths cannot overflow an offset.
        if (dsize > image.len - 72) return error.InvalidSections;
        const token_offset = 72 + @as(usize, dsize);
        if (tsize > image.len - token_offset) return error.InvalidSections;
        const feature_offset = token_offset + tsize;
        if (fsize != image.len - feature_offset) return error.InvalidSections;
        const darts = image[72..token_offset];
        const features = image[feature_offset..];
        if (features[features.len - 1] != 0 or !std.unicode.utf8ValidateSlice(features)) return error.InvalidFeature;
        return .{ .darts = darts, .features = features, .token_offset = token_offset };
    }
};

// Entry owns the decoded token fields; the serialized token table is redundant.
// Compact only after all validation. No model/worker can borrow these slices yet.
const TrieEncoding = union(enum) { darts: bool, fst: []const u8 };

fn compactImage(allocator: Allocator, image: []u8, entries: []Entry, sections: Sections, encoding: TrieEncoding) ![]u8 {
    const old_features = @intFromPtr(sections.features.ptr);
    const trie_bytes = switch (encoding) {
        .darts => |compact| darts_layout.compactInPlace(image[72..sections.token_offset], compact),
        .fst => |bytes| blk: {
            std.mem.copyForwards(u8, image[72..][0..bytes.len], bytes);
            break :blk bytes.len;
        },
    };
    const start = 72 + trie_bytes;
    std.mem.copyForwards(u8, image[start..][0..sections.features.len], sections.features);
    const retained = try allocator.realloc(image, start + sections.features.len);
    for (entries) |*entry| {
        const offset = @intFromPtr(entry.feature.ptr) - old_features;
        entry.feature = retained[start + offset ..][0..entry.feature.len];
    }
    return retained;
}

fn decodeEntries(allocator: Allocator, image: []const u8, header: Header, sections: Sections) ![]Entry {
    const count = header.count;
    const left = header.left;
    const right = header.right;
    const token_offset = sections.token_offset;
    const features = sections.features;
    const entries = try allocator.alloc(Entry, count);
    errdefer allocator.free(entries);
    for (entries, 0..) |*entry, i| {
        const token = token_offset + i * 16;
        const lc = integer(u16, image, token);
        const rc = integer(u16, image, token + 2);
        if (lc >= left or rc >= right) return error.InvalidContextId;
        if (integer(u32, image, token + 12) != 0) return error.UnsupportedCompoundField;
        const offset = integer(u32, image, token + 8);
        if (offset >= features.len or (offset > 0 and features[offset - 1] != 0)) return error.InvalidFeature;
        const end = std.mem.indexOfScalar(u8, features[offset..], 0).?;
        entry.* = .{
            .lc = lc,
            .rc = rc,
            .pos_id = integer(u16, image, token + 4),
            .word_cost = integer(i16, image, token + 6),
            .feature = features[offset..][0..end],
        };
    }
    return entries;
}

// The compiler may overwrite unpublished entries as scratch. Source tokens and
// features have already passed validation; restore records without reallocating.
fn restoreEntries(entries: []Entry, image: []const u8, sections: Sections) void {
    for (entries, 0..) |*entry, i| {
        const token = sections.token_offset + i * 16;
        const offset = integer(u32, image, token + 8);
        const length = std.mem.indexOfScalar(u8, sections.features[offset..], 0).?;
        entry.* = .{
            .lc = integer(u16, image, token),
            .rc = integer(u16, image, token + 2),
            .pos_id = integer(u16, image, token + 4),
            .word_cost = integer(i16, image, token + 6),
            .feature = sections.features[offset..][0..length],
        };
    }
}

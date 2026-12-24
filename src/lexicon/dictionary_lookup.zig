// SPDX-License-Identifier: BSD-3-Clause
// MeCab dictionary lookup and request-local compatibility materialization.
// Copyright(C) 2001-2011 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
const std = @import("std");
const fst = @import("fst.zig");
const fst_root_cache = @import("fst_root_cache.zig");
const darts_layout = @import("darts.zig");
const snapshot_records = @import("../internal/snapshot_records.zig");
const Allocator = std.mem.Allocator;
const Dictionary = @import("dictionary_image.zig").Dictionary;
const entry_storage = @import("entry.zig");
const Entry = entry_storage.Entry;
const EntryRange = entry_storage.Range;
const Span = entry_storage.Span;
pub const Candidate = struct { token_index: u32, span: Span, entry: Entry };
fn integer(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

/// Decoded constructors borrow stable dictionary Entries. For the new mapped
/// constructor, public prefix Entries borrow this Worker until its next operation.
pub const Prefix = struct { token_index: u32, span: Span, entries: []const Entry };
pub const RangePrefix = struct { token_index: u32, span: Span, entries: EntryRange };
pub const PrefixIterator = struct {
    dictionary: *const Dictionary,
    input: []const u8,
    start: usize,
    position: usize,
    base: usize,
    done: bool = false,
    output: u32 = 0,
    materialized: []const Prefix = &.{},
    materialized_index: usize = 0,

    pub fn next(self: *PrefixIterator) ?Prefix {
        if (self.dictionary.mapped_records.len != 0) {
            if (self.materialized_index == self.materialized.len) return null;
            const result = self.materialized[self.materialized_index];
            self.materialized_index += 1;
            return result;
        }
        const prefix = self.nextRange() orelse return null;
        return .{ .token_index = prefix.token_index, .span = prefix.span, .entries = prefix.entries.decodedSlice() };
    }
    /// Internal immutable record views; caller keeps dictionary and input alive.
    pub fn nextRange(self: *PrefixIterator) ?RangePrefix {
        if (self.dictionary.fst_root != null) return self.nextFst();
        return if (self.dictionary.compact) self.nextWith(true) else self.nextWith(false);
    }
    fn nextFst(self: *PrefixIterator) ?RangePrefix {
        if (self.done) return null;
        const bytes = self.dictionary.darts;
        while (self.position < self.input.len) {
            const width = std.unicode.utf8ByteSequenceLength(self.input[self.position]) catch unreachable;
            if (!self.advanceFst(width)) {
                self.done = true;
                return null;
            }
            self.position += width;
            if (fst.State.init(bytes, @intCast(self.base)).final) |final| {
                const range = self.output + final;
                const start = range >> 8;
                return .{
                    .token_index = start,
                    .span = .{ .start = self.start, .end = self.position },
                    .entries = self.dictionary.entryRange(start, range & 255),
                };
            }
        }
        self.done = true;
        return null;
    }
    fn advanceFst(self: *PrefixIterator, width: usize) bool {
        const character = self.input[self.position..][0..width];
        if (self.position == self.start and width == 3) {
            if (fst_root_cache.lookup(self.dictionary.fst_hangul, character[0..3].*)) |arc| {
                if (arc.target == fst_root_cache.missing) return false;
                self.base = arc.target;
                self.output += arc.output;
                return true;
            }
        }
        const bytes = self.dictionary.darts;
        for (character) |byte| {
            const arc = fst.State.init(bytes, @intCast(self.base)).transition(bytes, byte) orelse return false;
            self.base = arc.target;
            self.output += arc.output;
        }
        return true;
    }
    fn nextWith(self: *PrefixIterator, comptime compact: bool) ?RangePrefix {
        if (self.done) return null;
        while (self.position < self.input.len) {
            // The owning worker validated UTF-8 before this iterator was created.
            const width = std.unicode.utf8ByteSequenceLength(self.input[self.position]) catch unreachable;
            for (self.input[self.position..][0..width]) |byte| {
                const target = self.base + @as(usize, byte) + 1;
                if (compact) {
                    const unit = integer(u32, self.dictionary.darts, target * 4);
                    const base = unit & darts_layout.base_mask;
                    if (unit >> 30 != 0 or base == 0 or (unit >> 22) & 255 != byte) {
                        self.done = true;
                        return null;
                    }
                    self.base = base;
                } else {
                    if (integer(u32, self.dictionary.darts, target * 8 + 4) != self.base) {
                        self.done = true;
                        return null;
                    }
                    self.base = @intCast(integer(i32, self.dictionary.darts, target * 8));
                }
            }
            self.position += width;
            const value: ?u32 = if (compact) blk: {
                const terminal = integer(u32, self.dictionary.darts, self.base * 4);
                break :blk if (terminal >> 30 == 1) terminal & (darts_layout.terminal_tag - 1) else null;
            } else blk: {
                const terminal = integer(i32, self.dictionary.darts, self.base * 8);
                const check = integer(u32, self.dictionary.darts, self.base * 8 + 4);
                break :blk if (check == self.base and terminal < 0) @intCast(-@as(i64, terminal) - 1) else null;
            };
            if (value) |token_range| {
                const start = token_range >> 8;
                return .{
                    .token_index = start,
                    .span = .{ .start = self.start, .end = self.position },
                    .entries = self.dictionary.entryRange(start, token_range & 255),
                };
            }
        }
        self.done = true;
        return null;
    }
};

/// Request-local mutable state. Returned candidates borrow both this worker and its dictionary.
pub const Worker = struct {
    allocator: Allocator,
    candidates: std.ArrayList(Candidate) = .empty,
    prefix_values: std.ArrayList(Entry) = .empty,
    prefix_views: std.ArrayList(Prefix) = .empty,
    dictionary: ?*const Dictionary = null,
    input: []const u8 = "",
    has_result: bool = false,

    pub fn init(allocator: Allocator) Worker {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Worker) void {
        self.candidates.deinit(self.allocator);
        self.prefix_values.deinit(self.allocator);
        self.prefix_views.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn reset(self: *Worker) void {
        self.candidates.clearRetainingCapacity();
        self.prefix_values.clearRetainingCapacity();
        self.prefix_views.clearRetainingCapacity();
        self.dictionary = null;
        self.input = "";
        self.has_result = false;
    }
    pub fn begin(self: *Worker, dictionary: *const Dictionary, input: []const u8) !void {
        self.reset();
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        self.dictionary = dictionary;
        self.input = input;
    }

    /// Invalidates the previous lookup result. Legacy decoded views allocate
    /// nothing. Mapped views first materialize requested Entries in this Worker;
    /// next() then allocates nothing and preserves the public prefix order.
    pub fn prefixes(self: *Worker, offset: usize) !PrefixIterator {
        var iterator = try self.rangeIterator(offset);
        if (iterator.dictionary.mapped_records.len == 0) return iterator;
        self.prefix_values.clearRetainingCapacity();
        self.prefix_views.clearRetainingCapacity();
        errdefer {
            self.prefix_values.clearRetainingCapacity();
            self.prefix_views.clearRetainingCapacity();
        }
        var count: usize = 0;
        var probe = iterator;
        while (probe.nextRange()) |prefix| count = std.math.add(usize, count, prefix.entries.len) catch return error.OutOfMemory;
        try self.prefix_values.ensureTotalCapacity(self.allocator, count);
        probe = iterator;
        while (probe.nextRange()) |prefix| {
            const start = self.prefix_values.items.len;
            for (0..prefix.entries.len) |index| self.prefix_values.appendAssumeCapacity(prefix.entries.at(index).value());
            try self.prefix_views.append(self.allocator, .{ .token_index = prefix.token_index, .span = prefix.span, .entries = self.prefix_values.items[start..] });
        }
        iterator.materialized = self.prefix_views.items;
        return iterator;
    }
    fn rangeIterator(self: *Worker, offset: usize) !PrefixIterator {
        self.candidates.clearRetainingCapacity();
        self.has_result = false;
        const dictionary = self.dictionary orelse return error.NotStarted;
        if (offset > self.input.len or (offset < self.input.len and self.input[offset] & 0xc0 == 0x80))
            return error.InvalidOffset;
        return .{ .dictionary = dictionary, .input = self.input, .start = offset, .position = offset, .base = dictionary.rootBase(), .output = dictionary.fst_output };
    }
    /// Internal trusted-input entry point. The caller has validated this immutable
    /// UTF-8 slice. This worker owns invalidation and offset validation; callers
    /// must not assign dictionary/input fields to establish lookup state.
    pub fn prefixesValidated(self: *Worker, dictionary: *const Dictionary, input: []const u8, offset: usize) !PrefixIterator {
        self.reset();
        self.dictionary = dictionary;
        self.input = input;
        return self.prefixes(offset);
    }
    pub fn rangesValidated(self: *Worker, dictionary: *const Dictionary, input: []const u8, offset: usize) !PrefixIterator {
        self.reset();
        self.dictionary = dictionary;
        self.input = input;
        return self.rangeIterator(offset);
    }
    pub fn lookup(self: *Worker, offset: usize) ![]const Candidate {
        var iterator = try self.prefixes(offset);
        errdefer self.candidates.clearRetainingCapacity();
        while (iterator.next()) |prefix| {
            for (prefix.entries, 0..) |entry, i| {
                try self.candidates.append(self.allocator, .{ .token_index = prefix.token_index + @as(u32, @intCast(i)), .span = prefix.span, .entry = entry });
            }
        }
        self.has_result = true;
        return self.candidates.items;
    }

    pub fn snapshot(self: *const Worker, allocator: Allocator) !OwnedResult {
        if (!self.has_result) return error.NoResult;
        const input = try allocator.dupe(u8, self.input);
        errdefer allocator.free(input);
        const matches = try snapshot_records.clone(Candidate, allocator, self.candidates.items);
        return .{ .allocator = allocator, .input = input, .matches = matches };
    }
};

pub const OwnedResult = struct {
    allocator: Allocator,
    input: []const u8,
    matches: []const Candidate,

    pub fn deinit(self: *OwnedResult) void {
        snapshot_records.free(Candidate, self.allocator, self.matches);
        self.allocator.free(self.input);
        self.* = undefined;
    }
};

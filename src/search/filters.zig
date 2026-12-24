// SPDX-License-Identifier: BSD-3-Clause
// Search policy over an immutable structured graph; no reanalysis or resegmentation.
const std = @import("std");
const structured = @import("structured.zig");
const Allocator = std.mem.Allocator;
pub const PosMatch = enum { exact, any_component };
pub const Punctuation = enum { keep, discard, discard_and_symbols };
pub const Reading = enum { keep, dictionary };
pub const Options = struct {
    /// null disables keep filtering; an empty list keeps no terms. Stop wins.
    pos_keep: ?[]const []const u8 = null,
    pos_stop: []const []const u8 = &.{},
    pos_match: PosMatch = .exact,
    punctuation: Punctuation = .keep,
    reading: Reading = .keep,

    fn accepts(self: Options, pos: []const u8) bool {
        if (matches(self.pos_stop, pos, self.pos_match)) return false;
        if (self.pos_keep) |tags| if (!matches(tags, pos, self.pos_match)) return false;
        return !punctuation(pos, self.punctuation);
    }

    /// Options are borrowed only during apply. Unknown tags are literal values.
    pub fn validate(self: Options) !void {
        if (self.pos_keep) |tags| try validateTags(tags);
        try validateTags(self.pos_stop);
    }
};
fn validateTags(tags: []const []const u8) !void {
    for (tags) |tag| {
        if (tag.len == 0 or !std.unicode.utf8ValidateSlice(tag)) return error.InvalidPosTag;
        for (tag) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidPosTag;
        var parts = std.mem.splitScalar(u8, tag, '+');
        while (parts.next()) |part| if (part.len == 0) return error.InvalidPosTag;
    }
}
fn contains(tags: []const []const u8, pos: []const u8) bool {
    for (tags) |tag| if (std.mem.eql(u8, tag, pos)) return true;
    return false;
}
fn matches(tags: []const []const u8, pos: []const u8, mode: PosMatch) bool {
    if (contains(tags, pos)) return true;
    if (mode == .any_component) {
        var parts = std.mem.splitScalar(u8, pos, '+');
        while (parts.next()) |part| if (contains(tags, part)) return true;
    }
    return false;
}
fn punctuation(pos: []const u8, mode: Punctuation) bool {
    if (mode == .keep) return false;
    const tags = &.{ "SF", "SP", "SS", "SSO", "SSC", "SE", "SO" };
    var parts = std.mem.splitScalar(u8, pos, '+');
    while (parts.next()) |part| {
        if (!contains(tags, part) and !(mode == .discard_and_symbols and std.mem.eql(u8, part, "SY"))) return false;
    }
    return true;
}

pub const Result = struct {
    /// Original input/tokens/metadata, with only terms replaced by the filtered view.
    analysis: structured.Result,
    /// Unemitted positions after the last emitted START, excluding that position.
    /// For an entirely empty stream this is analysis.position_count.
    end_position_increment: usize,
    final_offset: usize,
};
/// An owning, request-local term buffer. Do not copy or concurrently share it.
pub const Worker = struct {
    allocator: Allocator,
    terms: std.ArrayList(structured.Term) = .empty,
    view: ?Result = null,

    pub fn init(a: Allocator) Worker {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *Worker) void {
        self.terms.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn reset(self: *Worker) void {
        self.view = null;
        self.terms.clearRetainingCapacity();
    }
    /// source must be a live immutable StructuredResult (or another worker's
    /// filtered analysis). This worker's own borrowed output is rejected.
    pub fn apply(self: *Worker, source: structured.Result, options: Options) !Result {
        const alias = if (self.terms.capacity == 0 or source.terms.len == 0) false else blk: {
            const begin = @intFromPtr(self.terms.items.ptr);
            const candidate = @intFromPtr(source.terms.ptr);
            break :blk candidate >= begin and candidate - begin < self.terms.capacity * @sizeOf(structured.Term);
        };
        self.reset();
        errdefer self.reset();
        if (alias) return error.AliasedInput;
        try options.validate();
        var previous: ?usize = null;
        for (source.terms) |original| {
            if (!options.accepts(original.pos)) continue;
            var term = original;
            if (options.reading == .dictionary and term.part_index == null) {
                const reading = source.tokens[term.token_index].feature.reading;
                if (reading.len != 0 and !std.mem.eql(u8, reading, "*")) term.text = reading;
            }
            term.position_increment = if (previous) |p| term.position - p else term.position + 1;
            try self.terms.append(self.allocator, term);
            previous = term.position;
        }
        var analysis = source;
        analysis.terms = self.terms.items;
        self.view = .{
            .analysis = analysis,
            .end_position_increment = source.position_count - (if (previous) |p| p + 1 else @as(usize, 0)),
            .final_offset = source.input.len,
        };
        return self.view.?;
    }
    pub fn result(self: *const Worker) !Result {
        return self.view orelse error.NoResult;
    }
    pub fn snapshot(self: *const Worker, a: Allocator) !OwnedResult {
        const view = try self.result();
        const storage = try view.analysis.snapshot(a);
        return .{ .storage = storage, .value = .{
            .analysis = storage.value,
            .end_position_increment = view.end_position_increment,
            .final_offset = view.final_offset,
        } };
    }
};
pub const OwnedResult = struct {
    storage: structured.OwnedResult,
    value: Result,
    pub fn deinit(self: *OwnedResult) void {
        self.storage.deinit();
        self.* = undefined;
    }
};

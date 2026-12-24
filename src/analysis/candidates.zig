// SPDX-License-Identifier: BSD-3-Clause
// MeCab-ko tokenizer candidate generation (no Viterbi).
// Copyright(C) 2001-2011 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
const std = @import("std");
const snapshot_records = @import("../internal/snapshot_records.zig");
const dictionary_mod = @import("../lexicon/dictionary.zig");
const Characters = @import("../lexicon/characters.zig").Characters;
const Info = @import("../lexicon/characters.zig").Info;
const Costs = @import("../lexicon/costs.zig").Costs;
const UserPrefixFilter = @import("user_prefix_filter.zig").UserPrefixFilter;
const Allocator = std.mem.Allocator;
pub const max_candidate_bytes = 65535;
const max_prefixes_per_dictionary = 512;
const known_status: u8 = 0;
const unknown_status: u8 = 1;

const LookupWindow = struct {
    offset: usize,
    start: usize,
    budget_end: usize,
    dictionary_end: usize,
    first_info: Info,
    first_width: usize,
};

pub const Candidate = struct {
    span: dictionary_mod.Span,
    rlength: usize,
    char_type: u8,
    status: u8,
    entry: dictionary_mod.Entry,
};

/// Internal lattice input: features stay in the immutable dictionary, not copied
/// through lookup/candidate/lattice records. The 16-bit length is the existing
/// per-candidate byte limit, not a new whole-input limit.
pub const LatticeCandidate = struct {
    span: dictionary_mod.Span,
    entry: *const dictionary_mod.Entry,
    rlength: u16,
    char_type: u8,
    status: u8,

    fn value(self: LatticeCandidate) Candidate {
        return .{ .span = self.span, .rlength = self.rlength, .char_type = self.char_type, .status = self.status, .entry = self.entry.* };
    }
};

/// Internal lattice batch: one span owns no Entries. The immutable dictionary
/// owns the borrowed homograph range; consume groups and Entries backwards.
pub const LatticeGroup = struct {
    span: dictionary_mod.Span,
    entries: []const dictionary_mod.Entry,
    rlength: u16,
    char_type: u8,
    status: u8,
};

pub const EntryGroup = struct {
    span: dictionary_mod.Span,
    entries: dictionary_mod.EntryRange,
    rlength: u16,
    char_type: u8,
    status: u8,
};
const Representation = enum { records, groups, references };
fn Group(comptime representation: Representation) type {
    return if (representation == .references) EntryGroup else LatticeGroup;
}
fn Item(comptime representation: Representation) type {
    return switch (representation) {
        .records => LatticeCandidate,
        .groups => LatticeGroup,
        .references => EntryGroup,
    };
}

/// Owns only dictionary pointer order. All referenced snapshots are immutable borrows.
pub const Model = struct {
    allocator: Allocator,
    dictionaries: []const *const dictionary_mod.Dictionary,
    characters: *const Characters,
    costs: *const Costs,
    space: Info,
    incomplete_scalar: Info,
    unknown: [18][]const dictionary_mod.Entry,
    max_grouping_size: usize,
    has_mapped_entries: bool = false,
    unknown_ranges: [18]dictionary_mod.EntryRange = @splat(dictionary_mod.EntryRange.empty),
    user_filter: UserPrefixFilter = .{},

    /// Immutable resources borrowed for the model's entire lifetime.
    /// The users slice itself is copied; the pointed-to dictionaries are borrowed.
    pub const Assets = struct {
        system: *const dictionary_mod.Dictionary,
        users: []const *const dictionary_mod.Dictionary = &.{},
        unknown: *const dictionary_mod.Dictionary,
        characters: *const Characters,
        costs: *const Costs,
    };
    pub const Options = struct {
        /// Additional characters after the first in an unknown-word group.
        /// Zero selects the native default of 24 (up to 25 characters total).
        max_grouping_size: usize = 0,
    };

    /// Compatibility entry point. Prefer initWithAssets for named asset roles.
    pub fn init(a: Allocator, system: *const dictionary_mod.Dictionary, users: []const *const dictionary_mod.Dictionary, unknown: *const dictionary_mod.Dictionary, chars: *const Characters, costs: *const Costs, max_grouping_size: usize) !Model {
        return initWithAssets(a, .{ .system = system, .users = users, .unknown = unknown, .characters = chars, .costs = costs }, .{ .max_grouping_size = max_grouping_size });
    }

    pub fn initWithAssets(a: Allocator, assets: Assets, options: Options) !Model {
        const system = assets.system;
        const users = assets.users;
        const unknown = assets.unknown;
        const chars = assets.characters;
        const costs = assets.costs;
        const max_grouping_size = options.max_grouping_size;
        if (system.kind != .system or unknown.kind != .unknown) return error.WrongDictionaryKind;
        if (system.right_context_count != costs.right_count or system.left_context_count != costs.left_count or !system.compatible(unknown)) return error.IncompatibleAssets;
        for (users) |user| {
            if (user.kind != .user) return error.WrongDictionaryKind;
            if (!system.compatible(user)) return error.IncompatibleAssets;
        }
        const dictionaries = try a.alloc(*const dictionary_mod.Dictionary, users.len + 1);
        errdefer a.free(dictionaries);
        dictionaries[0] = system;
        @memcpy(dictionaries[1..], users);
        var categories: [18][]const dictionary_mod.Entry = @splat(&.{});
        var ranges: [18]dictionary_mod.EntryRange = @splat(dictionary_mod.EntryRange.empty);
        var has_mapped = system.mapped_records.len != 0 or unknown.mapped_records.len != 0;
        for (users) |user| has_mapped = has_mapped or user.mapped_records.len != 0;
        var lookup = dictionary_mod.Worker.init(a);
        defer lookup.deinit();
        for (chars.names[0..chars.count], 0..) |name, i| {
            var matches = try lookup.rangesValidated(unknown, name, 0);
            var start: ?usize = null;
            var count: usize = 0;
            while (matches.nextRange()) |match| if (match.span.end == name.len) {
                if (start == null) start = match.token_index;
                count += match.entries.len;
            };
            ranges[i] = unknown.entryRange(start orelse return error.MissingUnknownCategory, count);
            if (unknown.mapped_records.len == 0) categories[i] = ranges[i].decodedSlice();
        }
        const space = try chars.get(0x20);
        const incomplete_scalar = try chars.get(0);
        var user_filter = try UserPrefixFilter.init(a, users);
        errdefer user_filter.deinit(a);
        return .{
            .allocator = a,
            .dictionaries = dictionaries,
            .characters = chars,
            .costs = costs,
            .space = space,
            .incomplete_scalar = incomplete_scalar,
            .unknown = categories,
            .unknown_ranges = ranges,
            .has_mapped_entries = has_mapped,
            .user_filter = user_filter,
            .max_grouping_size = if (max_grouping_size == 0) 24 else max_grouping_size,
        };
    }
    pub fn deinit(self: *Model) void {
        self.user_filter.deinit(self.allocator);
        self.allocator.free(self.dictionaries);
        self.* = undefined;
    }
};

pub const Worker = struct {
    allocator: Allocator,
    raw: dictionary_mod.Worker,
    candidates: std.ArrayList(Candidate) = .empty,
    lattice_candidates: std.ArrayList(LatticeCandidate) = .empty,
    lattice_groups: std.ArrayList(LatticeGroup) = .empty,
    entry_groups: std.ArrayList(EntryGroup) = .empty,
    materialized_entries: std.ArrayList(dictionary_mod.Entry) = .empty,
    model: ?*const Model = null,
    input: []const u8 = "",
    has_result: bool = false,

    pub fn init(a: Allocator) Worker {
        return .{ .allocator = a, .raw = dictionary_mod.Worker.init(a) };
    }
    pub fn deinit(self: *Worker) void {
        self.raw.deinit();
        self.candidates.deinit(self.allocator);
        self.lattice_candidates.deinit(self.allocator);
        self.lattice_groups.deinit(self.allocator);
        self.entry_groups.deinit(self.allocator);
        self.materialized_entries.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn reset(self: *Worker) void {
        self.raw.reset();
        self.candidates.clearRetainingCapacity();
        self.lattice_candidates.clearRetainingCapacity();
        self.lattice_groups.clearRetainingCapacity();
        self.entry_groups.clearRetainingCapacity();
        self.materialized_entries.clearRetainingCapacity();
        self.model = null;
        self.input = "";
        self.has_result = false;
    }
    pub fn begin(self: *Worker, model: *const Model, input: []const u8) !void {
        self.reset();
        if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
        if (std.mem.indexOf(u8, input, "\xef\xbf\xbf") != null) return error.UnsupportedScalar;
        self.model = model;
        self.input = input;
    }
    fn appendGroup(self: *Worker, comptime representation: Representation, group: Group(representation)) !void {
        if (group.entries.len == 0) return;
        if (representation == .references) {
            return self.entry_groups.append(self.allocator, group);
        } else if (representation == .groups) {
            return self.lattice_groups.append(self.allocator, group);
        } else {
            for (group.entries) |*entry| try self.lattice_candidates.append(self.allocator, .{
                .span = group.span,
                .rlength = group.rlength,
                .char_type = group.char_type,
                .status = group.status,
                .entry = entry,
            });
        }
    }
    fn addUnknown(self: *Worker, comptime representation: Representation, span: dictionary_mod.Span, offset: usize, info: Info) !void {
        try self.appendGroup(representation, .{
            .span = span,
            .rlength = @intCast(span.end - offset),
            .char_type = info.default_type,
            .status = unknown_status,
            .entries = if (representation == .references) (if (self.model.?.has_mapped_entries) self.model.?.unknown_ranges[info.default_type] else dictionary_mod.EntryRange.decoded(self.model.?.unknown[info.default_type])) else self.model.?.unknown[info.default_type],
        });
    }
    /// Rolling overlap for GROUP/space; LENGTH below compares against the first category.
    fn seek(self: *const Worker, start: usize, end: usize, initial: Info) struct { end: usize, count: usize, complete_scalar: bool } {
        var p = start;
        var info = initial;
        var count: usize = 0;
        while (p < end) {
            const c = self.model.?.characters.trusted(self.input, p);
            if (c.width > end - p) {
                // The native bounded UTF-8 decoder classifies each incomplete byte
                // as U+0000. Preserve its valid GROUP stop before this scalar. If
                // it would consume the partial bytes, suppress that GROUP only.
                if (info.overlaps(self.model.?.incomplete_scalar)) return .{ .end = end, .count = count + end - p, .complete_scalar = false };
                break;
            }
            if (!info.overlaps(c.info)) break;
            info = c.info;
            p += c.width;
            count += 1;
        }
        return .{ .end = p, .count = count, .complete_scalar = true };
    }
    /// Public candidate results keep upstream prepend order.
    pub fn lookup(self: *Worker, offset: usize) ![]const Candidate {
        const result = try self.lookupEmissionOrder(offset);
        std.mem.reverse(Candidate, self.candidates.items);
        return result;
    }
    /// Lattice consumers traverse this slice backwards to obtain upstream order
    /// without physically reversing the candidate records. A snapshot after this
    /// entry point preserves emission order as well. Borrow lifetime is unchanged.
    pub fn lookupEmissionOrder(self: *Worker, offset: usize) ![]const Candidate {
        const compact = try self.lookupLattice(offset);
        errdefer self.candidates.clearRetainingCapacity();
        try self.candidates.ensureTotalCapacity(self.allocator, compact.len);
        for (compact) |candidate| self.candidates.appendAssumeCapacity(candidate.value());
        self.has_result = true;
        return self.candidates.items;
    }
    /// Analyzer-only representation in emission order. This invalidates public
    /// lookup/snapshot results; consume backwards before the next worker operation.
    pub fn lookupLattice(self: *Worker, offset: usize) ![]const LatticeCandidate {
        if (self.model) |model| if (model.has_mapped_entries) return self.materializeCompact(.records, offset);
        return self.lookupCompact(.records, offset);
    }
    /// Analyzer-only groups in emission order. Entries borrow immutable model
    /// dictionaries; the group slice is invalidated by the next worker operation.
    /// Invalidates public results just like lookupLattice, without per-Entry copies.
    pub fn lookupLatticeGroups(self: *Worker, offset: usize) ![]const LatticeGroup {
        if (self.model) |model| if (model.has_mapped_entries) return self.materializeCompact(.groups, offset);
        return self.lookupCompact(.groups, offset);
    }
    /// Immutable references for analysis. Decoded and mapped groups both borrow
    /// dictionaries, never public-lookup compatibility scratch.
    pub fn lookupEntryGroups(self: *Worker, offset: usize) ![]const EntryGroup {
        return self.lookupCompact(.references, offset);
    }
    fn materializeCompact(self: *Worker, comptime representation: Representation, offset: usize) ![]const Item(representation) {
        const groups = try self.lookupEntryGroups(offset);
        errdefer {
            self.materialized_entries.clearRetainingCapacity();
            self.lattice_groups.clearRetainingCapacity();
            self.lattice_candidates.clearRetainingCapacity();
        }
        var count: usize = 0;
        for (groups) |group| count = std.math.add(usize, count, group.entries.len) catch return error.OutOfMemory;
        try self.materialized_entries.ensureTotalCapacity(self.allocator, count);
        for (groups) |group| {
            const start = self.materialized_entries.items.len;
            for (0..group.entries.len) |index| self.materialized_entries.appendAssumeCapacity(group.entries.at(index).value());
            try self.appendGroup(representation, .{
                .span = group.span,
                .rlength = group.rlength,
                .char_type = group.char_type,
                .status = group.status,
                .entries = self.materialized_entries.items[start..],
            });
        }
        return if (representation == .groups) self.lattice_groups.items else self.lattice_candidates.items;
    }
    fn lookupCompact(self: *Worker, comptime representation: Representation, offset: usize) ![]const Item(representation) {
        self.candidates.clearRetainingCapacity();
        self.lattice_candidates.clearRetainingCapacity();
        self.lattice_groups.clearRetainingCapacity();
        self.entry_groups.clearRetainingCapacity();
        self.materialized_entries.clearRetainingCapacity();
        self.has_result = false;
        const output = switch (representation) {
            .groups => &self.lattice_groups,
            .records => &self.lattice_candidates,
            .references => &self.entry_groups,
        };
        errdefer output.clearRetainingCapacity();
        const model = self.model orelse return error.NotStarted;
        const window = (try self.lookupWindow(model, offset)) orelse return output.items;
        try self.appendDictionaryCandidates(representation, model, window);
        if (output.items.len == 0 or window.first_info.invoke)
            try self.appendUnknownCandidates(representation, model, window);
        return output.items;
    }
    fn lookupWindow(self: *const Worker, model: *const Model, offset: usize) !?LookupWindow {
        if (offset > self.input.len or (offset < self.input.len and self.input[offset] & 0xc0 == 0x80)) return error.InvalidOffset;
        // The byte limit bounds emitted candidates, not the whole input. A distant
        // partial scalar must not reject short matches at this position. End the
        // lookup view before that scalar; the full input stays intact in the worker.
        const budget_end = offset + @min(self.input.len - offset, max_candidate_bytes);
        var dictionary_end = budget_end;
        while (dictionary_end < self.input.len and self.input[dictionary_end] & 0xc0 == 0x80) dictionary_end -= 1;
        const start = self.seek(offset, self.input.len, model.space).end;
        // Original direct lookup may manufacture an out-of-input node here. No token at EOF.
        if (start == self.input.len) {
            return null;
        }
        const first = model.characters.trusted(self.input, start);
        if (start > budget_end or first.width > budget_end - start) return error.CandidateLengthExceeded;
        return .{
            .offset = offset,
            .start = start,
            .budget_end = budget_end,
            .dictionary_end = dictionary_end,
            .first_info = first.info,
            .first_width = first.width,
        };
    }

    fn appendDictionaryCandidates(self: *Worker, comptime representation: Representation, model: *const Model, window: LookupWindow) !void {
        const input_view = self.input[0..window.dictionary_end];
        try self.appendSingleDictionary(representation, model.dictionaries[0], input_view, window);
        if (model.dictionaries.len == 1) return;
        if (!model.user_filter.mayMatchAt(input_view, window.start, window.first_width)) return;
        for (model.dictionaries[1..]) |user_dictionary| {
            try self.appendSingleDictionary(representation, user_dictionary, input_view, window);
        }
    }

    fn appendSingleDictionary(self: *Worker, comptime representation: Representation, dictionary: *const dictionary_mod.Dictionary, input_view: []const u8, window: LookupWindow) !void {
        // begin already validated the immutable input; the dictionary worker
        // owns its own lookup-state transition and offset boundary.
        var iterator = if (representation == .references)
            try self.raw.rangesValidated(dictionary, input_view, window.start)
        else
            try self.raw.prefixesValidated(dictionary, input_view, window.start);
        var prefixes: usize = 0;
        while (if (representation == .references) iterator.nextRange() else iterator.next()) |prefix| {
            prefixes += 1;
            if (prefixes > max_prefixes_per_dictionary) return error.PrefixLimitExceeded;
            try self.appendGroup(representation, .{
                .span = prefix.span,
                .rlength = @intCast(prefix.span.end - window.offset),
                .char_type = window.first_info.default_type,
                .status = known_status,
                .entries = prefix.entries,
            });
        }
    }

    fn appendUnknownCandidates(self: *Worker, comptime representation: Representation, model: *const Model, window: LookupWindow) !void {
        const offset = window.offset;
        const start = window.start;
        const budget_end = window.budget_end;
        var next = start + window.first_width;
        var group_end: ?usize = null;
        if (window.first_info.group) {
            // Decode against the full valid input. A GROUP that crosses the
            // byte budget cannot be emitted, but LENGTH/fallback stay valid.
            const group = self.seek(next, budget_end, window.first_info);
            if (group.complete_scalar and group.count <= model.max_grouping_size) try self.addUnknown(representation, .{ .start = start, .end = group.end }, offset, window.first_info);
            group_end = group.end;
        }
        var i: usize = 1;
        while (i <= window.first_info.length) : (i += 1) {
            if (next > budget_end) break;
            // Deliberately keep next unchanged: this is upstream's duplicate-group behavior.
            if (group_end == next) continue;
            try self.addUnknown(representation, .{ .start = start, .end = next }, offset, window.first_info);
            if (next == budget_end) break;
            const c = model.characters.trusted(self.input, next);
            if (!window.first_info.overlaps(c.info)) break;
            next += c.width;
        }
        const empty = switch (representation) {
            .groups => self.lattice_groups.items.len == 0,
            .records => self.lattice_candidates.items.len == 0,
            .references => self.entry_groups.items.len == 0,
        };
        if (empty) try self.addUnknown(representation, .{ .start = start, .end = next }, offset, window.first_info);
    }

    pub fn snapshot(self: *const Worker, a: Allocator) !OwnedResult {
        if (!self.has_result) return error.NoResult;
        const input = try a.dupe(u8, self.input);
        errdefer a.free(input);
        const matches = try snapshot_records.clone(Candidate, a, self.candidates.items);
        return .{ .allocator = a, .input = input, .matches = matches };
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

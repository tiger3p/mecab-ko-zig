// SPDX-License-Identifier: BSD-3-Clause
// Extracts immutable POS/jongseong context and pos_id profiles from a validated system dictionary.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Dictionary = @import("dictionary.zig").Dictionary;
const Entry = @import("entry.zig").Entry;

pub const Jongseong = enum(u2) {
    false_coda = 0,
    true_coda = 1,
    any = 2,

    pub fn symbol(self: Jongseong) []const u8 {
        return switch (self) {
            .false_coda => "F",
            .true_coda => "T",
            .any => "*",
        };
    }

    pub fn parse(text: []const u8) ?Jongseong {
        if (std.mem.eql(u8, text, "F")) return .false_coda;
        if (std.mem.eql(u8, text, "T")) return .true_coda;
        if (std.mem.eql(u8, text, "*")) return .any;
        return null;
    }
};

pub const ContextSpec = struct {
    lc: u16,
    rc: u16,
    pos_id: u16,
    modal_cost: i16,
};

pub const FeatureQuery = struct {
    pos: []const u8,
    semantic: []const u8 = "*",
    jongseong: Jongseong,
    kind_text: []const u8 = "*",
    start_pos: []const u8 = "*",
    end_pos: []const u8 = "*",
};

const Key = struct {
    pos: []const u8,
    semantic: []const u8,
    jongseong: Jongseong,
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, k: Key) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.pos);
        h.update(&.{0});
        h.update(k.semantic);
        h.update(&.{@backingInt(k.jongseong)});
        return h.final();
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.jongseong == b.jongseong and
            std.mem.eql(u8, a.pos, b.pos) and
            std.mem.eql(u8, a.semantic, b.semantic);
    }
};

const StringKeyContext = std.hash_map.StringContext;
const CandidateId = struct { lc: u16, rc: u16, pos_id: u16 };
const TallyStat = struct {
    count: u32,
    first_seq: u32,
    modal_cost: i16,
    modal_cost_count: u32,
};

fn prefersStat(candidate: TallyStat, incumbent: TallyStat) bool {
    if (candidate.count != incumbent.count) return candidate.count > incumbent.count;
    return candidate.first_seq < incumbent.first_seq;
}

fn GroupTally(comptime GroupKey: type, comptime GroupCtx: type) type {
    const Pair = struct { group: GroupKey, id: CandidateId };
    const PairCtx = struct {
        pub fn hash(_: @This(), p: Pair) u64 {
            var h = std.hash.Wyhash.init(GroupCtx.hash(.{}, p.group));
            h.update(std.mem.asBytes(&p.id.lc));
            h.update(std.mem.asBytes(&p.id.rc));
            h.update(std.mem.asBytes(&p.id.pos_id));
            return h.final();
        }
        pub fn eql(_: @This(), a: Pair, b: Pair) bool {
            return a.id.lc == b.id.lc and a.id.rc == b.id.rc and a.id.pos_id == b.id.pos_id and
                GroupCtx.eql(.{}, a.group, b.group);
        }
    };
    const CostPair = struct { pair: Pair, cost: i16 };
    const CostCtx = struct {
        pub fn hash(_: @This(), c: CostPair) u64 {
            var h = std.hash.Wyhash.init(PairCtx.hash(.{}, c.pair));
            h.update(std.mem.asBytes(&c.cost));
            return h.final();
        }
        pub fn eql(_: @This(), a: CostPair, b: CostPair) bool {
            return a.cost == b.cost and PairCtx.eql(.{}, a.pair, b.pair);
        }
    };
    const Winner = struct { spec: ContextSpec, stat: TallyStat };

    return struct {
        counts: std.HashMapUnmanaged(Pair, TallyStat, PairCtx, 80) = .empty,
        costs: std.HashMapUnmanaged(CostPair, u32, CostCtx, 80) = .empty,
        seq: u32 = 0,

        fn bump(self: *@This(), a: Allocator, group: GroupKey, id: CandidateId, cost: i16) !void {
            const pair = Pair{ .group = group, .id = id };
            const cgop = try self.costs.getOrPut(a, .{ .pair = pair, .cost = cost });
            const cost_freq: u32 = if (!cgop.found_existing) 1 else cgop.value_ptr.* + 1;
            cgop.value_ptr.* = cost_freq;

            const gop = try self.counts.getOrPut(a, pair);
            if (!gop.found_existing) {
                self.seq +%= 1;
                gop.value_ptr.* = .{ .count = 1, .first_seq = self.seq, .modal_cost = cost, .modal_cost_count = 1 };
            } else {
                gop.value_ptr.count += 1;
                if (cost_freq > gop.value_ptr.modal_cost_count) {
                    gop.value_ptr.modal_cost = cost;
                    gop.value_ptr.modal_cost_count = cost_freq;
                }
            }
        }

        fn exportWinners(
            self: *const @This(),
            perm_a: Allocator,
            scratch_a: Allocator,
            dst: *std.HashMapUnmanaged(GroupKey, ContextSpec, GroupCtx, 80),
            overwrite: bool,
        ) !void {
            var winners: std.HashMapUnmanaged(GroupKey, Winner, GroupCtx, 80) = .empty;
            var it = self.counts.iterator();
            while (it.next()) |item| {
                const spec = ContextSpec{
                    .lc = item.key_ptr.id.lc,
                    .rc = item.key_ptr.id.rc,
                    .pos_id = item.key_ptr.id.pos_id,
                    .modal_cost = item.value_ptr.modal_cost,
                };
                const gop = try winners.getOrPut(scratch_a, item.key_ptr.group);
                if (!gop.found_existing or prefersStat(item.value_ptr.*, gop.value_ptr.stat)) {
                    gop.value_ptr.* = .{ .spec = spec, .stat = item.value_ptr.* };
                }
            }
            var wit = winners.iterator();
            while (wit.next()) |item| {
                if (overwrite or !dst.contains(item.key_ptr.*)) {
                    try dst.put(perm_a, item.key_ptr.*, item.value_ptr.spec);
                }
            }
        }
    };
}

const Tally = struct {
    by_key: GroupTally(Key, KeyContext) = .{},
    by_pos: GroupTally([]const u8, StringKeyContext) = .{},

    fn record(self: *Tally, a: Allocator, pos: []const u8, sem: []const u8, jong: Jongseong, entry: Entry) !void {
        const id = CandidateId{ .lc = entry.lc, .rc = entry.rc, .pos_id = entry.pos_id };
        try self.by_key.bump(a, .{ .pos = pos, .semantic = sem, .jongseong = jong }, id, entry.word_cost);
        if (!std.mem.eql(u8, sem, "*")) {
            try self.by_key.bump(a, .{ .pos = pos, .semantic = "*", .jongseong = jong }, id, entry.word_cost);
        }
        try self.by_pos.bump(a, pos, id, entry.word_cost);
    }
};

const SpecialTally = GroupTally([]const u8, StringKeyContext);
const MergeMode = enum { primary, fallback };

/// Immutable context-ID and MeCab pos-id lookup table derived from a loaded system Dictionary.
pub const SystemProfile = struct {
    arena: std.heap.ArenaAllocator,
    by_key: std.HashMapUnmanaged(Key, ContextSpec, KeyContext, 80) = .empty,
    by_pos: std.StringHashMapUnmanaged(ContextSpec) = .empty,
    inflect_pos_ids: std.StringHashMapUnmanaged(u16) = .empty,
    compound_pos_id: ?u16 = null,
    preanalysis_pos_id: ?u16 = null,
    inflect_default_pos_id: ?u16 = null,
    left_context_count: u32,
    right_context_count: u32,
    fallback_pos_id: u16 = std.math.maxInt(u16),
    large_lexicon: bool,

    pub fn init(allocator: Allocator, system: *const Dictionary) !SystemProfile {
        if (system.kind != .system) return error.WrongDictionaryKind;
        const count = system.entryCount();
        var profile = SystemProfile{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .left_context_count = system.left_context_count,
            .right_context_count = system.right_context_count,
            .large_lexicon = count >= 1000,
        };
        errdefer profile.deinit();
        const perm_a = profile.arena.allocator();

        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();
        const scratch_a = scratch_arena.allocator();

        var plain_tally = Tally{};
        var derived_tally = Tally{};
        var special_tally = SpecialTally{};
        var interned: std.StringHashMapUnmanaged([]const u8) = .empty;

        const range = system.entryRange(0, count);
        for (0..count) |index| {
            const entry = range.at(index).value();
            const head = (try parseFeatureSummary(scratch_a, entry.feature)) orelse continue;
            const pos_str = try internString(perm_a, scratch_a, &interned, head.pos);
            const sem_str = try internString(perm_a, scratch_a, &interned, head.semantic);

            if (std.mem.eql(u8, head.kind_text, "*")) {
                try plain_tally.record(scratch_a, pos_str, sem_str, head.jongseong, entry);
                continue;
            }
            try derived_tally.record(scratch_a, pos_str, sem_str, head.jongseong, entry);
            const only_id = CandidateId{ .lc = 0, .rc = 0, .pos_id = entry.pos_id };
            if (std.mem.eql(u8, head.kind_text, "Compound")) {
                try special_tally.bump(scratch_a, "@Compound", only_id, 0);
            } else if (std.mem.eql(u8, head.kind_text, "Preanalysis")) {
                try special_tally.bump(scratch_a, "@Preanalysis", only_id, 0);
            } else if (std.mem.eql(u8, head.kind_text, "Inflect")) {
                const sp = try internString(perm_a, scratch_a, &interned, head.start_pos);
                try special_tally.bump(scratch_a, sp, only_id, 0);
            }
        }

        try profile.mergeTally(scratch_a, &plain_tally, .primary);
        try profile.mergeTally(scratch_a, &derived_tally, .fallback);
        try profile.finalizeSpecialPosIds(scratch_a, &special_tally);
        return profile;
    }

    fn mergeTally(self: *SystemProfile, scratch_a: Allocator, tally: *const Tally, mode: MergeMode) !void {
        const perm_a = self.arena.allocator();
        const overwrite = mode == .primary;
        try tally.by_key.exportWinners(perm_a, scratch_a, &self.by_key, overwrite);
        try tally.by_pos.exportWinners(perm_a, scratch_a, &self.by_pos, overwrite);
    }

    fn finalizeSpecialPosIds(self: *SystemProfile, scratch_a: Allocator, special_tally: *const SpecialTally) !void {
        const perm_a = self.arena.allocator();
        var winners: std.StringHashMapUnmanaged(ContextSpec) = .empty;
        try special_tally.exportWinners(scratch_a, scratch_a, &winners, true);
        var wit = winners.iterator();
        while (wit.next()) |item| {
            const tag = item.key_ptr.*;
            const best_id = item.value_ptr.pos_id;
            if (std.mem.eql(u8, tag, "@Compound")) {
                self.compound_pos_id = best_id;
            } else if (std.mem.eql(u8, tag, "@Preanalysis")) {
                self.preanalysis_pos_id = best_id;
            } else {
                try self.inflect_pos_ids.put(perm_a, tag, best_id);
                if (std.mem.eql(u8, tag, "VV") or self.inflect_default_pos_id == null) {
                    self.inflect_default_pos_id = best_id;
                }
            }
        }
    }

    pub fn deinit(self: *SystemProfile) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn resolve(self: *const SystemProfile, pos: []const u8, semantic: []const u8, jongseong: Jongseong) ?ContextSpec {
        if (self.lookupCodaMatched(pos, semantic, jongseong)) |spec| return spec;
        if (self.resolveCompositeEnds(pos, semantic, jongseong)) |spec| return spec;
        return self.by_pos.get(pos);
    }

    pub fn resolveContext(self: *const SystemProfile, query: FeatureQuery) ?ContextSpec {
        if (self.lookupCodaMatched(query.pos, query.semantic, query.jongseong)) |spec| return spec;
        if (std.mem.eql(u8, query.kind_text, "Inflect") or std.mem.eql(u8, query.kind_text, "Preanalysis")) {
            if (!std.mem.eql(u8, query.start_pos, "*") and !std.mem.eql(u8, query.end_pos, "*")) {
                const left_spec = self.lookupWithFallback(query.start_pos, query.semantic, query.jongseong);
                const right_spec = self.lookupWithFallback(query.end_pos, query.semantic, query.jongseong);
                if (left_spec != null and right_spec != null) {
                    return .{
                        .lc = left_spec.?.lc,
                        .rc = right_spec.?.rc,
                        .pos_id = self.resolvePosId(query),
                        .modal_cost = left_spec.?.modal_cost,
                    };
                }
            }
        }
        return self.resolve(query.pos, query.semantic, query.jongseong);
    }

    pub fn resolvePosId(self: *const SystemProfile, query: FeatureQuery) u16 {
        if (std.mem.eql(u8, query.kind_text, "Compound")) {
            return self.compound_pos_id orelse 1;
        }
        if (std.mem.eql(u8, query.kind_text, "Preanalysis")) {
            return self.preanalysis_pos_id orelse 3;
        }
        if (std.mem.eql(u8, query.kind_text, "Inflect")) {
            return self.inflect_pos_ids.get(query.start_pos) orelse (self.inflect_default_pos_id orelse 2);
        }
        return if (self.lookupWithFallback(query.pos, query.semantic, query.jongseong)) |spec| spec.pos_id else self.fallback_pos_id;
    }

    pub fn defaultWordCost(self: *const SystemProfile, spec: ContextSpec, surface: []const u8) i16 {
        const chars = std.unicode.utf8CountCodepoints(surface) catch surface.len;
        const schedule: i16 = if (chars <= 1) 2500 else if (chars == 2) 1600 else if (chars == 3) 900 else 400;
        if (self.large_lexicon) return schedule;
        return @min(schedule, spec.modal_cost);
    }

    fn resolveCompositeEnds(self: *const SystemProfile, pos: []const u8, semantic: []const u8, jongseong: Jongseong) ?ContextSpec {
        const first_plus = std.mem.indexOfScalar(u8, pos, '+') orelse return null;
        const last_plus = std.mem.lastIndexOfScalar(u8, pos, '+').?;
        const left_pos = pos[0..first_plus];
        const right_pos = pos[last_plus + 1 ..];
        if (left_pos.len == 0 or right_pos.len == 0) return null;
        const left_spec = self.lookupWithFallback(left_pos, semantic, jongseong) orelse return null;
        const right_spec = self.lookupWithFallback(right_pos, semantic, jongseong) orelse return null;
        return .{
            .lc = left_spec.lc,
            .rc = right_spec.rc,
            .pos_id = self.fallback_pos_id,
            .modal_cost = left_spec.modal_cost,
        };
    }

    fn lookupCodaMatched(self: *const SystemProfile, pos: []const u8, semantic: []const u8, jongseong: Jongseong) ?ContextSpec {
        if (self.by_key.get(.{ .pos = pos, .semantic = semantic, .jongseong = jongseong })) |spec| return spec;
        if (self.by_key.get(.{ .pos = pos, .semantic = semantic, .jongseong = .any })) |spec| return spec;
        if (self.by_key.get(.{ .pos = pos, .semantic = "*", .jongseong = jongseong })) |spec| return spec;
        if (self.by_key.get(.{ .pos = pos, .semantic = "*", .jongseong = .any })) |spec| return spec;
        return null;
    }

    fn lookupWithFallback(self: *const SystemProfile, pos: []const u8, semantic: []const u8, jongseong: Jongseong) ?ContextSpec {
        return self.lookupCodaMatched(pos, semantic, jongseong) orelse self.by_pos.get(pos);
    }
};

const FeatureSummary = struct {
    pos: []const u8,
    semantic: []const u8,
    jongseong: Jongseong,
    kind_text: []const u8,
    start_pos: []const u8,
};

fn nextCsvField(scratch_a: Allocator, rest: *[]const u8) !?struct { slice: []const u8, has_more: bool } {
    const s = rest.*;
    if (s.len > 0 and s[0] == '"') {
        var idx: usize = 1;
        var has_escaped_quote = false;
        while (idx < s.len) : (idx += 1) {
            if (s[idx] == '"') {
                if (idx + 1 < s.len and s[idx + 1] == '"') {
                    has_escaped_quote = true;
                    idx += 1;
                    continue;
                }
                const raw_inner = s[1..idx];
                const inner = if (!has_escaped_quote) raw_inner else try unescapeDoubleQuotes(scratch_a, raw_inner);
                if (idx + 1 == s.len) {
                    rest.* = s[s.len..];
                    return .{ .slice = inner, .has_more = false };
                }
                if (s[idx + 1] != ',') return null;
                rest.* = s[idx + 2 ..];
                return .{ .slice = inner, .has_more = true };
            }
        }
        return null;
    }
    if (std.mem.indexOfScalar(u8, s, ',')) |comma| {
        rest.* = s[comma + 1 ..];
        return .{ .slice = s[0..comma], .has_more = true };
    }
    rest.* = s[s.len..];
    return .{ .slice = s, .has_more = false };
}

fn unescapeDoubleQuotes(a: Allocator, inner: []const u8) ![]const u8 {
    var out = try a.alloc(u8, inner.len);
    var w: usize = 0;
    var r: usize = 0;
    while (r < inner.len) : (r += 1) {
        out[w] = inner[r];
        w += 1;
        if (inner[r] == '"' and r + 1 < inner.len and inner[r + 1] == '"') r += 1;
    }
    return out[0..w];
}

fn parseFeatureSummary(scratch_a: Allocator, feature: []const u8) !?FeatureSummary {
    var cols: [6][]const u8 = undefined;
    var rest = feature;
    for (0..6) |i| {
        const parsed = (try nextCsvField(scratch_a, &rest)) orelse return null;
        if (!parsed.has_more) return null;
        cols[i] = parsed.slice;
    }
    const jong = Jongseong.parse(cols[2]) orelse return null;
    if (cols[0].len == 0 or cols[1].len == 0) return null;
    return .{
        .pos = cols[0],
        .semantic = cols[1],
        .jongseong = jong,
        .kind_text = cols[4],
        .start_pos = cols[5],
    };
}

fn internString(perm_a: Allocator, scratch_a: Allocator, pool: *std.StringHashMapUnmanaged([]const u8), text: []const u8) ![]const u8 {
    if (pool.get(text)) |existing| return existing;
    const owned = try perm_a.dupe(u8, text);
    try pool.put(scratch_a, owned, owned);
    return owned;
}

/// Infers Korean final-consonant (받침) presence for particle attachment.
/// Total over arbitrary byte slices: malformed UTF-8 safely returns `.false_coda`.
pub fn inferJongseong(surface: []const u8) Jongseong {
    if (surface.len == 0) return .false_coda;
    var index = surface.len - 1;
    var steps: usize = 0;
    while (index > 0 and steps < 3 and (surface[index] & 0xc0) == 0x80) : ({
        index -= 1;
        steps += 1;
    }) {}
    const seq_len = std.unicode.utf8ByteSequenceLength(surface[index]) catch return .false_coda;
    if (index + seq_len != surface.len) return .false_coda;
    const cp: u21 = switch (seq_len) {
        1 => surface[index],
        2 => std.unicode.utf8Decode2(surface[index..][0..2].*) catch return .false_coda,
        3 => std.unicode.utf8Decode3(surface[index..][0..3].*) catch return .false_coda,
        4 => std.unicode.utf8Decode4(surface[index..][0..4].*) catch return .false_coda,
        else => unreachable,
    };
    if (cp >= 0xAC00 and cp <= 0xD7A3) {
        return if ((cp - 0xAC00) % 28 != 0) .true_coda else .false_coda;
    }
    return switch (cp) {
        '0', '1', '3', '6', '7', '8' => .true_coda,
        'L', 'M', 'N', 'R', 'l', 'm', 'n', 'r' => .true_coda,
        else => .false_coda,
    };
}

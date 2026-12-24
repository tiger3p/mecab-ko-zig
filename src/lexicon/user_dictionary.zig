// SPDX-License-Identifier: BSD-3-Clause
// Native immutable user dictionary builder and prepared user dictionary owner.
const std = @import("std");
const Allocator = std.mem.Allocator;
const dictionary_mod = @import("dictionary.zig");
const Dictionary = dictionary_mod.Dictionary;
const Entry = dictionary_mod.Entry;
const PreparedDictionary = @import("prepared_dictionary.zig");
const fst_builder = @import("fst_builder.zig");
const fst_root_cache = @import("fst_root_cache.zig");
const fst_validation = @import("fst_validation.zig");
const korean_features = @import("korean_features.zig");
const profile_mod = @import("system_profile.zig");
const user_csv = @import("user_csv.zig");

pub const SystemProfile = profile_mod.SystemProfile;
pub const Jongseong = profile_mod.Jongseong;
pub const Diagnostic = user_csv.Diagnostic;
pub const ErrorReason = user_csv.ErrorReason;

pub const DuplicatePolicy = enum { deduplicate, reject_exact };
pub const RootCachePolicy = enum { auto, always, never };
const ContextSide = enum { left, right };

pub const BuilderOptions = struct {
    duplicate_policy: DuplicatePolicy = .deduplicate,
    root_cache: RootCachePolicy = .auto,
    allow_comments: bool = true,
    default_pos: []const u8 = "NNP",
};

pub const EntrySpec = struct {
    surface: []const u8,
    pos: ?[]const u8 = null,
    word_cost: ?i16 = null,
    decomposition: ?[]const u8 = null,
    lc: ?u16 = null,
    rc: ?u16 = null,
    raw_feature: ?[]const u8 = null,
};

const ProfileSource = union(enum) { owned: SystemProfile, borrowed: *const SystemProfile };

const StagedRow = struct {
    surface: []const u8,
    lc: u16,
    rc: u16,
    pos_id: u16,
    word_cost: i16,
    feature: []const u8,
    line: usize,
    seq: usize,

    fn lessThan(_: void, a: StagedRow, b: StagedRow) bool {
        return switch (std.mem.order(u8, a.surface, b.surface)) {
            .lt => true,
            .gt => false,
            .eq => a.seq < b.seq,
        };
    }

    fn exactSamePayload(a: StagedRow, b: StagedRow) bool {
        return a.lc == b.lc and a.rc == b.rc and a.pos_id == b.pos_id and
            a.word_cost == b.word_cost and std.mem.eql(u8, a.feature, b.feature);
    }
};

const ResolvedEntry = struct {
    lc: u16,
    rc: u16,
    pos_id: u16,
    word_cost: i16,
    feature: []const u8,
};

pub const UserDictionaryBuilder = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    profile_source: ProfileSource,
    options: BuilderOptions,
    rows: std.ArrayList(StagedRow) = .empty,
    next_seq: usize = 0,

    pub fn init(allocator: Allocator, system: *const Dictionary, options: BuilderOptions) !UserDictionaryBuilder {
        var prof = try SystemProfile.init(allocator, system);
        errdefer prof.deinit();
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .profile_source = .{ .owned = prof },
            .options = options,
        };
    }

    pub fn initWithProfile(allocator: Allocator, prof: *const SystemProfile, options: BuilderOptions) UserDictionaryBuilder {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .profile_source = .{ .borrowed = prof },
            .options = options,
        };
    }

    pub fn profile(self: *const UserDictionaryBuilder) *const SystemProfile {
        return switch (self.profile_source) {
            .owned => |*p| p,
            .borrowed => |p| p,
        };
    }

    pub fn deinit(self: *UserDictionaryBuilder) void {
        self.rows.deinit(self.allocator);
        self.arena.deinit();
        switch (self.profile_source) {
            .owned => |*p| p.deinit(),
            .borrowed => {},
        }
        self.* = undefined;
    }

    pub fn clearRetainingCapacity(self: *UserDictionaryBuilder) void {
        self.rows.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.next_seq = 0;
    }

    pub fn entryCount(self: *const UserDictionaryBuilder) usize {
        return self.rows.items.len;
    }

    pub fn addEntry(self: *UserDictionaryBuilder, spec: EntrySpec) !void {
        try user_csv.validateSurface(spec.surface);
        const resolved = if (spec.raw_feature) |raw|
            try self.resolveRawFeatureEntry(spec, raw)
        else
            try self.resolveSimpleEntry(spec);

        const a = self.arena.allocator();
        const surface_copy = try a.dupe(u8, spec.surface);
        try self.rows.ensureUnusedCapacity(self.allocator, 1);
        const seq = self.next_seq;
        self.next_seq += 1;
        self.rows.appendAssumeCapacity(.{
            .surface = surface_copy,
            .lc = resolved.lc,
            .rc = resolved.rc,
            .pos_id = resolved.pos_id,
            .word_cost = resolved.word_cost,
            .feature = resolved.feature,
            .line = 0,
            .seq = seq,
        });
    }

    fn resolveRawFeatureEntry(self: *UserDictionaryBuilder, spec: EntrySpec, raw: []const u8) !ResolvedEntry {
        for (raw) |b| if (user_csv.hasForbiddenTokenByte(b)) return error.InvalidFeature;
        var check = std.heap.ArenaAllocator.init(self.allocator);
        defer check.deinit();
        const parsed = try korean_features.parse(&check, raw);
        try user_csv.validateFeatureSemantics(parsed);
        const jong = Jongseong.parse(parsed.jongseong).?;
        const morphemes = try korean_features.decompose(&check, parsed, spec.surface, .{ .start = 0, .end = spec.surface.len });
        if (parsed.kind == .compound) {
            for (morphemes) |m| if (m.form.len == 0) return error.InvalidDecomposition;
        }

        const prof = self.profile();
        const query = profile_mod.FeatureQuery{
            .pos = parsed.pos,
            .semantic = parsed.semantic,
            .jongseong = jong,
            .kind_text = parsed.type_text,
            .start_pos = parsed.start_pos,
            .end_pos = parsed.end_pos,
        };
        const ctx = prof.resolveContext(query);
        const lc = try resolveExplicitContext(spec.lc, ctx, prof.left_context_count, .left);
        const rc = try resolveExplicitContext(spec.rc, ctx, prof.right_context_count, .right);
        const cost = spec.word_cost orelse prof.defaultWordCost(ctx orelse return error.UnknownPosTag, spec.surface);
        return .{
            .lc = lc,
            .rc = rc,
            .pos_id = prof.resolvePosId(query),
            .word_cost = cost,
            .feature = try self.arena.allocator().dupe(u8, raw),
        };
    }

    fn resolveSimpleEntry(self: *UserDictionaryBuilder, spec: EntrySpec) !ResolvedEntry {
        const raw_pos = spec.pos orelse self.options.default_pos;
        const pos = std.mem.trim(u8, raw_pos, " \t");
        if (pos.len == 0) return error.UnknownPosTag;
        const prof = self.profile();
        const jong = profile_mod.inferJongseong(spec.surface);
        const has_decomp = if (spec.decomposition) |d| d.len != 0 and !std.mem.eql(u8, d, "*") else false;
        const kind_str = if (has_decomp) "Compound" else "*";
        const query = profile_mod.FeatureQuery{ .pos = pos, .jongseong = jong, .kind_text = kind_str };

        const ctx = prof.resolve(pos, "*", jong);
        const lc = try resolveExplicitContext(spec.lc, ctx, prof.left_context_count, .left);
        const rc = try resolveExplicitContext(spec.rc, ctx, prof.right_context_count, .right);
        const cost = spec.word_cost orelse prof.defaultWordCost(ctx orelse return error.UnknownPosTag, spec.surface);

        const a = self.arena.allocator();
        const expr = if (has_decomp) try user_csv.normalizeSimpleDecomposition(a, spec.decomposition.?) else "*";
        const cols = [8][]const u8{ pos, "*", jong.symbol(), spec.surface, kind_str, "*", "*", expr };
        const feature = try user_csv.encodeFeatureColumns(&self.arena, spec.surface, &cols);
        return .{
            .lc = lc,
            .rc = rc,
            .pos_id = prof.resolvePosId(query),
            .word_cost = cost,
            .feature = feature,
        };
    }

    pub fn importCsv(self: *UserDictionaryBuilder, bytes: []const u8, diagnostic: ?*Diagnostic) !void {
        return self.importDelimited(bytes, .comma, diagnostic);
    }

    pub fn importTsv(self: *UserDictionaryBuilder, bytes: []const u8, diagnostic: ?*Diagnostic) !void {
        return self.importDelimited(bytes, .tab, diagnostic);
    }

    fn importDelimited(self: *UserDictionaryBuilder, bytes: []const u8, delimiter: user_csv.Delimiter, diagnostic: ?*Diagnostic) !void {
        const parsed = try user_csv.parseDocument(&self.arena, self.profile(), bytes, .{
            .delimiter = delimiter,
            .allow_comments = self.options.allow_comments,
            .default_pos = self.options.default_pos,
            .diagnostic = diagnostic,
        });
        try self.rows.ensureUnusedCapacity(self.allocator, parsed.len);
        for (parsed) |row| {
            const seq = self.next_seq;
            self.next_seq += 1;
            self.rows.appendAssumeCapacity(.{
                .surface = row.surface,
                .lc = row.lc,
                .rc = row.rc,
                .pos_id = row.pos_id,
                .word_cost = row.word_cost,
                .feature = row.feature,
                .line = row.line,
                .seq = seq,
            });
        }
    }

    /// Compiles an immutable in-memory Dictionary directly usable in CandidateModel.
    pub fn build(self: *const UserDictionaryBuilder, allocator: Allocator, diagnostic: ?*Diagnostic) !Dictionary {
        var compiled = try self.compileArtifacts(allocator, self.options.root_cache, diagnostic);
        defer compiled.deinit(allocator);
        return compiled.intoDictionary(allocator, self.profile());
    }

    /// Encodes a deterministic, self-validated MKZFST01 v2 standalone image.
    pub fn encode(self: *const UserDictionaryBuilder, allocator: Allocator, diagnostic: ?*Diagnostic) ![]u8 {
        var compiled = try self.compileArtifacts(allocator, .always, diagnostic);
        defer compiled.deinit(allocator);
        var dict = try compiled.intoDictionary(allocator, self.profile());
        defer dict.deinit();

        const encoded = try PreparedDictionary.encode(allocator, &dict, compiled.budget);
        errdefer allocator.free(encoded);
        var checked = try PreparedDictionary.initBorrowed(allocator, encoded);
        checked.deinit();
        return encoded;
    }

    /// Encodes and writes a validated MKZFST01 v2 image to an abstract stream writer.
    pub fn save(self: *const UserDictionaryBuilder, allocator: Allocator, writer: *std.Io.Writer, diagnostic: ?*Diagnostic) !void {
        const bytes = try self.encode(allocator, diagnostic);
        defer allocator.free(bytes);
        try writer.writeAll(bytes);
    }

    fn compileArtifacts(
        self: *const UserDictionaryBuilder,
        allocator: Allocator,
        cache_policy: RootCachePolicy,
        diagnostic: ?*Diagnostic,
    ) !CompiledArtifacts {
        if (diagnostic) |d| d.* = .{};
        var grouped = try collectSortedGroups(allocator, self.rows.items, self.options.duplicate_policy, diagnostic);
        errdefer grouped.deinit(allocator);

        const built = try fst_builder.buildFromSorted(allocator, grouped.keys);
        errdefer allocator.free(built.fst.bytes);
        try fst_validation.validate(
            allocator,
            built.fst.bytes,
            .{ .target = built.fst.root, .output = built.fst.output },
            @intCast(grouped.rows.len),
            built.visit_budget,
        );

        const want_cache = switch (cache_policy) {
            .always => true,
            .never => false,
            .auto => grouped.hangul_surfaces >= 64,
        };
        const root_cache = if (want_cache) try fst_root_cache.build(allocator, built.fst) else &.{};
        errdefer if (root_cache.len != 0) allocator.free(root_cache);

        var pool = try buildFeaturePool(allocator, grouped.rows);
        errdefer pool.deinit(allocator);
        allocator.free(grouped.keys);
        grouped.keys = &.{};
        const transferred_rows = grouped.rows;
        grouped.rows = &.{};

        return .{
            .fst_bytes = built.fst.bytes,
            .fst_root = built.fst.root,
            .fst_output = built.fst.output,
            .budget = built.visit_budget,
            .root_cache = root_cache,
            .feature_bytes = pool.bytes,
            .feature_offsets = pool.offsets,
            .rows = transferred_rows,
        };
    }
};

fn resolveExplicitContext(explicit: ?u16, resolved: ?profile_mod.ContextSpec, limit: u32, side: ContextSide) !u16 {
    if (explicit) |v| {
        if (v >= limit) return error.InvalidContextId;
        return v;
    }
    const spec = resolved orelse return error.UnknownPosTag;
    return if (side == .left) spec.lc else spec.rc;
}

fn startsWithHangulSyllable(surface: []const u8) bool {
    if (surface.len < 3) return false;
    const head = surface[0..3];
    return std.mem.order(u8, head, "가") != .lt and std.mem.order(u8, head, "힣") != .gt;
}

const GroupedRows = struct {
    rows: []StagedRow,
    keys: []fst_builder.KeyOutput,
    hangul_surfaces: usize,
    fn deinit(self: *GroupedRows, a: Allocator) void {
        if (self.rows.len != 0) a.free(self.rows);
        if (self.keys.len != 0) a.free(self.keys);
    }
};

fn collectSortedGroups(
    allocator: Allocator,
    source_rows: []const StagedRow,
    dup_policy: DuplicatePolicy,
    diagnostic: ?*Diagnostic,
) !GroupedRows {
    if (source_rows.len == 0) return error.EmptyDictionary;
    const sorted = try allocator.dupe(StagedRow, source_rows);
    defer allocator.free(sorted);
    std.mem.sort(StagedRow, sorted, {}, StagedRow.lessThan);

    var unique_rows: std.ArrayList(StagedRow) = .empty;
    errdefer unique_rows.deinit(allocator);
    var keys: std.ArrayList(fst_builder.KeyOutput) = .empty;
    errdefer keys.deinit(allocator);

    var hangul_surfaces: usize = 0;
    var idx: usize = 0;
    while (idx < sorted.len) {
        const surface = sorted[idx].surface;
        if (startsWithHangulSyllable(surface)) hangul_surfaces += 1;
        const first_token = unique_rows.items.len;
        var count: usize = 0;
        while (idx < sorted.len and std.mem.eql(u8, sorted[idx].surface, surface)) : (idx += 1) {
            const candidate = sorted[idx];
            if (isDuplicateInGroup(unique_rows.items[first_token..], candidate)) {
                if (dup_policy == .reject_exact) {
                    if (diagnostic) |d| d.* = .{ .line = candidate.line, .column = 1, .reason = .duplicate_entry };
                    return error.DuplicateEntry;
                }
                continue;
            }
            count += 1;
            if (count > 255) {
                if (diagnostic) |d| d.* = .{ .line = candidate.line, .column = 1, .reason = .too_many_homographs };
                return error.TooManyHomographs;
            }
            try unique_rows.append(allocator, candidate);
        }
        if (first_token >= (std.math.maxInt(u32) >> 8)) return error.DictionaryTooLarge;
        try keys.append(allocator, .{ .key = surface, .output = (@as(u32, @intCast(first_token)) << 8) | @as(u32, @intCast(count)) });
    }
    const owned_rows = try unique_rows.toOwnedSlice(allocator);
    errdefer allocator.free(owned_rows);
    return .{
        .rows = owned_rows,
        .keys = try keys.toOwnedSlice(allocator),
        .hangul_surfaces = hangul_surfaces,
    };
}

fn isDuplicateInGroup(existing: []const StagedRow, candidate: StagedRow) bool {
    for (existing) |item| {
        if (StagedRow.exactSamePayload(item, candidate)) return true;
    }
    return false;
}

const FeaturePool = struct {
    bytes: []u8,
    offsets: []u32,
    fn deinit(self: *FeaturePool, a: Allocator) void {
        a.free(self.bytes);
        a.free(self.offsets);
    }
};

fn buildFeaturePool(allocator: Allocator, rows: []const StagedRow) !FeaturePool {
    var pool_bytes: std.ArrayList(u8) = .empty;
    errdefer pool_bytes.deinit(allocator);
    var offsets = try allocator.alloc(u32, rows.len);
    errdefer allocator.free(offsets);
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    defer seen.deinit(allocator);

    for (rows, 0..) |row, i| {
        if (seen.get(row.feature)) |off| {
            offsets[i] = off;
            continue;
        }
        if (pool_bytes.items.len > std.math.maxInt(u32) - row.feature.len - 1) return error.DictionaryTooLarge;
        const off: u32 = @intCast(pool_bytes.items.len);
        try pool_bytes.appendSlice(allocator, row.feature);
        try pool_bytes.append(allocator, 0);
        try seen.put(allocator, row.feature, off);
        offsets[i] = off;
    }
    return .{ .bytes = try pool_bytes.toOwnedSlice(allocator), .offsets = offsets };
}

const CompiledArtifacts = struct {
    fst_bytes: []u8,
    fst_root: u32,
    fst_output: u32,
    budget: u32,
    root_cache: []const @import("fst.zig").Transition,
    feature_bytes: []u8,
    feature_offsets: []u32,
    rows: []StagedRow,

    fn deinit(self: *CompiledArtifacts, a: Allocator) void {
        if (self.fst_bytes.len != 0) a.free(self.fst_bytes);
        if (self.root_cache.len != 0) a.free(self.root_cache);
        if (self.feature_bytes.len != 0) a.free(self.feature_bytes);
        if (self.feature_offsets.len != 0) a.free(self.feature_offsets);
        if (self.rows.len != 0) a.free(self.rows);
    }

    fn intoDictionary(self: *CompiledArtifacts, a: Allocator, prof: *const SystemProfile) !Dictionary {
        const image_len = 72 + self.fst_bytes.len + self.feature_bytes.len;
        const image = try a.alloc(u8, image_len);
        errdefer a.free(image);
        @memset(image[0..72], 0);
        @memcpy(image[72..][0..self.fst_bytes.len], self.fst_bytes);
        const feature_base = 72 + self.fst_bytes.len;
        @memcpy(image[feature_base..][0..self.feature_bytes.len], self.feature_bytes);

        const entries = try a.alloc(Entry, self.rows.len);
        errdefer a.free(entries);
        for (self.rows, self.feature_offsets, entries) |row, off, *dst| {
            dst.* = .{
                .lc = row.lc,
                .rc = row.rc,
                .pos_id = row.pos_id,
                .word_cost = row.word_cost,
                .feature = image[feature_base + off ..][0..row.feature.len],
            };
        }

        const transferred_cache = self.root_cache;
        self.root_cache = &.{};
        return .{
            .allocator = a,
            .image = image,
            .darts = image[72..][0..self.fst_bytes.len],
            .fst_root = self.fst_root,
            .fst_output = self.fst_output,
            .fst_hangul = transferred_cache,
            .owns_image = true,
            .owns_trie = false,
            .owns_cache = transferred_cache.len != 0,
            .entries = entries,
            .kind = .user,
            .right_context_count = prof.right_context_count,
            .left_context_count = prof.left_context_count,
        };
    }
};

pub const PreparedUserDictionary = @import("prepared_user_dictionary.zig").PreparedUserDictionary;

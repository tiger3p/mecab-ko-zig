// SPDX-License-Identifier: BSD-3-Clause
// Pure-Zig compiler for MeCab-ko source definitions (char.def, unk.def,
// matrix.def, pos-id.def, *.csv) directly into validated binary/MKZFST01 assets.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Characters = @import("characters.zig").Characters;
const Costs = @import("costs.zig").Costs;
const dictionary_mod = @import("dictionary.zig");
const Dictionary = dictionary_mod.Dictionary;
const Entry = dictionary_mod.Entry;
const PreparedDictionary = @import("prepared_dictionary.zig");
const fst_builder = @import("fst_builder.zig");
const fst_root_cache = @import("fst_root_cache.zig");
const fst_validation = @import("fst_validation.zig");

pub const CsvSource = struct {
    name: []const u8,
    bytes: []const u8,

    fn lessThan(_: void, a: CsvSource, b: CsvSource) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub const SourceInputs = struct {
    char_def: []const u8,
    unk_def: []const u8,
    matrix_def: []const u8,
    pos_id_def: []const u8,
    dicrc: []const u8 = "",
    csv_files: []const CsvSource,
};

pub const CompiledAssets = struct {
    sys_dic: []u8,
    unk_dic: []u8,
    char_bin: []u8,
    matrix_bin: []u8,

    pub fn deinit(self: *CompiledAssets, a: Allocator) void {
        a.free(self.sys_dic);
        a.free(self.unk_dic);
        a.free(self.char_bin);
        a.free(self.matrix_bin);
        self.* = undefined;
    }
};

pub const MatrixImage = struct {
    bytes: []u8,
    right_count: u16,
    left_count: u16,
};

fn stripBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
}

fn trimLine(raw: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
}

const CategoryDef = struct {
    name: []const u8,
    id: u8,
    invoke: bool,
    group: bool,
    length: u4,
};

const CodeRange = struct {
    low: u16,
    high: u16,
    encoded: u32,
};

fn parseHexCodepoint(token: []const u8) !u16 {
    if (token.len < 3 or token[0] != '0' or (token[1] != 'x' and token[1] != 'X')) return error.InvalidCharDef;
    const val = std.fmt.parseInt(u32, token[2..], 16) catch return error.InvalidCharDef;
    if (val >= 0xffff) return error.InvalidCharDef;
    return @intCast(val);
}

fn findCategory(cats: []const CategoryDef, name: []const u8) ?CategoryDef {
    for (cats) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

fn encodeCharInfo(primary: CategoryDef, types: u32) u32 {
    return (types & 0x3ffff) |
        (@as(u32, primary.id) << 18) |
        (@as(u32, primary.length) << 26) |
        (@as(u32, @intFromBool(primary.group)) << 30) |
        (@as(u32, @intFromBool(primary.invoke)) << 31);
}

/// Compiles `char.def` and cross-checks category coverage against `unk.def`,
/// returning a validated `char.bin` byte slice owned by the caller.
pub fn compileCharBin(a: Allocator, char_def_raw: []const u8, unk_def_raw: []const u8) ![]u8 {
    const char_def = stripBom(char_def_raw);
    const unk_def = stripBom(unk_def_raw);

    var categories: [18]CategoryDef = undefined;
    var cat_count: usize = 0;
    var ranges: std.ArrayList(CodeRange) = .empty;
    defer ranges.deinit(a);

    var lines = std.mem.splitScalar(u8, char_def, '\n');
    while (lines.next()) |raw_line| {
        const no_comment = blk: {
            const line = trimLine(raw_line);
            const hash = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
            break :blk std.mem.trim(u8, line[0..hash], " \t");
        };
        if (no_comment.len == 0) continue;

        var tokens = std.mem.tokenizeAny(u8, no_comment, " \t");
        const first = tokens.next() orelse continue;

        if (std.mem.startsWith(u8, first, "0x") or std.mem.startsWith(u8, first, "0X")) {
            var low: u16 = 0;
            var high: u16 = 0;
            if (std.mem.indexOf(u8, first, "..")) |dots| {
                low = try parseHexCodepoint(first[0..dots]);
                high = try parseHexCodepoint(first[dots + 2 ..]);
            } else {
                low = try parseHexCodepoint(first);
                high = low;
            }
            if (low > high) return error.InvalidCharDef;

            const first_cat_name = tokens.next() orelse return error.InvalidCharDef;
            const primary = findCategory(categories[0..cat_count], first_cat_name) orelse return error.InvalidCharDef;
            var types: u32 = @as(u32, 1) << @intCast(primary.id);
            while (tokens.next()) |extra_name| {
                const extra = findCategory(categories[0..cat_count], extra_name) orelse return error.InvalidCharDef;
                types |= @as(u32, 1) << @intCast(extra.id);
            }
            try ranges.append(a, .{ .low = low, .high = high, .encoded = encodeCharInfo(primary, types) });
        } else {
            if (first.len == 0 or first.len >= 32 or !std.unicode.utf8ValidateSlice(first)) return error.InvalidCharDef;
            if (cat_count >= categories.len or findCategory(categories[0..cat_count], first) != null) return error.InvalidCharDef;
            const invoke_str = tokens.next() orelse return error.InvalidCharDef;
            const group_str = tokens.next() orelse return error.InvalidCharDef;
            const length_str = tokens.next() orelse return error.InvalidCharDef;
            if (tokens.next() != null) return error.InvalidCharDef;

            const invoke = (std.fmt.parseInt(u1, invoke_str, 10) catch return error.InvalidCharDef) == 1;
            const group = (std.fmt.parseInt(u1, group_str, 10) catch return error.InvalidCharDef) == 1;
            const length = std.fmt.parseInt(u4, length_str, 10) catch return error.InvalidCharDef;
            categories[cat_count] = .{
                .name = first,
                .id = @intCast(cat_count),
                .invoke = invoke,
                .group = group,
                .length = length,
            };
            cat_count += 1;
        }
    }

    const default_cat = findCategory(categories[0..cat_count], "DEFAULT") orelse return error.InvalidCharDef;
    if (findCategory(categories[0..cat_count], "SPACE") == null) return error.InvalidCharDef;

    var unk_mask: u32 = 0;
    var unk_arena = std.heap.ArenaAllocator.init(a);
    defer unk_arena.deinit();
    var unk_lines = std.mem.splitScalar(u8, unk_def, '\n');
    while (unk_lines.next()) |raw_line| {
        const line = std.mem.trim(u8, trimLine(raw_line), " \t");
        if (line.len == 0) continue;
        _ = unk_arena.reset(.retain_capacity);
        const row = try parseLexiconLine(unk_arena.allocator(), line);
        const cat = findCategory(categories[0..cat_count], row.surface) orelse return error.InvalidUnkDef;
        unk_mask |= @as(u32, 1) << @intCast(cat.id);
    }
    const expected_mask = (@as(u32, 1) << @intCast(cat_count)) - 1;
    if (unk_mask != expected_mask) return error.InvalidUnkDef;

    const bmp_entries = 65535;
    const total_bytes = 4 + 32 * cat_count + 4 * bmp_entries;
    const out = try a.alloc(u8, total_bytes);
    errdefer a.free(out);
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], @intCast(cat_count), .little);
    for (categories[0..cat_count], 0..) |cat, i| {
        @memcpy(out[4 + i * 32 ..][0..cat.name.len], cat.name);
    }

    const table_base = 4 + 32 * cat_count;
    const default_word = encodeCharInfo(default_cat, @as(u32, 1) << @intCast(default_cat.id));
    for (0..bmp_entries) |cp| {
        std.mem.writeInt(u32, out[table_base + cp * 4 ..][0..4], default_word, .little);
    }
    for (ranges.items) |r| {
        var cp: usize = r.low;
        while (cp <= r.high) : (cp += 1) {
            std.mem.writeInt(u32, out[table_base + cp * 4 ..][0..4], r.encoded, .little);
        }
    }

    var checked = try Characters.init(a, out);
    checked.deinit();
    return out;
}

fn scanSignedInt(comptime T: type, line: []const u8, pos: *usize) !T {
    const n = line.len;
    while (pos.* < n and (line[pos.*] == ' ' or line[pos.*] == '\t')) : (pos.* += 1) {}
    if (pos.* >= n) return error.InvalidMatrixDef;
    var negative = false;
    if (line[pos.*] == '-' or line[pos.*] == '+') {
        negative = line[pos.*] == '-';
        pos.* += 1;
    }
    if (pos.* >= n or line[pos.*] < '0' or line[pos.*] > '9') return error.InvalidMatrixDef;
    var acc: i64 = 0;
    while (pos.* < n and line[pos.*] >= '0' and line[pos.*] <= '9') : (pos.* += 1) {
        acc = acc * 10 + (line[pos.*] - '0');
        if (acc > std.math.maxInt(i32)) return error.InvalidMatrixDef;
    }
    if (pos.* < n and line[pos.*] != ' ' and line[pos.*] != '\t') return error.InvalidMatrixDef;
    const signed = if (negative) -acc else acc;
    return std.math.cast(T, signed) orelse error.InvalidMatrixDef;
}

/// Compiles `matrix.def` into little-endian `matrix.bin` bytes owned by the caller.
pub fn compileMatrixBin(a: Allocator, matrix_def_raw: []const u8) !MatrixImage {
    const text = stripBom(matrix_def_raw);
    var lines = std.mem.splitScalar(u8, text, '\n');

    var right_count: u16 = 0;
    var left_count: u16 = 0;
    var got_header = false;
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, trimLine(raw_line), " \t");
        if (line.len == 0) continue;
        var pos: usize = 0;
        right_count = try scanSignedInt(u16, line, &pos);
        left_count = try scanSignedInt(u16, line, &pos);
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos != line.len or right_count == 0 or left_count == 0) return error.InvalidMatrixDef;
        got_header = true;
        break;
    }
    if (!got_header) return error.InvalidMatrixDef;

    const cells = @as(usize, right_count) * left_count;
    const out = try a.alloc(u8, 4 + cells * 2);
    errdefer a.free(out);
    @memset(out, 0);
    std.mem.writeInt(u16, out[0..2], right_count, .little);
    std.mem.writeInt(u16, out[2..4], left_count, .little);

    while (lines.next()) |raw_line| {
        const line = trimLine(raw_line);
        var pos: usize = 0;
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos == line.len) continue;
        const r = try scanSignedInt(u16, line, &pos);
        const l = try scanSignedInt(u16, line, &pos);
        const cost = try scanSignedInt(i16, line, &pos);
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos != line.len or r >= right_count or l >= left_count) return error.InvalidMatrixDef;
        const cell_off = 4 + (@as(usize, r) + @as(usize, right_count) * l) * 2;
        std.mem.writeInt(i16, out[cell_off..][0..2], cost, .little);
    }

    return .{ .bytes = out, .right_count = right_count, .left_count = left_count };
}

pub const PosIdRules = struct {
    arena: std.heap.ArenaAllocator,
    rules: []const Rule,

    const PatternAtom = union(enum) {
        any,
        exact: []const u8,
        one_of: []const []const u8,

        fn matches(self: PatternAtom, value: []const u8) bool {
            return switch (self) {
                .any => true,
                .exact => |lit| std.mem.eql(u8, lit, value),
                .one_of => |choices| blk: {
                    for (choices) |choice| if (std.mem.eql(u8, choice, value)) break :blk true;
                    break :blk false;
                },
            };
        }
    };

    const Rule = struct {
        atoms: []const PatternAtom,
        id: u16,
    };

    pub fn parse(allocator: Allocator, pos_id_def_raw: []const u8) !PosIdRules {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        var list: std.ArrayList(Rule) = .empty;
        var lines = std.mem.splitScalar(u8, stripBom(pos_id_def_raw), '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, trimLine(raw_line), " \t");
            if (line.len == 0 or line[0] == '#') continue;
            var toks = std.mem.tokenizeAny(u8, line, " \t");
            const pat_str = toks.next() orelse continue;
            const id_str = toks.next() orelse return error.InvalidPosIdDef;
            if (toks.next() != null) return error.InvalidPosIdDef;
            const id = std.fmt.parseInt(u16, id_str, 10) catch return error.InvalidPosIdDef;

            var cols: std.ArrayList([]const u8) = .empty;
            try splitCsvFieldsAlloc(a, pat_str, &cols);
            if (cols.items.len == 0) return error.InvalidPosIdDef;

            const atoms = try a.alloc(PatternAtom, cols.items.len);
            for (cols.items, atoms) |col, *dst| {
                if (col.len > 0 and col[0] == '*') {
                    dst.* = .any;
                } else if (col.len >= 3 and col[0] == '(' and col[col.len - 1] == ')') {
                    var choices: std.ArrayList([]const u8) = .empty;
                    var parts = std.mem.splitScalar(u8, col[1 .. col.len - 1], '|');
                    while (parts.next()) |part| try choices.append(a, try a.dupe(u8, part));
                    dst.* = .{ .one_of = try choices.toOwnedSlice(a) };
                } else {
                    dst.* = .{ .exact = try a.dupe(u8, col) };
                }
            }
            try list.append(a, .{ .atoms = atoms, .id = id });
        }
        return .{ .arena = arena, .rules = try list.toOwnedSlice(a) };
    }

    pub fn deinit(self: *PosIdRules) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn resolve(self: *const PosIdRules, feature: []const u8) u16 {
        var fields_buf: [32][]const u8 = undefined;
        var unquote_buf: [1024]u8 = undefined;
        const field_count = splitFeatureFast(feature, &fields_buf, &unquote_buf);

        outer: for (self.rules) |rule| {
            if (rule.atoms.len > field_count) continue;
            for (rule.atoms, 0..) |atom, i| {
                if (!atom.matches(fields_buf[i])) continue :outer;
            }
            return rule.id;
        }
        return std.math.maxInt(u16);
    }
};

fn splitCsvFieldsAlloc(a: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var pos: usize = 0;
    while (pos < text.len) {
        const field = try nextCsvTokenAlloc(a, text, &pos);
        try out.append(a, field);
    }
}

fn nextCsvTokenAlloc(a: Allocator, line: []const u8, pos: *usize) ![]const u8 {
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) : (pos.* += 1) {}
    if (pos.* < line.len and line[pos.*] == '"') {
        pos.* += 1;
        var unquoted: std.ArrayList(u8) = .empty;
        var closed = false;
        while (pos.* < line.len) {
            if (line[pos.*] == '"') {
                pos.* += 1;
                if (pos.* < line.len and line[pos.*] == '"') {
                    try unquoted.append(a, '"');
                    pos.* += 1;
                    continue;
                }
                closed = true;
                break;
            }
            try unquoted.append(a, line[pos.*]);
            pos.* += 1;
        }
        if (!closed) return error.InvalidLexiconCsv;
        while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) : (pos.* += 1) {}
        if (pos.* < line.len) {
            if (line[pos.*] != ',') return error.InvalidLexiconCsv;
            pos.* += 1;
        }
        return unquoted.toOwnedSlice(a);
    }
    const start = pos.*;
    const comma = std.mem.indexOfScalarPos(u8, line, start, ',') orelse {
        pos.* = line.len;
        return line[start..];
    };
    pos.* = comma + 1;
    return line[start..comma];
}

fn splitFeatureFast(feature: []const u8, out_fields: *[32][]const u8, scratch: *[1024]u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    var scratch_used: usize = 0;
    while (pos < feature.len and count < out_fields.len) {
        while (pos < feature.len and (feature[pos] == ' ' or feature[pos] == '\t')) : (pos += 1) {}
        if (pos < feature.len and feature[pos] == '"') {
            pos += 1;
            const buf_start = scratch_used;
            while (pos < feature.len) {
                if (feature[pos] == '"') {
                    pos += 1;
                    if (pos < feature.len and feature[pos] == '"') {
                        if (scratch_used < scratch.len) {
                            scratch[scratch_used] = '"';
                            scratch_used += 1;
                        }
                        pos += 1;
                        continue;
                    }
                    break;
                }
                if (scratch_used < scratch.len) {
                    scratch[scratch_used] = feature[pos];
                    scratch_used += 1;
                }
                pos += 1;
            }
            if (std.mem.indexOfScalarPos(u8, feature, pos, ',')) |comma| {
                pos = comma + 1;
            } else {
                pos = feature.len;
            }
            out_fields[count] = scratch[buf_start..scratch_used];
            count += 1;
        } else {
            const start = pos;
            if (std.mem.indexOfScalarPos(u8, feature, start, ',')) |comma| {
                out_fields[count] = feature[start..comma];
                pos = comma + 1;
            } else {
                out_fields[count] = feature[start..];
                pos = feature.len;
            }
            count += 1;
        }
    }
    return count;
}

const ParsedLexiconLine = struct {
    surface: []const u8,
    lc: u16,
    rc: u16,
    word_cost: i16,
    feature: []const u8,
};

fn parseLexiconLine(a: Allocator, line: []const u8) !ParsedLexiconLine {
    var pos: usize = 0;
    var header_fields: [4][]const u8 = undefined;
    for (&header_fields) |*slot| {
        if (pos >= line.len) return error.InvalidLexiconCsv;
        slot.* = try nextCsvTokenAlloc(a, line, &pos);
    }
    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
    if (pos >= line.len) return error.InvalidLexiconCsv;
    const feature = line[pos..];
    if (header_fields[0].len == 0 or feature.len == 0) return error.InvalidLexiconCsv;
    if (std.mem.indexOfScalar(u8, header_fields[0], 0) != null or std.mem.indexOfScalar(u8, feature, 0) != null)
        return error.InvalidLexiconCsv;
    if (!std.unicode.utf8ValidateSlice(header_fields[0]) or !std.unicode.utf8ValidateSlice(feature))
        return error.InvalidLexiconCsv;

    const lc = std.fmt.parseInt(u16, std.mem.trim(u8, header_fields[1], " \t"), 10) catch return error.InvalidLexiconCsv;
    const rc = std.fmt.parseInt(u16, std.mem.trim(u8, header_fields[2], " \t"), 10) catch return error.InvalidLexiconCsv;
    const cost = std.fmt.parseInt(i16, std.mem.trim(u8, header_fields[3], " \t"), 10) catch return error.InvalidLexiconCsv;
    return .{
        .surface = header_fields[0],
        .lc = lc,
        .rc = rc,
        .word_cost = cost,
        .feature = feature,
    };
}

const SourceRow = struct {
    surface: []const u8,
    lc: u16,
    rc: u16,
    pos_id: u16,
    word_cost: i16,
    feature_off: u32,
    feature_len: u32,
    seq: u32,

    fn lessThan(_: void, a: SourceRow, b: SourceRow) bool {
        return switch (std.mem.order(u8, a.surface, b.surface)) {
            .lt => true,
            .gt => false,
            .eq => a.seq < b.seq,
        };
    }
};

/// Compiles one or more MeCab 12-column CSV sources (or `unk.def`) directly into
/// a self-validated standalone `MKZFST01` v2 dictionary image.
pub fn compileLexicon(
    allocator: Allocator,
    kind: Dictionary.Kind,
    right_count: u16,
    left_count: u16,
    pos_rules: *const PosIdRules,
    sources: []const CsvSource,
) ![]u8 {
    if (sources.len == 0 or right_count == 0 or left_count == 0) return error.InvalidLexiconCsv;

    const ordered_sources = try allocator.dupe(CsvSource, sources);
    defer allocator.free(ordered_sources);
    std.mem.sort(CsvSource, ordered_sources, {}, CsvSource.lessThan);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const str_alloc = arena.allocator();

    var rows: std.ArrayList(SourceRow) = .empty;
    defer rows.deinit(allocator);

    var feature_pool: std.ArrayList(u8) = .empty;
    defer feature_pool.deinit(allocator);
    var feature_intern: std.StringHashMapUnmanaged(u32) = .empty;
    defer feature_intern.deinit(allocator);

    var seq: u32 = 0;
    for (ordered_sources) |src| {
        var lines = std.mem.splitScalar(u8, stripBom(src.bytes), '\n');
        while (lines.next()) |raw_line| {
            const line = trimLine(raw_line);
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            const parsed = try parseLexiconLine(str_alloc, line);
            if (parsed.lc >= left_count or parsed.rc >= right_count) return error.InvalidContextId;

            const feat_off = if (feature_intern.get(parsed.feature)) |existing| existing else blk: {
                if (feature_pool.items.len > std.math.maxInt(u32) - parsed.feature.len - 1) return error.DictionaryTooLarge;
                const off: u32 = @intCast(feature_pool.items.len);
                try feature_pool.appendSlice(allocator, parsed.feature);
                try feature_pool.append(allocator, 0);
                const key_copy = try str_alloc.dupe(u8, parsed.feature);
                try feature_intern.put(allocator, key_copy, off);
                break :blk off;
            };

            if (seq == std.math.maxInt(u32)) return error.DictionaryTooLarge;
            try rows.append(allocator, .{
                .surface = parsed.surface,
                .lc = parsed.lc,
                .rc = parsed.rc,
                .pos_id = pos_rules.resolve(parsed.feature),
                .word_cost = parsed.word_cost,
                .feature_off = feat_off,
                .feature_len = @intCast(parsed.feature.len),
                .seq = seq,
            });
            seq += 1;
        }
    }

    if (rows.items.len == 0) return error.EmptyDictionary;
    std.mem.sort(SourceRow, rows.items, {}, SourceRow.lessThan);

    var keys: std.ArrayList(fst_builder.KeyOutput) = .empty;
    defer keys.deinit(allocator);

    var idx: usize = 0;
    while (idx < rows.items.len) {
        const surf = rows.items[idx].surface;
        const first_token = idx;
        var count: usize = 0;
        while (idx < rows.items.len and std.mem.eql(u8, rows.items[idx].surface, surf)) : (idx += 1) {
            count += 1;
        }
        if (count > 255) return error.TooManyHomographs;
        if (first_token >= (std.math.maxInt(u32) >> 8)) return error.DictionaryTooLarge;
        try keys.append(allocator, .{
            .key = surf,
            .output = (@as(u32, @intCast(first_token)) << 8) | @as(u32, @intCast(count)),
        });
    }

    const built = try fst_builder.buildFromSorted(allocator, keys.items);
    defer allocator.free(built.fst.bytes);
    try fst_validation.validate(
        allocator,
        built.fst.bytes,
        .{ .target = built.fst.root, .output = built.fst.output },
        @intCast(rows.items.len),
        built.visit_budget,
    );

    const root_cache = try fst_root_cache.build(allocator, built.fst);
    defer if (root_cache.len != 0) allocator.free(root_cache);

    const entries = try allocator.alloc(Entry, rows.items.len);
    defer allocator.free(entries);
    const pool_slice = feature_pool.items;
    for (rows.items, entries) |r, *dst| {
        dst.* = .{
            .lc = r.lc,
            .rc = r.rc,
            .pos_id = r.pos_id,
            .word_cost = r.word_cost,
            .feature = pool_slice[r.feature_off..][0..r.feature_len],
        };
    }

    const temp_dict: Dictionary = .{
        .allocator = allocator,
        .image = pool_slice,
        .darts = built.fst.bytes,
        .fst_root = built.fst.root,
        .fst_output = built.fst.output,
        .fst_hangul = root_cache,
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = entries,
        .kind = kind,
        .right_context_count = right_count,
        .left_context_count = left_count,
    };

    const encoded = try PreparedDictionary.encode(allocator, &temp_dict, built.visit_budget);
    errdefer allocator.free(encoded);
    var checked = try PreparedDictionary.initBorrowed(allocator, encoded);
    checked.deinit();
    return encoded;
}

/// Compiles an entire MeCab-ko source directory payload in memory and verifies
/// cross-asset compatibility (including `dicrc` space penalties against `matrix.bin`).
pub fn compileAll(allocator: Allocator, inputs: SourceInputs) !CompiledAssets {
    const char_bin = try compileCharBin(allocator, inputs.char_def, inputs.unk_def);
    errdefer allocator.free(char_bin);

    const matrix = try compileMatrixBin(allocator, inputs.matrix_def);
    errdefer allocator.free(matrix.bytes);

    if (inputs.dicrc.len != 0) {
        const penalty = extractDicrcValue(inputs.dicrc, "left-space-penalty-factor");
        var checked_costs = try Costs.initBorrowed(allocator, matrix.bytes, penalty);
        checked_costs.deinit();
    }

    var pos_rules = try PosIdRules.parse(allocator, inputs.pos_id_def);
    defer pos_rules.deinit();

    const unk_dic = try compileLexicon(
        allocator,
        .unknown,
        matrix.right_count,
        matrix.left_count,
        &pos_rules,
        &.{.{ .name = "unk.def", .bytes = inputs.unk_def }},
    );
    errdefer allocator.free(unk_dic);

    const sys_dic = try compileLexicon(
        allocator,
        .system,
        matrix.right_count,
        matrix.left_count,
        &pos_rules,
        inputs.csv_files,
    );
    errdefer allocator.free(sys_dic);

    return .{
        .sys_dic = sys_dic,
        .unk_dic = unk_dic,
        .char_bin = char_bin,
        .matrix_bin = matrix.bytes,
    };
}

fn extractDicrcValue(config: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, stripBom(config), '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#' or trimmed[0] == ';') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), key))
            return std.mem.trim(u8, line[eq + 1 ..], " \t\r");
    }
    return "";
}

// SPDX-License-Identifier: BSD-3-Clause
// Pure Zig CSV/TSV parser and validator for simple and MeCab-ko user dictionaries.
const std = @import("std");
const Allocator = std.mem.Allocator;
const korean_features = @import("korean_features.zig");
const profile_mod = @import("system_profile.zig");
const SystemProfile = profile_mod.SystemProfile;
const Jongseong = profile_mod.Jongseong;

pub const max_surface_bytes = 65535;
pub const Delimiter = enum {
    comma,
    tab,
    pub fn byte(self: Delimiter) u8 {
        return if (self == .comma) ',' else '\t';
    }
};

pub const ErrorReason = enum {
    none,
    invalid_utf8,
    unclosed_quote,
    unexpected_quote,
    invalid_column_count,
    empty_surface,
    invalid_surface,
    unknown_pos_tag,
    invalid_word_cost,
    invalid_context_id,
    invalid_jongseong,
    invalid_feature,
    invalid_decomposition,
    duplicate_entry,
    too_many_homographs,

    pub fn message(self: ErrorReason) []const u8 {
        return switch (self) {
            .none => "no error",
            .invalid_utf8 => "input is not valid UTF-8",
            .unclosed_quote => "unterminated quoted field",
            .unexpected_quote => "unescaped quote inside unquoted field",
            .invalid_column_count => "expected 1..4 simple columns or 12 MeCab-ko columns",
            .empty_surface => "surface form must not be empty",
            .invalid_surface => "surface exceeds 65535 bytes or contains control characters",
            .unknown_pos_tag => "POS tag does not exist in system dictionary profile",
            .invalid_word_cost => "word cost must be a signed 16-bit integer (-32768..32767)",
            .invalid_context_id => "left/right context ID is invalid or out of system bounds",
            .invalid_jongseong => "jongseong field must be T, F, or *",
            .invalid_feature => "malformed MeCab-ko feature columns",
            .invalid_decomposition => "malformed compound or inflection decomposition expression",
            .duplicate_entry => "exact duplicate user dictionary entry rejected by policy",
            .too_many_homographs => "more than 255 entries share the same surface form",
        };
    }
};

pub const Diagnostic = struct {
    line: usize = 0,
    column: usize = 0,
    reason: ErrorReason = .none,
};

pub const ParseConfig = struct {
    delimiter: Delimiter = .comma,
    allow_comments: bool = true,
    default_pos: []const u8 = "NNP",
    diagnostic: ?*Diagnostic = null,
};

pub const ParsedRow = struct {
    surface: []const u8,
    lc: u16,
    rc: u16,
    pos_id: u16,
    word_cost: i16,
    feature: []const u8,
    line: usize,
};

pub fn hasForbiddenTokenByte(b: u8) bool {
    return b == 0 or b == '\t' or b == '\r' or b == '\n';
}

pub fn validateSurface(surface: []const u8) !void {
    if (surface.len == 0) return error.EmptySurface;
    if (surface.len > max_surface_bytes) return error.SurfaceTooLong;
    if (!std.unicode.utf8ValidateSlice(surface)) return error.InvalidUtf8;
    for (surface) |b| {
        if (hasForbiddenTokenByte(b)) return error.InvalidSurface;
    }
}

pub fn validateFeatureSemantics(parsed: korean_features.Feature) !void {
    if (parsed.pos.len == 0 or parsed.semantic.len == 0 or
        parsed.type_text.len == 0 or parsed.start_pos.len == 0 or
        parsed.end_pos.len == 0 or parsed.expression.len == 0)
    {
        return error.InvalidFeature;
    }
    if (Jongseong.parse(parsed.jongseong) == null) return error.InvalidJongseong;
    if (parsed.kind == .other) return error.InvalidFeature;
    const is_star_expr = std.mem.eql(u8, parsed.expression, "*");
    if (parsed.kind == .plain and !is_star_expr) return error.InvalidDecomposition;
    if (parsed.kind != .plain and is_star_expr) return error.InvalidDecomposition;
}

/// Parses CSV/TSV bytes into arena-allocated ParsedRow records with line-level diagnostics.
pub fn parseDocument(
    arena: *std.heap.ArenaAllocator,
    profile: *const SystemProfile,
    raw_input: []const u8,
    config: ParseConfig,
) ![]ParsedRow {
    var parser = DocumentParser{
        .arena = arena,
        .profile = profile,
        .config = config,
        .text = raw_input,
    };
    return parser.parseAll();
}

const ContextSide = enum { left, right };

fn isCrLf(text: []const u8, pos: usize) bool {
    return pos + 1 < text.len and text[pos] == '\r' and text[pos + 1] == '\n';
}

fn locateInvalidUtf8(bytes: []const u8) struct { line: usize, column: usize } {
    var idx: usize = 0;
    var line: usize = 1;
    var col: usize = 1;
    while (idx < bytes.len) {
        const b = bytes[idx];
        if (b == '\n') {
            line += 1;
            col = 1;
            idx += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return .{ .line = line, .column = col };
        if (idx + seq_len > bytes.len) return .{ .line = line, .column = col };
        _ = std.unicode.utf8Decode(bytes[idx .. idx + seq_len]) catch return .{ .line = line, .column = col };
        idx += seq_len;
        col += 1;
    }
    return .{ .line = line, .column = col };
}

const DocumentParser = struct {
    arena: *std.heap.ArenaAllocator,
    profile: *const SystemProfile,
    config: ParseConfig,
    text: []const u8,
    cursor: usize = 0,
    line_no: usize = 1,

    fn fail(self: *const DocumentParser, line: usize, col: usize, reason: ErrorReason, err: anyerror) anyerror {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (self.config.diagnostic) |d| d.* = .{ .line = line, .column = col, .reason = reason };
        return err;
    }

    fn parseAll(self: *DocumentParser) ![]ParsedRow {
        if (self.config.diagnostic) |d| d.* = .{};
        if (std.mem.startsWith(u8, self.text, "\xEF\xBB\xBF")) self.text = self.text[3..];
        if (!std.unicode.utf8ValidateSlice(self.text)) {
            const loc = locateInvalidUtf8(self.text);
            return self.fail(loc.line, loc.column, .invalid_utf8, error.InvalidUtf8);
        }
        const a = self.arena.allocator();
        var rows: std.ArrayList(ParsedRow) = .empty;
        var fields_buf: std.ArrayList([]const u8) = .empty;

        while (self.cursor < self.text.len) {
            if (self.skipBlankOrComment()) continue;
            const start_line = self.line_no;
            fields_buf.clearRetainingCapacity();
            try self.readLogicalRecord(&fields_buf, start_line);
            const row = try self.buildRow(fields_buf.items, start_line);
            try rows.append(a, row);
        }
        return rows.items;
    }

    fn skipBlankOrComment(self: *DocumentParser) bool {
        const sep = self.config.delimiter.byte();
        var probe = self.cursor;
        while (probe < self.text.len and self.text[probe] != sep and (self.text[probe] == ' ' or self.text[probe] == '\t')) : (probe += 1) {}
        if (isCrLf(self.text, probe)) probe += 1;
        if (probe == self.text.len) {
            self.cursor = self.text.len;
            return true;
        }
        if (self.text[probe] == '\n') {
            self.cursor = probe + 1;
            self.line_no += 1;
            return true;
        }
        if (self.config.allow_comments and self.text[probe] == '#') {
            while (probe < self.text.len and self.text[probe] != '\n') : (probe += 1) {}
            self.cursor = if (probe < self.text.len) probe + 1 else self.text.len;
            if (probe < self.text.len) self.line_no += 1;
            return true;
        }
        return false;
    }

    fn readLogicalRecord(self: *DocumentParser, out: *std.ArrayList([]const u8), start_line: usize) !void {
        const a = self.arena.allocator();
        const sep = self.config.delimiter.byte();
        while (true) {
            const col_no = out.items.len + 1;
            if (self.cursor < self.text.len and self.text[self.cursor] == '"') {
                const val = self.readQuotedField() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.fail(start_line, col_no, .unclosed_quote, error.InvalidCsvQuote),
                };
                try out.append(a, val);
            } else {
                const start = self.cursor;
                while (self.cursor < self.text.len and
                    self.text[self.cursor] != sep and
                    self.text[self.cursor] != '\n' and
                    !isCrLf(self.text, self.cursor)) : (self.cursor += 1)
                {
                    if (self.text[self.cursor] == '"') return self.fail(start_line, col_no, .unexpected_quote, error.InvalidCsvQuote);
                }
                try out.append(a, self.text[start..self.cursor]);
            }
            if (self.cursor < self.text.len and self.text[self.cursor] == sep) {
                self.cursor += 1;
                continue;
            }
            if (isCrLf(self.text, self.cursor)) {
                self.cursor += 2;
                self.line_no += 1;
                return;
            }
            if (self.cursor < self.text.len and self.text[self.cursor] == '\n') {
                self.cursor += 1;
                self.line_no += 1;
                return;
            }
            if (self.cursor == self.text.len) return;
            return self.fail(start_line, col_no, .unexpected_quote, error.InvalidCsvQuote);
        }
    }

    fn readQuotedField(self: *DocumentParser) ![]const u8 {
        const a = self.arena.allocator();
        self.cursor += 1;
        var buf: std.ArrayList(u8) = .empty;
        while (self.cursor < self.text.len) {
            const b = self.text[self.cursor];
            self.cursor += 1;
            if (b == '\n') self.line_no += 1;
            if (b == '"') {
                if (self.cursor < self.text.len and self.text[self.cursor] == '"') {
                    self.cursor += 1;
                    try buf.append(a, '"');
                    continue;
                }
                return buf.items;
            }
            try buf.append(a, b);
        }
        return error.InvalidCsvQuote;
    }

    fn buildRow(self: *DocumentParser, cols: []const []const u8, line_no: usize) !ParsedRow {
        const surface = std.mem.trim(u8, cols[0], " \t");
        validateSurface(surface) catch |err| {
            const reason: ErrorReason = if (err == error.EmptySurface) .empty_surface else .invalid_surface;
            return self.fail(line_no, 1, reason, err);
        };
        if (cols.len >= 1 and cols.len <= 4) return self.buildSimpleRow(surface, cols, line_no);
        if (cols.len == 12) return self.buildMecab12Row(surface, cols, line_no);
        return self.fail(line_no, cols.len, .invalid_column_count, error.InvalidColumnCount);
    }

    fn buildSimpleRow(self: *DocumentParser, surface: []const u8, cols: []const []const u8, line_no: usize) !ParsedRow {
        const raw_pos = if (cols.len >= 2) std.mem.trim(u8, cols[1], " \t") else "";
        const pos = if (raw_pos.len != 0) raw_pos else self.config.default_pos;
        if (pos.len == 0) return self.fail(line_no, 2, .unknown_pos_tag, error.UnknownPosTag);
        const jong = profile_mod.inferJongseong(surface);
        const spec = self.profile.resolve(pos, "*", jong) orelse
            return self.fail(line_no, 2, .unknown_pos_tag, error.UnknownPosTag);

        const raw_cost = if (cols.len >= 3) std.mem.trim(u8, cols[2], " \t") else "";
        const cost: i16 = if (raw_cost.len == 0)
            self.profile.defaultWordCost(spec, surface)
        else
            std.fmt.parseInt(i16, raw_cost, 10) catch
                return self.fail(line_no, 3, .invalid_word_cost, error.InvalidWordCost);

        const raw_decomp = if (cols.len == 4) std.mem.trim(u8, cols[3], " \t") else "";
        const has_decomp = raw_decomp.len != 0 and !std.mem.eql(u8, raw_decomp, "*");
        const expr = if (has_decomp)
            normalizeSimpleDecomposition(self.arena.allocator(), raw_decomp) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail(line_no, 4, .invalid_decomposition, error.InvalidDecomposition),
            }
        else
            "*";
        const kind_str = if (has_decomp) "Compound" else "*";
        const feature_cols = [8][]const u8{ pos, "*", jong.symbol(), surface, kind_str, "*", "*", expr };
        const feature = encodeFeatureColumns(self.arena, surface, &feature_cols) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidDecomposition => return self.fail(line_no, 4, .invalid_decomposition, err),
            else => return self.fail(line_no, 4, .invalid_feature, err),
        };
        const query = profile_mod.FeatureQuery{ .pos = pos, .jongseong = jong, .kind_text = kind_str };
        return .{
            .surface = try self.arena.allocator().dupe(u8, surface),
            .lc = spec.lc,
            .rc = spec.rc,
            .pos_id = self.profile.resolvePosId(query),
            .word_cost = cost,
            .feature = feature,
            .line = line_no,
        };
    }

    fn buildMecab12Row(self: *DocumentParser, surface: []const u8, cols: []const []const u8, line_no: usize) !ParsedRow {
        const pos = std.mem.trim(u8, cols[4], " \t");
        if (pos.len == 0) return self.fail(line_no, 5, .unknown_pos_tag, error.UnknownPosTag);
        const semantic = normalizeOrStar(cols[5]);
        const jong_text = normalizeOrStar(cols[6]);
        const jong = Jongseong.parse(jong_text) orelse
            return self.fail(line_no, 7, .invalid_jongseong, error.InvalidJongseong);

        const feature_cols = [8][]const u8{
            pos,                      semantic,                 jong_text,                 normalizeOrStar(cols[7]),
            normalizeOrStar(cols[8]), normalizeOrStar(cols[9]), normalizeOrStar(cols[10]), normalizeOrStar(cols[11]),
        };
        const query = profile_mod.FeatureQuery{
            .pos = pos,
            .semantic = semantic,
            .jongseong = jong,
            .kind_text = feature_cols[4],
            .start_pos = feature_cols[5],
            .end_pos = feature_cols[6],
        };
        const resolved = self.profile.resolveContext(query);
        const lc = try self.resolveContextField(cols[1], resolved, .left, line_no);
        const rc = try self.resolveContextField(cols[2], resolved, .right, line_no);
        const cost_str = std.mem.trim(u8, cols[3], " \t");
        const word_cost: i16 = if (cost_str.len == 0) blk: {
            const spec = resolved orelse return self.fail(line_no, 5, .unknown_pos_tag, error.UnknownPosTag);
            break :blk self.profile.defaultWordCost(spec, surface);
        } else std.fmt.parseInt(i16, cost_str, 10) catch
            return self.fail(line_no, 4, .invalid_word_cost, error.InvalidWordCost);

        const feature = encodeFeatureColumns(self.arena, surface, &feature_cols) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidDecomposition => return self.fail(line_no, 12, .invalid_decomposition, err),
            else => return self.fail(line_no, 9, .invalid_feature, err),
        };
        return .{
            .surface = try self.arena.allocator().dupe(u8, surface),
            .lc = lc,
            .rc = rc,
            .pos_id = self.profile.resolvePosId(query),
            .word_cost = word_cost,
            .feature = feature,
            .line = line_no,
        };
    }

    fn resolveContextField(
        self: *const DocumentParser,
        raw: []const u8,
        resolved: ?profile_mod.ContextSpec,
        side: ContextSide,
        line_no: usize,
    ) !u16 {
        const col_no: usize = if (side == .left) 2 else 3;
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) {
            const spec = resolved orelse return self.fail(line_no, 5, .unknown_pos_tag, error.UnknownPosTag);
            return if (side == .left) spec.lc else spec.rc;
        }
        const limit = if (side == .left) self.profile.left_context_count else self.profile.right_context_count;
        const val = std.fmt.parseInt(u16, trimmed, 10) catch
            return self.fail(line_no, col_no, .invalid_context_id, error.InvalidContextId);
        if (val >= limit) return self.fail(line_no, col_no, .invalid_context_id, error.InvalidContextId);
        return val;
    }
};

fn normalizeOrStar(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    return if (trimmed.len == 0) "*" else trimmed;
}

fn isSimplePosTag(tag: []const u8) bool {
    if (tag.len < 2) return false;
    var seg_len: usize = 0;
    for (tag) |b| {
        if (b == '+') {
            if (seg_len < 2) return false;
            seg_len = 0;
            continue;
        }
        if (b < 'A' or b > 'Z') return false;
        seg_len += 1;
    }
    return seg_len >= 2;
}

pub fn normalizeSimpleDecomposition(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, raw, '+');
    var count: usize = 0;
    while (parts.next()) |piece| {
        const trimmed = std.mem.trim(u8, piece, " \t");
        if (trimmed.len == 0) return error.InvalidDecomposition;
        for (trimmed) |b| if (hasForbiddenTokenByte(b)) return error.InvalidDecomposition;
        if (count > 0) try out.append(a, '+');
        count += 1;
        if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |last_sl| {
            const head = trimmed[0..last_sl];
            const tail = trimmed[last_sl + 1 ..];
            if (head.len == 0 or tail.len == 0) return error.InvalidDecomposition;
            if (isSimplePosTag(tail)) {
                try out.appendSlice(a, head);
                try out.append(a, '/');
                try out.appendSlice(a, tail);
                try out.appendSlice(a, "/*");
            } else {
                const mid_sl = std.mem.lastIndexOfScalar(u8, head, '/') orelse return error.InvalidDecomposition;
                const form = head[0..mid_sl];
                const pos = head[mid_sl + 1 ..];
                if (form.len == 0 or !isSimplePosTag(pos)) return error.InvalidDecomposition;
                try out.appendSlice(a, trimmed);
            }
        } else {
            try out.appendSlice(a, trimmed);
            try out.appendSlice(a, "/NNG/*");
        }
    }
    if (count < 2) return error.InvalidDecomposition;
    return out.items;
}

pub fn encodeFeatureColumns(arena: *std.heap.ArenaAllocator, surface: []const u8, cols: *const [8][]const u8) ![]const u8 {
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (cols, 0..) |col, idx| {
        if (idx > 0) try out.append(a, ',');
        for (col) |b| if (hasForbiddenTokenByte(b)) return error.InvalidFeature;
        if (std.mem.indexOfAny(u8, col, ",\"") != null) {
            try out.append(a, '"');
            for (col) |b| {
                if (b == '"') try out.append(a, '"');
                try out.append(a, b);
            }
            try out.append(a, '"');
        } else {
            try out.appendSlice(a, col);
        }
    }
    const parsed = try korean_features.parse(arena, out.items);
    try validateFeatureSemantics(parsed);
    const morphemes = try korean_features.decompose(arena, parsed, surface, .{ .start = 0, .end = surface.len });
    if (parsed.kind == .compound) {
        for (morphemes) |m| if (m.form.len == 0) return error.InvalidDecomposition;
    }
    return out.items;
}

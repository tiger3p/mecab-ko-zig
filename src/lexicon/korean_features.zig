// SPDX-License-Identifier: BSD-3-Clause
// Korean dictionary feature parsing; independent of search-position graph policy.
// Decoded data belongs to the supplied arena. The caller resets/deinitializes the
// arena on failure; raw feature/input bytes are immutable borrows.
const std = @import("std");
const Span = @import("dictionary.zig").Span;
const Allocator = std.mem.Allocator;

pub const Kind = enum { plain, compound, inflect, preanalysis, other };
pub const Feature = struct {
    raw: []const u8,
    pos: []const u8,
    semantic: []const u8,
    jongseong: []const u8,
    reading: []const u8,
    kind: Kind,
    type_text: []const u8,
    start_pos: []const u8,
    end_pos: []const u8,
    expression: []const u8,
};
pub const Morpheme = struct {
    form: []const u8,
    pos: []const u8,
    semantic: []const u8,
    span: ?Span,
    parent_span: Span,
};
// Stateful CSV decoding owns only input/output positions, not allocated memory.
const CsvCursor = struct {
    raw: []const u8,
    decoded: []u8,
    input: usize = 0,
    output: usize = 0,

    fn quoted(self: *CsvCursor) !void {
        self.input += 1;
        while (self.input < self.raw.len) {
            const byte = self.raw[self.input];
            self.input += 1;
            if (byte == '"') {
                if (self.input == self.raw.len or self.raw[self.input] != '"') return;
                self.input += 1;
            }
            self.decoded[self.output] = byte;
            self.output += 1;
        }
        return error.InvalidFeatureCsv;
    }

    fn unquoted(self: *CsvCursor) !void {
        while (self.input < self.raw.len and self.raw[self.input] != ',') : (self.input += 1) {
            if (self.raw[self.input] == '"') return error.InvalidFeatureCsv;
            self.decoded[self.output] = self.raw[self.input];
            self.output += 1;
        }
    }

    fn field(self: *CsvCursor) ![]const u8 {
        const start = self.output;
        if (self.input < self.raw.len and self.raw[self.input] == '"') try self.quoted() else try self.unquoted();
        return self.decoded[start..self.output];
    }
};

// Decode exactly eight fields into one arena-owned allocation.
fn fields(a: Allocator, raw: []const u8) ![8][]const u8 {
    var cursor = CsvCursor{ .raw = raw, .decoded = try a.alloc(u8, raw.len) };
    var result: [8][]const u8 = undefined;
    for (&result, 0..) |*field, index| {
        field.* = try cursor.field();
        if (index < 7) {
            if (cursor.input == raw.len or raw[cursor.input] != ',') return error.InvalidFeatureCsv;
            cursor.input += 1;
        } else if (cursor.input != raw.len) return error.InvalidFeatureCsv;
    }
    return result;
}
pub fn parse(arena: *std.heap.ArenaAllocator, raw: []const u8) !Feature {
    const a = arena.allocator();
    const decoded = try fields(a, raw);
    return .{
        .raw = raw,
        .pos = decoded[0],
        .semantic = decoded[1],
        .jongseong = decoded[2],
        .reading = decoded[3],
        .kind = if (std.mem.eql(u8, decoded[4], "Compound"))
            .compound
        else if (std.mem.eql(u8, decoded[4], "Inflect"))
            .inflect
        else if (std.mem.eql(u8, decoded[4], "Preanalysis"))
            .preanalysis
        else if (std.mem.eql(u8, decoded[4], "*"))
            .plain
        else
            .other,
        .type_text = decoded[4],
        .start_pos = decoded[5],
        .end_pos = decoded[6],
        .expression = decoded[7],
    };
}
pub fn decompose(arena: *std.heap.ArenaAllocator, feature: Feature, input: []const u8, parent: Span) ![]const Morpheme {
    const a = arena.allocator();
    if ((feature.kind != .compound and feature.kind != .inflect and feature.kind != .preanalysis) or std.mem.eql(u8, feature.expression, "*")) return &.{};
    if (feature.expression.len == 0) return error.InvalidDecomposition;
    const count = std.mem.count(u8, feature.expression, "+") + 1;
    const result = try a.alloc(Morpheme, count);
    var parts = std.mem.splitScalar(u8, feature.expression, '+');
    for (result) |*part| part.* = try parseMorpheme(parts.next().?, parent);
    if (feature.kind == .compound) assignExactSpans(result, input[parent.start..parent.end], parent.start);
    return result;
}

fn parseMorpheme(value: []const u8, parent: Span) !Morpheme {
    const last = std.mem.lastIndexOfScalar(u8, value, '/') orelse return error.InvalidDecomposition;
    const middle = std.mem.lastIndexOfScalar(u8, value[0..last], '/') orelse return error.InvalidDecomposition;
    if (middle + 1 == last or last + 1 == value.len) return error.InvalidDecomposition;
    return .{ .form = value[0..middle], .pos = value[middle + 1 .. last], .semantic = value[last + 1 ..], .span = null, .parent_span = parent };
}

// Assign spans only when all forms concatenate to the exact original surface.
fn assignExactSpans(parts: []Morpheme, surface: []const u8, start: usize) void {
    var consumed: usize = 0;
    for (parts) |part| {
        if (!std.mem.startsWith(u8, surface[consumed..], part.form)) return;
        consumed += part.form.len;
    }
    if (consumed != surface.len) return;
    var position = start;
    for (parts) |*part| {
        if (part.form.len != 0) part.span = .{ .start = position, .end = position + part.form.len };
        position += part.form.len;
    }
}

// SPDX-License-Identifier: BSD-3-Clause
// Structured Korean dictionary features and a separate search-position graph.
const std = @import("std");
const core = @import("../analysis/one_best.zig");
const Span = @import("../lexicon/dictionary.zig").Span;
const Allocator = std.mem.Allocator;
pub const Mode = enum { none, discard, mixed };
const korean_features = @import("../lexicon/korean_features.zig");
pub const Kind = korean_features.Kind;
pub const Feature = korean_features.Feature;
pub const Morpheme = korean_features.Morpheme;
pub const Token = struct { source: core.Token, feature: Feature, morphemes: []const Morpheme };
pub const Term = struct {
    text: []const u8,
    pos: []const u8,
    span: ?Span,
    parent_span: Span,
    token_index: usize,
    part_index: ?usize,
    position: usize,
    position_increment: usize,
    position_length: usize,
};
pub const Result = struct {
    input: []const u8,
    tokens: []const Token,
    terms: []const Term,
    total_cost: i64,
    mode: Mode,
    position_count: usize,
    /// Copy a valid structured result, including a policy-filtered term view.
    pub fn snapshot(view: Result, a: Allocator) !OwnedResult {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const input = try owned.dupe(u8, view.input);
        const tokens = try owned.dupe(Token, view.tokens);
        for (tokens) |*token| {
            token.feature = try korean_features.parse(&arena, try owned.dupe(u8, token.feature.raw));
            token.source.entry.feature = token.feature.raw;
            token.morphemes = try korean_features.decompose(&arena, token.feature, input, token.source.span);
        }
        const terms = try owned.dupe(Term, view.terms);
        for (terms) |*term| {
            term.text = try owned.dupe(u8, term.text);
            term.pos = try owned.dupe(u8, term.pos);
        }
        return .{ .arena = arena, .value = .{ .input = input, .tokens = tokens, .terms = terms, .total_cost = view.total_cost, .mode = view.mode, .position_count = view.position_count } };
    }
};

/// Owns only graph emission state; decoded tokens remain immutable.
const GraphWriter = struct {
    terms: []Term,
    cursor: usize = 0,
    previous: ?usize = null,
    position: usize = 0,

    fn add(self: *GraphWriter, term: Term) void {
        self.terms[self.cursor] = term;
        self.terms[self.cursor].position_increment = if (self.previous) |p| term.position - p else term.position + 1;
        self.previous = term.position;
        self.cursor += 1;
    }

    fn appendToken(self: *GraphWriter, token: Token, index: usize, input: []const u8, mode: Mode) !void {
        const parts = token.morphemes;
        const width = if (mode == .none or parts.len == 0) 1 else parts.len;
        const next = std.math.add(usize, self.position, width) catch return error.PositionOverflow;
        if (mode != .discard or parts.len == 0) self.add(.{
            .text = input[token.source.span.start..token.source.span.end],
            .pos = token.feature.pos,
            .span = token.source.span,
            .parent_span = token.source.span,
            .token_index = index,
            .part_index = null,
            .position = self.position,
            .position_increment = 0,
            .position_length = width,
        });
        if (mode != .none) for (parts, 0..) |part, i| {
            if (part.form.len == 0) continue;
            self.add(.{
                .text = part.form,
                .pos = part.pos,
                .span = part.span,
                .parent_span = part.parent_span,
                .token_index = index,
                .part_index = i,
                .position = self.position + i,
                .position_increment = 0,
                .position_length = 1,
            });
        };
        self.position = next;
    }
};

fn emittedTerms(token: Token, mode: Mode) !usize {
    const parts = token.morphemes;
    var count: usize = if (mode != .discard or parts.len == 0) 1 else 0;
    if (mode != .none) for (parts) |part| {
        if (part.form.len != 0) count = std.math.add(usize, count, 1) catch return error.PositionOverflow;
    };
    return count;
}

/// Builds a separate layer from a valid Analyzer/OwnedAnalysis result. The source
/// input and raw features are borrowed; arena-backed decoded metadata is local.
pub const Worker = struct {
    arena: std.heap.ArenaAllocator,
    view: ?Result = null,
    pub fn init(a: Allocator) Worker {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }
    pub fn deinit(self: *Worker) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn reset(self: *Worker) void {
        self.view = null;
        _ = self.arena.reset(.retain_capacity);
    }
    pub fn build(self: *Worker, analysis: core.Result, mode: Mode) !Result {
        self.reset();
        errdefer self.reset();
        const a = self.arena.allocator();
        const tokens = try a.alloc(Token, analysis.tokens.len);
        var term_count: usize = 0;
        for (analysis.tokens, tokens) |source, *token| {
            const f = try korean_features.parse(&self.arena, source.entry.feature);
            const parts = try korean_features.decompose(&self.arena, f, analysis.input, source.span);
            token.* = .{ .source = source, .feature = f, .morphemes = parts };
            term_count = std.math.add(usize, term_count, try emittedTerms(token.*, mode)) catch return error.PositionOverflow;
        }
        const terms = try a.alloc(Term, term_count);
        var graph = GraphWriter{ .terms = terms };
        for (tokens, 0..) |token, index| try graph.appendToken(token, index, analysis.input, mode);
        self.view = .{ .input = analysis.input, .tokens = tokens, .terms = terms, .total_cost = analysis.total_cost, .mode = mode, .position_count = graph.position };
        return self.view.?;
    }
    pub fn result(self: *const Worker) !Result {
        return self.view orelse error.NoResult;
    }
    pub fn snapshot(self: *const Worker, a: Allocator) !OwnedResult {
        const view = try self.result();
        return view.snapshot(a);
    }
};
pub const OwnedResult = struct {
    arena: std.heap.ArenaAllocator,
    value: Result,
    pub fn deinit(self: *OwnedResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

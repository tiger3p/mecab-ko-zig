// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const t = std.testing;
const s = @import("../search/structured.zig");
const v = @import("../analysis/one_best.zig");
const Span = @import("../lexicon/dictionary.zig").Span;
const compound = "NNG,*,F,사과나무,Compound,*,*,사과/NNG/*+나무/NNG/*";
const inflect = "VV+EP,*,T,했,Inflect,VV,EP,하/VV/*+았/EP/*";
fn token(start: usize, end: usize, raw: []const u8) v.Token {
    return .{ .span = .{ .start = start, .end = end }, .rlength = end - start, .char_type = 1, .status = 0, .entry = .{ .lc = 1, .rc = 2, .pos_id = 3, .word_cost = -7, .feature = raw }, .cost = 123 };
}
fn input(text: []const u8, tokens: []const v.Token) v.Result {
    return .{ .input = text, .tokens = tokens, .total_cost = 99 };
}
const ExpectedTerm = struct {
    text: []const u8,
    position: usize,
    increment: usize,
    length: usize,
    span: ?Span,
    part: ?usize,
};
fn term(actual: s.Term, expected: ExpectedTerm) !void {
    try t.expectEqualStrings(expected.text, actual.text);
    try t.expectEqual(expected.position, actual.position);
    try t.expectEqual(expected.increment, actual.position_increment);
    try t.expectEqual(expected.length, actual.position_length);
    try t.expectEqualDeep(expected.span, actual.span);
    try t.expectEqual(expected.part, actual.part_index);
}

test "independent none discard mixed graph and exact original byte spans" {
    var worker = s.Worker.init(t.allocator);
    defer worker.deinit();
    const raw = input("사과나무는", &.{ token(0, 12, compound), token(12, 15, "JX,*,T,는,*,*,*,*") });
    const none = try worker.build(raw, .none);
    try t.expectEqual(@as(usize, 2), none.terms.len);
    try t.expectEqual(@as(usize, 2), none.position_count);
    try term(none.terms[0], .{ .text = "사과나무", .position = 0, .increment = 1, .length = 1, .span = .{ .start = 0, .end = 12 }, .part = null });
    try term(none.terms[1], .{ .text = "는", .position = 1, .increment = 1, .length = 1, .span = .{ .start = 12, .end = 15 }, .part = null });
    try t.expectEqual(@as(usize, 2), none.tokens[0].morphemes.len);
    const discard = try worker.build(raw, .discard);
    try t.expectEqual(@as(usize, 3), discard.terms.len);
    try term(discard.terms[0], .{ .text = "사과", .position = 0, .increment = 1, .length = 1, .span = .{ .start = 0, .end = 6 }, .part = 0 });
    try term(discard.terms[1], .{ .text = "나무", .position = 1, .increment = 1, .length = 1, .span = .{ .start = 6, .end = 12 }, .part = 1 });
    try term(discard.terms[2], .{ .text = "는", .position = 2, .increment = 1, .length = 1, .span = .{ .start = 12, .end = 15 }, .part = null });
    const mixed = try worker.build(raw, .mixed);
    try t.expectEqual(@as(usize, 4), mixed.terms.len);
    try t.expectEqual(@as(usize, 3), mixed.position_count);
    try term(mixed.terms[0], .{ .text = "사과나무", .position = 0, .increment = 1, .length = 2, .span = .{ .start = 0, .end = 12 }, .part = null });
    try term(mixed.terms[1], .{ .text = "사과", .position = 0, .increment = 0, .length = 1, .span = .{ .start = 0, .end = 6 }, .part = 0 });
    try term(mixed.terms[2], .{ .text = "나무", .position = 1, .increment = 1, .length = 1, .span = .{ .start = 6, .end = 12 }, .part = 1 });
    try term(mixed.terms[3], .{ .text = "는", .position = 2, .increment = 1, .length = 1, .span = .{ .start = 12, .end = 15 }, .part = null });
    try t.expectEqual(@as(i64, 99), mixed.total_cost);
    try t.expectEqualDeep(raw.tokens[0], mixed.tokens[0].source);
}

test "inflection preanalysis and unmatched compounds never fabricate child spans" {
    var worker = s.Worker.init(t.allocator);
    defer worker.deinit();
    const result = try worker.build(input("했", &.{token(0, 3, inflect)}), .mixed);
    try term(result.terms[0], .{ .text = "했", .position = 0, .increment = 1, .length = 2, .span = .{ .start = 0, .end = 3 }, .part = null });
    try term(result.terms[1], .{ .text = "하", .position = 0, .increment = 0, .length = 1, .span = null, .part = 0 });
    try term(result.terms[2], .{ .text = "았", .position = 1, .increment = 1, .length = 1, .span = null, .part = 1 });
    for (result.tokens[0].morphemes) |part| try t.expectEqualDeep(Span{ .start = 0, .end = 3 }, part.parent_span);
    for ([_][]const u8{ "NNG,*,F,ab,Preanalysis,*,*,a/NNG/*+b/NNG/*", "NNG,*,F,ab,Compound,*,*,a/NNG/*+x/NNG/*" }) |raw| {
        const r = try worker.build(input("ab", &.{token(0, 2, raw)}), .discard);
        for (r.terms) |part| try t.expectEqual(@as(?Span, null), part.span);
    }
    const emoji = try worker.build(input(" 🙂가 ", &.{token(1, 8, "NNG,*,F,*,Compound,*,*,🙂/SY/*+가/NNG/*")}), .discard);
    try term(emoji.terms[0], .{ .text = "🙂", .position = 0, .increment = 1, .length = 1, .span = .{ .start = 1, .end = 5 }, .part = 0 });
    try term(emoji.terms[1], .{ .text = "가", .position = 1, .increment = 1, .length = 1, .span = .{ .start = 5, .end = 8 }, .part = 1 });
}

test "eight CSV fields support quotes and slashes and preserve unknown types" {
    var worker = s.Worker.init(t.allocator);
    defer worker.deinit();
    const r = try worker.build(input("a/b", &.{token(0, 3, "NNG,\"x,y\",F,\"a\"\"b\",Compound,*,*,a/b/NNG/*")}), .discard);
    try t.expectEqualStrings("x,y", r.tokens[0].feature.semantic);
    try t.expectEqualStrings("a\"b", r.tokens[0].feature.reading);
    try t.expectEqualStrings("a/b", r.terms[0].text);
    const other = try worker.build(input("a", &.{token(0, 1, "X,,,,Custom,,,anything")}), .discard);
    try t.expectEqual(s.Kind.other, other.tokens[0].feature.kind);
    try t.expectEqualStrings("anything", other.tokens[0].feature.expression);
    try t.expectEqual(@as(usize, 0), other.tokens[0].morphemes.len);
    try t.expectEqual(@as(usize, 1), other.terms.len);
    const star = try worker.build(input("a", &.{token(0, 1, "NNG,*,F,*,Compound,*,*,*")}), .discard);
    try t.expectEqual(@as(usize, 0), star.tokens[0].morphemes.len);
}

test "upstream empty forms remain metadata and preserve leading middle trailing graph gaps" {
    var worker = s.Worker.init(t.allocator);
    defer worker.deinit();
    const r = try worker.build(input("ab", &.{token(0, 2, "NNG,*,F,ab,Compound,*,*,/NNG/*+a/NNG/*+/NNG/*+b/NNG/*+/NNG/*")}), .discard);
    try t.expectEqual(@as(usize, 5), r.tokens[0].morphemes.len);
    try t.expectEqual(@as(usize, 5), r.position_count);
    try t.expectEqual(@as(?Span, null), r.tokens[0].morphemes[0].span);
    try t.expectEqual(@as(usize, 2), r.terms.len);
    try term(r.terms[0], .{ .text = "a", .position = 1, .increment = 2, .length = 1, .span = .{ .start = 0, .end = 1 }, .part = 1 });
    try term(r.terms[1], .{ .text = "b", .position = 3, .increment = 2, .length = 1, .span = .{ .start = 1, .end = 2 }, .part = 3 });
    const empty = try worker.build(input("a", &.{token(0, 1, "NNG,*,F,a,Preanalysis,*,*,/NNG/*")}), .discard);
    try t.expectEqual(@as(usize, 0), empty.terms.len);
    try t.expectEqual(@as(usize, 1), empty.position_count);
    const mixed = try worker.build(input("a", &.{token(0, 1, "NNG,*,F,a,Preanalysis,*,*,/NNG/*+a/NNG/*")}), .mixed);
    try term(mixed.terms[0], .{ .text = "a", .position = 0, .increment = 1, .length = 2, .span = .{ .start = 0, .end = 1 }, .part = null });
    try term(mixed.terms[1], .{ .text = "a", .position = 1, .increment = 1, .length = 1, .span = null, .part = 1 });
}

test "partial parse failures clear results and early termination permits reuse" {
    var worker = s.Worker.init(t.allocator);
    defer worker.deinit();
    for ([_][]const u8{ "", "a,b,c", "a,b,c,d,e,f,g,h,i", "\"x,y,z", "a\"b,b,c,d,e,f,g,h", "\"a\"x,b,c,d,e,f,g,h" }) |bad| {
        try t.expectError(error.InvalidFeatureCsv, worker.build(input("aa", &.{ token(0, 1, "NNG,*,*,*,*,*,*,*"), token(1, 2, bad) }), .mixed));
        try t.expectError(error.NoResult, worker.result());
    }
    for ([_][]const u8{ "NNG,*,F,a,Compound,*,*,", "NNG,*,F,a,Compound,*,*,a/NNG", "NNG,*,F,a,Compound,*,*,a//*", "NNG,*,F,a,Compound,*,*,a/NNG/", "NNG,*,F,a,Compound,*,*,a/NNG/*+" }) |bad| {
        try t.expectError(error.InvalidDecomposition, worker.build(input("a", &.{token(0, 1, bad)}), .none));
        try t.expectError(error.NoResult, worker.result());
    }
    const r = try worker.build(input("사과나무", &.{token(0, 12, compound)}), .mixed);
    for (r.terms) |part| {
        try t.expectEqualStrings("사과나무", part.text);
        break;
    }
    worker.reset();
    try t.expectError(error.NoResult, worker.result());
    const empty = try worker.build(input("   ", &.{}), .mixed);
    try t.expectEqual(@as(usize, 0), empty.terms.len);
    try t.expectEqual(@as(usize, 0), empty.position_count);
}

fn allocations(a: std.mem.Allocator) !void {
    var worker = s.Worker.init(a);
    defer worker.deinit();
    _ = worker.build(input("사과나무했", &.{ token(0, 12, compound), token(12, 15, inflect) }), .mixed) catch |err| {
        try t.expectError(error.NoResult, worker.result());
        return err;
    };
    var owned = worker.snapshot(a) catch |err| {
        try t.expectEqualStrings("하", (try worker.result()).terms[4].text);
        return err;
    };
    defer owned.deinit();
    try t.expectEqualStrings("하", owned.value.terms[4].text);
}
test "all allocation failures clean up and a failed snapshot preserves borrowed state" {
    try t.checkAllAllocationFailures(t.allocator, allocations, .{});
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var worker = s.Worker.init(failing.allocator());
    defer worker.deinit();
    const raw = input("했", &.{token(0, 3, inflect)});
    try t.expectError(error.OutOfMemory, worker.build(raw, .mixed));
    try t.expectError(error.NoResult, worker.result());
    failing.fail_index = std.math.maxInt(usize);
    _ = try worker.build(raw, .mixed);
    var failed_clone = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, worker.snapshot(failed_clone.allocator()));
    try t.expectEqualStrings("하", (try worker.result()).terms[1].text);
}

test "owned structured result outlives input raw feature source and worker" {
    var worker = s.Worker.init(t.allocator);
    var text = "사과나무".*;
    var feature = compound.*;
    _ = try worker.build(input(&text, &.{token(0, 12, &feature)}), .mixed);
    var owned = try worker.snapshot(t.allocator);
    defer owned.deinit();
    _ = try worker.build(input("", &.{}), .none);
    var empty = try worker.snapshot(t.allocator);
    defer empty.deinit();
    worker.deinit();
    @memset(&text, 0);
    @memset(&feature, 0);
    try t.expectEqualStrings("사과나무", owned.value.input);
    try t.expectEqualStrings(compound, owned.value.tokens[0].source.entry.feature);
    try t.expectEqualStrings("사과", owned.value.tokens[0].morphemes[0].form);
    try t.expectEqualStrings("NNG", owned.value.terms[1].pos);
    try t.expectEqualStrings("나무", owned.value.terms[2].text);
    try t.expectEqual(@as(usize, 0), empty.value.terms.len);
}

fn concurrent(ok: *bool) void {
    var buffer: [65536]u8 = undefined;
    var allocator = std.heap.FixedBufferAllocator.init(&buffer);
    var worker = s.Worker.init(allocator.allocator());
    defer worker.deinit();
    for (0..25) |_| {
        const r = worker.build(input("사과나무", &.{token(0, 12, compound)}), .mixed) catch return;
        if (r.terms.len != 3 or r.terms[0].position_length != 2 or r.terms[1].position_increment != 0) return;
        if (worker.build(input("a", &.{token(0, 1, "invalid")}), .mixed)) |_| return else |err| if (err != error.InvalidFeatureCsv) return;
    }
    ok.* = true;
}
test "four workers share immutable source and independently recover after parsing errors" {
    var threads: [4]std.Thread = undefined;
    var ok: [4]bool = @splat(false);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (&threads, &ok) |*thread, *result| {
        thread.* = try std.Thread.spawn(.{}, concurrent, .{result});
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;
    for (ok) |result| try t.expect(result);
}

test "structured feature fields mode and term provenance preserve independent metadata" {
    var worker = s.Worker.init(t.allocator);
    defer worker.deinit();
    const raw = "NNG+NNP,\"class,tag\",F,\"a\"\"b\",Compound,NNG,NNP,a/NNG/left+b/NNP/right";
    const result = try worker.build(input("ab했", &.{ token(0, 2, raw), token(2, 5, inflect) }), .mixed);
    const expected = s.Feature{
        .raw = raw,
        .pos = "NNG+NNP",
        .semantic = "class,tag",
        .jongseong = "F",
        .reading = "a\"b",
        .kind = .compound,
        .type_text = "Compound",
        .start_pos = "NNG",
        .end_pos = "NNP",
        .expression = "a/NNG/left+b/NNP/right",
    };
    try t.expectEqualDeep(expected, result.tokens[0].feature);
    try t.expectEqual(s.Mode.mixed, result.mode);
    try t.expectEqual(@as(usize, 4), result.position_count);
    try t.expectEqualStrings("left", result.tokens[0].morphemes[0].semantic);
    try t.expectEqualStrings("right", result.tokens[0].morphemes[1].semantic);
    try t.expectEqualStrings("NNP", result.tokens[0].morphemes[1].pos);
    const token_indexes = [_]usize{ 0, 0, 0, 1, 1, 1 };
    const part_indexes = [_]?usize{ null, 0, 1, null, 0, 1 };
    try t.expectEqual(token_indexes.len, result.terms.len);
    for (result.terms, token_indexes, part_indexes) |actual, token_index, part_index| {
        try t.expectEqual(token_index, actual.token_index);
        try t.expectEqual(part_index, actual.part_index);
        const parent = if (token_index == 0) Span{ .start = 0, .end = 2 } else Span{ .start = 2, .end = 5 };
        try t.expectEqualDeep(parent, actual.parent_span);
    }
}

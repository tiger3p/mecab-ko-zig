// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const t = std.testing;
const s = @import("../search/structured.zig");
const f = @import("../search/filters.zig");
const v = @import("../analysis/one_best.zig");
const compound = "NNP,*,F,사과나무,Compound,*,*,사과/NNG/*+나무/NNG/*";
const inflect = "VV+EP,*,T,했,Inflect,VV,EP,하/VV/*+았/EP/*";
fn token(start: usize, end: usize, feature: []const u8) v.Token {
    return .{ .span = .{ .start = start, .end = end }, .rlength = end - start, .char_type = 1, .status = 0, .entry = .{ .lc = 1, .rc = 2, .pos_id = 3, .word_cost = -7, .feature = feature }, .cost = 123 };
}
fn input(text: []const u8, tokens: []const v.Token) v.Result {
    return .{ .input = text, .tokens = tokens, .total_cost = 99 };
}
fn term(actual: s.Term, text: []const u8, position: usize, increment: usize, length: usize) !void {
    try t.expectEqualStrings(text, actual.text);
    try t.expectEqual(position, actual.position);
    try t.expectEqual(increment, actual.position_increment);
    try t.expectEqual(length, actual.position_length);
}

test "default policy is identity and mixed parent and child arcs are filtered independently" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var worker = f.Worker.init(t.allocator);
    defer worker.deinit();
    const source = try structured.build(input("사과나무는", &.{ token(0, 12, compound), token(12, 15, "JX,*,T,는,*,*,*,*") }), .mixed);
    const identity = try worker.apply(source, .{});
    try t.expectEqualDeep(source, identity.analysis);
    try t.expectEqual(@as(usize, 0), identity.end_position_increment);
    try t.expectEqual(@as(usize, 15), identity.final_offset);
    const parents = try worker.apply(source, .{ .pos_keep = &.{ "NNP", "JX" } });
    try t.expectEqual(@as(usize, 2), parents.analysis.terms.len);
    try term(parents.analysis.terms[0], "사과나무", 0, 1, 2);
    try term(parents.analysis.terms[1], "는", 2, 2, 1);
    const children = try worker.apply(source, .{ .pos_stop = &.{"NNP"} });
    try t.expectEqual(@as(usize, 3), children.analysis.terms.len);
    try term(children.analysis.terms[0], "사과", 0, 1, 1);
    try term(children.analysis.terms[1], "나무", 1, 1, 1);
    try term(children.analysis.terms[2], "는", 2, 1, 1);
    try t.expectEqual(@as(usize, 4), source.terms.len);
    try t.expectEqual(@as(usize, 0), source.terms[1].position_increment);
    const only_parent = try worker.apply(source, .{ .pos_keep = &.{"NNP"} });
    try term(only_parent.analysis.terms[0], "사과나무", 0, 1, 2);
    try t.expectEqual(@as(usize, 3), only_parent.analysis.position_count);
    try t.expectEqual(@as(usize, 2), only_parent.end_position_increment);
}

test "exact and component POS matching keep raw tags and stop overrides keep" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var worker = f.Worker.init(t.allocator);
    defer worker.deinit();
    const source = try structured.build(input("했는", &.{ token(0, 3, inflect), token(3, 6, "JX,*,T,는,*,*,*,*") }), .mixed);
    const exact = try worker.apply(source, .{ .pos_stop = &.{"EP"} });
    try t.expectEqual(@as(usize, 3), exact.analysis.terms.len);
    try term(exact.analysis.terms[0], "했", 0, 1, 2);
    try term(exact.analysis.terms[1], "하", 0, 0, 1);
    try term(exact.analysis.terms[2], "는", 2, 2, 1);
    const component = try worker.apply(source, .{ .pos_stop = &.{"EP"}, .pos_match = .any_component });
    try t.expectEqual(@as(usize, 2), component.analysis.terms.len);
    try term(component.analysis.terms[0], "하", 0, 1, 1);
    try t.expectEqual(@as(?@import("../lexicon/dictionary.zig").Span, null), component.analysis.terms[0].span);
    try term(component.analysis.terms[1], "는", 2, 2, 1);
    const both = try worker.apply(source, .{ .pos_keep = &.{"VV"}, .pos_stop = &.{"EP"}, .pos_match = .any_component });
    try t.expectEqual(@as(usize, 1), both.analysis.terms.len);
    try term(both.analysis.terms[0], "하", 0, 1, 1);
    try t.expectEqual(@as(usize, 2), both.end_position_increment);
    const literal = try worker.apply(source, .{ .pos_stop = &.{ "E", "J", "vv" } });
    try t.expectEqual(@as(usize, 4), literal.analysis.terms.len);
    const whole = try worker.apply(source, .{ .pos_keep = &.{"VV+EP"}, .pos_match = .any_component });
    try t.expectEqual(@as(usize, 1), whole.analysis.terms.len);
    try t.expectEqualStrings("VV+EP", whole.analysis.terms[0].pos);
}

test "empty keep all removed and leading middle trailing positions stay explicit" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var worker = f.Worker.init(t.allocator);
    defer worker.deinit();
    const source = try structured.build(input(" ab ", &.{token(1, 3, "NNG,*,F,ab,Compound,*,*,/NNG/*+a/A/*+/NNG/*+b/B/*+/NNG/*")}), .discard);
    const both = try worker.apply(source, .{});
    try term(both.analysis.terms[0], "a", 1, 2, 1);
    try term(both.analysis.terms[1], "b", 3, 2, 1);
    try t.expectEqual(@as(usize, 1), both.end_position_increment);
    const last = try worker.apply(source, .{ .pos_keep = &.{"B"} });
    try term(last.analysis.terms[0], "b", 3, 4, 1);
    const first = try worker.apply(source, .{ .pos_keep = &.{"A"} });
    try t.expectEqual(@as(usize, 3), first.end_position_increment);
    const none = try worker.apply(source, .{ .pos_keep = &.{} });
    try t.expectEqual(@as(usize, 0), none.analysis.terms.len);
    try t.expectEqual(@as(usize, 5), none.analysis.position_count);
    try t.expectEqual(@as(usize, 5), none.end_position_increment);
    try t.expectEqual(@as(usize, 4), none.final_offset);
    const empty = try structured.build(input("   ", &.{}), .none);
    const filtered = try worker.apply(empty, .{});
    try t.expectEqual(@as(usize, 0), filtered.end_position_increment);
    try t.expectEqual(@as(usize, 3), filtered.final_offset);
}

test "punctuation is explicit POS policy with optional symbols and no text guessing" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var worker = f.Worker.init(t.allocator);
    defer worker.deinit();
    const source = try structured.build(input("a.!🙂c++", &.{ token(0, 1, "NNG,*,*,*,*,*,*,*"), token(1, 2, "SF,*,*,*,*,*,*,*"), token(2, 3, "SF+SS,*,*,*,*,*,*,*"), token(3, 7, "SY,*,*,*,*,*,*,*"), token(7, 10, "NNP,*,*,*,*,*,*,*") }), .none);
    const discard = try worker.apply(source, .{ .punctuation = .discard });
    try t.expectEqual(@as(usize, 3), discard.analysis.terms.len);
    try term(discard.analysis.terms[1], "🙂", 3, 3, 1);
    try term(discard.analysis.terms[2], "c++", 4, 1, 1);
    const symbols = try worker.apply(source, .{ .punctuation = .discard_and_symbols });
    try t.expectEqual(@as(usize, 2), symbols.analysis.terms.len);
    try term(symbols.analysis.terms[1], "c++", 4, 4, 1);
    const mixed = try structured.build(input("!", &.{token(0, 1, "SF+NNG,*,*,*,*,*,*,*")}), .none);
    try t.expectEqual(@as(usize, 1), (try worker.apply(mixed, .{ .punctuation = .discard })).analysis.terms.len);
}

test "dictionary reading rewrites only parent text and preserves every byte offset and arc" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var worker = f.Worker.init(t.allocator);
    defer worker.deinit();
    const source = try structured.build(input(" 漢字ABC했 ", &.{ token(1, 7, "NNP,*,T,한글독음,Compound,*,*,漢/NNG/*+字/NNG/*"), token(7, 10, "CUSTOM,*,*,에이비씨,*,*,*,*"), token(10, 13, inflect) }), .mixed);
    const result = try worker.apply(source, .{ .reading = .dictionary });
    try term(result.analysis.terms[0], "한글독음", 0, 1, 2);
    try term(result.analysis.terms[1], "漢", 0, 0, 1);
    try term(result.analysis.terms[2], "字", 1, 1, 1);
    try term(result.analysis.terms[3], "에이비씨", 2, 1, 1);
    try term(result.analysis.terms[5], "하", 3, 0, 1);
    for (source.terms, result.analysis.terms) |before, after| {
        try t.expectEqualDeep(before.span, after.span);
        try t.expectEqualDeep(before.parent_span, after.parent_span);
        try t.expectEqual(before.part_index, after.part_index);
        try t.expectEqual(before.position_length, after.position_length);
    }
    try t.expectEqualStrings("漢字", source.terms[0].text);
    try t.expectEqual(@as(usize, 14), result.final_offset);
    for ([_][]const u8{ "NNG,*,*,*,*,*,*,*", "NNG,*,*,,*,*,*,*" }) |raw| {
        const no_reading = try structured.build(input("x", &.{token(0, 1, raw)}), .none);
        try t.expectEqualStrings("x", (try worker.apply(no_reading, .{ .reading = .dictionary })).analysis.terms[0].text);
    }
}

test "invalid settings clear result and warmed term storage requires no further allocation" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    const source = try structured.build(input("했", &.{token(0, 3, inflect)}), .mixed);
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var worker = f.Worker.init(failing.allocator());
    defer worker.deinit();
    _ = try worker.apply(source, .{});
    const allocation_count = failing.alloc_index;
    failing.fail_index = allocation_count;
    failing.resize_fail_index = failing.resize_index;
    for (0..5) |_| {
        _ = try worker.apply(source, .{ .pos_stop = &.{"EP"} });
        _ = try worker.apply(source, .{});
    }
    try t.expectEqual(allocation_count, failing.alloc_index);
    for ([_][]const u8{ "", "NN G", "+NNG", "NNG+", "NNG++NNP", "\xff", "NNG\x00" }) |bad| {
        try t.expectError(error.InvalidPosTag, worker.apply(source, .{ .pos_stop = &.{bad} }));
        try t.expectError(error.NoResult, worker.result());
    }
    const r = try worker.apply(source, .{});
    for (r.analysis.terms) |part| {
        try t.expectEqualStrings("했", part.text);
        break;
    }
    worker.reset();
    try t.expectError(error.NoResult, worker.result());
}

fn allocations(a: std.mem.Allocator, source: s.Result) !void {
    var worker = f.Worker.init(a);
    defer worker.deinit();
    _ = worker.apply(source, .{ .reading = .dictionary }) catch |err| {
        try t.expectError(error.NoResult, worker.result());
        return err;
    };
    var owned = worker.snapshot(a) catch |err| {
        try t.expectEqualStrings("한자", (try worker.result()).analysis.terms[0].text);
        return err;
    };
    defer owned.deinit();
    try t.expectEqualStrings("한자", owned.value.analysis.terms[0].text);
}
test "all filter and snapshot allocation failures free memory and preserve specified state" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    const source = try structured.build(input("漢", &.{token(0, 3, "NNG,*,*,한자,Compound,*,*,a/NNG/*+b/NNG/*+c/NNG/*+d/NNG/*+e/NNG/*+f/NNG/*+g/NNG/*+h/NNG/*+i/NNG/*")}), .mixed);
    try t.checkAllAllocationFailures(t.allocator, allocations, .{source});
}

test "owned filtered output outlives configuration input structured worker and filter worker" {
    var text = "漢字".*;
    var feature = "NNG,*,*,한자,*,*,*,*".*;
    var structured = s.Worker.init(t.allocator);
    var worker = f.Worker.init(t.allocator);
    const source = try structured.build(input(&text, &.{token(0, 6, &feature)}), .none);
    var keep = "NNG".*;
    _ = try worker.apply(source, .{ .pos_keep = &.{&keep}, .reading = .dictionary });
    @memset(&keep, 0);
    var owned = try worker.snapshot(t.allocator);
    defer owned.deinit();
    worker.deinit();
    structured.deinit();
    @memset(&text, 0);
    @memset(&feature, 0);
    try t.expectEqualStrings("漢字", owned.value.analysis.input);
    try t.expectEqualStrings("한자", owned.value.analysis.terms[0].text);
    try t.expectEqualStrings("NNG", owned.value.analysis.terms[0].pos);
    try t.expectEqualStrings("한자", owned.value.analysis.tokens[0].feature.reading);
    try t.expectEqual(@as(usize, 6), owned.value.analysis.terms[0].span.?.end);
}

fn concurrent(source: s.Result, ok: *bool) void {
    var buffer: [32768]u8 = undefined;
    var allocator = std.heap.FixedBufferAllocator.init(&buffer);
    var worker = f.Worker.init(allocator.allocator());
    defer worker.deinit();
    for (0..30) |_| {
        const result = worker.apply(source, .{ .pos_stop = &.{"EP"}, .pos_match = .any_component }) catch return;
        if (result.analysis.terms.len != 1 or result.analysis.terms[0].position_increment != 1 or result.end_position_increment != 1) return;
        if (worker.apply(source, .{ .pos_keep = &.{""} })) |_| return else |err| if (err != error.InvalidPosTag) return;
    }
    ok.* = true;
}
test "four policy workers share a structured result without mutating its graph" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    const source = try structured.build(input("했", &.{token(0, 3, inflect)}), .mixed);
    var threads: [4]std.Thread = undefined;
    var ok: [4]bool = @splat(false);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (&threads, &ok) |*thread, *success| {
        thread.* = try std.Thread.spawn(.{}, concurrent, .{ source, success });
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;
    for (ok) |success| try t.expect(success);
    try t.expectEqual(@as(usize, 3), source.terms.len);
    try t.expectEqual(@as(usize, 0), source.terms[1].position_increment);
}

test "separate workers may chain policies while self alias fails before buffer mutation" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var first = f.Worker.init(t.allocator);
    defer first.deinit();
    var second = f.Worker.init(t.allocator);
    defer second.deinit();
    const source = try structured.build(input("사과나무는", &.{ token(0, 12, compound), token(12, 15, "JX,*,T,는,*,*,*,*") }), .mixed);
    const one = try first.apply(source, .{ .pos_stop = &.{"NNG"} });
    const two = try second.apply(one.analysis, .{ .pos_stop = &.{"JX"} });
    try t.expectEqual(@as(usize, 1), two.analysis.terms.len);
    try term(two.analysis.terms[0], "사과나무", 0, 1, 2);
    try t.expectEqual(@as(usize, 2), two.end_position_increment);
    try t.expectError(error.AliasedInput, first.apply(one.analysis, .{}));
    try t.expectError(error.NoResult, first.result());
    try t.expectEqual(@as(usize, 4), (try first.apply(source, .{})).analysis.terms.len);
}

test "all documented punctuation tags drop and invalid keep configuration fails too" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    var worker = f.Worker.init(t.allocator);
    defer worker.deinit();
    inline for (.{ "SF", "SP", "SS", "SSO", "SSC", "SE", "SO" }) |pos| {
        const source = try structured.build(input("!", &.{token(0, 1, pos ++ ",*,*,*,*,*,*,*")}), .none);
        const result = try worker.apply(source, .{ .punctuation = .discard });
        try t.expectEqual(@as(usize, 0), result.analysis.terms.len);
        try t.expectEqual(@as(usize, 1), result.end_position_increment);
    }
    const source = try structured.build(input("!", &.{token(0, 1, "*,*,*,*,*,*,*,*")}), .none);
    try t.expectEqual(@as(usize, 1), (try worker.apply(source, .{ .pos_keep = &.{"*"} })).analysis.terms.len);
    try t.expectError(error.InvalidPosTag, worker.apply(source, .{ .pos_keep = &.{""} }));
    try t.expectError(error.NoResult, worker.result());
}

test "cold filter allocation failure clears state and the same worker recovers" {
    var structured = s.Worker.init(t.allocator);
    defer structured.deinit();
    const source = try structured.build(input("했", &.{token(0, 3, inflect)}), .mixed);
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var worker = f.Worker.init(failing.allocator());
    defer worker.deinit();

    try t.expectError(error.OutOfMemory, worker.apply(source, .{}));
    try t.expectError(error.NoResult, worker.result());
    failing.fail_index = std.math.maxInt(usize);
    const recovered = try worker.apply(source, .{ .pos_stop = &.{"EP"}, .pos_match = .any_component });
    try t.expectEqual(@as(usize, 1), recovered.analysis.terms.len);
    try term(recovered.analysis.terms[0], "하", 0, 1, 1);
    try t.expectEqual(@as(usize, 1), recovered.end_position_increment);
    try t.expectEqual(@as(usize, 3), recovered.final_offset);
    try t.expectEqual(@as(usize, 3), source.terms.len);
    try t.expectEqual(@as(usize, 0), source.terms[1].position_increment);
}

// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const t = std.testing;
const f = @import("candidate_test_support.zig");
const d = @import("../lexicon/dictionary.zig");
const c = @import("../analysis/candidates.zig");
const v = @import("../analysis/one_best.zig");
const Costs = @import("../lexicon/costs.zig").Costs;
const Characters = @import("../lexicon/characters.zig").Characters;
const A = std.mem.Allocator;
const Assets = struct {
    system: d.Dictionary,
    unknown: d.Dictionary,
    chars: Characters,
    costs: Costs,
    fn init(a: A, keys: []const f.Key, penalties: []const u8) !Assets {
        const sys = try f.dictionary(t.allocator, 0, keys);
        defer t.allocator.free(sys);
        const unk = try f.dictionary(t.allocator, 2, &.{ .{ .text = "DEFAULT", .cost = 500 }, .{ .text = "SPACE", .cost = 500 }, .{ .text = "ALPHA", .cost = 500 }, .{ .text = "BETA", .cost = 500 } });
        defer t.allocator.free(unk);
        const cb = try f.chars(t.allocator);
        defer t.allocator.free(cb);
        for ("ABC") |byte| f.put(u32, cb, 132 + @as(usize, byte) * 4, f.info(4, 2, 2, true, false));
        for ([_]usize{ 0xac00, 0xb098 }) |scalar| f.put(u32, cb, 132 + scalar * 4, f.info(8, 3, 1, false, false));
        var matrix = f.matrix();
        f.put(i16, &matrix, 4, 5);
        var system = try d.Dictionary.init(a, sys);
        errdefer system.deinit();
        var unknown = try d.Dictionary.init(a, unk);
        errdefer unknown.deinit();
        var chars = try Characters.init(a, cb);
        errdefer chars.deinit();
        return .{ .system = system, .unknown = unknown, .chars = chars, .costs = try Costs.init(a, &matrix, penalties) };
    }
    fn deinit(self: *Assets) void {
        self.costs.deinit();
        self.chars.deinit();
        self.unknown.deinit();
        self.system.deinit();
    }
    fn model(self: *const Assets, a: A, users: []const *const d.Dictionary) !c.Model {
        return c.Model.init(a, &self.system, users, &self.unknown, &self.chars, &self.costs, 0);
    }
};

test "independent BOS/EOS costs, best segmentation and original byte spans" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A" }, .{ .text = "B", .pos = 42 }, .{ .text = "AB", .cost = 220 } }, "42,6000,0,9000");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const one = try analyzer.analyze(&model, "A");
    try t.expectEqual(@as(usize, 1), one.tokens.len);
    try t.expectEqual(@as(i64, 111), one.tokens[0].cost);
    try t.expectEqual(@as(i64, 107), one.total_cost);
    const split = try analyzer.analyze(&model, "AB");
    try t.expectEqual(@as(usize, 2), split.tokens.len);
    try t.expectEqual(@as(i64, 226), split.total_cost);
    const spaced = try analyzer.analyze(&model, " A  B ");
    try t.expectEqual(@as(usize, 2), spaced.tokens.len);
    try t.expectEqual(@as(i64, 6226), spaced.total_cost);
    for (spaced.tokens, [_]usize{ 1, 4 }, [_]usize{ 2, 3 }, [_]i64{ 111, 6230 }) |token, start, rlength, cost| {
        try t.expectEqual(start, token.span.start);
        try t.expectEqual(start + 1, token.span.end);
        try t.expectEqual(rlength, token.rlength);
        try t.expectEqual(cost, token.cost);
    }
    for ([_][]const u8{ "", " ", "     " }) |input| {
        const result = try analyzer.analyze(&model, input);
        try t.expectEqual(@as(usize, 0), result.tokens.len);
        try t.expectEqual(@as(i64, 5), result.total_cost);
    }
    var cheaper = try Assets.init(t.allocator, &.{ .{ .text = "A" }, .{ .text = "B" }, .{ .text = "AB", .cost = 218 } }, "");
    defer cheaper.deinit();
    var cheaper_model = try cheaper.model(t.allocator, &.{});
    defer cheaper_model.deinit();
    const joined = try analyzer.analyze(&cheaper_model, "AB");
    try t.expectEqual(@as(usize, 1), joined.tokens.len);
    try t.expectEqual(@as(i64, 225), joined.total_cost);
}

test "source-derived tie contract preserves token, predecessor, EOS and user order" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 }, .{ .text = "B", .pos = 42 }, .{ .text = "AB", .pos = 43, .cost = 219 } }, "");
    defer assets.deinit();
    const ub = try f.dictionary(t.allocator, 1, &.{.{ .text = "A", .pos = 45 }});
    defer t.allocator.free(ub);
    var user = try d.Dictionary.init(t.allocator, ub);
    defer user.deinit();
    var model = try assets.model(t.allocator, &.{&user});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const one = try analyzer.analyze(&model, "A");
    try t.expectEqual(@as(u16, 40), one.tokens[0].entry.pos_id);
    const split = try analyzer.analyze(&model, "AB");
    try t.expectEqual(@as(usize, 2), split.tokens.len);
    try t.expectEqual(@as(u16, 40), split.tokens[0].entry.pos_id);
    try t.expectEqual(@as(u16, 42), split.tokens[1].entry.pos_id);
    try t.expectEqual(@as(i64, 226), split.total_cost);
}

test "a locally cheaper predecessor can lose after a different context transition" {
    // A alternatives cost 111 and 106; rc 1 costs 7 to B, rc 2 costs 19.
    // B paths are 111+7+100=218 and 106+19+100=225; keeping just cheapest A is wrong.
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40, .rc = 1 }, .{ .text = "A", .pos = 41, .cost = 95, .rc = 2 }, .{ .text = "B", .pos = 42 } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const result = try analyzer.analyze(&model, "AB");
    try t.expectEqual(@as(usize, 2), result.tokens.len);
    try t.expectEqual(@as(u16, 40), result.tokens[0].entry.pos_id);
    try t.expectEqual(@as(i64, 218), result.tokens[1].cost);
    try t.expectEqual(@as(i64, 214), result.total_cost);
}

test "cumulative negative costs retain 64 bits and positive native ceiling rejects then reuses" {
    var negative = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "40,-1000000000");
    defer negative.deinit();
    var nm = try negative.model(t.allocator, &.{});
    defer nm.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const result = try analyzer.analyze(&nm, " A A A");
    try t.expectEqual(@as(i64, -2999999655), result.total_cost);
    var positive = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "40,1000000000");
    defer positive.deinit();
    var pm = try positive.model(t.allocator, &.{});
    defer pm.deinit();
    try t.expectEqual(@as(i64, 2000000226), (try analyzer.analyze(&pm, " A A")).total_cost);
    try t.expectError(error.PathCostLimitExceeded, analyzer.analyze(&pm, " A A A"));
    try t.expectError(error.NoResult, analyzer.result());
    try t.expectEqual(@as(usize, 0), analyzer.nodes.items.len);
    try t.expectEqual(@as(i64, 107), (try analyzer.analyze(&pm, "A")).total_cost);
    for ([_][]const u8{ "40,2147483536", "40,2147483537" }, [_]anyerror{ error.PathCostLimitExceeded, error.EdgeCostOutOfRange }) |factor, err| {
        var bounded = try Assets.init(t.allocator, &.{.{ .text = "A" }}, factor);
        defer bounded.deinit();
        var bm = try bounded.model(t.allocator, &.{});
        defer bm.deinit();
        try t.expectError(err, analyzer.analyze(&bm, " A"));
        try t.expectError(error.NoResult, analyzer.snapshot(t.allocator));
    }
}

test "UTF-8 spans, NUL and unknowns preserve original input; invalid input leaves no result" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "가" }, .{ .text = "나" } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const result = try analyzer.analyze(&model, " 가🙂나");
    try t.expectEqual(@as(usize, 3), result.tokens.len);
    for (result.tokens, [_]usize{ 1, 4, 8 }, [_]usize{ 4, 8, 11 }) |token, start, end| {
        try t.expectEqual(start, token.span.start);
        try t.expectEqual(end, token.span.end);
    }
    try t.expectEqual(@as(u8, 1), result.tokens[1].status);
    const nul = try analyzer.analyze(&model, "가\x00나");
    try t.expectEqual(@as(usize, 3), nul.tokens.len);
    try t.expectEqual(@as(usize, 4), nul.tokens[1].span.end);
    for ([_][]const u8{ "\xff", "\xef\xbf\xbf" }, [_]anyerror{ error.InvalidUtf8, error.UnsupportedScalar }) |input, err| {
        try t.expectError(err, analyzer.analyze(&model, input));
        try t.expectError(error.NoResult, analyzer.result());
    }
}

test "window policies cannot silently discard a suffix and long ASCII requests remain valid" {
    var assets = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const input = try t.allocator.alloc(u8, 65538);
    defer t.allocator.free(input);
    @memset(input, ' ');
    input[65535] = 'A';
    try t.expectError(error.CandidateLengthExceeded, analyzer.analyze(&model, input));
    @memset(input, 'A');
    @memcpy(input[65534..65538], "🙂");
    const emoji_end = try analyzer.analyze(&model, input);
    try t.expectEqual(@as(usize, 65535), emoji_end.tokens.len);
    try t.expectEqual(@as(usize, 65534), emoji_end.tokens[emoji_end.tokens.len - 1].span.start);
    try t.expectEqual(@as(usize, 65538), emoji_end.tokens[emoji_end.tokens.len - 1].span.end);
    @memset(input, 'A');
    const result = try analyzer.analyze(&model, input);
    try t.expectEqual(input.len, result.tokens.len);
    try t.expectEqual(@as(i64, @intCast(119 * input.len - 12)), result.total_cost);
}

fn allocationCycle(a: A, model: *const c.Model) !void {
    var analyzer = v.Worker.init(a);
    defer analyzer.deinit();
    _ = try analyzer.analyze(model, " A B A B");
    var owned = try analyzer.snapshot(a);
    defer owned.deinit();
    try t.expectEqual(@as(usize, 4), owned.value.tokens.len);
}
test "every request and snapshot allocation failure frees memory" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A" }, .{ .text = "B" } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    try t.checkAllAllocationFailures(t.allocator, allocationCycle, .{&model});
}

test "middle allocation failure clears result and workspace can retry; failed snapshot preserves result" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A" }, .{ .text = "B" } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var analyzer = v.Worker.init(failing.allocator());
    defer analyzer.deinit();
    try analyzer.end_heads.ensureTotalCapacityPrecise(failing.allocator(), 4);
    try analyzer.nodes.ensureTotalCapacityPrecise(failing.allocator(), 2);
    // Candidate storage is already sufficient: inject failure during lattice growth.
    try analyzer.candidates.entry_groups.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.predecessors.ensureTotalCapacityPrecise(failing.allocator(), 32);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, analyzer.analyze(&model, "AB"));
    try t.expectEqual(@as(usize, 0), analyzer.nodes.items.len);
    try t.expectError(error.NoResult, analyzer.result());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(i64, 226), (try analyzer.analyze(&model, "AB")).total_cost);
    var clone_failure = t.FailingAllocator.init(t.allocator, .{ .fail_index = 2 });
    try t.expectError(error.OutOfMemory, analyzer.snapshot(clone_failure.allocator()));
    try t.expectEqual(@as(i64, 226), (try analyzer.result()).total_cost);
}

test "owned analysis survives all input and immutable asset lifetimes including an empty result" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A" }, .{ .text = "B" } }, "");
    var model = try assets.model(t.allocator, &.{});
    var analyzer = v.Worker.init(t.allocator);
    var text = " AB ".*;
    _ = try analyzer.analyze(&model, &text);
    var owned = try analyzer.snapshot(t.allocator);
    defer owned.deinit();
    _ = try analyzer.analyze(&model, "");
    var empty = try analyzer.snapshot(t.allocator);
    defer empty.deinit();
    analyzer.deinit();
    model.deinit();
    assets.deinit();
    @memset(&text, 0);
    try t.expectEqualStrings(" AB ", owned.value.input);
    try t.expectEqualStrings("X", owned.value.tokens[0].entry.feature);
    try t.expectEqual(@as(i64, 226), owned.value.total_cost);
    try t.expectEqual(@as(usize, 0), empty.value.tokens.len);
    try t.expectEqual(@as(i64, 5), empty.value.total_cost);
}

fn concurrent(model: *const c.Model, ok: *bool) void {
    var buffer: [32768]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var analyzer = v.Worker.init(fixed.allocator());
    defer analyzer.deinit();
    for (0..20) |_| {
        const result = analyzer.analyze(model, " A B ") catch return;
        if (result.tokens.len != 2 or result.total_cost != 226) return;
        if (analyzer.analyze(model, "\xff")) |_| return else |err| if (err != error.InvalidUtf8) return;
    }
    ok.* = true;
}
test "four analyzers share immutable assets and recover independently after errors" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A" }, .{ .text = "B" } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var threads: [4]std.Thread = undefined;
    var ok: [4]bool = @splat(false);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (&threads, &ok) |*thread, *result| {
        thread.* = try std.Thread.spawn(.{}, concurrent, .{ &model, result });
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;
    for (ok) |result| try t.expect(result);
}

test "a cheaper grouped DEFAULT unknown beats known subwords when invocation allows it" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "가" }, .{ .text = "나" } }, "");
    defer assets.deinit();
    const cb = try f.chars(t.allocator);
    defer t.allocator.free(cb);
    var chars = try Characters.init(t.allocator, cb);
    defer chars.deinit();
    var model = try c.Model.init(t.allocator, &assets.system, &.{}, &assets.unknown, &chars, &assets.costs, 0);
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const result = try analyzer.analyze(&model, " 가🙂나");
    try t.expectEqual(@as(usize, 1), result.tokens.len);
    try t.expectEqual(@as(u8, 1), result.tokens[0].status);
    try t.expectEqual(@as(usize, 1), result.tokens[0].span.start);
    try t.expectEqual(@as(usize, 11), result.tokens[0].span.end);
    try t.expectEqual(@as(i64, 507), result.total_cost);
}

test "EOS transition can choose a higher-cost last token and enforces its own ceiling" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40, .cost = 95, .rc = 1 }, .{ .text = "A", .pos = 41, .cost = 100, .rc = 2 } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const result = try analyzer.analyze(&model, "A");
    try t.expectEqual(@as(u16, 41), result.tokens[0].entry.pos_id);
    try t.expectEqual(@as(i64, 111), result.tokens[0].cost);
    try t.expectEqual(@as(i64, 107), result.total_cost);
    var before = try Assets.init(t.allocator, &.{.{ .text = "A", .rc = 1 }}, "40,2147483522");
    defer before.deinit();
    var bm = try before.model(t.allocator, &.{});
    defer bm.deinit();
    try t.expectEqual(@as(i64, 2147483646), (try analyzer.analyze(&bm, " A")).total_cost);
    var boundary = try Assets.init(t.allocator, &.{.{ .text = "A", .rc = 1 }}, "40,2147483523");
    defer boundary.deinit();
    var cm = try boundary.model(t.allocator, &.{});
    defer cm.deinit();
    try t.expectError(error.PathCostLimitExceeded, analyzer.analyze(&cm, " A"));
    try t.expectError(error.NoResult, analyzer.result());
}

test "long trailing or all-space input has no overlong token and uses one EOS" {
    var assets = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const input = try t.allocator.alloc(u8, 70000);
    defer t.allocator.free(input);
    @memset(input, ' ');
    const empty = try analyzer.analyze(&model, input);
    try t.expectEqual(@as(usize, 0), empty.tokens.len);
    try t.expectEqual(@as(i64, 5), empty.total_cost);
    input[0] = 'A';
    const one = try analyzer.analyze(&model, input);
    try t.expectEqual(@as(usize, 1), one.tokens.len);
    try t.expectEqual(@as(i64, 107), one.total_cost);
    try t.expectEqual(@as(usize, 1), one.tokens[0].span.end);
    try t.expectEqual(@as(usize, 1), one.tokens[0].rlength);
}

test "frontier allocation failure invalidates result and worker retries" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 }, .{ .text = "B" } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var analyzer = v.Worker.init(failing.allocator());
    defer analyzer.deinit();
    try analyzer.end_heads.ensureTotalCapacityPrecise(failing.allocator(), 4);
    try analyzer.nodes.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.candidates.entry_groups.ensureTotalCapacityPrecise(failing.allocator(), 32);
    // All other state fits, but preparing the BOS frontier must allocate.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, analyzer.analyze(&model, "AB"));
    try t.expectEqual(@as(usize, 0), analyzer.predecessors.items.len);
    try t.expectEqual(@as(usize, 0), analyzer.nodes.items.len);
    try t.expectError(error.NoResult, analyzer.result());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const result = try analyzer.analyze(&model, "AB");
    try t.expectEqual(@as(i64, 226), result.total_cost);
    try t.expectEqual(@as(u16, 40), result.tokens[0].entry.pos_id);
}

test "endpoint ring wraps while homograph and long-word dead branches reuse nodes" {
    var assets = try Assets.init(t.allocator, &.{
        .{ .text = "A", .pos = 40 },
        .{ .text = "A", .pos = 41 },
        .{ .text = "AA", .pos = 43, .cost = 219 },
    }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const input = try t.allocator.alloc(u8, 131073);
    defer t.allocator.free(input);
    @memset(input, 'A');
    for ([_]usize{ 65535, 65536, 65537, input.len }) |length| {
        const result = try analyzer.analyze(&model, input[0..length]);
        try t.expectEqual(length, result.tokens.len);
        try t.expectEqual(@as(i64, @intCast(119 * length - 12)), result.total_cost);
        for (result.tokens, 0..) |token, i| {
            try t.expectEqual(i, token.span.start);
            try t.expectEqual(i + 1, token.span.end);
            try t.expectEqual(@as(u16, 40), token.entry.pos_id);
        }
        try t.expectEqual(@as(usize, 65536), analyzer.end_heads.items.len);
        // The old lattice retains about three candidates per byte. Only the
        // selected ancestry plus pending alternatives should remain allocated.
        try t.expect(analyzer.nodes.items.len < length + 32);
    }
}

test "maximum candidate distance crosses a released ring slot and trailing spaces retain EOS" {
    var assets = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const input = try t.allocator.alloc(u8, 140000);
    defer t.allocator.free(input);
    @memset(input, ' ');
    input[0] = 'A';
    input[65535] = 'A';
    input[65536] = 'A';
    const result = try analyzer.analyze(&model, input);
    try t.expectEqual(@as(usize, 3), result.tokens.len);
    try t.expectEqual(@as(i64, 345), result.total_cost);
    try t.expectEqual(@as(usize, 65535), result.tokens[1].rlength);
    try t.expectEqual(@as(usize, 65535), result.tokens[1].span.start);
    try t.expectEqual(@as(usize, 65537), result.tokens[2].span.end);
    try t.expectEqual(@as(usize, 65536), analyzer.end_heads.items.len);
    // A too-long leading gap must still fail, then the same worker can restart.
    input[65535] = ' ';
    try t.expectError(error.CandidateLengthExceeded, analyzer.analyze(&model, input));
    try t.expectError(error.NoResult, analyzer.result());
    try t.expectEqual(@as(i64, 107), (try analyzer.analyze(&model, "A")).total_cost);
}

test "allocation failure after dead-branch reuse resets references and retries" {
    var assets = try Assets.init(t.allocator, &.{
        .{ .text = "A", .pos = 40 },
        .{ .text = "A", .pos = 41 },
        .{ .text = "AA", .pos = 43, .cost = 219 },
    }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var analyzer = v.Worker.init(failing.allocator());
    defer analyzer.deinit();
    try analyzer.end_heads.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.nodes.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.candidates.entry_groups.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.predecessors.ensureTotalCapacityPrecise(failing.allocator(), 32);
    // All forward state fits; the first Token allocation fails after dead
    // alternatives have been released and their slots reused several times.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, analyzer.analyze(&model, "AAAAAAAAAAAAAAAA"));
    try t.expectEqual(@as(usize, 0), analyzer.nodes.items.len);
    try t.expectError(error.NoResult, analyzer.result());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const result = try analyzer.analyze(&model, "AAAAAAAAAAAAAAAA");
    try t.expectEqual(@as(usize, 16), result.tokens.len);
    try t.expectEqual(@as(i64, 1892), result.total_cost);
    for (result.tokens) |token| try t.expectEqual(@as(u16, 40), token.entry.pos_id);
}

test "output growth failure after a retained result invalidates views and preserves owned copies" {
    var assets = try Assets.init(t.allocator, &.{
        .{ .text = "A", .pos = 40 },
        .{ .text = "A", .pos = 41 },
        .{ .text = "AA", .pos = 43, .cost = 219 },
    }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var analyzer = v.Worker.init(failing.allocator());
    defer analyzer.deinit();
    try analyzer.end_heads.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.nodes.ensureTotalCapacityPrecise(failing.allocator(), 128);
    try analyzer.candidates.entry_groups.ensureTotalCapacityPrecise(failing.allocator(), 128);
    try analyzer.predecessors.ensureTotalCapacityPrecise(failing.allocator(), 128);
    _ = try analyzer.analyze(&model, "A");
    var owned = try analyzer.snapshot(t.allocator);
    defer owned.deinit();
    // Forward state fits. Only the existing Token allocation must grow.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, analyzer.analyze(&model, "AAAAAAAAAAAAAAAA"));
    try t.expectError(error.NoResult, analyzer.result());
    try t.expectEqual(@as(usize, 0), analyzer.tokens.items.len);
    try t.expectEqual(@as(usize, 1), owned.value.tokens.len);
    try t.expectEqual(@as(i64, 107), owned.value.total_cost);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const result = try analyzer.analyze(&model, "AAAAAAAAAAAAAAAA");
    try t.expectEqual(@as(usize, 16), result.tokens.len);
    try t.expectEqual(@as(i64, 1892), result.total_cost);
    for (result.tokens, 0..) |token, i| {
        try t.expectEqual(i, token.span.start);
        try t.expectEqual(i + 1, token.span.end);
        try t.expectEqual(@as(i64, 111) + @as(i64, @intCast(i)) * 119, token.cost);
        try t.expectEqual(@as(u16, 40), token.entry.pos_id);
    }
}

test "empty expansion releases its converted frontier while a longer future endpoint survives" {
    var assets = try Assets.init(t.allocator, &.{
        .{ .text = "A", .pos = 40 },
        .{ .text = "A  ", .pos = 42 },
    }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const result = try analyzer.analyze(&model, "A  ");
    try t.expectEqual(@as(usize, 1), result.tokens.len);
    try t.expectEqual(@as(usize, 0), result.tokens[0].span.start);
    try t.expectEqual(@as(usize, 3), result.tokens[0].span.end);
    try t.expectEqual(@as(u16, 42), result.tokens[0].entry.pos_id);
    try t.expectEqual(@as(i64, 111), result.tokens[0].cost);
    try t.expectEqual(@as(i64, 107), result.total_cost);
    for ([_][]const u8{ "", "   ", "A", "A   " }) |input| {
        const again = try analyzer.analyze(&model, input);
        try t.expectEqual(@as(usize, if (input.len == 0 or input[0] == ' ') 0 else 1), again.tokens.len);
        try t.expectEqual(@as(i64, if (again.tokens.len == 0) 5 else 107), again.total_cost);
    }
}

test "partial endpoint link conversion OOM invalidates result and retry rebuilds pending links" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 } }, "");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var analyzer = v.Worker.init(failing.allocator());
    defer analyzer.deinit();
    try analyzer.end_heads.ensureTotalCapacityPrecise(failing.allocator(), 4);
    try analyzer.nodes.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.candidates.entry_groups.ensureTotalCapacityPrecise(failing.allocator(), 32);
    try analyzer.predecessors.ensureTotalCapacityPrecise(failing.allocator(), 1);
    // BOS fits. Final frontier converts its first member, then growth fails.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, analyzer.analyze(&model, "A"));
    try t.expectError(error.NoResult, analyzer.result());
    try t.expectEqual(@as(usize, 0), analyzer.nodes.items.len);
    try t.expectEqual(@as(usize, 0), analyzer.predecessors.items.len);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    const result = try analyzer.analyze(&model, "A");
    try t.expectEqual(@as(usize, 1), result.tokens.len);
    try t.expectEqual(@as(u16, 40), result.tokens[0].entry.pos_id);
    try t.expectEqual(@as(i64, 107), result.total_cost);
}

test "wide analysis extends cumulative ceiling while preserving default failure and ties" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 } }, "40,1000000000,41,1000000000");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    try t.expectError(error.PathCostLimitExceeded, analyzer.analyze(&model, " A A A"));
    const result = try analyzer.analyzeWide(&model, " A A A");
    try t.expectEqual(@as(i64, 3000000345), result.total_cost);
    try t.expectEqual(@as(usize, 3), result.tokens.len);
    for (result.tokens, [_]i64{ 1000000111, 2000000230, 3000000349 }, [_]usize{ 1, 3, 5 }) |token, cost, start| {
        try t.expectEqual(cost, token.cost);
        try t.expectEqual(start, token.span.start);
        try t.expectEqual(start + 1, token.span.end);
        try t.expectEqual(@as(usize, 2), token.rlength);
        try t.expectEqual(@as(u16, 40), token.entry.pos_id);
        try t.expectEqualStrings("X", token.entry.feature);
    }
    var owned = try analyzer.snapshot(t.allocator);
    defer owned.deinit();
    try t.expectError(error.PathCostLimitExceeded, analyzer.analyze(&model, " A A A"));
    try t.expectError(error.NoResult, analyzer.result());
    try t.expectEqual(@as(i64, 3000000345), owned.value.total_cost);
    try t.expectEqualStrings("X", owned.value.tokens[2].entry.feature);
    try t.expectEqual(@as(i64, 107), (try analyzer.analyzeWide(&model, "A")).total_cost);
    try t.expectEqual(@as(i64, 107), (try analyzer.analyze(&model, "A")).total_cost);
    try t.expectError(error.InvalidUtf8, analyzer.analyzeWide(&model, "\xff"));
    try t.expectError(error.NoResult, analyzer.result());
}

test "wide mode includes native token and EOS boundaries but retains i32 edge errors" {
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    var token = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "40,2147483536");
    defer token.deinit();
    var tm = try token.model(t.allocator, &.{});
    defer tm.deinit();
    const tr = try analyzer.analyzeWide(&tm, " A");
    try t.expectEqual(@as(i64, 2147483647), tr.tokens[0].cost);
    try t.expectEqual(@as(i64, 2147483643), tr.total_cost);
    var eos = try Assets.init(t.allocator, &.{.{ .text = "A", .rc = 1 }}, "40,2147483523");
    defer eos.deinit();
    var em = try eos.model(t.allocator, &.{});
    defer em.deinit();
    try t.expectEqual(@as(i64, 2147483647), (try analyzer.analyzeWide(&em, " A")).total_cost);
    try t.expectError(error.PathCostLimitExceeded, analyzer.analyze(&em, " A"));
    var edge = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "40,2147483537");
    defer edge.deinit();
    var bm = try edge.model(t.allocator, &.{});
    defer bm.deinit();
    try t.expectError(error.EdgeCostOutOfRange, analyzer.analyzeWide(&bm, " A"));
    try t.expectError(error.NoResult, analyzer.result());
}

fn wideAllocationCycle(a: A, model: *const c.Model) !void {
    var analyzer = v.Worker.init(a);
    defer analyzer.deinit();
    _ = try analyzer.analyzeWide(model, " A A A");
    var owned = try analyzer.snapshot(a);
    defer owned.deinit();
    try t.expectEqual(@as(i64, 3000000345), owned.value.total_cost);
}

test "wide request and snapshot allocation failures preserve cleanup and retry" {
    var assets = try Assets.init(t.allocator, &.{.{ .text = "A" }}, "40,1000000000");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    try t.checkAllAllocationFailures(t.allocator, wideAllocationCycle, .{&model});
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var analyzer = v.Worker.init(failing.allocator());
    defer analyzer.deinit();
    try t.expectError(error.OutOfMemory, analyzer.analyzeWide(&model, " A A A"));
    try t.expectError(error.NoResult, analyzer.result());
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(i64, 3000000345), (try analyzer.analyzeWide(&model, " A A A")).total_cost);
}

test "wide and native preserve every token field below the native ceiling" {
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 }, .{ .text = "B", .pos = 42 }, .{ .text = "AB", .cost = 219 }, .{ .text = "가" } }, "40,-1000000000,41,-1000000000");
    defer assets.deinit();
    var model = try assets.model(t.allocator, &.{});
    defer model.deinit();
    var native = v.Worker.init(t.allocator);
    defer native.deinit();
    var wide = v.Worker.init(t.allocator);
    defer wide.deinit();
    for ([_][]const u8{ "", "   ", "AB", " A B A B ", " A A A", "가🙂AB", "A\x00B", " AB " }) |input| {
        const expected = try native.analyze(&model, input);
        const actual = try wide.analyzeWide(&model, input);
        try t.expectEqual(expected.total_cost, actual.total_cost);
        try t.expectEqual(expected.tokens.len, actual.tokens.len);
        for (expected.tokens, actual.tokens) |a, b| try t.expect(std.meta.eql(a, b));
    }
}

fn mappedAnalysisCycle(a: A, model: *const c.Model) !void {
    var analyzer = v.Worker.init(a);
    defer analyzer.deinit();
    const result = try analyzer.analyze(model, " AB ");
    try t.expectEqual(@as(i64, 226), result.total_cost);
    var owned = try analyzer.snapshot(a);
    defer owned.deinit();
    try t.expectEqual(@as(usize, 2), owned.value.tokens.len);
}

test "mapped system unknown and mixed users preserve public candidates costs and lifetimes" {
    const p = @import("../lexicon/prepared_dictionary.zig");
    var assets = try Assets.init(t.allocator, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 }, .{ .text = "B", .pos = 42 }, .{ .text = "AB", .cost = 219 } }, "");
    defer assets.deinit();
    const sys_bytes = try p.encode(t.allocator, &assets.system, 65536);
    defer t.allocator.free(sys_bytes);
    const unk_bytes = try p.encode(t.allocator, &assets.unknown, 65536);
    defer t.allocator.free(unk_bytes);
    var sys_check = try p.initBorrowed(t.allocator, sys_bytes);
    defer sys_check.deinit();
    var unk_check = try p.initBorrowed(t.allocator, unk_bytes);
    defer unk_check.deinit();
    var system = try p.initMappedTrustedBorrowed(t.failing_allocator, sys_bytes);
    defer system.deinit();
    var unknown = try p.initMappedTrustedBorrowed(t.failing_allocator, unk_bytes);
    defer unknown.deinit();
    const user_raw = try f.dictionary(t.allocator, 1, &.{ .{ .text = "A", .pos = 45 }, .{ .text = "B", .pos = 46 } });
    defer t.allocator.free(user_raw);
    var user = try d.Dictionary.init(t.allocator, user_raw);
    defer user.deinit();
    const user_bytes = try p.encode(t.allocator, &user, 65536);
    defer t.allocator.free(user_bytes);
    var user_check = try p.initBorrowed(t.allocator, user_bytes);
    defer user_check.deinit();
    var mapped_user = try p.initMappedTrustedBorrowed(t.failing_allocator, user_bytes);
    defer mapped_user.deinit();
    var model = try c.Model.init(t.allocator, &system, &.{ &user, &mapped_user }, &unknown, &assets.chars, &assets.costs, 0);
    defer model.deinit();
    var original = try assets.model(t.allocator, &.{ &user, &user });
    defer original.deinit();
    var candidates = c.Worker.init(t.allocator);
    defer candidates.deinit();
    try candidates.begin(&model, "AB");
    const groups = try candidates.lookupLatticeGroups(0);
    try t.expectEqual(@as(usize, 4), groups.len);
    try t.expectEqual(@as(u16, 40), groups[0].entries[0].pos_id);
    try t.expectEqual(@as(u16, 41), groups[0].entries[1].pos_id);
    try t.expectEqual(@as(u16, 45), groups[2].entries[0].pos_id);
    try t.expectEqual(@as(u16, 45), groups[3].entries[0].pos_id);
    const records = try candidates.lookupLattice(0);
    try t.expectEqual(@as(usize, 5), records.len);
    try t.expectEqual(@as(u16, 40), records[0].entry.pos_id);
    var actual = v.Worker.init(t.allocator);
    defer actual.deinit();
    var expected = v.Worker.init(t.allocator);
    defer expected.deinit();
    for ([_][]const u8{ "", "  ", "A", " AB ", " A B A B ", "ABC", "A🙂B", "A\x00B" }) |input| {
        const baseline = try expected.analyze(&original, input);
        const result = try actual.analyze(&model, input);
        try t.expectEqual(baseline.total_cost, result.total_cost);
        try t.expectEqual(baseline.tokens.len, result.tokens.len);
        for (baseline.tokens, result.tokens) |a, b| {
            try t.expectEqual(a.span, b.span);
            try t.expectEqual(a.cost, b.cost);
            try t.expectEqual(a.rlength, b.rlength);
            try t.expectEqual(a.entry.pos_id, b.entry.pos_id);
            try t.expectEqualStrings(a.entry.feature, b.entry.feature);
        }
    }
    try t.checkAllAllocationFailures(t.allocator, mappedAnalysisCycle, .{&model});
    try t.checkAllAllocationFailures(t.allocator, mappedCandidateCycle, .{&model});
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var retry = c.Worker.init(failing.allocator());
    defer retry.deinit();
    try retry.begin(&model, "AB");
    try t.expectError(error.OutOfMemory, retry.lookupLatticeGroups(0));
    try t.expectError(error.NoResult, retry.snapshot(t.allocator));
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(usize, 5), (try retry.lookup(0)).len);
    const result = try actual.analyzeWide(&model, " AB ");
    try t.expectEqual(@as(i64, 226), result.total_cost);
    var owned = try actual.snapshot(t.allocator);
    defer owned.deinit();
    try t.expectError(error.InvalidUtf8, actual.analyze(&model, "\xff"));
    try t.expectError(error.NoResult, actual.result());
    try t.expectEqualStrings("X", owned.value.tokens[0].entry.feature);
    try t.expectEqual(@as(i64, 226), (try actual.analyze(&model, " AB ")).total_cost);
}

fn mappedCandidateCycle(a: A, model: *const c.Model) !void {
    var worker = c.Worker.init(a);
    defer worker.deinit();
    try worker.begin(model, "AB");
    const groups = try worker.lookupLatticeGroups(0);
    try t.expectEqual(@as(usize, 4), groups.len);
    try t.expectEqual(@as(u16, 40), groups[0].entries[0].pos_id);
    try t.expectEqual(@as(u16, 45), groups[3].entries[0].pos_id);
    try t.expectEqual(@as(usize, 5), (try worker.lookupLattice(0)).len);
    const result = try worker.lookup(0);
    try t.expectEqual(@as(usize, 5), result.len);
    for (result, [_]u16{ 45, 45, 40, 41, 40 }) |candidate, pos| try t.expectEqual(pos, candidate.entry.pos_id);
    var owned = try worker.snapshot(a);
    defer owned.deinit();
    try worker.begin(model, "B");
    try t.expectEqualStrings("X", owned.matches[0].entry.feature);
}

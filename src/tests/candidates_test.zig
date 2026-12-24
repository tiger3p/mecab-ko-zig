// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const t = std.testing;
const f = @import("candidate_test_support.zig");
const d = @import("../lexicon/dictionary.zig");
const c = @import("../analysis/candidates.zig");
const Costs = @import("../lexicon/costs.zig").Costs;
const Characters = @import("../lexicon/characters.zig").Characters;
const A = std.mem.Allocator;
const unknown_keys = [_]f.Key{ .{ .text = "DEFAULT", .pos = 40, .cost = 501 }, .{ .text = "SPACE", .pos = 41 }, .{ .text = "ALPHA", .pos = 42, .cost = 500 }, .{ .text = "BETA", .pos = 43, .cost = 502 } };
const Assets = struct {
    system: d.Dictionary,
    unknown: d.Dictionary,
    chars: Characters,
    costs: Costs,
    fn init(a: A) !Assets {
        const sys = try f.dictionary(t.allocator, 0, &.{.{ .text = "A" }});
        defer t.allocator.free(sys);
        const unk = try f.dictionary(t.allocator, 2, &unknown_keys);
        defer t.allocator.free(unk);
        const cb = try f.chars(t.allocator);
        defer t.allocator.free(cb);
        var system = try d.Dictionary.init(a, sys);
        errdefer system.deinit();
        var unknown = try d.Dictionary.init(a, unk);
        errdefer unknown.deinit();
        var chars = try Characters.init(a, cb);
        errdefer chars.deinit();
        return .{ .system = system, .unknown = unknown, .chars = chars, .costs = try Costs.init(a, &f.matrix(), "42,6000,42,9") };
    }
    fn deinit(self: *Assets) void {
        self.costs.deinit();
        self.chars.deinit();
        self.unknown.deinit();
        self.system.deinit();
    }
    fn model(self: *const Assets, a: A, group: usize) !c.Model {
        return c.Model.init(a, &self.system, &.{}, &self.unknown, &self.chars, &self.costs, group);
    }
};

test "independent asymmetric matrix orientation, signed edges and one space penalty" {
    var b = f.matrix();
    var costs = try Costs.init(t.allocator, &b, "42,6000,42,9,43,-100");
    defer costs.deinit();
    @memset(&b, 0);
    try t.expectEqual(@as(i16, 11), try costs.transition(0, 1));
    try t.expectEqual(@as(i16, 13), try costs.transition(1, 0));
    try t.expectEqual(@as(i16, -4), try costs.transition(2, 0));
    const entry = d.Entry{ .lc = 1, .rc = 2, .pos_id = 42, .word_cost = -7, .feature = "X" };
    try t.expectEqual(@as(i64, 4), try costs.edge(0, entry, false));
    try t.expectEqual(@as(i64, 6004), try costs.edge(0, entry, true));
    try t.expectEqual(@as(i32, -100), costs.spacePenalty(43, true));
    try t.expectEqual(@as(i32, 0), costs.spacePenalty(99, true));
    try t.expectError(error.InvalidContextId, costs.transition(3, 0));
    try t.expectError(error.InvalidContextId, costs.transition(0, 2));
    var wide = try Costs.init(t.allocator, &f.matrix(), "42,2147483647");
    defer wide.deinit();
    try t.expectEqual(@as(i64, 2147483651), try wide.edge(0, entry, true));
}

test "matrix and character image validation plus bounded penalty syntax" {
    const b = f.matrix();
    for (0..b.len) |i| try t.expectError(error.InvalidMatrix, Costs.init(t.allocator, b[0..i], ""));
    for ([_][]const u8{ "42", "42,1,", "-1,1", "42,no", "65536,1", "42,2147483648" }) |text| try t.expectError(error.InvalidPenalty, Costs.init(t.allocator, &b, text));
    const cb = try f.chars(t.allocator);
    defer t.allocator.free(cb);
    for ([_]usize{ 0, 3, 4, cb.len - 1 }) |len| try t.expectError(error.InvalidCharacters, Characters.init(t.allocator, cb[0..len]));
    const saved = std.mem.readInt(u32, cb[132..136], .little);
    for ([_]u32{ 0, f.info(16, 4, 0, false, false), f.info(1, 2, 0, false, false) }) |value| {
        f.put(u32, cb, 132, value);
        try t.expectError(error.InvalidCharacters, Characters.init(t.allocator, cb));
    }
    f.put(u32, cb, 132, saved);
    const second_name = cb[36..68].*;
    @memcpy(cb[36..68], cb[4..36]);
    try t.expectError(error.InvalidCharacters, Characters.init(t.allocator, cb));
    @memcpy(cb[36..68], &second_name);
    @memset(cb[4..36], 'X');
    try t.expectError(error.InvalidCharacters, Characters.init(t.allocator, cb));
}

test "character fields, rolling overlap and supplementary mapping are explicit" {
    const cb = try f.chars(t.allocator);
    defer t.allocator.free(cb);
    var chars = try Characters.init(t.allocator, cb);
    defer chars.deinit();
    @memset(cb, 0);
    const a = try chars.get('A');
    const b = try chars.get('B');
    const cc = try chars.get('C');
    try t.expect(a.group and a.invoke);
    try t.expectEqual(@as(u4, 2), a.length);
    try t.expect(a.overlaps(b));
    try t.expect(b.overlaps(cc));
    try t.expect(!a.overlaps(cc));
    try t.expectEqual(try chars.get(0), try chars.get(0x1f642));
    try t.expectError(error.UnsupportedScalar, chars.get(0xffff));
    try t.expectError(error.UnsupportedScalar, chars.get(0xd800));
}

test "independent emission order, rolling GROUP, fixed LENGTH, invoke, user precedence and byte spans" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    const ub = try f.dictionary(t.allocator, 1, &.{.{ .text = "A", .pos = 45, .cost = -100 }});
    defer t.allocator.free(ub);
    var user = try d.Dictionary.init(t.allocator, ub);
    defer user.deinit();
    var model = try c.Model.init(t.allocator, &assets.system, &.{&user}, &assets.unknown, &assets.chars, &assets.costs, 0);
    defer model.deinit();
    var w = c.Worker.init(t.allocator);
    defer w.deinit();
    try w.begin(&model, "  ABC");
    const matches = try w.lookup(0);
    try t.expectEqual(@as(usize, 5), matches.len);
    for (matches, [_]usize{ 4, 3, 5, 3, 3 }, [_]u16{ 42, 42, 42, 45, 40 }) |m, end, pos| {
        try t.expectEqual(@as(usize, 2), m.span.start);
        try t.expectEqual(end, m.span.end);
        try t.expectEqual(end, m.rlength);
        try t.expectEqual(pos, m.entry.pos_id);
    }
    try t.expectEqual(@as(i64, 6511), try assets.costs.edge(0, matches[0].entry, true));
    try t.expectEqual(@as(u8, 1), matches[0].status);
    try t.expectEqual(@as(u8, 0), matches[3].status);
    try w.begin(&model, "CCCA");
    const lengths = try w.lookup(0);
    try t.expectEqual(@as(usize, 3), lengths.len);
    for (lengths, [_]usize{ 3, 2, 1 }) |m, end| try t.expectEqual(end, m.span.end);
    try w.begin(&model, "🙂🙂");
    try t.expectEqual(@as(usize, 8), (try w.lookup(0))[0].span.end);
    // New validated table with INVOKE off: dictionary hit suppresses every unknown candidate.
    const cb = try f.chars(t.allocator);
    defer t.allocator.free(cb);
    f.put(u32, cb, 132 + 'A' * 4, f.info(4, 2, 2, true, false));
    var chars = try Characters.init(t.allocator, cb);
    defer chars.deinit();
    var noinvoke = try c.Model.init(t.allocator, &assets.system, &.{}, &assets.unknown, &chars, &assets.costs, 0);
    defer noinvoke.deinit();
    try w.begin(&noinvoke, "ABC");
    try t.expectEqual(@as(usize, 1), (try w.lookup(0)).len);
}

test "group boundary, duplicate suppression, EOF and 65535-byte limits" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var w = c.Worker.init(t.allocator);
    defer w.deinit();
    for ([_]usize{ 24, 25, 26 }) |len| {
        const input = try t.allocator.alloc(u8, len);
        defer t.allocator.free(input);
        @memset(input, 'x');
        try w.begin(&model, input);
        try t.expectEqual(@as(usize, if (len <= 25) len else 1), (try w.lookup(0))[0].span.end);
    }
    try w.begin(&model, "A");
    try t.expectEqual(@as(usize, 2), (try w.lookup(0)).len); // group once + known
    try w.begin(&model, "AB");
    try t.expectEqual(@as(usize, 3), (try w.lookup(0)).len); // length A + group AB + known
    for ([_][]const u8{ "", " ", "   " }) |input| {
        try w.begin(&model, input);
        try t.expectEqual(@as(usize, 0), (try w.lookup(0)).len);
    }
    const long = try t.allocator.alloc(u8, 65538);
    defer t.allocator.free(long);
    @memset(long, ' ');
    long[65535] = 'A';
    try w.begin(&model, long);
    try t.expectError(error.CandidateLengthExceeded, w.lookup(0));
    try t.expect((try w.lookup(65535)).len > 0);
    @memset(long, 'x');
    @memcpy(long[65534..65538], "🙂");
    try w.begin(&model, long);
    try t.expectEqual(@as(usize, 1), (try w.lookup(0))[0].span.end);
    try t.expect(w.has_result);
    try t.expectError(error.InvalidOffset, w.lookup(65535));
    try t.expectError(error.InvalidOffset, w.lookup(long.len + 1));
    try t.expectError(error.UnsupportedScalar, w.begin(&model, "\xef\xbf\xbf"));
    try t.expectError(error.NotStarted, w.lookup(0));
    try t.expectError(error.InvalidUtf8, w.begin(&model, "\xff"));
    try w.begin(&model, "A");
    try t.expect((try w.lookup(0)).len > 0);
}

fn allocationCycle(a: A) !void {
    var assets = try Assets.init(a);
    defer assets.deinit();
    var model = try assets.model(a, 0);
    defer model.deinit();
    var w = c.Worker.init(a);
    defer w.deinit();
    try w.begin(&model, " ABC");
    _ = try w.lookup(0);
    var owned = try w.snapshot(a);
    defer owned.deinit();
    try t.expectEqual(@as(usize, 4), owned.matches.len);
}
test "every allocation failure cleans costs, characters, model, candidate work and owned copies" {
    try t.checkAllAllocationFailures(t.allocator, allocationCycle, .{});
}

test "owned candidates outlive immutable owners and mutable input" {
    var assets = try Assets.init(t.allocator);
    var model = try assets.model(t.allocator, 0);
    var w = c.Worker.init(t.allocator);
    var input = " ABC".*;
    try w.begin(&model, &input);
    _ = try w.lookup(0);
    var owned = try w.snapshot(t.allocator);
    defer owned.deinit();
    w.deinit();
    model.deinit();
    assets.deinit();
    @memset(&input, 0);
    try t.expectEqualStrings(" ABC", owned.input);
    try t.expectEqualStrings("X", owned.matches[0].entry.feature);
    try t.expectEqual(@as(usize, 3), owned.matches[0].span.end);
}

fn threadRun(model: *const c.Model, ok: *bool) void {
    var memory: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var w = c.Worker.init(fixed.allocator());
    defer w.deinit();
    for (0..20) |_| {
        w.begin(model, "ABC") catch return;
        const matches = w.lookup(0) catch return;
        if (matches.len != 4 or matches[0].span.end != 2) return;
    }
    ok.* = true;
}
test "shared immutable costs, characters and dictionaries support separate workers" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var threads: [4]std.Thread = undefined;
    var ok: [4]bool = @splat(false);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (&threads, &ok) |*thread, *result| {
        thread.* = try std.Thread.spawn(.{}, threadRun, .{ &model, result });
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;
    for (ok) |result| try t.expect(result);
}

test "model rejects missing categories and incompatible asset dimensions" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    const b = try f.dictionary(t.allocator, 2, &.{.{ .text = "DEFAULT" }});
    defer t.allocator.free(b);
    var unknown = try d.Dictionary.init(t.allocator, b);
    defer unknown.deinit();
    try t.expectError(error.MissingUnknownCategory, c.Model.init(t.allocator, &assets.system, &.{}, &unknown, &assets.chars, &assets.costs, 0));
    try t.expectError(error.WrongDictionaryKind, c.Model.init(t.allocator, &assets.unknown, &.{}, &assets.unknown, &assets.chars, &assets.costs, 0));
    var mb = f.matrix();
    f.put(u16, &mb, 0, 2);
    f.put(u16, &mb, 2, 3);
    var costs = try Costs.init(t.allocator, &mb, "");
    defer costs.deinit();
    try t.expectError(error.IncompatibleAssets, c.Model.init(t.allocator, &assets.system, &.{}, &assets.unknown, &assets.chars, &costs, 0));
}

test "512 distinct prefixes are supported and excess invalidates partial results" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    const text: [513]u8 = @splat('x');
    var keys: [513]f.Key = undefined;
    for (&keys, 0..) |*key, i| key.* = .{ .text = text[0 .. i + 1] };
    const b = try f.dictionary(t.allocator, 0, &keys);
    defer t.allocator.free(b);
    var system = try d.Dictionary.init(t.allocator, b);
    defer system.deinit();
    var model = try c.Model.init(t.allocator, &system, &.{}, &assets.unknown, &assets.chars, &assets.costs, 0);
    defer model.deinit();
    var w = c.Worker.init(t.allocator);
    defer w.deinit();
    try w.begin(&model, text[0..512]);
    try t.expectEqual(@as(usize, 512), (try w.lookup(0)).len);
    try w.begin(&model, &text);
    try t.expectError(error.PrefixLimitExceeded, w.lookup(0));
    try t.expectEqual(@as(usize, 0), w.candidates.items.len);
    try t.expectError(error.NoResult, w.snapshot(t.allocator));
    try t.expectEqual(@as(usize, 512), (try w.lookup(1)).len);
    try t.expectEqual(@as(usize, 512), (try w.lookupLatticeGroups(1)).len);
    try t.expectError(error.PrefixLimitExceeded, w.lookupLatticeGroups(0));
    try t.expectEqual(@as(usize, 0), w.lattice_groups.items.len);
    try t.expectError(error.NoResult, w.snapshot(t.allocator));
}

test "candidate partial allocation failure clears results and allows retry; failed snapshot preserves borrow" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var w = c.Worker.init(failing.allocator());
    defer w.deinit();
    try w.lattice_candidates.ensureTotalCapacityPrecise(failing.allocator(), 1);
    try w.candidates.ensureTotalCapacityPrecise(failing.allocator(), 1);
    try w.begin(&model, "ABC");
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, w.lookup(0));
    try t.expectEqual(@as(usize, 0), w.lattice_candidates.items.len);
    try t.expectEqual(@as(usize, 0), w.candidates.items.len);
    try t.expectError(error.NoResult, w.snapshot(t.allocator));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(usize, 4), (try w.lookup(0)).len);
    var clone_failure = t.FailingAllocator.init(t.allocator, .{ .fail_index = 2 });
    try t.expectError(error.OutOfMemory, w.snapshot(clone_failure.allocator()));
    try t.expect(w.has_result);
    try t.expectEqual(@as(usize, 4), w.candidates.items.len);
}

test "penalty syntax preserves C octal/hex and rejects fixed-buffer overflow" {
    var costs = try Costs.init(t.allocator, &f.matrix(), "052,+0x10,043,-010");
    defer costs.deinit();
    try t.expectEqual(@as(i32, 16), costs.spacePenalty(42, true));
    try t.expectEqual(@as(i32, -8), costs.spacePenalty(35, true));
    for ([_][]const u8{ "08,1", "0b10,1", "42,1_0", "0x,1" }) |text| try t.expectError(error.InvalidPenalty, Costs.init(t.allocator, &f.matrix(), text));
    const long: [512]u8 = @splat(' ');
    try t.expectError(error.InvalidPenalty, Costs.init(t.allocator, &f.matrix(), &long));
    const fields: [131]u8 = @splat('1');
    var separated = fields;
    for (0..65) |i| separated[i * 2 + 1] = ',';
    try t.expectError(error.InvalidPenalty, Costs.init(t.allocator, &f.matrix(), &separated));
}

test "distant partial scalar does not reject short candidates or destroy GROUP fallback" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 70000);
    defer model.deinit();
    var w = c.Worker.init(t.allocator);
    defer w.deinit();
    const input = try t.allocator.alloc(u8, 65540);
    defer t.allocator.free(input);
    for ([_][]const u8{ "é", "가", "🙂" }) |scalar| {
        for (1..scalar.len) |cut| {
            const start = 65535 - cut;
            @memset(input, 'A');
            input[1] = ' ';
            @memcpy(input[start..][0..scalar.len], scalar);
            try w.begin(&model, input[0 .. start + scalar.len]);
            const matches = try w.lookup(0);
            try t.expect(matches.len > 0);
            for (matches) |m| {
                try t.expectEqual(@as(usize, 1), m.span.end);
                try t.expect(std.unicode.utf8ValidateSlice(w.input[m.span.start..m.span.end]));
            }
            for (try w.lookupLatticeGroups(0)) |group| {
                try t.expectEqual(@as(usize, 1), group.span.end);
                try t.expect(std.unicode.utf8ValidateSlice(w.input[group.span.start..group.span.end]));
            }
        }
    }
    @memset(input, 'A');
    try w.begin(&model, input[0..65536]);
    var full_budget = false;
    for (try w.lookup(0)) |m| {
        try t.expect(m.rlength <= 65535);
        if (m.span.end == 65535) full_budget = true;
    }
    try t.expect(full_budget);
    full_budget = false;
    for (try w.lookupLatticeGroups(0)) |group| {
        try t.expect(group.rlength <= 65535);
        if (group.span.end == 65535) full_budget = true;
    }
    try t.expect(full_budget);
    for (0..16384) |i| @memcpy(input[i * 4 ..][0..4], "🙂");
    try w.begin(&model, input[0..65536]);
    const fallback = try w.lookup(0);
    try t.expectEqual(@as(usize, 1), fallback.len);
    try t.expectEqual(@as(usize, 4), fallback[0].span.end);
    const fallback_groups = try w.lookupLatticeGroups(0);
    try t.expectEqual(@as(usize, 1), fallback_groups.len);
    try t.expectEqual(@as(usize, 4), fallback_groups[0].span.end);
    // A non-representable GROUP must not suppress the independent LENGTH candidates.
    const cb = try f.chars(t.allocator);
    defer t.allocator.free(cb);
    f.put(u32, cb, 132, f.info(1, 0, 2, true, true));
    var chars = try Characters.init(t.allocator, cb);
    defer chars.deinit();
    var lengths = try c.Model.init(t.allocator, &assets.system, &.{}, &assets.unknown, &chars, &assets.costs, 70000);
    defer lengths.deinit();
    try w.begin(&lengths, input[0..65536]);
    const matches = try w.lookup(0);
    try t.expectEqual(@as(usize, 2), matches.len);
    try t.expectEqual(@as(usize, 8), matches[0].span.end);
    try t.expectEqual(@as(usize, 4), matches[1].span.end);
    const length_groups = try w.lookupLatticeGroups(0);
    try t.expectEqual(@as(usize, 2), length_groups.len);
    try t.expectEqual(@as(usize, 4), length_groups[0].span.end);
    try t.expectEqual(@as(usize, 8), length_groups[1].span.end);
}

test "native valid GROUP stop before a truncated Hangul scalar is retained" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    const cb = try f.chars(t.allocator);
    defer t.allocator.free(cb);
    const scalar = try std.unicode.utf8Decode("쀍");
    f.put(u32, cb, 132 + @as(usize, scalar) * 4, f.info(8, 3, 2, true, true));
    var chars = try Characters.init(t.allocator, cb);
    defer chars.deinit();
    var model = try c.Model.init(t.allocator, &assets.system, &.{}, &assets.unknown, &chars, &assets.costs, 70000);
    defer model.deinit();
    var w = c.Worker.init(t.allocator);
    defer w.deinit();
    const input = try t.allocator.alloc(u8, 65539);
    defer t.allocator.free(input);
    input[0] = ' ';
    for (0..21846) |i| @memcpy(input[1 + i * 3 ..][0..3], "쀍");
    try w.begin(&model, input);
    const matches = try w.lookup(0);
    try t.expectEqual(@as(usize, 3), matches.len);
    for (matches, [_]usize{ 7, 4, 65533 }) |m, end| {
        try t.expectEqual(@as(usize, 1), m.span.start);
        try t.expectEqual(end, m.span.end);
        try t.expectEqual(end, m.rlength);
    }
    const groups = try w.lookupLatticeGroups(0);
    try t.expectEqual(@as(usize, 3), groups.len);
    for (groups, [_]usize{ 65533, 4, 7 }) |group, end| {
        try t.expectEqual(@as(usize, 1), group.span.start);
        try t.expectEqual(end, group.span.end);
        try t.expectEqual(end, group.rlength);
    }
}

test "prepared edges keep signed matrix orientation, first penalty and context errors" {
    var costs = try Costs.init(t.allocator, &f.matrix(), "42,6000,42,9");
    defer costs.deinit();
    const entry = d.Entry{ .lc = 1, .rc = 2, .pos_id = 42, .word_cost = -7, .feature = "X" };
    const plain = try costs.prepareEdge(entry, false);
    const spaced = try costs.prepareEdge(entry, true);
    for ([_]i64{ 4, 0, 12 }, 0..) |expected, rc| {
        try t.expectEqual(expected, try plain.edge(@intCast(rc)));
        try t.expectEqual(expected + 6000, try spaced.edge(@intCast(rc)));
    }
    try t.expectError(error.InvalidContextId, spaced.edge(3));
    var invalid = entry;
    invalid.lc = 2;
    try t.expectError(error.InvalidContextId, costs.prepareEdge(invalid, true));
    var wide = try Costs.init(t.allocator, &f.matrix(), "42,2147483647");
    defer wide.deinit();
    try t.expectEqual(@as(i64, 2147483651), try (try wide.prepareEdge(entry, true)).edge(0));
}

test "emission-order lookup reverses traversal without changing candidate values" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var public = c.Worker.init(t.allocator);
    defer public.deinit();
    var lattice = c.Worker.init(t.allocator);
    defer lattice.deinit();
    for ([_][]const u8{ "A", "AB", " ABC", "", "  " }) |input| {
        try public.begin(&model, input);
        try lattice.begin(&model, input);
        const ordered = try public.lookup(0);
        const emitted = try lattice.lookupEmissionOrder(0);
        try t.expectEqual(ordered.len, emitted.len);
        for (ordered, 0..) |candidate, i| {
            try t.expectEqualDeep(candidate, emitted[emitted.len - 1 - i]);
        }
        var owned = try lattice.snapshot(t.allocator);
        defer owned.deinit();
        try t.expectEqualDeep(emitted, owned.matches);
    }
    try t.expectError(error.InvalidOffset, lattice.lookupEmissionOrder(3));
    try t.expectError(error.NoResult, lattice.snapshot(t.allocator));
}

test "compact lattice candidates retain public values and invalidate public snapshots" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var worker = c.Worker.init(t.allocator);
    defer worker.deinit();
    for ([_][]const u8{ "A", "AB", " ABC", "", "  " }) |input| {
        try worker.begin(&model, input);
        _ = try worker.lookupEmissionOrder(0);
        var expected = try worker.snapshot(t.allocator);
        defer expected.deinit();
        const compact = try worker.lookupLattice(0);
        try t.expectError(error.NoResult, worker.snapshot(t.allocator));
        try t.expectEqual(expected.matches.len, compact.len);
        for (compact, expected.matches) |item, value| {
            try t.expectEqualDeep(value.span, item.span);
            try t.expectEqual(value.rlength, item.rlength);
            try t.expectEqual(value.char_type, item.char_type);
            try t.expectEqual(value.status, item.status);
            try t.expectEqualDeep(value.entry, item.entry.*);
        }
    }
}

test "public candidate materialization OOM invalidates result and preserves retry" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var worker = c.Worker.init(failing.allocator());
    defer worker.deinit();
    try worker.begin(&model, "ABC");
    const count = (try worker.lookupLattice(0)).len;
    try t.expect(count > 0);
    try t.expectEqual(@as(usize, 0), worker.candidates.capacity);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, worker.lookup(0));
    try t.expectEqual(@as(usize, 0), worker.candidates.items.len);
    try t.expectError(error.NoResult, worker.snapshot(t.allocator));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try t.expectEqual(count, (try worker.lookup(0)).len);
}

test "owned character table adopts one allocation and consumes invalid input" {
    const bytes = try f.chars(t.allocator);
    const address = @intFromPtr(bytes.ptr);
    var chars = try Characters.initOwned(t.allocator, bytes);
    defer chars.deinit();
    try t.expectEqual(address, @intFromPtr(chars.image.ptr));
    _ = try chars.get('A');
    const malformed = try t.allocator.alloc(u8, 3);
    @memset(malformed, 0);
    try t.expectError(error.InvalidCharacters, Characters.initOwned(t.allocator, malformed));
}

test "copy character loader rejects bad shape before allocation" {
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.InvalidCharacters, Characters.init(failing.allocator(), &.{ 0, 0, 0 }));
    try t.expectError(error.InvalidCharacters, Characters.init(failing.allocator(), &.{ 0, 0, 0, 0 }));
    try t.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "borrowed homograph groups preserve independent user and unknown prepend order" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    const sb = try f.dictionary(t.allocator, 0, &.{ .{ .text = "A", .pos = 40 }, .{ .text = "A", .pos = 41 }, .{ .text = "AB", .pos = 43 } });
    defer t.allocator.free(sb);
    const u1b = try f.dictionary(t.allocator, 1, &.{ .{ .text = "A", .pos = 45 }, .{ .text = "A", .pos = 46 } });
    defer t.allocator.free(u1b);
    const u2b = try f.dictionary(t.allocator, 1, &.{ .{ .text = "A", .pos = 47 }, .{ .text = "A", .pos = 48 }, .{ .text = "AB", .pos = 49 } });
    defer t.allocator.free(u2b);
    const ub = try f.dictionary(t.allocator, 2, &.{ .{ .text = "DEFAULT" }, .{ .text = "SPACE" }, .{ .text = "ALPHA", .pos = 42 }, .{ .text = "ALPHA", .pos = 44 }, .{ .text = "BETA" } });
    defer t.allocator.free(ub);
    var system = try d.Dictionary.init(t.allocator, sb);
    defer system.deinit();
    var user1 = try d.Dictionary.init(t.allocator, u1b);
    defer user1.deinit();
    var user2 = try d.Dictionary.init(t.allocator, u2b);
    defer user2.deinit();
    var unknown = try d.Dictionary.init(t.allocator, ub);
    defer unknown.deinit();
    var model = try c.Model.initWithAssets(t.allocator, .{ .system = &system, .users = &.{ &user1, &user2 }, .unknown = &unknown, .characters = &assets.chars, .costs = &assets.costs }, .{});
    defer model.deinit();
    var worker = c.Worker.init(t.allocator);
    defer worker.deinit();
    try worker.begin(&model, "  AB");
    const groups = try worker.lookupLatticeGroups(0);
    try t.expectEqual(@as(usize, 7), groups.len);
    try t.expectEqual(system.entries.ptr, groups[0].entries.ptr);
    try t.expectEqual(user1.entries.ptr, groups[2].entries.ptr);
    try t.expectEqual(user2.entries.ptr, groups[3].entries.ptr);
    try t.expectEqual(model.unknown[2].ptr, groups[5].entries.ptr);
    const positions = [_]u16{ 44, 42, 44, 42, 49, 48, 47, 46, 45, 43, 41, 40 };
    const ends = [_]usize{ 3, 3, 4, 4, 4, 3, 3, 3, 3, 4, 3, 3 };
    var emitted: usize = 0;
    var g = groups.len;
    while (g != 0) {
        g -= 1;
        const group = groups[g];
        var e = group.entries.len;
        while (e != 0) {
            e -= 1;
            try t.expectEqual(positions[emitted], group.entries[e].pos_id);
            try t.expectEqual(ends[emitted], group.span.end);
            try t.expectEqual(@as(usize, 2), group.span.start);
            try t.expectEqual(ends[emitted], group.rlength);
            try t.expectEqual(@as(u8, if (emitted < 4) 1 else 0), group.status);
            emitted += 1;
        }
    }
    try t.expectEqual(positions.len, emitted);
    try t.expectEqual(@as(usize, 0), worker.lattice_candidates.capacity);
    try t.expectEqual(@as(usize, 0), worker.candidates.capacity);
    try t.expectError(error.NoResult, worker.snapshot(t.allocator));
}

test "group lookup invalidates public results and preserves duplicate GROUP and fallback boundaries" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var worker = c.Worker.init(t.allocator);
    defer worker.deinit();
    for ([_][]const u8{ "A", "AB", "CCCA", "🙂🙂", "", "   " }, [_]usize{ 2, 3, 3, 1, 0, 0 }) |input, count| {
        try worker.begin(&model, input);
        _ = try worker.lookup(0);
        var owned = try worker.snapshot(t.allocator);
        defer owned.deinit();
        const groups = try worker.lookupLatticeGroups(0);
        try t.expectEqual(count, groups.len);
        try t.expectError(error.NoResult, worker.snapshot(t.allocator));
        var slot = owned.matches.len;
        for (groups) |group| for (group.entries) |entry| {
            slot -= 1;
            const value = owned.matches[slot];
            try t.expectEqualDeep(value.span, group.span);
            try t.expectEqualDeep(value.entry, entry);
            try t.expectEqual(value.rlength, group.rlength);
            try t.expectEqual(value.char_type, group.char_type);
            try t.expectEqual(value.status, group.status);
        };
        try t.expectEqual(@as(usize, 0), slot);
    }
    try t.expectError(error.InvalidOffset, worker.lookupLatticeGroups(4));
    try t.expectEqual(@as(usize, 0), worker.lattice_groups.items.len);
    try t.expectError(error.NoResult, worker.snapshot(t.allocator));
}

fn groupAllocationCycle(a: A) !void {
    var assets = try Assets.init(a);
    defer assets.deinit();
    var model = try assets.model(a, 0);
    defer model.deinit();
    var worker = c.Worker.init(a);
    defer worker.deinit();
    try worker.begin(&model, " ABC");
    try t.expectEqual(@as(usize, 4), (try worker.lookupLatticeGroups(0)).len);
}
test "every group allocation failure cleans model resources and borrowed work" {
    try t.checkAllAllocationFailures(t.allocator, groupAllocationCycle, .{});
}

test "partial group OOM clears views and retries without poisoning public materialization" {
    var assets = try Assets.init(t.allocator);
    defer assets.deinit();
    var model = try assets.model(t.allocator, 0);
    defer model.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var worker = c.Worker.init(failing.allocator());
    defer worker.deinit();
    try worker.lattice_groups.ensureTotalCapacityPrecise(failing.allocator(), 1);
    try worker.begin(&model, "ABC");
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try t.expectError(error.OutOfMemory, worker.lookupLatticeGroups(0));
    try t.expectEqual(@as(usize, 0), worker.lattice_groups.items.len);
    try t.expectError(error.NoResult, worker.snapshot(t.allocator));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(usize, 4), (try worker.lookupLatticeGroups(0)).len);
    try t.expectEqual(@as(usize, 4), (try worker.lookup(0)).len);
    var owned = try worker.snapshot(t.allocator);
    defer owned.deinit();
    try t.expectEqual(@as(usize, 4), owned.matches.len);
}

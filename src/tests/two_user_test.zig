// SPDX-License-Identifier: BSD-3-Clause
// Handwritten expected order and costs across multiple user dictionaries.
const std = @import("std");
const t = std.testing;
const f = @import("candidate_test_support.zig");
const d = @import("../lexicon/dictionary.zig");
const c = @import("../analysis/candidates.zig");
const v = @import("../analysis/one_best.zig");
const Characters = @import("../lexicon/characters.zig").Characters;
const Costs = @import("../lexicon/costs.zig").Costs;

fn dictionary(kind: u32, keys: []const f.Key) !d.Dictionary {
    const image = try f.dictionary(t.allocator, kind, keys);
    defer t.allocator.free(image);
    return d.Dictionary.init(t.allocator, image);
}

const Assets = struct {
    system: d.Dictionary,
    first: d.Dictionary,
    second: d.Dictionary,
    unknown: d.Dictionary,
    characters: Characters,
    costs: Costs,

    fn init() !Assets {
        var system = try dictionary(0, &.{.{ .text = "A", .pos = 40, .cost = 100 }});
        errdefer system.deinit();
        var first = try dictionary(1, &.{.{ .text = "A", .pos = 45, .cost = 10 }});
        errdefer first.deinit();
        var second = try dictionary(1, &.{.{ .text = "A", .pos = 46, .cost = 10 }});
        errdefer second.deinit();
        var unknown = try dictionary(2, &.{
            .{ .text = "DEFAULT", .pos = 90, .cost = 500 },
            .{ .text = "SPACE", .pos = 91, .cost = 500 },
            .{ .text = "ALPHA", .pos = 92, .cost = 500 },
            .{ .text = "BETA", .pos = 93, .cost = 500 },
        });
        errdefer unknown.deinit();
        const image = try f.chars(t.allocator);
        defer t.allocator.free(image);
        var characters = try Characters.init(t.allocator, image);
        errdefer characters.deinit();
        const costs = try Costs.init(t.allocator, &f.matrix(), "");
        return .{ .system = system, .first = first, .second = second, .unknown = unknown, .characters = characters, .costs = costs };
    }

    fn deinit(self: *Assets) void {
        self.costs.deinit();
        self.characters.deinit();
        self.unknown.deinit();
        self.second.deinit();
        self.first.deinit();
        self.system.deinit();
    }

    fn model(self: *const Assets, users: []const *const d.Dictionary) !c.Model {
        return c.Model.initWithAssets(t.allocator, .{
            .system = &self.system,
            .users = users,
            .unknown = &self.unknown,
            .characters = &self.characters,
            .costs = &self.costs,
        }, .{});
    }
};

test "two user dictionaries preserve explicit prepend order and candidate fields" {
    var assets = try Assets.init();
    defer assets.deinit();
    var model = try assets.model(&.{ &assets.first, &assets.second });
    defer model.deinit();
    var worker = c.Worker.init(t.allocator);
    defer worker.deinit();
    try worker.begin(&model, " A");
    const matches = try worker.lookup(0);
    try t.expectEqual(@as(usize, 4), matches.len);
    const positions = [_]u16{ 92, 46, 45, 40 };
    const costs = [_]i16{ 500, 10, 10, 100 };
    for (matches, positions, costs, 0..) |match, pos, cost, index| {
        try t.expectEqual(pos, match.entry.pos_id);
        try t.expectEqual(cost, match.entry.word_cost);
        try t.expectEqual(@as(u8, if (index == 0) 1 else 0), match.status);
        try t.expectEqual(@as(u8, 2), match.char_type);
        try t.expectEqual(@as(usize, 1), match.span.start);
        try t.expectEqual(@as(usize, 2), match.span.end);
        try t.expectEqual(@as(usize, 2), match.rlength);
    }
}

test "first specified user wins equal cost and reversing user order reverses the winner" {
    var assets = try Assets.init();
    defer assets.deinit();
    var first_order = try assets.model(&.{ &assets.first, &assets.second });
    defer first_order.deinit();
    var reversed_order = try assets.model(&.{ &assets.second, &assets.first });
    defer reversed_order.deinit();
    var analyzer = v.Worker.init(t.allocator);
    defer analyzer.deinit();
    const models = [_]*const c.Model{ &first_order, &reversed_order };
    const winners = [_]u16{ 45, 46 };
    for (models, winners) |model, winner| {
        const result = try analyzer.analyze(model, " A");
        try t.expectEqual(@as(usize, 1), result.tokens.len);
        try t.expectEqual(winner, result.tokens[0].entry.pos_id);
        try t.expectEqual(@as(u8, 0), result.tokens[0].status);
        try t.expectEqual(@as(usize, 1), result.tokens[0].span.start);
        try t.expectEqual(@as(usize, 2), result.tokens[0].span.end);
        try t.expectEqual(@as(usize, 2), result.tokens[0].rlength);
        // BOS -> user = 11 + 10 = 21; user -> EOS = -4; total = 17.
        try t.expectEqual(@as(i64, 21), result.tokens[0].cost);
        try t.expectEqual(@as(i64, 17), result.total_cost);
    }
}

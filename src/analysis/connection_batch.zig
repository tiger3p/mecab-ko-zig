// SPDX-License-Identifier: BSD-3-Clause
// Exact min-plus selection across eight outgoing candidates, not eight paths.
// All state is request-local stack storage; no context cache is retained.
const std = @import("std");
const Costs = @import("../lexicon/costs.zig").Costs;

pub const Predecessor = struct { cost: i64, index: usize, right_context: u16 };
pub const Best = struct { index: usize, cost: i64 };

/// Proves that frontier-relative path+matrix values fit signed i32. Stored
/// costs remain absolute i64; the origin is restored before candidate bias.
pub fn provenBaseRange(minimum: i64, maximum: i64) bool {
    if (maximum < minimum) return false;
    const spread = @as(u64, @bitCast(maximum)) -% @as(u64, @bitCast(minimum));
    return spread <= @as(u64, std.math.maxInt(i32)) - std.math.maxInt(i16);
}

/// Caller proves the base range, u32 slot count, contexts and edge bounds.
/// The complete ordered frontier is retained for every checked fallback.
pub fn chooseEight(previous: []const Predecessor, edges: [8]Costs.PreparedEdge, origin: i64) [8]Best {
    const V = @Vector(8, i32);
    const I = @Vector(8, u32);
    var minima: V = undefined;
    inline for (0..8) |lane|
        minima[lane] = @as(i32, @intCast(previous[0].cost - origin)) + edges[lane].row[previous[0].right_context];
    var slots: I = @splat(0);
    for (previous[1..], 1..) |node, rank| {
        var values: V = undefined;
        inline for (0..8) |lane|
            values[lane] = @as(i32, @intCast(node.cost - origin)) + edges[lane].row[node.right_context];
        slots = @select(u32, values < minima, @as(I, @splat(@intCast(rank))), slots);
        minima = @min(minima, values);
    }
    var result: [8]Best = undefined;
    inline for (0..8) |lane|
        result[lane] = .{ .index = previous[slots[lane]].index, .cost = origin + @as(i64, minima[lane]) + edges[lane].bias };
    return result;
}

test "batch candidate lanes match ordered i64 minima and preserve biases" {
    const t = std.testing;
    var rows: [8][4]i16 = undefined;
    var edges: [8]Costs.PreparedEdge = undefined;
    for (&rows, &edges, 0..) |*row, *edge, lane| {
        row.* = .{ -32768, 32767, @intCast(lane * 11), -@as(i16, @intCast(lane * 7)) };
        edge.* = .{ .row = row, .bias = if (lane % 2 == 0) 2147450880 else -2147450880 };
    }
    var previous: [49]Predecessor = undefined;
    for (&previous, 0..) |*node, rank| node.* = .{
        .cost = @as(i64, @intCast((rank * 37) % 11)) * 17 - 80000,
        .index = 1000 - rank,
        .right_context = @intCast(rank % 4),
    };
    for (1..previous.len + 1) |count| {
        var origin = previous[0].cost;
        for (previous[0..count]) |node| origin = @min(origin, node.cost);
        const bests = chooseEight(previous[0..count], edges, origin);
        for (edges, bests) |edge, best| {
            var minimum: i64 = std.math.maxInt(i64);
            var index: usize = 0;
            for (previous[0..count]) |node| {
                const value = node.cost + @as(i64, edge.row[node.right_context]) + edge.bias;
                if (value < minimum) {
                    minimum = value;
                    index = node.index;
                }
            }
            try t.expectEqual(minimum, best.cost);
            try t.expectEqual(index, best.index);
        }
    }
    const lower: i64 = -3000000000;
    const upper = lower + @as(i64, std.math.maxInt(i32)) - std.math.maxInt(i16);
    try t.expect(provenBaseRange(lower, upper));
    try t.expect(!provenBaseRange(lower - 1, upper));
    try t.expect(!provenBaseRange(lower, upper + 1));
    try t.expect(!provenBaseRange(std.math.minInt(i64), std.math.maxInt(i64)));
    const large: usize = if (@sizeOf(usize) == 8) (@as(usize, 1) << 33) + 19 else 1019;
    const outside32 = [_]Predecessor{.{ .cost = 3000000000, .index = large, .right_context = 0 }};
    const wide = chooseEight(&outside32, edges, 3000000000);
    for (wide, edges) |best, edge| {
        try t.expectEqual(large, best.index);
        try t.expectEqual(@as(i64, 3000000000) - 32768 + edge.bias, best.cost);
    }
}

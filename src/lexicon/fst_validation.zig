// SPDX-License-Identifier: BSD-3-Clause
// External prepared FST validation belongs to the load boundary, never lookup.
const std = @import("std");
const fst = @import("fst.zig");
const A = std.mem.Allocator;

fn terminal(bytes: []const u8, position: *usize) !void {
    for (0..5) |index| {
        if (position.* == bytes.len) return error.InvalidPreparedTrie;
        const byte = bytes[position.*];
        position.* += 1;
        if (index == 4 and byte > 15) return error.InvalidPreparedTrie;
        if (byte < 128) return;
    }
    return error.InvalidPreparedTrie;
}

fn states(a: A, bytes: []const u8, root: u32) !void {
    var starts = try std.DynamicBitSetUnmanaged.initEmpty(a, bytes.len);
    defer starts.deinit(a);
    var address: usize = 0;
    while (address < bytes.len) {
        if (bytes.len - address < 2) return error.InvalidPreparedTrie;
        const flags = bytes[address];
        if (flags & 128 != 0 or (flags >> 2) & 7 > 4) return error.InvalidPreparedTrie;
        if (flags & 64 == 0 and bytes[address + 1] != 0) return error.InvalidPreparedTrie;
        var position = address + 2;
        if (flags & 32 != 0) try terminal(bytes, &position);
        const state = fst.State.init(bytes, @intCast(address));
        const stride = 1 + state.target_width + state.output_width;
        if (state.count * stride > bytes.len - position) return error.InvalidPreparedTrie;
        var previous: u8 = 0;
        for (0..state.count) |index| {
            const slot = position + index * stride;
            const label = bytes[slot];
            if (index != 0 and label <= previous) return error.InvalidPreparedTrie;
            previous = label;
            const delta = fst.readWidth(bytes, slot + 1, state.target_width);
            if (delta == 0 or delta > address or !starts.isSet(address - delta)) return error.InvalidPreparedTrie;
        }
        starts.set(address);
        address = position + state.count * stride;
    }
    if (root >= bytes.len or !starts.isSet(root)) return error.InvalidPreparedTrie;
}

const Frame = struct { state: fst.State, next: usize = 0, output: u32 };

fn frame(bytes: []const u8, address: u32, output: u32, entries: u32) !Frame {
    const state = fst.State.init(bytes, address);
    if (state.final) |final| {
        const token_range = std.math.add(u32, output, final) catch return error.InvalidPreparedTrie;
        const first = token_range >> 8;
        const count = token_range & 255;
        if (count == 0 or first >= entries or count > entries - first) return error.InvalidPreparedTrie;
    }
    return .{ .state = state, .output = output };
}

/// Validate every reachable accumulated output, not just terminal deltas. The
/// producer records the compiler visit bound (twice the Darts unit count) as a finite budget.
/// This bounds malformed shared DAG expansion without adding a query-time check.
pub fn validate(a: A, bytes: []const u8, root: fst.Transition, entries: u32, budget: u32) !void {
    if (budget == 0 or budget > std.math.maxInt(u32) / 4) return error.InvalidPreparedTrie;
    try states(a, bytes, root.target);
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(a);
    try stack.append(a, try frame(bytes, root.target, root.output, entries));
    var visits: u32 = 1;
    while (stack.items.len != 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.next == top.state.count) {
            _ = stack.pop();
            continue;
        }
        const arc = top.state.arc(bytes, top.next);
        top.next += 1;
        const output = std.math.add(u32, top.output, arc.output) catch return error.InvalidPreparedTrie;
        if (visits == budget) return error.InvalidPreparedTrie;
        visits += 1;
        try stack.append(a, try frame(bytes, arc.target, output, entries));
    }
}

test "external graph rejects cycles interior targets unsorted arcs and truncated varints" {
    const t = std.testing;
    // One leaf emitting entry 0/count 1; two sorted arcs share that leaf.
    const original = [_]u8{ 32, 0, 1, 64, 2, 'A', 3, 'B', 3 };
    try validate(t.allocator, &original, .{ .target = 3, .output = 0 }, 1, 3);
    var bytes = original;
    bytes[6] = 0;
    try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, &bytes, .{ .target = 3, .output = 0 }, 1, 3));
    bytes = original;
    bytes[6] = 2;
    try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, &bytes, .{ .target = 3, .output = 0 }, 1, 3));
    bytes = original;
    bytes[7] = 'A';
    try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, &bytes, .{ .target = 3, .output = 0 }, 1, 3));
    bytes = original;
    bytes[0] = 32 | (5 << 2);
    try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, &bytes, .{ .target = 3, .output = 0 }, 1, 3));
    for ([_][]const u8{ &.{ 32, 0, 128 }, &.{ 32, 0, 128, 128, 128, 128, 16 }, &.{ 64, 1 } }) |invalid| {
        try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, invalid, .{ .target = 0, .output = 0 }, 1, 3));
    }
    try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, &original, .{ .target = 3, .output = 256 }, 1, 3));
    try t.expectError(error.InvalidPreparedTrie, validate(t.allocator, &original, .{ .target = 3, .output = 0 }, 1, 2));
}

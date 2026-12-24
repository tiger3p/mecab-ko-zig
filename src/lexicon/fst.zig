// SPDX-License-Identifier: BSD-3-Clause
// Internal immutable byte FST. The compiler or validated prepared loader establishes byte invariants.
const std = @import("std");

pub const Result = struct { bytes: []u8, root: u32, output: u32 };
pub const Arc = struct { target: u32, output: u32, label: u8 };
pub const Transition = struct { target: u32, output: u32 };

pub fn readWidth(bytes: []const u8, offset: usize, width: usize) u32 {
    return switch (width) {
        0 => 0,
        1 => bytes[offset],
        2 => std.mem.readInt(u16, bytes[offset..][0..2], .little),
        3 => std.mem.readInt(u24, bytes[offset..][0..3], .little),
        4 => std.mem.readInt(u32, bytes[offset..][0..4], .little),
        else => unreachable,
    };
}

fn readVar(bytes: []const u8, position: *usize) u32 {
    var value: u32 = 0;
    var shift: u5 = 0;
    while (true) {
        const byte = bytes[position.*];
        position.* += 1;
        value |= @as(u32, byte & 127) << shift;
        if (byte < 128) return value;
        shift += 7;
    }
}

pub const State = struct {
    address: u32,
    arcs: usize,
    count: usize,
    target_width: usize,
    output_width: usize,
    final: ?u32,

    pub fn init(bytes: []const u8, address: u32) State {
        const flags = bytes[address];
        var position: usize = @as(usize, address) + 2;
        const final = if (flags & 32 != 0) readVar(bytes, &position) else null;
        const count = if (flags & 64 == 0) 0 else if (bytes[address + 1] == 0) 256 else @as(usize, bytes[address + 1]);
        return .{
            .address = address,
            .arcs = position,
            .count = count,
            .target_width = (flags & 3) + @as(usize, 1),
            .output_width = (flags >> 2) & 7,
            .final = final,
        };
    }

    pub fn arc(self: State, bytes: []const u8, index: usize) Arc {
        const position = self.arcs + index * (1 + self.target_width + self.output_width);
        return .{
            .label = bytes[position],
            .target = self.address - readWidth(bytes, position + 1, self.target_width),
            .output = readWidth(bytes, position + 1 + self.target_width, self.output_width),
        };
    }

    pub fn transition(self: State, bytes: []const u8, label: u8) ?Transition {
        var low: usize = 0;
        var high = self.count;
        const stride = 1 + self.target_width + self.output_width;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const found = bytes[self.arcs + middle * stride];
            if (found < label) low = middle + 1 else if (found > label) high = middle else {
                const found_arc = self.arc(bytes, middle);
                return .{ .target = found_arc.target, .output = found_arc.output };
            }
        }
        return null;
    }
};

fn integerWidth(value: u32) usize {
    if (value <= 255) return 1;
    if (value <= 65535) return 2;
    if (value <= 16777215) return 3;
    return 4;
}

fn appendWidth(bytes: *std.ArrayList(u8), a: std.mem.Allocator, value: u32, size: usize) !void {
    var buffer: [4]u8 = undefined;
    std.mem.writeInt(u32, &buffer, value, .little);
    try bytes.appendSlice(a, buffer[0..size]);
}

fn appendVar(bytes: *std.ArrayList(u8), a: std.mem.Allocator, input: u32) !void {
    var value = input;
    while (value >= 128) : (value >>= 7) try bytes.append(a, @as(u8, @truncate(value)) | 128);
    try bytes.append(a, @intCast(value));
}

/// Appends one postorder state. All targets already exist; arcs have sorted labels.
pub fn appendState(bytes: *std.ArrayList(u8), a: std.mem.Allocator, final: ?u32, arcs: []const Arc) !u32 {
    const address: u32 = @intCast(bytes.items.len);
    var largest_target: u32 = 0;
    var largest_output: u32 = 0;
    for (arcs) |item| {
        largest_target = @max(largest_target, address - item.target);
        largest_output = @max(largest_output, item.output);
    }
    const target_width = integerWidth(largest_target);
    const output_width = if (largest_output == 0) 0 else integerWidth(largest_output);
    const flags: u8 = @intCast((target_width - 1) | (output_width << 2) |
        (if (final != null) @as(usize, 32) else 0) | (if (arcs.len != 0) @as(usize, 64) else 0));
    try bytes.appendSlice(a, &.{ flags, @truncate(arcs.len) });
    if (final) |value| try appendVar(bytes, a, value);
    for (arcs) |item| {
        try bytes.append(a, item.label);
        try appendWidth(bytes, a, address - item.target, target_width);
        try appendWidth(bytes, a, item.output, output_width);
    }
    return address;
}

pub fn equivalent(bytes: []const u8, address: u32, final: ?u32, arcs: []const Arc) bool {
    const state = State.init(bytes, address);
    if (state.final != final or state.count != arcs.len) return false;
    for (arcs, 0..) |item, index| {
        const other = state.arc(bytes, index);
        if (item.label != other.label or item.target != other.target or item.output != other.output) return false;
    }
    return true;
}

test "state widths, all labels and terminal varints preserve exact values" {
    const t = std.testing;
    for ([_]usize{ 0, 256, 65536, 16777216 }) |padding| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(t.allocator);
        const leaf = try appendState(&bytes, t.allocator, 0x7fffffff, &.{});
        try bytes.appendNTimes(t.allocator, 0, padding);
        var arcs: [256]Arc = undefined;
        for (&arcs, 0..) |*item, i| item.* = .{ .label = @intCast(i), .target = leaf, .output = @as(u32, 0x1000000) + @as(u32, @intCast(i)) };
        const root = try appendState(&bytes, t.allocator, null, &arcs);
        const state = State.init(bytes.items, root);
        try t.expectEqual(@as(usize, 256), state.count);
        for (arcs) |item| {
            const found = state.transition(bytes.items, item.label).?;
            try t.expectEqual(item.target, found.target);
            try t.expectEqual(item.output, found.output);
        }
        try t.expectEqual(@as(?u32, 0x7fffffff), State.init(bytes.items, leaf).final);
        try t.expect(equivalent(bytes.items, root, null, &arcs));
        arcs[5].output += 1;
        try t.expect(!equivalent(bytes.items, root, null, &arcs));
    }
}

test "absent labels and zero arc outputs remain distinct from zero finals" {
    const t = std.testing;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    const leaf = try appendState(&bytes, t.allocator, 0, &.{});
    const root = try appendState(&bytes, t.allocator, null, &.{ .{ .label = 0, .target = leaf, .output = 0 }, .{ .label = 255, .target = leaf, .output = 256 } });
    const state = State.init(bytes.items, root);
    try t.expect(state.transition(bytes.items, 1) == null);
    try t.expect(state.transition(bytes.items, 254) == null);
    try t.expectEqual(@as(u32, 0), state.transition(bytes.items, 0).?.output);
    try t.expectEqual(@as(u32, 256), state.transition(bytes.items, 255).?.output);
    try t.expectEqual(@as(?u32, 0), State.init(bytes.items, leaf).final);
}

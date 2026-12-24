// SPDX-License-Identifier: BSD-3-Clause
// Handwritten binary fixtures, independent of the original compiler and lookup.
const std = @import("std");
const A = std.mem.Allocator;
pub fn put(comptime T: type, b: []u8, o: usize, v: T) void {
    std.mem.writeInt(T, b[o..][0..@sizeOf(T)], v, .little);
}
pub const Key = struct { text: []const u8, pos: u16 = 40, cost: i16 = 100, lc: u16 = 1, rc: u16 = 2 };
const Node = struct { children: [256]u32 = @splat(0), terminal: ?u32 = null, count: u8 = 0 };
pub fn dictionary(a: A, kind: u32, keys: []const Key) ![]u8 {
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(a);
    try nodes.append(a, .{});
    for (keys, 0..) |key, index| {
        var n: usize = 0;
        for (key.text) |byte| {
            if (nodes.items[n].children[byte] == 0) {
                const child = nodes.items.len;
                try nodes.append(a, .{});
                nodes.items[n].children[byte] = @intCast(child);
            }
            n = nodes.items[n].children[byte];
        }
        if (nodes.items[n].terminal) |first| {
            std.debug.assert(first + nodes.items[n].count == index);
        } else nodes.items[n].terminal = @intCast(index);
        nodes.items[n].count += 1;
    }
    const units = nodes.items.len * 257 + 258;
    const token = 72 + units * 8;
    const b = try a.alloc(u8, token + keys.len * 16 + keys.len * 2);
    @memset(b, 0);
    put(u32, b, 0, @as(u32, @intCast(b.len)) ^ 0xef718f77);
    put(u32, b, 4, 102);
    put(u32, b, 8, kind);
    put(u32, b, 12, @intCast(keys.len));
    put(u32, b, 16, 3);
    put(u32, b, 20, 2);
    put(u32, b, 24, @intCast(units * 8));
    put(u32, b, 28, @intCast(keys.len * 16));
    put(u32, b, 32, @intCast(keys.len * 2));
    @memcpy(b[40..45], "UTF-8");
    put(i32, b, 72, 1);
    for (nodes.items, 0..) |node, i| {
        const base = 1 + i * 257;
        if (node.terminal) |index| {
            put(i32, b, 72 + base * 8, -@as(i32, @intCast((index << 8) + node.count)) - 1);
            put(u32, b, 72 + base * 8 + 4, @intCast(base));
        }
        for (node.children, 0..) |child, byte| if (child != 0) {
            const next = base + byte + 1;
            put(i32, b, 72 + next * 8, @intCast(1 + child * 257));
            put(u32, b, 72 + next * 8 + 4, @intCast(base));
        };
    }
    for (keys, 0..) |key, i| {
        put(u16, b, token + i * 16, key.lc);
        put(u16, b, token + i * 16 + 2, key.rc);
        put(u16, b, token + i * 16 + 4, key.pos);
        put(i16, b, token + i * 16 + 6, key.cost);
        put(u32, b, token + i * 16 + 8, @intCast(i * 2));
        b[token + keys.len * 16 + i * 2] = 'X';
    }
    return b;
}
pub fn info(types: u32, default: u8, length: u4, group: bool, invoke: bool) u32 {
    return types | (@as(u32, default) << 18) | (@as(u32, length) << 26) | (@as(u32, @intFromBool(group)) << 30) | (@as(u32, @intFromBool(invoke)) << 31);
}
pub fn chars(a: A) ![]u8 {
    const names = [_][]const u8{ "DEFAULT", "SPACE", "ALPHA", "BETA" };
    const b = try a.alloc(u8, 4 + 32 * 4 + 65535 * 4);
    @memset(b, 0);
    put(u32, b, 0, 4);
    for (names, 0..) |name, i| @memcpy(b[4 + i * 32 ..][0..name.len], name);
    for (0..65535) |i| put(u32, b, 132 + i * 4, info(1, 0, 0, true, true));
    put(u32, b, 132 + 32 * 4, info(2, 1, 0, true, false));
    put(u32, b, 132 + 'A' * 4, info(4, 2, 2, true, true));
    put(u32, b, 132 + 'B' * 4, info(12, 2, 2, true, true));
    put(u32, b, 132 + 'C' * 4, info(8, 3, 3, false, true));
    return b;
}
pub fn matrix() [16]u8 {
    var b: [16]u8 = undefined;
    put(u16, &b, 0, 3);
    put(u16, &b, 2, 2);
    for ([_]i16{ 0, 13, -4, 11, 7, 19 }, 0..) |v, i| put(i16, &b, 4 + i * 2, v);
    return b;
}

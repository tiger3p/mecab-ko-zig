// SPDX-License-Identifier: BSD-3-Clause
// Postorder output pushing and bounded suffix interning from a validated Darts graph.
// Source bytes remain immutable. The constructor supplies unpublished Entry bytes
// as scratch; returned FST bytes always own a separate allocation.
const std = @import("std");
const fst = @import("fst.zig");
const Allocator = std.mem.Allocator;
const none = std.math.maxInt(u32);
const no_label = 256;
const scratch_limit = 65536;
const Slot = struct { hash: u64, address: u32 };
const Frame = struct { base: u32, next_label: u16, incoming: u8, arc_start: usize, minimum: u32 };
const Completed = struct { address: u32, minimum: u32 };

fn integer(comptime T: type, source: []const u8, index: usize) T {
    return std.mem.readInt(T, source[index..][0..@sizeOf(T)], .little);
}
fn terminal(source: []const u8, base: u32) ?u32 {
    const value = integer(i32, source, @as(usize, base) * 8);
    return if (value < 0) @intCast(-@as(i64, value) - 1) else null;
}
fn Temporary(comptime T: type) type {
    return struct {
        slice: []T,
        owner: ?Allocator,
        fn init(a: Allocator, workspace: *std.heap.FixedBufferAllocator, count: usize) !@This() {
            if (workspace.allocator().alloc(T, count)) |slice|
                return .{ .slice = slice, .owner = null }
            else |_|
                return .{ .slice = try a.alloc(T, count), .owner = a };
        }
        fn deinit(self: @This()) void {
            if (self.owner) |a| a.free(self.slice);
        }
    };
}

// Descending source indices produce ascending sibling labels. Next label zero is
// the sentinel: an existing following sibling always has a larger, nonzero label.
fn indexChildren(source: []const u8, heads: []u16, following: []u8) void {
    @memset(heads, no_label);
    var index = heads.len;
    while (index > 1) {
        index -= 1;
        if (integer(i32, source, index * 8) <= 0) continue;
        const parent = integer(u32, source, index * 8 + 4);
        following[index] = if (heads[parent] == no_label) 0 else @intCast(heads[parent]);
        heads[parent] = @intCast(index - parent - 1);
    }
}

fn hashNode(final: ?u32, arcs: []const fst.Arc) u64 {
    var hash = std.hash.Wyhash.init(0);
    var buffer: [4]u8 = undefined;
    std.mem.writeInt(u32, &buffer, final orelse none, .little);
    hash.update(&buffer);
    for (arcs) |arc| {
        hash.update(&.{arc.label});
        std.mem.writeInt(u32, &buffer, arc.target, .little);
        hash.update(&buffer);
        std.mem.writeInt(u32, &buffer, arc.output, .little);
        hash.update(&buffer);
    }
    return hash.final();
}

const Intern = struct {
    slots: []Slot,
    count: usize = 0,
    fn reset(self: *Intern) void {
        @memset(self.slots, .{ .hash = 0, .address = none });
        self.count = 0;
    }
    fn state(self: *Intern, a: Allocator, bytes: *std.ArrayList(u8), final: ?u32, arcs: []const fst.Arc) !u32 {
        if (self.count >= self.slots.len * 3 / 4) self.reset();
        const hash = hashNode(final, arcs);
        var index: usize = @intCast(hash & (self.slots.len - 1));
        while (self.slots[index].address != none) : (index = (index + 1) & (self.slots.len - 1)) {
            const slot = self.slots[index];
            if (slot.hash == hash and fst.equivalent(bytes.items, slot.address, final, arcs)) return slot.address;
        }
        const address = try fst.appendState(bytes, a, final, arcs);
        self.slots[index] = .{ .hash = hash, .address = address };
        self.count += 1;
        return address;
    }
};

const Compiler = struct {
    allocator: Allocator,
    source: []const u8,
    heads: []const u16,
    following: []const u8,
    active: []u8,
    intern: Intern,
    frames: std.ArrayList(Frame) = .empty,
    arcs: std.ArrayList(fst.Arc) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    visits: usize = 0,

    fn deinit(self: *Compiler) void {
        self.frames.deinit(self.allocator);
        self.arcs.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
    }
    fn isActive(self: *const Compiler, base: u32) bool {
        return self.active[base / 8] & (@as(u8, 1) << @as(u3, @truncate(base))) != 0;
    }
    fn mark(self: *Compiler, base: u32, active: bool) void {
        const mask = @as(u8, 1) << @as(u3, @truncate(base));
        if (active) self.active[base / 8] |= mask else self.active[base / 8] &= ~mask;
    }
    fn push(self: *Compiler, base: u32, incoming: u8) !void {
        try self.frames.append(self.allocator, .{
            .base = base,
            .next_label = self.heads[base],
            .incoming = incoming,
            .arc_start = self.arcs.items.len,
            .minimum = terminal(self.source, base) orelse none,
        });
        self.mark(base, true);
        self.visits += 1;
    }
    fn complete(self: *Compiler, frame: Frame) !Completed {
        const arcs = self.arcs.items[frame.arc_start..];
        for (arcs) |*arc| arc.output -= frame.minimum;
        const final = if (terminal(self.source, frame.base)) |value| value - frame.minimum else null;
        const address = if (frame.minimum == none) none else try self.intern.state(self.allocator, &self.bytes, final, arcs);
        self.arcs.items.len = frame.arc_start;
        self.mark(frame.base, false);
        _ = self.frames.pop();
        return .{ .address = address, .minimum = frame.minimum };
    }
    fn run(self: *Compiler, limit: usize) !?fst.Result {
        try self.push(@intCast(integer(i32, self.source, 0)), 0);
        while (self.frames.items.len != 0) {
            const top = self.frames.items.len - 1;
            const frame = self.frames.items[top];
            if (frame.next_label != no_label) {
                const index = @as(usize, frame.base) + frame.next_label + 1;
                const next = self.following[index];
                self.frames.items[top].next_label = if (next == 0) no_label else next;
                const child: u32 = @intCast(integer(i32, self.source, index * 8));
                // Cyclic/exceptionally shared valid source graphs keep Darts. The
                // budgets limit compiler work/storage without rejecting a dictionary.
                if (self.isActive(child) or self.visits >= self.heads.len * 2 or
                    self.frames.items.len >= scratch_limit or self.arcs.items.len >= scratch_limit) return null;
                try self.push(child, @intCast(frame.next_label));
            } else {
                const completed = try self.complete(frame);
                if (self.bytes.items.len >= limit) return null;
                if (self.frames.items.len == 0) {
                    const root = if (completed.address == none) try fst.appendState(&self.bytes, self.allocator, null, &.{}) else completed.address;
                    return .{ .bytes = try self.bytes.toOwnedSlice(self.allocator), .root = root, .output = if (completed.minimum == none) 0 else completed.minimum };
                }
                if (completed.minimum != none) {
                    const parent = &self.frames.items[self.frames.items.len - 1];
                    parent.minimum = @min(parent.minimum, completed.minimum);
                    try self.arcs.append(self.allocator, .{ .label = frame.incoming, .target = completed.address, .output = completed.minimum });
                }
            }
        }
        unreachable;
    }
};

/// Source has passed complete Darts validation. Workspace is unpublished mutable
/// storage disjoint from source, and may be overwritten on success/fallback/failure.
/// Bounded suffix cache affects size only; cycles/budget/size keep legacy storage.
pub fn buildValidated(a: Allocator, source: []const u8, compact: bool, scratch: []u8) !?fst.Result {
    var workspace = std.heap.FixedBufferAllocator.init(scratch);
    const units = source.len / 8;
    const heads = try Temporary(u16).init(a, &workspace, units);
    defer heads.deinit();
    const following = try Temporary(u8).init(a, &workspace, units);
    defer following.deinit();
    const active = try Temporary(u8).init(a, &workspace, (units + 7) / 8);
    defer active.deinit();
    @memset(active.slice, 0);
    const cache_count = try std.math.ceilPowerOfTwo(usize, @min(scratch_limit, @max(8, units / 8)));
    const slots = try Temporary(Slot).init(a, &workspace, cache_count);
    defer slots.deinit();
    indexChildren(source, heads.slice, following.slice);
    var compiler = Compiler{
        .allocator = a,
        .source = source,
        .heads = heads.slice,
        .following = following.slice,
        .active = active.slice,
        .intern = .{ .slots = slots.slice },
    };
    defer compiler.deinit();
    compiler.intern.reset();
    return compiler.run(source.len / (if (compact) @as(usize, 2) else 1));
}

fn putUnit(source: []u8, index: usize, base: i32, check: u32) void {
    std.mem.writeInt(i32, source[index * 8 ..][0..4], base, .little);
    std.mem.writeInt(u32, source[index * 8 + 4 ..][0..4], check, .little);
}
fn lookup(result: fst.Result, key: []const u8) ?u32 {
    var address = result.root;
    var output = result.output;
    for (key) |label| {
        const arc = fst.State.init(result.bytes, address).transition(result.bytes, label) orelse return null;
        address = arc.target;
        output += arc.output;
    }
    return output + (fst.State.init(result.bytes, address).final orelse return null);
}

test "normalized outputs share suffixes without changing terminal ranges" {
    const t = std.testing;
    var source: [1800 * 8]u8 = undefined;
    @memset(&source, 0);
    // Independent keys ab/ac and xb/xc, each suffix differs only by a common output.
    putUnit(&source, 0, 1, 0);
    putUnit(&source, 1 + 'a' + 1, 300, 1);
    putUnit(&source, 1 + 'x' + 1, 600, 1);
    putUnit(&source, 300 + 'b' + 1, 900, 300);
    putUnit(&source, 300 + 'c' + 1, 1100, 300);
    putUnit(&source, 600 + 'b' + 1, 1300, 600);
    putUnit(&source, 600 + 'c' + 1, 1500, 600);
    putUnit(&source, 900, -258, 900);
    putUnit(&source, 1100, -514, 1100);
    putUnit(&source, 1300, -770, 1300);
    putUnit(&source, 1500, -1026, 1500);
    _ = try @import("darts.zig").validate(&source, 5);
    const result = (try buildValidated(t.allocator, &source, true, &.{})).?;
    defer t.allocator.free(result.bytes);
    try t.expectEqual(@as(?u32, 257), lookup(result, "ab"));
    try t.expectEqual(@as(?u32, 513), lookup(result, "ac"));
    try t.expectEqual(@as(?u32, 769), lookup(result, "xb"));
    try t.expectEqual(@as(?u32, 1025), lookup(result, "xc"));
    try t.expect(lookup(result, "a") == null and lookup(result, "ad") == null);
    const root = fst.State.init(result.bytes, result.root);
    try t.expectEqual(root.transition(result.bytes, 'a').?.target, root.transition(result.bytes, 'x').?.target);
}

test "cycles preserve legacy lookup and dead states disappear" {
    const t = std.testing;
    var source: [600 * 8]u8 = undefined;
    @memset(&source, 0);
    putUnit(&source, 0, 1, 0);
    putUnit(&source, 1 + 'a' + 1, 1, 1);
    _ = try @import("darts.zig").validate(&source, 1);
    try t.expect((try buildValidated(t.allocator, &source, true, &.{})) == null);
    putUnit(&source, 1 + 'a' + 1, 300, 1);
    const result = (try buildValidated(t.allocator, &source, true, &.{})).?;
    defer t.allocator.free(result.bytes);
    try t.expectEqual(@as(usize, 2), result.bytes.len);
    try t.expect(lookup(result, "a") == null);
}

test "wide terminal output and heavily shared graph retain acceptance" {
    const t = std.testing;
    var source: [5000 * 8]u8 = undefined;
    @memset(&source, 0);
    putUnit(&source, 0, 1, 0);
    putUnit(&source, 1 + 'a' + 1, 300, 1);
    putUnit(&source, 300, std.math.minInt(i32), 300);
    try t.expect(!try @import("darts.zig").validate(&source, 8388862));
    const result = (try buildValidated(t.allocator, &source, false, &.{})).?;
    defer t.allocator.free(result.bytes);
    try t.expectEqual(@as(?u32, 0x7fffffff), lookup(result, "a"));
    @memset(&source, 0);
    putUnit(&source, 0, 1, 0);
    for (0..16) |level| {
        const base: u32 = @intCast(1 + level * 257);
        const next: i32 = @intCast(base + 257);
        putUnit(&source, base + 'a' + 1, next, base);
        putUnit(&source, base + 'b' + 1, next, base);
    }
    putUnit(&source, 1 + 16 * 257, -2, 1 + 16 * 257);
    _ = try @import("darts.zig").validate(&source, 1);
    try t.expect((try buildValidated(t.allocator, &source, true, &.{})) == null);
}

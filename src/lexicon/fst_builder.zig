// SPDX-License-Identifier: BSD-3-Clause
// Direct 1-pass suffix-shared subsequential byte FST builder from sorted UTF-8 surfaces.
// Uses a bounded state intern table; requires no intermediate Darts double-array.
const std = @import("std");
const Allocator = std.mem.Allocator;
const fst = @import("fst.zig");

pub const KeyOutput = struct {
    key: []const u8,
    output: u32,
};

pub const BuiltFst = struct {
    fst: fst.Result,
    visit_budget: u32,
};

const none = std.math.maxInt(u32);
const max_intern_slots: usize = 65536;
const max_budget: u64 = std.math.maxInt(u32) / 4;

const Slot = struct {
    hash: u64,
    address: u32,
};

const PendingArc = struct {
    label: u8,
    target: u32,
    min_output: u32,
};

const UncompiledNode = struct {
    incoming_label: u8 = 0,
    final: ?u32 = null,
    arc_start: usize = 0,
};

fn hashNode(final: ?u32, arcs: []const fst.Arc) u64 {
    var hash = std.hash.Wyhash.init(0);
    var buf: [4]u8 = undefined;
    hash.update(&.{if (final != null) @as(u8, 1) else 0});
    std.mem.writeInt(u32, &buf, final orelse 0, .little);
    hash.update(&buf);
    for (arcs) |arc| {
        hash.update(&.{arc.label});
        std.mem.writeInt(u32, &buf, arc.target, .little);
        hash.update(&buf);
        std.mem.writeInt(u32, &buf, arc.output, .little);
        hash.update(&buf);
    }
    return hash.final();
}

const InternTable = struct {
    slots: []Slot,
    count: usize = 0,

    fn init(a: Allocator, hint_keys: usize) !InternTable {
        const size = try std.math.ceilPowerOfTwo(usize, @min(max_intern_slots, @max(64, hint_keys *| 2)));
        const slots = try a.alloc(Slot, size);
        @memset(slots, .{ .hash = 0, .address = none });
        return .{ .slots = slots };
    }

    fn deinit(self: *InternTable, a: Allocator) void {
        a.free(self.slots);
    }

    fn reset(self: *InternTable) void {
        @memset(self.slots, .{ .hash = 0, .address = none });
        self.count = 0;
    }

    fn putOrReuse(self: *InternTable, a: Allocator, bytes: *std.ArrayList(u8), final: ?u32, arcs: []const fst.Arc) !u32 {
        if (self.count >= self.slots.len * 3 / 4) self.reset();
        const h = hashNode(final, arcs);
        const mask = self.slots.len - 1;
        var idx: usize = @intCast(h & mask);
        while (self.slots[idx].address != none) : (idx = (idx + 1) & mask) {
            const slot = self.slots[idx];
            if (slot.hash == h and fst.equivalent(bytes.items, slot.address, final, arcs)) {
                return slot.address;
            }
        }
        const max_state_bytes = @as(usize, 7) + arcs.len * 9;
        if (bytes.items.len >= none or max_state_bytes > none - bytes.items.len) return error.DictionaryTooLarge;
        const addr = try fst.appendState(bytes, a, final, arcs);
        self.slots[idx] = .{ .hash = h, .address = addr };
        self.count += 1;
        return addr;
    }
};

const BuilderState = struct {
    allocator: Allocator,
    intern: InternTable,
    frontier: std.ArrayList(UncompiledNode) = .empty,
    pending_arcs: std.ArrayList(PendingArc) = .empty,
    scratch_arcs: std.ArrayList(fst.Arc) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    unshared_nodes: u64 = 1,

    fn deinit(self: *BuilderState) void {
        self.intern.deinit(self.allocator);
        self.frontier.deinit(self.allocator);
        self.pending_arcs.deinit(self.allocator);
        self.scratch_arcs.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
    }

    fn freezeDownTo(self: *BuilderState, target_depth: usize) !void {
        while (self.frontier.items.len > target_depth + 1) {
            const node = self.frontier.pop().?;
            const compiled = try self.compileNode(node);
            try self.pending_arcs.append(self.allocator, .{
                .label = node.incoming_label,
                .target = compiled.target,
                .min_output = compiled.output,
            });
        }
    }

    fn compileNode(self: *BuilderState, node: UncompiledNode) !fst.Transition {
        const raw_arcs = self.pending_arcs.items[node.arc_start..];
        defer self.pending_arcs.shrinkRetainingCapacity(node.arc_start);

        var min_opt: ?u32 = node.final;
        for (raw_arcs) |arc| {
            min_opt = if (min_opt) |cur| @min(cur, arc.min_output) else arc.min_output;
        }
        const min_out: u32 = min_opt orelse 0;

        self.scratch_arcs.clearRetainingCapacity();
        try self.scratch_arcs.ensureTotalCapacity(self.allocator, raw_arcs.len);
        for (raw_arcs) |arc| {
            self.scratch_arcs.appendAssumeCapacity(.{
                .label = arc.label,
                .target = arc.target,
                .output = arc.min_output - min_out,
            });
        }
        const norm_final: ?u32 = if (node.final) |f| f - min_out else null;
        const addr = try self.intern.putOrReuse(self.allocator, &self.bytes, norm_final, self.scratch_arcs.items);
        return .{ .target = addr, .output = min_out };
    }
};

fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var i: usize = 0;
    while (i < limit and a[i] == b[i]) : (i += 1) {}
    return i;
}

/// Compiles strictly ascending non-empty keys into an owned output-pushed byte FST.
pub fn buildFromSorted(allocator: Allocator, items: []const KeyOutput) !BuiltFst {
    if (items.len == 0) return error.EmptyDictionary;
    var state = BuilderState{
        .allocator = allocator,
        .intern = try InternTable.init(allocator, items.len),
    };
    defer state.deinit();

    try state.frontier.append(allocator, .{});
    var prev_key: []const u8 = "";

    for (items, 0..) |item, index| {
        if (item.key.len == 0) return error.EmptySurface;
        if (item.output == none) return error.DictionaryTooLarge;
        if (index > 0 and std.mem.order(u8, prev_key, item.key) != .lt) return error.UnsortedKeys;

        const lcp = if (index == 0) 0 else commonPrefixLen(prev_key, item.key);
        try state.freezeDownTo(lcp);

        for (item.key[lcp..]) |byte| {
            state.unshared_nodes += 1;
            if (state.unshared_nodes > max_budget) return error.DictionaryTooLarge;
            try state.frontier.append(allocator, .{
                .incoming_label = byte,
                .arc_start = state.pending_arcs.items.len,
            });
        }
        state.frontier.items[state.frontier.items.len - 1].final = item.output;
        prev_key = item.key;
    }

    try state.freezeDownTo(0);
    const root_node = state.frontier.pop().?;
    const root = try state.compileNode(root_node);
    const owned_bytes = try state.bytes.toOwnedSlice(allocator);
    return .{
        .fst = .{ .bytes = owned_bytes, .root = root.target, .output = root.output },
        .visit_budget = @intCast(state.unshared_nodes),
    };
}

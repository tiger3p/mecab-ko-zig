// SPDX-License-Identifier: BSD-3-Clause
// MeCab-ko one-best connection and stable tie order.
// Copyright(C) 2001-2011 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
const std = @import("std");
const snapshot_records = @import("../internal/snapshot_records.zig");
const candidates = @import("candidates.zig");
const dictionary = @import("../lexicon/dictionary.zig");
const Allocator = std.mem.Allocator;
// Original exclusive positive bound, including hosts with a 64-bit C long.
const native_cost_ceiling: i64 = 2147483647;
const CostRange = enum { native, wide };
const EntryStorage = enum { decoded, mixed };
const Costs = @import("../lexicon/costs.zig").Costs;
const connection_batch = @import("connection_batch.zig");

pub const Token = struct {
    span: dictionary.Span,
    rlength: usize,
    char_type: u8,
    status: u8,
    entry: dictionary.Entry,
    cost: i64,
};
pub const Result = struct { input: []const u8, tokens: []const Token, total_cost: i64 };
const sentinel = dictionary.Entry{ .lc = 0, .rc = 0, .pos_id = 0, .word_cost = 0, .feature = "" };
// No allocated Node array can contain maxInt(usize) elements: each element is
// larger than one byte. This sentinel removes optional-index payload/tag storage.
const no_node = std.math.maxInt(usize);
const Node = struct {
    cost: i64,
    previous: usize,
    entry: dictionary.EntryRef,
    // Pending endpoint: next Node index. After preparePredecessors: live refs.
    // A pending Node cannot acquire children until its endpoint is expanded.
    link: usize,
    surface_length: u16,
    rlength: u16,
    char_type: u8,
    status: u8,

    fn token(self: Node, end: usize, comptime storage: EntryStorage) Token {
        return .{
            .span = .{ .start = end - self.surface_length, .end = end },
            .rlength = self.rlength,
            .char_type = self.char_type,
            .status = self.status,
            .entry = if (storage == .decoded) self.entry.decodedPointer().* else self.entry.value(),
            .cost = self.cost,
        };
    }
};
const Predecessor = connection_batch.Predecessor;
const Best = connection_batch.Best;
const Frontier = struct { items: []const Predecessor, minimum_cost: i64, maximum_cost: i64 };
const Expansion = struct { last_reachable: usize, frontier: Frontier };
const Pending = struct { node: Node, end: usize, edge: Costs.PreparedEdge };

fn pathCost(previous: i64, edge: i64) !i64 {
    if (edge < std.math.minInt(i32) or edge > std.math.maxInt(i32)) return error.EdgeCostOutOfRange;
    return std.math.add(i64, previous, edge) catch error.CostOverflow;
}

fn provenCostRange(minimum: i64, bias: i64) bool {
    return bias >= @as(i64, std.math.minInt(i32)) - std.math.minInt(i16) and
        bias <= @as(i64, std.math.maxInt(i32)) - std.math.maxInt(i16) and
        minimum >= std.math.minInt(i64) - @as(i64, std.math.minInt(i32));
}

// The caller first proves i32 edges and both i64 accumulation bounds.
// Under those bounds the widened final-range additions cannot overflow i64.
fn provenNarrowRange(frontier: Frontier, bias: i64) bool {
    return frontier.items.len >= 8 and frontier.items.len <= std.math.maxInt(u32) and
        frontier.minimum_cost + bias + std.math.minInt(i16) >= std.math.minInt(i32) and
        frontier.maximum_cost + bias + std.math.maxInt(i16) <= std.math.maxInt(i32);
}

// The proof bounds final values, not intermediates or stored i64 costs. Modular
// i32 addition recovers the exact final signed value even across intermediate
// overflow. Slots refer to frontier order, never recycled lattice Node indices.
fn chooseProven32(previous: []const Predecessor, edge: Costs.PreparedEdge) !Best {
    const V = @Vector(8, i32);
    const I = @Vector(8, u32);
    const no_slot = std.math.maxInt(u32);
    const bias: i32 = @truncate(edge.bias);
    var costs: V = @splat(native_cost_ceiling);
    var slots: I = @splat(no_slot);
    var offset: usize = 0;
    while (previous.len - offset >= 8) : (offset += 8) {
        var values: V = undefined;
        inline for (0..8) |lane| {
            const node = previous[offset + lane];
            values[lane] = @as(i32, @truncate(node.cost)) +% @as(i32, edge.row[node.right_context]) +% bias;
        }
        const ranks: I = @as(I, @splat(@intCast(offset))) + I{ 0, 1, 2, 3, 4, 5, 6, 7 };
        slots = @select(u32, values < costs, ranks, slots);
        costs = @min(costs, values);
    }
    var cost = @reduce(.Min, costs);
    var slot = @reduce(.Min, @select(u32, costs == @as(V, @splat(cost)), slots, @as(I, @splat(no_slot))));
    for (previous[offset..], offset..) |node, rank| {
        const value = @as(i32, @truncate(node.cost)) +% @as(i32, edge.row[node.right_context]) +% bias;
        if (value < cost) {
            cost = value;
            slot = @intCast(rank);
        }
    }
    return .{ .index = previous[if (slot == no_slot) return error.PathCostLimitExceeded else slot].index, .cost = cost };
}

// Call only after candidate-wide arithmetic proof and immutable context validation.
// Independent lanes retain the first slot for ties. The final minimum slot across
// lanes restores the original global predecessor order, including the scalar tail.
fn chooseProven(previous: []const Predecessor, edge: Costs.PreparedEdge, comptime range: CostRange) !Best {
    const V = @Vector(4, i64);
    const I = @Vector(4, usize);
    var costs: V = @splat(if (range == .native) native_cost_ceiling else std.math.maxInt(i64));
    var slots: I = @splat(no_node);
    var offset: usize = 0;
    while (previous.len - offset >= 4) : (offset += 4) {
        var values: V = undefined;
        inline for (0..4) |lane| {
            const node = previous[offset + lane];
            values[lane] = node.cost + (@as(i64, edge.row[node.right_context]) + edge.bias);
        }
        const ranks: I = @as(I, @splat(offset)) + I{ 0, 1, 2, 3 };
        const first = if (range == .wide) slots == @as(I, @splat(no_node)) else @as(@Vector(4, bool), @splat(false));
        slots = @select(usize, (values < costs) | first, ranks, slots);
        costs = @min(costs, values);
    }
    var cost = @reduce(.Min, costs);
    var slot = @reduce(.Min, @select(usize, costs == @as(V, @splat(cost)), slots, @as(I, @splat(no_node))));
    for (previous[offset..], offset..) |node, rank| {
        const value = node.cost + (@as(i64, edge.row[node.right_context]) + edge.bias);
        if (value < cost or (range == .wide and slot == no_node)) {
            cost = value;
            slot = rank;
        }
    }
    return .{ .index = previous[if (slot == no_node) return error.PathCostLimitExceeded else slot].index, .cost = cost };
}

// Selection depends only on immutable costs and one ordered frozen frontier.
fn choose(costs: *const Costs, frontier: Frontier, entry: dictionary.Entry, has_space: bool) !Best {
    var best: usize = no_node;
    var cost: i64 = native_cost_ceiling;
    const edge_cost = try costs.prepareEdge(entry, has_space);
    // Immutable dictionary/model validation already establishes context IDs.
    // Candidate bias bounds guarantee i32 edges; the frontier minimum and
    // native positive ceiling establish i64 accumulation bounds.
    if (provenCostRange(frontier.minimum_cost, edge_cost.bias)) {
        if (provenNarrowRange(frontier, edge_cost.bias)) return chooseProven32(frontier.items, edge_cost);
        return chooseProven(frontier.items, edge_cost, .native);
    }
    for (frontier.items) |node| {
        const edge = try edge_cost.edge(node.right_context);
        const candidate_cost = try pathCost(node.cost, edge);
        if (candidate_cost < cost) {
            best = node.index;
            cost = candidate_cost;
        }
    }
    return .{ .index = if (best == no_node) return error.PathCostLimitExceeded else best, .cost = cost };
}

// Wide accumulation retains the native i32 edge contract. The full frontier
// bounds prove both signed i64 ends before SIMD. Extreme values use ordered
// checked arithmetic so even overflow on a losing predecessor is reported.
fn chooseWide(costs: *const Costs, frontier: Frontier, entry: dictionary.Entry, has_space: bool) !Best {
    const edge_cost = try costs.prepareEdge(entry, has_space);
    if (provenCostRange(frontier.minimum_cost, edge_cost.bias) and
        frontier.maximum_cost <= std.math.maxInt(i64) - @as(i64, std.math.maxInt(i32)))
    {
        if (provenNarrowRange(frontier, edge_cost.bias) and
            frontier.maximum_cost + edge_cost.bias + std.math.maxInt(i16) < native_cost_ceiling)
            return chooseProven32(frontier.items, edge_cost);
        return chooseProven(frontier.items, edge_cost, .wide);
    }
    var best: usize = no_node;
    var cost: i64 = std.math.maxInt(i64);
    for (frontier.items) |node| {
        const edge = try edge_cost.edge(node.right_context);
        const candidate_cost = try pathCost(node.cost, edge);
        if (best == no_node or candidate_cost < cost) {
            best = node.index;
            cost = candidate_cost;
        }
    }
    return .{ .index = if (best == no_node) return error.PathCostLimitExceeded else best, .cost = cost };
}

/// All mutable lattice state belongs to one request worker. Never copy an owning worker.
pub const Worker = struct {
    allocator: Allocator,
    candidates: candidates.Worker,
    nodes: std.ArrayList(Node) = .empty,
    end_heads: std.ArrayList(usize) = .empty,
    tokens: std.ArrayList(Token) = .empty,
    predecessors: std.ArrayList(Predecessor) = .empty,
    free_head: usize = no_node,
    total_cost: i64 = 0,
    has_result: bool = false,

    pub fn init(a: Allocator) Worker {
        return .{ .allocator = a, .candidates = candidates.Worker.init(a) };
    }
    pub fn deinit(self: *Worker) void {
        self.candidates.deinit();
        self.nodes.deinit(self.allocator);
        self.end_heads.deinit(self.allocator);
        self.tokens.deinit(self.allocator);
        self.predecessors.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn reset(self: *Worker) void {
        self.candidates.reset();
        self.nodes.clearRetainingCapacity();
        self.end_heads.clearRetainingCapacity();
        self.tokens.clearRetainingCapacity();
        self.predecessors.clearRetainingCapacity();
        self.free_head = no_node;
        self.total_cost = 0;
        self.has_result = false;
    }
    // Freeze this position's predecessor order before appending future nodes.
    // Candidate loops then read a compact contiguous frontier without repeatedly
    // following endpoint links through the larger lattice.
    fn preparePredecessors(self: *Worker, head: usize, comptime storage: EntryStorage) !Frontier {
        self.predecessors.clearRetainingCapacity();
        var minimum_cost: i64 = std.math.maxInt(i64);
        var maximum_cost: i64 = std.math.minInt(i64);
        var current = head;
        while (current != no_node) {
            const node = &self.nodes.items[current];
            const next = node.link;
            minimum_cost = @min(minimum_cost, node.cost);
            maximum_cost = @max(maximum_cost, node.cost);
            try self.predecessors.append(self.allocator, .{ .cost = node.cost, .index = current, .right_context = if (storage == .decoded) node.entry.decodedPointer().rc else node.entry.right() });
            // Every pending Node owns one endpoint root. BOS also keeps its anchor.
            node.link = if (current == 0) 2 else 1;
            current = next;
        }
        return .{ .items = self.predecessors.items, .minimum_cost = minimum_cost, .maximum_cost = maximum_cost };
    }
    // Candidate validation bounds every forward edge to 65535 bytes. A power-of-
    // two ring covering the whole input or exceeding that distance cannot alias
    // two pending endpoints.
    fn headIndex(self: *const Worker, position: usize) usize {
        return position & (self.end_heads.items.len - 1);
    }
    fn appendNode(self: *Worker, node: Node) !usize {
        const index = if (self.free_head == no_node) blk: {
            const index = self.nodes.items.len;
            try self.nodes.append(self.allocator, node);
            break :blk index;
        } else blk: {
            const index = self.free_head;
            self.free_head = self.nodes.items[index].previous;
            self.nodes.items[index] = node;
            break :blk index;
        };
        self.nodes.items[node.previous].link += 1;
        return index;
    }
    // Release only after every outgoing candidate acquired its parent reference.
    // Iteration, rather than recursion, handles arbitrarily long dead paths.
    fn releaseNode(self: *Worker, index: usize) void {
        var current = index;
        while (current != no_node) {
            const node = &self.nodes.items[current];
            node.link -= 1;
            if (node.link != 0) return;
            const previous = node.previous;
            node.previous = self.free_head;
            self.free_head = current;
            current = previous;
        }
    }
    fn releaseEndpoint(self: *Worker, position: usize) void {
        const slot = self.headIndex(position);
        self.end_heads.items[slot] = no_node;
        // preparePredecessors consumed every chain link before candidate expansion.
        // The frozen ordered indices remain valid while Node storage grows/reuses.
        for (self.predecessors.items) |node| self.releaseNode(node.index);
    }
    fn publishNode(self: *Worker, node: Node, end: usize) !void {
        const slot = self.headIndex(end);
        var pending = node;
        pending.link = self.end_heads.items[slot];
        self.end_heads.items[slot] = try self.appendNode(pending);
    }
    // Score before publication, then preserve candidate/error/prepend order.
    // Partial batches keep the existing predecessor-parallel selector.
    fn flushNodes(self: *Worker, frontier: Frontier, pending: []Pending, comptime range: CostRange) !void {
        var bests: [8]Best = undefined;
        if (pending.len == 8) {
            var edges: [8]Costs.PreparedEdge = undefined;
            for (pending, &edges) |item, *edge| edge.* = item.edge;
            bests = connection_batch.chooseEight(frontier.items, edges, frontier.minimum_cost);
        } else {
            for (pending, 0..) |item, i| {
                bests[i] = if (provenNarrowRange(frontier, item.edge.bias) and
                    (range == .native or frontier.maximum_cost + item.edge.bias + std.math.maxInt(i16) < native_cost_ceiling))
                    try chooseProven32(frontier.items, item.edge)
                else
                    try chooseProven(frontier.items, item.edge, range);
                var node = item.node;
                node.cost = bests[i].cost;
                node.previous = bests[i].index;
                try self.publishNode(node, item.end);
            }
            return;
        }
        for (pending, bests[0..pending.len]) |item, best| {
            if (range == .native and best.cost >= native_cost_ceiling) return error.PathCostLimitExceeded;
            var node = item.node;
            node.cost = best.cost;
            node.previous = best.index;
            try self.publishNode(node, item.end);
        }
    }
    fn expandPosition(self: *Worker, costs: *const Costs, position: usize, comptime range: CostRange, comptime storage: EntryStorage) !Expansion {
        var last_reachable = position;
        const groups = try self.candidates.lookupEntryGroups(position);
        const frontier = try self.preparePredecessors(self.end_heads.items[self.headIndex(position)], storage);
        const can_batch = frontier.items.len != 0 and frontier.items.len <= std.math.maxInt(u32) and
            connection_batch.provenBaseRange(frontier.minimum_cost, frontier.maximum_cost) and
            (range == .native or frontier.maximum_cost <= std.math.maxInt(i64) - @as(i64, std.math.maxInt(i32)));
        var pending: [8]Pending = undefined;
        var pending_count: usize = 0;
        // Upstream prepends every homograph. Reverse both group order and each
        // borrowed Entry range without materializing repeated candidate records.
        var remaining = groups.len;
        while (remaining != 0) {
            remaining -= 1;
            const group = groups[remaining];
            var entries = group.entries.len;
            while (entries != 0) {
                entries -= 1;
                const entry = if (storage == .decoded)
                    dictionary.EntryRef.decoded(&group.entries.decodedSlice()[entries])
                else
                    group.entries.at(entries);
                const value = if (storage == .decoded) entry.decodedPointer().* else entry.value();
                const has_space = group.rlength != group.span.end - group.span.start;
                const node = Node{
                    .surface_length = @intCast(group.span.end - group.span.start),
                    .rlength = group.rlength,
                    .char_type = group.char_type,
                    .status = group.status,
                    .entry = entry,
                    .cost = undefined,
                    .previous = undefined,
                    .link = undefined,
                };
                if (can_batch) {
                    const edge = costs.prepareEdge(value, has_space) catch |err| {
                        try self.flushNodes(frontier, pending[0..pending_count], range);
                        return err;
                    };
                    if (provenCostRange(frontier.minimum_cost, edge.bias)) {
                        pending[pending_count] = .{ .node = node, .end = group.span.end, .edge = edge };
                        pending_count += 1;
                        if (pending_count == pending.len) {
                            try self.flushNodes(frontier, &pending, range);
                            pending_count = 0;
                        }
                        continue;
                    }
                    try self.flushNodes(frontier, pending[0..pending_count], range);
                    pending_count = 0;
                }
                const best = if (range == .native)
                    try choose(costs, frontier, value, has_space)
                else
                    try chooseWide(costs, frontier, value, has_space);
                var selected = node;
                selected.cost = best.cost;
                selected.previous = best.index;
                try self.publishNode(selected, group.span.end);
                // Same enext prepend order. Node indices survive growth.
            }
            last_reachable = @max(last_reachable, group.span.end);
        }
        try self.flushNodes(frontier, pending[0..pending_count], range);
        return .{ .last_reachable = last_reachable, .frontier = frontier };
    }
    /// Invalidates earlier results even on error. Input and model snapshots remain borrowed.
    pub fn analyze(self: *Worker, model: *const candidates.Model, input: []const u8) !Result {
        return self.analyzeRange(model, input, .native);
    }
    /// Opt-in full-document i64 accumulation beyond the native positive ceiling.
    /// Preserves i32 edges, ties, exact absolute costs and checked i64 overflow.
    /// Borrow, invalidation, failure cleanup and snapshot contracts match analyze.
    pub fn analyzeWide(self: *Worker, model: *const candidates.Model, input: []const u8) !Result {
        return self.analyzeRange(model, input, .wide);
    }
    fn analyzeRange(self: *Worker, model: *const candidates.Model, input: []const u8, comptime range: CostRange) !Result {
        return if (model.has_mapped_entries) self.analyzeStorage(model, input, range, .mixed) else self.analyzeStorage(model, input, range, .decoded);
    }
    fn analyzeStorage(self: *Worker, model: *const candidates.Model, input: []const u8, comptime range: CostRange, comptime storage: EntryStorage) !Result {
        self.reset();
        errdefer self.reset();
        try self.candidates.begin(model, input);
        const positions = std.math.add(usize, input.len, 1) catch return error.InputTooLarge;
        const ring_length = try std.math.ceilPowerOfTwo(usize, @min(positions, candidates.max_candidate_bytes + 1));
        try self.end_heads.resize(self.allocator, ring_length);
        @memset(self.end_heads.items, no_node);
        try self.nodes.append(self.allocator, .{
            .surface_length = 0,
            .rlength = 0,
            .char_type = 0,
            .status = 2,
            .entry = dictionary.EntryRef.decoded(&sentinel),
            .cost = 0,
            .previous = no_node,
            .link = no_node,
        });
        self.end_heads.items[0] = 0;
        var last_reachable: usize = 0;
        var prepared_eos: ?Frontier = null;
        for (0..input.len) |position| {
            const head = self.end_heads.items[self.headIndex(position)];
            if (head == no_node) continue;
            const expansion = try self.expandPosition(model.costs, position, range, storage);
            last_reachable = @max(last_reachable, expansion.last_reachable);
            // No future endpoint remains: preserve this frontier for EOS. This
            // also avoids revisiting its ring slot in long trailing whitespace.
            if (last_reachable == position) {
                prepared_eos = expansion.frontier;
                break;
            }
            self.releaseEndpoint(position);
        }
        const final_frontier = prepared_eos orelse try self.preparePredecessors(self.end_heads.items[self.headIndex(last_reachable)], storage);
        const eos = if (range == .native)
            try choose(model.costs, final_frontier, sentinel, false)
        else
            try chooseWide(model.costs, final_frontier, sentinel, false);
        try self.materializeTokens(eos.index, last_reachable, storage);
        self.total_cost = eos.cost;
        self.has_result = true;
        return self.result();
    }
    // Count the retained chain once so first-use output needs no geometric
    // reserve or growing-array copies. Fill forward slots from the backtrace;
    // no final Token reversal is needed. Existing capacity remains reusable.
    fn materializeTokens(self: *Worker, leaf: usize, last_reachable: usize, comptime storage: EntryStorage) !void {
        var count: usize = 0;
        var index = leaf;
        while (index != 0) {
            count += 1;
            index = self.nodes.items[index].previous;
        }
        try self.tokens.ensureTotalCapacityPrecise(self.allocator, count);
        const tokens = self.tokens.addManyAsSliceAssumeCapacity(count);
        var remaining = count;
        index = leaf;
        // rlength includes leading space. Absolute ends start at the final
        // reachable endpoint, which can precede trailing whitespace.
        var end = last_reachable;
        while (index != 0) {
            const node = self.nodes.items[index];
            remaining -= 1;
            tokens[remaining] = node.token(end, storage);
            end -= node.rlength;
            index = node.previous;
        }
    }
    pub fn result(self: *const Worker) !Result {
        if (!self.has_result) return error.NoResult;
        return .{ .input = self.candidates.input, .tokens = self.tokens.items, .total_cost = self.total_cost };
    }
    pub fn snapshot(self: *const Worker, a: Allocator) !OwnedResult {
        const view = try self.result();
        const input = try a.dupe(u8, view.input);
        errdefer a.free(input);
        const tokens = try snapshot_records.clone(Token, a, view.tokens);
        return .{ .allocator = a, .value = .{ .input = input, .tokens = tokens, .total_cost = view.total_cost } };
    }
};
pub const OwnedResult = struct {
    allocator: Allocator,
    value: Result,
    pub fn deinit(self: *OwnedResult) void {
        snapshot_records.free(Token, self.allocator, self.value.tokens);
        self.allocator.free(self.value.input);
        self.* = undefined;
    }
};

test "checked path arithmetic rejects native edge overflow and signed cumulative overflow" {
    const t = std.testing;
    try t.expectError(error.EdgeCostOutOfRange, pathCost(0, 2147483648));
    try t.expectError(error.EdgeCostOutOfRange, pathCost(0, -2147483649));
    try t.expectError(error.CostOverflow, pathCost(std.math.minInt(i64), -1));
    try t.expectError(error.CostOverflow, pathCost(std.math.maxInt(i64), 1));
    try t.expectEqual(@as(i64, -3000000000), try pathCost(-2000000000, -1000000000));
}

test "candidate range proof uses inclusive bounds" {
    const t = std.testing;
    const minimum = std.math.minInt(i64) + 2147483648;
    try t.expect(provenCostRange(minimum, -2147450880));
    try t.expect(provenCostRange(minimum, 2147450880));
    try t.expect(!provenCostRange(minimum - 1, 0));
    try t.expect(!provenCostRange(0, -2147450881));
    try t.expect(!provenCostRange(0, 2147450881));
}

test "narrow final range proof keeps inclusive bounds and small frontiers wide" {
    const t = std.testing;
    const items: [8]Predecessor = @splat(.{ .cost = 0, .index = 0, .right_context = 0 });
    var frontier = Frontier{
        .items = &items,
        .minimum_cost = @as(i64, std.math.minInt(i32)) - std.math.minInt(i16),
        .maximum_cost = @as(i64, std.math.maxInt(i32)) - std.math.maxInt(i16),
    };
    try t.expect(provenNarrowRange(frontier, 0));
    frontier.minimum_cost -= 1;
    try t.expect(!provenNarrowRange(frontier, 0));
    frontier.minimum_cost += 1;
    frontier.maximum_cost += 1;
    try t.expect(!provenNarrowRange(frontier, 0));
    frontier.maximum_cost -= 1;
    frontier.items = items[0..7];
    try t.expect(!provenNarrowRange(frontier, 0));
    frontier.items = items[0..0];
    try t.expect(!provenNarrowRange(frontier, 0));
}

test "narrow SIMD preserves original slot ties across eight lanes blocks and tails" {
    const t = std.testing;
    const row = [_]i16{ -32768, 32767, -8, 8 };
    const edge = Costs.PreparedEdge{ .row = &row, .bias = 17 };
    var items: [49]Predecessor = undefined;
    for (8..items.len + 1) |count| {
        for (0..count) |first| {
            for (items[0..count], 0..) |*node, i| {
                const rc: u16 = @intCast(i % row.len);
                const expected: i64 = if (i >= first) -12345 else 45;
                node.* = .{ .index = 1000 - i, .right_context = rc, .cost = expected - row[rc] - edge.bias };
            }
            const best = try chooseProven32(items[0..count], edge);
            try t.expectEqual(1000 - first, best.index);
            try t.expectEqual(@as(i64, -12345), best.cost);
        }
    }
}

test "narrow slots return full usize lattice indices" {
    const t = std.testing;
    const index: usize = if (@sizeOf(usize) == 8) (@as(usize, 1) << 33) + 19 else 1019;
    const previous: [8]Predecessor = @splat(.{ .cost = 7, .index = index, .right_context = 0 });
    const row = [_]i16{3};
    const best = try chooseProven32(&previous, .{ .row = &row, .bias = 0 });
    try t.expectEqual(index, best.index);
    try t.expectEqual(@as(i64, 10), best.cost);
}

test "frontier preparation collects maximum before selecting a wide positive path" {
    const t = std.testing;
    var worker = Worker.init(t.allocator);
    defer worker.deinit();
    const base = Node{
        .cost = -100,
        .previous = 0,
        .entry = dictionary.EntryRef.decoded(&sentinel),
        .link = no_node,
        .surface_length = 0,
        .rlength = 0,
        .char_type = 0,
        .status = 2,
    };
    try worker.nodes.append(t.allocator, base);
    for (1..9) |index| {
        var node = base;
        if (index == 8) node.cost = 2147483646;
        if (index < 8) node.link = index + 1;
        try worker.nodes.append(t.allocator, node);
    }
    const frontier = try worker.preparePredecessors(1, .decoded);
    try t.expectEqual(@as(i64, -100), frontier.minimum_cost);
    try t.expectEqual(@as(i64, 2147483646), frontier.maximum_cost);
    try t.expect(!provenNarrowRange(frontier, 17));
    const row = [_]i16{32767};
    const costs = Costs{ .allocator = t.allocator, .right_count = 1, .left_count = 1, .values = &row, .penalties = &.{} };
    var entry = sentinel;
    entry.word_cost = 17;
    const best = try choose(&costs, frontier, entry, false);
    try t.expectEqual(@as(usize, 1), best.index);
    try t.expectEqual(@as(i64, 32684), best.cost);
}

test "narrow SIMD wraps intermediates while preserving exact final costs and ceiling" {
    const t = std.testing;
    const Penalty = @import("../lexicon/costs.zig").Penalty;
    const cases = [_]struct { previous: i64, transition: i16, bias: i32, expected: i64 }{
        .{ .previous = 2147483646, .transition = 32767, .bias = -40000, .expected = 2147476413 },
        .{ .previous = -3000000000, .transition = -32768, .bias = 1000000000, .expected = -2000032768 },
        .{ .previous = -2147450880, .transition = -32768, .bias = 0, .expected = -2147483648 },
        .{ .previous = 2147450879, .transition = 32767, .bias = 0, .expected = 2147483646 },
    };
    for (cases) |case| {
        const row = [_]i16{case.transition};
        const penalties = [_]Penalty{.{ .pos_id = 0, .cost = case.bias }};
        const costs = Costs{ .allocator = t.allocator, .right_count = 1, .left_count = 1, .values = &row, .penalties = &penalties };
        const previous: [9]Predecessor = @splat(.{ .cost = case.previous, .index = 77, .right_context = 0 });
        const frontier = Frontier{ .items = &previous, .minimum_cost = case.previous, .maximum_cost = case.previous };
        try t.expect(provenCostRange(case.previous, case.bias));
        try t.expect(provenNarrowRange(frontier, case.bias));
        try t.expectEqual(case.expected, (try choose(&costs, frontier, sentinel, true)).cost);
    }
    const row = [_]i16{1};
    const previous: [8]Predecessor = @splat(.{ .cost = 2147483646, .index = 77, .right_context = 0 });
    try t.expectError(error.PathCostLimitExceeded, chooseProven32(&previous, .{ .row = &row, .bias = 0 }));
}

test "narrow final fit cannot suppress a native edge overflow or wide negative result" {
    const t = std.testing;
    const Penalty = @import("../lexicon/costs.zig").Penalty;
    const row = [_]i16{32767};
    const penalties = [_]Penalty{.{ .pos_id = 0, .cost = 2147450881 }};
    const costs = Costs{ .allocator = t.allocator, .right_count = 1, .left_count = 1, .values = &row, .penalties = &penalties };
    var previous: [8]Predecessor = @splat(.{ .cost = -100000, .index = 77, .right_context = 0 });
    var frontier = Frontier{ .items = &previous, .minimum_cost = -100000, .maximum_cost = -100000 };
    try t.expect(provenNarrowRange(frontier, penalties[0].cost));
    try t.expectError(error.EdgeCostOutOfRange, choose(&costs, frontier, sentinel, true));
    for (&previous) |*node| node.cost = -3000000000;
    frontier.minimum_cost = -3000000000;
    frontier.maximum_cost = -3000000000;
    try t.expect(!provenNarrowRange(frontier, 0));
    try t.expectEqual(@as(i64, -2999967233), (try choose(&costs, frontier, sentinel, false)).cost);
}

test "parallel minimum preserves global first tie across lanes blocks and tails" {
    const t = std.testing;
    const row = [_]i16{ -32768, 32767, -8, 8 };
    const edge = @import("../lexicon/costs.zig").Costs.PreparedEdge{ .row = &row, .bias = 17 };
    var items: [49]Predecessor = undefined;
    for (1..items.len + 1) |count| {
        for (0..count) |first| {
            for (items[0..count], 0..) |*node, i| {
                const rc: u16 = @intCast(i % row.len);
                const expected: i64 = if (i >= first) -12345 else 45;
                node.* = .{ .index = i + 100, .right_context = rc, .cost = expected - row[rc] - edge.bias };
            }
            const best = try chooseProven(items[0..count], edge, .native);
            try t.expectEqual(first + 100, best.index);
            try t.expectEqual(@as(i64, -12345), best.cost);
        }
    }
    try t.expectError(error.PathCostLimitExceeded, chooseProven(&.{}, edge, .native));
    items[0] = .{ .index = 0, .right_context = 0, .cost = @as(i64, 2147483647) - row[0] - edge.bias };
    try t.expectError(error.PathCostLimitExceeded, chooseProven(items[0..1], edge, .native));
}

test "proven vector minimum reaches i64 floor and checked fallback preserves later errors" {
    const t = std.testing;
    const Penalty = @import("../lexicon/costs.zig").Penalty;
    const row = [_]i16{std.math.minInt(i16)};
    const edge = Costs.PreparedEdge{ .row = &row, .bias = -2147450880 };
    var previous: [4]Predecessor = @splat(.{ .cost = std.math.minInt(i64) + 2147483648, .index = 7, .right_context = 0 });
    try t.expectEqual(@as(i64, std.math.minInt(i64)), (try chooseProven(&previous, edge, .native)).cost);
    const penalties = [_]Penalty{.{ .pos_id = 0, .cost = -2147450880 }};
    const costs = Costs{ .allocator = t.allocator, .right_count = 1, .left_count = 1, .values = &row, .penalties = &penalties };
    previous[0].cost -= 1;
    const ordered = [_]Predecessor{ .{ .cost = 0, .index = 0, .right_context = 0 }, previous[0] };
    const frontier = Frontier{ .items = &ordered, .minimum_cost = previous[0].cost, .maximum_cost = 0 };
    try t.expectError(error.CostOverflow, choose(&costs, frontier, sentinel, true));
}

test "length-based token spans retain usize offsets and leading-space rlength" {
    const t = std.testing;
    const end: usize = if (@sizeOf(usize) == 8) (@as(usize, 1) << 33) + 7 else 100007;
    const node = Node{
        .cost = -77,
        .previous = 0,
        .link = no_node,
        .entry = dictionary.EntryRef.decoded(&sentinel),
        .surface_length = 7,
        .rlength = 12,
        .char_type = 3,
        .status = 1,
    };
    const token = node.token(end, .decoded);
    try t.expectEqual(end - 7, token.span.start);
    try t.expectEqual(end, token.span.end);
    try t.expectEqual(@as(usize, 12), token.rlength);
    try t.expectEqual(@as(i64, -77), token.cost);
    try t.expectEqual(@as(u8, 3), token.char_type);
    try t.expectEqual(@as(u8, 1), token.status);
}

test "wide SIMD retains first global tie on positive wide and negative paths" {
    const t = std.testing;
    const row = [_]i16{ -32768, 32767, -8, 8 };
    const costs = Costs{ .allocator = t.allocator, .right_count = 4, .left_count = 1, .values = &row, .penalties = &.{} };
    var entry = sentinel;
    entry.word_cost = 17;
    var items: [49]Predecessor = undefined;
    for ([_]i64{ -3000000000, -12345, 2147483647, 3000000000 }) |target| {
        for (1..items.len + 1) |count| {
            for (0..count) |first| {
                var minimum: i64 = std.math.maxInt(i64);
                var maximum: i64 = std.math.minInt(i64);
                for (items[0..count], 0..) |*node, index| {
                    const rc: u16 = @intCast(index % row.len);
                    const expected = target + @as(i64, if (index >= first) 0 else 10);
                    node.* = .{ .index = index + 100, .right_context = rc, .cost = expected - row[rc] - 17 };
                    minimum = @min(minimum, node.cost);
                    maximum = @max(maximum, node.cost);
                }
                const best = try chooseWide(&costs, .{ .items = items[0..count], .minimum_cost = minimum, .maximum_cost = maximum }, entry, false);
                try t.expectEqual(first + 100, best.index);
                try t.expectEqual(target, best.cost);
            }
        }
    }
}

test "wide SIMD accepts inclusive i64 maximum including vector blocks and tail" {
    const t = std.testing;
    const Penalty = @import("../lexicon/costs.zig").Penalty;
    const row = [_]i16{32767};
    const penalties = [_]Penalty{.{ .pos_id = 0, .cost = 2147450880 }};
    const costs = Costs{ .allocator = t.allocator, .right_count = 1, .left_count = 1, .values = &row, .penalties = &penalties };
    const base = std.math.maxInt(i64) - @as(i64, std.math.maxInt(i32));
    const index = std.math.maxInt(usize) - 1;
    var items: [9]Predecessor = undefined;
    for (&items, 0..) |*node, rank| node.* = .{ .cost = base, .index = index - rank, .right_context = 0 };
    for (1..items.len + 1) |count| {
        const best = try chooseWide(&costs, .{ .items = items[0..count], .minimum_cost = base, .maximum_cost = base }, sentinel, true);
        try t.expectEqual(index, best.index);
        try t.expectEqual(@as(i64, std.math.maxInt(i64)), best.cost);
    }
}

test "wide checked fallback reports overflow and edge errors on losing predecessors" {
    const t = std.testing;
    const row = [_]i16{ 0, 1, -1 };
    const costs = Costs{ .allocator = t.allocator, .right_count = 3, .left_count = 1, .values = &row, .penalties = &.{} };
    var items = [_]Predecessor{
        .{ .cost = 0, .index = 1, .right_context = 0 },
        .{ .cost = std.math.maxInt(i64), .index = 2, .right_context = 1 },
    };
    var frontier = Frontier{ .items = &items, .minimum_cost = 0, .maximum_cost = std.math.maxInt(i64) };
    try t.expectError(error.CostOverflow, chooseWide(&costs, frontier, sentinel, false));
    items[1].cost = std.math.minInt(i64);
    items[1].right_context = 2;
    frontier.minimum_cost = std.math.minInt(i64);
    frontier.maximum_cost = 0;
    try t.expectError(error.CostOverflow, chooseWide(&costs, frontier, sentinel, false));
    const Penalty = @import("../lexicon/costs.zig").Penalty;
    const penalties = [_]Penalty{.{ .pos_id = 0, .cost = std.math.maxInt(i32) }};
    var bounded = costs;
    bounded.penalties = &penalties;
    items[1].cost = -3000000000;
    items[1].right_context = 1;
    frontier.minimum_cost = items[1].cost;
    try t.expectError(error.EdgeCostOutOfRange, chooseWide(&bounded, frontier, sentinel, true));
    items[1].right_context = 3;
    try t.expectError(error.InvalidContextId, chooseWide(&bounded, frontier, sentinel, true));
}

test "wide floor and extreme stored values returning inward remain valid" {
    const t = std.testing;
    const Penalty = @import("../lexicon/costs.zig").Penalty;
    const row = [_]i16{std.math.minInt(i16)};
    const penalties = [_]Penalty{.{ .pos_id = 0, .cost = -2147450880 }};
    const costs = Costs{ .allocator = t.allocator, .right_count = 1, .left_count = 1, .values = &row, .penalties = &penalties };
    const base = std.math.minInt(i64) + 2147483648;
    const items: [9]Predecessor = @splat(.{ .cost = base, .index = 3, .right_context = 0 });
    try t.expectEqual(@as(i64, std.math.minInt(i64)), (try chooseWide(&costs, .{ .items = &items, .minimum_cost = base, .maximum_cost = base }, sentinel, true)).cost);
    const inward = [_]Predecessor{.{ .cost = std.math.maxInt(i64), .index = 77, .right_context = 0 }};
    try t.expectEqual(@as(i64, std.math.maxInt(i64) - 2147483648), (try chooseWide(&costs, .{ .items = &inward, .minimum_cost = inward[0].cost, .maximum_cost = inward[0].cost }, sentinel, true)).cost);
}

test "mapped references preserve compact node and group storage" {
    const t = std.testing;
    try t.expectEqual(@sizeOf(usize), @sizeOf(dictionary.EntryRef));
    try t.expectEqual(@sizeOf([]const dictionary.Entry), @sizeOf(dictionary.EntryRange));
    try t.expectEqual(@sizeOf(candidates.LatticeGroup), @sizeOf(candidates.EntryGroup));
    if (@sizeOf(usize) == 8) try t.expectEqual(@as(usize, 40), @sizeOf(Node));
}

test "batch partial publication reports earlier OOM before later native ceiling" {
    const t = std.testing;
    var worker = Worker.init(t.allocator);
    defer worker.deinit();
    try worker.nodes.ensureTotalCapacityPrecise(t.allocator, 1);
    try worker.end_heads.resize(t.allocator, 1);
    worker.end_heads.items[0] = no_node;
    const node = Node{
        .cost = 0,
        .previous = 0,
        .entry = dictionary.EntryRef.decoded(&sentinel),
        .link = 1,
        .surface_length = 1,
        .rlength = 1,
        .char_type = 0,
        .status = 0,
    };
    try worker.nodes.append(t.allocator, node);
    const row = [_]i16{0};
    const prior = [_]Predecessor{.{ .cost = 1000000000, .index = 0, .right_context = 0 }};
    const frontier = Frontier{ .items = &prior, .minimum_cost = 1000000000, .maximum_cost = 1000000000 };
    var pending: [2]Pending = .{
        .{ .node = node, .end = 0, .edge = .{ .row = &row, .bias = 0 } },
        .{ .node = node, .end = 0, .edge = .{ .row = &row, .bias = 1200000000 } },
    };
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    worker.allocator = failing.allocator();
    try t.expectError(error.OutOfMemory, worker.flushNodes(frontier, &pending, .native));
}

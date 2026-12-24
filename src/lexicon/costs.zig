// SPDX-License-Identifier: BSD-3-Clause
// MeCab-ko connector layout and costs.
// Copyright(C) 2001-2006 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
const std = @import("std");
const Allocator = std.mem.Allocator;
const Entry = @import("dictionary.zig").Entry;
pub const Penalty = struct { pos_id: u16, cost: i32 };

fn validateDigits(digits: []const u8, radix: u8) !void {
    if (digits.len == 0) return error.InvalidPenalty;
    for (digits) |byte| {
        const digit: u8 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return error.InvalidPenalty,
        };
        if (digit >= radix) return error.InvalidPenalty;
    }
}

// Match C base-0 decimal/0-prefixed octal/0x hex, but reject trailing junk and overflow.
fn number(comptime T: type, input: []const u8) !T {
    var digits = std.mem.trim(u8, input, " \t");
    if (digits.len == 0) return error.InvalidPenalty;
    const negative = digits[0] == '-';
    if (negative or digits[0] == '+') digits = digits[1..];
    var radix: u8 = 10;
    if (digits.len > 1 and digits[0] == '0') {
        radix = 8;
        digits = digits[1..];
        if (digits[0] == 'x' or digits[0] == 'X') {
            radix = 16;
            digits = digits[1..];
        }
    }
    try validateDigits(digits, radix);
    const magnitude = std.fmt.parseInt(i64, digits, radix) catch return error.InvalidPenalty;
    return std.math.cast(T, if (negative) -magnitude else magnitude) orelse error.InvalidPenalty;
}

const MatrixDimensions = struct { right: u16, left: u16 };
const DecodedMatrix = struct { right: u16, left: u16, values: []i16 };

fn matrixDimensions(bytes: []const u8) !MatrixDimensions {
    if (bytes.len < 4) return error.InvalidMatrix;
    const right = std.mem.readInt(u16, bytes[0..2], .little);
    const left = std.mem.readInt(u16, bytes[2..4], .little);
    const count = @as(u64, right) * left;
    if (right == 0 or left == 0 or count * 2 + 4 != bytes.len) return error.InvalidMatrix;
    return .{ .right = right, .left = left };
}

fn decodeMatrix(a: Allocator, bytes: []const u8) !DecodedMatrix {
    const dimensions = try matrixDimensions(bytes);
    const count = @as(usize, dimensions.right) * dimensions.left;
    const values = try a.alloc(i16, @intCast(count));
    errdefer a.free(values);
    for (values, 0..) |*v, i| v.* = std.mem.readInt(i16, bytes[4 + i * 2 ..][0..2], .little);
    return .{ .right = dimensions.right, .left = dimensions.left, .values = values };
}

fn parsePenalties(a: Allocator, penalty_text: []const u8) ![]Penalty {
    var penalties: std.ArrayList(Penalty) = .empty;
    defer penalties.deinit(a);
    // The original has 512-byte/64-field fixed buffers; reject truncation and odd fields.
    if (penalty_text.len > 511) return error.InvalidPenalty;
    const text = std.mem.trim(u8, penalty_text, " \t\r\n");
    if (text.len > 0) {
        var fields = std.mem.splitScalar(u8, text, ',');
        while (fields.next()) |id| {
            const cost = fields.next() orelse return error.InvalidPenalty;
            if (penalties.items.len == 32) return error.InvalidPenalty;
            const pos = try number(u16, id);
            const value = try number(i32, cost);
            try penalties.append(a, .{ .pos_id = pos, .cost = value });
        }
    }
    return penalties.toOwnedSlice(a);
}

/// Owns decoded immutable costs and penalties. IDs are previous-right, next-left.
pub const Costs = struct {
    allocator: Allocator,
    right_count: u16,
    left_count: u16,
    values: []const i16,
    penalties: []const Penalty,
    // initOwned values borrow this allocation; legacy init values own their typed slice.
    owned_matrix_bytes: ?[]const u8 = null,
    borrows_values: bool = false,

    pub fn init(a: Allocator, bytes: []const u8, penalty_text: []const u8) !Costs {
        const matrix = try decodeMatrix(a, bytes);
        errdefer a.free(matrix.values);
        const penalties = try parsePenalties(a, penalty_text);
        return .{ .allocator = a, .right_count = matrix.right, .left_count = matrix.left, .values = matrix.values, .penalties = penalties };
    }
    /// Consumes allocator-owned bytes on success AND failure; caller relinquishes aliases.
    /// Aligned storage is decoded in place. Unaligned allocators keep the copy path.
    /// The allocation retains four unused trailing bytes; no shrink/copy is needed.
    pub fn initOwned(a: Allocator, bytes: []u8, penalty_text: []const u8) !Costs {
        if (@intFromPtr(bytes.ptr) % @alignOf(i16) != 0) {
            defer a.free(bytes);
            return init(a, bytes, penalty_text);
        }
        errdefer a.free(bytes);
        const dimensions = try matrixDimensions(bytes);
        const penalties = try parsePenalties(a, penalty_text);
        const count = @as(usize, dimensions.right) * dimensions.left;
        const values = @as([*]i16, @ptrCast(@alignCast(bytes.ptr)))[0..count];
        // Forward decoding writes only before the next unread source value.
        // Every i16 bit pattern is valid; shape was checked before reinterpretation.
        for (values, 0..) |*v, i| v.* = std.mem.readInt(i16, bytes[4 + i * 2 ..][0..2], .little);
        return .{
            .allocator = a,
            .right_count = dimensions.right,
            .left_count = dimensions.left,
            .values = values,
            .penalties = penalties,
            .owned_matrix_bytes = bytes,
        };
    }
    /// Borrows aligned little-endian matrix storage; owns parsed penalties.
    /// Caller keeps bytes immutable/alive through deinit and every model/worker borrow.
    /// Unaligned or big-endian input uses the independent-copy path. Failure never consumes bytes.
    pub fn initBorrowed(a: Allocator, bytes: []const u8, penalty_text: []const u8) !Costs {
        if (@import("builtin").cpu.arch.endian() != .little or @intFromPtr(bytes.ptr) % @alignOf(i16) != 0)
            return init(a, bytes, penalty_text);
        const dimensions = try matrixDimensions(bytes);
        const penalties = try parsePenalties(a, penalty_text);
        const count = @as(usize, dimensions.right) * dimensions.left;
        const values = @as([*]const i16, @ptrCast(@alignCast(bytes[4..].ptr)))[0..count];
        return .{
            .allocator = a,
            .right_count = dimensions.right,
            .left_count = dimensions.left,
            .values = values,
            .penalties = penalties,
            .borrows_values = true,
        };
    }
    pub fn deinit(self: *Costs) void {
        self.allocator.free(self.penalties);
        if (self.owned_matrix_bytes) |bytes| self.allocator.free(bytes) else if (!self.borrows_values) self.allocator.free(self.values);
        self.* = undefined;
    }
    pub fn transition(self: *const Costs, previous_right: u16, next_left: u16) !i16 {
        if (previous_right >= self.right_count or next_left >= self.left_count) return error.InvalidContextId;
        return self.values[@as(usize, previous_right) + @as(usize, self.right_count) * next_left];
    }
    pub fn spacePenalty(self: *const Costs, pos: u16, has_space: bool) i32 {
        if (has_space) for (self.penalties) |p| {
            if (p.pos_id == pos) return p.cost; // First duplicate wins, as upstream.
        };
        return 0;
    }
    /// Candidate-invariant state shared by all its predecessor transitions.
    /// Borrows this immutable Costs snapshot; never outlives it.
    pub const PreparedEdge = struct {
        row: []const i16,
        bias: i64,

        pub fn edge(self: PreparedEdge, previous_right: u16) !i64 {
            if (previous_right >= self.row.len) return error.InvalidContextId;
            return @as(i64, self.row[previous_right]) + self.bias;
        }
    };
    pub fn prepareEdge(self: *const Costs, next: Entry, has_space: bool) !PreparedEdge {
        if (next.lc >= self.left_count) return error.InvalidContextId;
        const start = @as(usize, self.right_count) * next.lc;
        return .{
            .row = self.values[start..][0..self.right_count],
            .bias = @as(i64, next.word_cost) + self.spacePenalty(next.pos_id, has_space),
        };
    }
    /// An edge only, not a cumulative path score. Widen before adding signed values.
    pub fn edge(self: *const Costs, previous_right: u16, next: Entry, has_space: bool) !i64 {
        return (try self.prepareEdge(next, has_space)).edge(previous_right);
    }
};

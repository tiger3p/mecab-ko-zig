// SPDX-License-Identifier: BSD-3-Clause
// Immutable decoded values and references to prepared, record-relative entries.
const std = @import("std");

pub const Span = struct { start: usize, end: usize };

pub const Entry = struct {
    lc: u16,
    rc: u16,
    pos_id: u16,
    word_cost: i16,
    feature: []const u8,
};

/// Borrows one immutable decoded Entry or aligned 16B prepared record. The
/// record uses a forward feature offset relative to itself, so no address fixup
/// or owner pointer is needed. The low bit is free in both validated layouts.
/// No ownership, allocation or input validation occurs in this hot reader.
pub const Ref = struct {
    address: usize,

    pub fn decoded(entry: *const Entry) Ref {
        return .{ .address = @intFromPtr(entry) };
    }
    pub fn mapped(pointer: [*]align(2) const u8) Ref {
        return .{ .address = @intFromPtr(pointer) | 1 };
    }
    pub fn isMapped(self: Ref) bool {
        return self.address & 1 != 0;
    }
    pub fn decodedPointer(self: Ref) *const Entry {
        return @ptrFromInt(self.address);
    }
    fn record(self: Ref) *const [16]u8 {
        return @ptrFromInt(self.address & ~@as(usize, 1));
    }
    pub fn right(self: Ref) u16 {
        return if (self.isMapped()) std.mem.readInt(u16, self.record()[2..4], .little) else self.decodedPointer().rc;
    }
    pub fn value(self: Ref) Entry {
        if (!self.isMapped()) return self.decodedPointer().*;
        const bytes = self.record();
        const offset = std.mem.readInt(u32, bytes[8..12], .little);
        const length = std.mem.readInt(u32, bytes[12..16], .little);
        const feature: [*]const u8 = @ptrFromInt((self.address & ~@as(usize, 1)) + offset);
        return .{
            .lc = std.mem.readInt(u16, bytes[0..2], .little),
            .rc = std.mem.readInt(u16, bytes[2..4], .little),
            .pos_id = std.mem.readInt(u16, bytes[4..6], .little),
            .word_cost = std.mem.readInt(i16, bytes[6..8], .little),
            .feature = feature[0..length],
        };
    }
};

/// Borrowed contiguous homograph range. Both layouts retain one machine-word
/// reference and a length; no per-entry pointer array or decoded copy is owned.
pub const Range = struct {
    pub const empty: Range = .{ .first = .{ .address = 0 }, .len = 0 };
    first: Ref,
    len: usize,

    pub fn decoded(entries: []const Entry) Range {
        return .{ .first = Ref.decoded(@ptrCast(entries.ptr)), .len = entries.len };
    }
    pub fn mapped(records: []align(2) const u8) Range {
        return .{ .first = Ref.mapped(records.ptr), .len = records.len / 16 };
    }
    pub fn at(self: Range, index: usize) Ref {
        const stride: usize = if (self.first.isMapped()) 16 else @sizeOf(Entry);
        return .{ .address = self.first.address + index * stride };
    }
    pub fn decodedSlice(self: Range) []const Entry {
        std.debug.assert(!self.first.isMapped());
        if (self.len == 0) return &.{};
        const pointer: [*]const Entry = @ptrFromInt(self.first.address);
        return pointer[0..self.len];
    }
};

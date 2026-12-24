// SPDX-License-Identifier: BSD-3-Clause
// MeCab-ko char_property/ucs layout and category semantics.
// Copyright(C) 2001-2006 Taku Kudo <taku@chasen.org>
// Copyright(C) 2004-2006 Nippon Telegraph and Telephone Corporation
const std = @import("std");
const Allocator = std.mem.Allocator;
const max_categories = 18;
const category_name_bytes = 32;
const bmp_entry_count = 65535; // Native char.bin intentionally omits U+FFFF.
pub const Info = struct {
    types: u32,
    default_type: u8,
    length: u4,
    group: bool,
    invoke: bool,
    pub fn overlaps(self: Info, other: Info) bool {
        return self.types & other.types != 0;
    }
    fn decode(value: u32) Info {
        return .{ .types = value & 0x3ffff, .default_type = @truncate(value >> 18), .length = @truncate(value >> 26), .group = value & (1 << 30) != 0, .invoke = value & (1 << 31) != 0 };
    }
};
fn headerCount(bytes: []const u8) !usize {
    if (bytes.len < 4) return error.InvalidCharacters;
    const count = std.mem.readInt(u32, bytes[0..4], .little);
    if (count == 0 or count > max_categories or bytes.len != 4 + category_name_bytes * @as(usize, count) + 4 * bmp_entry_count)
        return error.InvalidCharacters;
    return count;
}

fn decodeNames(image: []const u8, count: usize) ![max_categories][]const u8 {
    var names: [max_categories][]const u8 = @splat("");
    for (0..count) |i| {
        const slot = image[4 + i * category_name_bytes ..][0..category_name_bytes];
        const end = std.mem.indexOfScalar(u8, slot, 0) orelse return error.InvalidCharacters;
        if (end == 0 or !std.unicode.utf8ValidateSlice(slot[0..end])) return error.InvalidCharacters;
        names[i] = slot[0..end];
        for (names[0..i]) |name| if (std.mem.eql(u8, name, names[i])) return error.InvalidCharacters;
    }
    return names;
}

fn validateTable(table: []const u8, count: usize) !void {
    for (0..bmp_entry_count) |i| {
        const info = Info.decode(std.mem.readInt(u32, table[i * 4 ..][0..4], .little));
        if (info.default_type >= count or info.types == 0 or info.types >> @as(u5, @intCast(count)) != 0 or
            info.types & (@as(u32, 1) << @as(u5, @intCast(info.default_type))) == 0) return error.InvalidCharacters;
    }
}

pub const Characters = struct {
    allocator: Allocator,
    image: []const u8,
    names: [max_categories][]const u8,
    count: usize,
    table: []const u8,

    pub fn init(a: Allocator, bytes: []const u8) !Characters {
        const count = try headerCount(bytes);
        return fromOwnedImage(a, try a.dupe(u8, bytes), count);
    }

    /// Consumes allocator-owned bytes on success and failure; caller relinquishes aliases.
    pub fn initOwned(a: Allocator, bytes: []u8) !Characters {
        const count = headerCount(bytes) catch |err| {
            a.free(bytes);
            return err;
        };
        return fromOwnedImage(a, bytes, count);
    }

    fn fromOwnedImage(a: Allocator, image: []u8, count: usize) !Characters {
        errdefer a.free(image);
        const names = try decodeNames(image, count);
        const table = image[4 + category_name_bytes * count ..];
        try validateTable(table, count);
        return .{ .allocator = a, .image = image, .names = names, .count = count, .table = table };
    }
    pub fn deinit(self: *Characters) void {
        self.allocator.free(self.image);
        self.* = undefined;
    }
    /// Valid Unicode scalar, except U+FFFF: upstream omitted that table entry.
    pub fn get(self: *const Characters, scalar: u21) !Info {
        if (scalar == 0xffff or scalar > 0x10ffff or (scalar >= 0xd800 and scalar <= 0xdfff)) return error.UnsupportedScalar;
        return self.at(if (scalar > 0xffff) 0 else @intCast(scalar));
    }
    fn at(self: *const Characters, index: u16) Info {
        return Info.decode(std.mem.readInt(u32, self.table[@as(usize, index) * 4 ..][0..4], .little));
    }
    /// Worker.begin has validated UTF-8 and rejected U+FFFF. The caller supplies
    /// an in-range scalar-start offset and a complete scalar. No file checks here.
    pub fn trusted(self: *const Characters, input: []const u8, offset: usize) struct { info: Info, width: usize } {
        const width = std.unicode.utf8ByteSequenceLength(input[offset]) catch unreachable;
        const scalar = std.unicode.utf8Decode(input[offset..][0..width]) catch unreachable;
        return .{ .info = self.at(if (scalar > 0xffff) 0 else @intCast(scalar)), .width = width };
    }
};

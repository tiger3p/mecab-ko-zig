// SPDX-License-Identifier: BSD-3-Clause
// Shared ownership mechanics for records whose entry.feature borrows a dictionary.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Duplicate the records and every borrowed feature. Other record fields are
/// values; callers own input copying and preserve their public result shape.
pub fn clone(comptime Record: type, allocator: Allocator, source: []const Record) ![]Record {
    const records = try allocator.dupe(Record, source);
    errdefer allocator.free(records);
    var copied: usize = 0;
    errdefer for (records[0..copied]) |record| allocator.free(record.entry.feature);
    for (records) |*record| {
        record.entry.feature = try allocator.dupe(u8, record.entry.feature);
        copied += 1;
    }
    return records;
}

pub fn free(comptime Record: type, allocator: Allocator, records: []const Record) void {
    for (records) |record| allocator.free(record.entry.feature);
    allocator.free(records);
}

test "partial feature copies unwind and source records survive every allocation failure" {
    const Record = struct { entry: struct { feature: []const u8 }, value: usize };
    const records = [_]Record{
        .{ .entry = .{ .feature = "first" }, .value = 7 },
        .{ .entry = .{ .feature = "second" }, .value = 9 },
        .{ .entry = .{ .feature = "third" }, .value = 11 },
    };
    for (0..4) |failure| {
        var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure });
        try std.testing.expectError(error.OutOfMemory, clone(Record, allocator.allocator(), &records));
        try std.testing.expectEqualStrings("first", records[0].entry.feature);
        try std.testing.expectEqualStrings("third", records[2].entry.feature);
        allocator.fail_index = std.math.maxInt(usize);
        const copied = try clone(Record, allocator.allocator(), &records);
        defer free(Record, allocator.allocator(), copied);
        try std.testing.expectEqualDeep(@as([]const Record, &records), @as([]const Record, copied));
        try std.testing.expect(copied[0].entry.feature.ptr != records[0].entry.feature.ptr);
    }
}

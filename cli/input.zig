// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");

/// Reuses one record buffer. The caller consumes the returned borrow before next().
/// A raw line is limited before LF removal; CR is stripped only from CRLF.
pub fn next(reader: *std.Io.Reader, buffer: *std.Io.Writer.Allocating, limit: usize) !?[]const u8 {
    buffer.clearRetainingCapacity();
    _ = reader.streamDelimiterLimit(&buffer.writer, '\n', .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => limit, // Exact-limit records still need LF/EOF lookahead.
        else => return err,
    };
    const following = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => return if (buffer.written().len == 0) null else buffer.written(),
        else => return err,
    };
    if (following != '\n') return error.InputTooLarge;
    reader.toss(1);
    const bytes = buffer.written();
    return if (std.mem.endsWith(u8, bytes, "\r")) bytes[0 .. bytes.len - 1] else bytes;
}

test "line boundaries preserve empty records, final text and exact byte limits" {
    var reader = std.Io.Reader.fixed("abc\n\r\n\nlast");
    var buffer = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer buffer.deinit();
    try std.testing.expectEqualStrings("abc", (try next(&reader, &buffer, 3)).?);
    try std.testing.expectEqualStrings("", (try next(&reader, &buffer, 3)).?);
    try std.testing.expectEqualStrings("", (try next(&reader, &buffer, 3)).?);
    try std.testing.expectEqualStrings("last", (try next(&reader, &buffer, 4)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try next(&reader, &buffer, 4));
}

test "over-limit record fails without unbounded accumulation" {
    var reader = std.Io.Reader.fixed("abcd\n");
    var buffer = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer buffer.deinit();
    try std.testing.expectError(error.InputTooLarge, next(&reader, &buffer, 3));
    try std.testing.expectEqual(@as(usize, 3), buffer.written().len);
}

/// Returns an owned whole document, accepting an exact-limit document at EOF.
pub fn readAll(reader: *std.Io.Reader, allocator: std.mem.Allocator, limit: usize) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    reader.appendRemaining(allocator, &bytes, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => {
            const excess: ?u8 = reader.peekByte() catch |read_error| switch (read_error) {
                error.EndOfStream => null,
                else => return read_error,
            };
            if (excess != null) return error.InputTooLarge;
        },
        else => return err,
    };
    return bytes.toOwnedSlice(allocator);
}

test "whole document accepts exact EOF and rejects one extra byte" {
    var exact = std.Io.Reader.fixed("abc");
    const bytes = try readAll(&exact, std.testing.allocator, 3);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("abc", bytes);
    var excess = std.Io.Reader.fixed("abcd");
    try std.testing.expectError(error.InputTooLarge, readAll(&excess, std.testing.allocator, 3));
}

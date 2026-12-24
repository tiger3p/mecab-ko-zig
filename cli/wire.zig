// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");

pub fn writeTokenFields(token: anytype, input: []const u8, out: *std.Io.Writer) !void {
    try out.writeAll("\"surface\":");
    try std.json.Stringify.value(input[token.span.start..token.span.end], .{}, out);
    try out.print(",\"span\":[{d},{d}],\"length\":{d},\"rlength\":{d},\"feature\":", .{
        token.span.start,
        token.span.end,
        token.span.end - token.span.start,
        token.rlength,
    });
    try std.json.Stringify.value(token.entry.feature, .{}, out);
    try out.print(",\"lc\":{d},\"rc\":{d},\"pos_id\":{d},\"status\":{d},\"word_cost\":{d},\"cost\":{d}", .{
        token.entry.lc,
        token.entry.rc,
        token.entry.pos_id,
        token.status,
        token.entry.word_cost,
        token.cost,
    });
}

// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const ko = @import("mecab_ko");
const wire = @import("wire.zig");
const Format = @import("args.zig").Format;

pub fn write(result: ko.Analysis, format: Format, out: *std.Io.Writer) !void {
    switch (format) {
        .mecab => {
            for (result.tokens) |token| {
                try out.writeAll(result.input[token.span.start..token.span.end]);
                try out.writeByte('\t');
                try out.writeAll(token.entry.feature);
                try out.writeByte('\n');
            }
            try out.writeAll("EOS\n");
        },
        .wakati => {
            for (result.tokens, 0..) |token, index| {
                if (index != 0) try out.writeByte(' ');
                try out.writeAll(result.input[token.span.start..token.span.end]);
            }
            try out.writeByte('\n');
        },
        .json => {
            try out.writeAll("{\"schema_version\":1,\"input\":");
            try std.json.Stringify.value(result.input, .{}, out);
            try out.writeAll(",\"tokens\":[");
            for (result.tokens, 0..) |token, index| {
                if (index != 0) try out.writeByte(',');
                try out.writeByte('{');
                try wire.writeTokenFields(token, result.input, out);
                try out.writeByte('}');
            }
            try out.print("],\"total_cost\":{d}}}\n", .{result.total_cost});
        },
    }
}

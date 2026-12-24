// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");

pub const Format = enum { mecab, wakati, json };
pub const Input = union(enum) { stdin, text: []const u8, file: []const u8 };
pub const Action = enum { analyze, help, version };
pub const Options = struct {
    action: Action = .analyze,
    dictionary: ?[]const u8 = null,
    trusted_dictionary: bool = false,
    user_dictionary: ?[]const u8 = null,
    input: Input = .stdin,
    format: Format = .mecab,
    lines: bool = false,
    wide_cost: bool = false,
    max_input_bytes: usize = 16 * 1024 * 1024,
};

pub const help =
    \\Usage: mecab-ko-zig [--dictionary DIR] [OPTIONS]
    \\
    \\Analyze UTF-8 Korean text using an existing compiled MeCab-ko dictionary.
    \\With no input option, read stdin. The library and diagnostics remain separate.
    \\
    \\  -d, --dictionary DIR      Directory containing sys.dic, unk.dic, char.bin,
    \\                            matrix.bin and dicrc (overrides bundled dictionary)
    \\      --trusted-dictionary DIR  Unchanged prepared installation; skips full rescans
    \\  -u, --user-dictionary FILE  Optional compiled user dictionary
    \\  -t, --text TEXT           Analyze the literal text argument
    \\  -i, --input FILE          Read a UTF-8 file; '-' means stdin
    \\      --lines              Analyze each line separately; flush each result
    \\      --wide-cost          Allow full-document cumulative costs beyond MeCab ceiling
    \\      --format FORMAT      mecab (default), wakati, or json (JSONL)
    \\      --max-input-bytes N   Input bytes per document/line (default 16777216)
    \\  -h, --help                Show this help without loading dictionaries
    \\      --version             Show program version
    \\
    \\Examples:
    \\  mecab-ko-zig -d ./dictionary --text '한국어 형태소 분석'
    \\  cat corpus.txt | mecab-ko-zig -d ./dictionary --lines --format json
    \\  mecab-ko-zig -d ./dictionary -i article.txt --format wakati
    \\
    \\Use exactly one input source. Options may be in any order.
    \\--lines accepts stdin or --input, not --text. CRLF is normalized per line.
    \\Blank lines produce empty records; an empty line stream produces no records.
    \\mecab: surface<TAB>feature plus EOS. wakati: surfaces separated by spaces.
    \\json: one schema_version=1 analysis object per document, no pretty printing.
    \\Output goes to stdout; errors go to stderr. Stops on the first failed record.
    \\Exit codes: 0 success, 1 input/assets/analysis/output error, 2 invalid usage.
    \\The input limit is not a total-memory limit. Dictionaries/workspace also use RAM.
    \\
;

fn value(args: []const []const u8, index: *usize) ![]const u8 {
    index.* += 1;
    if (index.* == args.len) return error.MissingOptionValue;
    return args[index.*];
}

/// Borrows argument strings. No filesystem access or dictionary allocation.
pub fn parse(args: []const []const u8) !Options {
    var options: Options = .{};
    var input_set = false;
    var format_set = false;
    var limit_set = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .{ .action = .help };
        if (std.mem.eql(u8, arg, "--version")) return .{ .action = .version };
        if (std.mem.eql(u8, arg, "--dictionary") or std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--trusted-dictionary")) {
            if (options.dictionary != null) return error.DuplicateOption;
            options.dictionary = try value(args, &index);
            options.trusted_dictionary = std.mem.eql(u8, arg, "--trusted-dictionary");
        } else if (std.mem.eql(u8, arg, "--user-dictionary") or std.mem.eql(u8, arg, "-u")) {
            if (options.user_dictionary != null) return error.DuplicateOption;
            options.user_dictionary = try value(args, &index);
        } else if (std.mem.eql(u8, arg, "--text") or std.mem.eql(u8, arg, "-t")) {
            if (input_set) return error.ConflictingInput;
            input_set = true;
            options.input = .{ .text = try value(args, &index) };
        } else if (std.mem.eql(u8, arg, "--input") or std.mem.eql(u8, arg, "-i")) {
            if (input_set) return error.ConflictingInput;
            input_set = true;
            const path = try value(args, &index);
            options.input = if (std.mem.eql(u8, path, "-")) .stdin else .{ .file = path };
        } else if (std.mem.eql(u8, arg, "--format")) {
            if (format_set) return error.DuplicateOption;
            format_set = true;
            options.format = std.meta.stringToEnum(Format, try value(args, &index)) orelse return error.InvalidFormat;
        } else if (std.mem.eql(u8, arg, "--max-input-bytes")) {
            if (limit_set) return error.DuplicateOption;
            limit_set = true;
            options.max_input_bytes = std.fmt.parseInt(usize, try value(args, &index), 10) catch return error.InvalidInputLimit;
            if (options.max_input_bytes == 0) return error.InvalidInputLimit;
        } else if (std.mem.eql(u8, arg, "--wide-cost")) {
            if (options.wide_cost) return error.DuplicateOption;
            options.wide_cost = true;
        } else if (std.mem.eql(u8, arg, "--lines")) {
            if (options.lines) return error.DuplicateOption;
            options.lines = true;
        } else return error.UnknownOption;
    }
    if (options.dictionary) |directory| if (directory.len == 0) return error.MissingDictionary;
    if (options.lines and options.input == .text) return error.LinesWithLiteral;
    return options;
}

test "options are order independent and preserve literal input" {
    const options = try parse(&.{ "--format", "json", "-t", "--literal", "-d", "dic" });
    try std.testing.expectEqual(Format.json, options.format);
    try std.testing.expectEqualStrings("--literal", options.input.text);
    try std.testing.expectEqualStrings("dic", options.dictionary.?);
    try std.testing.expectEqual(Action.help, (try parse(&.{"--help"})).action);
    try std.testing.expectEqual(Action.version, (try parse(&.{"--version"})).action);
}

test "invalid usage is rejected before any resource loading" {
    try std.testing.expect((try parse(&.{})).dictionary == null);
    try std.testing.expectError(error.MissingDictionary, parse(&.{ "-d", "" }));
    try std.testing.expectError(error.MissingOptionValue, parse(&.{"-d"}));
    try std.testing.expectError(error.UnknownOption, parse(&.{"--typo"}));
    try std.testing.expectError(error.InvalidFormat, parse(&.{ "--format", "xml" }));
    try std.testing.expectError(error.InvalidInputLimit, parse(&.{ "--max-input-bytes", "0" }));
    try std.testing.expectError(error.DuplicateOption, parse(&.{ "-d", "a", "-d", "b" }));
    try std.testing.expectError(error.ConflictingInput, parse(&.{ "--text", "a", "--input", "b" }));
    try std.testing.expectError(error.LinesWithLiteral, parse(&.{ "-d", "a", "--text", "b", "--lines" }));
}

test "trusted installation is an explicit dictionary source and rejects duplicates" {
    const options = try parse(&.{ "--trusted-dictionary", "installed", "--text", "A" });
    try std.testing.expect(options.trusted_dictionary);
    try std.testing.expectEqualStrings("installed", options.dictionary.?);
    try std.testing.expect(!(try parse(&.{ "--dictionary", "external" })).trusted_dictionary);
    try std.testing.expectError(error.DuplicateOption, parse(&.{ "--trusted-dictionary", "a", "-d", "b" }));
    try std.testing.expectError(error.MissingDictionary, parse(&.{ "--trusted-dictionary", "" }));
}

test "wide cumulative costs are explicit and cannot be repeated" {
    try std.testing.expect(!(try parse(&.{})).wide_cost);
    try std.testing.expect((try parse(&.{ "--wide-cost", "--input", "book.txt" })).wide_cost);
    try std.testing.expectError(error.DuplicateOption, parse(&.{ "--wide-cost", "--wide-cost" }));
}

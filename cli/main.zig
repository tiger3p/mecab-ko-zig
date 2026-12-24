// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const ko = @import("mecab_ko");
const Assets = @import("assets.zig").Assets;
const args = @import("args.zig");
const input = @import("input.zig");
const output = @import("output.zig");
const version = @import("build_options").version;

const Progress = struct {
    operation: []const u8 = "starting",
    record: usize = 0,
};

/// Owns the reusable analyzer; borrows a stable model and output sink for one run.
const AnalysisWriter = struct {
    analyzer: ko.Analyzer,
    model: *const ko.CandidateModel,
    writer: *std.Io.Writer,
    format: args.Format,
    input_limit: usize,
    wide_cost: bool,

    fn deinit(self: *AnalysisWriter) void {
        self.analyzer.deinit();
    }

    fn write(self: *AnalysisWriter, bytes: []const u8) !void {
        if (bytes.len > self.input_limit) return error.InputTooLarge;
        const result = if (self.wide_cost)
            try self.analyzer.analyzeWide(self.model, bytes)
        else
            try self.analyzer.analyze(self.model, bytes);
        defer self.analyzer.reset();
        try output.write(result, self.format, self.writer);
        try self.writer.flush();
    }
};

fn readInput(reader: *std.Io.Reader, processor: *AnalysisWriter, options: args.Options, progress: *Progress, allocator: std.mem.Allocator) !void {
    if (!options.lines) {
        progress.record = 1;
        const bytes = try input.readAll(reader, allocator, options.max_input_bytes);
        defer allocator.free(bytes);
        progress.operation = "analyzing input";
        return processor.write(bytes);
    }
    var buffer = std.Io.Writer.Allocating.init(allocator);
    defer buffer.deinit();
    while (true) {
        progress.record += 1;
        progress.operation = "reading line";
        const bytes = (try input.next(reader, &buffer, options.max_input_bytes)) orelse break;
        progress.operation = "analyzing line";
        try processor.write(bytes);
    }
}

fn defaultDictionary(init: std.process.Init) ![]u8 {
    const executable = try std.process.executablePathAlloc(init.io, init.gpa);
    defer init.gpa.free(executable);
    const directory = std.fs.path.dirname(executable) orelse return error.MissingDictionary;
    return std.fs.path.resolve(init.gpa, &.{ directory, "../share/mecab-ko-zig/dictionary" });
}

fn run(init: std.process.Init, options: args.Options, writer: *std.Io.Writer, progress: *Progress) !void {
    progress.operation = "loading dictionary assets";
    const bundled = if (options.dictionary == null) try defaultDictionary(init) else null;
    defer if (bundled) |path| init.gpa.free(path);
    var assets = if (bundled != null or options.trusted_dictionary)
        try Assets.initInstalled(init, options.dictionary orelse bundled.?, options.user_dictionary)
    else
        try Assets.init(init, options.dictionary.?, options.user_dictionary);
    defer assets.deinit();
    var model = try assets.createModel(try assets.configuredGroupingSize());
    defer model.deinit();
    var processor: AnalysisWriter = .{
        .analyzer = ko.Analyzer.init(init.gpa),
        .model = &model,
        .writer = writer,
        .format = options.format,
        .input_limit = options.max_input_bytes,
        .wide_cost = options.wide_cost,
    };
    defer processor.deinit();
    if (options.input == .text) {
        progress.operation = "analyzing text";
        progress.record = 1;
        return processor.write(options.input.text);
    }
    progress.operation = "opening input";
    const file = switch (options.input) {
        .file => |path| try std.Io.Dir.cwd().openFile(init.io, path, .{}),
        .stdin => std.Io.File.stdin(),
        .text => unreachable,
    };
    defer if (options.input == .file) file.close(init.io);
    var read_buffer: [8192]u8 = undefined;
    var reader = std.Io.File.Reader.initStreaming(file, init.io, &read_buffer);
    progress.operation = "reading input";
    try readInput(&reader.interface, &processor, options, progress, init.gpa);
}

fn usageHint(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingDictionary => "specify --dictionary DIR containing compiled MeCab-ko assets",
        error.MissingOptionValue => "an option is missing its value",
        error.ConflictingInput => "use only one of --text, --input, or stdin",
        error.InvalidFormat => "--format must be mecab, wakati, or json",
        error.InvalidInputLimit => "--max-input-bytes must be a positive integer that fits usize",
        error.LinesWithLiteral => "--lines reads stdin or a file; remove --text",
        error.DuplicateOption => "each option may be supplied only once",
        else => "unknown option; check spelling and use named options",
    };
}

fn execute(init: std.process.Init) u8 {
    const arguments = init.minimal.args.toSlice(init.arena.allocator()) catch {
        std.debug.print("mecab-ko-zig: unable to read command arguments\n", .{});
        return 1;
    };
    const options = args.parse(arguments[1..]) catch |err| {
        std.debug.print("mecab-ko-zig: {s}\nTry --help for examples.\n", .{usageHint(err)});
        return 2;
    };
    var output_buffer: [8192]u8 = undefined;
    var writer = std.Io.File.Writer.init(.stdout(), init.io, &output_buffer);
    var progress: Progress = .{};
    const result = switch (options.action) {
        .help => writer.interface.writeAll(args.help),
        .version => writer.interface.print("mecab-ko-zig {s}\n", .{version}),
        .analyze => run(init, options, &writer.interface, &progress),
    };
    result catch |err| {
        if ((writer.err == null or writer.err.? != error.BrokenPipe)) {
            std.debug.print("mecab-ko-zig: {s} (record {d}): {s}\n", .{ progress.operation, progress.record, @errorName(err) });
            if (err == error.PathCostLimitExceeded) std.debug.print("Use --wide-cost for full-document i64 accumulation beyond the MeCab ceiling.\n", .{});
            if (err == error.InputTooLarge) std.debug.print("Use --lines for a corpus or adjust --max-input-bytes.\n", .{});
            if (err == error.FileNotFound) std.debug.print("Run 'zig build prepare' in the source checkout, or use --dictionary DIR. Also check --user-dictionary and --input paths.\n", .{});
        }
        return 1;
    };
    writer.interface.flush() catch {
        if ((writer.err == null or writer.err.? != error.BrokenPipe)) std.debug.print("mecab-ko-zig: failed to write stdout\n", .{});
        return 1;
    };
    return 0;
}

pub fn main(init: std.process.Init) void {
    // execute unwinds all owners before an explicit nonzero process exit.
    const status = execute(init);
    if (status != 0) std.process.exit(status);
}

test {
    _ = @import("args.zig");
    _ = @import("assets.zig");
    _ = @import("input.zig");
    _ = @import("mapped_asset.zig");
    _ = @import("output.zig");
    _ = @import("wire.zig");
}

// SPDX-License-Identifier: BSD-3-Clause
// Offline preparation owns filesystem/network publication; core only encodes/validates.
const std = @import("std");
const ko = @import("mecab_ko");
const MappedAsset = @import("mapped_asset.zig").MappedAsset;
const source_archive = @import("source_archive.zig");

const help =
    \\Usage: mecab-ko-zig-prepare --install-default [--prefix DIR] [--cache-dir DIR] [--bundle FILE.tar.gz]
    \\       mecab-ko-zig-prepare --source-dictionary SRC_DIR --output NEW_DIR
    \\       mecab-ko-zig-prepare --source-archive FILE.tar.gz [--sha256 HEX] --output NEW_DIR
    \\       mecab-ko-zig-prepare --dictionary DIR --output NEW_DIR
    \\       mecab-ko-zig-prepare --user-dictionary FILE --output NEW_FILE
    \\       mecab-ko-zig-prepare --user-csv CSV --system-dictionary DIR --output NEW_FILE
    \\       mecab-ko-zig-prepare --user-tsv TSV --system-dictionary DIR --output NEW_FILE
    \\
    \\Compile immutable MKZFST01 dictionaries in pure Zig without external C/C++ tools.
    \\Except for --install-default, --output must not already exist.
    \\  --help                    Print this help
    \\
;

const Mode = enum {
    install_default,
    source_directory,
    source_archive,
    directory,
    user_binary,
    user_csv,
    user_tsv,
};

const Options = struct {
    mode: Mode,
    source: []const u8 = "",
    output: []const u8 = "",
    system_dictionary: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    prefix: []const u8 = "zig-out",
    cache_dir: []const u8 = ".cache/downloads",
    bundle: ?[]const u8 = null,
};

fn nextVal(arguments: []const []const u8, index: *usize) ![]const u8 {
    index.* += 1;
    if (index.* >= arguments.len) return error.MissingOptionValue;
    return arguments[index.*];
}

fn parse(arguments: []const []const u8) !Options {
    var mode: ?Mode = null;
    var source: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var sys_dir: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    var cache_dir: ?[]const u8 = null;
    var bundle: ?[]const u8 = null;

    var index: usize = 0;
    while (index < arguments.len) : (index += 1) {
        const flag = arguments[index];
        if (std.mem.eql(u8, flag, "--install-default")) {
            if (mode != null) return error.DuplicateOption;
            mode = .install_default;
        } else if (std.mem.eql(u8, flag, "--source-dictionary")) {
            if (mode != null) return error.DuplicateOption;
            mode = .source_directory;
            source = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--source-archive")) {
            if (mode != null) return error.DuplicateOption;
            mode = .source_archive;
            source = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--dictionary")) {
            if (mode != null) return error.DuplicateOption;
            mode = .directory;
            source = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--user-dictionary")) {
            if (mode != null) return error.DuplicateOption;
            mode = .user_binary;
            source = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--user-csv")) {
            if (mode != null) return error.DuplicateOption;
            mode = .user_csv;
            source = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--user-tsv")) {
            if (mode != null) return error.DuplicateOption;
            mode = .user_tsv;
            source = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--output")) {
            if (output != null) return error.DuplicateOption;
            output = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--system-dictionary")) {
            if (sys_dir != null) return error.DuplicateOption;
            sys_dir = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--sha256")) {
            if (sha256 != null) return error.DuplicateOption;
            sha256 = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--prefix")) {
            if (prefix != null) return error.DuplicateOption;
            prefix = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--cache-dir")) {
            if (cache_dir != null) return error.DuplicateOption;
            cache_dir = try nextVal(arguments, &index);
        } else if (std.mem.eql(u8, flag, "--bundle")) {
            if (bundle != null) return error.DuplicateOption;
            bundle = try nextVal(arguments, &index);
        } else return error.UnknownOption;
    }

    const chosen = mode orelse return error.MissingSource;
    if (chosen == .install_default) {
        if (output != null or sys_dir != null or sha256 != null) return error.ConflictingOption;
        return .{
            .mode = chosen,
            .prefix = prefix orelse "zig-out",
            .cache_dir = cache_dir orelse ".cache/downloads",
            .bundle = bundle,
        };
    }

    if (prefix != null or cache_dir != null or bundle != null) return error.ConflictingOption;
    if (sha256 != null and chosen != .source_archive) return error.ConflictingOption;
    if ((chosen == .user_csv or chosen == .user_tsv) and sys_dir == null) return error.MissingSystemDictionary;
    if (chosen != .user_csv and chosen != .user_tsv and sys_dir != null) return error.UnexpectedSystemDictionary;

    return .{
        .mode = chosen,
        .source = source.?,
        .output = output orelse return error.MissingOutput,
        .system_dictionary = sys_dir,
        .sha256 = sha256,
    };
}

fn requireAbsent(io: std.Io, path: []const u8) !void {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.PathAlreadyExists;
}

fn writeDictionary(init: std.process.Init, source: []const u8, target: []const u8) !void {
    var mapping = try MappedAsset.init(init.gpa, init.io, "", source);
    defer mapping.deinit();
    var dictionary = try ko.PreparedDictionary.loadBorrowed(init.gpa, mapping.bytes());
    defer dictionary.deinit();
    if (dictionary.fst_root == null) {
        return std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = target, .data = mapping.bytes() });
    }
    const budget = if (ko.PreparedDictionary.isPrepared(mapping.bytes()))
        std.mem.readInt(u32, mapping.bytes()[44..48], .little)
    else
        std.mem.readInt(u32, mapping.bytes()[24..28], .little) / 4;
    const bytes = try ko.PreparedDictionary.encode(init.gpa, &dictionary, budget);
    defer init.gpa.free(bytes);
    var checked = try ko.PreparedDictionary.initBorrowed(init.gpa, bytes);
    defer checked.deinit();
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = target, .data = bytes });
}

fn writeUserTextDictionary(
    init: std.process.Init,
    options: Options,
    target: []const u8,
    diag: *ko.user_dictionary.Diagnostic,
) !void {
    var sys_map = try MappedAsset.init(init.gpa, init.io, options.system_dictionary.?, "sys.dic");
    defer sys_map.deinit();
    var sys_dict = try ko.PreparedDictionary.loadBorrowed(init.gpa, sys_map.bytes());
    defer sys_dict.deinit();

    const raw_text = try std.Io.Dir.cwd().readFileAlloc(init.io, options.source, init.gpa, .limited(256 * 1024 * 1024));
    defer init.gpa.free(raw_text);

    var builder = try ko.UserDictionaryBuilder.init(init.gpa, &sys_dict, .{});
    defer builder.deinit();
    if (options.mode == .user_tsv) {
        try builder.importTsv(raw_text, diag);
    } else {
        try builder.importCsv(raw_text, diag);
    }
    const encoded = try builder.encode(init.gpa, diag);
    defer init.gpa.free(encoded);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = target, .data = encoded });
}

fn prepareDirectory(init: std.process.Init, source: []const u8, target: []const u8) !void {
    for ([_][]const u8{ "sys.dic", "unk.dic", "char.bin", "matrix.bin", "dicrc" }) |name| {
        const original = try std.fs.path.join(init.gpa, &.{ source, name });
        defer init.gpa.free(original);
        const destination = try std.fs.path.join(init.gpa, &.{ target, name });
        defer init.gpa.free(destination);
        if (std.mem.endsWith(u8, name, ".dic")) {
            try writeDictionary(init, original, destination);
        } else {
            var mapping = try MappedAsset.init(init.gpa, init.io, "", original);
            defer mapping.deinit();
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = destination, .data = mapping.bytes() });
        }
    }
}

fn prepareSourceArchive(init: std.process.Init, options: Options, target: []const u8) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, options.source, init.gpa, .limited(256 * 1024 * 1024));
    defer init.gpa.free(raw);
    var compiled = try source_archive.compileFromTarGzBytes(init.gpa, raw, options.sha256);
    defer compiled.deinit(init.gpa);
    try compiled.writeToDirectory(init.io, target);
}

fn prepareSourceDirectory(init: std.process.Init, source: []const u8, target: []const u8) !void {
    var compiled = try source_archive.compileFromDirectory(init, source);
    defer compiled.deinit(init.gpa);
    try compiled.writeToDirectory(init.io, target);
}

fn prepare(init: std.process.Init, options: Options, diag: *ko.user_dictionary.Diagnostic) !void {
    if (options.mode == .install_default) {
        try source_archive.installDefaultPrefix(init, options.prefix, options.cache_dir);
        if (options.bundle) |bundle_path| {
            try source_archive.writeBundleTarGz(init, options.prefix, bundle_path);
        }
        return;
    }

    try requireAbsent(init.io, options.output);
    const staging = try std.fmt.allocPrint(init.gpa, "{s}.preparing", .{options.output});
    defer init.gpa.free(staging);
    const cwd = std.Io.Dir.cwd();
    const is_dir_output = options.mode == .directory or options.mode == .source_directory or options.mode == .source_archive;
    if (!is_dir_output) {
        const file = try cwd.createFile(init.io, staging, .{ .exclusive = true });
        file.close(init.io);
    } else try cwd.createDir(init.io, staging, .default_dir);
    errdefer cwd.deleteTree(init.io, staging) catch {};

    switch (options.mode) {
        .install_default => unreachable,
        .source_directory => try prepareSourceDirectory(init, options.source, staging),
        .source_archive => try prepareSourceArchive(init, options, staging),
        .directory => try prepareDirectory(init, options.source, staging),
        .user_binary => try writeDictionary(init, options.source, staging),
        .user_csv, .user_tsv => try writeUserTextDictionary(init, options, staging, diag),
    }
    try cwd.renamePreserve(staging, cwd, options.output, init.io);
}

fn execute(init: std.process.Init) u8 {
    const arguments = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    if (arguments.len == 2 and (std.mem.eql(u8, arguments[1], "--help") or std.mem.eql(u8, arguments[1], "-h"))) {
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.File.Writer.init(.stdout(), init.io, &buffer);
        writer.interface.writeAll(help) catch return 1;
        writer.interface.flush() catch return 1;
        return 0;
    }
    const options = parse(arguments[1..]) catch |err| {
        std.debug.print("mecab-ko-zig-prepare: {s}\nTry --help for examples.\n", .{@errorName(err)});
        return 2;
    };
    var diag: ko.user_dictionary.Diagnostic = .{};
    prepare(init, options, &diag) catch |err| {
        if (diag.reason != .none) {
            std.debug.print("mecab-ko-zig-prepare: {s} at line {d}, column {d}: {s}\n", .{
                @errorName(err), diag.line, diag.column, diag.reason.message(),
            });
        } else {
            std.debug.print("mecab-ko-zig-prepare: {s}\n", .{@errorName(err)});
        }
        return 1;
    };
    return 0;
}

pub fn main(init: std.process.Init) void {
    const status = execute(init);
    if (status != 0) std.process.exit(status);
}

test {
    _ = source_archive;
}

test "preparation parses source, binary, csv, and install-default modes cleanly" {
    const t = std.testing;
    const directory = try parse(&.{ "--dictionary", "raw", "--output", "prepared" });
    try t.expectEqual(Mode.directory, directory.mode);
    try t.expectEqualStrings("raw", directory.source);

    const src_dir = try parse(&.{ "--source-dictionary", "mecab-ko-dic", "--output", "prepared" });
    try t.expectEqual(Mode.source_directory, src_dir.mode);

    const src_tar = try parse(&.{ "--source-archive", "dic.tar.gz", "--sha256", source_archive.default_sha256_hex, "--output", "prepared" });
    try t.expectEqual(Mode.source_archive, src_tar.mode);
    try t.expectEqualStrings(source_archive.default_sha256_hex, src_tar.sha256.?);

    const install = try parse(&.{ "--install-default", "--prefix", "custom-out", "--bundle", "out.tar.gz" });
    try t.expectEqual(Mode.install_default, install.mode);
    try t.expectEqualStrings("custom-out", install.prefix);
    try t.expectEqualStrings("out.tar.gz", install.bundle.?);

    const user = try parse(&.{ "--output", "new", "--user-dictionary", "user" });
    try t.expectEqual(Mode.user_binary, user.mode);
    const csv_user = try parse(&.{ "--user-csv", "terms.csv", "--system-dictionary", "sysdir", "--output", "user.dic" });
    try t.expectEqual(Mode.user_csv, csv_user.mode);
    try t.expectEqualStrings("sysdir", csv_user.system_dictionary.?);

    try t.expectError(error.MissingSystemDictionary, parse(&.{ "--user-csv", "terms.csv", "--output", "user.dic" }));
    try t.expectError(error.DuplicateOption, parse(&.{ "--dictionary", "raw", "--user-dictionary", "u" }));
    try t.expectError(error.ConflictingOption, parse(&.{ "--install-default", "--output", "dir" }));
    try t.expectError(error.MissingOutput, parse(&.{ "--dictionary", "raw" }));
    try t.expectError(error.MissingOptionValue, parse(&.{"--output"}));
    try t.expectError(error.UnknownOption, parse(&.{"--bad"}));
}

// SPDX-License-Identifier: BSD-3-Clause
// Pure-Zig loader, SHA-256 verifier, downloader, and tar.gz bundler for MeCab-ko source assets.
const std = @import("std");
const builtin = @import("builtin");
const ko = @import("mecab_ko");
const Allocator = std.mem.Allocator;

pub const default_release = "mecab-ko-dic-2.1.1-20180720";
pub const default_archive_name = "mecab-ko-dic-2.1.1-20180720.tar.gz";
pub const default_download_url = "https://bitbucket.org/eunjeon/mecab-ko-dic/downloads/mecab-ko-dic-2.1.1-20180720.tar.gz";
pub const default_sha256_hex = "fd62d3d6d8fa85145528065fabad4d7cb20f6b2201e71be4081a4e9701a5b330";

const max_source_file_bytes = 256 * 1024 * 1024;
const max_archive_bytes = 128 * 1024 * 1024;

pub const CompiledBundle = struct {
    assets: ko.source_compiler.CompiledAssets,
    dicrc: []u8,

    pub fn deinit(self: *CompiledBundle, a: Allocator) void {
        self.assets.deinit(a);
        a.free(self.dicrc);
        self.* = undefined;
    }

    pub fn writeToDirectory(self: *const CompiledBundle, io: std.Io, dir_path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        var out_dir = try cwd.openDir(io, dir_path, .{});
        defer out_dir.close(io);
        try out_dir.writeFile(io, .{ .sub_path = "sys.dic", .data = self.assets.sys_dic });
        try out_dir.writeFile(io, .{ .sub_path = "unk.dic", .data = self.assets.unk_dic });
        try out_dir.writeFile(io, .{ .sub_path = "char.bin", .data = self.assets.char_bin });
        try out_dir.writeFile(io, .{ .sub_path = "matrix.bin", .data = self.assets.matrix_bin });
        try out_dir.writeFile(io, .{ .sub_path = "dicrc", .data = self.dicrc });
    }
};

fn isCsvFileName(name: []const u8) bool {
    if (name.len < 5) return false;
    return std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".csv");
}

pub fn verifySha256Hex(bytes: []const u8, expected_hex: []const u8) !void {
    if (expected_hex.len != 64) return error.InvalidSha256Hex;
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, expected_hex) catch return error.InvalidSha256Hex;
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, &actual, &expected)) return error.ArchiveHashMismatch;
}

/// Compiles `sys.dic`, `unk.dic`, `char.bin`, `matrix.bin`, and copies `dicrc`
/// from an extracted MeCab-ko dictionary source directory.
pub fn compileFromDirectory(init: std.process.Init, src_dir_path: []const u8) !CompiledBundle {
    const a = init.gpa;
    const io = init.io;
    var dir = try std.Io.Dir.cwd().openDir(io, src_dir_path, .{ .iterate = true });
    defer dir.close(io);

    const char_def = try dir.readFileAlloc(io, "char.def", a, .limited(max_source_file_bytes));
    defer a.free(char_def);
    const unk_def = try dir.readFileAlloc(io, "unk.def", a, .limited(max_source_file_bytes));
    defer a.free(unk_def);
    const matrix_def = try dir.readFileAlloc(io, "matrix.def", a, .limited(max_source_file_bytes));
    defer a.free(matrix_def);
    const pos_id_def = try dir.readFileAlloc(io, "pos-id.def", a, .limited(max_source_file_bytes));
    defer a.free(pos_id_def);
    const dicrc = try dir.readFileAlloc(io, "dicrc", a, .limited(max_source_file_bytes));
    errdefer a.free(dicrc);

    var csv_arena = std.heap.ArenaAllocator.init(a);
    defer csv_arena.deinit();
    const ca = csv_arena.allocator();

    var csv_files: std.ArrayList(ko.source_compiler.CsvSource) = .empty;
    defer csv_files.deinit(a);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !isCsvFileName(entry.name)) continue;
        const name_copy = try ca.dupe(u8, entry.name);
        const content = try dir.readFileAlloc(io, entry.name, ca, .limited(max_source_file_bytes));
        try csv_files.append(a, .{ .name = name_copy, .bytes = content });
    }
    if (csv_files.items.len == 0) return error.MissingLexiconCsv;

    const compiled = try ko.source_compiler.compileAll(a, .{
        .char_def = char_def,
        .unk_def = unk_def,
        .matrix_def = matrix_def,
        .pos_id_def = pos_id_def,
        .dicrc = dicrc,
        .csv_files = csv_files.items,
    });
    return .{ .assets = compiled, .dicrc = dicrc };
}

fn sanitizeTarPath(raw: []const u8) ![]const u8 {
    var clean = raw;
    while (std.mem.startsWith(u8, clean, "./")) clean = clean[2..];
    if (clean.len == 0 or clean[0] == '/' or std.mem.indexOfScalar(u8, clean, '\\') != null)
        return error.UnsafeArchiveEntry;
    var parts = std.mem.splitScalar(u8, clean, '/');
    while (parts.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.UnsafeArchiveEntry;
    }
    return clean;
}

fn isRelevantSourceBasename(base: []const u8) bool {
    return isCsvFileName(base) or
        std.mem.eql(u8, base, "char.def") or
        std.mem.eql(u8, base, "unk.def") or
        std.mem.eql(u8, base, "matrix.def") or
        std.mem.eql(u8, base, "pos-id.def") or
        std.mem.eql(u8, base, "dicrc");
}

/// Streams a `.tar.gz` dictionary source archive directly in memory without
/// writing temporary extracted files to disk.
pub fn compileFromTarGzBytes(a: Allocator, archive_bytes: []const u8, expected_sha256_hex: ?[]const u8) !CompiledBundle {
    if (expected_sha256_hex) |hex| try verifySha256Hex(archive_bytes, hex);

    var archive_arena = std.heap.ArenaAllocator.init(a);
    defer archive_arena.deinit();
    const aa = archive_arena.allocator();

    const ArchiveFile = struct { dir: []const u8, base: []const u8, bytes: []const u8 };
    var collected: std.ArrayList(ArchiveFile) = .empty;

    var fixed = std.Io.Reader.fixed(archive_bytes);
    const window = try aa.alloc(u8, std.compress.flate.max_window_len);
    var decomp = std.compress.flate.Decompress.init(&fixed, .gzip, window);

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var tar_it = std.tar.Iterator.init(&decomp.reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    var root_dir: ?[]const u8 = null;
    while (try tar_it.next()) |entry| {
        if (entry.kind == .sym_link) return error.UnsafeArchiveEntry;
        if (entry.name.len == 0) continue;
        const clean_path = try sanitizeTarPath(std.mem.trimEnd(u8, entry.name, "/"));
        if (entry.kind != .file) continue;

        const slash = std.mem.lastIndexOfScalar(u8, clean_path, '/');
        const dir_part = if (slash) |idx| clean_path[0..idx] else "";
        const base_part = if (slash) |idx| clean_path[idx + 1 ..] else clean_path;
        if (!isRelevantSourceBasename(base_part)) continue;
        if (entry.size > max_source_file_bytes) return error.StreamTooLong;

        const owned_dir = try aa.dupe(u8, dir_part);
        const owned_base = try aa.dupe(u8, base_part);
        const content = try aa.alloc(u8, @intCast(entry.size));
        var fixed_writer = std.Io.Writer.fixed(content);
        try tar_it.streamRemaining(entry, &fixed_writer);

        if (std.mem.eql(u8, owned_base, "char.def")) {
            if (root_dir != null) return error.AmbiguousArchiveRoot;
            root_dir = owned_dir;
        }
        try collected.append(aa, .{ .dir = owned_dir, .base = owned_base, .bytes = content });
    }

    const chosen_root = root_dir orelse return error.MissingCharDef;
    var char_def: ?[]const u8 = null;
    var unk_def: ?[]const u8 = null;
    var matrix_def: ?[]const u8 = null;
    var pos_id_def: ?[]const u8 = null;
    var dicrc_slice: ?[]const u8 = null;
    var csv_files: std.ArrayList(ko.source_compiler.CsvSource) = .empty;

    for (collected.items) |item| {
        if (!std.mem.eql(u8, item.dir, chosen_root)) continue;
        if (std.mem.eql(u8, item.base, "char.def")) {
            char_def = item.bytes;
        } else if (std.mem.eql(u8, item.base, "unk.def")) {
            unk_def = item.bytes;
        } else if (std.mem.eql(u8, item.base, "matrix.def")) {
            matrix_def = item.bytes;
        } else if (std.mem.eql(u8, item.base, "pos-id.def")) {
            pos_id_def = item.bytes;
        } else if (std.mem.eql(u8, item.base, "dicrc")) {
            dicrc_slice = item.bytes;
        } else if (isCsvFileName(item.base)) {
            try csv_files.append(aa, .{ .name = item.base, .bytes = item.bytes });
        }
    }

    if (csv_files.items.len == 0) return error.MissingLexiconCsv;
    const raw_dicrc = dicrc_slice orelse return error.MissingDicrc;
    const dicrc_owned = try a.dupe(u8, raw_dicrc);
    errdefer a.free(dicrc_owned);

    const compiled = try ko.source_compiler.compileAll(a, .{
        .char_def = char_def orelse return error.MissingCharDef,
        .unk_def = unk_def orelse return error.MissingUnkDef,
        .matrix_def = matrix_def orelse return error.MissingMatrixDef,
        .pos_id_def = pos_id_def orelse return error.MissingPosIdDef,
        .dicrc = dicrc_owned,
        .csv_files = csv_files.items,
    });
    return .{ .assets = compiled, .dicrc = dicrc_owned };
}

pub fn ensureDefaultArchiveBytes(init: std.process.Init, cache_dir: []const u8) ![]u8 {
    const a = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const archive_path = try std.fs.path.join(a, &.{ cache_dir, default_archive_name });
    defer a.free(archive_path);

    if (cwd.readFileAlloc(io, archive_path, a, .limited(max_archive_bytes))) |cached| {
        if (verifySha256Hex(cached, default_sha256_hex)) |_| {
            return cached;
        } else |_| {
            a.free(cached);
        }
    } else |_| {}

    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();

    var body = std.Io.Writer.Allocating.init(a);
    defer body.deinit();

    const response = try client.fetch(.{
        .location = .{ .url = default_download_url },
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .response_writer = &body.writer,
    });
    if (response.status != .ok) return error.DownloadFailed;
    if (body.written().len > max_archive_bytes) return error.StreamTooLong;

    const downloaded = try body.toOwnedSlice();
    errdefer a.free(downloaded);
    try verifySha256Hex(downloaded, default_sha256_hex);

    try cwd.createDirPath(io, cache_dir);
    const partial_path = try std.fmt.allocPrint(a, "{s}.partial.{d}", .{ archive_path, std.Io.Clock.real.now(io).nanoseconds });
    defer a.free(partial_path);
    try cwd.writeFile(io, .{ .sub_path = partial_path, .data = downloaded });
    errdefer cwd.deleteFile(io, partial_path) catch {};
    try cwd.rename(partial_path, cwd, archive_path, io);

    return downloaded;
}

fn copyRepoMetadataIfPresent(init: std.process.Init, share_dir_path: []const u8) !void {
    const a = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const root_docs = [_][]const u8{
        "LICENSE",
        "THIRD_PARTY.md",
        "sources.lock.json",
        "third_party/licenses/mecab-ko/COPYING",
        "third_party/licenses/mecab-ko/BSD",
        "third_party/licenses/mecab-ko/GPL",
        "third_party/licenses/mecab-ko/LGPL",
        "third_party/licenses/mecab-ko-dic/COPYING",
        "third_party/licenses/mecab-ko-dic/AUTHORS",
    };

    for (root_docs) |rel| {
        const bytes = cwd.readFileAlloc(io, rel, a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer a.free(bytes);

        const dst = try std.fs.path.join(a, &.{ share_dir_path, rel });
        defer a.free(dst);
        if (std.fs.path.dirname(dst)) |parent| try cwd.createDirPath(io, parent);
        try cwd.writeFile(io, .{ .sub_path = dst, .data = bytes });
    }
}

/// Fetches (or reuses cached) `mecab-ko-dic`, verifies SHA-256, compiles `MKZFST01`
/// assets in memory, and atomically publishes them under `<prefix>/share/mecab-ko-zig/dictionary`.
pub fn installDefaultPrefix(init: std.process.Init, prefix: []const u8, cache_dir: []const u8) !void {
    const a = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const archive_bytes = try ensureDefaultArchiveBytes(init, cache_dir);
    defer a.free(archive_bytes);

    var bundle = try compileFromTarGzBytes(a, archive_bytes, default_sha256_hex);
    defer bundle.deinit(a);

    const share_path = try std.fs.path.join(a, &.{ prefix, "share", "mecab-ko-zig" });
    defer a.free(share_path);
    const dic_path = try std.fs.path.join(a, &.{ share_path, "dictionary" });
    defer a.free(dic_path);
    try cwd.createDirPath(io, dic_path);

    const staging_path = try std.fmt.allocPrint(a, "{s}.preparing.{d}", .{ dic_path, std.Io.Clock.real.now(io).nanoseconds });
    defer a.free(staging_path);
    try cwd.createDirPath(io, staging_path);
    defer cwd.deleteTree(io, staging_path) catch {};

    try bundle.writeToDirectory(io, staging_path);
    for ([_][]const u8{ "sys.dic", "unk.dic", "char.bin", "matrix.bin", "dicrc" }) |name| {
        const src = try std.fs.path.join(a, &.{ staging_path, name });
        defer a.free(src);
        const dst = try std.fs.path.join(a, &.{ dic_path, name });
        defer a.free(dst);
        try cwd.rename(src, cwd, dst, io);
    }

    try copyRepoMetadataIfPresent(init, share_path);
}

/// Packages `<prefix>/bin` and `<prefix>/share/mecab-ko-zig` into a portable `.tar.gz`.
pub fn writeBundleTarGz(init: std.process.Init, prefix: []const u8, bundle_path: []const u8) !void {
    const a = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    if (std.fs.path.dirname(bundle_path)) |parent| {
        if (parent.len != 0) try cwd.createDirPath(io, parent);
    }
    const staging = try std.fmt.allocPrint(a, "{s}.preparing.{d}", .{ bundle_path, std.Io.Clock.real.now(io).nanoseconds });
    defer a.free(staging);

    const file = try cwd.createFile(io, staging, .{ .truncate = true });
    errdefer cwd.deleteFile(io, staging) catch {};
    {
        defer file.close(io);
        var file_buf: [16384]u8 = undefined;
        var file_writer = std.Io.File.Writer.init(file, io, &file_buf);

        const comp_window = try a.alloc(u8, std.compress.flate.max_window_len * 2);
        defer a.free(comp_window);
        const compressor = try a.create(std.compress.flate.Compress);
        defer a.destroy(compressor);
        compressor.* = try std.compress.flate.Compress.init(&file_writer.interface, comp_window, .gzip, .default);

        var tar_writer: std.tar.Writer = .{ .underlying_writer = &compressor.writer };
        try tar_writer.setRoot("mecab-ko-zig");

        const exe_ext = if (builtin.os.tag == .windows) ".exe" else "";
        const bins = [_][]const u8{ "mecab-ko-zig", "mecab-ko-zig-prepare" };
        for (bins) |bin_base| {
            const bin_name = try std.fmt.allocPrint(a, "{s}{s}", .{ bin_base, exe_ext });
            defer a.free(bin_name);
            const rel = try std.fmt.allocPrint(a, "bin/{s}", .{bin_name});
            defer a.free(rel);
            const host_path = try std.fs.path.join(a, &.{ prefix, "bin", bin_name });
            defer a.free(host_path);
            const data = try cwd.readFileAlloc(io, host_path, a, .limited(128 * 1024 * 1024));
            defer a.free(data);
            try tar_writer.writeFileBytes(rel, data, .{ .mode = 0o755, .mtime = 0 });
        }

        const share_items = [_][]const u8{
            "share/mecab-ko-zig/dictionary/sys.dic",
            "share/mecab-ko-zig/dictionary/unk.dic",
            "share/mecab-ko-zig/dictionary/char.bin",
            "share/mecab-ko-zig/dictionary/matrix.bin",
            "share/mecab-ko-zig/dictionary/dicrc",
            "share/mecab-ko-zig/LICENSE",
            "share/mecab-ko-zig/THIRD_PARTY.md",
            "share/mecab-ko-zig/sources.lock.json",
            "share/mecab-ko-zig/third_party/licenses/mecab-ko/COPYING",
            "share/mecab-ko-zig/third_party/licenses/mecab-ko/BSD",
            "share/mecab-ko-zig/third_party/licenses/mecab-ko/GPL",
            "share/mecab-ko-zig/third_party/licenses/mecab-ko/LGPL",
            "share/mecab-ko-zig/third_party/licenses/mecab-ko-dic/COPYING",
            "share/mecab-ko-zig/third_party/licenses/mecab-ko-dic/AUTHORS",
        };
        for (share_items) |rel| {
            const host_path = try std.fs.path.join(a, &.{ prefix, rel });
            defer a.free(host_path);
            const data = cwd.readFileAlloc(io, host_path, a, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => if (std.mem.startsWith(u8, rel, "share/mecab-ko-zig/dictionary/")) return err else continue,
                else => return err,
            };
            defer a.free(data);
            try tar_writer.writeFileBytes(rel, data, .{ .mode = 0o644, .mtime = 0 });
        }

        try tar_writer.finishPedantically();
        try compressor.finish();
        try file_writer.interface.flush();
    }
    try cwd.rename(staging, cwd, bundle_path, io);
}

test "in-memory tar.gz dictionary compilation verifies sha256 and skips nested user-dic files" {
    const t = std.testing;
    var out_buf = try std.Io.Writer.Allocating.initCapacity(t.allocator, 4096);
    defer out_buf.deinit();

    const comp_window = try t.allocator.alloc(u8, std.compress.flate.max_window_len * 2);
    defer t.allocator.free(comp_window);
    const compressor = try t.allocator.create(std.compress.flate.Compress);
    defer t.allocator.destroy(compressor);
    compressor.* = try std.compress.flate.Compress.init(&out_buf.writer, comp_window, .gzip, .fastest);

    var tw: std.tar.Writer = .{ .underlying_writer = &compressor.writer };
    try tw.setRoot("sample-dic");
    try tw.writeFileBytes("char.def", "DEFAULT 0 1 0\nSPACE 0 1 0\nHANGUL 0 1 2\n0x0020 SPACE\n0xAC00..0xD7A3 HANGUL\n", .{});
    try tw.writeFileBytes("unk.def", "DEFAULT,0,0,500,SY,*,*,*,*,*,*,*\nSPACE,0,0,100,SP,*,*,*,*,*,*,*\nHANGUL,1,1,800,UNKNOWN,*,*,*,*,*,*,*\n", .{});
    try tw.writeFileBytes("matrix.def", "2 2\n0 0 0\n0 1 10\n1 0 20\n1 1 -30\n", .{});
    try tw.writeFileBytes("pos-id.def", "NNG,*,*,*,*,*,*,* 150\nUNKNOWN,*,*,*,*,*,*,* 999\n", .{});
    try tw.writeFileBytes("dicrc", "cost-factor = 800\n", .{});
    try tw.writeFileBytes("NNG.csv", "안녕,1,1,200,NNG,*,T,안녕,*,*,*,*\n", .{});
    // Nested user-dic template with empty context IDs must be ignored by root lexicon loader
    try tw.writeFileBytes("user-dic/nnp.csv", "무시단어,,,,NNP,*,F,무시단어,*,*,*,*\n", .{});
    try tw.finishPedantically();
    try compressor.finish();

    const gz_bytes = out_buf.written();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(gz_bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);

    try t.expectError(error.ArchiveHashMismatch, compileFromTarGzBytes(t.allocator, gz_bytes, "0000000000000000000000000000000000000000000000000000000000000000"));

    var compiled = try compileFromTarGzBytes(t.allocator, gz_bytes, &hex);
    defer compiled.deinit(t.allocator);

    var sys = try ko.PreparedDictionary.initBorrowed(t.allocator, compiled.assets.sys_dic);
    defer sys.deinit();
    try t.expectEqual(@as(usize, 1), sys.entryCount());
}

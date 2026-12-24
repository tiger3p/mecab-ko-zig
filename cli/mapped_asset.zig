// SPDX-License-Identifier: BSD-3-Clause
// Owns file mappings outside the core; borrowed lexicon data must end before deinit.
const std = @import("std");
const builtin = @import("builtin");
const ko = @import("mecab_ko");

pub const MappedAsset = struct {
    io: std.Io,
    mapping: std.Io.File.MemoryMap,

    pub fn init(a: std.mem.Allocator, io: std.Io, directory: []const u8, name: []const u8) !MappedAsset {
        const path = try std.fs.path.join(a, &.{ directory, name });
        defer a.free(path);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > 512 * 1024 * 1024) return error.StreamTooLong;
        if (stat.size == 0) return .{
            .io = io,
            .mapping = .{ .file = file, .offset = 0, .memory = &.{}, .section = null },
        };
        const mapping = try file.createMemoryMap(io, .{
            .len = @intCast(stat.size),
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        return .{ .io = io, .mapping = mapping };
    }

    pub fn bytes(self: *const MappedAsset) []const u8 {
        return self.mapping.memory;
    }

    /// After dictionary validation/copying, only feature bytes remain borrowed.
    /// Release whole leading pages without moving the remaining feature addresses.
    /// Non-POSIX mappings and Io's allocated fallback retain their original resource.
    pub fn retainSuffix(self: *MappedAsset, suffix: []const u8) void {
        switch (builtin.os.tag) {
            .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {},
            else => return,
        }
        if (self.mapping.section == null) return;
        const offset = @intFromPtr(suffix.ptr) - @intFromPtr(self.mapping.memory.ptr);
        std.debug.assert(offset <= self.mapping.memory.len and suffix.len == self.mapping.memory.len - offset);
        const page_size = std.heap.pageSize();
        const discarded = offset - offset % page_size;
        if (discarded == 0) return;
        std.posix.munmap(self.mapping.memory[0..discarded]);
        self.mapping.memory = @alignCast(self.mapping.memory[discarded..]);
        self.mapping.offset += discarded;
    }

    /// Called by the load owner before publishing dictionary/Entry/result borrows.
    /// Validate through the original mapping, then borrow a fresh feature/FST
    /// view of the same immutable open file. Destroying the old view releases its
    /// validation residency without moving Entry records or changing file bytes.
    /// Failed creation leaves the original dictionary and mapping intact.
    pub fn retainDictionary(self: *MappedAsset, dictionary: *ko.Dictionary) !void {
        // Mapped v2 records and cache remain live. This installation view has
        // never scanned features; keep the original complete immutable map.
        if (dictionary.mapped_records.len != 0 or self.mapping.section == null) return;
        const suffix = dictionary.image;
        const offset = @intFromPtr(suffix.ptr) - @intFromPtr(self.mapping.memory.ptr);
        std.debug.assert(offset <= self.mapping.memory.len and suffix.len == self.mapping.memory.len - offset);
        const retained = if (dictionary.owns_trie) offset else @intFromPtr(dictionary.darts.ptr) - @intFromPtr(self.mapping.memory.ptr);
        std.debug.assert(retained <= offset);
        const page_size = std.heap.pageSize();
        const start = retained - retained % page_size;
        const replacement = try self.mapping.file.createMemoryMap(self.io, .{
            .len = self.mapping.memory.len - start,
            .offset = self.mapping.offset + start,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        const features = replacement.memory[offset - start ..];
        if (dictionary.owns_trie) dictionary.rebindBorrowedFeatures(features) else dictionary.rebindPreparedStorage(replacement.memory[retained - start ..][0..dictionary.darts.len], features);
        self.mapping.destroy(self.io);
        self.mapping = replacement;
    }

    pub fn deinit(self: *MappedAsset) void {
        const file = self.mapping.file;
        if (self.mapping.memory.len != 0) self.mapping.destroy(self.io);
        file.close(self.io);
        self.* = undefined;
    }
};

test "mapping keeps feature suffix addresses, preserves file bytes and handles empty files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const length = std.heap.pageSize() * 3 + 7;
    const image = try t.allocator.alloc(u8, length);
    defer t.allocator.free(image);
    for (image, 0..) |*byte, i| byte.* = @truncate(i);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "asset", .data = image });
    const path = try tmp.dir.realPathFileAlloc(t.io, "asset", t.allocator);
    defer t.allocator.free(path);
    var mapped = try MappedAsset.init(t.allocator, t.io, "", path);
    defer mapped.deinit();
    const original_address = @intFromPtr(mapped.bytes().ptr);
    const suffix = mapped.bytes()[std.heap.pageSize() * 2 + 3 ..];
    const address = @intFromPtr(suffix.ptr);
    mapped.retainSuffix(suffix);
    if (mapped.mapping.section != null and switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
        else => false,
    }) {
        try t.expectEqual(original_address + std.heap.pageSize() * 2, @intFromPtr(mapped.bytes().ptr));
        try t.expectEqual(length - std.heap.pageSize() * 2, mapped.bytes().len);
    }
    try t.expectEqual(address, @intFromPtr(suffix.ptr));
    try t.expectEqualSlices(u8, image[std.heap.pageSize() * 2 + 3 ..], suffix);
    const original = try tmp.dir.readFileAlloc(t.io, "asset", t.allocator, .limited(length + 1));
    defer t.allocator.free(original);
    try t.expectEqualSlices(u8, image, original);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "empty", .data = "" });
    const empty_path = try tmp.dir.realPathFileAlloc(t.io, "empty", t.allocator);
    defer t.allocator.free(empty_path);
    var empty = try MappedAsset.init(t.allocator, t.io, "", empty_path);
    defer empty.deinit();
    try t.expectError(error.InvalidHeader, ko.Dictionary.initBorrowed(t.allocator, empty.bytes()));
    try t.expectError(error.InvalidMatrix, ko.Costs.initBorrowed(t.allocator, empty.bytes(), ""));
}

test "allocated Io fallback keeps its complete mapping and deinitializes safely" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "asset", .data = "borrowed bytes" });
    const path = try tmp.dir.realPathFileAlloc(t.io, "asset", t.allocator);
    defer t.allocator.free(path);
    var threaded = std.Io.Threaded.init(t.allocator, .{ .disable_memory_mapping = true });
    defer threaded.deinit();
    var mapped = try MappedAsset.init(t.allocator, threaded.io(), "", path);
    defer mapped.deinit();
    const address = @intFromPtr(mapped.bytes().ptr);
    mapped.retainSuffix(mapped.bytes()[3..]);
    try t.expectEqual(address, @intFromPtr(mapped.bytes().ptr));
    try t.expectEqualStrings("borrowed bytes", mapped.bytes());
}

fn failMapping(_: ?*anyopaque, _: std.Io.File, _: std.Io.File.MemoryMap.CreateOptions) std.Io.File.MemoryMap.CreateError!std.Io.File.MemoryMap {
    return error.OutOfMemory;
}

test "fresh feature mapping preserves Entry records and source on creation failure" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const token = 72 + 600 * 8;
    const features = token + 16;
    const length = std.heap.pageSize() * 3 + 7;
    const image = try t.allocator.alloc(u8, features + length);
    defer t.allocator.free(image);
    @memset(image, 0);
    std.mem.writeInt(u32, image[0..4], @as(u32, @intCast(image.len)) ^ 0xef718f77, .little);
    std.mem.writeInt(u32, image[4..8], 102, .little);
    std.mem.writeInt(u32, image[12..16], 1, .little);
    std.mem.writeInt(u32, image[16..20], 1, .little);
    std.mem.writeInt(u32, image[20..24], 1, .little);
    std.mem.writeInt(u32, image[24..28], 600 * 8, .little);
    std.mem.writeInt(u32, image[28..32], 16, .little);
    std.mem.writeInt(u32, image[32..36], @intCast(length), .little);
    @memcpy(image[40..45], "UTF-8");
    std.mem.writeInt(i32, image[72..76], 1, .little);
    const arc = 72 + (1 + 'A' + 1) * 8;
    std.mem.writeInt(i32, image[arc..][0..4], 300, .little);
    std.mem.writeInt(u32, image[arc + 4 ..][0..4], 1, .little);
    std.mem.writeInt(i32, image[72 + 300 * 8 ..][0..4], -2, .little);
    std.mem.writeInt(u32, image[72 + 300 * 8 + 4 ..][0..4], 300, .little);
    std.mem.writeInt(i16, image[token + 6 ..][0..2], -7, .little);
    @memset(image[features .. image.len - 1], 'x');
    try tmp.dir.writeFile(t.io, .{ .sub_path = "dictionary", .data = image });
    const path = try tmp.dir.realPathFileAlloc(t.io, "dictionary", t.allocator);
    defer t.allocator.free(path);
    for ([_]bool{ false, true }) |disable_mapping| {
        var threaded = std.Io.Threaded.init(t.allocator, .{ .disable_memory_mapping = disable_mapping });
        defer threaded.deinit();
        var mapped = try MappedAsset.init(t.allocator, threaded.io(), "", path);
        defer mapped.deinit();
        var dictionary = try ko.Dictionary.initBorrowed(t.allocator, mapped.bytes());
        defer dictionary.deinit();
        const entry_address = dictionary.entries.ptr;
        const original_pool = dictionary.image.ptr;
        if (mapped.mapping.section != null) {
            const original_io = mapped.io;
            var failing_vtable = original_io.vtable.*;
            failing_vtable.fileMemoryMapCreate = failMapping;
            mapped.io = .{ .userdata = original_io.userdata, .vtable = &failing_vtable };
            try t.expectError(error.OutOfMemory, mapped.retainDictionary(&dictionary));
            mapped.io = original_io;
            try t.expect(dictionary.image.ptr == original_pool);
            try t.expectEqualSlices(u8, image[features..], dictionary.image);
        }
        try mapped.retainDictionary(&dictionary);
        try t.expect(dictionary.entries.ptr == entry_address);
        try t.expectEqualSlices(u8, image[features..], dictionary.image);
        var worker = ko.Worker.init(t.allocator);
        defer worker.deinit();
        try worker.begin(&dictionary, "A");
        const matches = try worker.lookup(0);
        try t.expectEqual(@as(usize, 1), matches.len);
        try t.expectEqual(@as(i16, -7), matches[0].entry.word_cost);
        try t.expectEqualSlices(u8, image[features .. image.len - 1], matches[0].entry.feature);
        if (disable_mapping) try t.expect(dictionary.image.ptr == original_pool);
    }
    const original = try tmp.dir.readFileAlloc(t.io, "dictionary", t.allocator, .limited(image.len + 1));
    defer t.allocator.free(original);
    try t.expectEqualSlices(u8, image, original);
}

test "decoded prepared mapping retains borrowed FST and Entry feature addresses through failure" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [92]u8 = @splat(0);
    @memcpy(bytes[0..8], "MKZFST01");
    for ([_]struct { offset: usize, value: u32 }{
        .{ .offset = 8, .value = 2 },
        .{ .offset = 16, .value = 1 },
        .{ .offset = 20, .value = 1 },
        .{ .offset = 24, .value = 1 },
        .{ .offset = 28, .value = 7 },
        .{ .offset = 32, .value = 5 },
        .{ .offset = 36, .value = 3 },
        .{ .offset = 44, .value = 2 },
        .{ .offset = 72, .value = 23 },
        .{ .offset = 76, .value = 4 },
    }) |item| std.mem.writeInt(u32, bytes[item.offset..][0..4], item.value, .little);
    @memcpy(bytes[80..87], &[_]u8{ 32, 0, 1, 64, 1, 'A', 3 });
    @memcpy(bytes[87..92], "WORD\x00");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "prepared", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(t.io, "prepared", t.allocator);
    defer t.allocator.free(path);
    for ([_]bool{ false, true }) |disabled| {
        var threaded = std.Io.Threaded.init(t.allocator, .{ .disable_memory_mapping = disabled });
        defer threaded.deinit();
        var mapping = try MappedAsset.init(t.allocator, threaded.io(), "", path);
        defer mapping.deinit();
        var dictionary = try ko.PreparedDictionary.initBorrowed(t.allocator, mapping.bytes());
        defer dictionary.deinit();
        const records = dictionary.entries.ptr;
        const trie = dictionary.darts.ptr;
        if (mapping.mapping.section != null) {
            const original_io = mapping.io;
            var vtable = original_io.vtable.*;
            vtable.fileMemoryMapCreate = failMapping;
            mapping.io = .{ .userdata = original_io.userdata, .vtable = &vtable };
            try t.expectError(error.OutOfMemory, mapping.retainDictionary(&dictionary));
            mapping.io = original_io;
            try t.expect(dictionary.darts.ptr == trie);
        }
        try mapping.retainDictionary(&dictionary);
        try t.expect(dictionary.entries.ptr == records);
        try t.expectEqualStrings("WORD", dictionary.entries[0].feature);
        var worker = ko.Worker.init(t.allocator);
        defer worker.deinit();
        try worker.begin(&dictionary, "A");
        try t.expectEqual(@as(usize, 1), (try worker.lookup(0)).len);
    }
}

test "mapped native and allocated views retain complete records without remapping" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [92]u8 = @splat(0);
    @memcpy(bytes[0..8], "MKZFST01");
    for ([_]struct { offset: usize, value: u32 }{
        .{ .offset = 8, .value = 2 },   .{ .offset = 16, .value = 1 },
        .{ .offset = 20, .value = 1 },  .{ .offset = 24, .value = 1 },
        .{ .offset = 28, .value = 7 },  .{ .offset = 32, .value = 5 },
        .{ .offset = 36, .value = 3 },  .{ .offset = 44, .value = 2 },
        .{ .offset = 72, .value = 23 }, .{ .offset = 76, .value = 4 },
    }) |item| std.mem.writeInt(u32, bytes[item.offset..][0..4], item.value, .little);
    @memcpy(bytes[80..87], &[_]u8{ 32, 0, 1, 64, 1, 'A', 3 });
    @memcpy(bytes[87..92], "WORD\x00");
    var checked = try ko.PreparedDictionary.initBorrowed(t.allocator, &bytes);
    checked.deinit();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mapped", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(t.io, "mapped", t.allocator);
    defer t.allocator.free(path);
    for ([_]bool{ false, true }) |disabled| {
        var threaded = std.Io.Threaded.init(t.allocator, .{ .disable_memory_mapping = disabled });
        defer threaded.deinit();
        var mapping = try MappedAsset.init(t.allocator, threaded.io(), "", path);
        defer mapping.deinit();
        var dictionary = try ko.PreparedDictionary.initMappedTrustedBorrowed(t.failing_allocator, mapping.bytes());
        defer dictionary.deinit();
        const original = mapping.bytes().ptr;
        const records = dictionary.mapped_records.ptr;
        const original_io = mapping.io;
        var vtable = original_io.vtable.*;
        vtable.fileMemoryMapCreate = failMapping;
        mapping.io = .{ .userdata = original_io.userdata, .vtable = &vtable };
        try mapping.retainDictionary(&dictionary);
        mapping.io = original_io;
        try t.expect(mapping.bytes().ptr == original and dictionary.mapped_records.ptr == records);
        try t.expectEqual(@as(usize, 0), dictionary.entries.len);
        try t.expectEqual(@as(usize, 1), dictionary.entryCount());
        try t.expectEqualStrings("WORD", dictionary.entryRange(0, 1).at(0).value().feature);
        try t.expectEqualSlices(u8, &bytes, mapping.bytes());
    }
}

// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const ko = @import("../lexicon/dictionary.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const units = 2048;
const token_offset = 72 + units * 8;
const pool = "NNG,*,F,가,*,*,*,*\x00NNP,*,F,가,*,*,*,*\x00NNG,*,F,가나,*,*,*,*\x00";

fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}

// Independently constructed linear trie: 가 -> entries 0,1; 가나 -> entry 2.
fn fixture(allocator: Allocator) ![]u8 {
    const bytes = try allocator.alloc(u8, token_offset + 3 * 16 + pool.len);
    @memset(bytes, 0);
    put(u32, bytes, 0, @as(u32, @intCast(bytes.len)) ^ 0xef718f77);
    put(u32, bytes, 4, 102);
    put(u32, bytes, 12, 3);
    put(u32, bytes, 16, 2);
    put(u32, bytes, 20, 2);
    put(u32, bytes, 24, units * 8);
    put(u32, bytes, 28, 3 * 16);
    put(u32, bytes, 32, pool.len);
    @memcpy(bytes[40..45], "UTF-8");
    put(i32, bytes, 72, 1);
    var base: usize = 1;
    for ("가나", 0..) |byte, i| {
        const next = base + byte + 1;
        const next_base = 1 + (i + 1) * 256;
        put(i32, bytes, 72 + next * 8, @intCast(next_base));
        put(u32, bytes, 72 + next * 8 + 4, @intCast(base));
        base = next_base;
        if (i == 2 or i == 5) {
            put(i32, bytes, 72 + base * 8, if (i == 2) -3 else -514);
            put(u32, bytes, 72 + base * 8 + 4, @intCast(base));
        }
    }
    var offset: usize = 0;
    for (0..3) |i| {
        put(u16, bytes, token_offset + i * 16, 1);
        put(u16, bytes, token_offset + i * 16 + 2, 1);
        put(u16, bytes, token_offset + i * 16 + 4, @intCast(40 + i));
        put(i16, bytes, token_offset + i * 16 + 6, if (i == 0) -7 else if (i == 1) 5 else 9);
        put(u32, bytes, token_offset + i * 16 + 8, @intCast(offset));
        offset += std.mem.indexOfScalar(u8, pool[offset..], 0).? + 1;
    }
    @memcpy(bytes[token_offset + 48 ..], pool);
    return bytes;
}

test "independent prefix order, signed costs and absolute UTF-8 byte spans" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, " 가나!");
    try testing.expectEqual(@as(usize, 0), (try worker.lookup(0)).len);
    const matches = try worker.lookup(1);
    try testing.expectEqual(@as(usize, 3), matches.len);
    for (matches, 0..) |match, i| {
        try testing.expectEqual(@as(u32, @intCast(i)), match.token_index);
        try testing.expectEqual(@as(usize, 1), match.span.start);
        try testing.expectEqual(@as(usize, if (i < 2) 4 else 7), match.span.end);
        try testing.expectEqual(@as(u16, @intCast(40 + i)), match.entry.pos_id);
    }
    try testing.expectEqual(@as(i16, -7), matches[0].entry.word_cost);
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", matches[1].entry.feature);
}

test "boundary errors invalidate views and worker remains reusable" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try testing.expectError(error.NotStarted, worker.lookup(0));
    try testing.expectError(error.NoResult, worker.snapshot(testing.allocator));
    try worker.begin(&dictionary, "가나");
    _ = try worker.lookup(0);
    try testing.expectError(error.InvalidOffset, worker.lookup(1));
    try testing.expectEqual(@as(usize, 0), worker.candidates.items.len);
    try testing.expectError(error.NoResult, worker.snapshot(testing.allocator));
    try testing.expectError(error.InvalidOffset, worker.lookup(7));
    try testing.expectEqual(@as(usize, 0), (try worker.lookup(6)).len);
    for ([_][]const u8{ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xea\xb0" }) |invalid| {
        try testing.expectError(error.InvalidUtf8, worker.begin(&dictionary, invalid));
    }
    try testing.expectError(error.NotStarted, worker.lookup(0));
    for ([_][]const u8{ "", "🙂", "\x00", "없는말" }) |input| {
        try worker.begin(&dictionary, input);
        try testing.expectEqual(@as(usize, 0), (try worker.lookup(0)).len);
    }
    try worker.begin(&dictionary, "가\x00나");
    try testing.expectEqual(@as(usize, 2), (try worker.lookup(0)).len);
}

test "owned result survives source mutation and all borrowed owners being freed" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    @memset(bytes, 0); // init must have taken a copy.
    var worker = ko.Worker.init(testing.allocator);
    var input = "가나".*;
    try worker.begin(&dictionary, &input);
    _ = try worker.lookup(0);
    var owned = try worker.snapshot(testing.allocator);
    defer owned.deinit();
    worker.reset();
    worker.deinit();
    dictionary.deinit();
    @memset(&input, 0);
    try testing.expectEqualStrings("가나", owned.input);
    try testing.expectEqual(@as(usize, 3), owned.matches.len);
    try testing.expectEqualStrings("NNG,*,F,가나,*,*,*,*", owned.matches[2].entry.feature);
}

test "context dimensions follow previous-right and current-left orientation" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    put(u32, bytes, 16, 3); // right contexts, not left contexts
    put(u16, bytes, token_offset + 2, 2);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    try testing.expectEqual(@as(u32, 3), dictionary.right_context_count);
    try testing.expectEqual(@as(u32, 2), dictionary.left_context_count);
    put(u16, bytes, token_offset, 2); // left ID 2 is outside 0..2
    try testing.expectError(error.InvalidContextId, ko.Dictionary.init(testing.allocator, bytes));
    put(u16, bytes, token_offset, 1);
    put(u32, bytes, 20, 3);
    put(u32, bytes, 8, 1);
    var user = try ko.Dictionary.init(testing.allocator, bytes);
    defer user.deinit();
    try testing.expect(!dictionary.compatible(&user));
    try testing.expectEqual(ko.Dictionary.Kind.user, user.kind);
}

test "untrusted header and section lengths are rejected" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    for (0..72) |len| try testing.expectError(error.InvalidHeader, ko.Dictionary.init(testing.allocator, bytes[0..len]));
    const edits = [_]struct { offset: usize, value: u32, err: anyerror }{
        .{ .offset = 0, .value = 0, .err = error.InvalidHeader },
        .{ .offset = 4, .value = 103, .err = error.UnsupportedVersion },
        .{ .offset = 8, .value = 3, .err = error.UnsupportedKind },
        .{ .offset = 12, .value = 99999, .err = error.InvalidSections },
        .{ .offset = 16, .value = 0, .err = error.InvalidHeader },
        .{ .offset = 20, .value = 65536, .err = error.InvalidHeader },
        .{ .offset = 24, .value = 0xfffffff8, .err = error.InvalidSections },
        .{ .offset = 28, .value = 17, .err = error.InvalidSections },
        .{ .offset = 32, .value = 0xffffffff, .err = error.InvalidSections },
        .{ .offset = 36, .value = 1, .err = error.InvalidHeader },
    };
    for (edits) |edit| {
        const old = std.mem.readInt(u32, bytes[edit.offset..][0..4], .little);
        put(u32, bytes, edit.offset, edit.value);
        try testing.expectError(edit.err, ko.Dictionary.init(testing.allocator, bytes));
        put(u32, bytes, edit.offset, old);
    }
    bytes[40] = 'X';
    try testing.expectError(error.UnsupportedCharset, ko.Dictionary.init(testing.allocator, bytes));
}

test "invalid trie, terminal, feature and context references fail at load" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    const edits = [_]struct { offset: usize, value: u32, err: anyerror }{
        .{ .offset = 72, .value = 0x7fffffff, .err = error.InvalidTrie },
        .{ .offset = 72 + 2 * 8 + 4, .value = 1, .err = error.InvalidTrie },
        .{ .offset = 72 + 769 * 8, .value = @bitCast(@as(i32, -1026)), .err = error.InvalidTrie },
        .{ .offset = 72 + 769 * 8 + 4, .value = 770, .err = error.InvalidTrie },
        .{ .offset = token_offset, .value = 65535, .err = error.InvalidContextId },
        .{ .offset = token_offset + 8, .value = 1, .err = error.InvalidFeature },
        .{ .offset = token_offset + 8, .value = 0xffffffff, .err = error.InvalidFeature },
        .{ .offset = token_offset + 12, .value = 1, .err = error.UnsupportedCompoundField },
    };
    for (edits) |edit| {
        const old = std.mem.readInt(u32, bytes[edit.offset..][0..4], .little);
        put(u32, bytes, edit.offset, edit.value);
        try testing.expectError(edit.err, ko.Dictionary.init(testing.allocator, bytes));
        put(u32, bytes, edit.offset, old);
    }
    bytes[bytes.len - 1] = 'x';
    try testing.expectError(error.InvalidFeature, ko.Dictionary.init(testing.allocator, bytes));
    bytes[bytes.len - 1] = 0;
    bytes[token_offset + 48] = 0xff;
    try testing.expectError(error.InvalidFeature, ko.Dictionary.init(testing.allocator, bytes));
}

fn allocationCycle(allocator: Allocator, bytes: []const u8) !void {
    var dictionary = try ko.Dictionary.init(allocator, bytes);
    defer dictionary.deinit();
    var worker = ko.Worker.init(allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, "가나");
    _ = try worker.lookup(0);
    var owned = try worker.snapshot(allocator);
    defer owned.deinit();
}

test "every allocation failure in load lookup and owned copy frees memory" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, allocationCycle, .{bytes});
}

test "allocation failure hides partial results and allows retry" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var worker = ko.Worker.init(failing.allocator());
    defer worker.deinit();
    try worker.candidates.ensureTotalCapacityPrecise(failing.allocator(), 1);
    try worker.begin(&dictionary, "가나");
    try testing.expectError(error.OutOfMemory, worker.lookup(0));
    try testing.expectEqual(@as(usize, 0), worker.candidates.items.len);
    try testing.expectError(error.NoResult, worker.snapshot(testing.allocator));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try testing.expectEqual(@as(usize, 3), (try worker.lookup(0)).len);
    var clone_failure = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, worker.snapshot(clone_failure.allocator()));
    try testing.expectEqual(@as(usize, 3), worker.candidates.items.len);
    try testing.expect(worker.has_result);
}

fn threadQuery(dictionary: *const ko.Dictionary, ok: *bool) void {
    var buffer: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var worker = ko.Worker.init(fixed.allocator());
    defer worker.deinit();
    worker.begin(dictionary, "가나") catch return;
    for (0..100) |_| {
        const result = worker.lookup(0) catch return;
        if (result.len != 3 or result[0].entry.word_cost != -7 or result[2].span.end != 6) return;
    }
    ok.* = true;
}

test "four independent workers share one read-only snapshot" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    var ok: [4]bool = @splat(false);
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    errdefer for (threads[0..started]) |thread| thread.join();
    for (&threads, &ok) |*thread, *result| {
        thread.* = try std.Thread.spawn(.{}, threadQuery, .{ &dictionary, result });
        started += 1;
    }
    for (threads) |thread| thread.join();
    started = 0;
    for (ok) |result| try testing.expect(result);
}

test "prefix iterator borrows full homograph ranges and preserves terminal order" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, "가나X");
    _ = try worker.lookup(0);
    var it = try worker.prefixes(0);
    try testing.expectError(error.NoResult, worker.snapshot(testing.allocator));
    const first = it.next().?;
    try testing.expectEqual(@as(u32, 0), first.token_index);
    try testing.expectEqual(@as(usize, 3), first.span.end);
    try testing.expectEqual(@as(usize, 2), first.entries.len);
    try testing.expect(first.entries.ptr == dictionary.entries.ptr);
    const second = it.next().?;
    try testing.expectEqual(@as(u32, 2), second.token_index);
    try testing.expectEqual(@as(usize, 6), second.span.end);
    try testing.expectEqual(@as(usize, 1), second.entries.len);
    try testing.expectEqual(@as(u16, 42), second.entries[0].pos_id);
    try testing.expect(it.next() == null);
    try testing.expect(it.next() == null);
    try testing.expectError(error.InvalidOffset, worker.prefixes(1));
}

test "validated prefix entry owns worker invalidation and preserves owned snapshots" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, "가나");
    _ = try worker.lookup(0);
    var owned = try worker.snapshot(testing.allocator);
    defer owned.deinit();
    var iterator = try worker.prefixesValidated(&dictionary, "가나", 0);
    const first = iterator.next().?;
    try testing.expectEqual(@as(usize, 2), first.entries.len);
    try testing.expectEqualDeep(ko.Span{ .start = 0, .end = 3 }, first.span);
    try testing.expectEqual(@as(u16, 40), first.entries[0].pos_id);
    try testing.expectEqual(@as(u16, 41), first.entries[1].pos_id);
    try testing.expectEqual(@as(u16, 42), iterator.next().?.entries[0].pos_id);
    try testing.expect(iterator.next() == null);
    try testing.expectError(error.NoResult, worker.snapshot(testing.allocator));
    try testing.expectEqual(@as(usize, 3), owned.matches.len);
    try testing.expectError(error.InvalidOffset, worker.prefixesValidated(&dictionary, "가나", 1));
    try testing.expectError(error.NoResult, worker.snapshot(testing.allocator));
    var eof = try worker.prefixesValidated(&dictionary, "가나", 6);
    try testing.expect(eof.next() == null);
    try testing.expectEqual(@as(usize, 3), (try worker.lookup(0)).len);
}

fn ownedDictionaryCycle(allocator: Allocator) !void {
    const bytes = try fixture(allocator);
    var dictionary = try ko.Dictionary.initOwned(allocator, bytes);
    defer dictionary.deinit();
    try testing.expectEqual(72 + dictionary.darts.len + pool.len, dictionary.image.len);
    try testing.expect(dictionary.compact);
    try testing.expectEqualStrings(pool, dictionary.image[72 + dictionary.darts.len ..]);
    try testing.expectEqualStrings("NNG,*,F,가,*,*,*,*", dictionary.entries[0].feature);
    try testing.expectEqualStrings("NNG,*,F,가나,*,*,*,*", dictionary.entries[2].feature);
}

test "owned dictionary consumes input and compacts redundant tokens through allocation failures" {
    try ownedDictionaryCycle(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, ownedDictionaryCycle, .{});
    const malformed = try testing.allocator.alloc(u8, 3);
    @memset(malformed, 0);
    try testing.expectError(error.InvalidHeader, ko.Dictionary.initOwned(testing.allocator, malformed));
}

test "compaction rebases features after forced relocation and cleans fallback OOM" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var relocating = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var dictionary = try ko.Dictionary.init(relocating.allocator(), bytes);
    try testing.expect(relocating.alloc_index > 3);
    try testing.expectEqualStrings("NNG,*,F,가,*,*,*,*", dictionary.entries[0].feature);
    try testing.expectEqualStrings("NNG,*,F,가나,*,*,*,*", dictionary.entries[2].feature);
    dictionary.deinit();
    try testing.expectEqual(relocating.allocated_bytes, relocating.freed_bytes);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2, .resize_fail_index = 0 });
    try testing.expectError(error.OutOfMemory, ko.Dictionary.init(failing.allocator(), bytes));
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "compact and legacy strides produce identical prefix ranges" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    // Non-owning test view shares entries and borrows the original trie bytes.
    // Only dictionary owns allocations and is deinitialized.
    var legacy = dictionary;
    legacy.compact = false;
    legacy.fst_root = null;
    legacy.fst_output = 0;
    legacy.darts = bytes[72..token_offset];
    var compact_worker = ko.Worker.init(testing.allocator);
    defer compact_worker.deinit();
    var legacy_worker = ko.Worker.init(testing.allocator);
    defer legacy_worker.deinit();
    for ([_][]const u8{ "", "가", "가나", "가나다", "A가나", "각", "힣", "中", "\x00", "🙂" }) |input| {
        try compact_worker.begin(&dictionary, input);
        try legacy_worker.begin(&legacy, input);
        try testing.expectEqualDeep(try legacy_worker.lookup(0), try compact_worker.lookup(0));
    }
    try compact_worker.begin(&dictionary, "A가나");
    try legacy_worker.begin(&legacy, "A가나");
    try testing.expectEqualDeep(try legacy_worker.lookup(1), try compact_worker.lookup(1));
}

test "valid large root compiles without truncation" {
    const root: usize = 1 << 22;
    const large_units = root + 257;
    const tokens_at = 72 + large_units * 8;
    const bytes = try testing.allocator.alloc(u8, tokens_at + 16 + 1);
    defer testing.allocator.free(bytes);
    @memset(bytes, 0);
    put(u32, bytes, 0, @as(u32, @intCast(bytes.len)) ^ 0xef718f77);
    put(u32, bytes, 4, 102);
    put(u32, bytes, 12, 1);
    put(u32, bytes, 16, 1);
    put(u32, bytes, 20, 1);
    put(u32, bytes, 24, large_units * 8);
    put(u32, bytes, 28, 16);
    put(u32, bytes, 32, 1);
    @memcpy(bytes[40..45], "UTF-8");
    put(i32, bytes, 72, root);
    put(i32, bytes, 72 + (root + 'A' + 1) * 8, 1);
    put(u32, bytes, 72 + (root + 'A' + 1) * 8 + 4, root);
    put(i32, bytes, 72 + 8, -2);
    put(u32, bytes, 72 + 8 + 4, 1);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    try testing.expect(!dictionary.compact);
    try testing.expect(dictionary.fst_root != null);
    try testing.expect(dictionary.darts.len < 32);
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, "A");
    const matches = try worker.lookup(0);
    try testing.expectEqual(@as(usize, 1), matches.len);
    try testing.expectEqual(@as(u32, 0), matches[0].token_index);
    try testing.expectEqualDeep(ko.Span{ .start = 0, .end = 1 }, matches[0].span);
}

test "terminal unit cannot impersonate a zero-byte transition" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    put(i32, bytes, 72 + 2 * 8, -258);
    put(u32, bytes, 72 + 2 * 8 + 4, 2);
    var dictionary = try ko.Dictionary.init(testing.allocator, bytes);
    defer dictionary.deinit();
    try testing.expect(dictionary.compact);
    var legacy = dictionary;
    legacy.compact = false;
    legacy.fst_root = null;
    legacy.fst_output = 0;
    legacy.darts = bytes[72..token_offset];
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, "\x00");
    try testing.expectEqual(@as(usize, 0), (try worker.lookup(0)).len);
    try worker.begin(&legacy, "\x00");
    try testing.expectEqual(@as(usize, 0), (try worker.lookup(0)).len);
}

fn borrowedCycle(a: Allocator) !void {
    const image = try fixture(a);
    defer a.free(image);
    const untouched = try a.dupe(u8, image);
    defer a.free(untouched);
    var dictionary = try ko.Dictionary.initBorrowed(a, image);
    defer dictionary.deinit();
    try testing.expectEqualSlices(u8, untouched, image);
    try testing.expectEqual(@intFromPtr(image.ptr) + token_offset + 48, @intFromPtr(dictionary.image.ptr));
    try testing.expect(dictionary.compact and !dictionary.owns_image);
    try testing.expect(dictionary.fst_root != null);
    try testing.expect(dictionary.darts.len < units * 4);
    var worker = ko.Worker.init(a);
    defer worker.deinit();
    try worker.begin(&dictionary, " 가나!");
    const matches = try worker.lookup(1);
    try testing.expectEqual(@as(usize, 3), matches.len);
    try testing.expectEqual(@as(i16, -7), matches[0].entry.word_cost);
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", matches[1].entry.feature);
    try testing.expectEqual(@as(usize, 7), matches[2].span.end);
}

test "borrowed dictionary owns FST and entries while preserving source and failures" {
    try borrowedCycle(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, borrowedCycle, .{});
    const image = try fixture(testing.allocator);
    defer testing.allocator.free(image);
    put(u32, image, token_offset + 8, 1);
    try testing.expectError(error.InvalidFeature, ko.Dictionary.initBorrowed(testing.allocator, image));
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, image[token_offset + 8 ..][0..4], .little));
}

test "cyclic valid dictionary keeps legacy representation and exact prefix behavior" {
    const bytes = try fixture(testing.allocator);
    defer testing.allocator.free(bytes);
    // Root has an ASCII self-loop alongside the independently expected Korean keys.
    put(i32, bytes, 72 + (1 + 'a' + 1) * 8, 1);
    put(u32, bytes, 72 + (1 + 'a' + 1) * 8 + 4, 1);
    var dictionary = try ko.Dictionary.initBorrowed(testing.allocator, bytes);
    defer dictionary.deinit();
    try testing.expect(dictionary.fst_root == null and dictionary.compact);
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, "aaa가나");
    const matches = try worker.lookup(0);
    try testing.expectEqual(@as(usize, 3), matches.len);
    try testing.expectEqualDeep(ko.Span{ .start = 0, .end = 6 }, matches[0].span);
    try testing.expectEqualDeep(ko.Span{ .start = 0, .end = 9 }, matches[2].span);
    for (matches, 0..) |match, i| try testing.expectEqual(@as(u32, @intCast(i)), match.token_index);
    try testing.expectEqual(@as(i16, -7), matches[0].entry.word_cost);
    try testing.expectEqual(@as(i16, 5), matches[1].entry.word_cost);
    try testing.expectEqualStrings("NNG,*,F,가나,*,*,*,*", matches[2].entry.feature);
}

test "load owner rebinds identical features while keeping Entry addresses stable" {
    const image = try fixture(testing.allocator);
    defer testing.allocator.free(image);
    var dictionary = try ko.Dictionary.initBorrowed(testing.allocator, image);
    const entry_address = dictionary.entries.ptr;
    const replacement = try testing.allocator.dupe(u8, dictionary.image);
    defer testing.allocator.free(replacement);
    dictionary.rebindBorrowedFeatures(replacement);
    try testing.expect(entry_address == dictionary.entries.ptr);
    try testing.expect(dictionary.image.ptr == replacement.ptr);
    try testing.expect(dictionary.entries[0].feature.ptr == replacement.ptr);
    var worker = ko.Worker.init(testing.allocator);
    try worker.begin(&dictionary, "가나");
    _ = try worker.lookup(0);
    var owned = try worker.snapshot(testing.allocator);
    defer owned.deinit();
    worker.deinit();
    dictionary.deinit();
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", owned.matches[1].entry.feature);
    try testing.expectEqualStrings("NNG,*,F,가나,*,*,*,*", owned.matches[2].entry.feature);
}

const prepared = @import("../lexicon/prepared_dictionary.zig");

fn preparedLoadFailure(a: Allocator, bytes: []const u8) !void {
    var dictionary = try prepared.initBorrowed(a, bytes);
    defer dictionary.deinit();
}

test "prepared round trip preserves independent homographs and borrows immutable storage" {
    const raw = try fixture(testing.allocator);
    defer testing.allocator.free(raw);
    var source = try ko.Dictionary.init(testing.allocator, raw);
    defer source.deinit();
    const bytes = try prepared.encode(testing.allocator, &source, units);
    defer testing.allocator.free(bytes);
    var dictionary = try prepared.initBorrowed(testing.allocator, bytes);
    defer dictionary.deinit();
    try testing.expect(!dictionary.owns_image and !dictionary.owns_trie);
    try testing.expect(@intFromPtr(dictionary.darts.ptr) >= @intFromPtr(bytes.ptr));
    try testing.expect(@intFromPtr(dictionary.image.ptr) + dictionary.image.len == @intFromPtr(bytes.ptr) + bytes.len);
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&dictionary, " 가나!");
    const matches = try worker.lookup(1);
    try testing.expectEqual(@as(usize, 3), matches.len);
    for (matches, 0..) |match, index| {
        try testing.expectEqual(@as(u32, @intCast(index)), match.token_index);
        try testing.expectEqual(@as(u16, @intCast(40 + index)), match.entry.pos_id);
        try testing.expectEqualStrings(source.entries[index].feature, match.entry.feature);
        try testing.expectEqual(source.entries[index].word_cost, match.entry.word_cost);
        try testing.expectEqual(@as(usize, if (index < 2) 4 else 7), match.span.end);
    }
    var owned = try worker.snapshot(testing.allocator);
    defer owned.deinit();
    try worker.begin(&dictionary, "없는말");
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", owned.matches[1].entry.feature);
    try testing.checkAllAllocationFailures(testing.allocator, preparedLoadFailure, .{bytes});
}

test "prepared loader rejects malformed lengths features roots and graph outputs" {
    const raw = try fixture(testing.allocator);
    defer testing.allocator.free(raw);
    var source = try ko.Dictionary.initBorrowed(testing.allocator, raw);
    defer source.deinit();
    const original = try prepared.encode(testing.allocator, &source, units);
    defer testing.allocator.free(original);
    const bytes = try testing.allocator.dupe(u8, original);
    defer testing.allocator.free(bytes);
    for (0..original.len) |length| {
        try testing.expectError(error.InvalidPreparedHeader, prepared.initBorrowed(testing.allocator, original[0..length]));
    }
    const mutations = [_]struct { offset: usize, value: u32, err: anyerror }{
        .{ .offset = 8, .value = 1, .err = error.UnsupportedPreparedVersion },
        .{ .offset = 8, .value = 3, .err = error.UnsupportedPreparedVersion },
        .{ .offset = 12, .value = 8, .err = error.UnsupportedKind },
        .{ .offset = 16, .value = 0, .err = error.InvalidPreparedHeader },
        .{ .offset = 20, .value = 65536, .err = error.InvalidPreparedHeader },
        .{ .offset = 36, .value = 1, .err = error.InvalidPreparedTrie },
        .{ .offset = 40, .value = 0xffffffff, .err = error.InvalidPreparedTrie },
        .{ .offset = 44, .value = 1, .err = error.InvalidPreparedTrie },
        .{ .offset = 48, .value = 1, .err = error.InvalidPreparedHeader },
        .{ .offset = 64, .value = 65535, .err = error.InvalidContextId },
        .{ .offset = 72, .value = 1, .err = error.InvalidFeature },
        .{ .offset = 76, .value = 0xffffffff, .err = error.InvalidFeature },
    };
    for (mutations) |mutation| {
        @memcpy(bytes, original);
        put(u32, bytes, mutation.offset, mutation.value);
        try testing.expectError(mutation.err, prepared.initBorrowed(testing.allocator, bytes));
    }
    @memcpy(bytes, original);
    const trie_start = 64 + 3 * 16 + @as(usize, std.mem.readInt(u32, bytes[48..52], .little)) * 8;
    bytes[trie_start] |= 128;
    try testing.expectError(error.InvalidPreparedTrie, prepared.initBorrowed(testing.allocator, bytes));
    @memcpy(bytes, original);
    bytes[bytes.len - 1] = 'x';
    try testing.expectError(error.InvalidFeature, prepared.initBorrowed(testing.allocator, bytes));
    @memcpy(bytes, original);
    bytes[bytes.len - 2] = 255;
    try testing.expectError(error.InvalidFeature, prepared.initBorrowed(testing.allocator, bytes));
}

test "prepared budget matches compiler for independently constructed shared Darts DAG" {
    const count = 288;
    const records = 72 + count * 8;
    var raw: [records + 16 + 5]u8 = @splat(0);
    put(u32, &raw, 0, @as(u32, raw.len) ^ 0xef718f77);
    put(u32, &raw, 4, 102);
    put(u32, &raw, 12, 1);
    put(u32, &raw, 16, 1);
    put(u32, &raw, 20, 1);
    put(u32, &raw, 24, count * 8);
    put(u32, &raw, 28, 16);
    put(u32, &raw, 32, 5);
    @memcpy(raw[40..45], "UTF-8");
    put(i32, &raw, 72, 1);
    for (0..8) |level| {
        const base = 1 + 3 * level;
        for ("ab") |label| {
            const slot = 72 + (base + label + 1) * 8;
            put(i32, &raw, slot, @intCast(base + 3));
            put(u32, &raw, slot + 4, @intCast(base));
        }
    }
    put(i32, &raw, 72 + 25 * 8, -2);
    put(u32, &raw, 72 + 25 * 8 + 4, 25);
    @memcpy(raw[records + 16 ..], "WORD\x00");
    var source = try ko.Dictionary.initBorrowed(testing.allocator, &raw);
    defer source.deinit();
    try testing.expect(source.fst_root != null);
    const bytes = try prepared.encode(testing.allocator, &source, count * 2);
    defer testing.allocator.free(bytes);
    var dictionary = try prepared.initBorrowed(testing.allocator, bytes);
    defer dictionary.deinit();
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    for ([_][]const u8{ "aaaaaaaa", "bbbbbbbb", "abababab", "ababababa" }) |input| {
        try worker.begin(&dictionary, input);
        const found = try worker.lookup(0);
        try testing.expectEqual(@as(usize, 1), found.len);
        try testing.expectEqual(@as(usize, 8), found[0].span.end);
        try testing.expectEqualStrings("WORD", found[0].entry.feature);
    }
    try worker.begin(&dictionary, "aaaaaaa");
    try testing.expectEqual(@as(usize, 0), (try worker.lookup(0)).len);
    put(u32, bytes, 44, count);
    try testing.expectError(error.InvalidPreparedTrie, prepared.initBorrowed(testing.allocator, bytes));
}

fn trustedLoadFailure(a: Allocator, bytes: []const u8) !void {
    var dictionary = try prepared.initTrustedBorrowed(a, bytes);
    defer dictionary.deinit();
}

test "installed loader preserves validated entries features spans and OOM ownership" {
    const raw = try fixture(testing.allocator);
    defer testing.allocator.free(raw);
    var source = try ko.Dictionary.initBorrowed(testing.allocator, raw);
    defer source.deinit();
    const bytes = try prepared.encode(testing.allocator, &source, units * 2);
    defer testing.allocator.free(bytes);
    // Establish the installation-owner precondition using the external loader.
    var checked = try prepared.initBorrowed(testing.allocator, bytes);
    defer checked.deinit();
    var installed = try prepared.initTrustedBorrowed(testing.allocator, bytes);
    defer installed.deinit();
    for (checked.entries, installed.entries) |expected, actual| {
        try testing.expectEqual(expected.lc, actual.lc);
        try testing.expectEqual(expected.rc, actual.rc);
        try testing.expectEqual(expected.pos_id, actual.pos_id);
        try testing.expectEqual(expected.word_cost, actual.word_cost);
        try testing.expect(expected.feature.ptr == actual.feature.ptr);
        try testing.expectEqualStrings(expected.feature, actual.feature);
    }
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&installed, " 가나!");
    const found = try worker.lookup(1);
    try testing.expectEqual(@as(usize, 3), found.len);
    try testing.expectEqual(@as(usize, 4), found[1].span.end);
    try testing.expectEqual(@as(usize, 7), found[2].span.end);
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", found[1].entry.feature);
    try testing.checkAllAllocationFailures(testing.allocator, trustedLoadFailure, .{bytes});
}

fn mappedLookupCycle(a: Allocator, dictionary: *const ko.Dictionary) !void {
    var worker = ko.Worker.init(a);
    defer worker.deinit();
    try worker.begin(dictionary, "가나");
    const matches = try worker.lookup(0);
    try testing.expectEqual(@as(usize, 3), matches.len);
    var owned = try worker.snapshot(a);
    defer owned.deinit();
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", owned.matches[1].entry.feature);
}

test "mapped prepared records and offline cache borrow without any loader allocation" {
    const raw = try fixture(testing.allocator);
    defer testing.allocator.free(raw);
    var source = try ko.Dictionary.init(testing.allocator, raw);
    defer source.deinit();
    const bytes = try prepared.encode(testing.allocator, &source, units);
    defer testing.allocator.free(bytes);
    var checked = try prepared.initBorrowed(testing.allocator, bytes);
    defer checked.deinit();
    var mapped = try prepared.initMappedTrustedBorrowed(testing.failing_allocator, bytes);
    defer mapped.deinit();
    try testing.expectEqual(@as(usize, 0), mapped.entries.len);
    try testing.expectEqual(@as(usize, 3), mapped.entryCount());
    try testing.expectEqual(@as(usize, 11172), mapped.fst_hangul.len);
    try testing.expect(!mapped.owns_cache and !mapped.owns_image and !mapped.owns_trie);
    try testing.expectEqual(@intFromPtr(bytes.ptr) + 64, @intFromPtr(mapped.mapped_records.ptr));
    try testing.expectEqual(@intFromPtr(bytes.ptr) + 64 + 48, @intFromPtr(mapped.fst_hangul.ptr));
    const range = mapped.entryRange(0, 3);
    for (0..3) |index| {
        const ref = range.at(index);
        const entry = ref.value();
        try testing.expect(ref.isMapped());
        try testing.expectEqual(@as(u16, @intCast(40 + index)), entry.pos_id);
        try testing.expectEqual(@as(i16, if (index == 0) -7 else if (index == 1) 5 else 9), entry.word_cost);
        try testing.expectEqualStrings(checked.entries[index].feature, entry.feature);
        try testing.expect(checked.entries[index].feature.ptr == entry.feature.ptr);
        try testing.expectEqual(@as(u16, 1), ref.right());
    }
    var worker = ko.Worker.init(testing.allocator);
    defer worker.deinit();
    try worker.begin(&mapped, "가나");
    var prefixes = try worker.prefixes(0);
    const first = prefixes.next().?;
    const second = prefixes.next().?;
    try testing.expectEqual(@as(usize, 2), first.entries.len);
    try testing.expectEqualStrings("NNP,*,F,가,*,*,*,*", first.entries[1].feature);
    try testing.expectEqual(@as(u16, 42), second.entries[0].pos_id);
    try testing.expect(prefixes.next() == null);
    try testing.checkAllAllocationFailures(testing.allocator, mappedLookupCycle, .{&mapped});
    const reencoded = try prepared.encode(testing.allocator, &mapped, units);
    defer testing.allocator.free(reencoded);
    var roundtrip = try prepared.initBorrowed(testing.allocator, reencoded);
    defer roundtrip.deinit();
    try testing.expectEqual(@as(usize, 3), roundtrip.entries.len);
    try testing.expectEqualStrings(source.entries[2].feature, roundtrip.entries[2].feature);
}

test "mapped relative features cache validation relocation and unaligned fallback" {
    const raw = try fixture(testing.allocator);
    defer testing.allocator.free(raw);
    var source = try ko.Dictionary.init(testing.allocator, raw);
    defer source.deinit();
    const bytes = try prepared.encode(testing.allocator, &source, units);
    defer testing.allocator.free(bytes);
    var checked = try prepared.initBorrowed(testing.allocator, bytes);
    checked.deinit();
    const replacement = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(replacement);
    var moved = try prepared.initMappedTrustedBorrowed(testing.failing_allocator, replacement);
    defer moved.deinit();
    try testing.expectEqualStrings("NNG,*,F,가나,*,*,*,*", moved.entryRange(2, 1).at(0).value().feature);
    const unaligned = try testing.allocator.alloc(u8, bytes.len + 1);
    defer testing.allocator.free(unaligned);
    @memcpy(unaligned[1..], bytes);
    var fallback = try prepared.initMappedTrustedBorrowed(testing.allocator, unaligned[1..]);
    defer fallback.deinit();
    try testing.expectEqual(@as(usize, 3), fallback.entries.len);
    try testing.expectEqual(@as(usize, 0), fallback.mapped_records.len);
    try testing.expectEqualStrings("NNG,*,F,가,*,*,*,*", fallback.entries[0].feature);
    bytes[112] ^= 1;
    try testing.expectError(error.InvalidPreparedCache, prepared.initBorrowed(testing.allocator, bytes));
    bytes[112] ^= 1;
    const feature_offset = std.mem.readInt(u32, bytes[72..76], .little);
    put(u32, bytes, 72, feature_offset - 1);
    try testing.expectError(error.InvalidFeature, prepared.initBorrowed(testing.allocator, bytes));
    put(u32, bytes, 72, std.math.maxInt(u32));
    try testing.expectError(error.InvalidFeature, prepared.initBorrowed(testing.allocator, bytes));
    put(u32, bytes, 72, feature_offset);
    put(u32, bytes, 48, 1);
    try testing.expectError(error.InvalidPreparedHeader, prepared.initBorrowed(testing.allocator, bytes));
}

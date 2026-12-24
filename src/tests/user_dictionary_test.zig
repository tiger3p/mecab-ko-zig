// SPDX-License-Identifier: BSD-3-Clause
// Unit tests for native 1-pass FST UserDictionaryBuilder and PreparedUserDictionary.
const std = @import("std");
const t = std.testing;
const f = @import("candidate_test_support.zig");
const d = @import("../lexicon/dictionary.zig");
const ud = @import("../lexicon/user_dictionary.zig");

const system_entries = [_]d.Entry{
    .{ .lc = 1, .rc = 1, .pos_id = 151, .word_cost = 2953, .feature = "NNP,*,F,가나,*,*,*,*" },
    .{ .lc = 1, .rc = 2, .pos_id = 151, .word_cost = 2953, .feature = "NNP,*,T,한글,*,*,*,*" },
    .{ .lc = 1, .rc = 1, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,F,사과,*,*,*,*" },
    .{ .lc = 1, .rc = 2, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,T,검색,*,*,*,*" },
};

fn mockSystemDictionary() d.Dictionary {
    return .{
        .allocator = t.allocator,
        .image = &.{},
        .darts = &.{},
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = &system_entries,
        .kind = .system,
        .right_context_count = 3,
        .left_context_count = 2,
    };
}

test "native builder compiles deterministic FST, preserves homograph order, and round-trips MKZFST01 v2" {
    const sys = mockSystemDictionary();
    var builder = try ud.UserDictionaryBuilder.init(t.allocator, &sys, .{});
    defer builder.deinit();

    const csv =
        "판교테크노밸리\n" ++
        "판교\n" ++
        "동형어,NNP,450\n" ++
        "동형어,NNG,650\n" ++
        "동형어,NNP,450\n" ++ // exact duplicate -> deduplicated
        "한글검색엔진,NNP,800,한글/NNP+검색+엔진\n";

    var diag: ud.Diagnostic = .{};
    try builder.importCsv(csv, &diag);
    try builder.addEntry(.{ .surface = "ChatGPT", .pos = "NNP", .word_cost = 500 });

    var mem_dict = try builder.build(t.allocator, &diag);
    defer mem_dict.deinit();
    try t.expectEqual(d.Dictionary.Kind.user, mem_dict.kind);
    try t.expectEqual(@as(usize, 6), mem_dict.entryCount());
    // Adaptive cache: fewer than 64 Hangul surfaces -> 0 bytes allocated for root cache in memory
    try t.expectEqual(@as(usize, 0), mem_dict.fst_hangul.len);

    // Deterministic MKZFST01 v2 encoding check
    const bytes1 = try builder.encode(t.allocator, &diag);
    defer t.allocator.free(bytes1);

    var builder2 = try ud.UserDictionaryBuilder.init(t.allocator, &sys, .{});
    defer builder2.deinit();
    try builder2.importCsv(csv, &diag);
    try builder2.addEntry(.{ .surface = "ChatGPT", .pos = "NNP", .word_cost = 500 });
    const bytes2 = try builder2.encode(t.allocator, &diag);
    defer t.allocator.free(bytes2);
    try t.expectEqualSlices(u8, bytes1, bytes2);

    // Reload via PreparedUserDictionary.load and loadMappedTrustedBorrowed
    var owned_loaded = try ud.PreparedUserDictionary.load(t.allocator, bytes1);
    defer owned_loaded.deinit();
    try owned_loaded.validate(&sys);

    const aligned_copy = try t.allocator.alignedAlloc(u8, .@"8", bytes1.len);
    defer t.allocator.free(aligned_copy);
    @memcpy(aligned_copy, bytes1);
    var mapped_loaded = try ud.PreparedUserDictionary.loadMappedTrustedBorrowed(t.failing_allocator, aligned_copy);
    defer mapped_loaded.deinit();
    try mapped_loaded.validate(&sys);

    // Verify prefix lookup across all three views (in-memory, decoded v2, zero-copy mapped v2)
    const views = [_]*const d.Dictionary{ &mem_dict, owned_loaded.ptr(), mapped_loaded.ptr() };
    for (views) |view| {
        var worker = d.Worker.init(t.allocator);
        defer worker.deinit();

        try worker.begin(view, "판교테크노밸리에서");
        const m1 = try worker.lookup(0);
        try t.expectEqual(@as(usize, 2), m1.len);
        try t.expectEqualStrings("판교", "판교테크노밸리에서"[m1[0].span.start..m1[0].span.end]);
        try t.expectEqualStrings("판교테크노밸리", "판교테크노밸리에서"[m1[1].span.start..m1[1].span.end]);

        try worker.begin(view, "동형어");
        const m2 = try worker.lookup(0);
        try t.expectEqual(@as(usize, 2), m2.len);
        try t.expectEqual(@as(i16, 450), m2[0].entry.word_cost);
        try t.expectEqual(@as(i16, 650), m2[1].entry.word_cost);

        try worker.begin(view, "ChatGPT는");
        const m3 = try worker.lookup(0);
        try t.expectEqual(@as(usize, 1), m3.len);
        try t.expectEqual(@as(usize, 7), m3[0].span.end);
    }
}

test "builder enforces strict duplicate policy, 255 homograph limit, and legacy MeCab .dic loading" {
    const sys = mockSystemDictionary();
    var strict_builder = try ud.UserDictionaryBuilder.init(t.allocator, &sys, .{ .duplicate_policy = .reject_exact });
    defer strict_builder.deinit();

    var diag: ud.Diagnostic = .{};
    try strict_builder.importCsv("중복어,NNP,500\n다른어,NNP,500\n중복어,NNP,500\n", &diag);
    try t.expectError(error.DuplicateEntry, strict_builder.build(t.allocator, &diag));
    try t.expectEqual(@as(usize, 3), diag.line);
    try t.expectEqual(ud.ErrorReason.duplicate_entry, diag.reason);

    // 256 homographs on the same surface -> TooManyHomographs
    var homo_builder = try ud.UserDictionaryBuilder.init(t.allocator, &sys, .{});
    defer homo_builder.deinit();
    for (0..256) |i| {
        try homo_builder.addEntry(.{ .surface = "과다동형", .pos = "NNP", .word_cost = @intCast(i) });
    }
    try t.expectError(error.TooManyHomographs, homo_builder.build(t.allocator, &diag));
    try t.expectEqual(ud.ErrorReason.too_many_homographs, diag.reason);

    // Legacy MeCab user .dic loading compatibility
    const legacy_bytes = try f.dictionary(t.allocator, 1, &.{.{ .text = "A", .lc = 1, .rc = 1, .pos = 40, .cost = 123 }});
    defer t.allocator.free(legacy_bytes);
    var legacy_user = try ud.PreparedUserDictionary.load(t.allocator, legacy_bytes);
    defer legacy_user.deinit();
    try legacy_user.validate(&sys);

    // Reject system dictionary passed to PreparedUserDictionary.load
    const wrong_kind_bytes = try f.dictionary(t.allocator, 0, &.{.{ .text = "A" }});
    defer t.allocator.free(wrong_kind_bytes);
    try t.expectError(error.WrongDictionaryKind, ud.PreparedUserDictionary.load(t.allocator, wrong_kind_bytes));
}

test "addEntry resolves pos_id and contexts from raw_feature and skips Hangul cache for non-Hangul 3-byte scripts" {
    const rich_entries = [_]d.Entry{
        .{ .lc = 1, .rc = 1, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,F,가나,*,*,*,*" },
        .{ .lc = 1, .rc = 2, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,T,한글,*,*,*,*" },
        .{ .lc = 1, .rc = 2, .pos_id = 1, .word_cost = 1800, .feature = "NNP,*,T,복합어,Compound,*,*,복합/NNG/*+어/NNG/*" },
        .{ .lc = 2, .rc = 1, .pos_id = 173, .word_cost = 1500, .feature = "VV,*,F,하,*,*,*,*" },
        .{ .lc = 2, .rc = 1, .pos_id = 100, .word_cost = 800, .feature = "EC,*,F,아,*,*,*,*" },
        .{ .lc = 2, .rc = 1, .pos_id = 200, .word_cost = 1100, .feature = "VV+EC,*,F,해,Inflect,VV,EC,하/VV/*+아/EC/*" },
    };
    const sys = d.Dictionary{
        .allocator = t.allocator,
        .image = &.{},
        .darts = &.{},
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = &rich_entries,
        .kind = .system,
        .right_context_count = 4,
        .left_context_count = 4,
    };

    var builder = try ud.UserDictionaryBuilder.init(t.allocator, &sys, .{});
    defer builder.deinit();

    // 1. Compound raw_feature without decomposition field -> must assign Compound pos_id (1) and T-coda rc (2)
    try builder.addEntry(.{
        .surface = "한글검색엔진",
        .word_cost = 700,
        .raw_feature = "NNP,*,T,한글검색엔진,Compound,*,*,한글/NNP/*+검색/NNG/*+엔진/NNG/*",
    });
    // 2. Inflect raw_feature -> must infer VV+EC context (lc=2, rc=1) and Inflect pos_id (200), not default NNP
    try builder.addEntry(.{
        .surface = "해",
        .word_cost = 600,
        .raw_feature = "VV+EC,*,F,해,Inflect,VV,EC,하/VV/*+아/EC/*",
    });
    // 3. Custom unmapped POS tag with explicit contexts -> must assign fallback pos_id (65535), not NNP (151)
    try builder.addEntry(.{
        .surface = "커스텀어",
        .lc = 1,
        .rc = 2,
        .word_cost = 500,
        .raw_feature = "CUSTOM,사용자,T,커스텀어,*,*,*,*",
    });
    // 4. 70 non-Hangul 3-byte UTF-8 surfaces (Yi syllables U+A000.., lead byte 0xEA) -> must NOT trigger Hangul root cache
    for (0..70) |idx| {
        var buf: [32]u8 = undefined;
        const yi_surface = try std.fmt.bufPrint(&buf, "ꀀ{d}", .{idx});
        try builder.addEntry(.{ .surface = yi_surface, .pos = "NNP", .word_cost = 900 });
    }

    var built = try builder.build(t.allocator, null);
    defer built.deinit();
    try t.expectEqual(@as(usize, 0), built.fst_hangul.len);

    var worker = d.Worker.init(t.allocator);
    defer worker.deinit();

    try worker.begin(&built, "한글검색엔진");
    const m_comp = try worker.lookup(0);
    try t.expectEqual(@as(usize, 1), m_comp.len);
    try t.expectEqual(@as(u16, 1), m_comp[0].entry.pos_id);
    try t.expectEqual(@as(u16, 2), m_comp[0].entry.rc);

    try worker.begin(&built, "해");
    const m_inf = try worker.lookup(0);
    try t.expectEqual(@as(usize, 1), m_inf.len);
    try t.expectEqual(@as(u16, 2), m_inf[0].entry.lc);
    try t.expectEqual(@as(u16, 1), m_inf[0].entry.rc);
    try t.expectEqual(@as(u16, 200), m_inf[0].entry.pos_id);

    try worker.begin(&built, "커스텀어");
    const m_cust = try worker.lookup(0);
    try t.expectEqual(@as(usize, 1), m_cust.len);
    try t.expectEqual(std.math.maxInt(u16), m_cust[0].entry.pos_id);

    // Reject empty POS even when explicit contexts/cost are provided, and honor BuilderOptions.default_pos
    try t.expectError(
        error.UnknownPosTag,
        builder.addEntry(.{ .surface = "빈품사", .pos = "", .lc = 1, .rc = 1, .word_cost = 500 }),
    );
    try t.expectError(
        error.InvalidDecomposition,
        builder.addEntry(.{ .surface = "모순복합", .raw_feature = "NNP,*,F,모순복합,Compound,*,*,*" }),
    );
    try t.expectError(
        error.InvalidFeature,
        builder.addEntry(.{ .surface = "오타타입", .raw_feature = "NNP,*,F,오타타입,Compund,*,*,모순/NNG/*+복합/NNG/*" }),
    );

    const nng_sys = mockSystemDictionary();
    var default_nng_builder = try ud.UserDictionaryBuilder.init(t.allocator, &nng_sys, .{ .default_pos = "NNG" });
    defer default_nng_builder.deinit();
    try default_nng_builder.addEntry(.{ .surface = "기본일반명사" });
    var nng_built = try default_nng_builder.build(t.allocator, null);
    defer nng_built.deinit();
    try worker.begin(&nng_built, "기본일반명사");
    const m_nng = try worker.lookup(0);
    try t.expectEqualStrings("NNG,*,F,기본일반명사,*,*,*,*", m_nng[0].entry.feature);

    // Exhaustive OOM sweep across full builder lifecycle (init + importCsv + addEntry + encode + PreparedUserDictionary.load)
    var oom_step: usize = 0;
    while (true) : (oom_step += 1) {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = oom_step });
        const fa = failing.allocator();
        var oom_diag: ud.Diagnostic = .{};
        const run_res = blk: {
            var b = ud.UserDictionaryBuilder.init(fa, &nng_sys, .{}) catch |e| break :blk e;
            defer b.deinit();
            b.importCsv("판교테크노밸리\n사과,NNG,500\n", &oom_diag) catch |e| break :blk e;
            b.addEntry(.{ .surface = "추가어", .word_cost = 400 }) catch |e| break :blk e;
            const img = b.encode(fa, &oom_diag) catch |e| break :blk e;
            defer fa.free(img);
            var loaded = ud.PreparedUserDictionary.load(fa, img) catch |e| break :blk e;
            loaded.deinit();
            break :blk @as(anyerror!void, {});
        };
        if (run_res) |_| {
            break;
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(ud.ErrorReason.none, oom_diag.reason);
        }
    }
}

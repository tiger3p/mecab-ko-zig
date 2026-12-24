// SPDX-License-Identifier: BSD-3-Clause
// Unit tests for SystemProfile extraction, CSV/TSV user dictionary parsing, and diagnostics.
const std = @import("std");
const t = std.testing;
const Dictionary = @import("../lexicon/dictionary.zig").Dictionary;
const Entry = @import("../lexicon/entry.zig").Entry;
const profile_mod = @import("../lexicon/system_profile.zig");
const user_csv = @import("../lexicon/user_csv.zig");

const system_entries = [_]Entry{
    .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2953, .feature = "NNP,*,F,가나,*,*,*,*" },
    .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2953, .feature = "NNP,*,F,가나다,*,*,*,*" },
    .{ .lc = 10, .rc = 21, .pos_id = 151, .word_cost = 2953, .feature = "NNP,*,T,한글,*,*,*,*" },
    .{ .lc = 12, .rc = 23, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,T,사람,*,*,*,*" },
    .{ .lc = 12, .rc = 22, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,F,나무,*,*,*,*" },
    .{ .lc = 15, .rc = 25, .pos_id = 130, .word_cost = 1500, .feature = "MAG,*,*,매우,*,*,*,*" },
};

fn mockSystemDictionary() Dictionary {
    return .{
        .allocator = t.allocator,
        .image = &.{},
        .darts = &.{},
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = &system_entries,
        .kind = .system,
        .right_context_count = 50,
        .left_context_count = 50,
    };
}

test "system profile separates T and F right context IDs and infers coda for Hangul, digits, and Latin" {
    const sys = mockSystemDictionary();
    var profile = try profile_mod.SystemProfile.init(t.allocator, &sys);
    defer profile.deinit();

    const nnp_f = profile.resolve("NNP", "*", .false_coda).?;
    const nnp_t = profile.resolve("NNP", "*", .true_coda).?;
    try t.expectEqual(@as(u16, 10), nnp_f.lc);
    try t.expectEqual(@as(u16, 20), nnp_f.rc);
    try t.expectEqual(@as(u16, 21), nnp_t.rc);
    try t.expectEqual(@as(u16, 151), nnp_t.pos_id);

    const mag = profile.resolve("MAG", "*", .false_coda).?;
    try t.expectEqual(@as(u16, 15), mag.lc);
    try t.expectEqual(@as(u16, 25), mag.rc);

    try t.expectEqual(profile_mod.Jongseong.false_coda, profile_mod.inferJongseong("판교테크노밸리"));
    try t.expectEqual(profile_mod.Jongseong.true_coda, profile_mod.inferJongseong("한글분석엔진"));
    try t.expectEqual(profile_mod.Jongseong.true_coda, profile_mod.inferJongseong("아이폰16"));
    try t.expectEqual(profile_mod.Jongseong.false_coda, profile_mod.inferJongseong("갤럭시S24"));
    try t.expectEqual(profile_mod.Jongseong.true_coda, profile_mod.inferJongseong("SQL"));
    try t.expectEqual(profile_mod.Jongseong.false_coda, profile_mod.inferJongseong("ChatGPT"));
}

test "CSV and TSV parser supports UTF-8 BOM, CRLF, quoting, simple 1..4 columns, and MeCab 12 columns" {
    const sys = mockSystemDictionary();
    var profile = try profile_mod.SystemProfile.init(t.allocator, &sys);
    defer profile.deinit();

    const csv_input =
        "\xEF\xBB\xBF# comment line\r\n" ++
        "판교테크노밸리\r\n" ++
        "티맵모빌리티,NNP\n" ++
        "한글검색엔진,NNP,1200,한글/NNP+검색+엔진\r\n" ++
        "\"복합,표면\",NNG,700\n" ++
        "대우,,,,NNP,*,F,대우,*,*,*,*\n" ++
        "지그커스텀,10,21,-500,CUSTOM,사용자,T,지그커스텀,*,*,*,*\n";

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var diag: user_csv.Diagnostic = .{};
    const rows = try user_csv.parseDocument(&arena, &profile, csv_input, .{ .diagnostic = &diag });
    try t.expectEqual(@as(usize, 6), rows.len);

    try t.expectEqualStrings("판교테크노밸리", rows[0].surface);
    try t.expectEqual(@as(u16, 20), rows[0].rc);
    try t.expectEqualStrings("NNP,*,F,판교테크노밸리,*,*,*,*", rows[0].feature);

    try t.expectEqual(@as(u16, 21), rows[2].rc);
    try t.expectEqual(@as(i16, 1200), rows[2].word_cost);
    try t.expectEqualStrings("NNP,*,T,한글검색엔진,Compound,*,*,한글/NNP/*+검색/NNG/*+엔진/NNG/*", rows[2].feature);

    try t.expectEqualStrings("복합,표면", rows[3].surface);
    try t.expectEqualStrings("NNG,*,T,\"복합,표면\",*,*,*,*", rows[3].feature);

    try t.expectEqualStrings("대우", rows[4].surface);
    try t.expectEqual(@as(u16, 10), rows[4].lc);
    try t.expectEqual(@as(u16, 20), rows[4].rc);

    try t.expectEqual(@as(i16, -500), rows[5].word_cost);
    try t.expectEqualStrings("CUSTOM,사용자,T,지그커스텀,*,*,*,*", rows[5].feature);

    const tsv_input = "판교테크노밸리\tNNP\t800\t판교+테크노+밸리\n";
    const tsv_rows = try user_csv.parseDocument(&arena, &profile, tsv_input, .{ .delimiter = .tab, .diagnostic = &diag });
    try t.expectEqual(@as(usize, 1), tsv_rows.len);
    try t.expectEqual(@as(i16, 800), tsv_rows[0].word_cost);
}

test "parser reports exact 1-based line numbers and specific reasons on malformed inputs" {
    const sys = mockSystemDictionary();
    var profile = try profile_mod.SystemProfile.init(t.allocator, &sys);
    defer profile.deinit();

    const cases = [_]struct {
        input: []const u8,
        expected_err: anyerror,
        expected_line: usize,
        expected_reason: user_csv.ErrorReason,
    }{
        .{ .input = "판교\n오타품사,NNNP\n", .expected_err = error.UnknownPosTag, .expected_line = 2, .expected_reason = .unknown_pos_tag },
        .{ .input = "첫줄\n둘째줄\n비용초과,NNP,99999\n", .expected_err = error.InvalidWordCost, .expected_line = 3, .expected_reason = .invalid_word_cost },
        .{ .input = "정상\n컨텍스트초과,99,20,100,NNP,*,F,정상,*,*,*,*\n", .expected_err = error.InvalidContextId, .expected_line = 2, .expected_reason = .invalid_context_id },
        .{ .input = "정상\n컬럼오류,1,2,3,4\n", .expected_err = error.InvalidColumnCount, .expected_line = 2, .expected_reason = .invalid_column_count },
        .{ .input = "정상\n,NNP\n", .expected_err = error.EmptySurface, .expected_line = 2, .expected_reason = .empty_surface },
        .{ .input = "정상\n\"닫히지않은따옴표,NNP\n", .expected_err = error.InvalidCsvQuote, .expected_line = 2, .expected_reason = .unclosed_quote },
        .{ .input = "정상\n단독조각분해,NNP,500,조각하나뿐\n", .expected_err = error.InvalidDecomposition, .expected_line = 2, .expected_reason = .invalid_decomposition },
        .{ .input = "첫줄\n둘째줄\n깨진바이트\xff,NNP\n", .expected_err = error.InvalidUtf8, .expected_line = 3, .expected_reason = .invalid_utf8 },
        .{ .input = "정상\n고립캐리지\r리턴,NNP\n", .expected_err = error.InvalidSurface, .expected_line = 2, .expected_reason = .invalid_surface },
        .{ .input = "정상\n\"탭\t포함표면\",NNP\n", .expected_err = error.InvalidSurface, .expected_line = 2, .expected_reason = .invalid_surface },
        .{ .input = "정상\n개행피처,10,20,100,NNP,*,F,\"읽기\n오염\",*,*,*,*\n", .expected_err = error.InvalidFeature, .expected_line = 2, .expected_reason = .invalid_feature },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var diag: user_csv.Diagnostic = .{};
        try t.expectError(case.expected_err, user_csv.parseDocument(&arena, &profile, case.input, .{ .diagnostic = &diag }));
        try t.expectEqual(case.expected_line, diag.line);
        try t.expectEqual(case.expected_reason, diag.reason);
        try t.expect(diag.reason.message().len > 0);
    }

    // TSV empty leading cells must fail with EmptySurface rather than being swallowed as whitespace/comments
    const tsv_bad_cases = [_][]const u8{
        "정상\tNNP\n\t\t\n",
        "정상\tNNP\n\t#주석아닌2열\n",
    };
    for (tsv_bad_cases) |tsv_in| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var diag: user_csv.Diagnostic = .{};
        try t.expectError(error.EmptySurface, user_csv.parseDocument(&arena, &profile, tsv_in, .{ .delimiter = .tab, .diagnostic = &diag }));
        try t.expectEqual(@as(usize, 2), diag.line);
        try t.expectEqual(user_csv.ErrorReason.empty_surface, diag.reason);
    }
}

test "system profile computes exact mode under alternating entries, parses quoted features, and resolves Inflect/composite POS" {
    const tricky_entries = [_]Entry{
        // Rare outlier first (count 1), then alternating B (count 3) and C (count 2)
        .{ .lc = 1, .rc = 1, .pos_id = 151, .word_cost = 9999, .feature = "NNP,*,F,예외,*,*,*,*" },
        .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,F,\"달,센트\",*,*,*,*" },
        .{ .lc = 2, .rc = 2, .pos_id = 151, .word_cost = 3000, .feature = "NNP,*,F,변종1,*,*,*,*" },
        .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,F,표준2,*,*,*,*" },
        .{ .lc = 2, .rc = 2, .pos_id = 151, .word_cost = 3000, .feature = "NNP,*,F,변종2,*,*,*,*" },
        .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,F,표준3,*,*,*,*" },
        // Base VV and EC + Inflect-only VV+EC
        .{ .lc = 30, .rc = 40, .pos_id = 173, .word_cost = 1500, .feature = "VV,*,F,하,*,*,*,*" },
        .{ .lc = 31, .rc = 41, .pos_id = 100, .word_cost = 800, .feature = "EC,*,F,아,*,*,*,*" },
        .{ .lc = 31, .rc = 42, .pos_id = 100, .word_cost = 800, .feature = "EC,*,T,은,*,*,*,*" },
        .{ .lc = 30, .rc = 41, .pos_id = 2, .word_cost = 1200, .feature = "VV+EC,*,F,해,Inflect,VV,EC,하/VV/*+아/EC/*" },
        .{ .lc = 10, .rc = 20, .pos_id = 1, .word_cost = 1400, .feature = "NNP,*,F,복합예시,Compound,*,*,복합/NNG/*+예시/NNG/*" },
    };
    const sys = Dictionary{
        .allocator = t.allocator,
        .image = &.{},
        .darts = &.{},
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = &tricky_entries,
        .kind = .system,
        .right_context_count = 50,
        .left_context_count = 50,
    };
    var profile = try profile_mod.SystemProfile.init(t.allocator, &sys);
    defer profile.deinit();

    // True mode (10, 20) must beat rare first outlier (1, 1) despite alternating B/C order
    const nnp = profile.resolve("NNP", "*", .false_coda).?;
    try t.expectEqual(@as(u16, 10), nnp.lc);
    try t.expectEqual(@as(u16, 20), nnp.rc);
    try t.expectEqual(@as(u16, 151), nnp.pos_id);

    // 12-column blank-context Inflect row and unseen composite POS (VV+EC with T coda)
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const rows = try user_csv.parseDocument(
        &arena,
        &profile,
        "해,,,,VV+EC,*,F,해,Inflect,VV,EC,하/VV/*+아/EC/*\n" ++
            "핸,,,,VV+EC,*,T,핸,Inflect,VV,EC,하/VV/*+은/EC/*\n",
        .{},
    );
    try t.expectEqual(@as(usize, 2), rows.len);
    try t.expectEqual(@as(u16, 30), rows[0].lc);
    try t.expectEqual(@as(u16, 41), rows[0].rc);
    try t.expectEqual(@as(u16, 2), rows[0].pos_id);
    try t.expectEqual(@as(u16, 30), rows[1].lc);
    try t.expectEqual(@as(u16, 42), rows[1].rc);
    try t.expectEqual(@as(u16, 2), rows[1].pos_id);
}

test "inferJongseong, slash-containing morphemes, 12-col kind/expression invariants, BOM diagnostics, and OOM purity" {
    // 1. inferJongseong must never panic/UB on arbitrary invalid UTF-8 sequences
    const malformed_inputs = [_][]const u8{
        "",
        "\x80",
        "\x80\x80",
        "a\x80",
        "\xea\xb0", // truncated 2-byte prefix of 3-byte Hangul
        "\x80\x80\x80\x80\x80", // 5 continuation bytes
        "\xf4\x90\x80\x80", // > U+10FFFF
        "\xff\xfe\xfd",
    };
    for (malformed_inputs) |bad| {
        try t.expectEqual(profile_mod.Jongseong.false_coda, profile_mod.inferJongseong(bad));
    }

    // 2. SystemProfile modal_cost (true mode vs outlier), semantic + .any coda match, and escaped-quote semantic
    const prof_entries = [_]Entry{
        .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = -9000, .feature = "NNP,*,F,이상치,*,*,*,*" },
        .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2400, .feature = "NNP,*,F,정상1,*,*,*,*" },
        .{ .lc = 10, .rc = 20, .pos_id = 151, .word_cost = 2400, .feature = "NNP,*,F,정상2,*,*,*,*" },
        .{ .lc = 11, .rc = 21, .pos_id = 151, .word_cost = 2100, .feature = "NNP,인명,*,홍길동,*,*,*,*" },
        .{ .lc = 12, .rc = 22, .pos_id = 151, .word_cost = 1900, .feature = "NNP,\"특수\"\"의미\",F,따옴표,*,*,*,*" },
        .{ .lc = 14, .rc = 24, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,F,개발,*,*,*,*" },
        .{ .lc = 15, .rc = 25, .pos_id = 163, .word_cost = 1700, .feature = "SN,*,F,일,*,*,*,*" },
        .{ .lc = 16, .rc = 26, .pos_id = 170, .word_cost = 1600, .feature = "VA,*,T,가는,*,*,*,*" },
    };
    const sys = Dictionary{
        .allocator = t.allocator,
        .image = &.{},
        .darts = &.{},
        .owns_image = false,
        .owns_trie = false,
        .owns_cache = false,
        .entries = &prof_entries,
        .kind = .system,
        .right_context_count = 40,
        .left_context_count = 40,
    };

    // Exhaustive OOM injection across SystemProfile.init (proves zero ArenaAllocator chunk leaks)
    var step: usize = 0;
    while (true) : (step += 1) {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = step });
        if (profile_mod.SystemProfile.init(failing.allocator(), &sys)) |ok_prof| {
            var clean = ok_prof;
            clean.deinit();
            break;
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
        }
    }

    var profile = try profile_mod.SystemProfile.init(t.allocator, &sys);
    defer profile.deinit();
    try t.expectEqual(@as(i16, 2400), profile.resolve("NNP", "*", .false_coda).?.modal_cost);
    // Specific coda T must still match semantic="인명" registered with .any (*) before falling back to semantic="*"
    try t.expectEqual(@as(u16, 11), profile.resolve("NNP", "인명", .true_coda).?.lc);
    try t.expectEqual(@as(u16, 12), profile.resolve("NNP", "특수\"의미", .false_coda).?.lc);

    // 3. Slash-containing morphemes in simple 4-column decomposition & direct normalizeSimpleDecomposition invariants
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings(
        "A/B/NNP/*+개발/NNG/*",
        try user_csv.normalizeSimpleDecomposition(arena.allocator(), "A/B/NNP+개발/NNG"),
    );
    try t.expectEqualStrings(
        "1/2/SN/*+분기/NNG/*",
        try user_csv.normalizeSimpleDecomposition(arena.allocator(), "1/2/SN+분기"),
    );
    try t.expectError(error.InvalidDecomposition, user_csv.normalizeSimpleDecomposition(arena.allocator(), "1/2+분기"));
    try t.expectError(error.InvalidDecomposition, user_csv.normalizeSimpleDecomposition(arena.allocator(), "가//*+나/NNG/*"));
    try t.expectError(error.InvalidDecomposition, user_csv.normalizeSimpleDecomposition(arena.allocator(), "가/NNG/+나/NNG/*"));
    try t.expectError(error.InvalidDecomposition, user_csv.normalizeSimpleDecomposition(arena.allocator(), "/NNP/*+나/NNG/*"));

    // 4. 12-column kind/expression invariants (allow valid 1-part Inflect, reject contradictions and typos)
    const valid_1part = try user_csv.parseDocument(&arena, &profile, "가는,,,,VA,*,T,가는,Inflect,VA,ETM,가늘/VA/*\n", .{});
    try t.expectEqual(@as(usize, 1), valid_1part.len);

    var diag: user_csv.Diagnostic = .{};
    try t.expectError(error.InvalidDecomposition, user_csv.parseDocument(&arena, &profile, "판교,,,,NNP,*,F,판교,Compound,*,*,*\n", .{ .diagnostic = &diag }));
    try t.expectEqual(user_csv.ErrorReason.invalid_decomposition, diag.reason);

    try t.expectError(error.InvalidFeature, user_csv.parseDocument(&arena, &profile, "판교,,,,NNP,*,F,판교,Compund,*,*,판교/NNP/*+역/NNG/*\n", .{ .diagnostic = &diag }));
    try t.expectEqual(user_csv.ErrorReason.invalid_feature, diag.reason);

    try t.expectError(error.InvalidDecomposition, user_csv.parseDocument(&arena, &profile, "판교,,,,NNP,*,F,판교,*,*,*,판교/NNP/*+역/NNG/*\n", .{ .diagnostic = &diag }));
    try t.expectEqual(user_csv.ErrorReason.invalid_decomposition, diag.reason);

    // 5. BOM followed immediately by invalid UTF-8 must report column 1, not column 2
    try t.expectError(error.InvalidUtf8, user_csv.parseDocument(&arena, &profile, "\xEF\xBB\xBF\xFF", .{ .diagnostic = &diag }));
    try t.expectEqual(@as(usize, 1), diag.line);
    try t.expectEqual(@as(usize, 1), diag.column);

    // 6. Exhaustive OOM injection on parseDocument must never masquerade as CSV syntax error or pollute diag
    const rich_csv = "\"인용,표면\",NNP,700\nA/B개발,NNP,800,A/B/NNP+개발/NNG\n가는,,,,VA,*,T,가는,Inflect,VA,ETM,가늘/VA/*\n";
    var csv_step: usize = 0;
    while (true) : (csv_step += 1) {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = csv_step });
        var oom_arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer oom_arena.deinit();
        var oom_diag: user_csv.Diagnostic = .{};
        if (user_csv.parseDocument(&oom_arena, &profile, rich_csv, .{ .diagnostic = &oom_diag })) |parsed_rows| {
            try t.expectEqual(@as(usize, 3), parsed_rows.len);
            break;
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(user_csv.ErrorReason.none, oom_diag.reason);
        }
    }
}

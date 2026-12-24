// SPDX-License-Identifier: BSD-3-Clause
// End-to-end user dictionary tests across CandidateModel, Analyzer, StructuredWorker, and FilterWorker.
const std = @import("std");
const t = std.testing;
const ko = @import("../root.zig");
const Entry = @import("../lexicon/dictionary.zig").Entry;
const f = @import("candidate_test_support.zig");

const KoreanTestAssets = struct {
    system: ko.Dictionary,
    unknown: ko.Dictionary,
    characters: ko.Characters,
    costs: ko.Costs,

    // Context IDs:
    // 0: BOS/EOS
    // 1: Noun without coda (F) -> prefers '는' (lc=3), penalized before '은' (lc=4)
    // 2: Noun with coda (T)    -> prefers '은' (lc=4), penalized before '는' (lc=3)
    // 3: Particle '는' (after F)
    // 4: Particle '은' (after T)
    fn init() !KoreanTestAssets {
        var sys_builder_prof_entries = [_]Entry{
            .{ .lc = 1, .rc = 1, .pos_id = 151, .word_cost = 2000, .feature = "NNP,*,F,서울,*,*,*,*" },
            .{ .lc = 2, .rc = 2, .pos_id = 151, .word_cost = 2000, .feature = "NNP,*,T,부산,*,*,*,*" },
            .{ .lc = 1, .rc = 1, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,F,사과,*,*,*,*" },
            .{ .lc = 2, .rc = 2, .pos_id = 150, .word_cost = 1800, .feature = "NNG,*,T,검색,*,*,*,*" },
            .{ .lc = 3, .rc = 3, .pos_id = 120, .word_cost = 500, .feature = "JX,*,T,는,*,*,*,*" },
            .{ .lc = 4, .rc = 4, .pos_id = 120, .word_cost = 500, .feature = "JX,*,T,은,*,*,*,*" },
        };
        const seed_sys = ko.Dictionary{
            .allocator = t.allocator,
            .image = &.{},
            .darts = &.{},
            .owns_image = false,
            .owns_trie = false,
            .owns_cache = false,
            .entries = &sys_builder_prof_entries,
            .kind = .system,
            .right_context_count = 5,
            .left_context_count = 5,
        };

        var sys_builder = try ko.UserDictionaryBuilder.init(t.allocator, &seed_sys, .{});
        defer sys_builder.deinit();
        var diag: ko.user_dictionary.Diagnostic = .{};
        try sys_builder.importCsv(
            "서울,1,1,2000,NNP,*,F,서울,*,*,*,*\n" ++
                "부산,2,2,2000,NNP,*,T,부산,*,*,*,*\n" ++
                "사과,1,1,1800,NNG,*,F,사과,*,*,*,*\n" ++
                "검색,2,2,1800,NNG,*,T,검색,*,*,*,*\n" ++
                "는,3,3,500,JX,*,T,는,*,*,*,*\n" ++
                "은,4,4,500,JX,*,T,은,*,*,*,*\n",
            &diag,
        );
        var system = try sys_builder.build(t.allocator, &diag);
        system.kind = .system;
        errdefer system.deinit();

        const unk_image = try f.dictionary(t.allocator, 2, &.{
            .{ .text = "DEFAULT", .lc = 1, .rc = 1, .pos = 90, .cost = 9000 },
            .{ .text = "SPACE", .lc = 1, .rc = 1, .pos = 91, .cost = 900 },
            .{ .text = "ALPHA", .lc = 1, .rc = 1, .pos = 92, .cost = 5000 },
            .{ .text = "BETA", .lc = 1, .rc = 1, .pos = 93, .cost = 5000 },
        });
        defer t.allocator.free(unk_image);
        var unknown = try ko.Dictionary.init(t.allocator, unk_image);
        unknown.left_context_count = 5;
        unknown.right_context_count = 5;
        errdefer unknown.deinit();

        const char_img = try f.chars(t.allocator);
        defer t.allocator.free(char_img);
        var characters = try ko.Characters.init(t.allocator, char_img);
        errdefer characters.deinit();

        var mat_bytes: [4 + 25 * 2]u8 = @splat(0);
        f.put(u16, &mat_bytes, 0, 5);
        f.put(u16, &mat_bytes, 2, 5);
        // values[previous_rc + right_count * next_lc]
        const setMat = struct {
            fn set(buf: []u8, rc: usize, lc: usize, val: i16) void {
                f.put(i16, buf, 4 + (rc + 5 * lc) * 2, val);
            }
        }.set;
        setMat(&mat_bytes, 1, 3, -400); // F -> 는 (good)
        setMat(&mat_bytes, 1, 4, 4000); // F -> 은 (bad)
        setMat(&mat_bytes, 2, 4, -400); // T -> 은 (good)
        setMat(&mat_bytes, 2, 3, 4000); // T -> 는 (bad)

        const costs = try ko.Costs.init(t.allocator, &mat_bytes, "");
        return .{ .system = system, .unknown = unknown, .characters = characters, .costs = costs };
    }

    fn deinit(self: *KoreanTestAssets) void {
        self.costs.deinit();
        self.characters.deinit();
        self.unknown.deinit();
        self.system.deinit();
    }
};

test "simple user dictionary attaches particles by coda, overrides system cost, and preserves compound decompound offsets" {
    var assets = try KoreanTestAssets.init();
    defer assets.deinit();

    var builder = try ko.UserDictionaryBuilder.init(t.allocator, &assets.system, .{});
    defer builder.deinit();

    var diag: ko.user_dictionary.Diagnostic = .{};
    try builder.importCsv(
        "판교테크노밸리\n" ++
            "한글검색엔진,NNP,700,한글/NNP+검색+엔진\n" ++
            "사과,NNP,200\n",
        &diag,
    );

    var stream = std.Io.Writer.Allocating.init(t.allocator);
    defer stream.deinit();
    try builder.save(t.allocator, &stream.writer, &diag);

    var user_dic = try ko.PreparedUserDictionary.load(t.allocator, stream.written());
    defer user_dic.deinit();
    try user_dic.validate(&assets.system);

    var model = try ko.CandidateModel.initWithAssets(t.allocator, .{
        .system = &assets.system,
        .users = &.{user_dic.ptr()},
        .unknown = &assets.unknown,
        .characters = &assets.characters,
        .costs = &assets.costs,
    }, .{});
    defer model.deinit();

    var analyzer = ko.Analyzer.init(t.allocator);
    defer analyzer.deinit();

    // 1. Coda-less proper noun + particle '는'
    const r1 = try analyzer.analyze(&model, "판교테크노밸리는");
    try t.expectEqual(@as(usize, 2), r1.tokens.len);
    try t.expectEqualStrings("판교테크노밸리", r1.input[r1.tokens[0].span.start..r1.tokens[0].span.end]);
    try t.expectEqual(@as(u16, 1), r1.tokens[0].entry.rc);
    try t.expectEqualStrings("는", r1.input[r1.tokens[1].span.start..r1.tokens[1].span.end]);

    // 2. Coda-bearing compound proper noun + particle '은' + StructuredWorker mixed decompound spans
    const sentence = "서울 한글검색엔진은 사과";
    const r2 = try analyzer.analyze(&model, sentence);
    try t.expectEqual(@as(usize, 4), r2.tokens.len);
    try t.expectEqual(@as(u16, 2), r2.tokens[1].entry.rc);
    // System conflict on '사과' (system NNG cost=1800 vs user NNP cost=200 -> user NNP wins)
    try t.expectEqual(@as(i16, 200), r2.tokens[3].entry.word_cost);
    try t.expectEqualStrings("NNP,*,F,사과,*,*,*,*", r2.tokens[3].entry.feature);

    var structured_worker = ko.StructuredWorker.init(t.allocator);
    defer structured_worker.deinit();
    const s_res = try structured_worker.build(r2, .mixed);
    // Terms: 서울(pos 0), 한글검색엔진(pos 1, len 3), 한글(pos 1), 검색(pos 2), 엔진(pos 3), 은(pos 4), 사과(pos 5)
    try t.expectEqual(@as(usize, 7), s_res.terms.len);
    try t.expectEqualStrings("한글검색엔진", s_res.terms[1].text);
    try t.expectEqual(@as(usize, 3), s_res.terms[1].position_length);

    try t.expectEqualStrings("한글", s_res.terms[2].text);
    try t.expectEqualStrings(sentence[s_res.terms[2].span.?.start..s_res.terms[2].span.?.end], "한글");
    try t.expectEqualStrings("검색", s_res.terms[3].text);
    try t.expectEqualStrings(sentence[s_res.terms[3].span.?.start..s_res.terms[3].span.?.end], "검색");
    try t.expectEqualStrings("엔진", s_res.terms[4].text);
    try t.expectEqualStrings(sentence[s_res.terms[4].span.?.start..s_res.terms[4].span.?.end], "엔진");

    // 3. FilterWorker compatibility
    var filter_worker = ko.FilterWorker.init(t.allocator);
    defer filter_worker.deinit();
    const filtered = try filter_worker.apply(s_res, .{ .pos_stop = &.{"JX"} });
    try t.expectEqual(@as(usize, 6), filtered.analysis.terms.len);
}

// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const ko = @import("../root.zig");
const source_compiler = ko.source_compiler;

const sample_char_def =
    \\# Minimal character category table
    \\DEFAULT 0 1 0 # mandatory
    \\SPACE   0 1 0
    \\ALPHA   1 1 0
    \\HANGUL  0 1 2
    \\
    \\0x0020 SPACE
    \\0x0009..0x000D SPACE
    \\0x0041..0x005A ALPHA
    \\0x0061..0x007A ALPHA
    \\0xAC00..0xD7A3 HANGUL
;

const sample_unk_def =
    \\DEFAULT,0,0,500,SY,*,*,*,*,*,*,*
    \\SPACE,0,0,100,SP,*,*,*,*,*,*,*
    \\ALPHA,1,1,200,SL,*,*,*,*,*,*,*
    \\HANGUL,2,2,800,UNKNOWN,*,*,*,*,*,*,*
;

const sample_matrix_def =
    \\3 3
    \\0 0 10
    \\0 1 -20
    \\0 2 30
    \\1 2 40
    \\2 1 -50
;

const sample_pos_id_def =
    \\UNKNOWN,*,*,*,*,*,*,* 999
    \\*,*,*,*,Compound,*,*,* 1
    \\*,*,*,*,Inflect,(EC|EF|EP),*,* 200
    \\NNG,*,*,*,*,*,*,* 150
    \\NNP,*,*,*,*,*,*,* 151
    \\JKB,*,*,*,*,*,*,* 120
    \\SC,*,*,*,*,*,*,* 167
    \\SL,*,*,*,*,*,*,* 162
    \\SP,*,*,*,*,*,*,* 164
    \\SY,*,*,*,*,*,*,* 168
;

const sample_csv_b =
    \\가방,2,2,300,NNG,*,T,가방,*,*,*,*
    \\",",0,0,150,SC,*,*,*,*,*,*,*
    \\사과나무,2,2,250,NNG,*,F,사과나무,Compound,*,*,사과/NNG/*+나무/NNG/*
;

const sample_csv_a =
    \\에,1,1,100,JKB,*,F,에,*,*,*,*
    \\가방,2,1,450,NNP,*,T,가방,*,*,*,*
;

test "source compiler builds full analyzable dictionary set deterministically" {
    const t = std.testing;

    var assets_fwd = try source_compiler.compileAll(t.allocator, .{
        .char_def = sample_char_def,
        .unk_def = sample_unk_def,
        .matrix_def = sample_matrix_def,
        .pos_id_def = sample_pos_id_def,
        .dicrc = "left-space-penalty-factor = 120,6000\n",
        .csv_files = &.{
            .{ .name = "a.csv", .bytes = sample_csv_a },
            .{ .name = "b.csv", .bytes = sample_csv_b },
        },
    });
    defer assets_fwd.deinit(t.allocator);

    var assets_rev = try source_compiler.compileAll(t.allocator, .{
        .char_def = sample_char_def,
        .unk_def = sample_unk_def,
        .matrix_def = sample_matrix_def,
        .pos_id_def = sample_pos_id_def,
        .dicrc = "left-space-penalty-factor = 120,6000\n",
        .csv_files = &.{
            .{ .name = "b.csv", .bytes = sample_csv_b },
            .{ .name = "a.csv", .bytes = sample_csv_a },
        },
    });
    defer assets_rev.deinit(t.allocator);

    // Deterministic regardless of caller slice order
    try t.expectEqualSlices(u8, assets_fwd.sys_dic, assets_rev.sys_dic);
    try t.expectEqualSlices(u8, assets_fwd.unk_dic, assets_rev.unk_dic);
    try t.expectEqualSlices(u8, assets_fwd.char_bin, assets_rev.char_bin);
    try t.expectEqualSlices(u8, assets_fwd.matrix_bin, assets_rev.matrix_bin);

    var sys = try ko.PreparedDictionary.initMappedBorrowed(t.allocator, assets_fwd.sys_dic);
    defer sys.deinit();
    var unk = try ko.PreparedDictionary.initMappedBorrowed(t.allocator, assets_fwd.unk_dic);
    defer unk.deinit();
    var chars = try ko.Characters.init(t.allocator, assets_fwd.char_bin);
    defer chars.deinit();
    var costs = try ko.Costs.initBorrowed(t.allocator, assets_fwd.matrix_bin, "120,6000");
    defer costs.deinit();

    var model = try ko.CandidateModel.initWithAssets(t.allocator, .{
        .system = &sys,
        .unknown = &unk,
        .characters = &chars,
        .costs = &costs,
    }, .{});
    defer model.deinit();

    var analyzer = ko.Analyzer.init(t.allocator);
    defer analyzer.deinit();
    const res = try analyzer.analyze(&model, "사과나무, 가방에 Zig");
    try t.expectEqual(@as(usize, 5), res.tokens.len);
    try t.expectEqualStrings("사과나무", res.input[res.tokens[0].span.start..res.tokens[0].span.end]);
    try t.expectEqual(@as(u16, 1), res.tokens[0].entry.pos_id);
    try t.expectEqualStrings(",", res.input[res.tokens[1].span.start..res.tokens[1].span.end]);
    try t.expectEqual(@as(u16, 167), res.tokens[1].entry.pos_id);
    try t.expectEqualStrings("가방", res.input[res.tokens[2].span.start..res.tokens[2].span.end]);
    try t.expectEqualStrings("에", res.input[res.tokens[3].span.start..res.tokens[3].span.end]);
    try t.expectEqualStrings("Zig", res.input[res.tokens[4].span.start..res.tokens[4].span.end]);
}

test "source compiler rejects malformed definitions and cleans up on every OOM point" {
    const t = std.testing;

    // Missing SPACE category
    try t.expectError(error.InvalidCharDef, source_compiler.compileCharBin(
        t.allocator,
        "DEFAULT 0 1 0\n0x0020 DEFAULT\n",
        "DEFAULT,0,0,10,SY,*,*,*,*,*,*,*\n",
    ));

    // Category missing from unk.def
    try t.expectError(error.InvalidUnkDef, source_compiler.compileCharBin(
        t.allocator,
        sample_char_def,
        "DEFAULT,0,0,500,SY,*,*,*,*,*,*,*\nSPACE,0,0,100,SP,*,*,*,*,*,*,*\n",
    ));

    // Out-of-range matrix cell
    try t.expectError(error.InvalidMatrixDef, source_compiler.compileMatrixBin(
        t.allocator,
        "2 2\n2 0 10\n",
    ));

    // Context ID out of bounds in CSV
    var rules = try source_compiler.PosIdRules.parse(t.allocator, sample_pos_id_def);
    defer rules.deinit();
    try t.expectError(error.InvalidContextId, source_compiler.compileLexicon(
        t.allocator,
        .system,
        3,
        3,
        &rules,
        &.{.{ .name = "bad.csv", .bytes = "단어,3,0,100,NNG,*,F,단어,*,*,*,*\n" }},
    ));

    // Exhaustive OOM check across compileAll
    const Cycle = struct {
        fn run(a: std.mem.Allocator) !void {
            var built = try source_compiler.compileAll(a, .{
                .char_def = sample_char_def,
                .unk_def = sample_unk_def,
                .matrix_def = sample_matrix_def,
                .pos_id_def = sample_pos_id_def,
                .dicrc = "left-space-penalty-factor = 120,6000\n",
                .csv_files = &.{
                    .{ .name = "a.csv", .bytes = sample_csv_a },
                    .{ .name = "b.csv", .bytes = sample_csv_b },
                },
            });
            built.deinit(a);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Cycle.run, .{});
}

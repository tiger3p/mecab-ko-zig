// SPDX-License-Identifier: BSD-3-Clause
// RuntimeModel snapshot lifetime, OOM cleanup, concurrent replacement, and tenant isolation tests.
const std = @import("std");
const t = std.testing;
const ko = @import("../root.zig");
const Entry = @import("../lexicon/dictionary.zig").Entry;
const f = @import("candidate_test_support.zig");

const BaseEnv = struct {
    system: ko.Dictionary,
    unknown: ko.Dictionary,
    characters: ko.Characters,
    costs: ko.Costs,
    profile: ko.SystemProfile,

    fn init(a: std.mem.Allocator) !BaseEnv {
        const seed_entries = [_]Entry{
            .{ .lc = 1, .rc = 1, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,F,기본어,*,*,*,*" },
            .{ .lc = 1, .rc = 2, .pos_id = 151, .word_cost = 2500, .feature = "NNP,*,T,기본받침,*,*,*,*" },
            .{ .lc = 1, .rc = 1, .pos_id = 150, .word_cost = 2000, .feature = "NNG,*,F,단어,*,*,*,*" },
            .{ .lc = 1, .rc = 2, .pos_id = 120, .word_cost = 500, .feature = "JX,*,T,는,*,*,*,*" },
        };
        const seed_sys = ko.Dictionary{
            .allocator = a,
            .image = &.{},
            .darts = &.{},
            .owns_image = false,
            .owns_trie = false,
            .owns_cache = false,
            .entries = &seed_entries,
            .kind = .system,
            .right_context_count = 3,
            .left_context_count = 2,
        };
        var b = try ko.UserDictionaryBuilder.init(a, &seed_sys, .{});
        defer b.deinit();
        try b.importCsv(
            "기본어,1,1,2500,NNP,*,F,기본어,*,*,*,*\n" ++
                "기본받침,1,2,2500,NNP,*,T,기본받침,*,*,*,*\n" ++
                "단어,1,1,2000,NNG,*,F,단어,*,*,*,*\n" ++
                "는,1,2,500,JX,*,T,는,*,*,*,*\n",
            null,
        );
        var system = try b.build(a, null);
        system.kind = .system;
        errdefer system.deinit();

        const unk_img = try f.dictionary(a, 2, &.{
            .{ .text = "DEFAULT", .lc = 1, .rc = 1, .pos = 90, .cost = 9000 },
            .{ .text = "SPACE", .lc = 1, .rc = 1, .pos = 91, .cost = 900 },
            .{ .text = "ALPHA", .lc = 1, .rc = 1, .pos = 92, .cost = 5000 },
            .{ .text = "BETA", .lc = 1, .rc = 1, .pos = 93, .cost = 5000 },
        });
        defer a.free(unk_img);
        var unknown = try ko.Dictionary.init(a, unk_img);
        errdefer unknown.deinit();

        const char_img = try f.chars(a);
        defer a.free(char_img);
        var characters = try ko.Characters.init(a, char_img);
        errdefer characters.deinit();

        var costs = try ko.Costs.init(a, &f.matrix(), "");
        errdefer costs.deinit();

        const profile = try ko.SystemProfile.init(a, &system);
        return .{ .system = system, .unknown = unknown, .characters = characters, .costs = costs, .profile = profile };
    }

    fn shared(self: *const BaseEnv) ko.runtime_model.SharedAssets {
        return .{
            .system = &self.system,
            .unknown = &self.unknown,
            .characters = &self.characters,
            .costs = &self.costs,
        };
    }

    fn buildUserDict(self: *const BaseEnv, a: std.mem.Allocator, csv: []const u8) !ko.Dictionary {
        var b = ko.UserDictionaryBuilder.initWithProfile(a, &self.profile, .{});
        defer b.deinit();
        try b.importCsv(csv, null);
        return b.build(a, null);
    }

    fn deinit(self: *BaseEnv) void {
        self.profile.deinit();
        self.costs.deinit();
        self.characters.deinit();
        self.unknown.deinit();
        self.system.deinit();
    }
};

test "borrowed result feature survives concurrent replacement until old lease is released" {
    var env = try BaseEnv.init(t.allocator);
    defer env.deinit();

    var retired_gen1 = std.atomic.Value(usize).init(0);
    const Hook = struct {
        fn onRetire(ptr: *anyopaque) void {
            const flag: *std.atomic.Value(usize) = @ptrCast(@alignCast(ptr));
            _ = flag.fetchAdd(1, .acq_rel);
        }
    };

    const dict_v1 = try env.buildUserDict(t.allocator, "구버전신조어,NNP,300\n");
    var rt = try ko.RuntimeModel.init(t.allocator, env.shared(), .{
        .layers = &.{.{ .owned_dictionary = dict_v1 }},
        .cleanup = .{ .context = &retired_gen1, .callback = Hook.onRetire },
    }, .{});
    defer rt.deinit();
    try t.expectEqual(@as(u64, 1), rt.currentGeneration());

    // Reader 1 acquires generation 1 and analyzes
    var lease1 = rt.acquire();
    var analyzer1 = ko.Analyzer.init(t.allocator);
    defer analyzer1.deinit();
    const res1 = try analyzer1.analyze(lease1.model(), "구버전신조어는");
    try t.expectEqual(@as(usize, 2), res1.tokens.len);

    // Hot-swap to generation 2 while lease1 and res1's borrowed feature slice remain live
    const dict_v2 = try env.buildUserDict(t.allocator, "신버전신조어,NNP,250\n");
    const gen2 = try rt.replaceDictionary(dict_v2);
    try t.expectEqual(@as(u64, 2), gen2);
    // Generation 1 stays alive while lease1 is held
    try t.expectEqual(@as(usize, 0), retired_gen1.load(.acquire));

    // Reader 2 acquires generation 2 and sees the new dictionary
    var lease2 = rt.acquire();
    defer lease2.release();
    var analyzer2 = ko.Analyzer.init(t.allocator);
    defer analyzer2.deinit();
    const res2 = try analyzer2.analyze(lease2.model(), "신버전신조어는");
    try t.expectEqual(@as(usize, 2), res2.tokens.len);
    try t.expectEqualStrings("NNP,*,F,신버전신조어,*,*,*,*", res2.tokens[0].entry.feature);

    // Reader 1's borrowed feature slice from generation 1 remains valid
    try t.expectEqualStrings("NNP,*,F,구버전신조어,*,*,*,*", res1.tokens[0].entry.feature);

    // Releasing lease1 immediately retires generation 1 exactly once
    lease1.release();
    lease1.release(); // idempotent double-release guard
    try t.expectEqual(@as(usize, 1), retired_gen1.load(.acquire));

    // Verify CleanupHook executes outside replace_lock when retiring unleased generation 2 (re-entrant safe)
    const ReentrantCtx = struct {
        rt: *ko.RuntimeModel,
        observed_gen: u64 = 0,
        fn onRetire(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.observed_gen = self.rt.currentGeneration();
            var probe = self.rt.acquire();
            probe.release();
        }
    };
    var re_ctx = ReentrantCtx{ .rt = &rt };
    const dict_v3 = try env.buildUserDict(t.allocator, "삼세대어,NNP,250\n");
    _ = try rt.replace(.{
        .layers = &.{.{ .owned_dictionary = dict_v3 }},
        .cleanup = .{ .context = &re_ctx, .callback = ReentrantCtx.onRetire },
    });
    const dict_v4 = try env.buildUserDict(t.allocator, "사세대어,NNP,250\n");
    _ = try rt.replaceDictionary(dict_v4);
    try t.expectEqual(@as(u64, 4), re_ctx.observed_gen);
}

test "failed replacement and optimistic generation conflict preserve active snapshot without leaks" {
    var env = try BaseEnv.init(t.allocator);
    defer env.deinit();

    const dict_v1 = try env.buildUserDict(t.allocator, "안전단어,NNP,300\n");
    var rt = try ko.RuntimeModel.init(t.allocator, env.shared(), .{
        .layers = &.{.{ .owned_dictionary = dict_v1 }},
    }, .{});
    defer rt.deinit();

    // 1. Incompatible context dimension dictionary -> fails, cleans up owned input, keeps gen 1
    var bad_dict = try env.buildUserDict(t.allocator, "불량단어,NNP,300\n");
    bad_dict.left_context_count = 999;
    try t.expectError(error.IncompatibleAssets, rt.replaceDictionary(bad_dict));
    try t.expectEqual(@as(u64, 1), rt.currentGeneration());

    // 2. Optimistic generation mismatch -> fails, cleans up owned input, keeps gen 1
    const stale_dict = try env.buildUserDict(t.allocator, "충돌단어,NNP,300\n");
    try t.expectError(
        error.GenerationMismatch,
        rt.replaceIfGeneration(99, .{ .layers = &.{.{ .owned_dictionary = stale_dict }} }),
    );
    try t.expectEqual(@as(u64, 1), rt.currentGeneration());

    // 3. OOM failure injection on every allocation step during init & replace via public API
    for (0..8) |fail_idx| {
        const init_copy = try env.buildUserDict(t.allocator, "초기오오엠,NNP,300\n");
        var failing = t.FailingAllocator.init(t.allocator, .{});
        var oom_rt = try ko.RuntimeModel.init(failing.allocator(), env.shared(), .{
            .layers = &.{.{ .owned_dictionary = init_copy }},
        }, .{});
        defer oom_rt.deinit();

        const candidate_dict = try env.buildUserDict(t.allocator, "오오엠단어,NNP,300\n");
        failing.fail_index = failing.alloc_index + fail_idx;
        if (oom_rt.replaceDictionary(candidate_dict)) |new_gen| {
            try t.expectEqual(@as(u64, 2), new_gen);
            break;
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(@as(u64, 1), oom_rt.currentGeneration());
        }
    }

    // Verify original gen 1 still analyzes cleanly
    var lease = rt.acquire();
    defer lease.release();
    var analyzer = ko.Analyzer.init(t.allocator);
    defer analyzer.deinit();
    const res = try analyzer.analyze(lease.model(), "안전단어는");
    try t.expectEqual(@as(usize, 2), res.tokens.len);
    try t.expectEqualStrings("안전단어", res.input[res.tokens[0].span.start..res.tokens[0].span.end]);
}

test "concurrent multi-thread analysis and continuous hot-swap never mix generations or leak" {
    var env = try BaseEnv.init(t.allocator);
    defer env.deinit();

    const init_dict = try env.buildUserDict(t.allocator, "세대공통어,NNP,300\n");
    var rt = try ko.RuntimeModel.init(t.allocator, env.shared(), .{
        .layers = &.{.{ .owned_dictionary = init_dict }},
    }, .{});
    defer rt.deinit();

    var stop = std.atomic.Value(bool).init(false);
    const ReaderCtx = struct {
        rt: *ko.RuntimeModel,
        stop: *std.atomic.Value(bool),

        fn run(ctx: @This()) !void {
            var analyzer = ko.Analyzer.init(t.allocator);
            defer analyzer.deinit();
            var iterations: usize = 0;
            while (!ctx.stop.load(.acquire) or iterations < 200) : (iterations += 1) {
                var lease = ctx.rt.acquire();
                defer lease.release();
                const start_gen = lease.generation();
                const r1 = try analyzer.analyze(lease.model(), "세대짝수어 세대홀수어 세대공통어는");
                try t.expect(r1.tokens.len >= 3);
                // Re-analyze inside the same lease: generation and dictionary view must stay identical
                const r2 = try analyzer.analyze(lease.model(), "세대짝수어 세대홀수어 세대공통어는");
                try t.expectEqual(start_gen, lease.generation());
                try t.expectEqual(r1.total_cost, r2.total_cost);
                try t.expectEqual(r1.tokens.len, r2.tokens.len);
                for (r1.tokens, r2.tokens) |a_tok, b_tok| {
                    try t.expectEqualStrings(a_tok.entry.feature, b_tok.entry.feature);
                }
            }
        }
    };

    const WriterCtx = struct {
        env: *const BaseEnv,
        rt: *ko.RuntimeModel,
        parity: usize,

        fn run(ctx: @This()) !void {
            for (0..60) |step| {
                const csv = if ((step + ctx.parity) % 2 == 0)
                    "세대짝수어,NNP,250\n세대공통어,NNP,300\n"
                else
                    "세대홀수어,NNP,250\n세대공통어,NNP,300\n";
                const d = try ctx.env.buildUserDict(t.allocator, csv);
                _ = try ctx.rt.replaceDictionary(d);
            }
        }
    };

    var readers: [4]std.Thread = undefined;
    for (&readers) |*th| th.* = try std.Thread.spawn(.{}, ReaderCtx.run, .{ReaderCtx{ .rt = &rt, .stop = &stop }});
    var writers: [2]std.Thread = undefined;
    for (&writers, 0..) |*th, idx| th.* = try std.Thread.spawn(.{}, WriterCtx.run, .{WriterCtx{ .env = &env, .rt = &rt, .parity = idx }});

    for (writers) |th| th.join();
    stop.store(true, .release);
    for (readers) |th| th.join();

    try t.expectEqual(@as(u64, 121), rt.currentGeneration());
}

test "100 multi-tenant models share one system and common dictionary with strict tenant isolation" {
    var env = try BaseEnv.init(t.allocator);
    defer env.deinit();

    var common_dict = try env.buildUserDict(t.allocator, "공통플랫폼어,NNP,300\n");
    defer common_dict.deinit();

    var tenant_runtimes: [100]ko.RuntimeModel = undefined;
    var initialized: usize = 0;
    defer for (tenant_runtimes[0..initialized]) |*rt| rt.deinit();

    for (0..100) |idx| {
        var line_buf: [64]u8 = undefined;
        const csv = try std.fmt.bufPrint(&line_buf, "테넌트전용어{d},NNP,250\n", .{idx});
        const t_dict = try env.buildUserDict(t.allocator, csv);
        tenant_runtimes[idx] = try ko.RuntimeModel.init(t.allocator, env.shared(), .{
            .layers = &.{
                .{ .borrowed = &common_dict },
                .{ .owned_dictionary = t_dict },
            },
        }, .{});
        initialized += 1;
    }

    var analyzer = ko.Analyzer.init(t.allocator);
    defer analyzer.deinit();

    // Verify all 100 share the exact same system dictionary pointer and remain strictly isolated
    for (&tenant_runtimes, 0..) |*rt, idx| {
        var lease = rt.acquire();
        defer lease.release();
        try t.expectEqual(&env.system, lease.model().dictionaries[0]);
        try t.expectEqual(&common_dict, lease.model().dictionaries[1]);

        var own_buf: [64]u8 = undefined;
        const own_query = try std.fmt.bufPrint(&own_buf, "공통플랫폼어 테넌트전용어{d}", .{idx});
        const own_res = try analyzer.analyze(lease.model(), own_query);
        try t.expectEqual(@as(usize, 2), own_res.tokens.len);
        try t.expectEqualStrings("공통플랫폼어", own_res.input[own_res.tokens[0].span.start..own_res.tokens[0].span.end]);

        const other_idx = (idx + 1) % 100;
        var other_buf: [64]u8 = undefined;
        const other_query = try std.fmt.bufPrint(&other_buf, "테넌트전용어{d}", .{other_idx});
        const other_res = try analyzer.analyze(lease.model(), other_query);
        // Must NOT match other tenant's user entry (cost 250)
        try t.expect(other_res.tokens[0].entry.word_cost != 250);
    }

    // Hot-swap Tenant 42 alone without affecting Tenant 0..41 or 43..99
    const updated_42 = try env.buildUserDict(t.allocator, "테넌트42신규어,NNP,220\n");
    _ = try tenant_runtimes[42].replace(.{
        .layers = &.{
            .{ .borrowed = &common_dict },
            .{ .owned_dictionary = updated_42 },
        },
    });
    try t.expectEqual(@as(u64, 2), tenant_runtimes[42].currentGeneration());
    try t.expectEqual(@as(u64, 1), tenant_runtimes[0].currentGeneration());
}

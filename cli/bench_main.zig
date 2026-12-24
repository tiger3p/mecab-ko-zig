// SPDX-License-Identifier: BSD-3-Clause
// Self-contained pure-Zig benchmark for core analysis, user dictionary building, and RuntimeModel.
const std = @import("std");
const builtin = @import("builtin");
const ko = @import("mecab_ko");
const Assets = @import("assets.zig").Assets;

const base_sentences = [_][]const u8{
    "한국어 형태소 분석기는 검색 엔진과 자연어 처리 파이프라인의 핵심 구성 요소입니다.",
    "서울특별시 종로구 세종대로에서 열린 기술 콘퍼런스에 많은 개발자가 참석했습니다.",
    "불변 바이트 유한상태변환기와 읽기 전용 메모리 매핑으로 초기 로딩 비용을 줄였습니다.",
    "복합명사 분해와 품사 필터는 원문 바이트 오프셋과 위치 그래프를 정확하게 보존해야 합니다.",
    "대규모 멀티테넌트 서비스에서는 요청을 중단하지 않고 사용자 사전을 교체할 수 있어야 합니다.",
    "아버지가 방에 들어가신다는 문장은 띄어쓰기와 형태소 경계 모호성을 보여 주는 대표적인 예시입니다.",
    "기상청은 내일 오전부터 전국 대부분 지역에 맑고 선선한 가을 날씨가 이어질 것으로 예보했습니다.",
    "오픈소스 라이브러리는 명확한 메모리 소유권 계약과 재현 가능한 검증 도구를 함께 제공해야 합니다.",
};

const syllables_a = [_][]const u8{ "청라", "판교", "광교", "동탄", "마곡", "송도", "세종", "율곡", "한빛", "새별" };
const syllables_b = [_][]const u8{ "미래", "우주", "양자", "해양", "생명", "로봇", "전력", "반도체", "모빌리티", "클라우드" };
const syllables_c = [_][]const u8{ "연구소", "진흥원", "클러스터", "캠퍼스", "플랫폼", "센터", "아카데미", "밸리", "타운", "파크" };

const BenchOptions = struct {
    dictionary: []const u8 = "zig-out/share/mecab-ko-zig/dictionary",
    sentences: usize = 20000,
    rounds: usize = 5,
    output: []const u8 = "build/reports/benchmark.json",
};

const BuildMetric = struct {
    entries: usize,
    build_ms: f64,
    encode_ms: f64,
    mkz_bytes: usize,
};

const ScenarioMetric = struct {
    name: []const u8,
    sentences: usize,
    input_bytes: usize,
    tokens: usize,
    median_ms: f64,
    sentences_per_sec: f64,
    mib_per_sec: f64,
    checksum: u64,
};

fn parseArgs(args: []const []const u8) !BenchOptions {
    var opts: BenchOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--dictionary") or std.mem.eql(u8, arg, "-d")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.dictionary = args[i];
        } else if (std.mem.eql(u8, arg, "--sentences")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.sentences = try std.fmt.parseInt(usize, args[i], 10);
            if (opts.sentences == 0) return error.InvalidOptionValue;
        } else if (std.mem.eql(u8, arg, "--rounds")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.rounds = try std.fmt.parseInt(usize, args[i], 10);
            if (opts.rounds == 0) return error.InvalidOptionValue;
        } else if (std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            opts.output = args[i];
        } else return error.UnknownOption;
    }
    return opts;
}

fn generateTerms(arena: std.mem.Allocator, count: usize) ![][]const u8 {
    const terms = try arena.alloc([]const u8, count);
    for (0..count) |idx| {
        const a = syllables_a[idx % syllables_a.len];
        const b = syllables_b[(idx / 10) % syllables_b.len];
        const c = syllables_c[(idx / 100) % syllables_c.len];
        const suffix = idx / 1000;
        terms[idx] = if (suffix == 0)
            try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ a, b, c })
        else
            try std.fmt.allocPrint(arena, "{s}{s}{s}{d}", .{ a, b, c, suffix });
    }
    return terms;
}

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) u64 {
    const now = std.Io.Clock.awake.now(io);
    const diff = start.durationTo(now).nanoseconds;
    return if (diff <= 0) 1 else @intCast(diff);
}

fn measureModel(
    a: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    model: *const ko.CandidateModel,
    corpus: []const []const u8,
    rounds: usize,
) !ScenarioMetric {
    var analyzer = ko.Analyzer.init(a);
    defer analyzer.deinit();

    var total_bytes: usize = 0;
    for (corpus) |line| total_bytes += line.len;

    // Warm-up pass
    for (corpus) |line| {
        _ = try analyzer.analyze(model, line);
    }

    const samples_ns = try a.alloc(u64, rounds);
    defer a.free(samples_ns);
    var total_tokens: usize = 0;
    var checksum: u64 = 0;

    for (0..rounds) |r| {
        var round_tokens: usize = 0;
        var round_sum: u64 = 0;
        const t0 = std.Io.Clock.awake.now(io);
        for (corpus) |line| {
            const res = try analyzer.analyze(model, line);
            round_tokens += res.tokens.len;
            for (res.tokens) |tok| {
                round_sum +%= @as(u64, tok.entry.pos_id) *% 31 +% tok.entry.feature.len;
            }
        }
        samples_ns[r] = elapsedNs(io, t0);
        total_tokens = round_tokens;
        checksum = round_sum;
    }

    std.mem.sort(u64, samples_ns, {}, std.sort.asc(u64));
    const median_ns = samples_ns[rounds / 2];
    const median_s = @as(f64, @floatFromInt(median_ns)) / 1_000_000_000.0;
    return .{
        .name = name,
        .sentences = corpus.len,
        .input_bytes = total_bytes,
        .tokens = total_tokens,
        .median_ms = @as(f64, @floatFromInt(median_ns)) / 1_000_000.0,
        .sentences_per_sec = @as(f64, @floatFromInt(corpus.len)) / median_s,
        .mib_per_sec = (@as(f64, @floatFromInt(total_bytes)) / (1024.0 * 1024.0)) / median_s,
        .checksum = checksum,
    };
}

fn measureRuntimeModel(
    a: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    rt: *ko.RuntimeModel,
    corpus: []const []const u8,
    rounds: usize,
) !ScenarioMetric {
    var analyzer = ko.Analyzer.init(a);
    defer analyzer.deinit();

    var total_bytes: usize = 0;
    for (corpus) |line| total_bytes += line.len;

    for (corpus) |line| {
        var lease = rt.acquire();
        defer lease.release();
        _ = try analyzer.analyze(lease.model(), line);
    }

    const samples_ns = try a.alloc(u64, rounds);
    defer a.free(samples_ns);
    var total_tokens: usize = 0;
    var checksum: u64 = 0;

    for (0..rounds) |r| {
        var round_tokens: usize = 0;
        var round_sum: u64 = 0;
        const t0 = std.Io.Clock.awake.now(io);
        for (corpus) |line| {
            var lease = rt.acquire();
            defer lease.release();
            const res = try analyzer.analyze(lease.model(), line);
            round_tokens += res.tokens.len;
            for (res.tokens) |tok| {
                round_sum +%= @as(u64, tok.entry.pos_id) *% 31 +% tok.entry.feature.len;
            }
        }
        samples_ns[r] = elapsedNs(io, t0);
        total_tokens = round_tokens;
        checksum = round_sum;
    }

    std.mem.sort(u64, samples_ns, {}, std.sort.asc(u64));
    const median_ns = samples_ns[rounds / 2];
    const median_s = @as(f64, @floatFromInt(median_ns)) / 1_000_000_000.0;
    return .{
        .name = name,
        .sentences = corpus.len,
        .input_bytes = total_bytes,
        .tokens = total_tokens,
        .median_ms = @as(f64, @floatFromInt(median_ns)) / 1_000_000.0,
        .sentences_per_sec = @as(f64, @floatFromInt(corpus.len)) / median_s,
        .mib_per_sec = (@as(f64, @floatFromInt(total_bytes)) / (1024.0 * 1024.0)) / median_s,
        .checksum = checksum,
    };
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const opts = parseArgs(raw_args[1..]) catch |err| {
        std.debug.print("mecab-ko-zig-bench: {s}\nUsage: zig build bench -Doptimize=ReleaseFast [-- --sentences N --rounds R]\n", .{@errorName(err)});
        std.process.exit(2);
    };

    var assets = Assets.initInstalled(init, opts.dictionary, null) catch |err| {
        std.debug.print("mecab-ko-zig-bench: failed to open dictionary at '{s}' ({s}).\nRun 'zig build prepare' first.\n", .{ opts.dictionary, @errorName(err) });
        std.process.exit(1);
    };
    defer assets.deinit();

    const grouping = try assets.configuredGroupingSize();

    var corpus_arena = std.heap.ArenaAllocator.init(a);
    defer corpus_arena.deinit();
    const ca = corpus_arena.allocator();

    const terms_10k = try generateTerms(ca, 10000);
    const miss_corpus = try ca.alloc([]const u8, opts.sentences);
    const hit50_corpus = try ca.alloc([]const u8, opts.sentences);
    for (0..opts.sentences) |i| {
        const base = base_sentences[i % base_sentences.len];
        miss_corpus[i] = base;
        hit50_corpus[i] = if (i % 2 == 0)
            try std.fmt.allocPrint(ca, "{s}에서 {s}", .{ terms_10k[i % terms_10k.len], base })
        else
            base;
    }

    var profile = try ko.SystemProfile.init(a, &assets.system);
    defer profile.deinit();

    var build_metrics: [3]BuildMetric = undefined;
    var scenarios: std.ArrayList(ScenarioMetric) = .empty;
    defer scenarios.deinit(a);

    // 1) Base system-only path
    {
        var base_model = try assets.createModel(grouping);
        defer base_model.deinit();
        try scenarios.append(a, try measureModel(a, io, "base_system_only", &base_model, miss_corpus, opts.rounds));
    }

    // 2) RuntimeModel without user dictionaries
    {
        var rt = try ko.RuntimeModel.init(a, .{
            .system = &assets.system,
            .unknown = &assets.unknown,
            .characters = &assets.characters,
            .costs = &assets.costs,
        }, .{}, .{ .max_grouping_size = grouping });
        defer rt.deinit();
        try scenarios.append(a, try measureRuntimeModel(a, io, "runtime_model_no_user", &rt, miss_corpus, opts.rounds));
    }

    // 3) User dictionary sizes 100 / 1,000 / 10,000
    const sizes = [_]usize{ 100, 1000, 10000 };
    const hit0_names = [_][]const u8{ "user_100_hit0", "user_1000_hit0", "user_10000_hit0" };
    for (sizes, hit0_names, 0..) |sz, sc_name, idx| {
        var csv_buf: std.ArrayList(u8) = .empty;
        defer csv_buf.deinit(a);
        for (terms_10k[0..sz]) |term| {
            try csv_buf.appendSlice(a, term);
            try csv_buf.append(a, '\n');
        }

        const t_build0 = std.Io.Clock.awake.now(io);
        var b1 = ko.UserDictionaryBuilder.initWithProfile(a, &profile, .{});
        defer b1.deinit();
        try b1.importCsv(csv_buf.items, null);
        var mem_dic = try b1.build(a, null);
        const build_ns = elapsedNs(io, t_build0);
        mem_dic.deinit();

        const t_enc0 = std.Io.Clock.awake.now(io);
        var b2 = ko.UserDictionaryBuilder.initWithProfile(a, &profile, .{});
        defer b2.deinit();
        try b2.importCsv(csv_buf.items, null);
        const encoded = try b2.encode(a, null);
        const enc_ns = elapsedNs(io, t_enc0);
        defer a.free(encoded);

        build_metrics[idx] = .{
            .entries = sz,
            .build_ms = @as(f64, @floatFromInt(build_ns)) / 1_000_000.0,
            .encode_ms = @as(f64, @floatFromInt(enc_ns)) / 1_000_000.0,
            .mkz_bytes = encoded.len,
        };

        var prepared = try ko.PreparedUserDictionary.load(a, encoded);
        defer prepared.deinit();
        var model = try ko.CandidateModel.initWithAssets(a, .{
            .system = &assets.system,
            .users = &.{prepared.ptr()},
            .unknown = &assets.unknown,
            .characters = &assets.characters,
            .costs = &assets.costs,
        }, .{ .max_grouping_size = grouping });
        defer model.deinit();

        try scenarios.append(a, try measureModel(a, io, sc_name, &model, miss_corpus, opts.rounds));
        if (sz == 10000) {
            try scenarios.append(a, try measureModel(a, io, "user_10000_hit50", &model, hit50_corpus, opts.rounds));
        }
    }

    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.Writer.init(.stdout(), io, &out_buf);
    const w = &stdout.interface;
    try w.print("Target: {s}-{s} ({s})\n\n", .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.mode) });
    try w.writeAll("[사용자 사전 빌드 측정]\n");
    try w.writeAll("| 단어 수 | 인메모리 build (ms) | MKZFST01 encode (ms) | 파일 크기 (KiB) |\n");
    try w.writeAll("|---:|---:|---:|---:|\n");
    for (build_metrics) |bm| {
        try w.print("| {d} | {d:.2} | {d:.2} | {d:.1} |\n", .{
            bm.entries,
            bm.build_ms,
            bm.encode_ms,
            @as(f64, @floatFromInt(bm.mkz_bytes)) / 1024.0,
        });
    }

    try w.writeAll("\n[분석 처리량 측정]\n");
    try w.writeAll("| 시나리오 | 문장 수 | 토큰 수 | 중앙값 (ms) | 문장/초 | 처리율 (MiB/s) |\n");
    try w.writeAll("|---|---:|---:|---:|---:|---:|\n");
    for (scenarios.items) |sc| {
        try w.print("| `{s}` | {d} | {d} | {d:.2} | {d:.1} | {d:.2} |\n", .{
            sc.name,
            sc.sentences,
            sc.tokens,
            sc.median_ms,
            sc.sentences_per_sec,
            sc.mib_per_sec,
        });
    }
    try w.print("\nJSON 리포트 저장: {s}\n", .{opts.output});
    try w.flush();

    var json_out = std.Io.Writer.Allocating.init(a);
    defer json_out.deinit();
    try std.json.Stringify.value(.{
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .optimize = @tagName(builtin.mode),
        .build_metrics = build_metrics,
        .scenarios = scenarios.items,
    }, .{ .whitespace = .indent_2 }, &json_out.writer);
    try json_out.writer.writeByte('\n');

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(opts.output)) |parent| {
        if (parent.len != 0) try cwd.createDirPath(io, parent);
    }
    try cwd.writeFile(io, .{ .sub_path = opts.output, .data = json_out.written() });
}

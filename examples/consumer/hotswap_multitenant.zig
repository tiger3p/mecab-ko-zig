// SPDX-License-Identifier: BSD-3-Clause
// Standalone package consumer example: native CSV user dictionary build,
// zero-downtime hot-swap (RuntimeModel + ModelLease), and multi-tenant isolation.
const std = @import("std");
const ko = @import("mecab_ko");

const file_limit = 512 * 1024 * 1024;

fn loadFile(init: std.process.Init, directory: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(init.gpa, &.{ directory, name });
    defer init.gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(file_limit));
}

fn configValue(config: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |line| {
        const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..equal], " \t"), key))
            return std.mem.trim(u8, line[equal + 1 ..], " \t\r");
    }
    return "";
}

fn compileCsvToPrepared(
    a: std.mem.Allocator,
    profile: *const ko.SystemProfile,
    system: *const ko.Dictionary,
    csv: []const u8,
) !ko.PreparedUserDictionary {
    var builder = ko.UserDictionaryBuilder.initWithProfile(a, profile, .{});
    defer builder.deinit();
    try builder.importCsv(csv, null);
    const image = try builder.encode(a, null);
    defer a.free(image);
    const prepared = try ko.PreparedUserDictionary.load(a, image);
    errdefer {
        var clean = prepared;
        clean.deinit();
    }
    try prepared.validate(system);
    return prepared;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSystemDictionaryDirectory;
    const directory = args[1];
    const a = init.gpa;

    const sys_bytes = try loadFile(init, directory, "sys.dic");
    defer a.free(sys_bytes);
    var system = try ko.PreparedDictionary.loadBorrowed(a, sys_bytes);
    defer system.deinit();

    const unk_bytes = try loadFile(init, directory, "unk.dic");
    defer a.free(unk_bytes);
    var unknown = try ko.PreparedDictionary.loadBorrowed(a, unk_bytes);
    defer unknown.deinit();

    var chars = try ko.Characters.initOwned(a, try loadFile(init, directory, "char.bin"));
    defer chars.deinit();
    const config = try loadFile(init, directory, "dicrc");
    defer a.free(config);
    var costs = try ko.Costs.initOwned(a, try loadFile(init, directory, "matrix.bin"), configValue(config, "left-space-penalty-factor"));
    defer costs.deinit();

    var profile = try ko.SystemProfile.init(a, &system);
    defer profile.deinit();
    const shared: ko.runtime_model.SharedAssets = .{
        .system = &system,
        .unknown = &unknown,
        .characters = &chars,
        .costs = &costs,
    };

    var common_dic = try compileCsvToPrepared(a, &profile, &system, "판교테크노밸리\n한글검색엔진,NNP,600,한글/NNP+검색+엔진\n");
    defer common_dic.deinit();

    const tenant_a_v1 = try compileCsvToPrepared(a, &profile, &system, "알파클러스터,NNP,500\n");
    var tenant_a = try ko.RuntimeModel.init(a, shared, .{
        .layers = &.{ .{ .borrowed = common_dic.ptr() }, .{ .owned_prepared = tenant_a_v1 } },
    }, .{});
    defer tenant_a.deinit();

    const tenant_b_v1 = try compileCsvToPrepared(a, &profile, &system, "베타파이프라인,NNP,500\n");
    var tenant_b = try ko.RuntimeModel.init(a, shared, .{
        .layers = &.{ .{ .borrowed = common_dic.ptr() }, .{ .owned_prepared = tenant_b_v1 } },
    }, .{});
    defer tenant_b.deinit();

    // Keep lease_a_old alive across replacement to exercise generation retention.
    var lease_a_old = tenant_a.acquire();
    defer lease_a_old.release();
    var worker_old = ko.Analyzer.init(a);
    defer worker_old.deinit();
    const old_res = try worker_old.analyze(lease_a_old.model(), "판교테크노밸리에서 알파클러스터를 운영한다");

    const tenant_a_v2 = try compileCsvToPrepared(a, &profile, &system, "알파클러스터V2,NNP,450\n");
    const new_gen = try tenant_a.replace(.{
        .layers = &.{ .{ .borrowed = common_dic.ptr() }, .{ .owned_prepared = tenant_a_v2 } },
    });

    var lease_a_new = tenant_a.acquire();
    defer lease_a_new.release();
    var worker_new = ko.Analyzer.init(a);
    defer worker_new.deinit();
    const new_res = try worker_new.analyze(lease_a_new.model(), "한글검색엔진과 알파클러스터V2는 빠르다");

    var structured = ko.StructuredWorker.init(a);
    defer structured.deinit();
    const decomp = try structured.build(new_res, .mixed);

    var lease_b = tenant_b.acquire();
    defer lease_b.release();
    var worker_b = ko.Analyzer.init(a);
    defer worker_b.deinit();
    const b_res = try worker_b.analyze(lease_b.model(), "베타파이프라인은 격리된다");

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.init(.stdout(), init.io, &out_buf);
    try stdout.interface.print(
        "tenant_a_old_gen={d} old_tokens={d} old_first_feat={s}\n" ++
            "tenant_a_new_gen={d} new_tokens={d} decompound_terms={d}\n" ++
            "tenant_b_gen={d} b_first_surface={s}\n",
        .{
            lease_a_old.generation(),
            old_res.tokens.len,
            old_res.tokens[0].entry.feature,
            new_gen,
            new_res.tokens.len,
            decomp.terms.len,
            lease_b.generation(),
            b_res.input[b_res.tokens[0].span.start..b_res.tokens[0].span.end],
        },
    );
    try stdout.interface.flush();
}

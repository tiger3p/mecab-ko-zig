// SPDX-License-Identifier: BSD-3-Clause
// End-to-end CLI process contract tests (exit codes, pipes, streaming limits, CSV diagnostics).
const std = @import("std");
const builtin = @import("builtin");

const RunOutcome = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *RunOutcome, a: std.mem.Allocator) void {
        a.free(self.stdout);
        a.free(self.stderr);
        self.* = undefined;
    }
};

fn runProcess(
    a: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    stdin_bytes: []const u8,
) !RunOutcome {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = if (stdin_bytes.len == 0) .ignore else .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    if (child.stdin) |in_file| {
        try in_file.writeStreamingAll(io, stdin_bytes);
        in_file.close(io);
        child.stdin = null;
    }

    var multi_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi: std.Io.File.MultiReader = undefined;
    multi.init(a, io, multi_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();

    while (multi.fill(256, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi.checkAnyError();

    const term = try child.wait(io);
    const out = try multi.toOwnedSlice(0);
    errdefer a.free(out);
    const err_out = try multi.toOwnedSlice(1);
    errdefer a.free(err_out);

    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = out, .stderr = err_out };
}

const Harness = struct {
    a: std.mem.Allocator,
    io: std.Io,
    cli_path: []const u8,
    prepare_path: []const u8,
    dic_dir: []const u8,
    passed: usize = 0,

    fn expectCli(
        self: *Harness,
        name: []const u8,
        extra_args: []const []const u8,
        stdin_bytes: []const u8,
        expected_code: u8,
        with_dic: bool,
    ) !RunOutcome {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.a);
        try argv.append(self.a, self.cli_path);
        if (with_dic) {
            try argv.appendSlice(self.a, &.{ "-d", self.dic_dir });
        }
        try argv.appendSlice(self.a, extra_args);

        var res = try runProcess(self.a, self.io, argv.items, stdin_bytes);
        errdefer res.deinit(self.a);

        if (res.code != expected_code) {
            std.debug.print("CLI test '{s}' expected exit {d}, got {d}\nstderr: {s}\n", .{ name, expected_code, res.code, res.stderr });
            return error.UnexpectedExitCode;
        }
        if (expected_code == 0) {
            if (res.stderr.len != 0) {
                std.debug.print("CLI test '{s}' had unexpected stderr: {s}\n", .{ name, res.stderr });
                return error.UnexpectedStderr;
            }
        } else {
            const has_trace = std.mem.indexOf(u8, res.stderr, "stack trace") != null or
                std.mem.indexOf(u8, res.stderr, "Stack trace") != null or
                std.mem.indexOf(u8, res.stderr, "panic:") != null;
            if (res.stderr.len == 0 or has_trace) {
                std.debug.print("CLI test '{s}' missing clean error diagnostic: {s}\n", .{ name, res.stderr });
                return error.InvalidErrorDiagnostic;
            }
        }
        self.passed += 1;
        return res;
    }
};

fn checkArguments(h: *Harness) !void {
    {
        var r = try h.expectCli("help", &.{"--help"}, "", 0, false);
        defer r.deinit(h.a);
        if (std.mem.indexOf(u8, r.stdout, "Usage:") == null) return error.MissingHelpText;
    }
    {
        var r = try h.expectCli("version", &.{"--version"}, "", 0, false);
        defer r.deinit(h.a);
        if (!std.mem.startsWith(u8, r.stdout, "mecab-ko-zig 0.1.0")) return error.InvalidVersionOutput;
    }

    const usage_errors = [_]struct { name: []const u8, flags: []const []const u8 }{
        .{ .name = "empty-dictionary", .flags = &.{ "-d", "" } },
        .{ .name = "missing-value", .flags = &.{"-d"} },
        .{ .name = "unknown", .flags = &.{"--typo"} },
        .{ .name = "duplicate", .flags = &.{ "-d", "a", "-d", "b" } },
        .{ .name = "invalid-format", .flags = &.{ "--format", "xml" } },
        .{ .name = "conflict", .flags = &.{ "-t", "a", "-i", "b" } },
        .{ .name = "zero-limit", .flags = &.{ "--max-input-bytes", "0" } },
        .{ .name = "overflow-limit", .flags = &.{ "--max-input-bytes", "9999999999999999999999999999999999999999" } },
    };
    for (usage_errors) |case| {
        var r = try h.expectCli(case.name, case.flags, "", 2, false);
        defer r.deinit(h.a);
        if (r.stdout.len != 0) return error.UnexpectedStdoutOnError;
    }

    {
        var r = try h.expectCli("help-before-unknown", &.{ "--help", "--typo" }, "", 0, false);
        r.deinit(h.a);
    }
    {
        var r = try h.expectCli("unknown-before-help", &.{ "--typo", "--help" }, "", 2, false);
        r.deinit(h.a);
    }
    {
        var r = try h.expectCli("lines-literal", &.{ "--text", "a", "--lines" }, "", 2, true);
        r.deinit(h.a);
    }
    {
        var r = try h.expectCli("missing-input", &.{ "--input", "/no-such-mecab-input-file" }, "", 1, true);
        r.deinit(h.a);
    }
    {
        var r = try h.expectCli("missing-assets", &.{ "-d", "/no-such-mecab-dictionary-dir" }, "", 1, false);
        r.deinit(h.a);
    }
    {
        var r = try h.expectCli("missing-user", &.{ "-u", "/no-such-mecab-user-dic" }, "", 1, true);
        r.deinit(h.a);
    }
}

fn checkFormatsAndUserCsv(h: *Harness, scratch_dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const sample = "가나🙂";

    var via_stdin = try h.expectCli("stdin-json", &.{ "--format", "json" }, sample, 0, true);
    defer via_stdin.deinit(h.a);

    var via_literal = try h.expectCli("literal-json", &.{ "--format", "json", "--text", sample }, "", 0, true);
    defer via_literal.deinit(h.a);

    const file_with_space = try std.fs.path.join(h.a, &.{ scratch_dir, "input with spaces.txt" });
    defer h.a.free(file_with_space);
    try cwd.writeFile(h.io, .{ .sub_path = file_with_space, .data = sample });

    var via_file = try h.expectCli("file-json", &.{ "--format", "json", "--input", file_with_space }, "", 0, true);
    defer via_file.deinit(h.a);

    var via_dash = try h.expectCli("explicit-stdin", &.{ "--format", "json", "--input", "-" }, sample, 0, true);
    defer via_dash.deinit(h.a);

    if (!std.mem.eql(u8, via_stdin.stdout, via_literal.stdout) or
        !std.mem.eql(u8, via_literal.stdout, via_file.stdout) or
        !std.mem.eql(u8, via_literal.stdout, via_dash.stdout))
    {
        return error.InputSourceMismatch;
    }

    {
        var mecab_out = try h.expectCli("mecab-output", &.{ "-t", "가나" }, "", 0, true);
        defer mecab_out.deinit(h.a);
        if (!std.mem.endsWith(u8, mecab_out.stdout, "EOS\n") or std.mem.indexOfScalar(u8, mecab_out.stdout, '\t') == null)
            return error.InvalidMecabFormat;
    }
    {
        var wakati_out = try h.expectCli("wakati-output", &.{ "--format", "wakati", "-t", "가나" }, "", 0, true);
        defer wakati_out.deinit(h.a);
        if (!std.mem.endsWith(u8, wakati_out.stdout, "\n")) return error.InvalidWakatiFormat;
    }

    // Malformed dictionary rejection
    const bad_dir = try std.fs.path.join(h.a, &.{ scratch_dir, "bad-dic" });
    defer h.a.free(bad_dir);
    try cwd.createDirPath(h.io, bad_dir);
    const bad_sys = try std.fs.path.join(h.a, &.{ bad_dir, "sys.dic" });
    defer h.a.free(bad_sys);
    var zero72: [72]u8 = @splat(0);
    try cwd.writeFile(h.io, .{ .sub_path = bad_sys, .data = &zero72 });
    {
        var r = try h.expectCli("malformed-assets", &.{ "-d", bad_dir }, "", 1, false);
        r.deinit(h.a);
    }

    {
        var r = try h.expectCli("literal-leading-dash", &.{ "-t", "--not-an-option" }, "", 0, true);
        r.deinit(h.a);
    }

    // Native user CSV compilation and diagnostic cleanup
    const csv_path = try std.fs.path.join(h.a, &.{ scratch_dir, "terms.csv" });
    defer h.a.free(csv_path);
    const mkz_path = try std.fs.path.join(h.a, &.{ scratch_dir, "terms.mkz" });
    defer h.a.free(mkz_path);
    try cwd.writeFile(h.io, .{ .sub_path = csv_path, .data = "판교테크노밸리,NNG,-500\n" });

    {
        var prep_ok = try runProcess(h.a, h.io, &.{
            h.prepare_path,
            "--user-csv",
            csv_path,
            "--system-dictionary",
            h.dic_dir,
            "--output",
            mkz_path,
        }, "");
        defer prep_ok.deinit(h.a);
        if (prep_ok.code != 0 or prep_ok.stderr.len != 0) return error.UserCsvPrepareFailed;
        h.passed += 1;
    }
    {
        var r = try h.expectCli("analyze-user-csv", &.{ "--format", "wakati", "-u", mkz_path, "-t", "판교테크노밸리 가" }, "", 0, true);
        defer r.deinit(h.a);
        if (!std.mem.startsWith(u8, r.stdout, "판교테크노밸리 ")) return error.UserCsvTermNotMatched;
    }

    const bad_csv = try std.fs.path.join(h.a, &.{ scratch_dir, "bad.csv" });
    defer h.a.free(bad_csv);
    const bad_mkz = try std.fs.path.join(h.a, &.{ scratch_dir, "bad.mkz" });
    defer h.a.free(bad_mkz);
    const bad_staging = try std.fmt.allocPrint(h.a, "{s}.preparing", .{bad_mkz});
    defer h.a.free(bad_staging);
    try cwd.writeFile(h.io, .{ .sub_path = bad_csv, .data = "정상단어,NNG\n오류단어,NO_SUCH_POS\n" });

    {
        var prep_bad = try runProcess(h.a, h.io, &.{
            h.prepare_path,
            "--user-csv",
            bad_csv,
            "--system-dictionary",
            h.dic_dir,
            "--output",
            bad_mkz,
        }, "");
        defer prep_bad.deinit(h.a);
        if (prep_bad.code != 1 or std.mem.indexOf(u8, prep_bad.stderr, "line 2, column 2") == null)
            return error.MissingCsvDiagnosticLocation;
        if (cwd.access(h.io, bad_mkz, .{})) |_| return error.FailedOutputNotCleaned else |_| {}
        if (cwd.access(h.io, bad_staging, .{})) |_| return error.StagingNotCleaned else |_| {}
        h.passed += 1;
    }

    // Empty inputs
    {
        var r = try h.expectCli("empty-mecab", &.{}, "", 0, true);
        defer r.deinit(h.a);
        if (!std.mem.eql(u8, r.stdout, "EOS\n")) return error.InvalidEmptyMecab;
    }
    {
        var r = try h.expectCli("empty-wakati", &.{ "--format", "wakati" }, "", 0, true);
        defer r.deinit(h.a);
        if (!std.mem.eql(u8, r.stdout, "\n")) return error.InvalidEmptyWakati;
    }
    {
        var r = try h.expectCli("empty-json", &.{ "--format", "json" }, "", 0, true);
        defer r.deinit(h.a);
        if (std.mem.indexOf(u8, r.stdout, "\"input\":\"\"") == null) return error.InvalidEmptyJson;
    }
}

fn checkLineStreaming(h: *Harness) !void {
    const flags = &[_][]const u8{ "--lines", "--format", "json" };
    {
        var r = try h.expectCli("empty-line-stream", flags, "", 0, true);
        defer r.deinit(h.a);
        if (r.stdout.len != 0) return error.EmptyLineStreamMustProduceZeroRecords;
    }
    {
        var r = try h.expectCli("line-boundaries", flags, "가\r\n\n나\n\n끝\r", 0, true);
        defer r.deinit(h.a);
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.stdout, "\n"), '\n');
        while (it.next()) |_| count += 1;
        if (count != 5) return error.WrongLineBoundaryRecordCount;
    }
    {
        var r1 = try h.expectCli("exact-line-eof", &.{ "--lines", "--format", "json", "--max-input-bytes", "3" }, "가", 0, true);
        r1.deinit(h.a);
        var r2 = try h.expectCli("exact-line-lf", &.{ "--lines", "--format", "json", "--max-input-bytes", "3" }, "가\n", 0, true);
        r2.deinit(h.a);
        var r3 = try h.expectCli("exact-crlf-limit", &.{ "--lines", "--format", "json", "--max-input-bytes", "4" }, "abc\r\n", 0, true);
        r3.deinit(h.a);
        var r4 = try h.expectCli("over-crlf-limit", &.{ "--lines", "--format", "json", "--max-input-bytes", "3" }, "abc\r\n", 1, true);
        r4.deinit(h.a);
        var r5 = try h.expectCli("over-line-limit", &.{ "--lines", "--format", "json", "--max-input-bytes", "3" }, "abcd\n", 1, true);
        r5.deinit(h.a);
        var r6 = try h.expectCli("exact-whole-limit", &.{ "--max-input-bytes", "3" }, "abc", 0, true);
        r6.deinit(h.a);
        var r7 = try h.expectCli("over-whole-limit", &.{ "--max-input-bytes", "3" }, "abcd", 1, true);
        r7.deinit(h.a);
    }

    const long_line = try h.a.alloc(u8, 10001);
    defer h.a.free(long_line);
    @memset(long_line[0..10000], 'a');
    long_line[10000] = '\n';
    {
        var r = try h.expectCli("line-over-8k-buffer", &.{ "--lines", "--format", "json", "--max-input-bytes", "12000" }, long_line, 0, true);
        r.deinit(h.a);
    }

    const many_small = try h.a.alloc(u8, 400);
    defer h.a.free(many_small);
    for (0..200) |i| {
        many_small[i * 2] = 'a';
        many_small[i * 2 + 1] = '\n';
    }
    {
        var r = try h.expectCli("stream-total-over-limit", &.{ "--lines", "--format", "json", "--max-input-bytes", "3" }, many_small, 0, true);
        r.deinit(h.a);
    }

    {
        var r = try h.expectCli("embedded-nul", &.{ "--format", "json" }, "a\x00b", 0, true);
        r.deinit(h.a);
    }
    {
        var r = try h.expectCli("invalid-utf8", &.{ "--format", "json" }, "\xff", 1, true);
        defer r.deinit(h.a);
        if (r.stdout.len != 0) return error.UnexpectedStdoutOnInvalidUtf8;
    }
    {
        var r = try h.expectCli("unsupported-scalar", &.{ "--format", "json" }, "\xef\xbf\xbf", 1, true);
        defer r.deinit(h.a);
        if (r.stdout.len != 0) return error.UnexpectedStdoutOnUnsupportedScalar;
    }
    {
        var r = try h.expectCli("line-failure-after-success", flags, "a\n\xff\n", 1, true);
        defer r.deinit(h.a);
        if (std.mem.indexOf(u8, r.stderr, "record 2") == null) return error.MissingRecordNumberOnStreamFailure;
    }
}

fn checkLivePipeAndBrokenPipe(h: *Harness) !void {
    // 1) Live line flush before stdin EOF
    {
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ h.cli_path, "-d", h.dic_dir, "--lines", "--format", "json" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(h.io);

        try child.stdin.?.writeStreamingAll(h.io, "가나\n");

        var out_buf: [1024]u8 = undefined;
        var out_reader = std.Io.File.Reader.initStreaming(child.stdout.?, h.io, &out_buf);
        var line_alloc = std.Io.Writer.Allocating.init(h.a);
        defer line_alloc.deinit();
        _ = try out_reader.interface.streamDelimiterLimit(&line_alloc.writer, '\n', .limited(4096));
        if (std.mem.indexOf(u8, line_alloc.written(), "\"input\":\"가나\"") == null)
            return error.LivePipeNotFlushed;

        child.stdin.?.close(h.io);
        child.stdin = null;

        const term = try child.wait(h.io);
        if (term != .exited or term.exited != 0) return error.LivePipeCleanExitFailed;
        h.passed += 1;
    }

    // 2) BrokenPipe on closed downstream stdout produces quiet nonzero exit
    if (builtin.os.tag != .windows) {
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ h.cli_path, "-d", h.dic_dir, "--text", "가나" },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(h.io);

        child.stdout.?.close(h.io);
        child.stdout = null;

        var err_buf: [1024]u8 = undefined;
        var err_reader = std.Io.File.Reader.initStreaming(child.stderr.?, h.io, &err_buf);
        var err_bytes: std.ArrayList(u8) = .empty;
        defer err_bytes.deinit(h.a);
        try err_reader.interface.appendRemaining(h.a, &err_bytes, .limited(16384));

        const term = try child.wait(h.io);
        const ok_nonzero = switch (term) {
            .exited => |c| c != 0,
            .signal => true,
            else => false,
        };
        if (!ok_nonzero or err_bytes.items.len != 0) return error.BrokenPipeNotQuiet;
        h.passed += 1;
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.debug.print("Usage: cli-contract-test <mecab-ko-zig> <mecab-ko-zig-prepare> <fixture-source-dir>\n", .{});
        std.process.exit(2);
    }

    const cwd = std.Io.Dir.cwd();
    const scratch = try std.fmt.allocPrint(a, ".zig-cache/cli-contract-{d}", .{std.Io.Clock.real.now(io).nanoseconds});
    defer a.free(scratch);
    try cwd.createDirPath(io, scratch);
    defer cwd.deleteTree(io, scratch) catch {};

    const prepared_dic = try std.fs.path.join(a, &.{ scratch, "tiny-prepared" });
    defer a.free(prepared_dic);

    // Prepare tiny dictionary in pure Zig from text source fixtures
    {
        var prep = try runProcess(a, io, &.{ args[2], "--source-dictionary", args[3], "--output", prepared_dic }, "");
        defer prep.deinit(a);
        if (prep.code != 0 or prep.stderr.len != 0) {
            std.debug.print("Failed to prepare tiny source dictionary (exit {d}): {s}\n", .{ prep.code, prep.stderr });
            return error.PrepareSourceDictionaryFailed;
        }
    }
    // Verify overwrite protection
    {
        var dup = try runProcess(a, io, &.{ args[2], "--source-dictionary", args[3], "--output", prepared_dic }, "");
        defer dup.deinit(a);
        if (dup.code != 1) return error.OverwriteProtectionFailed;
    }

    var harness: Harness = .{
        .a = a,
        .io = io,
        .cli_path = args[1],
        .prepare_path = args[2],
        .dic_dir = prepared_dic,
        .passed = 2,
    };

    try checkArguments(&harness);
    try checkFormatsAndUserCsv(&harness, scratch);
    try checkLineStreaming(&harness);
    try checkLivePipeAndBrokenPipe(&harness);
}

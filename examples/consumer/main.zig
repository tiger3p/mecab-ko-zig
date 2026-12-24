// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");
const ko = @import("mecab_ko");

// Example application limits, not library-wide resource guarantees.
const input_limit = 16 * 1024 * 1024;
const file_limit = 512 * 1024 * 1024;

fn load(init: std.process.Init, directory: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(init.gpa, &.{ directory, name });
    defer init.gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(file_limit));
}
const LoadedDictionary = struct {
    raw: []u8,
    value: ko.Dictionary,

    fn deinit(self: *LoadedDictionary, a: std.mem.Allocator) void {
        self.value.deinit();
        a.free(self.raw);
        self.* = undefined;
    }
};

fn dictionary(init: std.process.Init, directory: []const u8, name: []const u8) !LoadedDictionary {
    const bytes = try load(init, directory, name);
    errdefer init.gpa.free(bytes);
    return .{
        .raw = bytes,
        .value = try ko.PreparedDictionary.loadBorrowed(init.gpa, bytes),
    };
}
fn characters(init: std.process.Init, directory: []const u8) !ko.Characters {
    const bytes = try load(init, directory, "char.bin");
    return ko.Characters.initOwned(init.gpa, bytes);
}
fn costs(init: std.process.Init, directory: []const u8, penalties: []const u8) !ko.Costs {
    const bytes = try load(init, directory, "matrix.bin");
    return ko.Costs.initOwned(init.gpa, bytes, penalties);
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

// Each source owner stays at a stable address while borrowed by the model/workers.
// Every source is destroyed on return; only the explicit snapshot escapes.
fn analyzeOwned(init: std.process.Init, directory: []const u8, user_path: ?[]const u8, text: []const u8) !ko.OwnedFilterResult {
    if (text.len > input_limit) return error.ExampleInputTooLarge;
    var system = try dictionary(init, directory, "sys.dic");
    defer system.deinit(init.gpa);
    var unknown = try dictionary(init, directory, "unk.dic");
    defer unknown.deinit(init.gpa);
    var chars = try characters(init, directory);
    defer chars.deinit();
    const config = try load(init, directory, "dicrc");
    defer init.gpa.free(config);
    if (configValue(config, "unk-feature").len != 0) return error.UnsupportedUnknownFeatureOverride;
    var matrix = try costs(init, directory, configValue(config, "left-space-penalty-factor"));
    defer matrix.deinit();
    var user: ?LoadedDictionary = null;
    defer if (user) |*value| value.deinit(init.gpa);
    var users: [1]*const ko.Dictionary = undefined;
    var user_count: usize = 0;
    if (user_path) |path| {
        user = try dictionary(init, "", path);
        if (user) |*value| users[0] = &value.value;
        user_count = 1;
    }
    const group = configValue(config, "max-grouping-size");
    var model = try ko.CandidateModel.initWithAssets(init.gpa, .{
        .system = &system.value,
        .users = users[0..user_count],
        .unknown = &unknown.value,
        .characters = &chars,
        .costs = &matrix,
    }, .{ .max_grouping_size = if (group.len == 0) 0 else try std.fmt.parseInt(usize, group, 10) });
    defer model.deinit();

    // Deliberately scope the request input here to demonstrate snapshot ownership.
    const request = try init.gpa.dupe(u8, text);
    defer init.gpa.free(request);
    var analyzer = ko.Analyzer.init(init.gpa);
    defer analyzer.deinit();
    var structured = ko.StructuredWorker.init(init.gpa);
    defer structured.deinit();
    var filter = ko.FilterWorker.init(init.gpa);
    defer filter.deinit();

    const raw = try analyzer.analyze(&model, request);
    const graph = try structured.build(raw, .mixed);
    _ = try filter.apply(graph, .{ .punctuation = .discard, .reading = .dictionary });
    return filter.snapshot(init.gpa);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or args.len > 4) return error.ExpectedDictionaryDirectoryTextAndOptionalUserDictionary;
    var owned = try analyzeOwned(init, args[1], if (args.len == 4) args[3] else null, args[2]);
    defer owned.deinit();

    // The input, dictionaries, model and all workers above have already been freed.
    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.Writer.init(.stdout(), init.io, &buffer);
    try std.json.Stringify.value(owned.value, .{ .whitespace = .indent_2 }, &output.interface);
    try output.interface.writeByte('\n');
    try output.interface.flush();
}

// SPDX-License-Identifier: BSD-3-Clause
// CLI-only asset ownership. Filesystem policy does not belong to the core library.
const std = @import("std");
const ko = @import("mecab_ko");
pub const MappedAsset = @import("mapped_asset.zig").MappedAsset;

fn load(init: std.process.Init, directory: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(init.gpa, &.{ directory, name });
    defer init.gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(512 * 1024 * 1024));
}

pub fn configValue(config: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |line| {
        const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..equal], " \t"), key))
            return std.mem.trim(u8, line[equal + 1 ..], " \t\r");
    }
    return "";
}

/// Owns assets, never its borrowing Model. Move into the final address before
/// createModel; destroy that Model and all workers before moving/deinitializing.
pub const Assets = struct {
    allocator: std.mem.Allocator,
    system: ko.Dictionary,
    unknown: ko.Dictionary,
    characters: ko.Characters,
    costs: ko.Costs,
    user: ?ko.Dictionary,
    config: []const u8,
    system_mapping: MappedAsset,
    unknown_mapping: MappedAsset,
    matrix_mapping: MappedAsset,
    user_mapping: ?MappedAsset,

    pub fn init(process: std.process.Init, directory: []const u8, user_path: ?[]const u8) !Assets {
        return initWithPolicy(process, directory, user_path, .external);
    }

    /// Installed sys/unk were prepared and fully validated before publication.
    /// The installation owner keeps them unchanged, as with MeCab installations.
    /// Explicit user files continue through the full external validation path.
    pub fn initInstalled(process: std.process.Init, directory: []const u8, user_path: ?[]const u8) !Assets {
        return initWithPolicy(process, directory, user_path, .installation);
    }

    const Source = enum { external, installation };

    fn initWithPolicy(process: std.process.Init, directory: []const u8, user_path: ?[]const u8, source: Source) !Assets {
        const a = process.gpa;
        var system_mapping = try MappedAsset.init(a, process.io, directory, "sys.dic");
        errdefer system_mapping.deinit();
        var system = try loadDictionary(a, system_mapping.bytes(), source);
        errdefer system.deinit();
        try system_mapping.retainDictionary(&system);
        var unknown_mapping = try MappedAsset.init(a, process.io, directory, "unk.dic");
        errdefer unknown_mapping.deinit();
        var unknown = try loadDictionary(a, unknown_mapping.bytes(), source);
        errdefer unknown.deinit();
        try unknown_mapping.retainDictionary(&unknown);
        const character_bytes = try load(process, directory, "char.bin");
        var characters = try ko.Characters.initOwned(a, character_bytes);
        errdefer characters.deinit();
        var matrix_mapping = try MappedAsset.init(a, process.io, directory, "matrix.bin");
        errdefer matrix_mapping.deinit();
        const config = try load(process, directory, "dicrc");
        errdefer a.free(config);
        if (configValue(config, "unk-feature").len != 0) return error.UnsupportedUnknownFeatureOverride;
        var costs = try ko.Costs.initBorrowed(a, matrix_mapping.bytes(), configValue(config, "left-space-penalty-factor"));
        errdefer costs.deinit();
        var user_mapping: ?MappedAsset = if (user_path) |path| try MappedAsset.init(a, process.io, "", path) else null;
        errdefer if (user_mapping) |*mapping| mapping.deinit();
        const user = if (user_mapping) |*mapping| blk: {
            var result = try ko.PreparedDictionary.loadBorrowed(a, mapping.bytes());
            errdefer result.deinit();
            try mapping.retainDictionary(&result);
            break :blk result;
        } else null;
        return .{
            .allocator = a,
            .system = system,
            .unknown = unknown,
            .characters = characters,
            .costs = costs,
            .user = user,
            .config = config,
            .system_mapping = system_mapping,
            .unknown_mapping = unknown_mapping,
            .matrix_mapping = matrix_mapping,
            .user_mapping = user_mapping,
        };
    }

    pub fn createModel(self: *const Assets, grouping_size: usize) !ko.CandidateModel {
        var users: [1]*const ko.Dictionary = undefined;
        if (self.user) |*user| users[0] = user;
        const count: usize = if (self.user != null) 1 else 0;
        return ko.CandidateModel.initWithAssets(self.allocator, .{
            .system = &self.system,
            .users = users[0..count],
            .unknown = &self.unknown,
            .characters = &self.characters,
            .costs = &self.costs,
        }, .{ .max_grouping_size = grouping_size });
    }

    pub fn configuredGroupingSize(self: *const Assets) !usize {
        const value = configValue(self.config, "max-grouping-size");
        return if (value.len == 0) 0 else try std.fmt.parseInt(usize, value, 10);
    }

    pub fn deinit(self: *Assets) void {
        if (self.user) |*user| user.deinit();
        self.costs.deinit();
        self.allocator.free(self.config);
        self.characters.deinit();
        self.unknown.deinit();
        self.system.deinit();
        if (self.user_mapping) |*mapping| mapping.deinit();
        self.matrix_mapping.deinit();
        self.unknown_mapping.deinit();
        self.system_mapping.deinit();
        self.* = undefined;
    }
};

fn loadDictionary(a: std.mem.Allocator, bytes: []const u8, source: Assets.Source) !ko.Dictionary {
    return if (source == .installation and ko.PreparedDictionary.isPrepared(bytes)) ko.PreparedDictionary.initMappedTrustedBorrowed(a, bytes) else ko.PreparedDictionary.loadBorrowed(a, bytes);
}

test "configuration preserves first match, whitespace and missing values" {
    const text = "ignored\n key \t= first \t\r\nkey=second\nempty=\n";
    try std.testing.expectEqualStrings("first", configValue(text, "key"));
    try std.testing.expectEqualStrings("", configValue(text, "empty"));
    try std.testing.expectEqualStrings("", configValue(text, "absent"));
}

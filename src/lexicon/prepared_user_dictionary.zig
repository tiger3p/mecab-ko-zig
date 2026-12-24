// SPDX-License-Identifier: BSD-3-Clause
// Immutable prepared user dictionary supporting owned bytes, borrowed mappings, and legacy .dic files.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Dictionary = @import("dictionary.zig").Dictionary;
const PreparedDictionary = @import("prepared_dictionary.zig");

pub const PreparedUserDictionary = struct {
    allocator: Allocator,
    owned_storage: ?[]align(8) u8 = null,
    dictionary: Dictionary,

    /// Validates and loads a native MKZFST01 v1/v2 or legacy MeCab user .dic into independent aligned storage.
    pub fn load(allocator: Allocator, bytes: []const u8) !PreparedUserDictionary {
        const storage = try allocator.alignedAlloc(u8, .@"8", bytes.len);
        errdefer allocator.free(storage);
        @memcpy(storage, bytes);
        var dict = try PreparedDictionary.loadBorrowed(allocator, storage);
        errdefer dict.deinit();
        if (dict.kind != .user) return error.WrongDictionaryKind;
        return .{ .allocator = allocator, .owned_storage = storage, .dictionary = dict };
    }

    /// Validates external immutable bytes (such as a read-only mmap) without copying feature/FST pages.
    pub fn loadBorrowed(allocator: Allocator, bytes: []const u8) !PreparedUserDictionary {
        var dict = try PreparedDictionary.loadBorrowed(allocator, bytes);
        errdefer dict.deinit();
        if (dict.kind != .user) return error.WrongDictionaryKind;
        return .{ .allocator = allocator, .owned_storage = null, .dictionary = dict };
    }

    /// Zero-copy view over pre-validated, immutable, 8-byte aligned MKZFST01 v2 storage.
    pub fn loadMappedTrustedBorrowed(allocator: Allocator, bytes: []const u8) !PreparedUserDictionary {
        var dict = try PreparedDictionary.initMappedTrustedBorrowed(allocator, bytes);
        errdefer dict.deinit();
        if (dict.kind != .user) return error.WrongDictionaryKind;
        return .{ .allocator = allocator, .owned_storage = null, .dictionary = dict };
    }

    /// Verifies dictionary kind and left/right context ID dimension compatibility with a system dictionary.
    pub fn validate(self: *const PreparedUserDictionary, system: *const Dictionary) !void {
        if (system.kind != .system or self.dictionary.kind != .user) return error.WrongDictionaryKind;
        if (!system.compatible(&self.dictionary)) return error.IncompatibleAssets;
    }

    pub fn ptr(self: *const PreparedUserDictionary) *const Dictionary {
        return &self.dictionary;
    }

    pub fn deinit(self: *PreparedUserDictionary) void {
        self.dictionary.deinit();
        if (self.owned_storage) |buf| self.allocator.free(buf);
        self.* = undefined;
    }
};

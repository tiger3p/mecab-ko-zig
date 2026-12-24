// SPDX-License-Identifier: BSD-3-Clause
// Optional request-boundary snapshot manager for zero-downtime user dictionary hot-swap.
// Keeps the core Analyzer and CandidateModel hot path completely untouched.
const std = @import("std");
const Allocator = std.mem.Allocator;
const candidates = @import("candidates.zig");
const CandidateModel = candidates.Model;
const Dictionary = @import("../lexicon/dictionary.zig").Dictionary;
const Characters = @import("../lexicon/characters.zig").Characters;
const Costs = @import("../lexicon/costs.zig").Costs;
const PreparedUserDictionary = @import("../lexicon/user_dictionary.zig").PreparedUserDictionary;

/// Shared immutable base resources borrowed across all snapshots and tenants.
pub const SharedAssets = struct {
    system: *const Dictionary,
    unknown: *const Dictionary,
    characters: *const Characters,
    costs: *const Costs,
};

/// Optional external resource finalizer invoked when a retired snapshot's last reader exits.
pub const CleanupHook = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque) void,

    pub fn run(self: CleanupHook) void {
        self.callback(self.context);
    }
};

/// One user dictionary slot in a snapshot. Owned variants transfer ownership on entry
/// to init/replace and are always deinitialized on either failure or snapshot retirement.
pub const UserLayer = union(enum) {
    borrowed: *const Dictionary,
    owned_dictionary: Dictionary,
    owned_prepared: PreparedUserDictionary,

    fn deinitOwned(self: *UserLayer) void {
        switch (self.*) {
            .borrowed => {},
            .owned_dictionary => |*d| d.deinit(),
            .owned_prepared => |*p| p.deinit(),
        }
    }

    fn dictionaryPtr(self: *const UserLayer) *const Dictionary {
        return switch (self.*) {
            .borrowed => |ptr| ptr,
            .owned_dictionary => |*d| d,
            .owned_prepared => |*p| p.ptr(),
        };
    }
};

pub const SnapshotConfig = struct {
    layers: []const UserLayer = &.{},
    cleanup: ?CleanupHook = null,
};

const Snapshot = struct {
    allocator: Allocator,
    generation: u64,
    ref_count: std.atomic.Value(usize),
    owned_layers: []UserLayer,
    model: CandidateModel,
    cleanup: ?CleanupHook,

    fn create(
        allocator: Allocator,
        shared: SharedAssets,
        options: CandidateModel.Options,
        generation: u64,
        config: SnapshotConfig,
    ) !*Snapshot {
        var copied = false;
        errdefer if (!copied) cleanupRejectedConfig(config);
        const layers_copy = try allocator.dupe(UserLayer, config.layers);
        copied = true;
        errdefer {
            for (layers_copy) |*layer| layer.deinitOwned();
            if (config.cleanup) |hook| hook.run();
            allocator.free(layers_copy);
        }

        const user_ptrs = try allocator.alloc(*const Dictionary, layers_copy.len);
        defer allocator.free(user_ptrs);
        for (layers_copy, user_ptrs) |*layer, *slot| slot.* = layer.dictionaryPtr();

        var model = try CandidateModel.initWithAssets(allocator, .{
            .system = shared.system,
            .users = user_ptrs,
            .unknown = shared.unknown,
            .characters = shared.characters,
            .costs = shared.costs,
        }, options);
        errdefer model.deinit();

        const snap = try allocator.create(Snapshot);
        snap.* = .{
            .allocator = allocator,
            .generation = generation,
            .ref_count = .init(1),
            .owned_layers = layers_copy,
            .model = model,
            .cleanup = config.cleanup,
        };
        return snap;
    }

    fn releaseRef(self: *Snapshot) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.destroy();
        }
    }

    fn destroy(self: *Snapshot) void {
        const a = self.allocator;
        self.model.deinit();
        for (self.owned_layers) |*layer| layer.deinitOwned();
        a.free(self.owned_layers);
        if (self.cleanup) |hook| hook.run();
        a.destroy(self);
    }
};

/// RAII lease keeping one immutable CandidateModel generation alive for a request.
/// Keep this lease alive until all borrowed Analysis/feature views are consumed or snapshotted.
pub const Lease = struct {
    snapshot: ?*Snapshot,

    pub fn model(self: *const Lease) *const CandidateModel {
        return &self.snapshot.?.model;
    }

    pub fn generation(self: *const Lease) u64 {
        return self.snapshot.?.generation;
    }

    pub fn release(self: *Lease) void {
        if (self.snapshot) |snap| {
            self.snapshot = null;
            snap.releaseRef();
        }
    }
};

fn lockSpin(mutex: *std.atomic.Mutex) void {
    var spins: usize = 0;
    while (!mutex.tryLock()) {
        spins += 1;
        if (spins < 64) {
            std.atomic.spinLoopHint();
        } else {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
    }
}

/// Thread-safe snapshot publisher for zero-downtime runtime user dictionary replacement.
pub const RuntimeModel = struct {
    allocator: Allocator,
    shared: SharedAssets,
    options: CandidateModel.Options,
    slot_lock: std.atomic.Mutex = .unlocked,
    replace_lock: std.atomic.Mutex = .unlocked,
    active: *Snapshot,
    generation_counter: std.atomic.Value(u64),

    pub fn init(
        allocator: Allocator,
        shared: SharedAssets,
        config: SnapshotConfig,
        options: CandidateModel.Options,
    ) !RuntimeModel {
        const initial = try Snapshot.create(allocator, shared, options, 1, config);
        return .{
            .allocator = allocator,
            .shared = shared,
            .options = options,
            .active = initial,
            .generation_counter = .init(1),
        };
    }

    pub fn deinit(self: *RuntimeModel) void {
        lockSpin(&self.replace_lock);
        lockSpin(&self.slot_lock);
        const current = self.active;
        self.slot_lock.unlock();
        self.replace_lock.unlock();
        current.releaseRef();
        self.* = undefined;
    }

    /// Acquires the current immutable model generation in ~10ns; analysis runs lock-free.
    pub fn acquire(self: *RuntimeModel) Lease {
        lockSpin(&self.slot_lock);
        const snap = self.active;
        _ = snap.ref_count.fetchAdd(1, .acquire);
        self.slot_lock.unlock();
        return .{ .snapshot = snap };
    }

    pub fn release(_: *RuntimeModel, lease: *Lease) void {
        lease.release();
    }

    pub fn currentGeneration(self: *const RuntimeModel) u64 {
        return self.generation_counter.load(.acquire);
    }

    /// Builds and validates a new snapshot without blocking active readers, then publishes it.
    /// Consumes any owned UserLayer inputs on both success and failure.
    pub fn replace(self: *RuntimeModel, config: SnapshotConfig) !u64 {
        const outcome = blk: {
            lockSpin(&self.replace_lock);
            defer self.replace_lock.unlock();
            break :blk try self.publishLocked(null, config);
        };
        outcome.retired.releaseRef();
        return outcome.generation;
    }

    /// Optimistic replacement: fails with error.GenerationMismatch if active generation differs.
    /// Consumes any owned UserLayer inputs on both success and failure.
    pub fn replaceIfGeneration(self: *RuntimeModel, expected_generation: u64, config: SnapshotConfig) !u64 {
        const outcome = blk: {
            lockSpin(&self.replace_lock);
            defer self.replace_lock.unlock();
            break :blk try self.publishLocked(expected_generation, config);
        };
        outcome.retired.releaseRef();
        return outcome.generation;
    }

    pub fn replaceDictionary(self: *RuntimeModel, user_dict: Dictionary) !u64 {
        const layers = [1]UserLayer{.{ .owned_dictionary = user_dict }};
        return self.replace(.{ .layers = &layers });
    }

    pub fn replacePrepared(self: *RuntimeModel, prepared: PreparedUserDictionary) !u64 {
        const layers = [1]UserLayer{.{ .owned_prepared = prepared }};
        return self.replace(.{ .layers = &layers });
    }

    pub fn replaceBorrowed(self: *RuntimeModel, users: []const *const Dictionary) !u64 {
        const layers = try self.allocator.alloc(UserLayer, users.len);
        defer self.allocator.free(layers);
        for (users, layers) |u, *dst| dst.* = .{ .borrowed = u };
        return self.replace(.{ .layers = layers });
    }

    const PublishOutcome = struct { generation: u64, retired: *Snapshot };

    fn publishLocked(self: *RuntimeModel, expected: ?u64, config: SnapshotConfig) !PublishOutcome {
        const cur_gen = self.generation_counter.load(.acquire);
        if (expected) |exp| {
            if (cur_gen != exp) {
                cleanupRejectedConfig(config);
                return error.GenerationMismatch;
            }
        }
        const next_gen = cur_gen + 1;
        const next_snap = try Snapshot.create(self.allocator, self.shared, self.options, next_gen, config);

        lockSpin(&self.slot_lock);
        const old_snap = self.active;
        self.active = next_snap;
        self.generation_counter.store(next_gen, .release);
        self.slot_lock.unlock();

        return .{ .generation = next_gen, .retired = old_snap };
    }
};

fn cleanupRejectedConfig(config: SnapshotConfig) void {
    for (config.layers) |layer| {
        var mutable = layer;
        mutable.deinitOwned();
    }
    if (config.cleanup) |hook| hook.run();
}

//! The animation system's own models (docs/RENDERING.md → "Animation" →
//! "The simulation's models"): what the TICK needs to know about a clip —
//! its length for a blend tree's cycle, its root's travel for root motion,
//! its joints for foot IK — without reaching into the renderer's GPU cache.
//!
//! The same precedent as the physics layer's collision meshes
//! (`physics/mesh_shapes.zig`): a per-session cache by path, loaded on first
//! use through the same `gltf.loadFile` and the same import sidecar the
//! renderer's `AssetCache` applies, so the simulation and the picture read
//! one model. A file that will not load is warned about once and remembered;
//! `invalidate` (the session's hot-reload hook) forgets one path.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const import_settings = @import("../assets/import_settings.zig");
const kept_clips = @import("kept_clips.zig");
const states_file = @import("states_file.zig");
const body_cache = @import("../physics/body_cache.zig");
const log = @import("../util/log.zig").scoped(.animation);

const Allocator = std.mem.Allocator;

/// One loaded file: the model and the matrix its import sidecar puts between
/// the file's own space and the entity (scale, up axis) — what a skinned
/// primitive's `transform` holds after `applyImport`.
pub const Entry = struct {
    model: gltf.Model,
    import_root: math.Mat,
};

pub const Library = struct {
    allocator: Allocator,
    /// The project the paths are relative to; empty loads nothing.
    root: []const u8 = "",
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Paths that failed, so a bad file warns once and not sixty times a second.
    failed: std.StringHashMapUnmanaged(void) = .empty,
    /// Scratch the animation tick evaluates poses in, reset (keeping its
    /// memory) every tick — a steady frame allocates nothing.
    scratch: std.heap.ArenaAllocator,
    /// The animation state machines characters name (`states_file.zig`).
    machines: states_file.Cache = .{},
    /// The physics bodies characters fall with (`physics/body_cache.zig`).
    bodies: body_cache.Cache = .{},
    /// Moves on whenever a body is forgotten: whoever built something from one
    /// builds it again.
    bodies_revision: u32 = 0,
    /// Moves on with every tick of the animation: what was read off a pose
    /// holds until then.
    ticks: u32 = 0,
    /// A cached surface must never borrow a freed model, even at a reused address.
    asset_revision: u64 = 0,

    pub fn init(allocator: Allocator) Library {
        return .{ .allocator = allocator, .scratch = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Library) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.failed.deinit(self.allocator);
        self.machines.deinit(self.allocator);
        self.bodies.deinit(self.allocator);
        if (self.root.len != 0) self.allocator.free(self.root);
        self.scratch.deinit();
    }

    /// Point the library at a project (copies the path) and forget every model.
    pub fn setRoot(self: *Library, root: []const u8) void {
        self.clear();
        if (self.root.len != 0) self.allocator.free(self.root);
        self.root = self.allocator.dupe(u8, root) catch "";
    }

    /// Forget every model and every failure.
    pub fn clear(self: *Library) void {
        self.asset_revision +%= 1;
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.model.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.entries.clearRetainingCapacity();
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| self.allocator.free(key.*);
        self.failed.clearRetainingCapacity();
        self.machines.clear(self.allocator);
        self.bodies.clear(self.allocator);
        self.bodies_revision +%= 1;
    }

    /// A file under `assets/` changed on disk: load it afresh next time.
    pub fn invalidate(self: *Library, path: []const u8) void {
        self.asset_revision +%= 1;
        self.forget(path);
        self.machines.invalidate(self.allocator, path);
        self.forgetBorrowers(path);
        // How a model is read, and the clips a file beside it gives it: the
        // model is what changed.
        if (import_settings.assetOfSidecar(path) orelse kept_clips.modelOf(path)) |model| {
            self.forget(model);
            self.forgetBorrowers(model);
        }
    }

    /// Forget every model that borrows clips from the one at `path`.
    fn forgetBorrowers(self: *Library, path: []const u8) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            if (!kept_clips.borrowsFrom(&entry.value_ptr.*.model, path)) continue;
            self.forget(entry.key_ptr.*);
            // The map has changed under the iterator.
            entries = self.entries.iterator();
        }
    }

    fn forget(self: *Library, path: []const u8) void {
        if (self.failed.fetchRemove(path)) |removed| self.allocator.free(removed.key);
        if (self.bodies.invalidate(self.allocator, path)) self.bodies_revision +%= 1;
        // Last: `path` may be the key that goes.
        if (self.entries.fetchRemove(path)) |removed| {
            removed.value.model.deinit();
            self.allocator.destroy(removed.value);
            self.allocator.free(removed.key);
        }
    }

    /// The model a `MeshRenderer.mesh` names (`assets/walker.glb`, a `#Node`
    /// selector ignored), loaded the first time; null when it cannot be had.
    pub fn get(self: *Library, mesh: []const u8) ?*const Entry {
        const path = asset_path.parseRef(mesh).path;
        if (self.entries.get(path)) |entry| return entry;
        if (self.failed.contains(path)) return null;
        const entry = self.load(path) catch |err| {
            if (err != error.NoProject) log.warn("{s}: not loaded for animation ({s})", .{ path, @errorName(err) });
            self.noteFailure(path);
            return null;
        };
        const key = self.allocator.dupe(u8, path) catch {
            entry.model.deinit();
            self.allocator.destroy(entry);
            return null;
        };
        self.entries.put(self.allocator, key, entry) catch {
            self.allocator.free(key);
            entry.model.deinit();
            self.allocator.destroy(entry);
            return null;
        };
        return entry;
    }

    /// The animation state machine file at `path` (`AnimationStates.machine`),
    /// read the first time; null when it cannot be had.
    pub fn machine(self: *Library, path: []const u8) ?*const states_file.Machine {
        return self.machines.get(self.allocator, self.root, path);
    }

    /// The physics body of the model `mesh` names: from `file`, or (empty) the
    /// file beside the model, or fitted to it; null when it has no skeleton.
    pub fn body(self: *Library, mesh: []const u8, file: []const u8) ?*const body_cache.Entry {
        const entry = self.get(mesh) orelse return null;
        return self.bodies.get(self.allocator, self.root, mesh, file, &entry.model, entry.import_root);
    }

    /// Scratch memory for this tick (see `scratch`).
    pub fn frameAllocator(self: *Library) Allocator {
        return self.scratch.allocator();
    }

    /// Drop this tick's scratch, keeping the memory for the next.
    pub fn endFrame(self: *Library) void {
        self.ticks +%= 1;
        _ = self.scratch.reset(.retain_capacity);
    }

    fn noteFailure(self: *Library, path: []const u8) void {
        const key = self.allocator.dupe(u8, path) catch return;
        self.failed.put(self.allocator, key, {}) catch self.allocator.free(key);
    }

    const LoadError = error{ NoProject, OutsideProject, OutOfMemory } || gltf.LoadFileError;

    fn load(self: *Library, path: []const u8) LoadError!*Entry {
        if (self.root.len == 0) return error.NoProject;
        if (asset_path.escapesProject(path)) return error.OutsideProject;
        const absolute = try std.fs.path.join(self.allocator, &.{ self.root, path });
        defer self.allocator.free(absolute);
        var model = try gltf.loadFile(self.allocator, absolute, null);
        errdefer model.deinit();
        try model.applyImport(import_settings.readAbsolute(self.allocator, absolute).modelImport());
        try kept_clips.addTo(.disk, self.allocator, absolute, path, &model);
        const entry = try self.allocator.create(Entry);
        entry.* = .{ .model = model, .import_root = model.import_root };
        return entry;
    }
};

test {
    _ = @import("library_tests.zig");
}

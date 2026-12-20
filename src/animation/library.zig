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
const states_file = @import("states_file.zig");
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

    pub fn init(allocator: Allocator) Library {
        return .{ .allocator = allocator, .scratch = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Library) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.failed.deinit(self.allocator);
        self.machines.deinit(self.allocator);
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
    }

    /// A file under `assets/` changed on disk: load it afresh next time.
    pub fn invalidate(self: *Library, path: []const u8) void {
        if (self.entries.fetchRemove(path)) |removed| {
            self.allocator.free(removed.key);
            removed.value.model.deinit();
            self.allocator.destroy(removed.value);
        }
        if (self.failed.fetchRemove(path)) |removed| self.allocator.free(removed.key);
        self.machines.invalidate(self.allocator, path);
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

    /// Scratch memory for this tick (see `scratch`).
    pub fn frameAllocator(self: *Library) Allocator {
        return self.scratch.allocator();
    }

    /// Drop this tick's scratch, keeping the memory for the next.
    pub fn endFrame(self: *Library) void {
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
        const options = import_settings.readAbsolute(self.allocator, absolute).modelImport();
        try model.applyImport(options);
        const entry = try self.allocator.create(Entry);
        entry.* = .{ .model = model, .import_root = if (options.isNone()) math.identity() else options.rootMatrix() };
        return entry;
    }
};

test {
    _ = @import("library_tests.zig");
}

//! **Collision geometry out of a glTF file.**
//!
//! A `Collider` with `shape: mesh` or `shape: convex` names an asset instead of
//! numbers, and this is what turns that name into points and triangles the
//! solver can use: load the file once, keep the positions and indices, hand
//! them out by path.
//!
//! Three decisions worth knowing:
//!
//! - **The cache is per physics world and per path** (with the `#Node`
//!   selector, so `level.glb#Floor` and `level.glb#Roof` are different
//!   entries). A scene with two hundred rocks made from one file parses that
//!   file once; `reset` keeps the cache, because Stop does not change what is
//!   on disk.
//! - **Positions are baked into the file's own world space**, exactly like the
//!   renderer does it (`Primitive.transform`, through `gltf.placePoint`), so a
//!   collider matches what you see even when the artist parented the mesh
//!   under an offset node — and the file's import sidecar (`scale`,
//!   `up_axis`, `merge`; docs/ASSETS.md → "Import settings") is applied by the
//!   same `Model.applyImport` the renderer's cache calls, so a model made ten
//!   times smaller collides ten times smaller.
//! - **A failure is one warning and a box**, never a crash and never a silent
//!   hole in the floor: a missing file, an empty mesh or a world with no
//!   project directory all fall back to the collider's `size`, and the message
//!   names the path.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const import_settings = @import("../assets/import_settings.zig");
const log = @import("../util/log.zig").scoped(.physics);

/// Most triangles one collision mesh may carry. Past this the shape costs more
/// to build than the level costs to draw, and the author wants a proxy mesh.
pub const max_triangles: usize = 200_000;

/// The points and triangles of one mesh, in the file's own world space.
pub const Geometry = struct {
    /// `[x, y, z]` per vertex, tightly packed — the layout Jolt takes.
    positions: []const [3]f32,
    /// Triangle indices into `positions`.
    indices: []const u32,
};

/// A per-world cache of loaded collision geometry.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    /// The project the paths are relative to; empty means "no project", and
    /// every lookup then fails with one warning.
    root: []const u8 = "",
    entries: std.StringHashMapUnmanaged(Geometry) = .empty,
    /// Paths already warned about, so a bad collider logs once and not sixty
    /// times a second.
    failed: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cache) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.positions);
            self.allocator.free(entry.value_ptr.indices);
        }
        self.entries.deinit(self.allocator);
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| self.allocator.free(key.*);
        self.failed.deinit(self.allocator);
        if (self.root.len != 0) self.allocator.free(self.root);
    }

    /// Point the cache at a project. Copies the path.
    pub fn setRoot(self: *Cache, root: []const u8) void {
        if (self.root.len != 0) self.allocator.free(self.root);
        self.root = self.allocator.dupe(u8, root) catch "";
    }

    /// The geometry for `spec` (`assets/rock.glb`, or `assets/level.glb#Floor`),
    /// loading it the first time. Null when it cannot be had — one warning, then
    /// silence for that path.
    pub fn get(self: *Cache, spec: []const u8) ?*const Geometry {
        if (spec.len == 0) return null;
        if (self.entries.getPtr(spec)) |found| return found;
        if (self.failed.contains(spec)) return null;
        const loaded = self.load(spec) catch |err| {
            self.noteFailure(spec, @errorName(err));
            return null;
        };
        const key = self.allocator.dupe(u8, spec) catch {
            self.allocator.free(loaded.positions);
            self.allocator.free(loaded.indices);
            return null;
        };
        self.entries.put(self.allocator, key, loaded) catch {
            self.allocator.free(key);
            self.allocator.free(loaded.positions);
            self.allocator.free(loaded.indices);
            return null;
        };
        return self.entries.getPtr(spec);
    }

    /// Forget everything built from the file `path` names — every `#Node`
    /// entry of it, and a failure remembered for it — so the next collider
    /// that names it loads it again. A sidecar path (`x.glb.import.json`)
    /// drops the file it describes. What `Session.onAssetChanged` reaches
    /// through `PhysicsWorld.invalidateAsset`.
    pub fn invalidate(self: *Cache, path: []const u8) void {
        const described = import_settings.assetOfSidecar(path) orelse path;
        var target_buffer: [asset_path.max_path_len]u8 = undefined;
        const target = asset_path.normalize(&target_buffer, described) orelse return;
        dropMatching(self.allocator, &self.entries, target, true);
        dropMatching(self.allocator, &self.failed, target, false);
    }

    /// Remove every key of `map` whose file (the part before `#`) is `target`.
    fn dropMatching(allocator: std.mem.Allocator, map: anytype, target: []const u8, comptime owns_geometry: bool) void {
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(allocator);
        var keys = map.keyIterator();
        while (keys.next()) |key| {
            var buffer: [asset_path.max_path_len]u8 = undefined;
            const file = asset_path.normalize(&buffer, asset_path.parseRef(key.*).path) orelse continue;
            if (!std.mem.eql(u8, file, target)) continue;
            doomed.append(allocator, key.*) catch return;
        }
        for (doomed.items) |key| {
            const removed = map.fetchRemove(key) orelse continue;
            if (owns_geometry) {
                allocator.free(removed.value.positions);
                allocator.free(removed.value.indices);
            }
            allocator.free(removed.key);
        }
    }

    fn noteFailure(self: *Cache, spec: []const u8, reason: []const u8) void {
        log.warn("collider mesh \"{s}\" could not be used ({s}); falling back to a box", .{ spec, reason });
        const key = self.allocator.dupe(u8, spec) catch return;
        self.failed.put(self.allocator, key, {}) catch self.allocator.free(key);
    }

    const LoadError = error{ NoProject, OutOfMemory, ReadFailed, EmptyMesh, TooManyTriangles, PathEscapesProject } || gltf.Error;

    fn load(self: *Cache, spec: []const u8) LoadError!Geometry {
        if (self.root.len == 0) return error.NoProject;
        const split = asset_path.parseRef(spec);
        // A path a scene file wrote: it stays in the project or is not read.
        const full = (try asset_path.joinUnder(self.allocator, self.root, split.path)) orelse return error.PathEscapesProject;
        defer self.allocator.free(full);

        var model = gltf.loadFile(self.allocator, full, null) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            else => |other| return other,
        };
        defer model.deinit();
        // The file's own import sidecar, exactly as the renderer's cache
        // applies it: what is drawn and what collides are one shape.
        try model.applyImport(import_settings.readAbsolute(self.allocator, full).modelImport());

        var positions: std.ArrayList([3]f32) = .empty;
        errdefer positions.deinit(self.allocator);
        var indices: std.ArrayList(u32) = .empty;
        errdefer indices.deinit(self.allocator);

        for (model.primitives) |primitive| {
            if (split.fragment) |wanted| {
                if (!std.mem.eql(u8, primitive.name, wanted)) continue;
            }
            const base: u32 = @intCast(positions.items.len);
            for (primitive.mesh.vertices) |vertex| {
                // The node's own transform, so a collider lines up with the
                // mesh the renderer draws from the same file.
                const point = gltf.placePoint(primitive.transform, .{ vertex.px, vertex.py, vertex.pz });
                try positions.append(self.allocator, point);
            }
            for (primitive.mesh.indices) |index| {
                try indices.append(self.allocator, base + index);
            }
            if (indices.items.len / 3 > max_triangles) return error.TooManyTriangles;
        }
        if (positions.items.len == 0 or indices.items.len < 3) return error.EmptyMesh;
        return .{
            .positions = try positions.toOwnedSlice(self.allocator),
            .indices = try indices.toOwnedSlice(self.allocator),
        };
    }
};

test {
    _ = @import("mesh_shapes_tests.zig");
}

test "an empty cache answers nothing and never allocates a path twice" {
    var cache = Cache.init(std.testing.allocator);
    defer cache.deinit();
    try std.testing.expect(cache.get("") == null);
    // No project: one warning, then remembered as failed.
    try std.testing.expect(cache.get("assets/rock.glb") == null);
    try std.testing.expect(cache.get("assets/rock.glb") == null);
    try std.testing.expectEqual(@as(usize, 1), cache.failed.count());
}

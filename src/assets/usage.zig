//! Who uses an asset (docs/ASSETS.md → "Where-used"). One pass over the files
//! that can name a path — every `scenes/**.json`, every `prefabs/**.json`, every
//! `assets/materials/**.json`, `project.json` and every `scripts/**.lua` —
//! producing a count per canonical asset path.
//!
//! The scene and material walk is **generic**: it parses the JSON and compares
//! every string value, so it finds `MeshRenderer.mesh`, `MeshRenderer.material`,
//! the four `Material` texture slots, `Sprite.texture`, `Tilemap.tileset`,
//! `Tilemap.map`, `AudioSource.clip` and any component added after this file was
//! written, with no list of field names to keep in step. A Lua script is
//! scanned as text instead — a script that mentions the path in a string counts
//! as a user, which is the answer that keeps `zigame asset rm` from deleting a
//! sound the game plays.
//!
//! Core layer: `project/` and `std.json` only.
const std = @import("std");
const project_mod = @import("../project/project.zig");
const asset_path = @import("asset_path.zig");
const import_settings = @import("import_settings.zig");
const manifest_mod = @import("../project/manifest.zig");
const gltf = @import("gltf.zig");

const Allocator = std.mem.Allocator;

/// Directory scene files live in.
pub const scenes_dir = "scenes";
/// Directory prefab files live in (docs/PROJECT_FORMAT.md → "Prefabs").
pub const prefabs_dir = "prefabs";
/// Directory reusable material files live in (docs/ASSETS.md → "Materials as files").
pub const materials_dir = "assets/materials";
/// Directory Lua behaviour lives in.
pub const scripts_dir = "scripts";

/// Largest text file the scan reads (a scene, a material, a script).
pub const max_scan_bytes: usize = 8 * 1024 * 1024;

/// How deep the JSON walk goes before it gives up. A scene is three or four
/// levels; anything deeper is not a reference, it is a loop someone wrote.
pub const max_depth: u32 = 24;

/// Canonical asset path -> how many files name it. Keys are owned.
pub const ReferenceIndex = struct {
    allocator: Allocator,
    counts: std.StringHashMapUnmanaged(u32) = .empty,

    /// Scan the project. A file that cannot be read or parsed simply
    /// contributes nothing: an index is an answer about what IS referenced,
    /// never a validator (that is `zigame check`).
    pub fn build(allocator: Allocator, project: *const project_mod.Project) error{OutOfMemory}!ReferenceIndex {
        var index = ReferenceIndex{ .allocator = allocator };
        errdefer index.deinit();
        try index.scanJsonDir(project, scenes_dir);
        // A prefab names meshes, textures and sounds exactly like a scene
        // does, and an asset only a prefab uses is still in use.
        try index.scanJsonDir(project, prefabs_dir);
        try index.scanJsonDir(project, materials_dir);
        try index.scanJsonFile(project, manifest_mod.file_name);
        try index.scanTextDir(project, scripts_dir);
        // A model's own buffers and textures are used by the model: a kit's
        // `Textures/colormap.png` is named by every GLB of the kit and by no
        // scene, and called unused it would be the first thing deleted.
        try index.scanModels(project);
        return index;
    }

    /// The external files every `.gltf` and `.glb` under `assets/` names, each
    /// counted once per model that names it — read from the model's JSON (a
    /// GLB's first chunk), through `gltf.externalPath`, so a URI that climbs
    /// out of the model's folder counts nothing.
    fn scanModels(self: *ReferenceIndex, project: *const project_mod.Project) error{OutOfMemory}!void {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try listFiles(self.allocator, project, asset_path.assets_dir, "", &names);
        for (names.items) |name| {
            if (asset_path.kindOf(name) != .gltf) continue;
            const json = (try modelJson(self.allocator, project, name)) orelse continue;
            defer self.allocator.free(json);
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer {
                var keys = seen.keyIterator();
                while (keys.next()) |key| self.allocator.free(key.*);
                seen.deinit(self.allocator);
            }
            inline for (.{ "buffers", "images" }) |list_name| {
                const list = parsed.value.object.get(list_name) orelse std.json.Value{ .null = {} };
                if (list == .array) {
                    for (list.array.items) |item| {
                        if (item != .object) continue;
                        const uri = item.object.get("uri") orelse continue;
                        if (uri != .string or std.mem.startsWith(u8, uri.string, "data:")) continue;
                        try self.noteModelFile(name, uri.string, &seen);
                    }
                }
            }
        }
    }

    fn noteModelFile(self: *ReferenceIndex, model: []const u8, uri: []const u8, seen: *std.StringHashMapUnmanaged(void)) error{OutOfMemory}!void {
        const external = try gltf.externalPath(self.allocator, uri);
        const relative = switch (external) {
            .path => |path| path,
            .refused => return,
        };
        defer self.allocator.free(relative);
        const folder = std.fs.path.dirnamePosix(model) orelse asset_path.assets_dir;
        const joined = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ folder, relative });
        // A model naming one file twice is one user of it.
        const entry = try seen.getOrPut(self.allocator, joined);
        if (entry.found_existing) {
            self.allocator.free(joined);
            return;
        }
        try self.note(joined);
    }

    pub fn deinit(self: *ReferenceIndex) void {
        var keys = self.counts.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.counts.deinit(self.allocator);
        self.* = undefined;
    }

    /// How many files name `path` (any spelling: the `assets/` prefix may be
    /// missing, separators may be back slashes, a `#Node` selector is ignored).
    pub fn get(self: *const ReferenceIndex, path: []const u8) u32 {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, path) orelse return 0;
        return self.counts.get(canonical) orelse 0;
    }

    fn note(self: *ReferenceIndex, path: []const u8) error{OutOfMemory}!void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const ref = asset_path.parseRef(path);
        if (ref.path.len == 0) return;
        const canonical = asset_path.normalize(&buffer, ref.path) orelse return;
        const found = try self.counts.getOrPut(self.allocator, canonical);
        if (!found.found_existing) {
            found.key_ptr.* = self.allocator.dupe(u8, canonical) catch |err| {
                _ = self.counts.remove(canonical);
                return err;
            };
            found.value_ptr.* = 0;
        }
        found.value_ptr.* += 1;
    }

    fn scanJsonDir(self: *ReferenceIndex, project: *const project_mod.Project, rel: []const u8) error{OutOfMemory}!void {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try listFiles(self.allocator, project, rel, ".json", &names);
        for (names.items) |name| try self.scanJsonFile(project, name);
    }

    fn scanTextDir(self: *ReferenceIndex, project: *const project_mod.Project, rel: []const u8) error{OutOfMemory}!void {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try listFiles(self.allocator, project, rel, ".lua", &names);
        for (names.items) |name| {
            // A file that cannot be read contributes nothing; running out of
            // memory is not "cannot be read" — a count that silently skipped
            // a script would let `asset rm` delete a sound the game plays.
            const bytes = project.readFile(self.allocator, name, max_scan_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer self.allocator.free(bytes);
            try self.scanText(bytes);
        }
    }

    fn scanJsonFile(self: *ReferenceIndex, project: *const project_mod.Project, rel: []const u8) error{OutOfMemory}!void {
        // A sidecar describes its own asset; counting that would make every
        // asset with settings look used.
        if (import_settings.isSidecar(rel)) return;
        const bytes = project.readFile(self.allocator, rel, max_scan_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer self.allocator.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        try self.walk(parsed.value, 0);
    }

    fn walk(self: *ReferenceIndex, value: std.json.Value, depth: u32) error{OutOfMemory}!void {
        if (depth > max_depth) return;
        switch (value) {
            .string => |text| {
                if (asset_path.isAssetRef(text)) try self.note(text);
            },
            .array => |items| {
                for (items.items) |item| try self.walk(item, depth + 1);
            },
            .object => |object| {
                var entries = object.iterator();
                while (entries.next()) |entry| try self.walk(entry.value_ptr.*, depth + 1);
            },
            else => {},
        }
    }

    /// Every quoted run in a Lua file that looks like an asset reference.
    /// Deliberately crude: the point is "does anything mention this file", and
    /// a false positive costs a `--force`, while a false negative costs a
    /// broken game.
    fn scanText(self: *ReferenceIndex, bytes: []const u8) error{OutOfMemory}!void {
        var index: usize = 0;
        while (index < bytes.len) {
            const quote = bytes[index];
            if (quote != '"' and quote != '\'') {
                index += 1;
                continue;
            }
            const start = index + 1;
            var end = start;
            while (end < bytes.len and bytes[end] != quote and bytes[end] != '\n') : (end += 1) {}
            if (end < bytes.len and bytes[end] == quote) {
                const text = bytes[start..end];
                if (text.len <= asset_path.max_path_len and asset_path.isAssetRef(text)) try self.note(text);
            }
            index = end + 1;
        }
    }
};

/// The JSON of a model under the project: a `.gltf` whole, a `.glb`'s first
/// chunk (read alone, so a big binary is never loaded to find its URIs).
/// Null when it is neither, or too big to be a model's description.
fn modelJson(allocator: Allocator, project: *const project_mod.Project, rel: []const u8) error{OutOfMemory}!?[]u8 {
    const io = @import("../util/blocking_io.zig").io();
    const absolute = project.resolve(allocator, rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return null,
    };
    defer allocator.free(absolute);
    var file = std.Io.Dir.cwd().openFile(io, absolute, .{}) catch return null;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var header: [20]u8 = undefined;
    const got = reader.interface.readSliceShort(&header) catch return null;
    if (got >= 4 and std.mem.eql(u8, header[0..4], "glTF")) {
        if (got < 20) return null;
        const length = std.mem.readInt(u32, header[12..16], .little);
        const kind = std.mem.readInt(u32, header[16..20], .little);
        // The first chunk of a GLB is its JSON (`0x4E4F534A`, "JSON").
        if (kind != 0x4E4F534A or length > max_scan_bytes) return null;
        const json = try allocator.alloc(u8, length);
        reader.interface.readSliceAll(json) catch {
            allocator.free(json);
            return null;
        };
        return json;
    }
    // A `.gltf` is its JSON, whole.
    return project.readFile(allocator, rel, max_scan_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Project-relative paths of the files directly under `rel` (and its
/// subdirectories) ending in `extension`. Caller frees each name and the list.
pub fn listFiles(
    allocator: Allocator,
    project: *const project_mod.Project,
    rel: []const u8,
    extension: []const u8,
    out: *std.ArrayList([]u8),
) error{OutOfMemory}!void {
    const io = @import("../util/blocking_io.zig").io();
    const absolute = project.resolve(allocator, rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return,
    };
    defer allocator.free(absolute);
    var dir = std.Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(allocator) catch return error.OutOfMemory;
    defer walker.deinit();
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        if (entry.kind != .file) continue;
        if (extension.len != 0 and !std.ascii.endsWithIgnoreCase(entry.basename, extension)) continue;
        const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel, entry.path });
        // Owned by `out` once appended; until then, by this iteration.
        errdefer allocator.free(joined);
        for (joined) |*byte| {
            if (byte.* == '\\') byte.* = '/';
        }
        try out.append(allocator, joined);
    }
}

test {
    _ = @import("usage_tests.zig");
}

//! Who uses an asset (docs/ASSETS.md → "Where-used"). One pass over the files
//! that can name a path — the JSON of the scenes, prefabs, screens and
//! snapshots, of the game's own tables, of the packages and of `assets/` itself
//! (materials, state graphs, movesets), `project.json`, the Lua and the native
//! code — producing a count per canonical asset path.
//!
//! The JSON walk is **generic**: it compares every string value, so it finds
//! `MeshRenderer.mesh`, `MeshRenderer.material`, the four `Material` texture
//! slots, `Sprite.texture`, `Tilemap.tileset`, `Tilemap.map`,
//! `AudioSource.clip` and any component added after this file was written, with
//! no list of field names to keep in step. Code is scanned as text instead — a
//! script that mentions the path in a string counts as a user, which is the
//! answer that keeps `zigame asset rm` from deleting a sound the game plays —
//! and so is JSON that does not parse. A name put together from parts counts
//! for every file it can be (`built_names.zig`).
//!
//! Core layer: `project/` and `std.json` only.
const std = @import("std");
const project_mod = @import("../project/project.zig");
const asset_path = @import("asset_path.zig");
const built_names = @import("built_names.zig");
const import_settings = @import("import_settings.zig");
const sound_recipe = @import("../sound_design/recipe.zig");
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

/// Where JSON that names assets is, `assets/` itself among them: a material, a
/// state graph and a moveset are files there.
const json_dirs = [_][]const u8{ scenes_dir, prefabs_dir, "ui", asset_path.assets_dir, "data", "snapshots", "packages" };

/// Where code is, and what it ends in.
const code_dirs = [_]struct { []const u8, []const u8 }{
    .{ scripts_dir, ".lua" }, .{ "data", ".lua" },     .{ "tests", ".lua" },
    .{ "tools", ".lua" },     .{ "packages", ".lua" }, .{ "src", ".zig" },
};

/// Largest text file the scan reads (a scene, a material, a script).
pub const max_scan_bytes: usize = 8 * 1024 * 1024;

/// How deep the JSON walk goes before it gives up. A scene is three or four
/// levels; anything deeper is not a reference, it is a loop someone wrote.
pub const max_depth: u32 = 24;

/// Canonical asset path -> how many files name it. Keys are owned.
pub const ReferenceIndex = struct {
    allocator: Allocator,
    counts: std.StringHashMapUnmanaged(u32) = .empty,
    /// The names the game puts together itself, as patterns.
    built: std.StringArrayHashMapUnmanaged(u32) = .empty,

    /// Scan the project. A file that cannot be read or parsed simply
    /// contributes nothing: an index is an answer about what IS referenced,
    /// never a validator (that is `zigame check`).
    pub fn build(allocator: Allocator, project: *const project_mod.Project) error{OutOfMemory}!ReferenceIndex {
        var index = ReferenceIndex{ .allocator = allocator };
        errdefer index.deinit();
        // An asset only a prefab, a screen or a table uses is still in use.
        for (json_dirs) |dir| try index.scanJsonDir(project, dir);
        try index.scanJsonFile(project, manifest_mod.file_name);
        for (code_dirs) |code| try index.scanTextDir(project, code[0], code[1]);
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
        for (self.built.keys()) |key| self.allocator.free(key);
        self.built.deinit(self.allocator);
        self.* = undefined;
    }

    /// How many files name `path` (any spelling: the `assets/` prefix may be
    /// missing, separators may be back slashes, a `#Node` selector is ignored).
    pub fn get(self: *const ReferenceIndex, path: []const u8) u32 {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, asset_path.parseRef(path).path) orelse return 0;
        var users = self.counts.get(canonical) orelse 0;
        for (self.built.keys(), self.built.values()) |pattern, times| {
            if (built_names.fits(pattern, canonical)) users += times;
        }
        return users;
    }

    /// Note a name as a file says it, when it is a file's: whole, or with
    /// `*` for the parts that are put in as the game runs.
    fn noteName(self: *ReferenceIndex, name: []const u8) error{OutOfMemory}!void {
        if (!built_names.isFile(name)) return;
        const path = asset_path.parseRef(name).path;
        if (built_names.isPattern(path)) return self.noteBuilt(path);
        if (std.fs.path.extension(path).len != 0) return self.note(path);
        // A folder, or how a name begins: the rest comes from somewhere else.
        var buffer: [asset_path.max_path_len + 1]u8 = undefined;
        if (path.len > asset_path.max_path_len) return;
        return self.noteBuilt(std.fmt.bufPrint(&buffer, "{s}*", .{path}) catch unreachable);
    }

    fn noteBuilt(self: *ReferenceIndex, pattern: []const u8) error{OutOfMemory}!void {
        if (self.built.getPtr(pattern)) |times| {
            times.* += 1;
            return;
        }
        const owned = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(owned);
        try self.built.put(self.allocator, owned, 1);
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

    fn scanTextDir(self: *ReferenceIndex, project: *const project_mod.Project, rel: []const u8, extension: []const u8) error{OutOfMemory}!void {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }
        try listFiles(self.allocator, project, rel, extension, &names);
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
        // asset with settings, and every made sound, look used.
        if (import_settings.isSidecar(rel) or sound_recipe.isRecipe(rel)) return;
        const bytes = project.readFile(self.allocator, rel, max_scan_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer self.allocator.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // One somebody is still writing names what it names.
            else => return self.scanText(bytes),
        };
        defer parsed.deinit();
        try self.walk(parsed.value, 0);
    }

    fn walk(self: *ReferenceIndex, value: std.json.Value, depth: u32) error{OutOfMemory}!void {
        if (depth > max_depth) return;
        switch (value) {
            .string => |text| {
                if (text.len > asset_path.max_path_len) return;
                var names: built_names.Names = undefined;
                try self.noteName(built_names.read(&names, text));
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

    /// Every quoted text of a file of code that looks like an asset
    /// reference, or is put together into one. Deliberately crude: the point
    /// is "does anything mention this file", and a false positive costs a
    /// `--force`, while a false negative costs a broken game.
    fn scanText(self: *ReferenceIndex, bytes: []const u8) error{OutOfMemory}!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            var names: built_names.Names = .{ .line = line };
            while (names.next()) |name| try self.noteName(name);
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
    _ = built_names;
    _ = @import("usage_tests.zig");
}

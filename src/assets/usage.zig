//! Who uses an asset (docs/ASSETS.md → "Where-used"). One pass over the files
//! that can name a path — the JSON of the scenes, prefabs, screens and
//! snapshots, of the game's own tables, of the packages and of `assets/` itself
//! (materials, state graphs, movesets), `project.json`, the Lua and the native
//! code — producing how often each asset is named.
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
const blocking_io = @import("../util/blocking_io.zig");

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

/// What the project's own files name, and how often.
pub const ReferenceIndex = struct {
    /// All it holds is this one's.
    arena: std.heap.ArenaAllocator,
    /// By canonical asset path.
    whole: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// The names the game puts together itself, as patterns.
    built: std.StringArrayHashMapUnmanaged(u32) = .empty,

    /// Scan the project. A file that cannot be read or parsed simply
    /// contributes nothing: an index is an answer about what IS referenced,
    /// never a validator (that is `zigame check`).
    pub fn build(allocator: Allocator, project: *const project_mod.Project) error{OutOfMemory}!ReferenceIndex {
        var index = ReferenceIndex{ .arena = .init(allocator) };
        errdefer index.deinit();
        // An asset only a prefab, a screen or a table uses is still in use.
        for (json_dirs) |dir| try index.scanDir(project, dir, ".json");
        try index.scanFile(project, manifest_mod.file_name);
        for (code_dirs) |code| try index.scanDir(project, code[0], code[1]);
        // A model's own buffers and textures are used by the model: a kit's
        // `Textures/colormap.png` is named by every GLB of the kit and by no
        // scene, and called unused it would be the first thing deleted.
        try index.scanModels(project);
        return index;
    }

    pub fn deinit(self: *ReferenceIndex) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// How many times `path` is named (any spelling: the `assets/` prefix may
    /// be missing, separators may be back slashes, a `#Node` selector is
    /// ignored).
    pub fn get(self: *const ReferenceIndex, path: []const u8) u32 {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, asset_path.parseRef(path).path) orelse return 0;
        var times = self.whole.get(canonical) orelse 0;
        for (self.built.keys(), self.built.values()) |pattern, named| {
            if (built_names.fits(pattern, canonical)) times += named;
        }
        return times;
    }

    /// The external files every `.gltf` and `.glb` under `assets/` names, each
    /// counted once per model that names it — read from the model's JSON (a
    /// GLB's first chunk), through `gltf.externalPath`, so a URI that climbs
    /// out of the model's folder counts nothing.
    fn scanModels(self: *ReferenceIndex, project: *const project_mod.Project) error{OutOfMemory}!void {
        const allocator = self.arena.child_allocator;
        var names: std.ArrayList([]u8) = .empty;
        try listFiles(self.arena.allocator(), project, asset_path.assets_dir, "", &names);
        for (names.items) |name| {
            if (asset_path.kindOf(name) != .gltf) continue;
            const json = (try modelJson(allocator, project, name)) orelse continue;
            defer allocator.free(json);
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(allocator);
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
        const arena = self.arena.allocator();
        const relative = switch (try gltf.externalPath(arena, uri)) {
            .path => |path| path,
            .refused => return,
        };
        const folder = std.fs.path.dirnamePosix(model) orelse asset_path.assets_dir;
        const joined = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, relative });
        // A model naming one file twice is one user of it.
        if ((try seen.getOrPut(self.arena.child_allocator, joined)).found_existing) return;
        try self.note(joined);
    }

    /// Note the files that `text` names: it is a file's name itself, or has
    /// some in it.
    fn noteText(self: *ReferenceIndex, text: []const u8) error{OutOfMemory}!void {
        try self.noteName(text);
        var words = built_names.wordsOf(text);
        while (words.next()) |word| try self.noteName(word);
    }

    /// Note a name as a file says it, when it is a file's: whole, or with
    /// `*` for the parts that are put in as the game runs.
    fn noteName(self: *ReferenceIndex, name: []const u8) error{OutOfMemory}!void {
        if (!built_names.isFile(name)) return;
        const path = asset_path.parseRef(name).path;
        if (built_names.isPattern(path)) return self.count(&self.built, path);
        if (std.fs.path.extension(path).len != 0) return self.note(path);
        // A folder, or how a name begins: the rest comes from somewhere else.
        var buffer: [asset_path.max_path_len + 1]u8 = undefined;
        if (path.len > asset_path.max_path_len) return;
        return self.count(&self.built, std.fmt.bufPrint(&buffer, "{s}*", .{path}) catch unreachable);
    }

    /// Note one of the texts `joined` was put together from, when it is a
    /// file's name by itself: what a game says about a picture, `"loading "
    /// .. "assets/a.png"`, is no name of a file, and names one.
    fn notePart(self: *ReferenceIndex, joined: []const u8, part: []const u8) error{OutOfMemory}!void {
        const path = asset_path.parseRef(part).path;
        if (std.fs.path.extension(path).len == 0) return;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, path) orelse return;
        if (built_names.fits(joined, canonical)) return;
        // One of the words that were noted with the joined text.
        var words = built_names.wordsOf(joined);
        while (words.next()) |word| if (built_names.fits(word, canonical)) return;
        return self.noteName(part);
    }

    fn note(self: *ReferenceIndex, path: []const u8) error{OutOfMemory}!void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const canonical = asset_path.normalize(&buffer, asset_path.parseRef(path).path) orelse return;
        return self.count(&self.whole, canonical);
    }

    fn count(self: *ReferenceIndex, names: *std.StringArrayHashMapUnmanaged(u32), name: []const u8) error{OutOfMemory}!void {
        if (names.getPtr(name)) |times| {
            times.* += 1;
            return;
        }
        const arena = self.arena.allocator();
        try names.put(arena, try arena.dupe(u8, name), 1);
    }

    fn scanDir(self: *ReferenceIndex, project: *const project_mod.Project, dir: []const u8, extension: []const u8) error{OutOfMemory}!void {
        var names: std.ArrayList([]u8) = .empty;
        try listFiles(self.arena.allocator(), project, dir, extension, &names);
        for (names.items) |name| try self.scanFile(project, name);
    }

    /// `name` is the index's own, or a literal.
    fn scanFile(self: *ReferenceIndex, project: *const project_mod.Project, name: []const u8) error{OutOfMemory}!void {
        // A sidecar describes its own asset; counting that would make every
        // asset with settings, and every made sound, look used.
        if (import_settings.isSidecar(name) or sound_recipe.isRecipe(name)) return;
        // A file that cannot be read contributes nothing; running out of
        // memory is not "cannot be read" — a count that silently skipped
        // a script would let `asset rm` delete a sound the game plays.
        const allocator = self.arena.child_allocator;
        const bytes = project.readFile(allocator, name, max_scan_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer allocator.free(bytes);
        if (std.ascii.endsWithIgnoreCase(name, ".json")) return self.scanJson(bytes);
        return self.scanText(bytes);
    }

    /// Every value of a file of JSON. What a value is called by, its key, is no
    /// file to the engine.
    fn scanJson(self: *ReferenceIndex, bytes: []const u8) error{OutOfMemory}!void {
        const allocator = self.arena.child_allocator;
        var scanner: std.json.Scanner = .initCompleteInput(allocator, bytes);
        defer scanner.deinit();
        while (true) {
            const began = scanner.cursor;
            const token = scanner.nextAllocMax(allocator, .alloc_if_needed, bytes.len) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // One somebody is still writing names what it names.
                else => return self.scanText(bytes[began..]),
            };
            defer if (token == .allocated_string) allocator.free(token.allocated_string);
            const text = switch (token) {
                .end_of_document => return,
                .string => |text| text,
                .allocated_string => |text| text,
                else => continue,
            };
            const after = std.mem.trimStart(u8, bytes[scanner.cursor..], " \t\r\n");
            if (after.len != 0 and after[0] == ':') continue;
            var names: built_names.Names = undefined;
            // A long one is no name of a file, and can have some in it.
            try self.noteText(if (text.len > asset_path.max_path_len) text else built_names.read(&names, text));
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
            while (names.next()) |name| {
                if (names.isTest() and !built_names.isWhole(name)) continue;
                try self.noteText(name);
                var parts = names.parts();
                while (parts.next()) |part| try self.notePart(name, part);
            }
        }
    }
};

/// The JSON of a model under the project: a `.gltf` whole, a `.glb`'s first
/// chunk (read alone, so a big binary is never loaded to find its URIs).
/// Null when it is neither, or too big to be a model's description.
fn modelJson(allocator: Allocator, project: *const project_mod.Project, rel: []const u8) error{OutOfMemory}!?[]u8 {
    const io = blocking_io.io();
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
    const io = blocking_io.io();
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

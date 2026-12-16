//! **Scene files as files** (docs/PROJECT_FORMAT.md -> "Managing scene
//! files"): which ones a project has, which files name a scene, and rewriting
//! those names when a scene moves.
//!
//! A scene is named by its project-relative path in exactly six places, and
//! every one of them is data a person or an agent wrote on purpose:
//!
//! | where | what |
//! | --- | --- |
//! | `project.json` | `default_scene`, the scene the game opens with |
//! | a `SceneLoader` | `scene`, the door's destination |
//! | a `SubScenes` row | `path`, a level under a persistent scene |
//! | a `Levels` row | `scene`, a level of the game's list |
//! | a `Screens` row | `path` (or, empty, `ui/<name>.json`) — a screen is a scene file |
//! | a reaction row | `target` of a `load_scene` row, on any behaviour or button |
//!
//! Three more mention one as a label of where they were made: a save's
//! `scene`, a snapshot's `scene` (and the scene JSON inside it), a replay's
//! header — and the player's progress beside the saves names each level it
//! records by its scene. A rename rewrites all of them. Scripts and play tests are code: they
//! are LISTED when they mention the old path, never edited.
//!
//! **Read and written through the prefab passes**: a scene file is
//! loaded with every prefab instance expanded (`prefab.loadText`), so a door
//! that lives in a prefab counts as a reference in each scene that places it,
//! and written back with every instance collapsed (`prefab.writeDocument`),
//! so a rename never unpacks an instance. A reference inside a prefab is
//! rewritten IN THE PREFAB FILE, which is written first, nested prefabs before
//! the ones that hold them; a scene that only places it is then left as it
//! was, rather than gaining an override that repeats the new name.
//!
//! Pure over a `Project` and a registry: no session, no live world.
const std = @import("std");
const Project = @import("project.zig").Project;
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const prefab = @import("../scene/prefab.zig");
const scene_set = @import("../scene/scene_set.zig");
const blocking_io = @import("../util/blocking_io.zig");

const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Allocator = std.mem.Allocator;

/// Where scene files live: levels, screens, and (Phase 12) prefabs.
pub const scene_dirs = [_][]const u8{ "scenes", "ui", "prefabs" };
/// Files that record the scene they were made in, rewritten as text.
pub const label_dirs = [_]LabelDir{
    .{ .dir = "saves", .extension = ".json" },
    .{ .dir = "snapshots", .extension = ".json" },
    .{ .dir = "replays", .extension = ".replay" },
};
/// Code that may mention a scene path, listed and never changed.
pub const code_dirs = [_]LabelDir{
    .{ .dir = "scripts", .extension = ".lua" },
    .{ .dir = "tests", .extension = ".lua" },
};

pub const LabelDir = struct { dir: []const u8, extension: []const u8 };

/// Largest non-scene file a rename reads (a save, a replay, a script).
pub const max_file_bytes: usize = 32 * 1024 * 1024;

pub const Error = error{
    /// The new path does not fit one of the fields that would have to hold it.
    PathTooLong,
    OutOfMemory,
};

/// Whether `path` may name a NEW scene file: project-relative, under
/// `scenes/`, ending `.json`, no `..`, short enough for a `load_scene` row.
pub fn isScenePath(path: []const u8) bool {
    if (!@import("project.zig").isSafeRelativePath(path)) return false;
    if (!std.mem.startsWith(u8, path, "scenes/")) return false;
    if (!std.mem.endsWith(u8, path, ".json") or path.len <= "scenes/.json".len) return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    return path.len <= components.reactions.max_target_len;
}

/// Whether `rename_scene` may take or make `path`: a scene (`scenes/`) or a
/// screen (`ui/`), a plain forward-slash `.json` name that a JSON string holds
/// as it is — no backslash, quote or control character, since the rename
/// writes it unescaped into every file that names the old one — and short
/// enough for a reaction row. A prefab is not a scene here: its instances
/// are not rewritten.
pub fn isRenamablePath(path: []const u8) bool {
    if (!@import("project.zig").isSafeRelativePath(path)) return false;
    if (!std.mem.startsWith(u8, path, "scenes/") and !std.mem.startsWith(u8, path, "ui/")) return false;
    if (!std.mem.endsWith(u8, path, ".json")) return false;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '\\' or byte == '"') return false;
    }
    return path.len <= components.reactions.max_target_len;
}

/// The `.json` files directly under `dir` (project-relative, forward
/// slashes), sorted. A missing folder is an empty list. Caller frees with
/// `freeList`.
pub fn listFiles(allocator: Allocator, project: *const Project, dir: []const u8, extension: []const u8) error{OutOfMemory}![][]u8 {
    const io = blocking_io.io();
    var names: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, names.items);
    defer names.deinit(allocator);
    const absolute = project.resolve(allocator, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return names.toOwnedSlice(allocator),
    };
    defer allocator.free(absolute);
    var handle = std.Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return names.toOwnedSlice(allocator);
    defer handle.close(io);
    var iterator = handle.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, extension)) continue;
        const rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, entry.name });
        errdefer allocator.free(rel);
        try names.append(allocator, rel);
    }
    std.mem.sort([]u8, names.items, {}, lessThan);
    return names.toOwnedSlice(allocator);
}

pub fn freeList(allocator: Allocator, list: []const []const u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn lessThan(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

// ─── References inside one world ────────────────────────────────────────────

/// Walk every scene reference in `world`: a callback per reference with a
/// writer that can replace it. Generic over the registry for reaction rows
/// (any component with a `reactions` table), typed for the three fields.
const Visitor = struct {
    from: []const u8,
    /// The new name, or null to only count.
    to: ?[]const u8,
    /// False: a dry run that only checks `to` fits every field.
    write: bool = false,
    count: usize = 0,
    too_long: bool = false,

    /// One string field: count it when it names `from`, check the new name
    /// fits it, and (when writing) rewrite it.
    fn visit(self: *Visitor, buffer: []u8, length: *u8) void {
        const current = buffer[0..length.*];
        if (!scene_set.samePath(current, self.from)) return;
        self.count += 1;
        const replacement = self.to orelse return;
        if (replacement.len > buffer.len - 1) {
            self.too_long = true;
            return;
        }
        if (!self.write) return;
        @memcpy(buffer[0..replacement.len], replacement);
        @memset(buffer[replacement.len..], 0);
        length.* = @intCast(replacement.len);
    }
};

fn walkWorld(world: *World, registry: *const ComponentRegistry, visitor: *Visitor) void {
    for (world.entitiesWith(components.SceneLoader)) |entity| {
        const loader = world.getComponentMut(entity, components.SceneLoader) orelse continue;
        visitor.visit(&loader.scene, &loader.scene_len);
    }
    for (world.entitiesWith(components.SubScenes)) |entity| {
        const list = world.getComponentMut(entity, components.SubScenes) orelse continue;
        for (list.scenes[0..@min(list.scene_count, components.sub_scenes_mod.capacity)]) |*row| visitor.visit(&row.path, &row.path_len);
    }
    for (world.entitiesWith(components.Levels)) |entity| {
        const list = world.getComponentMut(entity, components.Levels) orelse continue;
        for (list.levels[0..@min(list.level_count, components.levels_mod.capacity)]) |*row| visitor.visit(&row.scene, &row.scene_len);
    }
    for (world.entitiesWith(components.Screens)) |entity| {
        const list = world.getComponentMut(entity, components.Screens) orelse continue;
        for (list.screens[0..@min(list.screen_count, components.screens_mod.capacity)]) |*row| {
            if (row.path_len == 0) {
                // An empty path means `ui/<name>.json`: a rename of that file
                // has to write the path the row now needs.
                var implied: [components.screens_mod.max_path_len + 32]u8 = undefined;
                const resolved = row.resolvePath(&implied);
                if (!scene_set.samePath(resolved, visitor.from)) continue;
                visitor.count += 1;
                const replacement = visitor.to orelse continue;
                if (replacement.len > components.screens_mod.max_path_len) {
                    visitor.too_long = true;
                    continue;
                }
                if (visitor.write) row.setPath(replacement);
                continue;
            }
            visitor.visit(&row.path, &row.path_len);
        }
    }
    const Reaction = components.Reaction;
    for (registry.allMetas()) |*meta| {
        const table = meta.rowTable(components.reactions.table_name) orelse continue;
        if (table.stride != @sizeOf(Reaction)) continue;
        const store = world.getStore(meta.type_id) orelse continue;
        for (store.entities()) |entity| {
            const bytes = world.getComponentByMetaMut(entity, meta) orelse continue;
            for (0..field_access.rowCount(bytes, table)) |index| {
                const row: *Reaction = @ptrCast(@alignCast(field_access.rowPtrMut(bytes, table, index)));
                if (row.do != .load_scene) continue;
                visitor.visit(&row.target, &row.target_len);
            }
        }
    }
}

/// How many references to `path` `world` holds.
pub fn countReferences(world: *World, registry: *const ComponentRegistry, path: []const u8) usize {
    var visitor = Visitor{ .from = path, .to = null };
    walkWorld(world, registry, &visitor);
    return visitor.count;
}

/// Rewrite every reference to `from` in `world` to `to`; answers how many.
/// `PathTooLong` (with nothing changed) when `to` does not fit a field that
/// would have to hold it.
pub fn rewriteWorld(world: *World, registry: *const ComponentRegistry, from: []const u8, to: []const u8) Error!usize {
    // A dry run first: every field that names it must have room for the new
    // name, or nothing is changed at all.
    var dry = Visitor{ .from = from, .to = to };
    walkWorld(world, registry, &dry);
    if (dry.too_long) return error.PathTooLong;
    if (dry.count == 0) return 0;
    var visitor = Visitor{ .from = from, .to = to, .write = true };
    walkWorld(world, registry, &visitor);
    return visitor.count;
}

// ─── Across the project ─────────────────────────────────────────────────────

/// What `renameReferences` did.
pub const Report = struct {
    /// Files rewritten, project-relative (owned).
    files: std.ArrayList([]u8) = .empty,
    references: u32 = 0,
    /// Code that mentions the old path, not changed (owned).
    mentions: std.ArrayList([]u8) = .empty,
    /// Scene files that could not be read, so could not be checked (owned).
    unreadable: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Report, allocator: Allocator) void {
        for (self.files.items) |item| allocator.free(item);
        self.files.deinit(allocator);
        for (self.mentions.items) |item| allocator.free(item);
        self.mentions.deinit(allocator);
        for (self.unreadable.items) |item| allocator.free(item);
        self.unreadable.deinit(allocator);
    }
};

/// Every scene file of the project, `scenes/` first, then `ui/`, then
/// `prefabs/`. Caller frees with `freeList`.
pub fn allSceneFiles(allocator: Allocator, project: *const Project) error{OutOfMemory}![][]u8 {
    var all: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, all.items);
    defer all.deinit(allocator);
    for (scene_dirs) |dir| {
        const list = try listFiles(allocator, project, dir, ".json");
        defer allocator.free(list);
        try all.appendSlice(allocator, list);
    }
    return all.toOwnedSlice(allocator);
}

/// A prefab library that reads this project's `prefabs/` from disk — what a
/// load outside the live session expands instances against.
pub fn projectLibrary(allocator: Allocator, project: *const Project, registry: *const ComponentRegistry) prefab.Library {
    return prefab.Library.init(allocator, registry, .{ .ctx = @constCast(project), .read = readProjectFile });
}

fn readProjectFile(ctx: *anyopaque, allocator: Allocator, path: []const u8) anyerror![]u8 {
    const project: *const Project = @ptrCast(@alignCast(ctx));
    return project.readFile(allocator, path, serialization.max_scene_bytes);
}

/// Load a scene file into `world` (replacing it), its prefab instances
/// expanded against `library`. False when it cannot be read or parsed; the
/// caller reports it.
fn loadFile(allocator: Allocator, project: *const Project, library: *prefab.Library, rel: []const u8, world: *World) error{OutOfMemory}!bool {
    const bytes = project.readFile(allocator, rel, serialization.max_scene_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer allocator.free(bytes);
    var diag = serialization.Diag{};
    prefab.loadText(library, world, bytes, &diag, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// How deep a prefab file nests others (the files it is built from), so the
/// ones nested inside are rewritten before the ones that hold them. A scene,
/// or a prefab that does not load, is 0.
fn nesting(library: *prefab.Library, rel: []const u8) usize {
    if (!std.mem.startsWith(u8, rel, prefab.folder ++ "/")) return 0;
    var diag = serialization.Diag{};
    const built = library.base(rel, &diag) catch return 0;
    return built.sources.len;
}

const Pending = struct { index: usize, prefab_file: bool, depth: usize };

/// Prefab files first, the least nested first; then scenes and screens in
/// their listed order.
fn pendingBefore(_: void, left: Pending, right: Pending) bool {
    if (left.prefab_file != right.prefab_file) return left.prefab_file;
    if (left.depth != right.depth) return left.depth < right.depth;
    return left.index < right.index;
}

/// **Rewrite every reference to `from` as `to`** in the project's scene
/// files (structured: loaded, rewritten, saved in canonical form) and in the
/// files that record a scene (textually: the quoted path, exactly). Scripts
/// and play tests that mention it are listed in `report.mentions`. The files
/// named in `skip` are left alone — the caller rewrites the loaded ones in
/// memory. `project.json` is the caller's too (it owns the manifest).
pub fn renameReferences(
    allocator: Allocator,
    project: *const Project,
    registry: *const ComponentRegistry,
    from: []const u8,
    to: []const u8,
    report: *Report,
) Error!void {
    const scenes = try allSceneFiles(allocator, project);
    defer freeList(allocator, scenes);
    // First pass: every scene file that names it (through its prefab
    // instances too), with the new name checked against every field that
    // will hold it — nothing is written if any file cannot take the new name.
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(allocator);
    {
        var library = projectLibrary(allocator, project, registry);
        defer library.deinit();
        for (scenes, 0..) |rel, index| {
            var world = World.init(allocator);
            defer world.deinit();
            if (!try loadFile(allocator, project, &library, rel, &world)) {
                try report.unreadable.append(allocator, try allocator.dupe(u8, rel));
                continue;
            }
            if (countReferences(&world, registry, from) == 0) continue;
            _ = try rewriteWorld(&world, registry, from, to);
            const prefab_file = std.mem.startsWith(u8, rel, prefab.folder ++ "/");
            try pending.append(allocator, .{ .index = index, .prefab_file = prefab_file, .depth = nesting(&library, rel) });
        }
    }
    std.mem.sort(Pending, pending.items, {}, pendingBefore);
    // Second pass, prefabs first: each file loaded against the prefab texts
    // on disk NOW, so a reference a rewritten prefab already carries is not
    // found again (and not written back as an override).
    for (pending.items) |item| {
        const rel = scenes[item.index];
        var library = projectLibrary(allocator, project, registry);
        defer library.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        if (!try loadFile(allocator, project, &library, rel, &world)) continue;
        const changed = try rewriteWorld(&world, registry, from, to);
        if (changed == 0) continue;
        const json = try prefab.writeDocument(allocator, &library, &world, null);
        defer allocator.free(json);
        project.writeFile(rel, json) catch continue;
        report.references += @intCast(changed);
        try report.files.append(allocator, try allocator.dupe(u8, rel));
    }

    // The quoted path, as a JSON string token, in what records a scene.
    const needle = try std.fmt.allocPrint(allocator, "\"{s}\"", .{from});
    defer allocator.free(needle);
    const replacement = try std.fmt.allocPrint(allocator, "\"{s}\"", .{to});
    defer allocator.free(replacement);
    for (label_dirs) |kind| {
        const list = try listFiles(allocator, project, kind.dir, kind.extension);
        defer freeList(allocator, list);
        for (list) |rel| {
            const bytes = project.readFile(allocator, rel, max_file_bytes) catch continue;
            defer allocator.free(bytes);
            const found = std.mem.count(u8, bytes, needle);
            if (found == 0) continue;
            const rewritten = try std.mem.replaceOwned(u8, allocator, bytes, needle, replacement);
            defer allocator.free(rewritten);
            project.writeFile(rel, rewritten) catch continue;
            report.references += @intCast(found);
            try report.files.append(allocator, try allocator.dupe(u8, rel));
        }
    }

    for (code_dirs) |kind| {
        const list = try listFiles(allocator, project, kind.dir, kind.extension);
        defer freeList(allocator, list);
        for (list) |rel| {
            const bytes = project.readFile(allocator, rel, max_file_bytes) catch continue;
            defer allocator.free(bytes);
            if (std.mem.indexOf(u8, bytes, from) == null) continue;
            try report.mentions.append(allocator, try allocator.dupe(u8, rel));
        }
    }
}

/// The scene files (and `project.json`) that name `path`, project-relative.
/// What `delete_scene` refuses over. Caller frees with `freeList`.
pub fn usersOf(allocator: Allocator, project: *const Project, registry: *const ComponentRegistry, path: []const u8) error{OutOfMemory}![][]u8 {
    var users: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, users.items);
    defer users.deinit(allocator);
    if (scene_set.samePath(project.defaultScenePath(), path)) try users.append(allocator, try allocator.dupe(u8, "project.json"));
    const scenes = try allSceneFiles(allocator, project);
    defer freeList(allocator, scenes);
    var library = projectLibrary(allocator, project, registry);
    defer library.deinit();
    for (scenes) |rel| {
        if (scene_set.samePath(rel, path)) continue;
        var world = World.init(allocator);
        defer world.deinit();
        if (!try loadFile(allocator, project, &library, rel, &world)) continue;
        if (countReferences(&world, registry, path) == 0) continue;
        try users.append(allocator, try allocator.dupe(u8, rel));
    }
    return users.toOwnedSlice(allocator);
}

/// The canonical text of a scene with nothing in it.
pub fn emptySceneJson(allocator: Allocator, registry: *const ComponentRegistry) error{OutOfMemory}![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    return serialization.worldToJson(allocator, &world, registry);
}

test {
    _ = @import("scene_files_tests.zig");
}

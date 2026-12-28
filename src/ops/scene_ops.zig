//! **The Session's half of several scenes in one World** (docs/PROJECT_FORMAT.md -> "Several scenes at once").
//!
//! `scene/scene_set.zig` is the pure bookkeeping (who belongs where, merging
//! a file in, extracting one back out); `project/scene_files.zig` is the files
//! (listing them, rewriting references). This file is where they meet the
//! live session: the `load_scene` modes, saving each loaded scene to its own
//! file, reloading one of several from disk, the start scene's `SubScenes`,
//! and the scene-file ops the `/scenes` sheet, the CLI and the agent share.
//!
//! Kept out of `ops.zig` so the load and save paths there change by a call
//! each. **Every scene file read or written here goes through the prefab
//! passes** (`prefab.loadText` expands each instance entry, and
//! `prefab.writeDocument` collapses each instance back to it) against the
//! session's own `prefabs` library, exactly as the base scene's load and save
//! in `ops.zig` do — so an instance in a level is an instance in its file.
const std = @import("std");
const api = @import("api.zig");
const scene_guard = @import("scene_guard.zig");
const prefab_ops = @import("prefab_ops.zig");
const ops_mod = @import("ops.zig");
const play_ops = @import("play_ops.zig");
const world_mod = @import("../ecs/world.zig");
const scene_set = @import("../scene/scene_set.zig");
const serialization = @import("../scene/serialization.zig");
const prefab_mod = @import("../scene/prefab.zig");
const components = @import("../components/mod.zig");
const reactions = @import("../components/reactions.zig");
const scene_files = @import("../project/scene_files.zig");
const log_buffer = @import("log_buffer.zig");
const tick_ops = @import("tick_ops.zig");
const ui_layout = @import("../ui/layout.zig");
const procgen_ops = @import("procgen_ops.zig");

const Session = ops_mod.Session;
const World = world_mod.World;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// A path copied out of wherever it came from, so an op may change the set
/// (or free `Session.scene_path`) while still naming it.
const PathBuffer = struct {
    bytes: [scene_set.max_path_len + 1]u8 = @splat(0),
    len: usize = 0,

    fn of(text: []const u8) PathBuffer {
        var buffer = PathBuffer{};
        buffer.len = @min(text.len, scene_set.max_path_len);
        @memcpy(buffer.bytes[0..buffer.len], text[0..buffer.len]);
        return buffer;
    }

    fn slice(self: *const PathBuffer) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The `api.Error` (and one log line) for a scene file that did not load.
fn mapFileError(comptime what: []const u8, path: []const u8, err: anyerror, diag: *const serialization.Diag) api.Error {
    const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => fail(what ++ ": no such file", path, error.NotFound),
        error.PathEscapesProject => fail("path escapes the project", path, error.IoFailed),
        error.PrefabNotFound => fail(what, detail, error.NotFound),
        error.PrefabCycle, error.InvalidPrefab => fail(what, detail, error.InvalidJson),
        error.UnknownComponent => fail(what ++ ": unknown component", detail, error.InvalidComponent),
        error.UnknownField, error.InvalidValue => fail(what ++ ": invalid field", detail, error.InvalidField),
        error.InvalidJson, error.UnsupportedVersion, error.InvalidEntity, error.DuplicateEntity, error.UnknownParent, error.HierarchyCycle, error.TooManyChildren => fail(what ++ ": invalid scene JSON", detail, error.InvalidJson),
        else => fail(what, @errorName(err), error.IoFailed),
    };
}

/// Read a scene file into `world` (replacing it), its prefab instances
/// expanded against the session's library — the texts the live world's
/// instances were built from, so a save diffs against the same ones. The
/// live world is untouched; a note a load forgives is one warning line.
fn readScene(session: *Session, path: []const u8, world: *World, diag: *serialization.Diag) !void {
    const bytes = try session.project.readFile(session.allocator, path, serialization.max_scene_bytes);
    defer session.allocator.free(bytes);
    var notes = prefab_mod.Notes.init(session.allocator);
    defer notes.deinit();
    prefab_mod.loadText(&session.prefabs, world, bytes, diag, &notes) catch |err| {
        if (err != error.OutOfMemory) session.scene_files.noteUnread(path);
        return err;
    };
    session.scene_files.noteGood(path, bytes);
    for (notes.items()) |item| log.warn("{s}: {s}", .{ path, item.message });
}

// ─── Loading and unloading ──────────────────────────────────────────────────

/// **Load `path` under the scenes already loaded.** Never stops play, never
/// resets the harness, never touches the screens: the new entities join the
/// running world with fresh ids and the next frame's physics, scripts and
/// audio pick them up as they pick up a spawn. Already loaded: nothing to do.
/// Nothing loaded yet: it becomes the base, as a replace would make it.
pub fn loadAdditive(session: *Session, path: []const u8) api.Error!usize {
    if (session.scene_set.count == 0) {
        try session.ops().loadScene(path);
        return session.world.entityCount();
    }
    if (session.scene_set.indexOf(path) != null) {
        log.info("{s} is already loaded; nothing to add", .{path});
        return 0;
    }
    if (path.len > scene_set.max_path_len) return fail("load_scene", "the path is longer than 127 bytes", error.InvalidField);
    var loaded = World.init(session.allocator);
    defer loaded.deinit();
    var diag = serialization.Diag{};
    readScene(session, path, &loaded, &diag) catch |err| return mapFileError("load_scene", path, err, &diag);
    procgen_ops.bringScene(session, &loaded);
    const serial = session.scene_set.add(path) catch |err| switch (err) {
        error.TooManyScenes => return fail("load_scene: eight scenes are loaded already", path, error.InvalidField),
        error.PathTooLong => return fail("load_scene: path too long", path, error.InvalidField),
        error.OutOfMemory => return error.OutOfMemory,
    };
    const added = scene_set.merge(session.allocator, &session.world, &session.registry, &loaded, serial, null) catch |err| {
        session.scene_set.removeAt(session.scene_set.count - 1);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooManyChildren => fail("load_scene: a parent has too many children", path, error.InvalidJson),
        };
    };
    if (session.play_state != .stopped) play_ops.noteStartOfLevel(session);
    session.event_log.recordFmt(.scene_load, null, "", "{{\"path\":{f},\"entities\":{d},\"mode\":\"additive\"}}", .{ std.json.fmt(path, .{}), added });
    log.info("scene loaded additively: {s} ({d} entities)", .{ path, added });
    return added;
}

/// **Take one loaded scene out**: its entities are destroyed where they
/// stand, play goes on. The last scene cannot go (load another first);
/// unloading the base makes the next loaded scene the base.
pub fn unload(session: *Session, requested: []const u8) api.Error!void {
    const path = PathBuffer.of(requested);
    const index = session.scene_set.indexOf(path.slice()) orelse
        return fail("load_scene unload: not loaded", path.slice(), error.NotFound);
    if (session.scene_set.count == 1) return fail("load_scene unload: it is the only scene loaded (load another first)", path.slice(), error.InvalidField);
    const serial = session.scene_set.scenes[index].serial;
    const gone = try scene_set.destroyScene(session.allocator, &session.scene_set, &session.world, serial);
    session.scene_set.removeAt(index);
    if (index == 0) {
        // The next scene is the base now: it names the session's scene.
        const promoted = PathBuffer.of(session.scene_set.scenes[0].getPath());
        try session.rememberScenePath(promoted.slice());
    }
    if (session.play_state != .stopped) play_ops.noteStartOfLevel(session);
    session.event_log.recordFmt(.scene_load, null, "", "{{\"path\":{f},\"entities\":{d},\"mode\":\"unload\"}}", .{ std.json.fmt(path.slice(), .{}), gone });
    log.info("scene unloaded: {s} ({d} entities)", .{ path.slice(), gone });
}

/// `load_scene` with a mode — the op behind the MCP tool's `mode`, a
/// reaction row's `value` and `zigame.scene.load`.
pub fn opLoadSceneWith(ctx: *anyopaque, request: api.LoadSceneRequest) api.Error!void {
    const session = from(ctx);
    switch (request.mode) {
        .replace => return session.ops().loadScene(request.path),
        .additive => _ = try loadAdditive(session, request.path),
        .unload => try unload(session, request.path),
    }
}

/// **The start scene's levels**: after a replace, every `SubScenes` row of
/// the new base is loaded additively. A row that does not load is one error
/// line; the base stays.
pub fn loadSubScenes(session: *Session) void {
    const list = components.sub_scenes_mod.find(&session.world) orelse return;
    // Copied first: each merge can grow the stores the list lives in.
    var paths: [components.sub_scenes_mod.capacity]PathBuffer = undefined;
    var count: usize = 0;
    for (list.rows()) |*row| {
        if (row.getPath().len == 0) continue;
        paths[count] = PathBuffer.of(row.getPath());
        count += 1;
    }
    const base = PathBuffer.of(session.scene_path orelse "");
    for (paths[0..count]) |*path| {
        _ = loadAdditive(session, path.slice()) catch |err| {
            log.err("{s}: error: SubScenes lists {s}, which did not load ({s})", .{ base.slice(), path.slice(), @errorName(err) });
        };
    }
}

/// Which scenes are loaded and which one is the edit target, by path: what a
/// full reload (an undo, a hot reload of the base) puts back afterwards.
pub const Composition = struct {
    paths: [scene_set.max_loaded]PathBuffer = undefined,
    count: usize = 0,
    active: PathBuffer = .{},
};

/// The additive scenes loaded now (the base is reloaded by name anyway).
pub fn composition(session: *const Session) Composition {
    var result = Composition{};
    for (session.scene_set.slice()[@min(1, session.scene_set.count)..]) |*loaded| {
        result.paths[result.count] = PathBuffer.of(loaded.getPath());
        result.count += 1;
    }
    result.active = PathBuffer.of(session.scene_set.pathOf(session.scene_set.active));
    return result;
}

/// Load again what `composition` remembered and is not loaded yet (the
/// base's `SubScenes` already are), and make the same scene the edit target.
pub fn restoreComposition(session: *Session, remembered: *const Composition) void {
    for (remembered.paths[0..remembered.count]) |*path| {
        if (session.scene_set.indexOf(path.slice()) != null) continue;
        _ = loadAdditive(session, path.slice()) catch |err| {
            log.warn("{s} was loaded before the reload and did not load again ({s})", .{ path.slice(), @errorName(err) });
        };
    }
    if (session.scene_set.indexOf(remembered.active.slice())) |index| {
        session.scene_set.setActive(&session.world, session.scene_set.scenes[index].serial) catch {};
    }
}

/// **A loaded additive scene changed on disk**: stop play (the file is the
/// truth), then reload just that scene in place, keeping the live id of every
/// entity the file still has. A file that does not parse is one error line
/// and the previous entities stay.
pub fn reloadAdditive(session: *Session, requested: []const u8) void {
    const path = PathBuffer.of(requested);
    if (session.play_state != .stopped) {
        log.info("stopping play: {s} changed on disk", .{path.slice()});
        session.ops().setPlayState(.stopped) catch {};
    }
    const index = session.scene_set.indexOf(path.slice()) orelse return;
    const serial = session.scene_set.scenes[index].serial;
    // The error count starts again with a good reload (`Session.log_mark`).
    const log_mark = log_buffer.mark();
    var loaded = World.init(session.allocator);
    defer loaded.deinit();
    var diag = serialization.Diag{};
    readScene(session, path.slice(), &loaded, &diag) catch |err| {
        session.reload_failures += 1;
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: error: {s} (scene not reloaded; the previous world stays)", .{ path.slice(), detail });
        return;
    };
    var reuse = scene_set.reuseTable(session.allocator, &session.scene_set, &session.world, serial) catch return;
    defer reuse.deinit(session.allocator);
    _ = scene_set.destroyScene(session.allocator, &session.scene_set, &session.world, serial) catch return;
    const added = scene_set.merge(session.allocator, &session.world, &session.registry, &loaded, serial, &reuse) catch |err| {
        session.reload_failures += 1;
        log.err("{s}: error: {s} (scene not reloaded)", .{ path.slice(), @errorName(err) });
        return;
    };
    session.reloads += 1;
    session.log_mark = log_mark;
    session.log_mark_cause = .reload;
    log.info("scene reloaded: {s} ({d} entities)", .{ path.slice(), added });
}

// ─── Saving ─────────────────────────────────────────────────────────────────

/// Whether the session saves the whole world as ONE file, exactly as it did
/// before D19: nothing but an identity base is loaded.
pub fn savesWholeWorld(session: *const Session) bool {
    return session.scene_set.count == 0 or session.scene_set.baseIsIdentity();
}

/// Write loaded scene `index` to `target` (its own path, or a save-as):
/// its entities only, under its file ids, through the watcher's self-write
/// suppression.
pub fn saveLoaded(session: *Session, index: usize, target: []const u8) api.Error!void {
    const serial = session.scene_set.scenes[index].serial;
    const absolute = session.project.resolve(session.allocator, target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return fail("path escapes the project", target, error.IoFailed),
    };
    defer session.allocator.free(absolute);
    try scene_guard.check(session, target);
    var out = World.init(session.allocator);
    defer out.deinit();
    const report = try scene_set.extract(session.allocator, &session.scene_set, &session.world, &session.registry, serial, &out);
    if (report.cleared_references > 0) {
        log.warn("{s}: {d} entity field(s) point into another loaded scene and were saved as none (an id belongs to one file; across scenes, name the entity instead)", .{ target, report.cleared_references });
    }
    if (report.detached > 0) {
        log.warn("{s}: {d} entit{s} with a parent in another scene saved as root(s)", .{ target, report.detached, if (report.detached == 1) "y" else "ies" });
    }
    // Every prefab instance collapses back to its one entry, against
    // the library the instances were expanded from.
    var notes = prefab_mod.Notes.init(session.allocator);
    defer notes.deinit();
    const text = try prefab_mod.writeDocument(session.allocator, &session.prefabs, &out, &notes);
    defer session.allocator.free(text);
    for (notes.items()) |item| log.warn("{s}: {s}", .{ target, item.message });
    if (session.watcher) |watcher| watcher.expectWrite(target) catch |err| log.warn("save_scene: self-write not suppressed ({s})", .{@errorName(err)});
    prefab_ops.writeSceneBytes(session.io, absolute, text) catch |err| {
        scene_guard.noteFailedWrite(session, target, err);
        return fail("save_scene", @errorName(err), error.IoFailed);
    };
    session.scene_files.noteGood(target, text);
    if (session.watcher) |watcher| watcher.confirmWrite(target) catch {};
    log.info("scene saved: {s} ({d} entities)", .{ target, report.written });
}

/// `save_scene` with several scenes loaded: a loaded scene's own path writes
/// that scene; any other path is the base saved as (and renamed to) it.
pub fn saveScene(session: *Session, requested: []const u8) api.Error!void {
    // Refused, never cut: a cut name saved the base under a shortened path
    // without `.json` and pointed the session at it.
    if (requested.len > scene_set.max_path_len) return fail("save_scene: the path is longer than 127 bytes", requested, error.InvalidField);
    const path = PathBuffer.of(requested);
    if (session.scene_set.indexOf(path.slice())) |index| return saveLoaded(session, index, path.slice());
    try saveLoaded(session, 0, path.slice());
    try session.rememberScenePath(path.slice());
}

/// Every loaded scene to its own file (a checkpoint, `Ctrl+S`).
pub fn saveAll(session: *Session) api.Error!void {
    for (0..session.scene_set.count) |index| {
        const path = PathBuffer.of(session.scene_set.scenes[index].getPath());
        try saveLoaded(session, index, path.slice());
    }
}

// ─── Who a new entity belongs to ────────────────────────────────────────────

/// Which scene file `entity` is saved in and its id there, for `get_entity`:
/// "" and null while one identity base is all that is loaded (the live id is
/// the file id). The scene path is allocated with `allocator`.
pub fn whereIs(session: *const Session, allocator: Allocator, entity: world_mod.Entity) error{OutOfMemory}!struct { scene: []const u8, file_id: ?world_mod.Entity } {
    if (savesWholeWorld(session)) return .{ .scene = "", .file_id = null };
    const serial = scene_set.ownerOf(&session.scene_set, &session.world, entity);
    const path = session.scene_set.pathOf(serial);
    if (path.len == 0) return .{ .scene = "", .file_id = null };
    var file_id: ?world_mod.Entity = null;
    if (session.world.getComponent(entity, scene_set.SceneMember)) |member| {
        if (member.scene == serial and member.file_id != world_mod.null_entity) file_id = member.file_id;
    }
    if (file_id == null and serial == scene_set.base_serial) file_id = entity;
    return .{ .scene = try allocator.dupe(u8, path), .file_id = file_id };
}

/// Make `copy` belong to the scene `source` belongs to — a Spawner's copy, a
/// Shooter's bullet, a duplicated root — when the rules would put it
/// somewhere else. Nothing to do with one scene loaded.
pub fn claimLike(session: *Session, copy: world_mod.Entity, source: world_mod.Entity) void {
    if (session.scene_set.count < 2) return;
    if (!session.world.isAlive(copy) or !session.world.isAlive(source)) return;
    const wanted = scene_set.ownerOf(&session.scene_set, &session.world, source);
    if (scene_set.ownerOf(&session.scene_set, &session.world, copy) == wanted) return;
    session.world.setComponent(copy, scene_set.SceneMember, .{ .scene = wanted }) catch {};
}

/// Claim `root` and every descendant to belong to the same scene as `source`.
pub fn claimLikeTree(session: *Session, root: world_mod.Entity, source: world_mod.Entity) void {
    if (session.scene_set.count < 2) return;
    if (!session.world.isAlive(root) or !session.world.isAlive(source)) return;
    claimLike(session, root, source);
    var stack: [64]world_mod.Entity = undefined;
    var top: usize = 1;
    stack[0] = root;
    while (top > 0) {
        top -= 1;
        const curr = stack[top];
        for (session.world.getChildren(curr) orelse &.{}) |child| {
            claimLike(session, child, source);
            if (top < stack.len) {
                stack[top] = child;
                top += 1;
            }
        }
    }
}

/// Mark `entity` (and its subtree) as belonging to the persistent base scene
/// (`persistent = true`) so additive/swap unloads leave it alive, or attach it
/// to the active scene (`persistent = false`).
pub fn setPersistent(session: *Session, entity: world_mod.Entity, persistent: bool) bool {
    if (!session.world.isAlive(entity)) return false;
    const target_serial = if (persistent) scene_set.base_serial else session.scene_set.active;
    var stack: [64]world_mod.Entity = undefined;
    var top: usize = 1;
    stack[0] = entity;
    while (top > 0) {
        top -= 1;
        const curr = stack[top];
        if (persistent) {
            session.world.setComponent(curr, scene_set.SceneMember, .{ .scene = scene_set.base_serial }) catch {};
        } else if (session.scene_set.count >= 2) {
            session.world.setComponent(curr, scene_set.SceneMember, .{ .scene = target_serial }) catch {};
        } else {
            session.world.removeComponent(curr, scene_set.SceneMember);
        }
        for (session.world.getChildren(curr) orelse &.{}) |child| {
            if (top < stack.len) {
                stack[top] = child;
                top += 1;
            }
        }
    }
    return true;
}

/// After a reparent: the moved subtree follows its new parent's scene.
pub fn afterReparent(session: *Session, entity: world_mod.Entity) void {
    if (session.scene_set.count < 2) return;
    scene_set.followParent(session.allocator, &session.scene_set, &session.world, entity) catch {};
}

// ─── Performing the frame's requests ────────────────────────────────────────

/// One scene change a row, a `SceneLoader` or a script asked for, performed
/// after the frame. `swap` loads the new scene and unloads the scene the
/// asking entity was in (resolved BEFORE anything changes). Returns whether
/// the scene change happened, so the caller starts the fade in only then.
pub fn perform(session: *Session, request: *const reactions.SceneRequest) bool {
    const path = request.getPath();
    switch (request.mode) {
        .replace => {
            // The new scene starts at frame zero, but these are still
            // consecutive steps of the same game.
            const photo_limits = session.photos.limits;
            session.ops().loadScene(path) catch |err| {
                log.err("reaction: cannot load scene \"{s}\" ({s})", .{ path, @errorName(err) });
                return false;
            };
            session.photos.limits = photo_limits;
        },
        .additive => {
            _ = loadAdditive(session, path) catch |err| {
                log.err("reaction: cannot load scene \"{s}\" additively ({s})", .{ path, @errorName(err) });
                return false;
            };
        },
        .unload => {
            unload(session, path) catch |err| {
                log.err("reaction: cannot unload scene \"{s}\" ({s})", .{ path, @errorName(err) });
                return false;
            };
        },
        .swap => {
            // Whose level is being left, before the new one comes in.
            const leaving = if (session.world.isAlive(request.source))
                PathBuffer.of(session.scene_set.pathOf(scene_set.ownerOf(&session.scene_set, &session.world, request.source)))
            else
                PathBuffer{};
            _ = loadAdditive(session, path) catch |err| {
                log.err("reaction: cannot load scene \"{s}\" ({s})", .{ path, @errorName(err) });
                return false;
            };
            if (leaving.len == 0 or scene_set.samePath(leaving.slice(), path)) {
                log.warn("swap to {s}: the asking entity is in no loaded scene, so nothing was unloaded", .{path});
                return true;
            }
            unload(session, leaving.slice()) catch |err| {
                log.err("swap to {s}: cannot unload {s} ({s})", .{ path, leaving.slice(), @errorName(err) });
            };
        },
    }
    return true;
}

// ─── The fade, drawn ────────────────────────────────────────────────────────

/// **The transition as one more screen node**: a full-window fill in the
/// fade's colour at its strength, or null when nothing is fading. The one
/// screen overlay route appends it LAST (`gpu/screen_overlay.zig`), so the
/// editor's preview, `zigame run` and every screenshot draw it in front of
/// the world, the HUD and every screen alike.
pub fn fadeNode(session: *const Session, width: u32, height: u32) ?ui_layout.Node {
    const fade = tick_ops.curtain(session);
    if (fade.alpha <= 0) return null;
    const alpha = std.math.clamp(fade.alpha, 0, 1) * std.math.clamp(fade.color[3], 0, 1);
    return .{
        .kind = .screen,
        .name = "scene fade",
        .rect = .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = @floatFromInt(height) },
        .dim = alpha,
        .color = .{ fade.color[0], fade.color[1], fade.color[2], alpha },
    };
}

// ─── The scene-file ops ─────────────────────────────────────────────────────

/// Free a `listScenes` result.
pub fn freeSceneList(allocator: Allocator, list: []api.SceneInfo) void {
    for (list) |row| allocator.free(row.path);
    allocator.free(list);
}

/// Free a `renameScene` result.
pub fn freeRenameResult(allocator: Allocator, result: api.RenameSceneResult) void {
    for (result.files) |item| allocator.free(item);
    allocator.free(result.files);
    for (result.mentions) |item| allocator.free(item);
    allocator.free(result.mentions);
}

pub fn opListScenes(ctx: *anyopaque, allocator: Allocator) api.Error![]api.SceneInfo {
    const session = from(ctx);
    const files = try scene_files.listFiles(allocator, &session.project, "scenes", ".json");
    defer scene_files.freeList(allocator, files);
    var rows: std.ArrayList(api.SceneInfo) = .empty;
    errdefer {
        for (rows.items) |row| allocator.free(row.path);
        rows.deinit(allocator);
    }
    for (files) |path| try rows.append(allocator, try describe(session, allocator, path));
    // A loaded scene that is not under scenes/ (a screen opened for editing,
    // a snapshot) is listed too: it is loaded, so it is a scene right now.
    for (session.scene_set.slice()) |*loaded| {
        var listed = false;
        for (files) |path| {
            if (scene_set.samePath(path, loaded.getPath())) listed = true;
        }
        if (!listed) try rows.append(allocator, try describe(session, allocator, loaded.getPath()));
    }
    return rows.toOwnedSlice(allocator);
}

fn describe(session: *const Session, allocator: Allocator, path: []const u8) api.Error!api.SceneInfo {
    const index = session.scene_set.indexOf(path);
    const serial: ?scene_set.Serial = if (index) |at| session.scene_set.scenes[at].serial else null;
    return .{
        .path = try allocator.dupe(u8, path),
        .loaded = index != null,
        .base = index != null and index.? == 0,
        .active = serial != null and serial.? == session.scene_set.active,
        .start = scene_set.samePath(path, session.project.defaultScenePath()),
        .entities = if (serial) |value| @intCast(@min(scene_set.countOf(&session.scene_set, &session.world, value), std.math.maxInt(u32))) else 0,
    };
}

/// The name a new scene file may have, or a logged refusal.
fn checkNewPath(session: *const Session, comptime what: []const u8, path: []const u8) api.Error!void {
    if (!scene_files.isScenePath(path)) return fail(what ++ ": a new scene is scenes/<name>.json (forward slashes, at most 47 bytes)", path, error.InvalidField);
    if (session.project.exists(path)) return fail(what ++ ": that file exists already", path, error.InvalidField);
}

pub fn opCreateScene(ctx: *anyopaque, path: []const u8) api.Error!void {
    const session = from(ctx);
    try checkNewPath(session, "create_scene", path);
    const json = try scene_files.emptySceneJson(session.allocator, &session.registry);
    defer session.allocator.free(json);
    session.project.writeFile(path, json) catch |err| return fail("create_scene: write", @errorName(err), error.IoFailed);
    log.info("scene created: {s}", .{path});
}

pub fn opDuplicateScene(ctx: *anyopaque, request: api.DuplicateSceneRequest) api.Error!void {
    const session = from(ctx);
    try checkNewPath(session, "duplicate_scene", request.to);
    const bytes = session.project.readFile(session.allocator, request.from, serialization.max_scene_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return fail("duplicate_scene: no such file", request.from, error.NotFound),
        else => return fail("duplicate_scene: read", @errorName(err), error.IoFailed),
    };
    defer session.allocator.free(bytes);
    // It must be a scene: a copy of something that does not load is a file
    // nobody can open. Loaded as a load does, prefab instances expanded.
    var probe = World.init(session.allocator);
    defer probe.deinit();
    var library = scene_files.projectLibrary(session.allocator, &session.project, &session.registry);
    defer library.deinit();
    var diag = serialization.Diag{};
    prefab_mod.loadText(&library, &probe, bytes, &diag, null) catch |err| return mapFileError("duplicate_scene", request.from, err, &diag);
    session.project.writeFile(request.to, bytes) catch |err| return fail("duplicate_scene: write", @errorName(err), error.IoFailed);
    log.info("scene copied: {s} -> {s}", .{ request.from, request.to });
}

pub fn opSetStartScene(ctx: *anyopaque, path: []const u8) api.Error!void {
    const session = from(ctx);
    if (!std.mem.endsWith(u8, path, ".json")) return fail("set_start_scene: a scene is a .json file", path, error.InvalidField);
    if (!session.project.exists(path)) return fail("set_start_scene: no such file", path, error.NotFound);
    var value: std.Io.Writer.Allocating = .init(session.allocator);
    defer value.deinit();
    value.writer.print("{f}", .{std.json.fmt(path, .{})}) catch return error.OutOfMemory;
    session.project.setManifestKey(session.allocator, "default_scene", value.written()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("set_start_scene: project.json", @errorName(err), error.IoFailed),
    };
    log.info("start scene: {s}", .{path});
}

pub fn opSetActiveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
    const session = from(ctx);
    const index = session.scene_set.indexOf(path) orelse return fail("set_active_scene: not loaded", path, error.NotFound);
    try session.scene_set.setActive(&session.world, session.scene_set.scenes[index].serial);
    log.info("new entities go into {s}", .{path});
}

pub fn opDeleteScene(ctx: *anyopaque, request: api.DeleteSceneRequest) api.Error!void {
    const session = from(ctx);
    if (!std.mem.endsWith(u8, request.path, ".json")) return fail("delete_scene: a scene is a .json file", request.path, error.InvalidField);
    if (!session.project.exists(request.path)) return fail("delete_scene: no such file", request.path, error.NotFound);
    if (session.scene_set.indexOf(request.path) != null) return fail("delete_scene: it is loaded; load another scene first", request.path, error.InvalidField);
    if (scene_set.samePath(request.path, session.project.defaultScenePath())) return fail("delete_scene: it is the start scene; set another first", request.path, error.InvalidField);
    if (!request.force) {
        const users = try scene_files.usersOf(session.allocator, &session.project, &session.registry, request.path);
        defer scene_files.freeList(session.allocator, users);
        if (users.len > 0) {
            log.err("delete_scene: {s} is named by {d} file(s), first {s} (--force deletes it anyway)", .{ request.path, users.len, users[0] });
            return error.InvalidField;
        }
    }
    const absolute = session.project.resolve(session.allocator, request.path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return fail("path escapes the project", request.path, error.IoFailed),
    };
    defer session.allocator.free(absolute);
    std.Io.Dir.cwd().deleteFile(session.io, absolute) catch |err| return fail("delete_scene", @errorName(err), error.IoFailed);
    log.info("scene deleted: {s}", .{request.path});
}

/// **Rename a scene file and every reference to it.** Refused while playing
/// (the Play snapshot names the old path). The loaded scenes are saved first
/// so the files on disk are the live world, then every file is rewritten and
/// the loaded composition is reloaded from disk under the new name.
pub fn opRenameScene(ctx: *anyopaque, allocator: Allocator, request: api.RenameSceneRequest) api.Error!api.RenameSceneResult {
    const session = from(ctx);
    if (session.play_state != .stopped) return fail("rename_scene", "the game is playing; press Stop first", error.PlayInProgress);
    if (request.from.len > scene_set.max_path_len or request.to.len > scene_set.max_path_len) {
        return fail("rename_scene: a path is longer than 127 bytes", request.from, error.InvalidField);
    }
    const old = PathBuffer.of(request.from);
    const new = PathBuffer.of(request.to);
    if (!session.project.exists(old.slice())) return fail("rename_scene: no such file", old.slice(), error.NotFound);
    if (!scene_files.isRenamablePath(old.slice())) return fail("rename_scene: only a scene (scenes/) or a screen (ui/) is renamed here", old.slice(), error.InvalidField);
    if (!scene_files.isRenamablePath(new.slice()) or new.len > components.reactions.max_target_len) {
        return fail("rename_scene: the new name is scenes/ or ui/ <name>.json, forward slashes, no quote, at most 47 bytes", new.slice(), error.InvalidField);
    }
    if (session.project.exists(new.slice())) return fail("rename_scene: that file exists already", new.slice(), error.InvalidField);

    // The files on disk become the live world first, so nothing unsaved is
    // lost by the reload at the end.
    const was_loaded = session.scene_set.count > 0;
    if (was_loaded) {
        if (savesWholeWorld(session)) {
            const current = PathBuffer.of(session.scene_path orelse "");
            try session.ops().saveScene(current.slice());
        } else try saveAll(session);
    }
    var remembered = composition(session);
    for (remembered.paths[0..remembered.count]) |*path| {
        if (scene_set.samePath(path.slice(), old.slice())) path.* = new;
    }
    if (scene_set.samePath(remembered.active.slice(), old.slice())) remembered.active = new;

    // The file itself.
    const old_absolute = session.project.resolve(session.allocator, old.slice()) catch return error.OutOfMemory;
    defer session.allocator.free(old_absolute);
    const new_absolute = session.project.resolve(session.allocator, new.slice()) catch return error.OutOfMemory;
    defer session.allocator.free(new_absolute);
    if (std.fs.path.dirname(new_absolute)) |parent| std.Io.Dir.cwd().createDirPath(session.io, parent) catch {};
    std.Io.Dir.renameAbsolute(old_absolute, new_absolute, session.io) catch |err| return fail("rename_scene: move", @errorName(err), error.IoFailed);

    // Every reference, then the manifest.
    var report = scene_files.Report{};
    defer report.deinit(allocator);
    scene_files.renameReferences(allocator, &session.project, &session.registry, old.slice(), new.slice(), &report) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathTooLong => return fail("rename_scene: a field naming it cannot hold the new name", new.slice(), error.InvalidField),
    };
    if (scene_set.samePath(session.project.defaultScenePath(), old.slice())) {
        try opSetStartScene(ctx, new.slice());
        report.references += 1;
        try report.files.append(allocator, try allocator.dupe(u8, "project.json"));
    }
    for (report.unreadable.items) |rel| log.warn("rename_scene: {s} could not be read, so its references were not checked", .{rel});
    // Our own writes are not edits on disk to hot-reload.
    if (session.watcher) |watcher| {
        watcher.expectWrite(new.slice()) catch {};
        watcher.confirmWrite(new.slice()) catch {};
        for (report.files.items) |rel| {
            watcher.expectWrite(rel) catch {};
            watcher.confirmWrite(rel) catch {};
        }
    }

    // The live world follows the files.
    if (was_loaded) {
        const base = PathBuffer.of(session.scene_path orelse "");
        const reload_path = if (scene_set.samePath(base.slice(), old.slice())) new else base;
        session.ops().loadScene(reload_path.slice()) catch |err| log.err("rename_scene: {s} did not reload ({s})", .{ reload_path.slice(), @errorName(err) });
        restoreComposition(session, &remembered);
    }
    log.info("scene renamed: {s} -> {s} ({d} references in {d} files)", .{ old.slice(), new.slice(), report.references, report.files.items.len });

    const files = try report.files.toOwnedSlice(allocator);
    errdefer scene_files.freeList(allocator, files);
    const mentions = try report.mentions.toOwnedSlice(allocator);
    return .{ .files = files, .references = report.references, .mentions = mentions };
}

test {
    _ = @import("scene_ops_tests.zig");
}

//! **The open scene's file** (docs/PROJECT_FORMAT.md): loading it into the
//! live world, saving it (the play snapshot while the game plays), reloading
//! it from disk, and its JSON. Several scenes at once are `scene_ops.zig`;
//! `Session` wires these into its vtable and keeps the public ones as methods.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const play_changes_mod = @import("play_changes.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const serialization = @import("../scene/serialization.zig");
const scene_ops = @import("scene_ops.zig");
const scene_guard = @import("scene_guard.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const crowd_ops = @import("crowd_ops.zig");
const cloth_ops = @import("cloth_ops.zig");
const effect_ops = @import("effect_ops.zig");
const play_ops = @import("play_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const physics_ops = @import("physics_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const audio_ops = @import("audio_ops.zig");
const input_ops = @import("input_ops.zig");
const screen_ops = @import("screen_ops.zig");
const harness_ops = @import("harness_ops.zig");
const script_ops = @import("script_ops.zig");
const log_buffer = @import("log_buffer.zig");
const prefab_mod = @import("../scene/prefab.zig");
const usage = @import("../assets/usage.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Reload the open scene file from disk into the live world — what the
/// watcher does when the file changes. Stops play first (the snapshot is
/// dropped: the file is the truth now). On a bad file one error line names
/// the file and the problem and the previous world stays.
pub fn reloadScene(self: *Session) api.Error!void {
    const current = self.scene_path orelse return error.NotFound;
    // `loadSceneFile` replaces `scene_path`; keep our own copy of the name.
    const path = self.allocator.dupe(u8, current) catch return error.OutOfMemory;
    defer self.allocator.free(path);
    if (self.play_state != .stopped) {
        log.info("stopping play: {s} changed on disk", .{path});
        try self.ops().setPlayState(.stopped);
    }
    // The other loaded scenes come back too: an undo or a rollback
    // may have changed any of them, and the file is the truth for all.
    const composition = scene_ops.composition(self);
    // The error count starts again with a good reload, from before the load:
    // the new scene's own errors count (`Session.log_mark`).
    const log_mark = log_buffer.mark();
    var diag = serialization.Diag{};
    loadSceneFile(self, path, &diag) catch |err| {
        self.reload_failures += 1;
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: error: {s} (scene not reloaded; the previous world stays)", .{ path, detail });
        return classifySceneFileError(err);
    };
    self.reloads += 1;
    self.log_mark = log_mark;
    self.log_mark_cause = .reload;
    log.info("scene reloaded: {s} ({d} entities)", .{ path, self.world.entityCount() });
    scene_ops.loadSubScenes(self);
    scene_ops.restoreComposition(self, &composition);
}

/// Load the project's default scene (`loadScene` on `Project.defaultScenePath`).
pub fn loadDefaultScene(self: *Session) api.Error!void {
    return self.ops().loadScene(self.project.defaultScenePath());
}

/// Replace the world with `fresh` (keeping the World's address stable for the
/// preview) and reset play state.
pub fn adoptWorld(self: *Session, fresh: World) void {
    // **A scene load spends every input edge** (docs/UI.md -> "Pausing and
    // capturing"). What is held right now — the click or the Enter that
    // asked for this load, a movement key — stays held across it but is
    // not new on the next scene's first frame: the scripts' stop clears
    // the snapshot, the host re-feeds what is down, and a cleared key
    // re-fed is a PRESS. Retry pressed Retry again on frame 0 of the
    // reloaded scene, for ever (the coordinator's closing drive,
    // 2026-09-24). A held menu direction does not step either.
    var carried = input_ops.HeldAcross{};
    carried.take(self);
    const directions_held = input_ops.heldDirections(self);
    script_ops.stopScripts(self);
    // Carried BEFORE `resetHarness`: an INJECTED hold is released there,
    // and that release has to win over the carry.
    carried.putBack(self);
    physics_ops.resetPhysics(self);
    audio_ops.stopAudio(self);
    self.world.deinit();
    self.world = fresh;
    procgen_ops.tellSky(self);
    play_ops.dropSnapshot(self);
    // One world, one scene: whatever `scene_path` names is its base, with
    // its file ids as the live ids.
    if (self.scene_path) |path| self.scene_set.reset(path) else self.scene_set.clear();
    self.play_state = .stopped;
    self.elapsed = 0;
    self.clock_ahead = 0;
    // A load is a stop: settings held for one apply here too.
    hot_reload_ops.applyHeld(self);
    harness_ops.resetHarness(self);
    // The crowds are made with the world, not on the first frame after
    // it: a `get_state` or a watch right after a load reads the same
    // digest as one frame later (docs/SCALE.md).
    crowd_ops.sync(self);
    cloth_ops.syncStopped(self);
    effect_ops.syncStopped(self, true);
    // A screen belongs to the scene that lists it, so a new world means a
    // new stack: everything up comes down, and whatever this scene says
    // comes up on start goes up (docs/UI.md -> "Screens").
    screen_ops.resetScreens(self);
    // A direction held across the load has already stepped: it waits for
    // the repeat delay like any held direction, never steps on frame 0.
    for (directions_held, &self.ui_repeat.held) |held, *frames| {
        if (held) frames.* = 1;
    }
}

/// Adopt `path` as the scene this session has open.
///
/// ⚠ **`path` may BE `self.scene_path`.** The editor's `Ctrl+S` reads the
/// open scene's name off the session and hands it straight back to
/// `ops.saveScene`, so the argument and the field can be the same
/// allocation. Duping and then freeing "the old one" therefore freed the
/// CALLER's slice, and the very next line — `log.info("scene saved: {s}")` —
/// read it: a segfault inside `memcpy` from `std.Io.Writer.write`, or a
/// status strip reading `Saved UUUU…` when the freed page had been reused
/// (gate run 2026-09-04, `editor_stderr.log:635`).
///
/// Nothing to do when the name is already the one we hold, which is both
/// the aliasing case and the common one.
pub fn rememberScenePath(self: *Session, path: []const u8) error{OutOfMemory}!void {
    if (self.scene_path) |old| {
        if (std.mem.eql(u8, old, path)) return;
    }
    const copy = try self.allocator.dupe(u8, path);
    if (self.scene_path) |old| self.allocator.free(old);
    self.scene_path = copy;
    // The base of the scene set is the scene the session names.
    if (self.scene_set.count == 0) self.scene_set.reset(copy) else self.scene_set.setPathAt(0, copy);
}

/// Read the scene file at the project-relative `path` into a fresh world and
/// adopt it; the world is untouched on any failure. Logs nothing: the
/// callers word the failure (`opLoadScene` per error, `reloadScene` as one
/// diagnostic line). `diag` carries the loader's message on a format error.
fn loadSceneFile(self: *Session, path: []const u8, diag: *serialization.Diag) !void {
    const bytes = try self.project.readFile(self.allocator, path, serialization.max_scene_bytes);
    defer self.allocator.free(bytes);
    try loadSceneText(self, path, bytes, diag);
    // `scene_path`, not `path`: the caller may have passed the buffer the load
    // just replaced.
    if (self.scene_path) |loaded| self.scene_files.noteGood(loaded, bytes);
}

/// `loadSceneFile` with the text already in hand — the scene named `path`
/// as some other source has it (`restartFromCheckpoint` reads it out of
/// the last commit). The same world swap, prefab expansion and harness
/// reset as a load from disk.
pub fn loadSceneText(self: *Session, path: []const u8, bytes: []const u8, diag: *serialization.Diag) !void {
    var fresh = World.init(self.allocator);
    errdefer fresh.deinit();
    // Prefab instances expand here. The library
    // the world is built from replaces the session's only once the load
    // has worked, so a failed load never separates the live world from the
    // prefab texts its instances were expanded from.
    var library = prefab_ops.newPrefabLibrary(self);
    errdefer library.deinit();
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    try prefab_mod.loadText(&library, &fresh, bytes, diag, &notes);
    prefab_ops.logPrefabNotes(path, &notes);
    self.prefabs.deinit();
    self.prefabs = library;
    adoptWorld(self, fresh);
    procgen_ops.noteFilesOrigin(self);
    // A scene load is the moment the project is re-read, so an edited
    // `project.json` input map is in force from the next Play.
    self.reloadInputMap();
    try rememberScenePath(self, path);
    // Play-mode changes waiting for Keep were made in ONE scene. A reload
    // of that scene keeps them (a hot reload, an undo: the ids still mean
    // the same entities); a load of another — a `SceneLoader` mid-play
    // lands here too — forgets them, or Keep would write level one's ids
    // into level two.
    if (!self.play_changes.isEmpty() and self.play_changes.scene != play_changes_mod.sceneKey(path)) {
        log.info("forgot {d} play-mode change(s): they were made in another scene", .{self.play_changes.count()});
        self.play_changes.clear();
    }
}

/// The `api.Error` a `loadSceneFile` failure maps to (no logging).
pub fn classifySceneFileError(err: anyerror) api.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.PrefabNotFound => error.NotFound,
        error.PrefabCycle, error.InvalidPrefab => error.InvalidJson,
        error.UnknownComponent => error.InvalidComponent,
        error.UnknownField, error.InvalidValue => error.InvalidField,
        error.InvalidJson, error.UnsupportedVersion, error.InvalidEntity, error.DuplicateEntity, error.UnknownParent, error.HierarchyCycle, error.TooManyChildren => error.InvalidJson,
        else => error.IoFailed,
    };
}

/// The `loadScene` op: `Session.ops()` calls it through the vtable.
pub fn opLoadScene(ctx: *anyopaque, path: []const u8) api.Error!void {
    const self = from(ctx);
    var diag = serialization.Diag{};
    loadSceneFile(self, path, &diag) catch |err| {
        switch (err) {
            error.OutOfMemory, error.PathEscapesProject, error.FileNotFound => {},
            // The world stays what it was, so no save may put it there.
            else => self.scene_files.noteUnread(path),
        }
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => return fail("path escapes the project", path, error.IoFailed),
            error.FileNotFound => return fail("load_scene: no such file", path, error.NotFound),
            error.PrefabNotFound => return fail("load_scene", diag.message(), error.NotFound),
            error.PrefabCycle, error.InvalidPrefab => return fail("load_scene", diag.message(), error.InvalidJson),
            error.InvalidJson, error.UnsupportedVersion, error.InvalidEntity, error.DuplicateEntity, error.UnknownParent, error.HierarchyCycle, error.TooManyChildren, error.UnknownComponent, error.UnknownField, error.InvalidValue => return Session.mapLoadError(@errorCast(err), &diag),
            else => return fail("load_scene", @errorName(err), error.IoFailed),
        }
    };
    self.event_log.recordFmt(.scene_load, null, "", "{{\"path\":{f},\"entities\":{d}}}", .{ std.json.fmt(path, .{}), self.world.entityCount() });
    log.info("scene loaded: {s} ({d} entities)", .{ path, self.world.entityCount() });
    // A persistent start scene brings its levels.
    scene_ops.loadSubScenes(self);
}

/// The `saveScene` op: `Session.ops()` calls it through the vtable.
pub fn opSaveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
    const self = from(ctx);
    // Several scenes (or a promoted base): each to its own file.
    if (!sceneSavesWholeWorld(self)) {
        // ⚠ Never the running frame (see `sceneWorld`). Several scenes are
        // written from the live set's membership, which is the running
        // game's, so while it plays there is nothing right to write.
        if (self.play_state != .stopped) return fail("save_scene", "several scenes are loaded and the game is playing: stop it first (a save never writes the running frame)", error.PlayInProgress);
        return scene_ops.saveScene(self, path);
    }
    const absolute = try self.resolveInside(path);
    defer self.allocator.free(absolute);
    try scene_guard.check(self, path);
    // Our own write must not come back as a hot reload (which would also stop play).
    if (self.watcher) |watcher| watcher.expectWrite(path) catch |err| log.warn("save_scene: self-write not suppressed ({s})", .{@errorName(err)});
    // Stopped, the live world; playing, the world Stop will restore.
    var scene_world: World = undefined;
    const world = try sceneWorld(self, &scene_world);
    defer if (world != &self.world) scene_world.deinit();
    // Every prefab instance collapses back to its entry;
    // a world with none is written exactly as it always was.
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    const text = try prefab_mod.writeDocument(self.allocator, &self.prefabs, world, &notes);
    defer self.allocator.free(text);
    prefab_ops.writeSceneBytes(self.io, absolute, text) catch |err| {
        scene_guard.noteFailedWrite(self, path, err);
        return fail("save_scene", @errorName(err), error.IoFailed);
    };
    self.scene_files.noteGood(path, text);
    prefab_ops.logPrefabNotes(path, &notes);
    if (self.watcher) |watcher| watcher.confirmWrite(path) catch {};
    const entities = world.entityCount();
    if (self.play_state != .stopped) {
        // The open scene is the one Stop returns to; a save while the game
        // plays writes the file and changes nothing about what is open.
        log.info("scene saved while playing: {s} ({d} entities, as they stand when the game stops)", .{ path, entities });
        return;
    }
    try rememberScenePath(self, path);
    // ⚠ Not `path`: after `rememberScenePath` the argument is not this
    // function's to read — the caller may have handed us the very buffer the
    // session owns. `self.scene_path` is the copy that is certainly alive.
    const saved = self.scene_path orelse "the scene";
    log.info("scene saved: {s} ({d} entities)", .{ saved, entities });
}

/// **The world a scene file is written from**.
/// Stopped, the live one. While the
/// scene plays or is paused, the world Stop will restore — the snapshot
/// Play took, with the agent's edits since (`editSnapshot`) — parsed into
/// `scratch`, which the caller deinits when the answer is not
/// `&self.world`. **Never the running simulation**: the chat checkpoints
/// every agent turn, and a turn sent while the ball bounced used to commit
/// the ball wherever physics had it on that frame (the Phase 16 gate read
/// y = 0.98 for a ball that starts at 3).
fn sceneWorld(self: *Session, scratch: *World) api.Error!*World {
    if (self.play_state == .stopped) return &self.world;
    const json = self.snapshot orelse return fail("save_scene", "a rollback match took a change of level back, and the scene as it was at Play went with it: press Stop first (a save never writes the running frame)", error.PlayInProgress);
    scratch.* = World.init(self.allocator);
    errdefer scratch.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, scratch, &self.registry, json, &diag) catch |err| return Session.mapLoadError(err, &diag);
    return scratch;
}

/// Whether the scene files are written from one world
/// (`scene_ops.savesWholeWorld`) — while the game plays, as the scenes
/// stood at Play: a level a door loaded mid-game is not the scene's.
pub fn sceneSavesWholeWorld(self: *const Session) bool {
    if (self.play_state != .stopped) {
        if (self.scene_set_snapshot) |*captured| return captured.set.count == 0 or captured.set.baseIsIdentity();
    }
    return scene_ops.savesWholeWorld(self);
}

/// **The scenes that are open, as a save would write them now**, for whoever
/// asks what uses a file of the project (`assets/usage.zig`): what is in all of
/// them under the first one's path, and nothing more under the others'. With
/// `saved_too` what their files say counts besides, for a deletion that nothing
/// brings back. None when nothing was opened: the files are all there is.
pub fn openScenes(self: *Session, arena: Allocator, saved_too: bool) api.Error![]const usage.Open {
    const loaded = self.scene_set.slice();
    if (loaded.len == 0 and self.scene_path == null and self.world.entityCount() == 0) return &.{};
    var scene_world: World = undefined;
    const world = try sceneWorld(self, &scene_world);
    defer if (world != &self.world) scene_world.deinit();
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    const first = if (loaded.len > 0) loaded[0].getPath() else self.scene_path orelse "";
    const path = if (self.play_state == .stopped) first else self.snapshot_scene_path orelse first;
    const open = try arena.alloc(usage.Open, @max(loaded.len, 1));
    open[0] = .{ .path = try arena.dupe(u8, path), .text = try prefab_mod.writeDocument(arena, &self.prefabs, world, &notes), .saved_too = saved_too };
    if (loaded.len > 1) for (loaded[1..], open[1..]) |*scene, *slot| {
        slot.* = .{ .path = try arena.dupe(u8, scene.getPath()), .text = "", .saved_too = saved_too };
    };
    return open;
}

/// The whole live world as one scene document, prefab instances collapsed
/// to their entries — the bytes `save_scene` would write, written nowhere
/// and remembering nothing.
pub fn opSceneJson(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    var notes = prefab_mod.Notes.init(self.allocator);
    defer notes.deinit();
    return prefab_mod.writeDocument(allocator, &self.prefabs, &self.world, &notes);
}

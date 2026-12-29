//! **Saved games** (docs/PROJECT_FORMAT.md -> "Saves"): where a slot lives,
//! the `save_game` / `load_game` / `list_saves` / `delete_save` ops, and the
//! scripts' `zigame.save.*`, which go through exactly the same paths.
//! `Session` wires the ops into its vtable.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const reactions_mod = @import("../components/reactions.zig");
const variables_mod = @import("../components/variables.zig");
const quests_mod = @import("../components/quests.zig");
const environment_mod = @import("../components/environment.zig");
const save_mod = @import("../save/save.zig");
const sample = @import("../save/sample.zig");
const save_paths = @import("../save/paths.zig");
const procgen_ops = @import("procgen_ops.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const behaviour = @import("../project/behaviour.zig");
const story_ops = @import("story_ops.zig");
const nav_ops = @import("nav_ops.zig");
const Told = @import("../nav/told.zig").Told;
const manifest_engine_version = @import("../project/manifest.zig").engine_version;
const project_mod = @import("../project/project.zig");
const newer_file = @import("../project/newer_file.zig");
const files_mod = @import("../project/upgrade_files.zig");
const scratch_dir = @import("../util/scratch_dir.zig");
const whole_file = @import("../util/whole_file.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

pub const max_slot_len = save_mod.max_slot_len;
/// What a `scratchFolder` is called before its time.
const scratch_kind = "saves";

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

// ─── `zigame.save.*` (docs/SCRIPTING.md) ────────────────────────────
// Each one is the op a person's CLI call and the agent's MCP tool take, so
// "the script saved it" and "I saved it" mean exactly the same thing.

/// `zigame.save` writing a slot: the `save_game` op. False when it failed.
pub fn scriptSaveWrite(ctx: *anyopaque, slot: []const u8) bool {
    const self = from(ctx);
    self.ops().saveGame(.{ .slot = slot }) catch return false;
    return true;
}

/// `zigame.save` reading a slot: defers until end-of-script-phase when called
/// from inside a running Lua callback (so a load never tears down the world
/// while scripts are iterating) and to the end of an agent's chunk (so one that
/// fails has loaded nothing, `run_lua_ops.run`), or runs immediately otherwise.
/// False when the slot name is invalid or the file does not exist.
pub fn scriptSaveRead(ctx: *anyopaque, slot: []const u8) bool {
    const self = from(ctx);
    const path = savePath(self, self.allocator, slot) catch return false;
    defer self.allocator.free(path);
    const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch return false;
    file.close(self.io);
    if (self.scripts) |scripts| {
        if (scripts.current != null or scripts.writing_calls != null) {
            const len = @min(slot.len, save_mod.max_slot_len);
            @memcpy(self.pending_save_load[0..len], slot[0..len]);
            self.pending_save_load[len] = 0;
            self.pending_save_load_len = @intCast(len);
            return true;
        }
    }
    self.ops().loadGame(slot) catch return false;
    return true;
}

/// `zigame.save` deleting a slot: the `delete_save` op. False when it failed.
pub fn scriptSaveDelete(ctx: *anyopaque, slot: []const u8) bool {
    const self = from(ctx);
    self.ops().deleteSave(slot) catch return false;
    return true;
}

/// `zigame.save`'s slot count: how many `list_saves` answers (0 on a failure). A script asks for the names alone, so no
/// save is read for it: one with much changed fur has tens of megabytes.
pub fn scriptSaveCount(ctx: *anyopaque) usize {
    const self = from(ctx);
    const stamps = scriptStamps(self) catch return 0;
    defer SaveStamp.free(self.allocator, stamps);
    return stamps.len;
}

fn scriptStamps(self: *Session) ![]SaveStamp {
    const root = try saveRoot(self, self.allocator);
    defer self.allocator.free(root);
    return stampsOf(self, self.allocator, root);
}

/// `zigame.save`'s slot name at `index`, copied into `buffer` (empty past the end).
pub fn scriptSaveSlotAt(ctx: *anyopaque, index: usize, buffer: []u8) []const u8 {
    const self = from(ctx);
    const stamps = scriptStamps(self) catch return buffer[0..0];
    defer SaveStamp.free(self.allocator, stamps);
    if (index >= stamps.len) return buffer[0..0];
    const name = std.fs.path.stem(stamps[index].name);
    const length = @min(name.len, buffer.len);
    @memcpy(buffer[0..length], name[0..length]);
    return buffer[0..length];
}

/// `list_snapshots`: what is in `snapshots/`, from the headers alone.
/// A file that cannot be read is listed with its `reason` — the point of a
/// list is to see what is there, and a broken snapshot is the one you most
/// want to know about.
// ─── Saved games (docs/PROJECT_FORMAT.md -> "Saves") ────────────────

/// **Where this session's saves live** (owned; caller frees).
///
/// Under the project while the project is writable — the editor, `zigame
/// run` on a project you have — and in the per-user data directory when it
/// is not. A packaged game opens its project read-only
/// (`side_files = false`, docs/PACKAGING.md → "A shipped game is
/// read-only"), so this is not a preference: it is the only place a
/// shipped game is allowed to write.
///
/// The project's `saves/` is a stranger's folder like any other: `git clone`
/// keeps symbolic links, and `saves -> ~/.config/Code/User` would have
/// `save_game {"slot":"settings"}` (or a timer reaction on Play) overwrite,
/// and `delete_save` delete, a file outside the project. So it goes through
/// the write door (`Project.resolveForWrite`), and a linked `saves/` is
/// refused for reading and listing too.
pub fn saveRoot(self: *Session, allocator: Allocator) api.Error![]u8 {
    if (self.save_folder) |elsewhere| return allocator.dupe(u8, elsewhere);
    if (self.project.side_files) {
        return self.project.resolveForWrite(allocator, save_mod.dir_name) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.PathEscapesProject => fail("save: the project's saves folder is a symbolic link; refused", save_mod.dir_name, error.IoFailed),
        };
    }
    return save_paths.saveDir(allocator, self.project.manifest().name) orelse
        fail("save", "this machine names no home directory to save into", error.NotSupported);
}

/// **A folder for what a game saves while it is played for a test** (a replay,
/// a check of the sample saves), for `Session.save_folder` of the session that
/// plays it: under the project's `.zigame/`, and not made yet. The caller
/// deletes it, and this one those of programs that were stopped before.
pub fn scratchFolder(self: *Session, arena: Allocator) error{ OutOfMemory, PathEscapesProject }![]const u8 {
    scratch_dir.clearLeft(self.io, try self.project.resolveForWrite(arena, ".zigame"), scratch_kind);
    return self.project.resolveForWrite(arena, try std.fmt.allocPrint(arena, ".zigame/{s}", .{try scratch_dir.newName(arena, self.io, scratch_kind)}));
}

/// `scratchFolder` with the project's saved games in it, so the game finds what
/// it would have found. Null when it cannot be made (`saves/` or `.zigame` is a
/// link, the disk is full): the game is played all the same, and saves where it
/// always does.
pub fn scratchCopy(self: *Session, arena: Allocator) error{OutOfMemory}!?[]const u8 {
    return copySaves(self, arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("save: the project's saved games could not be copied ({s}), so what the game saves now goes to them", .{@errorName(err)});
        return null;
    };
}

fn copySaves(self: *Session, arena: Allocator) ![]const u8 {
    const folder = try scratchFolder(self, arena);
    const saves = try self.project.resolveForWrite(arena, save_mod.dir_name);
    std.Io.Dir.cwd().access(self.io, saves, .{}) catch return folder;
    errdefer files_mod.removeTree(self.io, folder);
    try files_mod.copyTree(arena, self.io, saves, folder);
    return folder;
}

/// `<save root>/<file_name>` (a slot's file or the progress file), refused
/// when that file in the project's `saves/` is a symbolic link: a write or a
/// delete through it lands wherever it points. Caller frees.
pub fn saveFilePath(self: *Session, allocator: Allocator, file_name: []const u8) api.Error![]u8 {
    const root = try saveRoot(self, allocator);
    defer allocator.free(root);
    const path = std.fs.path.join(allocator, &.{ root, file_name }) catch return error.OutOfMemory;
    if (self.project.side_files and !project_mod.writableUnder(self.io, self.project.root, path)) {
        allocator.free(path);
        return fail("save: the file is a symbolic link; refused", file_name, error.IoFailed);
    }
    return path;
}

/// `<save root>/<slot>.json`, with the slot checked. Caller frees.
fn savePath(self: *Session, allocator: Allocator, slot: []const u8) api.Error![]u8 {
    if (!save_mod.slotIsValid(slot)) {
        return fail("save: a slot is a name, not a path", slot, error.InvalidField);
    }
    var file_buffer: [save_mod.max_slot_len + 8]u8 = undefined;
    const file_name = std.fmt.bufPrint(&file_buffer, "{s}.json", .{slot}) catch return error.OutOfMemory;
    return saveFilePath(self, allocator, file_name);
}

/// `save_game`: the variables, every `Persist` entity, plus persisted Lua
/// `self.state` tables, procgen voxel edits, and active crowds, in one file
/// whose bytes are the same for the same state.
pub fn opSaveGame(ctx: *anyopaque, request: api.SaveGameRequest) api.Error!void {
    const self = from(ctx);
    const path = try savePath(self, self.allocator, request.slot);
    defer self.allocator.free(path);
    if (self.gameflow.only_looks) return;
    // One that another program lets nobody read may be a newer zigame's. The library has waited for it, and that is enough.
    if (std.Io.Dir.cwd().statFile(self.io, path, .{})) |_| {} else |err| if (err == error.FileBusy) return notWritten(self, err);
    if (newer_file.leaves(self.allocator, self.io, "save", .save, path, request.slot)) {
        if (self.scripts) |scripts| scripts.state_refusal = .newer_save;
        return error.NewerFile;
    }
    const text = try saveText(self);
    defer self.allocator.free(text);
    if (save_mod.over(text)) |how| {
        if (self.scripts) |scripts| scripts.state_refusal = .{ .save_over = how };
        return fail("save: the slot is left as it is", how.describe(), error.InvalidField);
    }

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| {
        cwd.createDirPath(self.io, dir) catch |err| return fail("save: create directory", @errorName(err), error.IoFailed);
    }
    clearLeftovers(self.io, std.fs.path.dirname(path) orelse ".");
    putSave(self.io, path, text) catch |err| return notWritten(self, err);
    self.saves_revision +%= 1;
    self.event_log.recordFmt(.checkpoint, null, "", "{{\"save\":{f}}}", .{std.json.fmt(request.slot, .{})});
    log.info("saved: {s} ({d} bytes)", .{ request.slot, text.len });
}

fn notWritten(self: *Session, err: anyerror) api.Error {
    if (self.scripts) |scripts| scripts.state_refusal = switch (err) {
        error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => .disk_full,
        error.FileBusy => .held,
        else => .not_written,
    };
    return fail("save: not written, the slot is left as it is", @errorName(err), error.IoFailed);
}

/// A save takes the place of the one before when all of it is on the disk: a full disk, or a computer that stops, leaves
/// that one. The browser's storage changes a file whole or not at all (docs/WEB.md -> "Saves"), and has no room for two.
fn putSave(io: std.Io, path: []const u8, text: []const u8) !void {
    if (builtin.os.tag == .wasi) return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    try whole_file.replace(io, path, text, .{ .in_place = true, .flushed = true });
}

/// How old a save is that nobody finishes any more: another zigame may be writing one right now.
const leftover_age_s = 60;

/// Take away what a zigame that ended in the middle of a save left beside the saves. It has the name the standard library
/// gives such a file, which is no slot's.
fn clearLeftovers(io: std.Io, folder: []const u8) void {
    if (builtin.os.tag == .wasi) return;
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const now = std.Io.Timestamp.now(io, .real);
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or !isUnfinished(entry.name)) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.mtime.durationTo(now).toSeconds() < leftover_age_s) continue;
        dir.deleteFile(io, entry.name) catch |err| log.warn("save: {s} is left over from a save that was cut off, and stays ({s})", .{ entry.name, @errorName(err) });
    }
}

/// Sixteen digits of a number, as `Dir.createFileAtomic` names a file that is still being written.
fn isUnfinished(name: []const u8) bool {
    if (name.len != 16) return false;
    for (name) |char| if (!std.ascii.isDigit(char) and !(char >= 'a' and char <= 'f')) return false;
    return true;
}

/// The game as it is now, as the text of a save. The session's allocator's.
pub fn saveText(self: *Session) api.Error![]u8 {
    const script_states: ?[]u8 = if (self.scripts) |scripts|
        (scripts.exportPersistStatesJson(self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A `self.state` that holds itself or outgrows a save: the
            // script's data is wrong, not the machine (`StateRefusal`).
            error.StateNotSaveable => return fail(
                "save: a script's state cannot be saved",
                scripts.state_refusal.describe() orelse "",
                error.InvalidField,
            ),
        })
    else
        null;
    defer if (script_states) |s| self.allocator.free(s);

    var procgen_list: std.ArrayList(save_mod.ProcgenSave) = .empty;
    defer {
        for (procgen_list.items) |item| self.allocator.free(item.edits_json);
        procgen_list.deinit(self.allocator);
    }
    var pg_iter = self.procgen.registry.iterator();
    while (pg_iter.next()) |entry| {
        const inst = entry.*;
        if (inst.world.edits.count() == 0) continue;
        const json = inst.world.edits.toJson(self.allocator) catch return error.OutOfMemory;
        procgen_list.append(self.allocator, .{ .entity = inst.entity, .edits_json = json }) catch {
            self.allocator.free(json);
            return error.OutOfMemory;
        };
    }
    std.mem.sort(save_mod.ProcgenSave, procgen_list.items, {}, struct {
        fn less(_: void, a: save_mod.ProcgenSave, b: save_mod.ProcgenSave) bool {
            return a.entity < b.entity;
        }
    }.less);

    var crowds_b64: ?[]u8 = null;
    defer if (crowds_b64) |b| self.allocator.free(b);
    if (self.crowds.instances.count() > 0) {
        const raw = self.crowds.serialize(self.allocator) catch return error.OutOfMemory;
        defer self.allocator.free(raw);
        if (raw.len > 0) {
            const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
            const buf = self.allocator.alloc(u8, enc_len) catch return error.OutOfMemory;
            _ = std.base64.standard.Encoder.encode(buf, raw);
            crowds_b64 = buf;
        }
    }

    var agents: std.ArrayList(Told) = .empty;
    defer agents.deinit(self.allocator);
    try nav_ops.tell(self, &agents);

    return save_mod.writeWith(self.allocator, &self.world, &self.registry, .{
        .engine = manifest_engine_version,
        .project = self.project.manifest().name,
        .version = self.project.manifest().version orelse "",
        .scene = self.scene_path orelse "",
        .playtime = self.elapsed,
    }, .{
        .script_states_json = script_states,
        .procgen = procgen_list.items,
        .crowds_b64 = crowds_b64,
        .agents = agents.items,
    });
}

/// `load_game`: put the saved state back onto the live world, switching scenes
/// first if the save belongs to another scene, resetting physics, and restoring
/// playtime, parent links, procgen edits, crowds, and persisted Lua `self.state`.
pub fn opLoadGame(ctx: *anyopaque, slot: []const u8) api.Error!void {
    const self = from(ctx);
    const path = try savePath(self, self.allocator, slot);
    defer self.allocator.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(save_mod.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return fail("load: no such save", slot, error.NotFound),
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("load: read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(text);

    try openSceneOf(self, text);
    var restored = save_mod.RestoredExtras{ .allocator = self.allocator };
    defer restored.deinit();
    const applied = try putBack(self, slot, text, &restored, null);
    try tellScripts(self, text, &restored);

    self.event_log.recordFmt(.checkpoint, null, "", "{{\"load\":{f}}}", .{std.json.fmt(slot, .{})});
    log.info("loaded: {s} ({d} entities restored, {d} created, {d} removed)", .{
        slot,
        applied.restored,
        applied.created,
        applied.removed,
    });
}

/// **The first of a load's three steps**: if the save belongs to another
/// scene, open that one, playing on if the game was.
pub fn openSceneOf(self: *Session, text: []const u8) api.Error!void {
    const was_playing = self.play_state == .playing;
    if (save_mod.summarize(self.allocator, text)) |summary| {
        defer save_mod.freeSummary(self.allocator, summary);
        const current_scene = self.scene_path orelse "";
        if (summary.scene.len > 0 and !std.mem.eql(u8, summary.scene, current_scene)) {
            if (self.resolveInside(summary.scene)) |abs| {
                defer self.allocator.free(abs);
                if (std.Io.Dir.cwd().openFile(self.io, abs, .{})) |file| {
                    file.close(self.io);
                    try self.ops().loadScene(summary.scene);
                    if (was_playing) self.ops().setPlayState(.playing) catch {};
                } else |_| {}
            } else |_| {}
        }
    } else |_| {}
}

/// Count the running world from where the save's positions are counted from (docs/PROCGEN.md ->
/// "The floating origin"). A stopped one keeps the numbers its scenes' files have.
fn moveToSavedOrigin(self: *Session, text: []const u8) void {
    if (self.play_state == .stopped or floating_origin.placeOf(&self.world) == null) return;
    const summary = save_mod.summarize(self.allocator, text) catch return;
    defer save_mod.freeSummary(self.allocator, summary);
    if (summary.origin) |place| procgen_ops.moveOriginTo(self, place);
}

/// **The second**: the saved state onto the live world, physics, the ground's
/// edits, the crowds and every script's `self.state`. `slot` is what the log
/// calls the save. What is left out is also told to `lost`.
pub fn putBack(self: *Session, slot: []const u8, text: []const u8, restored: *save_mod.RestoredExtras, lost: ?*sample.Losses) api.Error!save_mod.Applied {
    const way = behaviour.of(self.project.manifest());
    const before = floating_origin.placeOf(&self.world);
    var rounds: std.ArrayList(Told) = .empty;
    defer rounds.deinit(self.allocator);
    try nav_ops.roundsOfOthers(self, &rounds);
    const born_before = self.world.write_revision;
    if (way.saves_follow_origin) moveToSavedOrigin(self, text);
    const applied = save_mod.readBy(self.allocator, &self.world, &self.registry, text, .{
        .strict_keys = way.strict_save_keys,
        .keep_new_variables = way.keep_new_variables,
        .start = if (self.start_variables) |*start| &start.table else null,
        // A game whose scene has none began with none: a script started what is on.
        .start_quests = if (self.start_quests) |*start| &start.table else if (self.play_state == .stopped) null else &.{},
        .extras = restored,
        .lost = lost,
    }) catch |err| {
        // A save that is refused leaves the world where it was.
        if (before) |place| procgen_ops.moveOriginTo(self, place);
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedVersion => return newer_file.refused(self.allocator, "load", .save, slot, text),
            else => return fail("load: not a save this engine reads", slot, error.InvalidJson),
        }
    };
    // The load may have made the entity the variables are on anew.
    if (self.start_variables) |*start| start.owner = variables_mod.owner(&self.world) orelse start.owner;
    if (self.start_quests) |*start| start.owner = quests_mod.owner(&self.world) orelse start.owner;
    self.elapsed = @floatCast(applied.playtime);
    self.clock_ahead = 0;
    // Nobody lived the hours between the two: they are no dawn and no dusk.
    if (environment_mod.owner(&self.world)) |sky| self.world.getComponentMut(sky, environment_mod.Environment).?.sun_was = .unknown;
    story_ops.wasLoaded(self);
    // Reset physics so stale body positions/velocities from before load never persist.
    if (self.physics) |sim| sim.reset();
    try nav_ops.wasLoaded(self, rounds.items, restored, born_before);
    self.procgen.bodies_stale = true;

    // Restore procgen edit logs if saved.
    if (restored.procgen.len > 0) {
        for (restored.procgen) |entry| self.procgen.registry.leaveToHolders(restored.resolve(entry.entity));
        procgen_ops.sync(self);
        for (restored.procgen) |entry| {
            const live_ent = restored.resolve(entry.entity);
            if (self.procgen.registry.get(live_ent)) |inst| {
                inst.world.resetEdits(entry.edits_json) catch |err| {
                    log.warn("load: procgen edits for entity {d} not restored ({s})", .{ live_ent, @errorName(err) });
                    if (lost) |losses| try losses.tell(entry.entity, self.world.getName(live_ent), sample.ground_edits, @errorName(err));
                    continue;
                };
                inst.edits_dirty = true;
            }
        }
    }

    // Restore crowds if saved.
    if (restored.crowds_b64) |encoded| {
        if (std.base64.standard.Decoder.calcSizeForSlice(encoded)) |dec_len| {
            if (self.allocator.alloc(u8, dec_len)) |raw| {
                defer self.allocator.free(raw);
                if (std.base64.standard.Decoder.decode(raw, encoded)) |_| {
                    self.crowds.sync(&self.world) catch {};
                    // By the ids the load gave the crowds, not the saved ones.
                    self.crowds.restoreMapped(raw, restored) catch |err| {
                        log.warn("load: crowds not restored ({s})", .{@errorName(err)});
                        if (lost) |losses| try losses.tellAll(sample.the_crowds, @errorName(err));
                    };
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }

    // Restore persisted Lua `self.state` tables.
    if (restored.script_states_json) |ss_json| {
        if (self.scripts) |scripts| {
            if (self.play_state == .playing) scripts.startPending();
            const moved = try movedIds(self.allocator, restored);
            defer self.allocator.free(moved);
            scripts.importPersistStatesJson(self.allocator, ss_json, moved);
        }
    }
    return applied;
}

/// **The third**: every script that asked with `zigame.save.on_load` hears
/// what the save said. Nothing for a game that is not playing: it has no
/// scripts yet.
pub fn tellScripts(self: *Session, text: []const u8, restored: *const save_mod.RestoredExtras) api.Error!void {
    const scripts = self.scripts orelse return;
    if (self.play_state == .stopped) return;
    const moved = try movedIds(self.allocator, restored);
    defer self.allocator.free(moved);
    scripts.saveLoaded(text, moved);
}

/// Only the ids a load moved, once each (the first mapping, as `resolve`
/// answers): the importer walks this list per state. Caller frees.
fn movedIds(allocator: Allocator, restored: *const save_mod.RestoredExtras) error{OutOfMemory}![]save_mod.EntityMapping {
    var moved: std.ArrayList(save_mod.EntityMapping) = .empty;
    errdefer moved.deinit(allocator);
    var by_saved = restored.by_saved.iterator();
    while (by_saved.next()) |entry| {
        if (entry.key_ptr.* == entry.value_ptr.*) continue;
        try moved.append(allocator, .{ .saved = entry.key_ptr.*, .live = entry.value_ptr.* });
    }
    return moved.toOwnedSlice(allocator);
}

/// `list_saves`: what the title screen's slot picker shows, **newest
/// first** by the file's modified time (ties by name, so two saves in the
/// same instant list the same way twice). The time is the filesystem's,
/// never the save's: a save's bytes carry no clock.
pub fn opListSaves(ctx: *anyopaque, allocator: Allocator) api.Error![]api.SaveSummary {
    const self = from(ctx);
    var list: std.ArrayList(api.SaveSummary) = .empty;
    errdefer {
        for (list.items) |summary| freeSaveSummary(allocator, summary);
        list.deinit(allocator);
    }
    const root = try saveRoot(self, self.allocator);
    defer self.allocator.free(root);

    const stamps = try stampsOf(self, allocator, root);
    defer SaveStamp.free(allocator, stamps);

    for (stamps) |stamp| {
        const file_name = stamp.name;
        const absolute = std.fs.path.join(self.allocator, &.{ root, file_name }) catch return error.OutOfMemory;
        defer self.allocator.free(absolute);
        var summary = api.SaveSummary{
            .slot = try allocator.dupe(u8, std.fs.path.stem(file_name)),
            .scene = "",
            .playtime = 0,
            .entities = 0,
            .variables = 0,
            .bytes = 0,
            .written_at = self.fileSeconds(absolute),
            .reason = "",
        };
        errdefer freeSaveSummary(allocator, summary);
        if (std.Io.Dir.cwd().readFileAlloc(self.io, absolute, self.allocator, .limited(save_mod.max_bytes))) |text| {
            defer self.allocator.free(text);
            summary.bytes = text.len;
            if (save_mod.summarize(allocator, text)) |header| {
                defer allocator.free(header.engine);
                defer allocator.free(header.project);
                defer allocator.free(header.game_version);
                summary.scene = header.scene;
                summary.playtime = header.playtime;
                summary.entities = header.entities;
                summary.variables = header.variables;
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                summary.reason = try newer_file.reason(allocator, .save, text, @errorName(err));
            }
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            summary.reason = try allocator.dupe(u8, @errorName(err));
        }
        try list.append(allocator, summary);
    }
    return list.toOwnedSlice(allocator);
}

/// The files of the saves in `root`, the newest first, without a look into any. `SaveStamp.free` lets go of them.
fn stampsOf(self: *Session, allocator: Allocator, root: []const u8) error{OutOfMemory}![]SaveStamp {
    var stamps: std.ArrayList(SaveStamp) = .empty;
    errdefer {
        for (stamps.items) |stamp| allocator.free(stamp.name);
        stamps.deinit(allocator);
    }
    if (std.Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (save_mod.slotFromFileName(entry.name) == null) continue;
            const absolute = try std.fs.path.join(self.allocator, &.{ root, entry.name });
            defer self.allocator.free(absolute);
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try stamps.append(allocator, .{ .name = name, .modified = self.fileNanos(absolute) });
        }
    } else |_| {}
    std.mem.sort(SaveStamp, stamps.items, {}, SaveStamp.newerFirst);
    return stamps.toOwnedSlice(allocator);
}

/// A save file and when it was last written, for `list_saves`' order.
const SaveStamp = struct {
    name: []u8,
    modified: i96,

    fn free(allocator: Allocator, stamps: []SaveStamp) void {
        for (stamps) |stamp| allocator.free(stamp.name);
        allocator.free(stamps);
    }

    fn newerFirst(_: void, left: SaveStamp, right: SaveStamp) bool {
        if (left.modified != right.modified) return left.modified > right.modified;
        return std.mem.lessThan(u8, left.name, right.name);
    }
};

fn freeSaveSummary(allocator: Allocator, summary: api.SaveSummary) void {
    allocator.free(summary.slot);
    if (summary.scene.len != 0) allocator.free(summary.scene);
    if (summary.reason.len != 0) allocator.free(summary.reason);
}

/// Release what `list_saves` returned.
pub fn freeSaveList(allocator: Allocator, list: []const api.SaveSummary) void {
    for (list) |summary| freeSaveSummary(allocator, summary);
    if (list.len != 0) allocator.free(list);
}

/// `delete_save`: throw a slot away. A person's action, so it asks for a
/// slot that exists rather than shrugging.
pub fn opDeleteSave(ctx: *anyopaque, slot: []const u8) api.Error!void {
    const self = from(ctx);
    const path = try savePath(self, self.allocator, slot);
    defer self.allocator.free(path);
    if (self.gameflow.only_looks) return;
    std.Io.Dir.cwd().deleteFile(self.io, path) catch |err| switch (err) {
        error.FileNotFound => return fail("delete_save: no such save", slot, error.NotFound),
        else => return fail("delete_save", @errorName(err), error.IoFailed),
    };
    self.saves_revision +%= 1;
    log.info("save deleted: {s}", .{slot});
}

/// Perform the save a reaction row or a `SaveTrigger` asked for, once the
/// frame is over — a world cannot be replaced while it is being walked,
/// and a file write has no business inside the tick.
pub fn performRequestedSave(self: *Session, request: reactions_mod.SaveRequest) void {
    if (request.load) {
        self.ops().loadGame(request.slot) catch |err| {
            log.warn("reaction: cannot load \"{s}\" ({s})", .{ request.slot, @errorName(err) });
        };
    } else {
        self.ops().saveGame(.{ .slot = request.slot }) catch |err| {
            log.warn("reaction: cannot save \"{s}\" ({s})", .{ request.slot, @errorName(err) });
        };
    }
}

test {
    _ = @import("save_on_load_tests.zig");
    _ = @import("save_kept_tests.zig");
}

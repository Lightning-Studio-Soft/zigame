//! **Hot reload of the project's own files** (docs/PROJECT_FORMAT.md → "Hot
//! reload"): `project.json`, `strings.json` and the screens under `ui/`,
//! changed on disk by anyone — a person's editor, a terminal agent, a script,
//! a `git revert` — applied to the live `Session` the way the op that owns
//! each part applies it. The ops (`set_theme`, `set_input_map`,
//! `set_*_settings`, `set_string`) already write AND update the session; this
//! is the other half, for a change that arrives as a FILE.
//!
//! - **`project.json`** is read whole and checked whole before anything is
//!   applied: the manifest (`manifest.parse`), the theme, the input map, a
//!   simulation and a mixer for the settings that need one. A file refused
//!   anywhere is ONE `project.json:<line>: error: …` log line and changes
//!   nothing. Then only the top-level keys whose values differ from the text
//!   the session adopted last (`Project.manifest_text`) are applied, so the
//!   engine's own write is never re-applied as a stranger's. Physics and
//!   audio follow their ops' rule — only while stopped: a change made while
//!   the game plays is held, said so in the log, and applied at Stop (or the
//!   next scene load). The window is the next run's, the seed the next open's.
//! - **`strings.json`** replaces the table and every `@key` re-resolves at
//!   once, playing or not.
//! - **`ui/<name>.json`**: every SHOWN screen loaded from that file rebuilds
//!   from it and stays shown (its flags re-read, the focus kept when its
//!   widget is still there); a screen that is not up reads the file when it
//!   is next shown, as it always did.
//!
//! The engine's own writes of `project.json` and `strings.json` are announced
//! to the watcher (`writeHook`, and `set_string`), so they are not even read
//! back. No thread and no process here: the browser build has no watcher
//! (`watcher.available`), so none of this runs there.
const std = @import("std");
const ops_mod = @import("ops.zig");
const watcher_mod = @import("../project/watcher.zig");
const manifest_mod = @import("../project/manifest.zig");
const newer_file = @import("../project/newer_file.zig");
const project_mod = @import("../project/project.zig");
const project_fonts = @import("../project/fonts.zig");
const bundled_font_ops = @import("bundled_font_ops.zig");
const perf_ops = @import("perf_ops.zig");
const package_ops = @import("package_ops.zig");
const ui = @import("../ui/mod.zig");
const action_map_mod = @import("../runtime/action_map.zig");
const audio_buses = @import("../audio/buses.zig");
const audio_mod = @import("../audio/audio.zig");
const physics = @import("../physics/physics.zig");
const serialization = @import("../scene/serialization.zig");
const json_depth = @import("../util/json_depth.zig");
const World = @import("../ecs/world.zig").World;
const log = @import("../util/log.zig").scoped(.reload);

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const scene_ops = @import("scene_ops.zig");
const native_ops = @import("native_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const nav_ops = @import("nav_ops.zig");
const art_ops = @import("art_ops.zig");
const script_ops = @import("script_ops.zig");
const ui_ops = @import("ui_ops.zig");
const language_ops = @import("language_ops.zig");
const story_ops = @import("story_ops.zig");
const edit_trail_ops = @import("edit_trail_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const art = @import("../blender/art.zig");
const prefab_mod = @import("../scene/prefab.zig");
const Watcher = watcher_mod.Watcher;
const ops_log = @import("../util/log.zig").scoped(.ops);

/// The manifest's path, as the watcher reports it.
pub const manifest_path = manifest_mod.file_name;
/// The strings table's path, as the watcher reports it.
pub const strings_path = ui.strings.file_name;
/// The words of the project's sounds, as the watcher reports the file.
pub const subtitles_path = @import("../project/subtitles.zig").file_name;
/// The folder every screen lives in (docs/UI.md).
pub const screens_folder = "ui/";
/// The folder a game keeps its tables in: what a `List` shows
/// (docs/UI.md -> "Lists").
pub const data_folder = "data/";

/// Longest refusal line `State` keeps.
pub const max_problem_len: usize = 512;

/// **What hot reload keeps on the `Session`**: what waits for Stop, and the
/// counts a test, the status strip or the agent's `logs` can read.
pub const State = struct {
    /// Physics settings changed while the game played; applied at Stop.
    physics_held: bool = false,
    /// Audio settings changed while the game played; applied at Stop.
    audio_held: bool = false,
    /// `project.json` changes applied, and refused.
    manifest_reloads: u32 = 0,
    manifest_failures: u32 = 0,
    /// The one on disk cannot be read: broken, or gone.
    manifest_broken: bool = false,
    /// `strings.json` changes applied, and refused.
    strings_reloads: u32 = 0,
    strings_failures: u32 = 0,
    /// Shown screens rebuilt from their file, and files refused.
    screen_reloads: u32 = 0,
    screen_failures: u32 = 0,
    /// The last refusal, exactly as it was logged.
    problem_text: [max_problem_len]u8 = undefined,
    problem_len: usize = 0,

    /// The last refusal line (`path:line: error: …`), or "".
    pub fn lastProblem(self: *const State) []const u8 {
        return self.problem_text[0..self.problem_len];
    }
};

/// Whether `path` (project-relative, as the watcher reports it) is one of
/// the files this module applies.
pub fn handles(path: []const u8) bool {
    return watcher_mod.samePath(path, manifest_path) or
        watcher_mod.samePath(path, strings_path) or
        watcher_mod.samePath(path, subtitles_path) or
        ui.languages.tagOfFile(path) != null or
        isScreenFile(path) or
        isDataFile(path);
}

fn isScreenFile(path: []const u8) bool {
    return isJsonIn(path, screens_folder);
}

fn isDataFile(path: []const u8) bool {
    return isJsonIn(path, data_folder);
}

fn isJsonIn(path: []const u8, folder: []const u8) bool {
    if (path.len <= folder.len) return false;
    return std.ascii.startsWithIgnoreCase(path, folder) and std.ascii.endsWithIgnoreCase(path, ".json");
}

/// Apply one watcher change to a file `handles` claimed. Owner thread.
pub fn apply(session: *Session, change: watcher_mod.Change) void {
    if (watcher_mod.samePath(change.path, manifest_path)) {
        onManifestChanged(session, change.kind);
    } else if (watcher_mod.samePath(change.path, strings_path)) {
        onStringsChanged(session, change.kind);
    } else if (watcher_mod.samePath(change.path, subtitles_path)) {
        subtitle_ops.reload(session);
    } else if (ui.languages.tagOfFile(change.path) != null) {
        onLanguageChanged(session, change.path);
    } else if (isScreenFile(change.path)) {
        onScreenChanged(session, change.path, change.kind);
    } else if (isDataFile(change.path)) {
        ui_ops.onFileChanged(session);
        log.info("{s} {s}: the lists that show it read it again", .{ change.path, @tagName(change.kind) });
    }
}

/// **The hook `Project` calls around its own writes of `project.json`**: arm
/// the watcher before, confirm the file's signature after, so the engine's
/// write is not reported back as a stranger's (`Watcher.expectWrite`).
pub fn writeHook(session: *Session) project_mod.Project.WriteHook {
    return .{ .ctx = session, .before = beforeOwnWrite, .after = afterOwnWrite };
}

/// The engine is about to write the project-relative `rel` itself.
pub fn beforeOwnWrite(ctx: *anyopaque, rel: []const u8) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const watcher = session.watcher orelse return;
    watcher.expectWrite(rel) catch |err| log.warn("{s}: self-write not suppressed ({s})", .{ rel, @errorName(err) });
}

/// The engine's write of `rel` is on disk.
pub fn afterOwnWrite(ctx: *anyopaque, rel: []const u8) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const watcher = session.watcher orelse return;
    watcher.confirmWrite(rel) catch {};
}

// ─── project.json ───────────────────────────────────────────────────────────

/// What a top-level key of `project.json` is, to whoever applies it.
const Part = enum { theme, fonts, input, physics, audio, perf, net, seed, packages, other };

fn partOf(key: []const u8) Part {
    const table = [_]struct { []const u8, Part }{
        .{ "theme", .theme },     .{ "fonts", .fonts },       .{ "input", .input },
        .{ "physics", .physics }, .{ "gravity", .physics },   .{ "collision", .physics },
        .{ "audio", .audio },     .{ "perf", .perf },         .{ "net", .net },
        .{ "seed", .seed },       .{ "packages", .packages },
    };
    for (table) |row| {
        if (std.mem.eql(u8, row[0], key)) return row[1];
    }
    return .other;
}

fn onManifestChanged(session: *Session, kind: watcher_mod.Kind) void {
    if (kind == .deleted) {
        session.hot_reload.manifest_broken = true;
        log.warn("project.json: deleted on disk; the loaded settings are kept", .{});
        return;
    }
    const project = &session.project;
    var arena_state = std.heap.ArenaAllocator.init(session.allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    const bytes = project.readFile(scratch, manifest_path, manifest_mod.max_bytes) catch |err| {
        refuseManifest(session, "project.json:1: error: not read ({s}); the loaded settings stay", .{@errorName(err)});
        return;
    };
    // Nothing new: the engine's own write read back, or a save of the same bytes.
    // But a sheet that could not read the broken file reads the mended one.
    if (std.mem.eql(u8, bytes, project.manifest_text)) {
        if (session.hot_reload.manifest_broken) project.manifest_revision +%= 1;
        session.hot_reload.manifest_broken = false;
        return;
    }

    // ─── Everything is read and checked before anything is applied ───────
    const parsed = manifest_mod.parse(project.allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => {
            log.warn("project.json: not reloaded (out of memory); the loaded settings stay", .{});
            return;
        },
        else => {
            const problem = manifest_mod.diagnose(scratch, bytes) catch null;
            if (problem) |found| {
                refuseManifest(session, "project.json:{d}: error: {s} (nothing was applied; the loaded settings stay)", .{ found.line, found.message });
            } else {
                refuseManifest(session, "project.json:1: error: {s} (nothing was applied; the loaded settings stay)", .{@errorName(err)});
            }
            return;
        },
    };
    var parsed_owned = true;
    defer if (parsed_owned) parsed.deinit();
    const draws_as_written = @import("../project/behaviour.zig").of(&parsed.value).screens_draw_as_written;
    const theme = ui.theme.fromManifestJsonAs(scratch, bytes, draws_as_written) catch |err| {
        refuseKey(session, bytes, "theme", "the theme is an object of colours, sizes and a font", err);
        return;
    };
    // On the session's own allocator: a map of many actions keeps its heap.
    var input_map = action_map_mod.fromManifestJson(session.host_allocator, bytes) catch |err| {
        refuseKey(session, bytes, "input", "the input map is an object of actions", err);
        return;
    };
    var map_owned = true;
    defer if (map_owned) input_map.deinit();
    const changed = changedKeys(scratch, project.manifest_text, bytes) catch |err| {
        refuseManifest(session, "project.json:1: error: not compared ({s}); the loaded settings stay", .{@errorName(err)});
        return;
    };
    var parts: std.EnumSet(Part) = .empty;
    for (changed) |key| parts.insert(partOf(key));

    // The simulation and the mixer the file asks for are MADE before anything
    // is adopted, so one that cannot be made changes nothing at all — the
    // rule `set_physics_settings` and `set_audio_settings` keep.
    const stopped = session.play_state == .stopped;
    var new_physics: ?*physics.PhysicsWorld = null;
    defer if (new_physics) |made| made.destroy();
    if (parts.contains(.physics) and stopped) {
        const value = parsed.value.physicsSettings() catch |err| {
            refuseKey(session, bytes, "physics", "the physics settings are out of range", err);
            return;
        };
        new_physics = physics.PhysicsWorld.createConfigured(session.allocator, project.root, value) catch |err| {
            refuseKey(session, bytes, "physics", "the simulation it asks for could not be made", err);
            return;
        };
    }
    var new_audio: ?*audio_mod.AudioEngine = null;
    defer if (new_audio) |made| made.destroy();
    if (parts.contains(.audio) and stopped) {
        const buses = audio_buses.fromSettings(parsed.value.audio orelse .{}) catch |err| {
            refuseKey(session, bytes, "audio", "the audio buses are not valid", err);
            return;
        };
        new_audio = session.prepareAudio(buses) catch |err| {
            refuseKey(session, bytes, "audio", "the mixer it asks for could not be made", err);
            return;
        };
    }
    project.adoptManifest(parsed, bytes) catch {
        log.warn("project.json: not reloaded (out of memory); the loaded settings stay", .{});
        return;
    };
    parsed_owned = false;

    // ─── Applied, each the way its op applies it ─────────────────────────
    if (parts.contains(.theme) or session.theme.draws_as_written != draws_as_written) session.theme = theme;
    // A run keeps the behaviour it started with.
    if (stopped) procgen_ops.tellSky(session);
    if (parts.contains(.fonts)) _ = project_fonts.refreshProject(scratch, project, session.fonts_held);
    if (parts.contains(.input)) {
        const players = session.input_map.local_players;
        @import("input_ops.zig").installInputMap(session, input_map);
        map_owned = false;
        @import("controller_ops.zig").projectPlayers(session, players);
    }
    if (parts.contains(.physics)) {
        if (new_physics) |made| {
            session.installPhysics(made);
            new_physics = null;
        } else {
            session.hot_reload.physics_held = true;
            log.info("project.json: the physics settings changed while the game plays; they apply when it stops", .{});
        }
    }
    if (parts.contains(.audio)) {
        if (new_audio) |made| {
            session.installAudio(made);
            new_audio = null;
        } else {
            session.hot_reload.audio_held = true;
            log.info("project.json: the audio buses changed while the game plays; they apply when it stops", .{});
        }
    }
    if (parts.contains(.perf)) {
        session.perf.budget_ms = perf_ops.budgetOf(project);
        session.perf.memory_budget_bytes = perf_ops.memoryBudgetOf(project);
        session.effects.budget_ms = perf_ops.effectsBudgetOf(project);
    }
    if (parts.contains(.net) and session.net_live != null) {
        log.info("project.json: the net settings changed during a live match; every peer keeps the rate it started with, the next match plays the new one", .{});
    }
    if (parts.contains(.seed)) {
        log.info("project.json: the seed changed; scripts draw from it when the project is opened again", .{});
    }
    if (parts.contains(.packages)) _ = package_ops.verifyOnOpen(session);
    // Last, because it writes project.json: a face the edited theme names
    // that zigame bundles comes into the project now, as `set_theme` brings
    // it (docs/ASSETS.md -> "Bundled fonts"), announced as the engine's own write.
    if (parts.contains(.theme)) bundled_font_ops.ensureTheme(session, &session.theme);

    session.hot_reload.manifest_reloads += 1;
    session.hot_reload.manifest_broken = false;
    var names: std.Io.Writer.Allocating = .init(scratch);
    for (changed, 0..) |key, index| {
        if (index > 0) names.writer.writeAll(", ") catch break;
        names.writer.writeAll(key) catch break;
    }
    log.info("project.json reloaded from disk: {s}", .{if (changed.len == 0) "same settings, new text" else names.written()});
}

/// **The top-level keys whose values differ** between the manifest the
/// session adopted (`before`) and the file (`after`): added, removed or
/// changed, each value compared as canonical JSON, so re-indenting a file
/// changes nothing. A `before` that does not parse (never adopted) counts
/// every key of `after` as changed. Comparing two values walks them, so one
/// nested past what a manifest may be (`json_depth`) is refused. Allocated in `arena`.
pub fn changedKeys(arena: Allocator, before: []const u8, after: []const u8) error{ OutOfMemory, NotAnObject, NestedTooDeep }![]const []const u8 {
    const options: std.json.ParseOptions = .{ .duplicate_field_behavior = .use_last };
    const new_value = json_depth.parseLeaky(arena, after, options) catch |err| switch (err) {
        error.OutOfMemory, error.NestedTooDeep => |known| return known,
        else => return error.NotAnObject,
    };
    if (new_value != .object) return error.NotAnObject;
    const old_value: ?std.json.Value = json_depth.parseLeaky(arena, before, options) catch |err| switch (err) {
        error.OutOfMemory, error.NestedTooDeep => |known| return known,
        else => null,
    };
    const old_object: ?std.json.ObjectMap = if (old_value) |value| switch (value) {
        .object => |object| object,
        else => null,
    } else null;

    var keys: std.ArrayList([]const u8) = .empty;
    var fresh = new_value.object.iterator();
    while (fresh.next()) |entry| {
        const was = if (old_object) |object| object.get(entry.key_ptr.*) else null;
        if (was) |old| {
            if (try sameJson(arena, old, entry.value_ptr.*)) continue;
        }
        try keys.append(arena, entry.key_ptr.*);
    }
    if (old_object) |object| {
        var gone = object.iterator();
        while (gone.next()) |entry| {
            if (!new_value.object.contains(entry.key_ptr.*)) try keys.append(arena, entry.key_ptr.*);
        }
    }
    return keys.items;
}

fn sameJson(arena: Allocator, left: std.json.Value, right: std.json.Value) error{OutOfMemory}!bool {
    const left_text = std.json.Stringify.valueAlloc(arena, left, .{}) catch return error.OutOfMemory;
    const right_text = std.json.Stringify.valueAlloc(arena, right, .{}) catch return error.OutOfMemory;
    return std.mem.eql(u8, left_text, right_text);
}

/// Refuse the file for a value one of the session's own readers will not
/// take, placed on its key's line.
fn refuseKey(session: *Session, bytes: []const u8, key: []const u8, what: []const u8, err: anyerror) void {
    const place = manifest_mod.keyPlace(bytes, key);
    refuseManifest(session, "project.json:{d}: error: {s}: {s} ({s}); nothing was applied, the loaded settings stay", .{ place.line, key, what, @errorName(err) });
}

fn refuseManifest(session: *Session, comptime format: []const u8, args: anytype) void {
    session.hot_reload.manifest_failures += 1;
    session.hot_reload.manifest_broken = true;
    refuse(&session.hot_reload, format, args);
}

/// Log ONE error line and keep it as `State.lastProblem`.
fn refuse(state: *State, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&state.problem_text, format, args) catch blk: {
        const ellipsis = "…";
        @memcpy(state.problem_text[state.problem_text.len - ellipsis.len ..], ellipsis);
        break :blk state.problem_text[0..];
    };
    state.problem_len = text.len;
    log.err("{s}", .{text});
}

/// **The settings held while the game played, applied now** — at Stop and
/// at every scene load, the moments their ops would have been allowed.
pub fn applyHeld(session: *Session) void {
    const state = &session.hot_reload;
    if (state.physics_held) {
        state.physics_held = false;
        if (session.project.manifest().physicsSettings()) |value| {
            if (physics.PhysicsWorld.createConfigured(session.allocator, session.project.root, value)) |made| {
                session.installPhysics(made);
                log.info("project.json: the physics settings changed while playing are in force now", .{});
            } else |err| log.err("project.json: the physics settings changed while playing could not be applied ({s}); the simulation stays as it was", .{@errorName(err)});
        } else |err| log.err("project.json: the physics settings changed while playing are not valid ({s})", .{@errorName(err)});
    }
    if (state.audio_held) {
        state.audio_held = false;
        if (audio_buses.fromSettings(session.project.manifest().audio orelse .{})) |buses| {
            if (session.prepareAudio(buses)) |made| {
                session.installAudio(made);
                log.info("project.json: the audio buses changed while playing are in force now", .{});
            } else |err| log.err("project.json: the audio buses changed while playing could not be applied ({s}); the mixer stays as it was", .{@errorName(err)});
        } else |err| log.err("project.json: the audio buses changed while playing are not valid ({s})", .{@errorName(err)});
    }
}

// ─── strings.json ───────────────────────────────────────────────────────────

fn onStringsChanged(session: *Session, kind: watcher_mod.Kind) void {
    const state = &session.hot_reload;
    var next = switch (kind) {
        // A project without the file is the normal case: `@key` lines then
        // show as written (docs/UI.md -> "The strings table").
        .deleted => ui.strings.empty(session.strings.allocator),
        .created, .modified => blk: {
            const bytes = session.project.readFile(session.allocator, strings_path, 1 << 20) catch |err| {
                state.strings_failures += 1;
                refuse(state, "strings.json:1: error: not read ({s}); the loaded lines stay", .{@errorName(err)});
                return;
            };
            defer session.allocator.free(bytes);
            break :blk ui.strings.fromJson(session.strings.allocator, bytes) catch |err| switch (err) {
                error.OutOfMemory => {
                    log.warn("strings.json: not reloaded (out of memory); the loaded lines stay", .{});
                    return;
                },
                error.NotJson, error.NewerFile => {
                    state.strings_failures += 1;
                    var words: [newer_file.max_words]u8 = undefined;
                    refuse(state, "strings.json:{d}: error: {s}; the loaded lines stay", .{ syntaxLine(session.allocator, bytes), ui.strings.whyNot(err, session.allocator, bytes, &words) });
                    return;
                },
            };
        },
    };
    if (sameTable(&session.strings, &next)) {
        // The engine's own `set_string`, read back.
        next.deinit();
        return;
    }
    session.strings.deinit();
    session.strings = next;
    language_ops.onOwnChanged(session);
    // Every `@key` NOW — on a shown screen, a HUD label — playing or not.
    session.resolveBindings();
    state.strings_reloads += 1;
    log.info("strings.json reloaded from disk: {d} line(s)", .{session.strings.rows().len});
}

/// `strings.<tag>.json`: the lines of another language, or another language.
fn onLanguageChanged(session: *Session, path: []const u8) void {
    const state = &session.hot_reload;
    const wrong = language_ops.onFileChanged(session, path) orelse {
        state.strings_reloads += 1;
        return log.info("{s} reloaded from disk", .{path});
    };
    state.strings_failures += 1;
    var words: [newer_file.max_words]u8 = undefined;
    refuse(state, "{s}: error: {s}; the loaded lines stay", .{ path, language_ops.whyNot(session, path, wrong, &words) });
}

fn sameTable(left: *const ui.Table, right: *const ui.Table) bool {
    const left_rows = left.rows();
    const right_rows = right.rows();
    if (left_rows.len != right_rows.len) return false;
    for (left_rows, right_rows) |one, other| {
        if (!std.mem.eql(u8, one.key, other.key) or !std.mem.eql(u8, one.value, other.value)) return false;
    }
    return true;
}

/// The 1-based line a JSON reader stops on in `bytes`; 1 when the text is
/// valid JSON (the shape, not the syntax, was wrong).
fn syntaxLine(allocator: Allocator, bytes: []const u8) u64 {
    var diagnostics: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
    defer scanner.deinit();
    scanner.enableDiagnostics(&diagnostics);
    const parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch
        return @max(diagnostics.getLine(), 1);
    parsed.deinit();
    return 1;
}

// ─── ui/<name>.json ─────────────────────────────────────────────────────────

fn onScreenChanged(session: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    var shown = false;
    for (session.screens.shown()) |instance| {
        if (!watcher_mod.samePath(instance.path(), path)) continue;
        shown = true;
        switch (kind) {
            .deleted => log.warn("{s}: deleted on disk; the screen \"{s}\" stays up as it was", .{ path, instance.name() }),
            .created, .modified => rebuildScreen(session, instance, path),
        }
    }
    if (!shown) log.info("screen file {s}: {s} (not up; it is read when it is next shown)", .{ @tagName(kind), path });
}

/// Load the screen's file into a fresh world and swap it in, keeping the
/// screen up; a file that does not load is one line and the screen keeps
/// what it had.
fn rebuildScreen(session: *Session, instance: *ui.Instance, path: []const u8) void {
    const state = &session.hot_reload;
    const absolute = session.project.resolve(session.allocator, path) catch |err| {
        state.screen_failures += 1;
        refuse(state, "{s}: error: {s} (the shown screen keeps what it had)", .{ path, @errorName(err) });
        return;
    };
    defer session.allocator.free(absolute);
    var fresh = World.init(instance.allocator);
    var diag = serialization.Diag{};
    serialization.loadSceneDiag(session.allocator, &fresh, &session.registry, absolute, &diag) catch |err| {
        fresh.deinit();
        state.screen_failures += 1;
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        refuse(state, "{s}: error: {s} (the shown screen keeps what it had)", .{ path, detail });
        return;
    };
    instance.replaceWorld(fresh);
    session.screens.sort();
    session.resolveBindings();
    state.screen_reloads += 1;
    log.info("screen reloaded: {s} (\"{s}\" stays up)", .{ path, instance.name() });
}

// ─── Hot reload ─────────────────────────────────────────────────────

/// Owner thread: drain the watcher and act on each change — the open scene
/// file is reloaded, `assets/` goes to `onAssetChanged`, the rest is logged.
pub fn applyFileChanges(self: *Session) void {
    const watcher = self.watcher orelse return;
    // A merge's files come in together, once it is committed (`applyWritten`):
    // half a merge is never loaded.
    if (self.merges.writing()) return;
    const changes = watcher.drain(self.allocator) catch |err| {
        ops_log.warn("file changes not read ({s})", .{@errorName(err)});
        return;
    };
    defer Watcher.freeChanges(self.allocator, changes);
    for (changes) |change| onFileChanged(self, change);
}

fn onFileChanged(self: *Session, change: watcher_mod.Change) void {
    if (std.mem.eql(u8, change.path, watcher_mod.git_change_path)) {
        // Another process moved a ref — the CLI's checkpoint, a terminal
        // agent's `zigame version save`, plain git. What `history` answers
        // changed, and the strip re-lists on the next frame. (This
        // session's own ops never arrive here: `noteHistoryChanged`
        // settles the watcher as it bumps the revision.)
        self.history_changed +%= 1;
        ops_log.info("the history changed outside this session (a commit, a tag or a branch)", .{});
        return;
    }
    // On the person's edit trail unless the agent was acting when it was
    // written (docs/HISTORY.md → "The edit trail").
    edit_trail_ops.noteFileChange(self, change);
    applyChange(self, change);
}

fn isOpenScene(self: *const Session, path: []const u8) bool {
    const scene = self.scene_path orelse return false;
    return watcher_mod.samePath(path, scene);
}

/// **Files the engine wrote into the project itself** (a merge of a lane):
/// each is brought into the session now, once, in the order they need each
/// other: `project.json` first (the fonts and settings the rest is read
/// with), then `strings.json`, then the rest. The scenes and the prefabs are
/// left to the caller, which loads the open scene again over them. The
/// watcher already knows the files as they are (`Watcher.settleFiles`).
///
/// A `.blend` whose model is among `changes` is not exported: the lane
/// exported it, and that is the model the person saw there. One that came
/// without its model is, as on any save (docs/ASSETS.md → "The art pipeline").
pub fn applyWritten(self: *Session, changes: []const watcher_mod.Change) void {
    for ([_][]const u8{ manifest_path, strings_path }) |first| {
        for (changes) |change| {
            if (watcher_mod.samePath(change.path, first)) applyChange(self, change);
        }
    }
    for (changes) |change| {
        const path = change.path;
        // The person's merge is on their trail file by file, as the watcher
        // would have put it there; the scene's entities are the merge's own.
        if (self.watcher) |watcher| {
            if (watcher.watches(path) and !isOpenScene(self, path)) edit_trail_ops.noteFileChange(self, change);
        }
        if (watcher_mod.samePath(path, manifest_path) or watcher_mod.samePath(path, strings_path)) continue;
        if (std.mem.startsWith(u8, path, "scenes/") or std.mem.startsWith(u8, path, prefab_mod.folder ++ "/")) continue;
        if (isOpenScene(self, path) or self.scene_set.indexOf(path) != null) continue;
        if (change.kind != .deleted and art.isSource(path) and modelCameToo(self, changes, path)) continue;
        applyChange(self, change);
    }
}

/// Whether the model `source` exports to is one of `changes`.
fn modelCameToo(self: *Session, changes: []const watcher_mod.Change, source: []const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const mapping = art.mappingFor(arena_state.allocator(), self.io, self.project.root, source) catch return false;
    for (changes) |change| {
        if (change.kind == .deleted or !watcher_mod.samePath(change.path, mapping.to)) continue;
        ops_log.info("art {s}: its model {s} came with it, not exported again", .{ source, mapping.to });
        return true;
    }
    return false;
}

fn applyChange(self: *Session, change: watcher_mod.Change) void {
    // Any script, prefab, cue or machine may name an effect now that it did not.
    if (std.mem.endsWith(u8, change.path, ".lua") or std.mem.endsWith(u8, change.path, ".json")) self.effects.lookAgain();
    if (isOpenScene(self, change.path)) {
        switch (change.kind) {
            .deleted => ops_log.warn("{s}: scene file deleted on disk; the loaded world is kept", .{change.path}),
            // A failure is logged by `reloadScene`; the previous world stays.
            .created, .modified => self.reloadScene() catch {},
        }
    } else if (self.scene_path == null and change.kind != .deleted and watcher_mod.samePath(change.path, self.scene_files.unreadPath())) {
        // The scene that did not load when the project opened, changed since:
        // repaired, it opens; still broken, the load says what is wrong now.
        if (self.play_state != .stopped) self.ops().setPlayState(.stopped) catch {};
        self.ops().loadScene(change.path) catch {};
    } else if (std.mem.startsWith(u8, change.path, prefab_mod.folder ++ "/")) {
        self.onPrefabChanged(change.path, change.kind);
    } else if (self.scene_set.indexOf(change.path) != null) {
        // One of several loaded scenes: reloaded in place.
        switch (change.kind) {
            .deleted => ops_log.warn("{s}: scene file deleted on disk; the loaded entities are kept", .{change.path}),
            .created, .modified => scene_ops.reloadAdditive(self, change.path),
        }
    } else if (handles(change.path)) {
        // The project's own files: project.json (the theme, the input
        // map, every setting), strings.json and the screens under ui/,
        // each applied the way its op applies it.
        apply(self, change);
    } else if (std.mem.startsWith(u8, change.path, "assets/")) {
        onAssetChanged(self, change.path, change.kind);
    } else if (std.mem.startsWith(u8, change.path, "cues/")) {
        // Read again the next time it is played (docs/NETWORKING.md → "Cues").
        self.cues.cache.clear(self.allocator);
        ops_log.info("cue {s}: {s}", .{ @tagName(change.kind), change.path });
    } else if (std.mem.startsWith(u8, change.path, "scripts/")) {
        if (change.kind != .modified) self.noteBehavioursChanged();
        onScriptChanged(self, change.path, change.kind);
    } else if (story_ops.isStoryFile(change.path)) {
        story_ops.onFileChanged(self, change.path, change.kind);
    } else if (std.mem.startsWith(u8, change.path, "src/")) {
        // Native code: marked stale, never built by a file change (D30 (7)).
        native_ops.onSourceChanged(self, change.path, change.kind);
    } else if (std.mem.startsWith(u8, change.path, art.prefix)) {
        // A Blender source: exported to its assets/ twin, which the
        // watcher then reports as an asset change like any other.
        art_ops.onArtChanged(self, change.path, change.kind);
    } else if (std.mem.startsWith(u8, change.path, "packages/")) {
        // A package's files are a script, a prefab or an asset like
        // any other; which one is the folder under `packages/<name>/`.
        onPackageFileChanged(self, change);
    } else if (self.effects.library.fileChanged(change.path)) {
        // An effect's file: what plays it takes the new one up in the next
        // tick, at the moment it is at (docs/EFFECTS.md → "While you edit").
        ops_log.info("effect {s}: {s}", .{ @tagName(change.kind), change.path });
    } else if (std.mem.startsWith(u8, change.path, "tools/")) {
        // Project tools re-read their files by digest on the next list or
        // call; nothing is loaded here, where no one asked.
        ops_log.info("project tool file {s}: {s}", .{ @tagName(change.kind), change.path });
    } else {
        ops_log.info("file {s}: {s}", .{ @tagName(change.kind), change.path });
    }
}

/// A file under `assets/` changed on disk: drop it from the renderer's asset
/// cache (`gpu/world_renderer.zig`) so the next frame re-imports it. A
/// deleted file simply stops drawing; a Session without a renderer has no
/// cache to clear. An import sidecar (`x.glb.import.json`) is a change to
/// how its asset is READ, so the collision geometry built from a model
/// and the sounds playing a clip are dropped too (docs/ASSETS.md →
/// "Import settings").
pub fn onAssetChanged(self: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    ops_log.info("asset {s}: {s}", .{ @tagName(kind), path });
    if (self.renderer) |renderer| renderer.invalidateAsset(path);
    if (self.physics) |simulation| simulation.invalidateAsset(path);
    if (self.kit) |*kit| kit.invalidateAsset(path);
    nav_ops.onAssetChanged(self, path);
    procgen_ops.onAssetChanged(self, path);
    if (self.audio) |sound| sound.invalidateAsset(path);
    self.animation_library.invalidate(path);
    self.fight_library.invalidate(path);
    story_ops.modelsChanged(self);
    // A font `project.json` names: the HUD overlays take it on their next
    // frame (docs/ASSETS.md → "Fonts").
    if (kind != .deleted) _ = project_fonts.refreshFile(self.allocator, &self.project, path, self.fonts_held);
}

/// A file under `scripts/` changed on disk: re-run it for every entity using
/// it, keeping each instance's `self.state` (docs/SCRIPTING.md "Hot reload").
/// Nothing to do while stopped: Play loads scripts fresh.
pub fn onScriptChanged(self: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    ops_log.info("script {s}: {s}", .{ @tagName(kind), path });
    const scripts = self.scripts orelse return;
    // The DECLARATION is re-read whether or not the scene is playing: the
    // drawer shows a script's fields on a stopped scene, and a field the
    // file just renamed must not keep its old slider. `rebind` carries
    // every live value across the new layout by name.
    scripts.fields.rebind(&self.world, path);
    if (self.play_state == .stopped) return;
    scripts.reloadPath(path);
    script_ops.collectScriptErrors(self);
}

/// A file under `packages/<name>/` changed on disk: a package's
/// script reloads like a project script, its prefab rebuilds its
/// instances, its asset leaves the caches — its path is simply longer.
fn onPackageFileChanged(self: *Session, change: watcher_mod.Change) void {
    const rest = change.path["packages/".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
        self.noteBehavioursChanged();
        return;
    };
    const inner = rest[slash + 1 ..];
    if (std.mem.startsWith(u8, inner, "scripts/")) {
        if (change.kind != .modified) self.noteBehavioursChanged();
        onScriptChanged(self, change.path, change.kind);
    } else if (std.mem.startsWith(u8, inner, "prefabs/")) {
        self.onPrefabChanged(change.path, change.kind);
    } else if (std.mem.startsWith(u8, inner, "assets/")) {
        onAssetChanged(self, change.path, change.kind);
    } else if (story_ops.isStoryFile(inner)) {
        story_ops.onFileChanged(self, change.path, change.kind);
    } else {
        _ = self.effects.library.fileChanged(change.path);
        ops_log.info("package file {s}: {s}", .{ @tagName(change.kind), change.path });
    }
}

test {
    _ = @import("hot_reload_tests.zig");
}

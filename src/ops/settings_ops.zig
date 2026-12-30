//! **The project's settings** (docs/PROJECT_FORMAT.md): the window,
//! rendering, metadata, the environment, the editor's snapping, camera views
//! and tag colours, the theme and the strings table, and this machine's
//! code signing. Each pair is a get and a set op `Session` wires into
//! its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const language_ops = @import("language_ops.zig");
const bundled_font_ops = @import("bundled_font_ops.zig");
const editor_settings = @import("../project/editor_settings.zig");
const tag_colors = @import("../project/tag_colors.zig");
const newer_file = @import("../project/newer_file.zig");
const entity_filter = @import("../scene/entity_filter.zig");
const signing = @import("../package/signing.zig");
const ui = @import("../ui/mod.zig");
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

/// **Moves whenever the project's settings may have changed** — any
/// manifest adopted, by an op or by a hand edit reloaded from disk
/// (`Project.manifest_revision`). A sheet that shows them re-reads when it
/// moves, so it never keeps a stale value.
pub fn settingsRevision(self: *const Session) u32 {
    return self.project.manifest_revision;
}

/// The shared game window defaults, as JSON for each of the three doors.
pub fn opGetWindowSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    const value = self.project.manifest().window orelse @import("../project/manifest.zig").Window{};
    std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

/// The `setWindowSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetWindowSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("set_window_settings", "expected a JSON object", error.InvalidField),
    };
    defer parsed.deinit();
    const current = self.project.manifest().window orelse @import("../project/manifest.zig").Window{};
    _ = current.overlay(parsed.value) catch return fail("set_window_settings", "invalid window fields, title or dimensions", error.InvalidField);
    self.project.patchManifestObject(self.allocator, "window", json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => return fail("set_window_settings", "invalid window fields, title or dimensions", error.InvalidField),
        else => return fail("set_window_settings", @errorName(err), error.IoFailed),
    };
}

/// The `getRenderingSettings` op: `Session.ops()` calls it through the vtable.
pub fn opGetRenderingSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    const bytes = self.project.readFile(allocator, "project.json", 1 << 20) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = @import("../project/manifest.zig").parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    const value: @import("../project/rendering_settings.zig").Settings = parsed.value.rendering orelse .{};
    return value.resolved().json(allocator);
}

/// The `getMetadataSettings` op: `Session.ops()` calls it through the vtable.
pub fn opGetMetadataSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    const bytes = self.project.readFile(allocator, "project.json", 1 << 20) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = @import("../project/manifest.zig").parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    const value = parsed.value.metadataSettings() catch return error.InvalidField;
    return value.json(allocator);
}

/// The `setMetadataSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetMetadataSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    const patch = @import("../project/metadata_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_metadata_settings", "expected version, author and/or icon", error.InvalidField),
    };
    defer self.allocator.free(patch);
    const candidate = self.project.manifestWithPatch(self.allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer self.allocator.free(candidate);
    const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_metadata_settings", "invalid version, author or icon path", error.InvalidField),
    };
    defer parsed.deinit();
    const value = parsed.value.metadataSettings() catch return error.InvalidField;
    if (value.icon.len > 0) {
        const icon_mod = @import("../project/icon.zig");
        var icon = icon_mod.load(self.allocator, &self.project, value.icon) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => fail("set_metadata_settings: icon", icon_mod.describe(err), error.InvalidField),
        };
        icon.deinit(self.allocator);
    }
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
}

/// The `setRenderingSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetRenderingSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    const patch = @import("../project/rendering_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_rendering_settings", "expected parts of the rendering settings with known fields: post_process, resolution, textures, air_quality, cloud_quality, weather_quality", error.InvalidField),
    };
    defer self.allocator.free(patch);
    const candidate = self.project.manifestWithPatch(self.allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer self.allocator.free(candidate);
    const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_rendering_settings", "a value is out of range or not of its type (resolution.scale is 0.33 to 2)", error.InvalidField),
    };
    defer parsed.deinit();
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
}

// ─── The project's editor preferences (`editor` in project.json) ──────

/// `get_environment` (docs/PROJECT_FORMAT.md → "Environment"): the live
/// scene's `Environment`, read, never measured.
pub fn opGetEnvironment(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    return @import("environment_ops.zig").describe(allocator, &self.world, &self.registry);
}

/// `set_environment`: a sun preset and/or fields on the live scene's
/// `Environment`, all-or-nothing (`environment_ops.apply`). Like
/// `set_component`, a scene edit: the caller saves or checkpoints it.
pub fn opSetEnvironment(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    const weather_mod = @import("../components/weather.zig");
    const had_weather = weather_mod.owner(&self.world) != null;
    const clouds_way = @import("../environment/clouds.zig").ownWay(&self.world, self.sceneClock()) orelse .{ 0, 0 };
    _ = try @import("environment_ops.zig").apply(self.allocator, &self.world, &self.registry, json);
    // A game that plays sees it come, over `blend_seconds`.
    if (had_weather or self.play_state == .stopped) return;
    const made = weather_mod.owner(&self.world) orelse return;
    @import("../environment/weather.zig").beginClear(self.world.getComponentMut(made, weather_mod.Weather).?, clouds_way);
}

/// `get_snap_settings`: the steps the gizmo snaps to, as the FILE says —
/// read fresh, like every other settings getter, and leniently, so a
/// hand-edited bad value answers its default exactly as the gizmo reads it.
pub fn opGetSnapSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    const bytes = self.project.readFile(allocator, "project.json", 1 << 20) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = @import("../project/manifest.zig").parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    return editor_settings.snapOf(parsed.value.editor).json(allocator);
}

/// `set_snap_settings`: a partial `editor.snap`, checked strictly
/// (`editor_settings.snapPatch`) and merged into the file atomically. The
/// live manifest is replaced with it, which is what the gizmo reads every
/// frame — so the next Ctrl-drag uses the new step. Allowed while playing:
/// nothing in the world changes.
pub fn opSetSnapSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    const patch = editor_settings.snapPatch(self.allocator, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_snap_settings", "expected grid (0-1000 m), angle_degrees (0-180) and/or scale_step (0-10): numbers above zero, or null to reset", error.InvalidField),
    };
    defer self.allocator.free(patch);
    const candidate = self.project.manifestWithPatch(self.allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer self.allocator.free(candidate);
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => fail("set_snap_settings", @errorName(err), error.IoFailed),
    };
}

/// `list_camera_bookmarks`: the saved views as the FILE holds them (read
/// fresh, leniently: an entry the engine cannot use is left out).
pub fn opListCameraBookmarks(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const saved = try savedBookmarks(self, arena.allocator());
    return editor_settings.listJson(allocator, saved.slice());
}

/// `set_camera_bookmark`: one view saved, moved or renamed
/// (`editor_settings.setBookmark`), the list written back whole. Allowed
/// while playing: a view is not part of the world.
pub fn opSetCameraBookmark(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const current = try savedBookmarks(self, scratch);
    const next = editor_settings.setBookmark(scratch, current, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NeedsPosition => fail("set_camera_bookmark", "a new slot needs a position (and look_at, or yaw and pitch)", error.InvalidField),
        error.NameTaken => fail("set_camera_bookmark", "another saved view already has that name", error.InvalidField),
        error.NoSuchBookmark, error.InvalidBookmark => fail("set_camera_bookmark", "expected slot 1-9 and name, position, look_at or yaw/pitch (pitch -90..90), projection, ortho_size (0.25-5000); names are 1-48 bytes and never game, editor or a number", error.InvalidField),
    };
    try saveBookmarks(self, scratch, next);
}

/// `delete_camera_bookmark`: by slot number or name.
pub fn opDeleteCameraBookmark(ctx: *anyopaque, key: []const u8) api.Error!void {
    const self = from(ctx);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const current = try savedBookmarks(self, scratch);
    const next = editor_settings.deleteBookmark(current, key) catch
        return fail("delete_camera_bookmark: no saved view called", key, error.NotFound);
    try saveBookmarks(self, scratch, next);
}

/// The saved views as `project.json` holds them NOW — the file, not the
/// parsed manifest, so a write never drops a view somebody added by hand
/// since the project opened. Names live in `scratch`.
fn savedBookmarks(self: *Session, scratch: Allocator) api.Error!editor_settings.List {
    const bytes = self.project.readFile(scratch, "project.json", 1 << 20) catch return error.IoFailed;
    const parsed = @import("../project/manifest.zig").parse(scratch, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    return editor_settings.bookmarksOf(parsed.value.editor);
}

/// Write `list` as `editor.cameras` (atomically, like every settings
/// write), and adopt the manifest the editor reads.
fn saveBookmarks(self: *Session, scratch: Allocator, list: editor_settings.List) api.Error!void {
    const patch = try editor_settings.camerasPatch(scratch, list.slice());
    const candidate = self.project.manifestWithPatch(scratch, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => fail("camera bookmarks", @errorName(err), error.IoFailed),
    };
}

// ─── Tag colours (`editor.tag_colors`, docs/PROJECT_FORMAT.md) ────────

/// `list_tag_colors`: every tag the open scene uses and every tag the
/// FILE colours (read fresh, leniently: a bad entry reads as automatic),
/// sorted by tag, each with the colour the tree draws it in and how many
/// entities carry it.
pub fn opListTagColors(ctx: *anyopaque, allocator: Allocator) api.Error![]api.TagColor {
    const self = from(ctx);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const editor = try fileEditorBlock(self, scratch);

    var counts: std.StringArrayHashMapUnmanaged(u32) = .empty;
    var iterator = self.world.entityIterator();
    while (iterator.next()) |entity| {
        const tag = entity_filter.tagOf(&self.world, entity) orelse continue;
        const slot = try counts.getOrPut(scratch, tag);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
    }
    if (tag_colors.table(editor)) |colors| {
        for (colors.keys()) |tag| {
            if (!tag_colors.validTag(tag)) continue;
            const slot = try counts.getOrPut(scratch, tag);
            if (!slot.found_existing) slot.value_ptr.* = 0;
        }
    }
    const Order = struct {
        keys: []const []const u8,
        pub fn lessThan(order: @This(), left: usize, right: usize) bool {
            return std.mem.lessThan(u8, order.keys[left], order.keys[right]);
        }
    };
    counts.sort(Order{ .keys = counts.keys() });

    const rows = try allocator.alloc(api.TagColor, counts.count());
    var filled: usize = 0;
    errdefer {
        for (rows[0..filled]) |row| freeTagColor(allocator, row);
        allocator.free(rows);
    }
    for (counts.keys(), counts.values()) |tag, count| {
        const resolved = tag_colors.resolve(editor, tag);
        var hex_buffer: [7]u8 = undefined;
        const owned_tag = try allocator.dupe(u8, tag);
        errdefer allocator.free(owned_tag);
        const color = try allocator.dupe(u8, resolved.color);
        errdefer allocator.free(color);
        const hex = try allocator.dupe(u8, resolved.rgb.hex(&hex_buffer));
        rows[filled] = .{ .tag = owned_tag, .color = color, .hex = hex, .saved = resolved.saved, .entities = count };
        filled += 1;
    }
    return rows;
}

fn freeTagColor(allocator: Allocator, row: api.TagColor) void {
    allocator.free(row.tag);
    allocator.free(row.color);
    allocator.free(row.hex);
}

/// Free what `list_tag_colors` answered.
pub fn freeTagColors(allocator: Allocator, rows: []const api.TagColor) void {
    for (rows) |row| freeTagColor(allocator, row);
    allocator.free(rows);
}

/// `set_tag_color`: one tag's colour pinned or cleared
/// (`tag_colors.setPatch`, checked strictly) and merged into the file
/// atomically; the live manifest the tree reads every frame is replaced
/// with it. Allowed while playing: nothing in the world changes.
pub fn opSetTagColor(ctx: *anyopaque, request: api.TagColorRequest) api.Error!void {
    const self = from(ctx);
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const editor = try fileEditorBlock(self, scratch);
    const patch = tag_colors.setPatch(scratch, editor, request.tag, request.color) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidTagColor => fail("set_tag_color", "expected a tag of 1-31 bytes and a colour: " ++ tag_colors.palette_names ++ ", #rrggbb, or auto", error.InvalidField),
    };
    const candidate = self.project.manifestWithPatch(scratch, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => fail("set_tag_color", @errorName(err), error.IoFailed),
    };
}

/// `project.json`'s `editor` block as the FILE holds it now, parsed into
/// `scratch` (an arena: nothing here is freed one by one).
fn fileEditorBlock(self: *Session, scratch: Allocator) api.Error!?std.json.Value {
    const bytes = self.project.readFile(scratch, "project.json", 1 << 20) catch return error.IoFailed;
    const parsed = @import("../project/manifest.zig").parse(scratch, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    return parsed.value.editor;
}

/// `get_theme`: the project's theme as the object `project.json` holds.
pub fn opGetTheme(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    ui.theme.writeJson(&self.theme, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// `set_theme`: a preset, an object of overrides, or both.
pub fn opSetTheme(ctx: *anyopaque, request: api.SetThemeRequest) api.Error!void {
    const self = from(ctx);
    var next = self.theme;
    if (request.preset) |name| {
        const preset = ui.theme.preset(name) orelse
            return fail("set_theme: no preset called", name, error.InvalidField);
        next = ui.theme.fromJson(preset.json) catch return error.OutOfMemory;
        next.draws_as_written = self.theme.draws_as_written;
    }
    if (request.json) |object| {
        // An overlay, not a replacement: the object names only what changes.
        next = ui.theme.overlay(next, object) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail("set_theme", "theme is not a JSON object", error.InvalidField),
        };
    }
    // A font zigame bundles comes into the project before the theme names it,
    // so the theme never names a face the project lacks (docs/ASSETS.md ->
    // "Bundled fonts"): the ones asked for by `fonts`, then the theme's own.
    _ = try bundled_font_ops.ensure(self, request.fonts, true);
    var names: [bundled_font_ops.max_theme_names][]const u8 = undefined;
    _ = try bundled_font_ops.ensure(self, bundled_font_ops.themeFontNames(&next, &names), false);
    // Only fonts asked for: the theme stays as it is, a project with none keeps none.
    if (request.preset == null and request.json == null) return;
    var written: std.Io.Writer.Allocating = .init(self.allocator);
    defer written.deinit();
    ui.theme.writeJson(&next, &written.writer) catch return error.OutOfMemory;
    // One key of `project.json`, rewritten as JSON so nothing else in the
    // file is disturbed (the same door `setFont` takes).
    self.project.setManifestKey(self.allocator, "theme", written.written()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("set_theme", @errorName(err), error.IoFailed),
    };
    self.theme = next;
}

/// `get_strings`: every line of `strings.json`; with a language, that one's lines, and an
/// empty one for each it does not have yet.
pub fn opGetStrings(ctx: *anyopaque, allocator: Allocator, language: []const u8) api.Error![]api.StringEntry {
    const self = from(ctx);
    var lines = try tableOf(self, "get_strings", language);
    defer if (lines) |*other| other.deinit();
    const other = if (lines) |*table| table else return copyStrings(allocator, self.strings.rows(), &.{});
    var missing: std.ArrayList(ui.strings.Entry) = .empty;
    defer missing.deinit(self.allocator);
    for (self.strings.rows()) |row| {
        if (ui.languages.isAbout(row.key) or other.find(row.key) != null) continue;
        try missing.append(self.allocator, .{ .key = row.key, .value = "" });
    }
    return copyStrings(allocator, other.rows(), missing.items);
}

fn copyStrings(allocator: Allocator, rows: []const ui.strings.Entry, more: []const ui.strings.Entry) api.Error![]api.StringEntry {
    var out = try allocator.alloc(api.StringEntry, rows.len + more.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| {
            allocator.free(row.key);
            allocator.free(row.value);
        }
        allocator.free(out);
    }
    for ([_][]const ui.strings.Entry{ rows, more }) |part| for (part) |row| {
        const key = try allocator.dupe(u8, row.key);
        errdefer allocator.free(key);
        out[filled] = .{ .key = key, .value = try allocator.dupe(u8, row.value) };
        filled += 1;
    };
    return out;
}

/// The file `set_string` writes and `get_strings` reads for a language. Null, and nothing
/// said, for the game's own.
fn languageFile(self: *Session, comptime what: []const u8, language: []const u8, buffer: *[ui.languages.max_file_len]u8) api.Error!?[]const u8 {
    if (language.len == 0) return null;
    const tag = ui.languages.Tag.of(language) orelse return fail(what ++ ": no language is called that; name it as machines do, like de, pt-BR or zh-Hans", language, error.InvalidField);
    if (self.language.known.own.tag.is(language)) return null;
    // One that is there keeps the letters it is written with.
    const known = self.language.known.find(language);
    return ui.languages.fileOf(if (known) |one| &one.tag else &tag, buffer);
}

/// The lines of a language as its file has them, none when there is no such file; null is
/// the game's own table. The caller frees it.
fn tableOf(self: *Session, comptime what: []const u8, language: []const u8) api.Error!?ui.Table {
    var buffer: [ui.languages.max_file_len]u8 = undefined;
    const file = try languageFile(self, what, language, &buffer) orelse return null;
    const bytes = self.project.readFile(self.allocator, file, 1 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return ui.strings.empty(self.allocator),
        else => return fail(what ++ ": not read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(bytes);
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return ui.strings.empty(self.allocator);
    return ui.strings.fromJson(self.allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NewerFile => newer_file.refused(self.allocator, what, .strings, file, bytes),
        error.NotJson => fail(what ++ ": the file does not load, and writing it would lose its other lines. Fix it first", file, error.InvalidJson),
    };
}

/// One line of another language's table, and the file with it.
fn setStringIn(self: *Session, request: api.SetStringRequest, table: *ui.Table) api.Error!void {
    var buffer: [ui.languages.max_file_len]u8 = undefined;
    const file = (try languageFile(self, "set_string", request.language, &buffer)).?;
    if (request.remove) {
        _ = table.remove(request.key);
    } else {
        table.set(request.key, request.value) catch return error.OutOfMemory;
    }
    try writeStrings(self, table, file);
    if (language_ops.onFileChanged(self, file)) |err| return fail("set_string", @errorName(err), error.IoFailed);
}

fn writeStrings(self: *Session, table: *const ui.Table, file: []const u8) api.Error!void {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();
    ui.strings.writeJson(table, &out.writer) catch return error.OutOfMemory;
    // The engine's own write: not to come back as a hand edit.
    hot_reload_ops.beforeOwnWrite(self, file);
    self.project.writeFile(file, out.written()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("set_string", @errorName(err), error.IoFailed),
    };
    hot_reload_ops.afterOwnWrite(self, file);
}

/// Free a `get_strings` result.
pub fn freeStrings(allocator: Allocator, rows: []const api.StringEntry) void {
    for (rows) |row| {
        allocator.free(row.key);
        allocator.free(row.value);
    }
    if (rows.len != 0) allocator.free(rows);
}

/// The whole of `strings.json` is written from memory, so a file that does not
/// load (one comma too many) is refused first: its other lines are only there.
fn checkStringsReadable(self: *Session) api.Error!void {
    const bytes = self.project.readFile(self.allocator, ui.strings.file_name, 1 << 20) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return,
        else => return fail("set_string: strings.json not read", @errorName(err), error.IoFailed),
    };
    defer self.allocator.free(bytes);
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return;
    var held = ui.strings.fromJson(self.allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NewerFile => return newer_file.refused(self.allocator, "set_string", .strings, ui.strings.file_name, bytes),
        error.NotJson => return fail("set_string: not written: the file does not load, and writing it would lose its other lines. Fix it first", ui.strings.file_name, error.InvalidJson),
    };
    held.deinit();
}

/// `set_string`: write (or delete) one line and the file with it.
pub fn opSetString(ctx: *anyopaque, request: api.SetStringRequest) api.Error!void {
    const self = from(ctx);
    if (request.key.len == 0) return fail("set_string", "no key", error.InvalidField);
    if (request.key.len > ui.strings.max_key_len) return fail("set_string: key too long", request.key, error.InvalidField);
    if (try tableOf(self, "set_string", request.language)) |other| {
        var table = other;
        defer table.deinit();
        return setStringIn(self, request, &table);
    }
    try checkStringsReadable(self);
    if (request.remove) {
        _ = self.strings.remove(request.key);
    } else {
        self.strings.set(request.key, request.value) catch return error.OutOfMemory;
    }
    try writeStrings(self, &self.strings, ui.strings.file_name);
    if (ui.languages.isAbout(request.key)) language_ops.onOwnChanged(self);
}

// ─── Signing (docs/PACKAGING.md -> "Signing and what players see") ──

/// The signing setup this session's builds use: the person's own file,
/// or the one `signing_config` points at. What `/publish` passes to
/// `bundle.build` as `.signing`.
pub fn signingSetup(self: *const Session) signing.Setup {
    return .{ .source = if (self.signing_config) |path| .{ .file = path } else .user };
}

/// `get_signing`: whether signing is set up on this machine, and what
/// players meet either way. Never a secret.
pub fn opGetSigning(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    // A file that cannot be read or parsed is a status ("invalid"), not
    // an error: the only way this fails is memory.
    return signing.statusJson(allocator, self.io, signingSetup(self)) catch error.OutOfMemory;
}

/// `set_signing`: the CLI's, the Settings page's and — asking the person
/// for every write — the agent's (D27 as amended 2026-09-27).
pub fn opSetSigning(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    var owned: ?[]u8 = null;
    defer if (owned) |path| self.allocator.free(path);
    const path = self.signing_config orelse blk: {
        var environ = signing.readEnviron(self.allocator) catch return error.OutOfMemory;
        defer environ.deinit();
        owned = signing.configPathFrom(self.allocator, &environ) orelse
            return fail("set_signing", "this machine names no config directory", error.NotSupported);
        break :blk owned.?;
    };
    var problem: signing.Problem = .{ .field = "", .message = "" };
    signing.saveAtForProject(self.allocator, self.io, path, json, self.project.root, &problem) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.PasswordInFile => fail("set_signing", "a password never goes in the signing setup; name an environment variable in windows.pfx_password_env", error.InvalidField),
        error.InvalidSigning => blk: {
            log.err("set_signing: {s}: {s}", .{ problem.field, problem.message });
            break :blk error.InvalidField;
        },
        error.NotASigningFile => fail("set_signing", "expected {\"windows\":{...},\"macos\":{...}} with string fields (null resets one)", error.InvalidJson),
        else => fail("set_signing", @errorName(err), error.IoFailed),
    };
}

/// `test_signing`: a scratch program signed with this session's signing
/// setup and verified (`package/signing_check.zig`), in the project's
/// git-ignored `.zigame/signing-test/`, deleted afterwards. Every signing
/// problem is an outcome in the answer, not an error.
pub fn opTestSigning(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    const scratch = std.fs.path.join(self.allocator, &.{ self.project.root, ".zigame", "signing-test" }) catch return error.OutOfMemory;
    defer self.allocator.free(scratch);
    return @import("../package/signing_check.zig").runJson(allocator, self.io, signingSetup(self), scratch, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("test_signing", @errorName(err), error.IoFailed),
    };
}

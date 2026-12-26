//! **`/scenes` — the scene files**.
//!
//! A transient glass sheet like `/camera` and `/assets`: one row per
//! scene file under `scenes/` (and any other loaded one), saying whether it is
//! the start scene, loaded, the base, and the edit target, and offering, in
//! this order, **Open** (replace everything with it), **Add** or **Unload**
//! (load it under the loaded scenes, or take it out), **Start** (the scene the
//! game opens with), **Edit here** (new root entities go into it),
//! **Duplicate** and **Rename**; a footer makes a **new** empty scene.
//!
//! Every change is one of the scene ops — `list_scenes`, `load_scene` with a
//! mode, `create_scene`, `duplicate_scene`, `rename_scene`, `set_start_scene`,
//! `set_active_scene` — the ones `zigame scenes` and the agent use. A change to
//! a FILE (new, duplicate, rename, start) is one direct edit and so one
//! `edit:` checkpoint; a change to what is LOADED (add, unload, edit here) is
//! live session state and only a note. Delete is not here: it stays the CLI's
//! `zigame scenes rm`, refused while anything names the file.
//!
//! From the eleventh scene on they can be searched by typing, and Enter opens
//! the one the keys are on.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const drawer = @import("inspect_drawer.zig");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const Session = @import("../ops/ops.zig").Session;
const scene_files = @import("../project/scene_files.zig");
const log = @import("../util/log.zig").scoped(.scenes);

const Allocator = std.mem.Allocator;

/// The tag the sheet's panel carries.
pub const sheet_tag = "scenes-sheet";
pub const close_tag = "scenes.close";
/// The list, whose height the sheet takes (`preview_pane.fittedSheetRect`).
pub const list_tag = "scenes.list";
/// The footer's name field and its button.
pub const new_field_tag = "scenes.new-name";
pub const new_tag = "scenes.new";
/// The rename field while it is open.
pub const name_field_tag = "scenes.name";
pub const problem_tag = "scenes.problem";
/// The search and its clear button, in a project with many scenes.
pub const search_tag = "scenes.search";
pub const search_clear_tag = "scenes.search.clear";

/// Sheet size, logical pixels.
pub const sheet_width: f32 = 620;

/// What the sheet says when it refuses, on the one line it has for that. **Each fits
/// in the smallest window**: a second line would take the last whole row of the list
/// (`scenes_sheet_tests.zig` draws every one there).
pub const refused = struct {
    pub const list = "The scene list could not be read.";
    pub const load = "Not loaded. /check says why.";
    pub const unload = "That scene could not be unloaded.";
    pub const open = "Not opened. /check says why.";
    pub const save = "Not opened: saving this one failed.";
    pub const start = "The start scene was not saved.";
    pub const target = "Only a loaded scene takes entities.";
    pub const copy_name = "No free name for a copy.";
    pub const copy = "That scene could not be copied.";
    pub const no_name = "Type the new scene's name first.";
    pub const letters = "Use letters, digits, - and _ only.";
    pub const long = std.fmt.comptimePrint("A name has at most {d} characters.", .{max_name});
    pub const taken = "Another scene has that name.";
    pub const create = "That scene could not be created.";
    pub const playing = "Stop the game to rename a scene.";
    pub const rename_field = "That name is taken or too long.";
    pub const rename = "The scene could not be renamed.";
};

/// Longest name of a new scene: what a `load_scene` row has room for, less the
/// folder and the ending.
const max_name = components.reactions.max_target_len - "scenes/.json".len;

/// Most rows the sheet lists. A project with more scenes than this lists the
/// first ones (sorted), and a search looks through all of them.
pub const max_rows: usize = 128;

/// Longest path a row holds (the room a `load_scene` row has, and some).
const max_path: usize = 128;

/// One tag per row for a row's controls: `scenes.open.3`, `scenes.add.3`, …
/// (a dvui tag must be unique in a frame and outlive it, so they are comptime).
pub fn rowTag(comptime prefix: []const u8, index: usize) []const u8 {
    const tags = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var list: [max_rows][]const u8 = undefined;
        for (0..max_rows) |row| list[row] = prefix ++ std.fmt.comptimePrint("{d}", .{row});
        break :blk list;
    };
    return tags[index];
}

/// What the sheet asked the preview to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// Replace everything with this scene: the preview saves what is open
    /// first, exactly as `/screens` does.
    open: []const u8,
    /// A FILE changed (the sheet made the op call): one direct edit.
    edited: []const u8,
    /// What is loaded changed: a note, no checkpoint (nothing on disk moved).
    session: []const u8,
};

/// One scene as the sheet shows it. Fixed storage: the op's answer is freed
/// as soon as it is read.
pub const Row = struct {
    path_text: [max_path]u8 = @splat(0),
    path_len: u8 = 0,
    loaded: bool = false,
    base: bool = false,
    active: bool = false,
    start: bool = false,
    entities: u32 = 0,

    pub fn path(self: *const Row) []const u8 {
        return self.path_text[0..self.path_len];
    }
};

pub const ScenesSheet = struct {
    open: bool = false,
    rows: [max_rows]Row = @splat(.{}),
    count: usize = 0,
    /// Every scene of the project, listed or not.
    total: usize = 0,
    /// Scenes past `max_rows`, of those that are looked for: the last line of the
    /// list says how many.
    left_out: usize = 0,
    search: search_field.Search = .{},
    /// How many scenes are loaded (Unload is offered only while it is not the
    /// last one).
    loaded_count: usize = 0,
    /// The row whose rename field is open, or null.
    renaming: ?usize = null,
    rename_buffer: [max_path + 1]u8 = @splat(0),
    /// The field held the keyboard last frame (see `camera_sheet`).
    rename_focused: bool = false,
    /// The footer's "new scene" name.
    new_buffer: [64]u8 = @splat(0),
    problem: []const u8 = "",
    caption: [160]u8 = @splat(0),
    caption_len: usize = 0,
    /// What `open` hands the preview, kept here so the slice outlives the frame.
    open_path: [max_path]u8 = @splat(0),
    open_len: usize = 0,

    pub fn show(self: *ScenesSheet, session: *Session, allocator: Allocator) void {
        self.open = true;
        self.search.reset();
        self.renaming = null;
        self.problem = "";
        self.refresh(session, allocator);
    }

    /// Whether the list holds only what a search finds.
    pub fn searching(self: *const ScenesSheet) bool {
        return self.search.text().len > 0;
    }

    /// Re-read the list through the op — after every change, so the sheet
    /// shows what the files and the session say.
    pub fn refresh(self: *ScenesSheet, session: *Session, allocator: Allocator) void {
        const list = session.ops().listScenes(allocator) catch |err| {
            log.warn("/scenes: {s}", .{@errorName(err)});
            self.problem = refused.list;
            return;
        };
        defer Session.freeSceneList(allocator, list);
        self.rows = @splat(.{});
        self.count = 0;
        self.total = list.len;
        self.left_out = 0;
        self.loaded_count = 0;
        // With a row for each, the words choose among the rows (`draw`).
        const words = if (list.len > max_rows) self.search.text() else "";
        for (list) |scene| {
            if (scene.loaded) self.loaded_count += 1;
            var row: Row = .{};
            const taken = @min(scene.path.len, row.path_text.len);
            @memcpy(row.path_text[0..taken], scene.path[0..taken]);
            row.path_len = @intCast(taken);
            row.loaded = scene.loaded;
            row.base = scene.base;
            row.active = scene.active;
            row.start = scene.start;
            row.entities = scene.entities;
            if (!list_find.matches(words, entryOf(&row))) continue;
            if (self.count == max_rows) {
                self.left_out += 1;
                continue;
            }
            self.rows[self.count] = row;
            self.count += 1;
        }
    }

    /// The row showing `path`, or null.
    pub fn indexOf(self: *const ScenesSheet, path: []const u8) ?usize {
        for (self.rows[0..self.count], 0..) |*row, index| {
            if (std.mem.eql(u8, row.path(), path)) return index;
        }
        return null;
    }

    fn note(self: *ScenesSheet, comptime format: []const u8, args: anytype) []const u8 {
        const text = std.fmt.bufPrint(&self.caption, format, args) catch "Changed the scenes";
        self.caption_len = text.len;
        return self.caption[0..self.caption_len];
    }

    // ─── The actions ────────────────────────────────────────────────────

    fn load(self: *ScenesSheet, session: *Session, allocator: Allocator, index: usize, mode: api.LoadMode) Outcome {
        var path_buffer: [max_path]u8 = undefined;
        const path = copyPath(&path_buffer, self.rows[index].path());
        session.ops().loadSceneWith(.{ .path = path, .mode = mode }) catch {
            self.problem = if (mode == .unload) refused.unload else refused.load;
            return .none;
        };
        self.problem = "";
        self.refresh(session, allocator);
        return .{ .session = if (mode == .unload) self.note("Unloaded {s}", .{path}) else self.note("Loaded {s} under the open scene", .{path}) };
    }

    fn setStart(self: *ScenesSheet, session: *Session, allocator: Allocator, index: usize) Outcome {
        var path_buffer: [max_path]u8 = undefined;
        const path = copyPath(&path_buffer, self.rows[index].path());
        session.ops().setStartScene(path) catch {
            self.problem = refused.start;
            return .none;
        };
        self.problem = "";
        self.refresh(session, allocator);
        return .{ .edited = self.note("Made {s} the start scene", .{path}) };
    }

    fn setTarget(self: *ScenesSheet, session: *Session, allocator: Allocator, index: usize) Outcome {
        var path_buffer: [max_path]u8 = undefined;
        const path = copyPath(&path_buffer, self.rows[index].path());
        session.ops().setActiveScene(path) catch {
            self.problem = refused.target;
            return .none;
        };
        self.problem = "";
        self.refresh(session, allocator);
        return .{ .session = self.note("New entities go into {s}", .{path}) };
    }

    /// `scenes/level1.json` → the first of `scenes/level1_2.json`,
    /// `scenes/level1_3.json`, … that no file has.
    fn duplicate(self: *ScenesSheet, session: *Session, allocator: Allocator, index: usize) Outcome {
        var path_buffer: [max_path]u8 = undefined;
        const path = copyPath(&path_buffer, self.rows[index].path());
        var target_buffer: [max_path]u8 = undefined;
        const target = freeCopyName(session, path, &target_buffer) orelse {
            self.problem = refused.copy_name;
            return .none;
        };
        session.ops().duplicateScene(.{ .from = path, .to = target }) catch {
            self.problem = refused.copy;
            return .none;
        };
        self.problem = "";
        self.refresh(session, allocator);
        return .{ .edited = self.note("Duplicated {s} as {s}", .{ path, target }) };
    }

    fn startRename(self: *ScenesSheet, index: usize) void {
        self.renaming = index;
        self.rename_focused = false;
        self.problem = "";
        self.rename_buffer = @splat(0);
        const current = self.rows[index].path();
        @memcpy(self.rename_buffer[0..current.len], current);
    }

    /// Enter in the field, or its ✓: `rename_scene`, which rewrites every
    /// reference and reloads what is loaded.
    fn commitRename(self: *ScenesSheet, session: *Session, allocator: Allocator) Outcome {
        const index = self.renaming orelse return .none;
        var from_buffer: [max_path]u8 = undefined;
        const from = copyPath(&from_buffer, self.rows[index].path());
        var typed_buffer: [max_path]u8 = undefined;
        const words = std.mem.trim(u8, std.mem.sliceTo(&self.rename_buffer, 0), " \t");
        const typed = scenePathOf(words, &typed_buffer) orelse {
            self.problem = whyNoPath(words);
            return .none;
        };
        if (std.mem.eql(u8, typed, from)) {
            self.renaming = null;
            return .none;
        }
        const result = session.ops().renameScene(allocator, .{ .from = from, .to = typed }) catch |err| {
            self.problem = switch (err) {
                error.PlayInProgress => refused.playing,
                error.InvalidField => refused.rename_field,
                else => refused.rename,
            };
            return .none;
        };
        defer Session.freeRenameResult(allocator, result);
        self.renaming = null;
        self.problem = "";
        self.refresh(session, allocator);
        if (result.mentions.len > 0) {
            return .{ .edited = self.note("Renamed {s} to {s} ({d} references; check {s})", .{ from, typed, result.references, result.mentions[0] }) };
        }
        return .{ .edited = self.note("Renamed {s} to {s} ({d} references)", .{ from, typed, result.references }) };
    }

    fn create(self: *ScenesSheet, session: *Session, allocator: Allocator) Outcome {
        var path_buffer: [max_path]u8 = undefined;
        const typed = std.mem.trim(u8, std.mem.sliceTo(&self.new_buffer, 0), " \t");
        if (typed.len == 0) {
            self.problem = refused.no_name;
            return .none;
        }
        const path = scenePathOf(typed, &path_buffer) orelse {
            self.problem = whyNoPath(typed);
            return .none;
        };
        session.ops().createScene(path) catch {
            self.problem = if (session.project.exists(path)) refused.taken else refused.create;
            return .none;
        };
        self.new_buffer = @splat(0);
        self.problem = "";
        self.refresh(session, allocator);
        return .{ .edited = self.note("Created {s}", .{path}) };
    }

    // ─── Drawing ────────────────────────────────────────────────────────

    pub fn draw(self: *ScenesSheet, session: *Session, allocator: Allocator, scene: ds.GlassSceneHandle, sheet_rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src())
            .rect(sheet_rect)
            .scene(scene)
            .tag(sheet_tag)
            .gap(layout.snap(theme.space_sm))
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        theme_dvui.focusGlassOnPress(sheet);

        // Esc: close the name field first, then forget the words, then close the
        // sheet. Taken before any widget of the sheet draws, because a focused
        // field would eat it.
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            if (self.renaming != null) {
                self.renaming = null;
                self.problem = "";
            } else if (!self.search.clear()) {
                return .close;
            } else self.lookAgain(session, allocator);
        }

        const crowded = search_field.crowds(self.total);
        {
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Scenes", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            if (crowded) self.drawSearch(true) else ds.spacer(@src());
            if (ds.iconButton(@src(), "close_scenes", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw()) return .close;
        }
        if (!crowded) self.drawSearch(false);
        // Other rows are wanted: a name half typed belongs to one that may go.
        if (self.search.follow) self.renaming = null;
        if (self.search.typed) self.lookAgain(session, allocator);

        var outcome: Outcome = .none;
        {
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .both,
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.list_viewport },
            });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{
                .tag = list_tag,
                .expand = .horizontal,
                .padding = .{ .w = layout.snap(theme.space_md) },
            });
            defer list.deinit();
            var left = list_find.order(self.search.text(), Row, self.rows[0..self.count], entryOf);
            const taken = self.search.settle(left.count());
            var position: usize = 0;
            while (left.next()) |index| : (position += 1) {
                const asked = self.drawRow(session, allocator, index, position, sheet_rect.w < narrow_sheet);
                if (asked != .none) outcome = asked;
                if (taken == position) outcome = self.openRow(index);
            }
            if (position == 0 and self.total > 0) search_field.nothing(@src(), "scene", self.search.text());
            if (self.total == 0) {
                dvui.labelNoFmt(@src(), "No scenes in scenes/ yet.", .{}, .{
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                });
            }
            theme_dvui.leftOut(@src(), "Not listed: {d} more in scenes/. Type part of a name above to find one.", self.left_out);
        }

        // The status line and the footer in a box of their own: the footer's
        // field and button are not a row of the list above (`ui_lint.column`
        // compares the rows of one container).
        var bottom = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer bottom.deinit();
        if (self.problem.len > 0 or !crowded) {
            var status = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            });
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else if (sheet_rect.w < narrow_sheet) "Open replaces · Add loads under" else "Open replaces · Add loads under · Edit here takes new entities", .{}, .{
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else theme_dvui.onGlass(.weak) },
                .tag = if (self.problem.len > 0) problem_tag else null,
            });
        }
        {
            var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                // The field has a margin of its own.
                .padding = .{ .x = layout.snap(layout.text_inset - drawer.value_margin), .w = layout.snap(layout.text_inset) },
                .min_size_content = .{ .w = 0, .h = layout.snap(field_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(field_height) },
            });
            defer footer.deinit();
            var entered = false;
            {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = new_field_tag });
                defer cell.deinit();
                const field = drawer.textFieldEx(@src(), 0xd00, &self.new_buffer, .{
                    .fill_cell = true,
                    .placeholder = "new scene name",
                });
                if (field.enter_pressed) entered = true;
            }
            if (ds.button(@src(), "New scene").tag(new_tag).variant(.filled).size(.sm).gravityY(0.5).draw()) entered = true;
            if (entered) outcome = self.create(session, allocator);
        }
        return outcome;
    }

    fn openRow(self: *ScenesSheet, index: usize) Outcome {
        const path = self.rows[index].path();
        self.open_len = @min(path.len, self.open_path.len);
        @memcpy(self.open_path[0..self.open_len], path[0..self.open_len]);
        return .{ .open = self.open_path[0..self.open_len] };
    }

    fn drawSearch(self: *ScenesSheet, beside_title: bool) void {
        self.search.draw(@src(), self.total, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search scenes", .in_row = beside_title, .under_title = !beside_title });
    }

    /// Other words: with more scenes than rows, they are looked for in all of
    /// them, not in the rows there are.
    fn lookAgain(self: *ScenesSheet, session: *Session, allocator: Allocator) void {
        if (self.total > max_rows) self.refresh(session, allocator);
    }

    /// One scene: its path and what it is, then the actions. A narrow sheet has
    /// no room for them beside each other: there the actions go under the words.
    fn drawRow(self: *ScenesSheet, session: *Session, allocator: Allocator, index: usize, position: usize, narrow: bool) Outcome {
        const theme = ds.tokens.current;
        const renaming = self.renaming == index;
        const height = if (renaming) layout.snap(field_height) else layout.control_height;
        const gap = layout.snap(theme.space_2xs);
        const two_lines = narrow and !renaming;
        const tall = if (two_lines) 2 * height + gap else height;
        var line = dvui.box(@src(), .{ .dir = if (two_lines) .vertical else .horizontal, .gap = gap }, .{
            .id_extra = 2 * index + @intFromBool(two_lines),
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = tall },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = tall },
        });
        defer line.deinit();
        self.search.mark(position, line.data());
        const row = &self.rows[index];

        if (renaming) {
            var committed = false;
            {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height + 2 * drawer.value_margin) }, .tag = name_field_tag });
                defer cell.deinit();
                const field = drawer.textFieldEx(@src(), 0xe00 + index, &self.rename_buffer, .{
                    .fill_cell = true,
                    .placeholder = "scenes/name.json",
                    .focus_now = !self.rename_focused,
                    .select_on_focus = true,
                });
                self.rename_focused = field.focused;
                if (field.enter_pressed) committed = true;
            }
            if (ds.iconButton(@src(), "scenes_rename_ok", ds.icons.check).idExtra(index).tag(rowTag("scenes.rename-ok.", index)).variant(.accent_ghost).size(.sm).gravityY(0.5).draw()) committed = true;
            if (ds.iconButton(@src(), "scenes_rename_cancel", ds.icons.x).idExtra(index).tag(rowTag("scenes.rename-cancel.", index)).variant(.ghost).size(.sm).gravityY(0.5).draw()) {
                self.renaming = null;
                self.problem = "";
                return .none;
            }
            if (committed) return self.commitRename(session, allocator);
            return .none;
        }

        {
            // They take what the actions leave.
            var words = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = height },
                .max_size_content = .{ .w = 0, .h = height },
            });
            defer words.deinit();
            // The name: the file, in the ink of what it is. (Every button below
            // is the same ghost variant, enabled or not: an accent variant is a
            // pixel wider a side, and the columns stop lining up.) A long path is
            // cut, so that the buttons keep their room.
            theme_dvui.oneLine(@src(), row.path(), .{}, .{
                .id_extra = index,
                .expand = .horizontal,
                .max_size_content = .{ .w = layout.snap(layout.name_least), .h = dvui.max_float_safe },
                .font = if (row.loaded) ds.fontMedium(theme.font_size_md) else ds.font(theme.font_size_md),
                .color_text = .{ .color = if (row.loaded) theme_dvui.onGlass(.primary) else theme_dvui.onGlass(.muted) },
                .gravity_y = 0.5,
            });
            var what_buffer: [64]u8 = undefined;
            // A fixed column, so every row's buttons line up under each other
            // whatever the row says it is (`ui_lint.column`). Over the buttons it
            // is as wide as its words, and cut before the path is.
            const what_least = if (two_lines) 0 else layout.snap(what_column);
            const what_most = layout.snap(if (two_lines) what_over_buttons else what_column);
            theme_dvui.oneLine(@src(), describe(row, &what_buffer), .{}, .{
                .id_extra = index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (row.active) theme.accent else theme_dvui.onGlass(.weak) },
                .gravity_y = 0.5,
                .min_size_content = .{ .w = what_least, .h = 0 },
                .max_size_content = .{ .w = what_most, .h = dvui.max_float_safe },
                .tag = rowTag("scenes.what.", index),
            });
        }
        var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .id_extra = index });
        defer actions.deinit();

        if (action("scenes_open", ds.icons.folder_open, index, 0, rowTag("scenes.open.", index), "Open: replace everything with this scene")) {
            return self.openRow(index);
        }
        // ⚠ **An action that does not apply is a GAP, not a disabled button.**
        // A disabled icon-only `ds` button draws its glyph at the size's
        // default rather than the square the enabled one is given, so it came
        // out 2 px wider and every button after it left the column
        // (`ui_lint.column`, 2026-09-24). The "what" column already says why
        // the action is missing: start, open, new here.
        if (row.loaded) {
            if (self.loaded_count > 1) {
                if (action("scenes_unload", ds.icons.layers_minus, index, 1, rowTag("scenes.unload.", index), "Unload: take this scene out of the world")) {
                    return self.load(session, allocator, index, .unload);
                }
            } else buttonGap(index, 0);
        } else {
            if (action("scenes_add", ds.icons.layers_plus, index, 2, rowTag("scenes.add.", index), "Add: load this scene under the open one")) {
                return self.load(session, allocator, index, .additive);
            }
        }
        if (!row.start) {
            if (action("scenes_start", ds.icons.flag, index, 3, rowTag("scenes.start.", index), "Start: the game opens with this scene")) {
                return self.setStart(session, allocator, index);
            }
        } else buttonGap(index, 1);
        if (row.loaded and !row.active) {
            if (action("scenes_target", ds.icons.crosshair, index, 4, rowTag("scenes.target.", index), "Edit here: new entities go into this scene")) {
                return self.setTarget(session, allocator, index);
            }
        } else buttonGap(index, 2);
        if (action("scenes_duplicate", ds.icons.copy, index, 5, rowTag("scenes.duplicate.", index), "Duplicate this scene file")) {
            return self.duplicate(session, allocator, index);
        }
        if (action("scenes_rename", ds.icons.pencil, index, 6, rowTag("scenes.rename.", index), "Rename, and rewrite every reference to it")) {
            self.startRename(index);
        }
        return .none;
    }
};

/// What the search reads of a scene: "start" finds the one the game opens with.
fn entryOf(row: *const Row) list_find.Entry {
    return .{
        .name = std.fs.path.stem(row.path()),
        .place = row.path(),
        .about = if (row.start) "start" else "",
        .also = if (row.loaded) "loaded open" else "",
    };
}

/// "start · base · 3", "loaded · new here · 12", "" — what a row IS, in words.
pub fn describe(row: *const Row, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var parts: usize = 0;
    const words = [_]struct { on: bool, text: []const u8 }{
        .{ .on = row.start, .text = "start" },
        .{ .on = row.base, .text = "open" },
        .{ .on = row.loaded and !row.base, .text = "loaded" },
        .{ .on = row.active and row.loaded, .text = "new here" },
    };
    for (words) |word| {
        if (!word.on) continue;
        if (parts > 0) writer.writeAll(" · ") catch {};
        writer.writeAll(word.text) catch {};
        parts += 1;
    }
    if (row.loaded) writer.print(" · {d}", .{row.entities}) catch {};
    return writer.buffered();
}

/// What a person typed as a scene's name, as the path a scene op takes:
/// `level3`, `level3.json` and `scenes/level3.json` all mean
/// `scenes/level3.json`. Null when the result is not a new scene's path.
pub fn scenePathOf(typed: []const u8, buffer: []u8) ?[]const u8 {
    var name = typed;
    if (std.mem.startsWith(u8, name, "scenes/")) name = name["scenes/".len..];
    if (std.mem.endsWith(u8, name, ".json")) name = name[0 .. name.len - ".json".len];
    if (name.len == 0) return null;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '/';
        if (!ok) return null;
    }
    const path = std.fmt.bufPrint(buffer, "scenes/{s}.json", .{name}) catch return null;
    if (!scene_files.isScenePath(path)) return null;
    return path;
}

/// Why `typed` is no scene's name, when `scenePathOf` has none for it.
fn whyNoPath(typed: []const u8) []const u8 {
    for (typed) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-_/.", byte) == null) return refused.letters;
    }
    var name = typed;
    if (std.mem.startsWith(u8, name, "scenes/")) name = name["scenes/".len..];
    if (std.mem.endsWith(u8, name, ".json")) name = name[0 .. name.len - ".json".len];
    if (name.len == 0) return refused.no_name;
    return if (name.len > max_name) refused.long else refused.letters;
}

/// The first `<stem>_<n>.json` next to `path` that no file has.
fn freeCopyName(session: *Session, path: []const u8, buffer: []u8) ?[]const u8 {
    const stem = if (std.mem.endsWith(u8, path, ".json")) path[0 .. path.len - ".json".len] else path;
    var number: usize = 2;
    while (number < 100) : (number += 1) {
        const candidate = std.fmt.bufPrint(buffer, "{s}_{d}.json", .{ stem, number }) catch return null;
        if (!scene_files.isScenePath(candidate)) return null;
        if (!session.project.exists(candidate)) return candidate;
    }
    return null;
}

/// One row action: a small ghost icon button with its words in a tooltip
/// (the icon alone does not say "load under"). The tooltip is drawn inside a
/// wrapper of the button's own size, so each has an id of its own and the
/// wrapper is what lines up in the columns.
fn action(comptime name: [:0]const u8, icon: []const u8, index: usize, slot: usize, tag: []const u8, tip: []const u8) bool {
    var wrap = dvui.box(@src(), .{}, .{ .id_extra = index * 8 + slot, .gravity_y = 0.5 });
    defer wrap.deinit();
    const rect = wrap.data().rectScale().r;
    const clicked = ds.iconButton(@src(), name, icon).idExtra(index).tag(tag).variant(.ghost).size(.sm).draw();
    ds.tooltip(@src(), rect).text(tip).draw();
    return clicked;
}

/// The room one small icon button takes, where the button is not.
fn buttonGap(index: usize, slot: usize) void {
    const width = layout.control_height;
    var box = dvui.box(@src(), .{}, .{
        .id_extra = index * 8 + slot,
        .min_size_content = .{ .w = width, .h = 0 },
        .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
    });
    box.deinit();
}

fn copyPath(buffer: []u8, path: []const u8) []const u8 {
    const taken = @min(path.len, buffer.len);
    @memcpy(buffer[0..taken], path[0..taken]);
    return buffer[0..taken];
}

/// A row with a text entry in it: the Settings fields' cell height, whole at
/// 1.0, 1.75 and 2.0 (`camera_sheet.field_height`).
const field_height: f32 = 40;
/// What a row IS ("start · open · 12"), logical pixels: the widest wording
/// in the small face, so the buttons after it share their columns.
const what_column: f32 = 150;
/// The most of it when the buttons are on a line of their own.
const what_over_buttons: f32 = 90;
/// A sheet narrower than this has no room for a path, what it is and six
/// buttons beside each other.
const narrow_sheet: f32 = 520;

test {
    _ = @import("scenes_sheet_tests.zig");
}

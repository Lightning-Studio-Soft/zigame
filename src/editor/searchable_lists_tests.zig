//! **Every list of the editor, by name** (src/editor/CLAUDE.md → a list that can
//! hold more than ten entries has a search field; one that never can does not).
//! `lists` says of each how many entries it can have and how it is searched; a
//! scan of the sources finds a list nobody wrote into it; and each one with a
//! search is opened in the real window, with more than ten entries in it, typed
//! into and taken from. The field itself is `search_field_tests.zig`'s, the
//! dropdown's `drawer_long_list_tests.zig`'s.
const std = @import("std");
const dvui = @import("dvui");
const art_styles = @import("../project/art_styles.zig");
const audio_settings = @import("../project/audio_settings.zig");
const editor_settings = @import("../project/editor_settings.zig");
const features = @import("../project/features.zig");
const physics_settings = @import("../project/physics_settings.zig");
const sfx = @import("../sound_design/sfx.zig");
const templates = @import("../project/templates.zig");
const Session = @import("../ops/ops.zig").Session;
const screens_mod = @import("../components/screens.zig");
const account_choice = @import("account_choice.zig");
const accounts_settings = @import("accounts_settings.zig");
const debug_menu = @import("debug_menu.zig");
const demo_mod = @import("lane_views_demo.zig");
const drawer_long_list = @import("drawer_long_list.zig");
const drawer_rules = @import("drawer_rules.zig");

const lane_views = @import("lane_views.zig");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const merge_sheet = @import("merge_sheet.zig");
const preview_pane = @import("preview_pane.zig");
const preview_sheets = @import("preview_sheets.zig");
const search_field = @import("search_field.zig");
const settings_catalog = @import("settings_catalog.zig");
const settings_sheet = @import("settings_sheet.zig");
const Shell = @import("shell.zig").Shell;
const shortcuts = @import("shortcuts.zig");
const theme_sheet = @import("theme_sheet.zig");
const tour_pane_tests = @import("tour_pane_tests.zig");
const trusted_projects = @import("trusted_projects.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Editor = tour_pane_tests.Editor;

/// As many as the project has: no end to it.
const any = std.math.maxInt(usize);

const Answer = union(enum) {
    /// The tag of its search, and where it is typed into: in `drives` below, or
    /// in the file named here.
    field: struct { tag: []const u8, tests: ?[]const u8 = null },
    /// Never more than ten: no field.
    short,
    /// Nobody picks an entry out of it: what it is instead.
    read: []const u8,
};

const List = struct {
    name: []const u8,
    /// Where it is drawn.
    files: []const []const u8,
    /// The most entries it can have.
    most: usize,
    answer: Answer,
};

fn searched(comptime tag: []const u8) Answer {
    return .{ .field = .{ .tag = tag } };
}

const lists = [_]List{
    // The drawer.
    .{ .name = "every dropdown of a component, Add component", .files = &.{ "drawer_long_list.zig", "drawer_widgets.zig", "drawer_field_rows.zig", "drawer_panel.zig", "drawer_reactions.zig", "drawer_import.zig" }, .most = any, .answer = .{ .field = .{ .tag = drawer_long_list.search_tag, .tests = "drawer_long_list_tests.zig" } } },
    .{ .name = "the scene's tree", .files = &.{"drawer_tree.zig"}, .most = any, .answer = searched("tree.filter") },
    .{ .name = "the add palette", .files = &.{"drawer_tree.zig"}, .most = drawer_rules.palette.len, .answer = searched("palette.search") },
    .{ .name = "a prefab's overrides", .files = &.{"prefab_card.zig"}, .most = any, .answer = .{ .field = .{ .tag = "prefab.search", .tests = "prefab_card_tests.zig" } } },
    .{ .name = "the menu of a tree row", .files = &.{"drawer_tree.zig"}, .most = 9, .answer = .short },
    .{ .name = "an entity's components and their fields", .files = &.{ "drawer_panel.zig", "inspect_drawer.zig" }, .most = any, .answer = .{ .read = "a form: Add component finds one, and each has a heading to fold it" } },

    // The sheets of the preview.
    .{ .name = "prefabs", .files = &.{"prefabs_sheet.zig"}, .most = @import("prefabs_sheet.zig").max_rows, .answer = searched("prefabs.search") },
    .{ .name = "scenes", .files = &.{"scenes_sheet.zig"}, .most = @import("scenes_sheet.zig").max_rows, .answer = searched("scenes.search") },
    .{ .name = "screens", .files = &.{"screens_sheet.zig"}, .most = @import("screens_sheet.zig").max_rows, .answer = searched("screens.search") },
    .{ .name = "assets", .files = &.{"assets_sheet.zig"}, .most = @import("assets_sheet.zig").max_rows, .answer = searched("assets-filter") },
    .{ .name = "input actions", .files = &.{"input_sheet.zig"}, .most = any, .answer = searched("input-filter") },
    .{ .name = "the theme's settings", .files = &.{"theme_sheet.zig"}, .most = theme_sheet.fields.len, .answer = searched("theme.search") },
    .{ .name = "sound presets", .files = &.{"sound_sheet.zig"}, .most = std.enums.values(sfx.Preset).len, .answer = searched("sounds.search") },
    .{ .name = "what zigame can do", .files = &.{"features_sheet.zig"}, .most = features.all.len, .answer = searched("features.search") },
    .{ .name = "keyboard and mouse", .files = &.{"preview_sheets.zig"}, .most = shortcuts.table.len, .answer = searched("preview-shortcut-search") },
    .{ .name = "snapshots", .files = &.{"preview_play.zig"}, .most = preview_pane.max_snapshot_rows, .answer = searched("preview-snapshot-search") },
    .{ .name = "art styles", .files = &.{"style_sheet.zig"}, .most = art_styles.looks.len + 1, .answer = .short },
    .{ .name = "saved camera views", .files = &.{"camera_sheet.zig"}, .most = editor_settings.max_slot, .answer = .short },
    .{ .name = "a state graph", .files = &.{"state_graph_sheet.zig"}, .most = any, .answer = .{ .read = "a drawing: its states have a place, and are moved with the mouse" } },
    .{ .name = "what a build made", .files = &.{"publish_sheet.zig"}, .most = 16, .answer = .{ .read = "a report of the build that has just ended" } },
    .{ .name = "a script or a document", .files = &.{ "script_sheet.zig", "document_sheet.zig" }, .most = any, .answer = .{ .read = "a text" } },

    // The menus of the preview's bar.
    .{ .name = "the bar's more-menu", .files = &.{"preview_toolbar.zig"}, .most = @import("preview_toolbar.zig").most_menu_rows, .answer = searched(preview_pane.overflow_search_tag) },
    .{ .name = "debug layers", .files = &.{"debug_menu.zig"}, .most = debug_menu.rows, .answer = searched(debug_menu.search_tag) },
    .{ .name = "the time menu", .files = &.{"preview_play.zig"}, .most = 4, .answer = .short },
    .{ .name = "the help menu", .files = &.{"help_menu.zig"}, .most = 5, .answer = .short },
    .{ .name = "the log and the performance pages", .files = &.{ "preview_status.zig", "perf_overlay.zig" }, .most = any, .answer = .{ .read = "a report, newest last" } },

    // The agents' copies.
    .{ .name = "the copy Play plays", .files = &.{"lane_views.zig"}, .most = lane_views.max_views, .answer = searched(lane_views.pick_search_tag) },
    .{ .name = "a copy's changes", .files = &.{"merge_sheet.zig"}, .most = any, .answer = searched(merge_sheet.search_tag) },
    .{ .name = "a merge's conflicts", .files = &.{"merge_sheet.zig"}, .most = any, .answer = searched(merge_sheet.search_tag) },
    .{ .name = "the copies' pictures", .files = &.{"lane_views.zig"}, .most = lane_views.max_views, .answer = .{ .read = "pictures of games being played, seen all together" } },

    // The chat.
    .{ .name = "the chat and its long cards", .files = &.{ "chat_transcript.zig", "follow_scroll.zig", "approval_card.zig", "upgrade_card.zig" }, .most = any, .answer = .{ .read = "what was said and what was found, in order" } },
    .{ .name = "the timeline's popover", .files = &.{"chat_top_row.zig"}, .most = 8, .answer = .short },
    .{ .name = "checkpoints", .files = &.{"chat_history_sheet.zig"}, .most = @import("history_cards.zig").max_sheet_rows, .answer = searched("history-filter") },
    .{ .name = "files a rollback kept aside", .files = &.{"chat_history_sheet.zig"}, .most = any, .answer = .{ .field = .{ .tag = "history-filter", .tests = "searchable_lists_tests.zig" } } },
    .{ .name = "versions", .files = &.{"chat_history_sheet.zig"}, .most = any, .answer = searched("history-filter") },
    .{ .name = "forks", .files = &.{"chat_history_sheet.zig"}, .most = any, .answer = searched("history-filter") },
    .{ .name = "agents and models", .files = &.{"chat_model_picker.zig"}, .most = @import("chat_model_picker.zig").max_rows, .answer = .{ .field = .{ .tag = "agent-picker.search", .tests = "chat_model_picker_tests.zig" } } },
    .{ .name = "the accounts of every agent", .files = &.{ "chat_model_picker.zig", "picker_accounts.zig" }, .most = any, .answer = .{ .field = .{ .tag = "agent-picker.search", .tests = "picker_accounts_tests.zig" } } },
    .{ .name = "which account answers instead", .files = &.{"account_choice.zig"}, .most = any, .answer = .{ .field = .{ .tag = account_choice.search_tag, .tests = "picker_accounts_tests.zig" } } },
    .{ .name = "what Blender is making", .files = &.{"blender_jobs_card.zig"}, .most = @import("blender_jobs_card.zig").max_rows, .answer = .short },
    .{ .name = "commands and mentions", .files = &.{ "chat_mentions.zig", "mentions.zig" }, .most = any, .answer = .{ .field = .{ .tag = "", .tests = "mention_popup_tests.zig" } } },

    // Settings.
    .{ .name = "settings", .files = &.{ "settings_nav.zig", "settings_rows.zig" }, .most = std.enums.values(settings_catalog.Setting).len, .answer = searched("settings.search") },
    .{ .name = "the values of a setting", .files = &.{ "settings_keys.zig", "settings_rows.zig" }, .most = most_values, .answer = .short },
    .{ .name = "the rows of a page of Settings", .files = &.{
        "settings_sheet.zig",          "agent_settings_page.zig",    "appearance_settings_page.zig", "art_settings_page.zig",
        "lanes_settings_page.zig",     "metadata_settings_page.zig", "network_settings_page.zig",    "performance_settings_page.zig",
        "rendering_settings_page.zig", "signing_settings_page.zig",  "snap_settings_page.zig",       "window_settings_page.zig",
    }, .most = any, .answer = .{ .read = "a form: the search over the settings finds each row" } },
    .{ .name = "the accounts on this computer", .files = &.{"accounts_settings.zig"}, .most = any, .answer = .{ .field = .{ .tag = accounts_settings.search_tag, .tests = "accounts_settings_tests.zig" } } },
    .{ .name = "remembered permissions", .files = &.{"permissions_settings_page.zig"}, .most = @import("permissions_settings_page.zig").max_read, .answer = searched("permissions.search") },
    .{ .name = "trusted projects", .files = &.{"privacy_settings_page.zig"}, .most = any, .answer = searched("settings-trusted-search") },
    .{ .name = "physics layers", .files = &.{"physics_settings_page.zig"}, .most = physics_settings.max_layers, .answer = searched("physics.search") },
    .{ .name = "audio buses", .files = &.{ "audio_settings_page.zig", "settings_mix.zig" }, .most = audio_settings.max_buses + 1, .answer = .short },

    // The first page.
    .{ .name = "recent projects", .files = &.{"welcome_recent.zig"}, .most = any, .answer = .{ .field = .{ .tag = "welcome-search", .tests = "recent_tests.zig" } } },
    .{ .name = "templates and examples", .files = &.{ "welcome.zig", "welcome_pages.zig" }, .most = templates.examples.len, .answer = .short },
};

/// The most values a setting has side by side, the file's own among them.
const most_values = blk: {
    @setEvalBranchQuota(100_000);
    var most: usize = 0;
    for (std.enums.values(settings_catalog.Setting)) |setting| {
        const key = setting.info().key orelse continue;
        switch (key.control) {
            .choices => |choices| most = @max(most, choices.len + 1),
            else => {},
        }
    }
    break :blk most;
};

fn listNamed(name: []const u8) *const List {
    for (&lists) |*list| if (std.mem.eql(u8, list.name, name)) return list;
    std.debug.panic("no list is called \"{s}\"", .{name});
}

test "searchable lists: one with more than ten entries has a search, one that never has more has none" {
    for (&lists) |*list| {
        errdefer std.debug.print("\"{s}\" can have {d} entries\n", .{ list.name, list.most });
        switch (list.answer) {
            .short => try expect(!list_find.needed(list.most)),
            .field => |field| {
                try expect(list_find.needed(list.most));
                if (field.tests != null) continue;
                try expect(for (&drives) |*drive| {
                    if (std.mem.eql(u8, drive.list, list.name)) break true;
                } else false);
            },
            .read => |why| try expect(why.len > 0),
        }
    }
    // Each is opened with more than ten entries, once.
    for (&drives, 0..) |*drive, index| {
        try expect(listNamed(drive.list).answer == .field);
        for (drives[0..index]) |*earlier| try expect(!std.mem.eql(u8, earlier.list, drive.list));
    }
}

/// What a list is drawn with: a file with one of these has a list to answer for.
const list_makers = [_][]const u8{
    "scrollArea(",        "ScrollAreaWidget", "floatingMenu(", "FloatingMenuWidget",
    "popover(",           "DropdownWidget",   "fieldDropdown", "dvui.FloatingWidget",
    "search.draw(@src()", "rows.body(",
};
/// Files with one of them and no list: what floats is the tour's bubble, and the
/// lint names the widgets it measures.
const no_lists = [_][]const u8{ "tour.zig", "ui_lint.zig" };

fn hasList(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, code, "//") or std.mem.indexOf(u8, code, "@import(") != null) continue;
        for (list_makers) |maker| if (std.mem.indexOf(u8, code, maker) != null) return true;
    }
    return false;
}

test "searchable lists: every file of the editor that draws a list is in the table" {
    var folder = try std.Io.Dir.cwd().openDir(io, "src/editor", .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    var drawn: usize = 0;
    var missing: usize = 0;
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.name, "_tests.zig")) continue;
        const source = try folder.readFileAlloc(io, entry.name, allocator, .limited(4 << 20));
        defer allocator.free(source);
        if (!hasList(source)) continue;
        drawn += 1;
        const named = for (no_lists) |name| {
            if (std.mem.eql(u8, name, entry.name)) break true;
        } else for (&lists) |*list| {
            const here = for (list.files) |name| {
                if (std.mem.eql(u8, name, entry.name)) break true;
            } else false;
            if (here) break true;
        } else false;
        if (named) continue;
        missing += 1;
        std.debug.print("{s} draws a list: write it into `lists`, with the most entries it can have\n", .{entry.name});
    }
    try expectEqual(@as(usize, 0), missing);
    try expect(drawn > 30);
    // And the table names no file that is gone.
    for (&lists) |*list| {
        for (list.files) |name| try folder.access(io, name, .{});
        switch (list.answer) {
            .field => |field| if (field.tests) |name| try folder.access(io, name, .{}),
            else => {},
        }
    }
}

// ─── Every list, open ───────────────────────────────────────────────────────

/// What the project has twelve of. The first is out of the way of the last.
const things = [_][]const u8{
    "anvil", "barrel", "cart",    "drum", "easel",  "flask",
    "gate",  "hammer", "inkwell", "jug",  "kettle", "lantern",
};

/// Something of a list, on the screen.
const Mark = union(enum) {
    tag: []const u8,
    /// Whatever has these words, in any case, in the panel its search is in: a
    /// notice or the chat may say them too. Not the field they are typed in. Only
    /// what is in view has words.
    words: []const u8,
    /// Any of `things` but the one searched for, where their order is nobody's
    /// promise.
    others,
};

/// Who opens the lists, and what is behind them.
const Stage = struct {
    editor: *Editor,
    demo: ?*demo_mod.Demo = null,
    /// The entities there were when the list opened.
    entities: usize = 0,

    fn preview(self: *Stage) *preview_pane.PreviewPane {
        return &self.editor.scene.preview;
    }

    fn write(self: *Stage, comptime path: []const u8, name: []const u8, bytes: []const u8) !void {
        var buffer: [96]u8 = undefined;
        try self.editor.session.project.writeFile(try std.fmt.bufPrint(&buffer, path, .{name}), bytes);
    }

    /// A physics layer for each of `things`, and Settings closed again.
    fn makeLayers(self: *Stage) !void {
        self.preview().openSettingsAt(.physics);
        const physics = &self.preview().settings_sheet.physics_page;
        physics.count = things.len + 1;
        for (things, physics.names[1..][0..things.len]) |name, *kept| {
            kept.* = @splat(0);
            @memcpy(kept[0..name.len], name);
        }
        try expect(physics.apply(self.editor.session, allocator));
        self.preview().settings_sheet.open = false;
        try self.editor.frames(30);
    }

    fn writePrefab(self: *Stage, name: []const u8) !void {
        var buffer: [256]u8 = undefined;
        try self.write("prefabs/{s}.json", name, try std.fmt.bufPrint(&buffer,
            \\{{ "zigame_scene": 1, "entities": [
            \\  {{ "id": 0, "name": "{s}", "parent": null, "components": {{ "Transform": {{ "position": [0, 0, 0] }} }} }}
            \\] }}
        , .{name}));
    }

    /// Where `mark` is, and whether it is in view; null when it is not drawn.
    fn find(self: *Stage, mark: Mark, field: []const u8) !?struct { at: dvui.Point.Physical, seen: bool } {
        const tags = &self.editor.harness.window().tags;
        const wanted: []const []const u8 = switch (mark) {
            .tag => |name| {
                const found = tags.get(name) orelse return null;
                return .{ .at = found.rect.center(), .seen = found.visible };
            },
            .words => |*words| words[0..1],
            .others => things[0 .. things.len - 1],
        };
        const typed_in: dvui.Rect.Physical = if (tags.get(field)) |found| found.rect else .{};
        var dump = try self.editor.measured(.shell);
        defer dump.deinit();
        const panel = panelOf(&dump, field) orelse return null;
        for (dump.frame.widgets) |*widget| {
            if (!widget.visible or widget.subwindow != panel) continue;
            for (wanted) |words| {
                if (std.ascii.findIgnoreCase(widget.text, words) != null) break;
            } else continue;
            const place = widget.physical;
            const middle: dvui.Point.Physical = .{ .x = place.x + place.w / 2, .y = place.y + place.h / 2 };
            if (!typed_in.contains(middle)) return .{ .at = middle, .seen = true };
        }
        return null;
    }

    fn panelOf(dump: *const ui_dump.Dump, field: []const u8) ?u64 {
        for (dump.frame.widgets) |*widget| if (std.mem.eql(u8, widget.tag, field)) return widget.subwindow;
        return null;
    }

    /// How tall the panel of `field` is.
    fn tall(self: *Stage, field: []const u8) !f32 {
        var dump = try self.editor.measured(.shell);
        defer dump.deinit();
        const panel = panelOf(&dump, field) orelse return error.TagNotFound;
        for (self.editor.harness.window().subwindows.stack.items) |sub| {
            if (sub.id.asU64() == panel) return sub.rect.h;
        }
        return error.TagNotFound;
    }

    /// Whether all of `tag` is in the part of its list that shows, top to bottom.
    fn isWhole(self: *Stage, tag: []const u8) !bool {
        var dump = try self.editor.measured(.shell);
        defer dump.deinit();
        const widgets = dump.frame.widgets;
        for (widgets) |*widget| {
            if (!std.mem.eql(u8, widget.tag, tag)) continue;
            var above = widget.parent;
            while (above) |index| : (above = widgets[index].parent) {
                if (!std.mem.eql(u8, widgets[index].name, "ScrollContainer")) continue;
                const shows = widgets[index].border;
                const inside = widget.border.y >= shows.y - 0.5 and widget.border.y + widget.border.h <= shows.y + shows.h + 0.5;
                if (!inside) std.debug.print("\"{s}\" is at {d:.0}..{d:.0}, the list shows {d:.0}..{d:.0}\n", .{ tag, widget.border.y, widget.border.y + widget.border.h, shows.y, shows.y + shows.h });
                return inside;
            }
        }
        return error.TagNotFound;
    }

    /// What the panel of `field` says, for somebody who reads why a test failed.
    fn tell(self: *Stage, field: []const u8) void {
        var dump = self.editor.measured(.shell) catch return;
        defer dump.deinit();
        const panel = panelOf(&dump, field) orelse return std.debug.print("\"{s}\" is not there\n", .{field});
        for (dump.frame.widgets) |*widget| {
            if (widget.subwindow != panel or !widget.visible or widget.text.len == 0) continue;
            std.debug.print("  {s}{s}\n", .{ if (widget.focused) "[keyboard] " else "", widget.text[0..@min(widget.text.len, 80)] });
        }
    }

    /// Frames until `tag` is on the screen, or is not: a sheet slides in and
    /// fades away.
    fn until(self: *Stage, tag: []const u8, there: bool) !void {
        for (0..90) |_| {
            if ((self.editor.physical(tag) != null) == there) return;
            try self.editor.frames(1);
        }
        std.debug.print("\"{s}\" is {s}\n", .{ tag, if (there) "not there" else "still there" });
        return error.ListDidNotFollow;
    }
};

const Click = enum {
    /// What was typed for is itself what a click takes.
    found,
    /// It has a button of its own, with a test where that is drawn.
    elsewhere,
};

/// How one list of the table is opened, and what is typed into it.
const Drive = struct {
    list: []const u8,
    open: *const fn (stage: *Stage) anyerror!void,
    words: []const u8,
    /// What those words leave, and what they do not.
    found: ?Mark = null,
    gone: ?Mark = null,
    /// It has the keyboard as soon as it is open.
    asks: bool = true,
    /// Null for one that had a line of its own before there was one for all.
    nothing: ?[]const u8 = search_field.nothing_tag,
    /// Whether Enter took the entry; what it did is put back. Null where Enter
    /// has nothing to do to one.
    took: ?*const fn (stage: *Stage) anyerror!bool = null,
    click: Click = .found,
    /// What to click for it, where that is not what was found.
    press: ?Mark = null,
    /// Esc closes it once no words are left.
    closes: bool = true,
    /// A menu: no taller than what is left of it.
    menu: bool = false,
};

fn walk(stage: *Stage, drive: *const Drive) !void {
    const editor = stage.editor;
    const field = listNamed(drive.list).answer.field.tag;
    errdefer {
        std.debug.print("in \"{s}\":\n", .{drive.list});
        stage.tell(field);
    }
    try reach(stage, drive, field);
    if (drive.gone) |mark| try expect(try stage.find(mark, field) != null);
    const full = try stage.tall(field);

    // Words nothing has: one line says so, and Esc brings everything back.
    try typeWords(stage, "zebra quartz");
    if (drive.found) |mark| try expect(try stage.find(mark, field) == null);
    if (drive.gone) |mark| try expect(try stage.find(mark, field) == null);
    if (drive.nothing) |tag| try expect(editor.physical(tag) != null);
    try editor.key(.escape);
    try expect(editor.physical(field) != null);
    if (drive.nothing) |tag| try expect(editor.physical(tag) == null);
    if (drive.gone) |mark| try expect(try stage.find(mark, field) != null);

    // Its words: it is left, in view, and what lacks them is not.
    try typeWords(stage, drive.words);
    try leaves(stage, drive, field);
    if (drive.menu) try expect(try stage.tall(field) < full / 2);
    if (drive.took) |took| {
        // The keys are on it: Enter takes it.
        try editor.key(.enter);
        try editor.frames(4);
        try expect(try took(stage));
        if (drive.click == .found) {
            try reach(stage, drive, field);
            try typeWords(stage, drive.words);
            try leaves(stage, drive, field);
            const target = (try stage.find(drive.press orelse drive.found.?, field)) orelse return error.NothingToClick;
            try editor.clickAt(target.at);
            try editor.frames(4);
            try expect(try took(stage));
        }
        try reach(stage, drive, field);
        try typeWords(stage, drive.words);
    } else {
        try editor.key(.enter);
        try expect(editor.physical(field) != null);
    }

    // Esc twice: the words, then the list.
    try editor.key(.escape);
    try expect(editor.physical(field) != null);
    if (drive.gone) |mark| try expect(try stage.find(mark, field) != null);
    if (!drive.closes) return;
    try editor.key(.escape);
    try stage.until(field, false);
}

fn reach(stage: *Stage, drive: *const Drive, field: []const u8) !void {
    const editor = stage.editor;
    try drive.open(stage);
    // Still, so a click lands on it.
    try editor.frames(20);
    // Down a page of Settings to the list, and a little of the list with it.
    for (0..40) |_| {
        if (editor.physical(field) != null or editor.physical(settings_sheet.sheet_tag) == null) break;
        try editor.wheelOver(settings_sheet.sheet_tag, -60);
        if (editor.physical(field) != null) try editor.wheelOver(settings_sheet.sheet_tag, -120);
    }
    try stage.until(field, true);
    if (!drive.asks) try editor.click(field);
}

fn typeWords(stage: *Stage, words: []const u8) !void {
    try stage.editor.typeText(words);
    try stage.editor.frames(3);
}

fn leaves(stage: *Stage, drive: *const Drive, field: []const u8) !void {
    if (drive.found) |mark| {
        const found = (try stage.find(mark, field)) orelse return error.NotFound;
        try expect(found.seen);
    }
    if (drive.gone) |mark| try expect(try stage.find(mark, field) == null);
}

fn walkAll(stage: *Stage, names: []const []const u8) !void {
    for (names) |name| try walk(stage, driveOf(name));
}

fn driveOf(name: []const u8) *const Drive {
    for (&drives) |*drive| if (std.mem.eql(u8, drive.list, name)) return drive;
    std.debug.panic("nothing opens \"{s}\"", .{name});
}

const drives = [_]Drive{
    .{ .list = "prefabs", .open = sheet(.prefabs), .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" }, .took = did.placed, .press = .{ .tag = "prefabs.place.11" } },
    .{ .list = "scenes", .open = sheet(.scenes), .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" }, .took = did.sceneOpened, .click = .elsewhere },
    .{ .list = "screens", .open = sheet(.screens), .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" }, .took = did.screenOpened },
    .{ .list = "assets", .open = sheet(.assets), .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" }, .nothing = null, .took = did.assets, .click = .elsewhere },
    .{ .list = "input actions", .open = sheet(.input), .words = "jump", .nothing = null },
    .{ .list = "the theme's settings", .open = sheet(.theme), .words = "corner", .found = .{ .tag = "theme.field.radius" }, .gone = .{ .tag = "theme.field.background" }, .took = did.fieldOfTheTheme },
    .{ .list = "sound presets", .open = sheet(.sound), .words = "laser", .found = .{ .tag = "sounds.preset.laser" }, .gone = .{ .tag = "sounds.preset.jump" }, .took = did.preset },
    .{ .list = "what zigame can do", .open = sheet(.features), .words = "trailer", .found = .{ .words = "A video or trailer of your game" }, .gone = .{ .words = "Make a game from your idea" }, .nothing = null },
    .{ .list = "keyboard and mouse", .open = sheet(.shortcuts), .words = "undo", .found = .{ .words = "Undo the last checkpoint" }, .gone = .{ .words = "Select and open the drawer" } },
    .{ .list = "snapshots", .open = sheet(.snapshots), .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" }, .took = did.snapshot },
    .{ .list = "debug layers", .open = opens.debugMenu, .words = "contacts", .found = .{ .tag = "debug-draw-contacts" }, .gone = .{ .tag = "debug-draw-colliders" }, .took = did.contacts, .menu = true },
    .{ .list = "the bar's more-menu", .open = opens.moreMenu, .words = "debug", .found = .{ .words = "debug" }, .gone = .{ .tag = preview_pane.overflow_step_tag }, .took = did.debugMenu, .menu = true },

    .{ .list = "the scene's tree", .open = opens.tree, .words = "Platform 2", .found = .{ .words = "Platform 2" }, .gone = .{ .words = "Ground" }, .asks = false, .nothing = null, .closes = false },
    .{ .list = "the add palette", .open = opens.palette, .words = "cube", .found = .{ .tag = "palette.cube" }, .gone = .{ .tag = "palette.empty" }, .took = did.spawned },

    .{ .list = "the copy Play plays", .open = opens.copies, .words = "copy-12", .found = .{ .tag = lane_views.pick_tags[12] }, .gone = .{ .tag = lane_views.pick_tags[1] }, .took = did.copy, .menu = true },
    .{ .list = "a copy's changes", .open = opens.changes, .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" }, .took = did.change },
    .{ .list = "a merge's conflicts", .open = opens.conflicts, .words = "lantern", .found = .{ .words = "lantern" }, .gone = .{ .words = "anvil" } },

    .{ .list = "checkpoints", .open = opens.checkpoints, .words = "crate", .found = .{ .words = "add a crate" }, .gone = .{ .words = "hang a bell" }, .took = did.asked, .click = .elsewhere },
    .{ .list = "versions", .open = opens.versions, .words = "lantern", .found = .{ .words = "lantern" }, .gone = .others, .took = did.asked, .click = .elsewhere },
    .{ .list = "forks", .open = opens.forks, .words = "lantern", .found = .{ .words = "lantern" }, .gone = .others, .took = did.asked, .click = .elsewhere },

    // The arrow keys go through the pages: these wait for a click.
    .{ .list = "settings", .open = sheet(.settings), .words = "crash report", .found = .{ .tag = "settings.result.0" }, .asks = false, .nothing = null, .took = did.setting },
    .{ .list = "remembered permissions", .open = opens.permissions, .words = "lantern", .found = .{ .words = "lantern" }, .gone = .others, .asks = false },
    .{ .list = "trusted projects", .open = opens.privacy, .words = "lantern", .found = .{ .words = "lantern" }, .gone = .others, .asks = false },
    .{ .list = "physics layers", .open = opens.layers, .words = "lantern", .found = .{ .tag = "physics.layer.12" }, .gone = .{ .tag = "physics.layer.1" }, .asks = false },
};

fn sheet(comptime which: preview_sheets.Sheet) *const fn (stage: *Stage) anyerror!void {
    return &struct {
        fn run(stage: *Stage) anyerror!void {
            stage.preview().openSheet(which);
        }
    }.run;
}

const opens = struct {
    fn debugMenu(stage: *Stage) anyerror!void {
        const pane = stage.preview();
        pane.debug_search.reset();
        pane.show_debug_menu = true;
    }

    fn moreMenu(stage: *Stage) anyerror!void {
        try stage.editor.click(preview_pane.Tool.overflow.tagName().?);
    }

    fn tree(stage: *Stage) anyerror!void {
        stage.preview().drawer.state.open = true;
        stage.preview().drawer.reveal = 1;
    }

    fn palette(stage: *Stage) anyerror!void {
        try tree(stage);
        stage.entities = stage.editor.session.world.entityCount();
        stage.preview().drawer.openPalette();
    }

    fn copies(stage: *Stage) anyerror!void {
        try stage.editor.click(lane_views.play_pick_tag);
    }

    fn changes(stage: *Stage) anyerror!void {
        const merge = &stage.preview().merge_sheet;
        if (merge.page != .closed) return;
        stage.preview().openMergeSheet("copy-02");
        for (0..60) |_| {
            if (merge.page == .parts) break;
            try stage.editor.frames(1);
        } else return error.NoPlan;
        for (things, 0..) |name, index| {
            try merge.rows.append(merge.allocator.?, .{ .path = merge.rows.items[0].path, .entity = @intCast(100 + index), .name = name, .change = "changed" });
        }
        // As it opens with that many in the plan: a list that grows past ten while
        // it is up takes the keyboard from nobody.
        merge.search.reset();
    }

    fn conflicts(stage: *Stage) anyerror!void {
        const merge = &stage.preview().merge_sheet;
        stage.demo.?.merge_conflicts = 2;
        try changes(stage);
        const answer = &merge.answer.?;
        const arena = answer.arena.allocator();
        const found = answer.conflicts;
        const all = try arena.alloc(@TypeOf(found[0]), things.len + found.len);
        for (things, all[0..things.len], 0..) |name, *conflict, index| {
            conflict.* = .{ .item = try std.fmt.allocPrint(arena, "{s}#{d}", .{ found[0].path, 100 + index }), .path = found[0].path, .entity = @intCast(100 + index), .name = name, .what = "changed in both" };
        }
        @memcpy(all[things.len..], found);
        answer.conflicts = all;
        try merge.choices.appendNTimes(merge.allocator.?, null, things.len);
        merge.page = .conflicts;
        merge.search.reset();
    }

    fn checkpoints(stage: *Stage) anyerror!void {
        stage.editor.scene.chat.sheet = .{ .tab = .checkpoints };
    }

    fn versions(stage: *Stage) anyerror!void {
        stage.editor.scene.chat.sheet = .{ .tab = .versions };
    }

    fn forks(stage: *Stage) anyerror!void {
        stage.editor.scene.chat.sheet = .{ .tab = .forks };
    }

    fn permissions(stage: *Stage) anyerror!void {
        stage.preview().openSettingsAt(.permissions);
    }

    fn privacy(stage: *Stage) anyerror!void {
        stage.preview().openSettingsAt(.privacy);
    }

    fn layers(stage: *Stage) anyerror!void {
        stage.preview().openSettingsAt(.physics);
        stage.preview().settings_sheet.physics_page.collision_open = true;
    }
};

const did = struct {
    fn placed(stage: *Stage) anyerror!bool {
        const session = stage.editor.session;
        const entity = session.findEntityByName("lantern") orelse return false;
        try session.ops().destroy(entity);
        return true;
    }

    /// Whether the scene of the file `path` is up; the game's own is again.
    fn isUp(stage: *Stage, path: []const u8) !bool {
        const session = stage.editor.session;
        if (!std.mem.eql(u8, session.scene_path orelse "", path)) return false;
        try session.ops().loadScene(session.project.defaultScenePath());
        return true;
    }

    fn sceneOpened(stage: *Stage) anyerror!bool {
        return isUp(stage, "scenes/lantern.json");
    }

    fn screenOpened(stage: *Stage) anyerror!bool {
        return isUp(stage, "ui/lantern.json");
    }

    /// Enter goes to what uses the asset, and closes the sheet.
    fn assets(stage: *Stage) anyerror!bool {
        return !stage.preview().assets.open;
    }

    /// Its page is up, and the words are gone.
    fn setting(stage: *Stage) anyerror!bool {
        const settings = &stage.preview().settings_sheet;
        defer settings.page = .appearance;
        return settings.page == .privacy and settings.nav.text().len == 0;
    }

    /// The field found has the keyboard: what is typed next lands in it.
    fn fieldOfTheTheme(stage: *Stage) anyerror!bool {
        const theme = &stage.preview().theme_sheet;
        try stage.editor.typeText("7");
        const index = for (&theme_sheet.fields, 0..) |*field, index| {
            if (std.mem.eql(u8, field.name, "radius")) break index;
        } else unreachable;
        const typed = !std.mem.eql(u8, &theme.values[index], &theme.baseline[index]);
        theme.values = theme.baseline;
        return typed;
    }

    fn preset(stage: *Stage) anyerror!bool {
        const sounds = &stage.preview().sound_sheet;
        defer sounds.preset = .jump;
        return sounds.preset == .laser;
    }

    fn snapshot(stage: *Stage) anyerror!bool {
        const pane = stage.preview();
        const loaded = !pane.show_snapshots and std.mem.indexOf(u8, pane.notice[0..pane.notice_len], "snapshots/lantern.json") != null;
        pane.notice_len = 0;
        pane.scene.stop();
        return loaded;
    }

    fn contacts(stage: *Stage) anyerror!bool {
        const session = stage.editor.session;
        defer session.debug_draw = .{};
        return session.debug_draw.contacts;
    }

    /// The menu is gone, and its row did what it says.
    fn debugMenu(stage: *Stage) anyerror!bool {
        const pane = stage.preview();
        defer pane.show_debug_menu = false;
        return pane.show_debug_menu and !pane.show_overflow;
    }

    fn spawned(stage: *Stage) anyerror!bool {
        const drawer = &stage.preview().drawer;
        return !drawer.palette_open and stage.editor.session.world.entityCount() == stage.entities + 1;
    }

    fn copy(stage: *Stage) anyerror!bool {
        const views = stage.preview().lane_views.?;
        defer views.play_pick = 0;
        return !views.play_menu_open and views.play_pick == 12;
    }

    /// Unticked, in the sheet that stays up.
    fn change(stage: *Stage) anyerror!bool {
        const row = &stage.preview().merge_sheet.rows.items;
        const lantern = &row.*[row.len - 1];
        defer lantern.take = true;
        defer stage.preview().merge_sheet.search.reset();
        return !lantern.take;
    }

    /// The card with what would change is in the chat, and waits.
    fn asked(stage: *Stage) anyerror!bool {
        const convo = &stage.editor.scene.chat.convo;
        const entry = &convo.entries.items[convo.count() - 1];
        switch (entry.*) {
            .history_confirm => |*card| {
                defer card.answered = true;
                return !card.answered;
            },
            else => return false,
        }
    }
};

test "searchable lists: prefabs, scenes and screens" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const session = editor.session;
    const scene = try session.project.readFile(allocator, session.project.defaultScenePath(), 1 << 20);
    defer allocator.free(scene);
    const screen = try session.project.readFile(allocator, "ui/hud.json", 1 << 20);
    defer allocator.free(screen);
    for (things) |name| {
        try stage.writePrefab(name);
        try stage.write("scenes/{s}.json", name, scene);
        try stage.write("ui/{s}.json", name, screen);
    }
    var iterator = session.world.entityIterator();
    const shown = while (iterator.next()) |entity| {
        if (session.world.getComponentMut(entity, screens_mod.Screens)) |found| break found;
    } else return error.NoScreens;
    shown.screen_count = things.len;
    for (things, shown.screens[0..things.len]) |name, *row| {
        row.* = .{};
        row.setName(name);
    }
    try editor.frames(4);
    try walkAll(&stage, &.{ "prefabs", "screens", "scenes" });
}

test "searchable lists: assets, input, the theme, sounds, what zigame can do and the keys" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const sound = try editor.session.project.readFile(allocator, "assets/coin.wav", 4 << 20);
    defer allocator.free(sound);
    for (things) |name| try stage.write("assets/{s}.wav", name, sound);
    try editor.frames(4);
    try walkAll(&stage, &.{ "assets", "input actions", "the theme's settings", "sound presets", "what zigame can do", "keyboard and mouse" });
}

test "searchable lists: snapshots, the debug layers and the bar's more-menu" {
    {
        const editor = try Editor.create("platformer", 1280, 800, 1);
        defer editor.destroy();
        editor.endTurn();
        var stage: Stage = .{ .editor = editor };
        stage.preview().scene.play();
        try editor.frames(2);
        for (things) |name| try editor.session.ops().snapshot(.{ .name = name });
        stage.preview().scene.stop();
        try editor.frames(2);
        try walkAll(&stage, &.{ "snapshots", "debug layers" });
    }
    // The bar with no room for its chips, while the game plays.
    const editor = try Editor.create("platformer", 642, 360, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    stage.preview().scene.play();
    try editor.frames(4);
    try walkAll(&stage, &.{"the bar's more-menu"});
}

test "searchable lists: the tree and the add palette" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    try walkAll(&stage, &.{ "the scene's tree", "the add palette" });
}

test "searchable lists: the copies, a copy's changes and a merge's conflicts" {
    try withCopies(1400, 860, 1, struct {
        fn check(stage: *Stage) anyerror!void {
            try walkAll(stage, &.{ "the copy Play plays", "a copy's changes", "a merge's conflicts" });
        }
    }.check);
}

test "searchable lists: in the smallest window a merge keeps its buttons, whatever is found" {
    try withCopies(Shell.min_window_width, Shell.min_window_height, 1, struct {
        fn check(stage: *Stage) anyerror!void {
            const editor = stage.editor;
            for ([_][]const u8{ "a copy's changes", "a merge's conflicts" }) |name| {
                const field = listNamed(name).answer.field.tag;
                errdefer {
                    std.debug.print("in \"{s}\":\n", .{name});
                    stage.tell(field);
                }
                try reach(stage, driveOf(name), field);
                try keepsButtons(editor);
                try typeWords(stage, "zebra quartz");
                try keepsButtons(editor);
                try expect(try stage.isWhole(search_field.nothing_tag));
                try editor.key(.escape);
                try typeWords(stage, "lantern");
                try keepsButtons(editor);
                for (0..2) |_| try editor.key(.escape);
                try stage.until(field, false);
            }
        }

        /// Merge is as tall as a control, and in the sheet.
        fn keepsButtons(editor: *Editor) !void {
            const panel = editor.physical(merge_sheet.sheet_tag) orelse return error.NoSheet;
            const button = editor.physical(merge_sheet.go_tag) orelse return error.NoButton;
            if (button.h + 1 >= layout.control_height and button.y + button.h <= panel.y + panel.h) return;
            std.debug.print("Merge is at {d:.0}..{d:.0}, the sheet ends at {d:.0}\n", .{ button.y, button.y + button.h, panel.y + panel.h });
            return error.ButtonPushedOut;
        }
    }.check);
}

test "searchable lists: a merge says whole how many conflicts are settled, in every window" {
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        try withCopies(window.width, window.height, window.scale, struct {
            fn check(stage: *Stage) anyerror!void {
                const editor = stage.editor;
                const merge = &stage.preview().merge_sheet;
                try reach(stage, driveOf("a merge's conflicts"), merge_sheet.search_tag);
                const total = merge.openConflicts();
                try expect(total > 10);
                try saysChosen(stage, 0, total);
                try expect(try asksWhich(stage));
                try editor.picture("merge-count");
                // The one that is found is settled. The others wait, out of sight.
                try typeWords(stage, fourth);
                try editor.click(merge_sheet.all_main_tag);
                try editor.frames(4);
                try saysChosen(stage, 1, total);
                // On a narrow sheet the sentence leaves its lines to what is found.
                const sheet_at = editor.physical(merge_sheet.sheet_tag) orelse return error.NoSheet;
                try expectEqual(sheet_at.w / editor.harness.scale >= 400, try asksWhich(stage));
                try editor.picture("merge-count-found");
                // The button has the keyboard now.
                try editor.click(merge_sheet.search_tag);
                try typeWords(stage, " zebra");
                try saysChosen(stage, 1, total);
                try expect(try stage.isWhole(search_field.nothing_tag));
                try editor.picture("merge-count-nothing");
            }

            /// "Keep copy-02's value or main's, for each:" is there.
            fn asksWhich(stage: *Stage) !bool {
                var dump = try stage.editor.measured(.shell);
                defer dump.deinit();
                for (dump.frame.widgets) |*widget| {
                    if (widget.visible and std.mem.indexOf(u8, widget.text, "value or main's") != null) return true;
                }
                return false;
            }

            /// The count is there, as wide as its words, over the sheet's end.
            fn saysChosen(stage: *Stage, chosen: usize, total: usize) !void {
                var buffer: [64]u8 = undefined;
                const words = try std.fmt.bufPrint(&buffer, "{d} of {d} chosen", .{ chosen, total });
                const sheet_at = stage.editor.physical(merge_sheet.sheet_tag) orelse return error.NoSheet;
                var dump = try stage.editor.measured(.shell);
                defer dump.deinit();
                for (dump.frame.widgets) |*widget| {
                    if (!std.mem.eql(u8, widget.text, words)) continue;
                    const cut = ui_lint.wordsCut(dump.frame.widgets, widget);
                    if (cut > 0) std.debug.print("\"{s}\" is cut by {d:.0} px of {d:.0}\n", .{ words, cut, widget.min_size.?.w });
                    try expectEqual(@as(f32, 0), cut);
                    try expect(widget.visible and widget.physical.y + widget.physical.h <= sheet_at.y + sheet_at.h);
                    return;
                }
                std.debug.print("no \"{s}\"\n", .{words});
                return error.NotSaid;
            }
        }.check);
    }
}

/// `check` in a window of that size, on a project with a copy for each of `things`.
fn withCopies(width: f32, height: f32, scale: f32, comptime check: fn (stage: *Stage) anyerror!void) !void {
    const editor = try Editor.create("platformer", width, height, scale);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const parent = std.fs.path.dirname(editor.root).?;
    const rings = try std.fs.path.join(allocator, &.{ parent, "rings" });
    defer allocator.free(rings);
    var copies: [things.len]demo_mod.Lane = undefined;
    var names: [things.len][8]u8 = undefined;
    for (&copies, &names, 1..) |*lane, *name, number| {
        lane.* = .{ .name = try std.fmt.bufPrint(name, "copy-{d:0>2}", .{number}), .last_tool = "run_tests", .last_call_age = 40, .changed = 4 };
    }
    var recorder: lane_views.play.Recorder = .{};
    const demo = try demo_mod.Demo.create(allocator, io, parent, &copies);
    {
        errdefer demo.source().destroy();
        stage.preview().lane_views = try lane_views.LaneViews.create(allocator, io, demo.source(), .{
            .ring_dir = rings,
            .rings_here = true,
            .pid = 7,
            .launcher = recorder.launcher(),
        });
    }
    stage.demo = demo;
    try editor.frames(8);
    try check(&stage);
}

test "searchable lists: checkpoints, versions and forks" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const ops = editor.session.ops();
    for ([_][]const u8{ "add a crate", "hang a bell", "nudge the lamp" }) |summary| {
        _ = try ops.spawn(.{ .name = summary, .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
        const made = try ops.checkpoint(allocator, .{ .summary = summary, .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, made);
    }
    for (things) |name| {
        allocator.free(try ops.saveVersion(allocator, .{ .name = name }));
        allocator.free(try ops.fork(allocator, .{ .name = name }));
    }
    try editor.frames(8);
    try walkAll(&stage, &.{ "checkpoints", "versions", "forks" });
}

test "searchable lists: in the smallest window a row that was found is seen whole" {
    const editor = try Editor.create("platformer", Shell.min_window_width, Shell.min_window_height, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const session = editor.session;
    const scene = try session.project.readFile(allocator, session.project.defaultScenePath(), 1 << 20);
    defer allocator.free(scene);
    for (things) |name| {
        try stage.writePrefab(name);
        try stage.write("scenes/{s}.json", name, scene);
    }
    try stage.makeLayers();
    for ([_]struct { list: []const u8, row: []const u8 }{
        .{ .list = "prefabs", .row = "prefabs.row.11" },
        .{ .list = "scenes", .row = "scenes.open.11" },
        .{ .list = "physics layers", .row = "physics.layer.12" },
        .{ .list = "the add palette", .row = "palette.cube" },
    }) |small| {
        const field = listNamed(small.list).answer.field.tag;
        errdefer std.debug.print("in \"{s}\"\n", .{small.list});
        try reach(&stage, driveOf(small.list), field);
        try typeWords(&stage, driveOf(small.list).words);
        try expect(try stage.isWhole(small.row));
        // The words, and then the list.
        for (0..2) |_| try editor.key(.escape);
        try stage.until(field, false);
    }
}

test "searchable lists: Settings and its pages" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const session = editor.session;
    const folder = std.fs.path.dirname(editor.root).?;

    const Allowed = struct { tool: []const u8, allowed_at: i64 };
    var allowed: [things.len]Allowed = undefined;
    for (things, &allowed, 0..) |name, *entry, index| entry.* = .{ .tool = name, .allowed_at = 1784390400 - @as(i64, @intCast(index)) * 3600 };
    const remembered = try std.json.Stringify.valueAlloc(allocator, .{ .projects = .{.{ .path = session.project.root, .tools = allowed }} }, .{});
    defer allocator.free(remembered);
    try editor.tmp.dir.writeFile(io, .{ .sub_path = "permissions.json", .data = remembered });

    const trusted = try std.fs.path.join(allocator, &.{ folder, "trusted.json" });
    defer allocator.free(trusted);
    const digest: [64]u8 = @splat('d');
    for (things) |name| {
        const path = try std.fs.path.join(allocator, &.{ folder, name });
        defer allocator.free(path);
        try expect(trusted_projects.remember(allocator, io, trusted, path, &digest));
    }
    const settings = &stage.preview().settings_sheet;
    settings.privacy_page.file_override = trusted;

    try stage.makeLayers();
    try walkAll(&stage, &.{ "settings", "remembered permissions", "trusted projects", "physics layers" });
}

/// `drum` is the fourth of `things`: first of no list, whatever its order.
const fourth = "drum";

test "list picks: the checkpoint, the version and the fork that are shown are the ones the card asks about" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    const ops = editor.session.ops();
    // Each at a checkpoint of its own.
    for (things) |name| {
        _ = try ops.spawn(.{ .name = name, .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
        const made = try ops.checkpoint(allocator, .{ .summary = name, .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, made);
        allocator.free(try ops.saveVersion(allocator, .{ .name = name }));
        allocator.free(try ops.fork(allocator, .{ .name = name }));
    }
    try editor.frames(8);
    var stage: Stage = .{ .editor = editor };
    const chat = &editor.scene.chat;
    const convo = &chat.convo;
    var wrong: usize = 0;
    for ([_][]const u8{ "checkpoints", "versions", "forks" }) |name| {
        errdefer std.debug.print("in \"{s}\"\n", .{name});
        try reach(&stage, driveOf(name), "history-filter");
        // One from the middle of the list as it is: their order goes by the second they were made in.
        const listed = if (name[0] == 'c') chat.history.rows[chat.history.rows.len / 2].caption else if (name[0] == 'v') chat.versions[chat.versions.len / 2].name else chat.forks[chat.forks.len / 2].name;
        const wanted = for (things) |thing| {
            if (std.mem.indexOf(u8, listed, thing) != null) break thing;
        } else return error.NotOneOfThem;
        try typeWords(&stage, wanted);
        try editor.key(.enter);
        try editor.frames(4);
        const card = convo.historyConfirmAt(convo.count() - 1) orelse return error.NoCard;
        try expect(!card.answered);
        card.answered = true;
        if (std.mem.indexOf(u8, card.target_caption, wanted) != null) continue;
        std.debug.print("\"{s}\": \"{s}\" is shown, and the card asks about \"{s}\"\n", .{ name, wanted, card.target_caption });
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "list picks: Remove takes the tool and the project that are shown" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const session = editor.session;
    const folder = std.fs.path.dirname(editor.root).?;

    const Allowed = struct { tool: []const u8, allowed_at: i64 };
    var allowed: [things.len]Allowed = undefined;
    for (things, &allowed, 0..) |name, *entry, index| entry.* = .{ .tool = name, .allowed_at = 1784390400 - @as(i64, @intCast(index)) * 3600 };
    const remembered = try std.json.Stringify.valueAlloc(allocator, .{ .projects = .{.{ .path = session.project.root, .tools = allowed }} }, .{});
    defer allocator.free(remembered);
    try editor.tmp.dir.writeFile(io, .{ .sub_path = "permissions.json", .data = remembered });
    const trusted = try std.fs.path.join(allocator, &.{ folder, "trusted.json" });
    defer allocator.free(trusted);
    const digest: [64]u8 = @splat('d');
    for (things) |name| {
        const path = try std.fs.path.join(allocator, &.{ folder, name });
        defer allocator.free(path);
        try expect(trusted_projects.remember(allocator, io, trusted, path, &digest));
    }
    const settings = &stage.preview().settings_sheet;
    settings.privacy_page.file_override = trusted;

    var wrong: usize = 0;
    try reach(&stage, driveOf("remembered permissions"), "permissions.search");
    try typeWords(&stage, fourth);
    try editor.click(@import("permissions_settings_page.zig").remove_tags[0]);
    try editor.frames(4);
    try expectEqual(things.len - 1, settings.permissions_page.slice().len);
    for (settings.permissions_page.slice()) |*row| {
        if (!std.mem.eql(u8, row.name(), fourth)) continue;
        std.debug.print("another tool than \"{s}\" was removed\n", .{fourth});
        wrong += 1;
    }
    settings.open = false;
    try editor.frames(30);

    try reach(&stage, driveOf("trusted projects"), "settings-trusted-search");
    try typeWords(&stage, fourth);
    try editor.click(@import("privacy_settings_page.zig").trusted_remove_tags[0]);
    try editor.frames(4);
    var kept = trusted_projects.loadFile(allocator, io, trusted);
    defer kept.deinit();
    try expectEqual(things.len - 1, kept.items().len);
    for (kept.items()) |*entry| {
        if (!std.mem.eql(u8, std.fs.path.basename(entry.path), fourth)) continue;
        std.debug.print("another project than \"{s}\" was removed\n", .{fourth});
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "list picks: one side for what is shown leaves every other conflict unanswered" {
    try withCopies(1400, 860, 1, struct {
        fn check(stage: *Stage) anyerror!void {
            try reach(stage, driveOf("a merge's conflicts"), merge_sheet.search_tag);
            try typeWords(stage, fourth);
            try stage.editor.click(merge_sheet.all_main_tag);
            const merge = &stage.preview().merge_sheet;
            for (merge.answer.?.conflicts, merge.choices.items) |*conflict, choice| {
                errdefer std.debug.print("\"{s}\"\n", .{conflict.name});
                try expectEqual(std.mem.eql(u8, conflict.name, fourth), choice != null);
            }
        }
    }.check);
}

test "list picks: Open opens the scene that is shown, Enter goes to the asset, and with nothing found it takes nothing" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const session = editor.session;
    const pane = stage.preview();
    const scene = try session.project.readFile(allocator, session.project.defaultScenePath(), 1 << 20);
    defer allocator.free(scene);
    const sound = try session.project.readFile(allocator, "assets/coin.wav", 4 << 20);
    defer allocator.free(sound);
    for (things) |name| {
        try stage.writePrefab(name);
        try stage.write("scenes/{s}.json", name, scene);
        try stage.write("assets/{s}.wav", name, sound);
    }
    try editor.frames(4);

    var wrong: usize = 0;
    const scenes_sheet = @import("scenes_sheet.zig");
    try reach(&stage, driveOf("scenes"), "scenes.search");
    try typeWords(&stage, fourth);
    const at = pane.scenes_sheet.indexOf("scenes/" ++ fourth ++ ".json") orelse return error.NoScene;
    try editor.click(scenes_sheet.rowTag("scenes.open.", at));
    try editor.frames(4);
    if (!std.mem.eql(u8, session.scene_path orelse "", "scenes/" ++ fourth ++ ".json")) {
        std.debug.print("Open opened {s}\n", .{session.scene_path orelse "nothing"});
        wrong += 1;
    }

    pane.notice_len = 0;
    try reach(&stage, driveOf("assets"), "assets-filter");
    try typeWords(&stage, fourth);
    try editor.key(.enter);
    try editor.frames(2);
    if (std.mem.indexOf(u8, pane.notice[0..pane.notice_len], fourth ++ ".wav") == null) {
        std.debug.print("Enter in the assets: {s}\n", .{pane.notice[0..pane.notice_len]});
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);

    // Enter on nothing.
    const before = session.world.entityCount();
    for ([_][]const u8{ "prefabs", "scenes", "sound presets", "the add palette" }) |name| {
        errdefer std.debug.print("in \"{s}\"\n", .{name});
        const field = listNamed(name).answer.field.tag;
        try reach(&stage, driveOf(name), field);
        try typeWords(&stage, "zebra quartz");
        try editor.key(.enter);
        try expect(editor.physical(field) != null);
        try expect(editor.physical(search_field.nothing_tag) != null);
        try expectEqual(before, session.world.entityCount());
        for (0..2) |_| try editor.key(.escape);
        try stage.until(field, false);
    }
}

test "list picks: long accented words stay whole letters, and the keyboard goes back to the chat box" {
    const editor = try Editor.create("platformer", 1280, 800, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    for (things) |name| try stage.writePrefab(name);
    try editor.frames(4);
    try editor.click(@import("chat_pane.zig").composer_tag);
    try reach(&stage, driveOf("prefabs"), "prefabs.search");
    // Ninety bytes, into a field that holds sixty-three.
    for (0..3) |_| try typeWords(&stage, "\u{e9}\u{4e2d}\u{e8}\u{f6}\u{df}\u{430}\u{1f600}\u{e9}\u{4e2d}\u{e8}\u{f6}\u{df}");
    const typed = stage.preview().prefabs_sheet.search.text();
    try expect(typed.len > 40);
    try expect(std.unicode.utf8ValidateSlice(typed));
    try expect(editor.physical(search_field.nothing_tag) != null);
    for (0..2) |_| try editor.key(.escape);
    try stage.until("prefabs.search", false);
    try editor.typeText("hello");
    try std.testing.expectEqualStrings("hello", editor.typedIn());
}

/// The open editor in a window of that size.
fn resize(editor: *Editor, window: tour_pane_tests.Window) !void {
    const width: u32 = @intFromFloat(@round(window.width * window.scale));
    const height: u32 = @intFromFloat(@round(window.height * window.scale));
    try editor.harness.resize(width, height, window.scale);
    try editor.frames(20);
}

/// A checkpoint of that name, with something in it.
fn makeCheckpoint(editor: *Editor, summary: []const u8) !void {
    const ops = editor.session.ops();
    _ = try ops.spawn(.{ .name = summary, .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    const made = try ops.checkpoint(allocator, .{ .summary = summary, .kind = .agent_turn });
    Session.freeCheckpointResult(allocator, made);
}

test "list picks: the sheet says when older checkpoints are not in its search, and finds a kept-aside set by any of its files" {
    const editor = try Editor.create("platformer", 1280, 720, 1);
    defer editor.destroy();
    editor.endTurn();
    var stage: Stage = .{ .editor = editor };
    const history = &editor.scene.chat.history;
    const history_sheet = @import("chat_history_sheet.zig");
    const list_limit = @import("history_cards.zig").list_limit;
    const checkpoints = driveOf("checkpoints");
    const field = "history-filter";
    try editor.frames(8);

    // As many as the sheet reads, and none before them.
    try makeCheckpoint(editor, "paint the old door");
    for (history.rows.len + 1..list_limit) |index| {
        var buffer: [48]u8 = undefined;
        try makeCheckpoint(editor, try std.fmt.bufPrint(&buffer, "step {d}", .{index}));
    }
    try editor.frames(8);
    try expectEqual(list_limit, history.rows.len);
    try reach(&stage, checkpoints, field);
    try expect(editor.physical(history_sheet.older_tag) == null);
    try typeWords(&stage, "old door");
    try expect(editor.physical(search_field.nothing_tag) == null);
    try typeWords(&stage, " zebra");
    // The whole history is read: no such checkpoint exists.
    try expect(editor.physical(search_field.nothing_tag) != null);
    try expect(editor.physical(history_sheet.older_tag) == null);
    for (0..2) |_| try editor.key(.escape);
    try stage.until(field, false);

    // Enough after it that it is no longer read.
    for (0..6) |index| {
        var buffer: [48]u8 = undefined;
        try makeCheckpoint(editor, try std.fmt.bufPrint(&buffer, "later {d}", .{index}));
    }
    for (things, 0..) |name, index| {
        var path: [160]u8 = undefined;
        const folder = try std.fmt.bufPrint(&path, "{s}/.zigame/aside/kept-{d:0>2}", .{ std.fs.path.basename(editor.root), index });
        try editor.tmp.dir.createDirPath(io, folder);
        var file: [200]u8 = undefined;
        var manifest: [600]u8 = undefined;
        try editor.tmp.dir.writeFile(io, .{
            .sub_path = try std.fmt.bufPrint(&file, "{s}/manifest.json", .{folder}),
            // The row names three files, and this one is the fourth.
            .data = try std.fmt.bufPrint(&manifest, "{{\"zigame_aside\":1,\"id\":\"x\",\"reason\":\"rollback\",\"target\":\"a\",\"from\":\"b\",\"created\":1784390400,\"files\":[" ++
                "{{\"path\":\"levels/one.json\",\"size\":10}},{{\"path\":\"levels/two.json\",\"size\":10}},{{\"path\":\"levels/three.json\",\"size\":10}}," ++
                "{{\"path\":\"scripts/{s}.lua\",\"size\":10}}]}}", .{name}),
        });
    }
    try makeCheckpoint(editor, "step last");
    try editor.frames(8);

    try reach(&stage, checkpoints, field);
    try expectEqual(things.len, editor.scene.chat.aside.len);
    try typeWords(&stage, "old door");
    try expect(editor.physical(history_sheet.aside_tags[0]) == null);
    // Neither a checkpoint nor a kept file: the line says both, and both lines are
    // read without scrolling.
    try expect((try stage.find(.{ .words = "No checkpoint or kept file matches" }, field)) != null);
    for (tour_pane_tests.windows) |window| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        try resize(editor, window);
        try expect(try stage.isWhole(search_field.nothing_tag));
        try expect(try stage.isWhole(history_sheet.older_tag));
        try editor.picture("history-older");
    }
    try resize(editor, tour_pane_tests.windows[0]);
    try editor.click(field);
    try editor.key(.escape);

    try typeWords(&stage, fourth);
    try expect(editor.physical(history_sheet.aside_tags[0]) != null);
    try expect(editor.physical(history_sheet.aside_tags[1]) == null);
    try expect((try stage.find(.{ .words = "No checkpoint matches" }, field)) != null);
    for (tour_pane_tests.windows) |window| {
        try resize(editor, window);
        try editor.picture("history-aside");
    }
}

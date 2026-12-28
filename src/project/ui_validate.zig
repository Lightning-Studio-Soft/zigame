//! **`zigame check` over the screens** (docs/UI.md, docs/PROJECT_FORMAT.md →
//! "Validation").
//!
//! The generic validator (`validate.zig`) walks `scenes/` and judges every
//! component against its descriptors. Screens need three things it cannot know
//! about, and each of them is a bug that shows as *nothing on screen* rather
//! than as an error:
//!
//!  - a `Screens` row naming a file that is not there — the menu never opens;
//!  - a `@key` no `strings.json` answers — the button is labelled `@play`, and what a
//!    translation of it leaves out (`ui_validate_languages.zig`);
//!  - a `Bar.source` naming a component, field or variable that does not
//!    exist — the bar reads empty for ever.
//!
//! It is a separate file, and it is called from the `check` **op** rather than
//! from `validateProject`, because it needs the live world (the scene the
//! person has open) and the project's strings table, and neither is part of the
//! generic validator's inputs.
const std = @import("std");
const api = @import("../ops/api.zig");
const project_mod = @import("project.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const manifest_mod = @import("manifest.zig");
const action_map = @import("../runtime/action_map.zig");
const button_prompt = @import("../ui/button_prompt.zig");
const newer_file = @import("newer_file.zig");
const strings_mod = @import("../ui/strings.zig");
const behaviour = @import("behaviour.zig");
const theme_mod = @import("../ui/theme.zig");
const field_access = @import("../ecs/field_access.zig");
const prefab = @import("../scene/prefab.zig");
const validate = @import("validate.zig");
const net_check = @import("net_check.zig");
const audio_buses = @import("../audio/buses.zig");
const setting_mod = @import("../components/setting.zig");
const story_check = @import("story_check.zig");
const story_files = @import("story_files.zig");
const credits_assets = @import("../assets/credits.zig");
const bundled_fonts = @import("bundled_fonts.zig");
const screen_files = @import("screen_files.zig");
const ui_rules = @import("ui_validate_rules.zig");
const quest_rules = @import("ui_validate_quests.zig");
const SpokenNames = @import("spoken_names.zig").SpokenNames;
const language_rules = @import("ui_validate_languages.zig");
const Languages = @import("../ui/languages.zig").Languages;
const words = @import("../ui/words.zig");
const shell_word = @import("../util/shell_word.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const Project = project_mod.Project;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const World = world_mod.World;
pub const Diagnostic = api.Diagnostic;

/// Biggest screen file read (a screen is a menu, not a level).
const max_screen_bytes: usize = 1 << 20;

/// Everything wrong with this project's screens, newest allocation owned by
/// the caller (`freeDiagnostics`).
pub fn diagnose(
    allocator: std.mem.Allocator,
    project: *const Project,
    registry: *const ComponentRegistry,
    world: *const World,
    table: *const strings_mod.Table,
) error{OutOfMemory}![]Diagnostic {
    // **No scene open** — the command line's `check`, and `build` and
    // `publish`, which refuse on its errors: the screens are judged against
    // the start scene as it is on disk. Judged against an empty world they
    // were not judged at all, and a screen that no longer loaded passed
    // (run 4 of the dogfood game, docs/GAME_QUALITY.md).
    if (components.screens_mod.find(world) == null) {
        var start = World.init(allocator);
        defer start.deinit();
        if (try readStartScene(allocator, project, registry, &start)) {
            return diagnoseWorld(allocator, project, registry, &start, table);
        }
    }
    return diagnoseWorld(allocator, project, registry, world, table);
}

/// The start scene (`project.json` → `default_scene`) read into `world` with
/// its prefab instances expanded. False when it is not there or does not load
/// — the generic validator reports that file; the screens are then judged
/// against the world the caller has.
fn readStartScene(allocator: std.mem.Allocator, project: *const Project, registry: *const ComponentRegistry, world: *World) error{OutOfMemory}!bool {
    const bytes = project.readFile(allocator, project.manifest().default_scene, serialization.max_scene_bytes) catch return false;
    defer allocator.free(bytes);
    var library = prefab.Library.init(allocator, registry, validate.projectReader(project));
    defer library.deinit();
    var diag = serialization.Diag{};
    prefab.loadText(&library, world, bytes, &diag, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

fn diagnoseWorld(
    allocator: std.mem.Allocator,
    project: *const Project,
    registry: *const ComponentRegistry,
    world: *const World,
    table: *const strings_mod.Table,
) error{OutOfMemory}![]Diagnostic {
    var list: std.ArrayList(Diagnostic) = .empty;
    errdefer freeList(allocator, &list);

    const known = try language_rules.checkFiles(allocator, &list, project, table);
    const theme = try checkTheme(allocator, &list, project);
    var map = try inputMap(allocator, project);
    defer if (map) |*found| found.deinit();
    const lines: Lines = .{ .table = table, .map = if (map) |*found| found else null };
    // The open scene's own text: a `Label` naming a key nothing answers.
    try checkLabels(allocator, &list, world, lines, "the open scene");
    try language_rules.checkLabels(allocator, &list, world, &known);
    for (world.entitiesWith(components.Label)) |entity| {
        const label = world.getComponent(entity, components.Label).?;
        try checkFont(allocator, &list, project, null, world.getName(entity) orelse "a Label", label.getFont());
    }
    // What the time lines, conversations and quests say with a `@key`.
    var stories = story_files.Files.init(allocator, project);
    defer stories.deinit();
    var told: Finds = .{ .allocator = allocator, .list = &list };
    try story_check.checkKeys(&told, &stories, table, &known);

    var spoken = SpokenNames.init(allocator, project);
    defer spoken.deinit();
    var files = try screen_files.list(allocator, project);
    defer files.deinit();
    // What a client of a networked game would see stand still (docs/NETWORKING.md).
    const networked = try net_check.asksScreens(allocator, project, registry, world);
    const listed = components.screens_mod.find(world);
    if (listed) |rows| for (rows.rows()) |*row| {
        var path_buffer: [128]u8 = undefined;
        const path = row.resolvePath(&path_buffer);
        if (row.getName().len == 0) {
            try add(allocator, &list, .err, null, "Screens has a row with no name", .{});
            continue;
        }
        if (!project.exists(path)) {
            try add(allocator, &list, .err, path, "screen \"{s}\" names {s}, which is not there", .{ row.getName(), path });
            continue;
        }
        try checkFile(allocator, &list, registry, world, lines, &known, project, &spoken, &theme, networked, path);
    };

    // **A file no row names is a screen too** (docs/UI.md -> "Screens"): shown
    // by its name, so it is read like the rest. What is wrong in one is a
    // warning: a project keeps a half-made screen, and still builds.
    for (files.names) |name| {
        if (listed) |rows| {
            if (rows.showsFile(name)) continue;
        }
        var path_buffer: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, screen_files.folder ++ "/{s}.json", .{name}) catch continue;
        const before = list.items.len;
        try checkFile(allocator, &list, registry, world, lines, &known, project, &spoken, &theme, networked, path);
        for (list.items[before..]) |*found| found.severity = .warn;
    }
    return list.toOwnedSlice(allocator);
}

/// One screen file: whether it loads, and then what is in it.
fn checkFile(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    registry: *const ComponentRegistry,
    game: *const World,
    lines: Lines,
    known: *const Languages,
    project: *const Project,
    spoken: *SpokenNames,
    theme: *const theme_mod.Theme,
    networked: bool,
    path: []const u8,
) error{OutOfMemory}!void {
    const bytes = project.readFile(allocator, path, max_screen_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return add(allocator, list, .err, path, "this screen could not be read ({s})", .{@errorName(err)});
    };
    defer allocator.free(bytes);
    var screen = World.init(allocator);
    defer screen.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(allocator, &screen, registry, bytes, &diag) catch |err| {
        // `newer_file.checkProject` says it of a newer zigame's, with both numbers.
        var newer: [newer_file.max_words]u8 = undefined;
        if (newer_file.inText(allocator, .scene, bytes, &newer) != null) return;
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        return add(allocator, list, .err, path, "{s}", .{detail});
    };
    try checkScreen(allocator, list, registry, game, &screen, lines, known, project, spoken, theme, path);
    if (networked) try net_check.screen(Finds{ .allocator = allocator, .list = list }, registry, game, &screen, path);
}

fn checkScreen(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    registry: *const ComponentRegistry,
    game: *const World,
    screen: *const World,
    lines: Lines,
    known: *const Languages,
    project: *const Project,
    spoken: *SpokenNames,
    theme: *const theme_mod.Theme,
    path: []const u8,
) error{OutOfMemory}!void {
    var roots: usize = 0;
    for (screen.entitiesWith(components.Screen)) |_| roots += 1;
    if (roots == 0) {
        try add(allocator, list, .err, path, "no entity here carries a Screen, so nothing can show it", .{});
    } else if (roots > 1) {
        try add(allocator, list, .err, path, "{d} entities carry a Screen; a screen file has exactly one root", .{roots});
    }

    for (screen.entitiesWith(components.Text)) |entity| {
        const text = screen.getComponent(entity, components.Text).?;
        try checkLine(allocator, list, lines, path, screen.getName(entity) orelse "Text", text.getTemplate());
        try checkStyle(allocator, list, theme, path, screen.getName(entity) orelse "a Text", text.getStyle());
        try checkFont(allocator, list, project, path, screen.getName(entity) orelse "a Text", text.getFont());
    }
    for (screen.entitiesWith(components.Button)) |entity| {
        const button = screen.getComponent(entity, components.Button).?;
        try checkLine(allocator, list, lines, path, screen.getName(entity) orelse "Button", button.getLabel());
        try checkStyle(allocator, list, theme, path, screen.getName(entity) orelse "a Button", button.getStyle());
        if (button.getLabel().len == 0 and button.icon_len == 0) {
            try add(allocator, list, .warn, path, "{s} has no label, so nothing on it says what it does", .{screen.getName(entity) orelse "a Button"});
        }
    }
    for (screen.entitiesWith(components.TextField)) |entity| {
        const field = screen.getComponent(entity, components.TextField).?;
        const who = screen.getName(entity) orelse "a TextField";
        try checkLine(allocator, list, lines, path, who, field.getPlaceholder());
        try checkLine(allocator, list, lines, path, who, field.getText());
        try checkStyle(allocator, list, theme, path, who, field.getStyle());
    }
    for (screen.entitiesWith(components.Toggle)) |entity| {
        try checkLine(allocator, list, lines, path, screen.getName(entity) orelse "a Toggle", screen.getComponent(entity, components.Toggle).?.getLabel());
    }
    for (screen.entitiesWith(components.Tabs)) |entity| {
        for (screen.getComponent(entity, components.Tabs).?.getTabs()) |*tab| try checkLine(allocator, list, lines, path, screen.getName(entity) orelse "a Tabs", tab.getLabel());
    }
    for (screen.entitiesWith(components.Dropdown)) |entity| {
        const dropdown = screen.getComponent(entity, components.Dropdown).?;
        const who = screen.getName(entity) orelse "a Dropdown";
        for ([_][]const u8{ dropdown.getPlaceholder(), dropdown.getItemLabel() }) |line| try checkLine(allocator, list, lines, path, who, line);
        for (dropdown.getOptions()) |*option| try checkLine(allocator, list, lines, path, who, option.getLabel());
    }
    for (screen.entitiesWith(components.Panel)) |entity| {
        const panel = screen.getComponent(entity, components.Panel).?;
        const who = screen.getName(entity) orelse "a Panel";
        try checkStyle(allocator, list, theme, path, who, panel.getStyle());
        const file = panel.getImage();
        if (file.len != 0 and !words.hasValues(file) and !project.exists(file)) {
            try add(allocator, list, .err, path, "{s} shows \"{s}\", which is not in the project", .{ who, file });
        }
    }
    for (screen.entitiesWith(components.Image)) |entity| {
        const image = screen.getComponent(entity, components.Image).?;
        const file = image.getTexture();
        if (file.len == 0) {
            try add(allocator, list, .warn, path, "{s} has no texture", .{screen.getName(entity) orelse "an Image"});
        } else if (!words.hasValues(file) and !project.exists(file)) {
            try add(allocator, list, .err, path, "{s} shows \"{s}\", which is not in the project", .{ screen.getName(entity) orelse "an Image", file });
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var judge = ui_rules.Judge{
        .allocator = allocator,
        .arena = arena.allocator(),
        .found = list,
        .registry = registry,
        .game = game,
        .screen = screen,
        .project = project,
        .spoken = spoken,
        .theme = theme,
        .path = path,
        .strings = lines.table,
        .languages = known,
    };
    try judge.run();
    for (screen.entitiesWith(components.Bar)) |entity| {
        const bar = screen.getComponent(entity, components.Bar).?;
        const who = screen.getName(entity) orelse "a Bar";
        if (!try quest_rules.checkNumber(&judge, who, bar.getSource()) and !try judge.checkOwnName(who, bar.getSource(), entity)) try checkSource(allocator, list, registry, game, path, who, bar.getSource());
        if (bar.max_source_len != 0) {
            if (!try quest_rules.checkNumber(&judge, who, bar.getMaxSource()) and !try judge.checkOwnName(who, bar.getMaxSource(), entity)) try checkSource(allocator, list, registry, game, path, who, bar.getMaxSource());
        } else if (bar.max == bar.min) {
            try add(allocator, list, .err, path, "{s} has min == max, so it can only ever read empty", .{who});
        }
        if (bar.safe_area) if (screen.getParent(entity)) |around| if (!screen.hasComponent(around, components.Screen) and isPlacedIn(screen, around)) {
            // It begins as a bar on the window's edge, which nothing else on a screen does.
            try add(allocator, list, .warn, path, "{s} is a Bar in {s} and still keeps clear of the window's edge, which puts it beside its place: say \"safe_area\": false, and an \"offset\" (it begins at 24, 24)", .{ who, screen.getName(around) orelse "another widget" });
        };
    }
    for (screen.entitiesWith(components.List)) |entity| {
        const shown = screen.getComponent(entity, components.List).?;
        const who = screen.getName(entity) orelse "a List";
        try checkStyle(allocator, list, theme, path, who, shown.getStyle());
        // The row's own default is a style a theme may well not have.
        if (!std.mem.eql(u8, shown.getRowStyle(), "row")) try checkStyle(allocator, list, theme, path, who, shown.getRowStyle());
        try checkLine(allocator, list, lines, path, who, shown.getEmptyText());
        for (shown.getColumns()) |*column| try checkLine(allocator, list, lines, path, who, column.getTitle());
    }
    try checkGameflow(allocator, list, registry, game, screen, project, path);
}

/// This file's list, as the checks beside it add to one.
const Finds = struct {
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),

    pub fn add(self: Finds, severity: api.Severity, path: ?[]const u8, _: ?u32, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        try @import("ui_validate.zig").add(self.allocator, self.list, severity, path, format, args);
    }
};

/// **The finished-game widgets** (docs/UI.md -> "The level select",
/// "Options", "Credits"): a `Setting` names a setting there is (a bus the
/// project has), a `LevelSelect` has a `Levels` list to show, a `Credits` has
/// a `credits.json` to read, a `SettingsPage` pages there are, and a
/// `start_level` row names a level the game has.
fn checkGameflow(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    registry: *const ComponentRegistry,
    game: *const World,
    screen: *const World,
    project: *const Project,
    path: []const u8,
) error{OutOfMemory}!void {
    const buses = audio_buses.fromSettings(project.manifest().audio orelse .{}) catch audio_buses.Table.init();
    for (screen.entitiesWith(components.Setting)) |entity| {
        const widget = screen.getComponent(entity, components.Setting).?;
        const who = screen.getName(entity) orelse "a Setting";
        const kind = setting_mod.kindOf(widget.getSetting()) orelse {
            try add(allocator, list, .err, path, "{s} changes \"{s}\", which is not volume.<bus>, fullscreen, render_scale or frame_rate", .{ who, widget.getSetting() });
            continue;
        };
        switch (kind) {
            .fullscreen, .render_scale, .frame_rate => {},
            .volume => |bus| if (!buses.knows(bus)) {
                try add(allocator, list, .err, path, "{s} changes the volume of \"{s}\", a bus this project does not have (master, sfx, music, ui, voice, or one in project.json audio.buses)", .{ who, bus });
            },
        }
    }
    const levels = components.levels_mod.find(game);
    if (screen.entitiesWith(components.LevelSelect).len != 0 and levels == null) {
        try add(allocator, list, .warn, path, "a LevelSelect lists the start scene's Levels, and the start scene has none, so it shows nothing", .{});
    }
    if (screen.entitiesWith(components.Credits).len != 0 and !project.exists(credits_assets.file_name)) {
        try add(allocator, list, .warn, path, "a Credits widget lists {s}, and this project has none yet (an import with a licence writes it)", .{credits_assets.file_name});
    }
    for (screen.entitiesWith(components.SettingsPage)) |entity| {
        const unknown = screen.getComponent(entity, components.SettingsPage).?.unknownPage() orelse continue;
        try add(allocator, list, .err, path, "{s} has a page called \"{s}\", which is not keyboard, controller, looking, touch, timing, seeing or hearing", .{ screen.getName(entity) orelse "a SettingsPage", unknown });
    }
    // A row on a button: a level it starts must be one the game's list has (a
    // name, a number from 1, or next/current/empty), and a time line, a
    // conversation or a quest one that is there.
    for (registry.allMetas()) |*meta| {
        const table = meta.rowTable(components.reactions.table_name) orelse continue;
        if (table.stride != @sizeOf(components.Reaction)) continue;
        const store = screen.getStore(meta.type_id) orelse continue;
        for (store.entities()) |entity| {
            const ptr = screen.getComponentByMeta(entity, meta) orelse continue;
            for (0..field_access.rowCount(ptr, table)) |index| {
                var row: components.Reaction = .{};
                @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(components.Reaction)]);
                switch (row.do) {
                    .start_level => {},
                    .play_timeline, .stop_timeline, .skip_timeline, .start_talk, .stop_talk, .start_quest => {
                        var found: [validate.max_row_problems]validate.RowProblem = undefined;
                        const count = validate.diagnoseReactionRow(.{ .project = project, .registry = registry, .world = game }, &row, &found);
                        for (found[0..count]) |problem| {
                            var buffer: [validate.max_problem_bytes]u8 = undefined;
                            var writer: std.Io.Writer = .fixed(&buffer);
                            problem.write(&writer) catch {};
                            try add(allocator, list, problem.severity, path, "{s}: {s} reaction {d} {s}", .{ screen.getName(entity) orelse meta.name, meta.name, index + 1, writer.buffered() });
                        }
                        continue;
                    },
                    else => continue,
                }
                const target = row.getTarget();
                if (components.levels_mod.isTargetWord(target)) continue;
                const known = if (levels) |found| found.find(target) != null else false;
                if (!known) try add(allocator, list, .err, path, "{s}: {s} reaction {d} starts \"{s}\", which the game's Levels list has no level for", .{ screen.getName(entity) orelse meta.name, meta.name, index + 1, target });
            }
        }
    }
}

/// What a line of text may name: the game's words, and its actions.
const Lines = struct {
    table: *const strings_mod.Table,
    /// Null when `project.json` does not read, which `validate.zig` says.
    map: ?*const action_map.ActionMap,
};

/// `project.json`'s `input`, which the caller frees; null when it does not
/// read.
fn inputMap(allocator: std.mem.Allocator, project: *const Project) error{OutOfMemory}!?action_map.ActionMap {
    const bytes = project.readFile(allocator, manifest_mod.file_name, 1 << 20) catch return null;
    defer allocator.free(bytes);
    return action_map.fromManifestJson(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => null,
    };
}

/// A `@key` line and an `{action:jump}`, wherever they are written.
fn checkLine(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    lines: Lines,
    path: ?[]const u8,
    who: []const u8,
    line: []const u8,
) error{OutOfMemory}!void {
    const shown = if (strings_mod.keyOf(line)) |key| lines.table.lookup(key) orelse
        return add(allocator, list, .err, path, "{s} shows \"{s}\", and {s} has no \"{s}\"", .{ who, line, strings_mod.file_name, key }) else line;
    const wrong = button_prompt.unanswered(lines.map orelse return, shown) orelse return;
    var hint: [96]u8 = undefined;
    try add(allocator, list, .err, path, "{s} shows {{action:{s}}}, and project.json's input has no action called \"{s}\"{s}", .{ who, wrong.name, wrong.name, wrong.hint(&hint) });
}

fn checkLabels(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    world: *const World,
    lines: Lines,
    where: []const u8,
) error{OutOfMemory}!void {
    _ = where;
    for (world.entitiesWith(components.Label)) |entity| {
        const label = world.getComponent(entity, components.Label).?;
        // What is written in the label itself the scene's own check reads.
        if (strings_mod.keyOf(label.getTemplate()) == null) continue;
        try checkLine(allocator, list, lines, null, world.getName(entity) orelse "a Label", label.getTemplate());
    }
}

/// A `Bar.source`: `{variable}`, `Component.field` or `Name/Component.field`.
fn checkSource(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    registry: *const ComponentRegistry,
    game: *const World,
    path: []const u8,
    who: []const u8,
    source: []const u8,
) error{OutOfMemory}!void {
    if (source.len == 0) {
        try add(allocator, list, .warn, path, "{s} shows nothing: it has no source", .{who});
        return;
    }
    if (source[0] == '{') {
        if (source[source.len - 1] != '}') {
            try add(allocator, list, .err, path, "{s} reads \"{s}\", which is missing its closing brace", .{ who, source });
            return;
        }
        const name = source[1 .. source.len - 1];
        const table = components.variables_mod.tableConst(game) orelse {
            try add(allocator, list, .warn, path, "{s} reads \"{{{s}}}\", and the open scene declares no variables", .{ who, name });
            return;
        };
        if (table.get(name) == null) {
            try add(allocator, list, .err, path, "{s} reads \"{{{s}}}\", which the scene declares no variable for", .{ who, name });
        }
        return;
    }
    var rest = source;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const name = rest[0..slash];
        if (!hasEntityNamed(game, name)) {
            // A warning, not an error: the entity may be spawned while the
            // game runs (the rule reaction targets follow).
            try add(allocator, list, .warn, path, "{s} reads \"{s}\", and nothing in the open scene is called \"{s}\"", .{ who, source, name });
        }
        rest = rest[slash + 1 ..];
    }
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse {
        try add(allocator, list, .err, path, "{s} reads \"{s}\", which is not a Component.field or a {{variable}}", .{ who, source });
        return;
    };
    const meta = registry.getMetaByName(rest[0..dot]) orelse {
        try add(allocator, list, .err, path, "{s} reads \"{s}\", and there is no component called \"{s}\"", .{ who, source, rest[0..dot] });
        return;
    };
    const field = meta.field(rest[dot + 1 ..]) orelse {
        try add(allocator, list, .err, path, "{s} reads \"{s}\", and {s} has no field \"{s}\"", .{ who, source, meta.name, rest[dot + 1 ..] });
        return;
    };
    switch (field.field_type) {
        .float, .int, .bool => {},
        else => try add(allocator, list, .err, path, "{s} reads \"{s}\", which is not a number", .{ who, source }),
    }
}

/// Whether what stands in `around` goes where its own anchor and offset say, as it does
/// on the window: not in a row, a column or a list.
fn isPlacedIn(screen: *const World, around: Entity) bool {
    if (screen.hasComponent(around, components.List)) return false;
    const panel = screen.getComponent(around, components.Panel) orelse return true;
    return panel.layout == .absolute;
}

fn hasEntityNamed(world: *const World, name: []const u8) bool {
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const candidate = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// The `theme` object in `project.json`, and each style's picture; the theme
/// the screens are judged against (the default when there is none, or it is
/// not an object).
fn checkTheme(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    project: *const Project,
) error{OutOfMemory}!theme_mod.Theme {
    const plain = theme_mod.Theme{ .draws_as_written = behaviour.of(project.manifest()).screens_draw_as_written };
    const bytes = project.readFile(allocator, "project.json", max_screen_bytes) catch return plain;
    defer allocator.free(bytes);
    if (std.mem.indexOf(u8, bytes, "\"theme\"") == null) return plain;
    const theme = theme_mod.fromManifestJsonAs(allocator, bytes, plain.draws_as_written) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => {
            try add(allocator, list, .err, "project.json", "\"theme\" is not an object of theme keys", .{});
            return plain;
        },
    };
    try checkFont(allocator, list, project, "project.json", "the theme", theme.getFont());
    if (theme.styles_dropped != 0) {
        try add(allocator, list, .warn, "project.json", "the theme names {d} style(s) it cannot keep: a theme holds {d}{s}, and a style's name has at most {d} letters", .{
            theme.styles_dropped,
            theme.styleRoom(),
            if (theme.draws_as_written) "" else " with screens_draw_as_written off (docs/PROJECT_FORMAT.md, \"Behaviour\")",
            theme_mod.max_style_name_len,
        });
    }
    for (theme.styles[0..theme.style_count]) |*entry| {
        const file = entry.getImage();
        var who_buffer: [96]u8 = undefined;
        const who = (if (entry.state == .normal)
            std.fmt.bufPrint(&who_buffer, "theme style \"{s}\"", .{entry.getName()})
        else
            std.fmt.bufPrint(&who_buffer, "theme style \"{s}\", {s}", .{ entry.getName(), @tagName(entry.state) })) catch "a theme style";
        if (file.len != 0 and !project.exists(file)) {
            try add(allocator, list, .err, "project.json", "{s} shows \"{s}\", which is not in the project", .{ who, file });
        }
        try checkFont(allocator, list, project, "project.json", who, entry.getFont());
    }
    return theme;
}

/// A widget's `style` names one the theme has; otherwise it silently takes
/// none, which is a typo's usual way of hiding. One a row names (`{item.rank}`) is
/// `ui_validate_rules.zig`'s.
fn checkStyle(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    theme: *const theme_mod.Theme,
    path: []const u8,
    who: []const u8,
    name: []const u8,
) error{OutOfMemory}!void {
    if (name.len == 0 or words.hasValues(name) or theme.style(name) != null) return;
    try add(allocator, list, .warn, path, "{s} names style \"{s}\", which the theme does not have, so it takes none (project.json theme.styles)", .{ who, name });
}

/// **A font nothing draws** (docs/ASSETS.md -> "Bundled fonts"): a theme, a
/// style, a Text or a Label naming a face the project's `fonts` lacks draws
/// in sans, which reads as "my font did not load". A face zigame bundles is
/// one command away; a near miss of one is a typo; anything else gets the list.
fn checkFont(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    project: *const Project,
    path: ?[]const u8,
    who: []const u8,
    name: []const u8,
) error{OutOfMemory}!void {
    if (name.len == 0) return;
    for (Project.reserved_font_names) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return;
    }
    if (project.manifest().fontPath(name) != null) return;
    if (bundled_fonts.find(name) != null) {
        try add(allocator, list, .warn, path, "{s} names font \"{s}\", which zigame bundles; the project has no copy yet, so it draws in sans until set_theme names it or `zigame theme <dir> fonts add {f}` copies it in", .{ who, name, shell_word.of(name) });
    } else if (bundled_fonts.findLoose(name)) |font| {
        try add(allocator, list, .warn, path, "{s} names font \"{s}\", which nothing has, so it draws in sans; did you mean \"{s}\" (zigame bundles it; names are exact)?", .{ who, name, font.name });
    } else {
        try add(allocator, list, .warn, path, "{s} names font \"{s}\", which the project's fonts do not have, so it draws in sans; zigame bundles {s} (list_fonts)", .{ who, name, bundled_fonts.name_list });
    }
}

pub fn add(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    severity: api.Severity,
    path: ?[]const u8,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!void {
    const message = try std.fmt.allocPrint(allocator, format, args);
    errdefer allocator.free(message);
    const owned_path: ?[]const u8 = if (path) |text| try allocator.dupe(u8, text) else null;
    try list.append(allocator, .{ .severity = severity, .message = message, .path = owned_path, .line = null });
}

fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList(Diagnostic)) void {
    for (list.items) |diagnostic| {
        allocator.free(diagnostic.message);
        if (diagnostic.path) |path| allocator.free(path);
    }
    list.deinit(allocator);
}

test {
    _ = @import("ui_validate_tests.zig");
    _ = ui_rules;
}

//! **`zigame check` over the screens** (docs/UI.md, docs/PROJECT_FORMAT.md →
//! "Validation").
//!
//! The generic validator (`validate.zig`) walks `scenes/` and judges every
//! component against its descriptors. Screens need three things it cannot know
//! about, and each of them is a bug that shows as *nothing on screen* rather
//! than as an error:
//!
//!  - a `Screens` row naming a file that is not there — the menu never opens;
//!  - a `@key` no `strings.json` answers — the button is labelled `@play`;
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
const strings_mod = @import("../ui/strings.zig");
const theme_mod = @import("../ui/theme.zig");
const field_access = @import("../ecs/field_access.zig");
const prefab = @import("../scene/prefab.zig");
const validate = @import("validate.zig");
const net_check = @import("net_check.zig");
const audio_buses = @import("../audio/buses.zig");
const setting_mod = @import("../components/setting.zig");
const credits_assets = @import("../assets/credits.zig");
const bundled_fonts = @import("bundled_fonts.zig");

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

    const theme = try checkTheme(allocator, &list, project);
    var map = try inputMap(allocator, project);
    defer if (map) |*known| known.deinit();
    const lines: Lines = .{ .table = table, .map = if (map) |*known| known else null };
    // The open scene's own text: a `Label` naming a key nothing answers.
    try checkLabels(allocator, &list, world, lines, "the open scene");
    for (world.entitiesWith(components.Label)) |entity| {
        const label = world.getComponent(entity, components.Label).?;
        try checkFont(allocator, &list, project, null, world.getName(entity) orelse "a Label", label.getFont());
    }

    const listed = components.screens_mod.find(world) orelse return list.toOwnedSlice(allocator);
    // What a client of a networked game would see stand still (docs/NETWORKING.md).
    const networked = try net_check.asksScreens(allocator, project, registry, world);
    for (listed.rows()) |row| {
        var path_buffer: [128]u8 = undefined;
        const path = row.resolvePath(&path_buffer);
        if (row.getName().len == 0) {
            try add(allocator, &list, .err, null, "Screens has a row with no name", .{});
            continue;
        }
        const bytes = project.readFile(allocator, path, max_screen_bytes) catch {
            try add(allocator, &list, .err, path, "screen \"{s}\" names {s}, which is not there", .{ row.getName(), path });
            continue;
        };
        defer allocator.free(bytes);

        var screen = World.init(allocator);
        defer screen.deinit();
        var diag = serialization.Diag{};
        serialization.worldFromJsonDiag(allocator, &screen, registry, bytes, &diag) catch |err| {
            const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
            try add(allocator, &list, .err, path, "{s}", .{detail});
            continue;
        };
        try checkScreen(allocator, &list, registry, world, &screen, lines, project, &theme, path);
        if (networked) try net_check.screen(Finds{ .allocator = allocator, .list = &list }, registry, world, &screen, path);
    }

    // A screen file nobody lists is dead weight, and a person who renamed one
    // in `Screens` has no other way of being told.
    try checkOrphans(allocator, &list, project, listed);
    return list.toOwnedSlice(allocator);
}

fn checkScreen(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    registry: *const ComponentRegistry,
    game: *const World,
    screen: *const World,
    lines: Lines,
    project: *const Project,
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
        if (button.getLabel().len == 0) {
            try add(allocator, list, .warn, path, "{s} has no label, so nothing on it says what it does", .{screen.getName(entity) orelse "a Button"});
        }
    }
    for (screen.entitiesWith(components.Panel)) |entity| {
        const panel = screen.getComponent(entity, components.Panel).?;
        const who = screen.getName(entity) orelse "a Panel";
        try checkStyle(allocator, list, theme, path, who, panel.getStyle());
        const file = panel.getImage();
        if (file.len != 0 and !project.exists(file)) {
            try add(allocator, list, .err, path, "{s} shows \"{s}\", which is not in the project", .{ who, file });
        }
    }
    for (screen.entitiesWith(components.Image)) |entity| {
        const image = screen.getComponent(entity, components.Image).?;
        const file = image.getTexture();
        if (file.len == 0) {
            try add(allocator, list, .warn, path, "{s} has no texture", .{screen.getName(entity) orelse "an Image"});
        } else if (!project.exists(file)) {
            try add(allocator, list, .err, path, "{s} shows \"{s}\", which is not in the project", .{ screen.getName(entity) orelse "an Image", file });
        }
    }
    for (screen.entitiesWith(components.Bar)) |entity| {
        const bar = screen.getComponent(entity, components.Bar).?;
        try checkSource(allocator, list, registry, game, path, screen.getName(entity) orelse "a Bar", bar.getSource());
        if (bar.max == bar.min) {
            try add(allocator, list, .err, path, "{s} has min == max, so it can only ever read empty", .{screen.getName(entity) orelse "a Bar"});
        }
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
    // A `start_level` row on a button: the level it names must be one the
    // game's list has (a name, a number from 1, or next/current/empty).
    for (registry.allMetas()) |*meta| {
        const table = meta.rowTable(components.reactions.table_name) orelse continue;
        if (table.stride != @sizeOf(components.Reaction)) continue;
        const store = screen.getStore(meta.type_id) orelse continue;
        for (store.entities()) |entity| {
            const ptr = screen.getComponentByMeta(entity, meta) orelse continue;
            for (0..field_access.rowCount(ptr, table)) |index| {
                var row: components.Reaction = .{};
                @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(components.Reaction)]);
                if (row.do != .start_level) continue;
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
    const bytes = project.readFile(allocator, "project.json", max_screen_bytes) catch return .{};
    defer allocator.free(bytes);
    if (std.mem.indexOf(u8, bytes, "\"theme\"") == null) return .{};
    const theme = theme_mod.fromManifestJson(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => {
            try add(allocator, list, .err, "project.json", "\"theme\" is not an object of theme keys", .{});
            return .{};
        },
    };
    try checkFont(allocator, list, project, "project.json", "the theme", theme.getFont());
    for (theme.styles[0..theme.style_count]) |*entry| {
        const file = entry.getImage();
        if (file.len != 0 and !project.exists(file)) {
            try add(allocator, list, .err, "project.json", "theme style \"{s}\" shows \"{s}\", which is not in the project", .{ entry.getName(), file });
        }
        var who_buffer: [96]u8 = undefined;
        const who = std.fmt.bufPrint(&who_buffer, "theme style \"{s}\"", .{entry.getName()}) catch "a theme style";
        try checkFont(allocator, list, project, "project.json", who, entry.getFont());
    }
    return theme;
}

/// A widget's `style` names one the theme has; otherwise it silently takes
/// none, which is a typo's usual way of hiding.
fn checkStyle(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    theme: *const theme_mod.Theme,
    path: []const u8,
    who: []const u8,
    name: []const u8,
) error{OutOfMemory}!void {
    if (name.len == 0 or theme.style(name) != null) return;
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
        try add(allocator, list, .warn, path, "{s} names font \"{s}\", which zigame bundles; the project has no copy yet, so it draws in sans until set_theme names it or `zigame theme <dir> fonts add {s}` copies it in", .{ who, name, name });
    } else if (bundled_fonts.findLoose(name)) |font| {
        try add(allocator, list, .warn, path, "{s} names font \"{s}\", which nothing has, so it draws in sans; did you mean \"{s}\" (zigame bundles it; names are exact)?", .{ who, name, font.name });
    } else {
        try add(allocator, list, .warn, path, "{s} names font \"{s}\", which the project's fonts do not have, so it draws in sans; zigame bundles {s} (list_fonts)", .{ who, name, bundled_fonts.name_list });
    }
}

/// A `ui/*.json` on disk that no `Screens` row names.
fn checkOrphans(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Diagnostic),
    project: *const Project,
    listed: *const components.Screens,
) error{OutOfMemory}!void {
    var directory = std.Io.Dir.cwd().openDir(blocking_io(), joinPath(project, "ui"), .{ .iterate = true }) catch return;
    defer directory.close(blocking_io());
    var walker = directory.iterate();
    while (walker.next(blocking_io()) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        var named = false;
        for (listed.rows()) |row| {
            var buffer: [128]u8 = undefined;
            const path = row.resolvePath(&buffer);
            const base = std.fs.path.basename(path);
            if (std.mem.eql(u8, base, entry.name)) named = true;
        }
        if (named) continue;
        try add(allocator, list, .warn, null, "ui/{s} is not in the scene's Screens list, so nothing can show it", .{entry.name});
    }
}

/// `<root>/ui`, in a static buffer (the walk is one call deep).
var path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;

fn joinPath(project: *const Project, rest: []const u8) []const u8 {
    return std.fmt.bufPrint(&path_scratch, "{s}/{s}", .{ project.root, rest }) catch project.root;
}

fn blocking_io() std.Io {
    return @import("../util/blocking_io.zig").io();
}

fn add(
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
}

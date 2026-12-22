//! **What a game lacks for the people who play it** (docs/CONTROLS.md → "What
//! a game lacks"). Nothing here is broken, so every finding is an `info`, with
//! what to do about it in the same sentence. `zigame check` and the `check`
//! tool list them after what is wrong.
//!
//! Read from the files, not from a running game. What only a script does is
//! looked for in the script's text: a page reached some clever way is taken as
//! there rather than asked for.
const std = @import("std");
const api = @import("../ops/api.zig");
const action_map = @import("../runtime/action_map.zig");
const asset_usage = @import("../assets/usage.zig");
const color_vision = @import("../runtime/color_vision.zig");
const control_rows = @import("../runtime/control_rows.zig");
const json_depth = @import("../util/json_depth.zig");
const letters = @import("../util/letters.zig");
const manifest_mod = @import("manifest.zig");
const scene_files = @import("scene_files.zig");

const strings_mod = @import("../ui/strings.zig");
const subtitles = @import("subtitles.zig");
const theme_mod = @import("../ui/theme.zig");
const Project = @import("project.zig").Project;

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Allocator = std.mem.Allocator;
const Diagnostic = api.Diagnostic;

/// The most of one kind that are named; the rest is a count.
const most_named = 6;
/// What small words need, and what two colours that mean different things do.
const readable: f32 = 4.5;
const apart: f32 = 10;

/// Everything the game lacks. The caller frees the list and what is in it
/// (`validate.freeDiagnostics`).
pub fn diagnose(allocator: Allocator, project: *const Project, table: *const strings_mod.Table) error{OutOfMemory}![]Diagnostic {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A file that does not read is `validate.zig`'s to say.
    const manifest = project.readFile(arena, manifest_mod.file_name, manifest_mod.max_bytes) catch return &.{};
    const map = action_map.fromManifestJson(arena, manifest) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return &.{},
    };
    var reader: Reader = .{ .arena = arena, .project = project, .map = &map };
    for (scene_files.scene_dirs) |dir| {
        for (try scene_files.listFiles(arena, project, dir, ".json")) |path| try reader.readScene(path);
    }
    for (table.rows()) |row| try reader.line(strings_mod.file_name, row.value);
    var scripts: std.ArrayList([]u8) = .empty;
    try asset_usage.listFiles(arena, project, "scripts", ".lua", &scripts);
    for (scripts.items) |path| try reader.readScript(path);

    var found: Found = .{ .allocator = allocator };
    errdefer found.abandon();
    try reader.tell(&found);
    try controllers(&found, arena, &map);
    if (theme_mod.fromManifestJson(arena, manifest)) |theme| {
        try colors(&found, &theme);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => {},
    }
    return found.list.toOwnedSlice(allocator);
}

const Found = struct {
    allocator: Allocator,
    list: std.ArrayList(Diagnostic) = .empty,

    fn add(self: *Found, path: ?[]const u8, comptime what: []const u8, args: anytype) error{OutOfMemory}!void {
        const message = try std.fmt.allocPrint(self.allocator, what, args);
        errdefer self.allocator.free(message);
        const owned: ?[]const u8 = if (path) |text| try self.allocator.dupe(u8, text) else null;
        errdefer if (owned) |text| self.allocator.free(text);
        try self.list.append(self.allocator, .{ .severity = .info, .message = message, .path = owned, .line = null });
    }

    fn abandon(self: *Found) void {
        for (self.list.items) |item| {
            self.allocator.free(item.message);
            if (item.path) |path| self.allocator.free(path);
        }
        self.list.deinit(self.allocator);
    }
};

/// A key an action has, written out where its picture could be.
const Spelled = struct { path: []const u8, line: []const u8, key: []const u8, action: []const u8 };

/// An action something in the game listens to: a component of a scene, which
/// is a control of the player's for sure, or a name in a script.
const Heard = struct { name: []const u8, component: bool };

/// What the scenes, screens and scripts say between them.
const Reader = struct {
    arena: Allocator,
    project: *const Project,
    map: *const ActionMap,
    /// The file that is read now.
    path: []const u8 = "",
    screens: usize = 0,
    /// Ways to the player's own keys and buttons, and to everything else.
    controls: bool = false,
    options: bool = false,
    /// As far as the scenes and scripts have them written out.
    heard: std.ArrayList(Heard) = .empty,
    spelled: std.ArrayList(Spelled) = .empty,
    voices: std.ArrayList([]const u8) = .empty,

    fn readScene(self: *Reader, path: []const u8) error{OutOfMemory}!void {
        if (std.mem.startsWith(u8, path, "ui/")) self.screens += 1;
        const bytes = self.project.readFile(self.arena, path, scene_files.max_file_bytes) catch return;
        if (json_depth.exceeds(bytes, json_depth.max_depth)) return;
        const root = std.json.parseFromSliceLeaky(std.json.Value, self.arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        self.path = path;
        try self.walk(root);
    }

    /// `zigame.ui.show("controls")`, or its name on the way there.
    fn readScript(self: *Reader, path: []const u8) error{OutOfMemory}!void {
        const text = self.project.readFile(self.arena, path, scene_files.max_file_bytes) catch return;
        inline for (.{ "\"", "'" }) |quote| {
            if (std.mem.indexOf(u8, text, quote ++ "controls" ++ quote) != null) self.controls = true;
            if (std.mem.indexOf(u8, text, quote ++ "accessibility" ++ quote) != null) self.options = true;
        }
        try self.readNames(text);
    }

    /// The actions a script has in quotes: `input.pressed("dig")`, or the name
    /// on its way there (`down("dig")`, a table of them). Every quote is tried
    /// as the first of two, for one in a comment has no other.
    fn readNames(self: *Reader, text: []const u8) error{OutOfMemory}!void {
        for (text, 0..) |quote, at| {
            if (quote != '"' and quote != '\'') continue;
            const rest = text[at + 1 ..];
            const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, action_map.max_name_len + 1)], quote) orelse continue;
            if (end > 0) try self.hear(rest[0..end], false);
        }
    }

    /// The game listens to `name`, when that is an action a player could have.
    fn hear(self: *Reader, name: []const u8, component: bool) error{OutOfMemory}!void {
        const action = self.map.find(name) orelse return;
        if (action_map.isMenuAction(action.getName())) return;
        for (self.heard.items) |*known| if (std.mem.eql(u8, known.name, action.getName())) {
            known.component = known.component or component;
            return;
        };
        try self.heard.append(self.arena, .{ .name = action.getName(), .component = component });
    }

    /// The actions the components of one entity listen to.
    fn listeners(self: *Reader, fields: *const std.json.ObjectMap) error{OutOfMemory}!void {
        if (objectOf(fields, "PlayerController")) |player| {
            const preset = fieldOf(player, "preset", "platformer");
            const flat = std.mem.eql(u8, preset, "platformer") and if (objectOf(fields, "CharacterBody")) |body| isTrue(body, "lock_2d") else false;
            try self.hear(fieldOf(player, "horizontal_action", "Horizontal"), true);
            if (!flat) try self.hear(fieldOf(player, "vertical_action", "Vertical"), true);
            if (!std.mem.eql(u8, preset, "top_down")) try self.hear(fieldOf(player, "jump_action", "jump"), true);
            try self.hear(fieldOf(player, "crouch_action", "crouch"), true);
            if (std.mem.endsWith(u8, preset, "_person")) {
                try self.hear(fieldOf(player, "look_x_action", "LookX"), true);
                try self.hear(fieldOf(player, "look_y_action", "LookY"), true);
            }
        }
        if (objectOf(fields, "Vehicle")) |car| {
            for ([_][2][]const u8{ .{ "throttle_action", "Vertical" }, .{ "steer_action", "Horizontal" }, .{ "brake_action", "" }, .{ "handbrake_action", "jump" } }) |field| {
                try self.hear(fieldOf(car, field[0], field[1]), true);
            }
        }
        if (objectOf(fields, "Shooter")) |shooter| try self.hear(fieldOf(shooter, "action", "fire"), true);
        if (objectOf(fields, "Switch")) |switched| {
            if (std.mem.eql(u8, fieldOf(switched, "mode", ""), "interact")) try self.hear(fieldOf(switched, "action", "interact"), true);
        }
    }

    fn walk(self: *Reader, value: std.json.Value) error{OutOfMemory}!void {
        switch (value) {
            .array => |items| for (items.items) |item| try self.walk(item),
            .object => |fields| {
                try self.object(&fields);
                for (fields.values()) |item| try self.walk(item);
            },
            else => {},
        }
    }

    fn object(self: *Reader, fields: *const std.json.ObjectMap) error{OutOfMemory}!void {
        if (fields.get("SettingsPage")) |page| if (page == .object) self.pages(textOf(&page.object, "pages"));
        try self.listeners(fields);
        if (std.mem.eql(u8, textOf(fields, "do"), "show_screen")) {
            const target = textOf(fields, "target");
            if (std.mem.eql(u8, target, "controls")) self.controls = true;
            if (std.mem.eql(u8, target, "accessibility")) self.options = true;
        }
        if (fields.get("AudioSource")) |source| if (source == .object) {
            const clip = textOf(&source.object, "clip");
            if (clip.len > 0 and std.mem.eql(u8, textOf(&source.object, "bus"), "voice")) try self.voice(clip);
        };
        for ([_][]const u8{ "text", "label", "prompt" }) |key| try self.line(self.path, textOf(fields, key));
    }

    /// Which of the ready pages a `SettingsPage` has: all of them unless said.
    fn pages(self: *Reader, said: []const u8) void {
        if (std.mem.trim(u8, said, " ,").len == 0) {
            self.controls = true;
            self.options = true;
        }
        var names = std.mem.tokenizeAny(u8, said, ", ");
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, "keyboard") or std.mem.eql(u8, name, "controller")) self.controls = true;
            if (std.mem.eql(u8, name, "seeing") or std.mem.eql(u8, name, "timing") or std.mem.eql(u8, name, "hearing")) self.options = true;
        }
    }

    fn voice(self: *Reader, clip: []const u8) error{OutOfMemory}!void {
        for (self.voices.items) |known| if (std.mem.eql(u8, known, clip)) return;
        try self.voices.append(self.arena, clip);
    }

    fn line(self: *Reader, path: []const u8, words: []const u8) error{OutOfMemory}!void {
        const named = spelledKey(self.map, words) orelse return;
        for (self.spelled.items) |known| if (std.mem.eql(u8, known.line, words)) return;
        try self.spelled.append(self.arena, .{ .path = path, .line = words, .key = named.key, .action = named.action });
    }

    fn tell(self: *Reader, found: *Found) error{OutOfMemory}!void {
        // A game without a screen has no menu to put a button on yet.
        if (self.screens > 0) {
            const row = "{{\"on\": \"click\", \"do\": \"show_screen\", \"target\": \"{s}\"}}";
            if (!self.controls and !self.options) {
                try found.add(null, "nobody who plays can change their keys and buttons, the size of words, the colours or the timing: the pages for it are ready, give a menu one button with " ++ row ++ " and one with \"accessibility\"", .{"controls"});
            } else if (!self.controls) {
                try found.add(null, "nobody who plays can change their keys and buttons: the page for it is ready, give a menu a button with " ++ row, .{"controls"});
            } else if (!self.options) {
                try found.add(null, "nobody who plays can change the size of words, the colours, the timing or the subtitles: the page for it is ready, give a menu a button with " ++ row, .{"accessibility"});
            }
        }
        try self.ownPage(found);
        for (self.spelled.items, 0..) |item, index| {
            if (index == most_named) {
                try found.add(null, "{d} more lines name a key or a button", .{self.spelled.items.len - index});
                break;
            }
            try found.add(item.path, "\"{s}\" names {s}, and a player may have given {s} another button: write {{action:{s}}} for it", .{ letters.whole(item.line, 120), item.key, item.action, item.action });
        }
        try self.silent(found);
    }

    /// The player's own page against what the game listens to: controls that do
    /// nothing, and one of its scenes that is no control.
    fn ownPage(self: *Reader, found: *Found) error{OutOfMemory}!void {
        if (self.heard.items.len == 0) return;
        const rows = try control_rows.build(self.arena, self.map);
        var idle: usize = 0;
        for (rows) |*row| idle += @intFromBool(for (self.heard.items) |item| {
            if (self.has(row, item.name)) break false;
        } else true);
        if (self.controls and idle > 0 and isEngines(self.map)) {
            var list: std.Io.Writer.Allocating = .init(self.arena);
            for (self.heard.items, 0..) |item, index| list.writer.print("{s}\"{s}\"", .{ if (index == 0) "" else ", ", item.name }) catch return error.OutOfMemory;
            try found.add(manifest_mod.file_name, "the player's page of keys and buttons has {d} rows, and nothing in this game listens to {d} of them: name the actions it has, \"controls\": [{s}] in input as far as its scenes and scripts show", .{ rows.len, idle, list.written() });
        }
        var left_out: std.ArrayList([]const u8) = .empty;
        for (self.heard.items) |item| {
            if (!item.component or self.map.find(item.name).?.player) continue;
            // `left` goes where `Horizontal` goes: a row may have it all the same.
            const shown = for (rows) |*row| {
                if (self.has(row, item.name)) break true;
            } else false;
            if (!shown) try left_out.append(self.arena, item.name);
        }
        if (left_out.items.len == 0) return;
        const them = if (left_out.items.len == 1) "it" else "them";
        try found.add(manifest_mod.file_name, "the scenes listen to {s}, and a player can neither change {s} nor press {s} on a phone: \"controls\" in input leaves {s} out, or \"player\": false", .{ try listed(self.arena, left_out.items), them, them, them });
    }

    fn has(self: *const Reader, row: *const control_rows.Row, name: []const u8) bool {
        for (row.slice()) |end| if (std.mem.eql(u8, name, self.map.slice()[end.action].getName())) return true;
        return false;
    }

    /// Voices nobody can read.
    fn silent(self: *Reader, found: *Found) error{OutOfMemory}!void {
        if (self.voices.items.len == 0) return;
        const bytes = self.project.readFile(self.arena, subtitles.file_name, subtitles.max_bytes) catch "";
        const book = subtitles.read(self.arena, bytes, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The file's own check says so.
            error.NotJson => return,
        };
        var without: std.ArrayList([]const u8) = .empty;
        for (self.voices.items) |clip| if (book.find(clip) == null) try without.append(self.arena, clip);
        if (without.items.len == 0) return;
        try found.add(subtitles.file_name, "{d} recording{s} on the voice bus {s} no words for somebody who does not hear: {s} (the subtitles tool, or `zigame subtitles . set {s} \"…\" speaker=…`)", .{
            without.items.len,
            if (without.items.len == 1) "" else "s",
            if (without.items.len == 1) "has" else "have",
            try listed(self.arena, without.items),
            letters.whole(without.items[0], 160),
        });
    }
};

/// `a, b, c and 4 more`.
fn listed(arena: Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    var line: std.Io.Writer.Allocating = .init(arena);
    for (names[0..@min(names.len, most_named)], 0..) |name, index| {
        line.writer.print("{s}{s}", .{ if (index == 0) "" else ", ", letters.whole(name, 160) }) catch return error.OutOfMemory;
    }
    if (names.len > most_named) line.writer.print(" and {d} more", .{names.len - most_named}) catch return error.OutOfMemory;
    return line.written();
}

fn textOf(fields: *const std.json.ObjectMap, key: []const u8) []const u8 {
    return fieldOf(fields, key, "");
}

/// The text of a component's field, or what it is when nothing is written.
fn fieldOf(fields: *const std.json.ObjectMap, key: []const u8, default: []const u8) []const u8 {
    const value = fields.get(key) orelse return default;
    return if (value == .string) value.string else default;
}

fn isTrue(fields: *const std.json.ObjectMap, key: []const u8) bool {
    const value = fields.get(key) orelse return false;
    return value == .bool and value.bool;
}

fn objectOf(fields: *const std.json.ObjectMap, key: []const u8) ?*const std.json.ObjectMap {
    const value = fields.getPtr(key) orelse return null;
    return if (value.* == .object) &value.object else null;
}

/// Whether the map is the engine's own, whole, and nothing says which of it
/// the game reads: no action of the game's, none left out, none given up.
fn isEngines(map: *const ActionMap) bool {
    if (map.controls.given) return false;
    var count: usize = 0;
    for (map.slice()) |*action| {
        if (action_map.isMenuAction(action.getName())) continue;
        if (!action.player or action_map.builtin_map.find(action.getName()) == null) return false;
        count += 1;
    }
    var all: usize = 0;
    for (action_map.builtin_map.slice()) |*action| all += @intFromBool(!action_map.isMenuAction(action.getName()));
    return count == all;
}

// ─── Controllers and keyboards ─────────────────────────────────────────────

fn controllers(found: *Found, arena: Allocator, map: *const ActionMap) error{OutOfMemory}!void {
    var on_keys: std.ArrayList([]const u8) = .empty;
    var on_pad: std.ArrayList([]const u8) = .empty;
    var both = false;
    for (map.slice()) |*action| {
        const name = action.getName();
        // A combo is made of other actions, and half a keyboard is for keys.
        if (action_map.isMenuAction(name) or !action.player or action.trigger == .combo or map.handOf(name) != null) continue;
        var keys = false;
        var pad = false;
        for (action.slice()) |*binding| switch (binding.source) {
            .key, .mouse => keys = true,
            .button => pad = true,
            .axis => if (std.mem.startsWith(u8, binding.main(), "mouse") or std.mem.startsWith(u8, binding.main(), "Mouse")) {
                keys = true;
            } else {
                pad = true;
            },
        };
        if (keys and pad) both = true;
        if (keys and !pad) try on_keys.append(arena, name);
        if (pad and !keys) try on_pad.append(arena, name);
    }
    const for_pads = both or on_pad.items.len > 0;
    if (for_pads and map.pads.lost != .pause) {
        try found.add(manifest_mod.file_name, "a controller that runs out of power leaves the game going without its player: \"lost_controller\": \"pause\" in input stops it until they are back", .{});
    }
    // One device only is a decision about the whole game, not a gap in it.
    if (!both) return;
    if (on_keys.items.len > 0) try found.add(manifest_mod.file_name, "input has no controller button for {s}: give each one (\"buttons\": [\"north\"]), or \"player\": false when it is no control of a player's", .{try listed(arena, on_keys.items)});
    if (on_pad.items.len > 0) try found.add(manifest_mod.file_name, "input has no key for {s}: give each one (\"keys\": [\"E\"])", .{try listed(arena, on_pad.items)});
}

// ─── Words that name a key ─────────────────────────────────────────────────

const Named = struct { key: []const u8, action: []const u8 };

/// The first input `line` tells the player to press by its name, when it is
/// one of an action's: `Press E to open`, `[Space] jump`, `WASD to move`.
fn spelledKey(map: *const ActionMap, line: []const u8) ?Named {
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    var pressing = false;
    while (words.next()) |raw| {
        const word = std.mem.trim(u8, raw, ".,:;!?()\"'");
        const bare = std.mem.trim(u8, word, "[]");
        if (std.ascii.eqlIgnoreCase(bare, "WASD")) {
            if (ownerOf(map, "D")) |action| return .{ .key = bare, .action = action };
        }
        const bracketed = word.len > 2 and word[0] == '[' and word[word.len - 1] == ']';
        if (pressing or bracketed) {
            if (ownerOf(map, bare)) |action| return .{ .key = bare, .action = action };
        }
        // `Hold the Shift key`: the word after may be the one.
        if (pressing and std.ascii.eqlIgnoreCase(bare, "the")) continue;
        pressing = for ([_][]const u8{ "press", "hold", "tap", "hit", "push" }) |verb| {
            if (std.ascii.eqlIgnoreCase(bare, verb)) break true;
        } else false;
    }
    return null;
}

/// Whose key or button is called `name` in a sentence: the player's word for
/// it, so `Shift` is `Left Shift` and `A` the button at the bottom.
fn ownerOf(map: *const ActionMap, name: []const u8) ?[]const u8 {
    // `press a button`: only a capital is a key.
    if (name.len == 0 or (name.len == 1 and std.ascii.isLower(name[0]))) return null;
    const key = keyNamed(name);
    for (map.slice()) |*action| {
        if (action_map.isMenuAction(action.getName())) continue;
        for (action.slice()) |*binding| {
            if (binding.source == .key and std.ascii.eqlIgnoreCase(binding.main(), key)) return action.getName();
        }
    }
    return null;
}

/// What a keyboard's key is called in `project.json`.
fn keyNamed(word: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "Spacebar", "Space" },   .{ "Enter", "Return" },   .{ "Esc", "Escape" },
        .{ "Shift", "Left Shift" }, .{ "Ctrl", "Left Ctrl" }, .{ "Control", "Left Ctrl" },
        .{ "Alt", "Left Alt" },
    };
    for (names) |pair| if (std.ascii.eqlIgnoreCase(word, pair[0])) return pair[1];
    return word;
}

// ─── Colours ───────────────────────────────────────────────────────────────

fn colors(found: *Found, theme: *const theme_mod.Theme) error{OutOfMemory}!void {
    const path = manifest_mod.file_name;
    const text = bytesOf(theme.text);
    for ([_]struct { name: []const u8, color: [3]u8 }{
        .{ .name = "surface", .color = bytesOf(theme.surface) },
        .{ .name = "background", .color = bytesOf(theme.background) },
    }) |behind| {
        const contrast = color_vision.contrast(text, behind.color);
        if (contrast >= readable) continue;
        try found.add(path, "the theme's text is hard to read on its {s}: a contrast of {d:.1}, and words need {d}", .{ behind.name, contrast, readable });
    }
    const unlike = color_vision.difference(bytesOf(theme.accent), bytesOf(theme.danger));
    if (unlike < apart) return;
    for (std.enums.values(color_vision.Kind)) |kind| {
        if (color_vision.differenceSeen(kind, &color_vision.unchanged, bytesOf(theme.accent), bytesOf(theme.danger)) >= apart) continue;
        try found.add(path, "the theme's accent and danger look the same to somebody who does not see {s}: make one of them lighter", .{switch (kind) {
            .protan => "red",
            .deutan => "green",
            .tritan => "blue",
        }});
    }
}

fn bytesOf(color: theme_mod.Color) [3]u8 {
    var out: [3]u8 = undefined;
    for (&out, 0..) |*channel, index| channel.* = @intFromFloat(@round(std.math.clamp(@as([4]f32, color)[index], 0, 1) * 255));
    return out;
}

test {
    _ = @import("access_check_tests.zig");
}

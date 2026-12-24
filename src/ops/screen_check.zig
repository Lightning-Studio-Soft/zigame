//! **Every screen of a game, in every window and language** (docs/UI.md -> "Checking every
//! screen"): `zigame screen check`. The game runs in a session of its own, from its start
//! and with nobody's progress, so that what scripts and tables fill is there; each screen
//! comes up as it does for a player, and nobody's game, screen or file is touched. What is
//! wrong is said by `ui/screen_rules.zig`, and where a pad gets to by `ui/reach.zig`.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const field_access = @import("../ecs/field_access.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const language_ops = @import("language_ops.zig");
const ops_mod = @import("ops.zig");
const scene_files = @import("../project/scene_files.zig");
const screen_files = @import("../project/screen_files.zig");
const screen_ops = @import("screen_ops.zig");
const serialization = @import("../scene/serialization.zig");
const ui = @import("../ui/mod.zig");
const ui_ops = @import("ui_ops.zig");
const value_ops = @import("value_ops.zig");

const Allocator = std.mem.Allocator;
const Node = ui.layout.Node;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;

const log = @import("../util/log.zig").scoped(.ops);

/// What a game is looked at in when nobody says otherwise: a small window, the usual one, a
/// very wide one and the finest.
const usual = [_][2]u32{ .{ 800, 600 }, .{ 1920, 1080 }, .{ 3440, 1440 }, .{ 3840, 2160 } };
/// A phone held upright, for a game whose theme says how narrow a window may be.
const phone = [2]u32{ 390, 844 };
/// So many windows can be named at once, and a window is no bigger than this.
const max_windows: usize = 16;
const max_side: u32 = 16384;
/// Steps the game runs before anybody looks (a script fills its tables in them), and a
/// screen after it has come up.
const warm_up: u32 = 30;
const settling: u32 = 3;
/// A screen with more pages than this has its first ones looked at.
const max_pages: usize = 12;

/// Look at one screen of the game, or at every one (docs/COMMANDS.md).
pub fn opScreenCheck(ctx: *anyopaque, allocator: Allocator, request: api.ScreenCheckRequest) api.Error!api.ScreenCheck {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (request.sizes.len > max_windows) return fail("screen_check", "at most 16 sizes at once", error.InvalidField);
    for (request.sizes) |size| {
        if (size[0] == 0 or size[1] == 0 or size[0] > max_side or size[1] > max_side) return fail("screen_check", "a size is 1x1 to 16384x16384", error.InvalidField);
    }
    // As a replay does it: this session's trust and its native library, never a fresh build.
    const runner = Session.openWith(self.host_allocator, self.io, self.project.root, .{
        .native = .off,
        .native_library = if (self.native) |native| native.library_path else null,
        .trusted = self.trusted,
        .fonts = .add,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("screen_check: second session", @errorName(err), error.IoFailed),
    };
    defer runner.deinit();
    _ = gameflow_ops.beginScratch(runner);
    runner.gameflow.only_looks = true;

    var arena_state = std.heap.ArenaAllocator.init(self.host_allocator);
    defer arena_state.deinit();
    var checker = Checker{ .runner = runner, .arena = arena_state.allocator() };
    try checker.choose(&request);
    try checker.lookAtAll(request.screen);
    if (checker.names.items.len == 0 and request.screen.len != 0) {
        return fail("screen_check: no row in a scene's Screens and no file ui/<name>.json for", request.screen, error.NotFound);
    }
    return copied(allocator, &checker);
}

const Checker = struct {
    runner: *Session,
    arena: Allocator,
    windows: []const [2]u32 = &.{},
    /// Null is the game's own.
    languages: []const ?language_ops.Held = &.{},
    language_names: []const []const u8 = &.{},
    names: std.ArrayList([]const u8) = .empty,
    paths: std.ArrayList([]const u8) = .empty,
    faults: std.ArrayList(api.ScreenFault) = .empty,
    notes: std.ArrayList([]const u8) = .empty,

    /// Which windows and which languages.
    fn choose(self: *Checker, request: *const api.ScreenCheckRequest) api.Error!void {
        if (request.sizes.len != 0) {
            self.windows = request.sizes;
        } else if (self.runner.theme.min_width > 0) {
            self.windows = try std.mem.concat(self.arena, [2]u32, &.{ &usual, &.{phone} });
        } else self.windows = &usual;

        var held: std.ArrayList(?language_ops.Held) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        if (request.language.len != 0) {
            try held.append(self.arena, try language_ops.heldOf(self.runner, "screen_check", request.language));
            try names.append(self.arena, request.language);
        } else {
            const known = &self.runner.language.known;
            for (0..known.total()) |index| {
                const tag = known.at(index).tag;
                try held.append(self.arena, .{ .tag = tag });
                try names.append(self.arena, try self.arena.dupe(u8, tag.get()));
            }
            try held.append(self.arena, .long);
            try names.append(self.arena, language_ops.long_name);
        }
        self.languages = held.items;
        self.language_names = names.items;
    }

    /// Every screen, each in the first scene that lists it, or the one called `only`.
    fn lookAtAll(self: *Checker, only: []const u8) api.Error!void {
        const runner = self.runner;
        runner.loadDefaultScene() catch |err| return fail("screen_check: the game's first scene did not load", @errorName(err), error.NotFound);
        try self.lookAtListed(only);
        // A screen no scene lists is shown by its name wherever the game is.
        var files = screen_files.list(self.arena, &runner.project) catch return error.OutOfMemory;
        defer files.deinit();
        const first = try self.arena.dupe(u8, runner.scene_path orelse "");
        for (try scene_files.allSceneFiles(self.arena, &runner.project)) |path| {
            if (!std.mem.startsWith(u8, path, "scenes/") or std.mem.eql(u8, path, first)) continue;
            const text = runner.project.readFile(self.arena, path, max_searched_bytes) catch continue;
            if (std.mem.indexOf(u8, text, "\"Screens\"") == null) continue;
            if (!try self.go(path)) continue;
            try self.lookAtListed(only);
        }
        if (!try self.go(first)) return;
        try self.begin();
        for (files.names) |name| {
            const path = try std.fmt.allocPrint(self.arena, "{s}/{s}.json", .{ screen_files.folder, name });
            try self.lookAt(name, path, only);
        }
    }

    /// To another scene, from its start. False for one that does not load: `check` names it.
    fn go(self: *Checker, path: []const u8) api.Error!bool {
        const runner = self.runner;
        try runner.ops().setPlayState(.stopped);
        runner.ops().loadScene(path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
        return true;
    }

    fn begin(self: *Checker) api.Error!void {
        const runner = self.runner;
        try runner.ops().setPlayState(.playing);
        try runner.ops().step(warm_up);
    }

    /// The screens of the open scene's own list.
    fn lookAtListed(self: *Checker, only: []const u8) api.Error!void {
        const listed = components.screens_mod.find(&self.runner.world) orelse return;
        // The world is another once the game runs.
        const Listed = struct { name: []const u8, path: []const u8 };
        var rows: std.ArrayList(Listed) = .empty;
        for (listed.rows()) |*row| {
            var buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
            try rows.append(self.arena, .{ .name = try self.arena.dupe(u8, row.getName()), .path = try self.arena.dupe(u8, row.resolvePath(&buffer)) });
        }
        try self.begin();
        for (rows.items) |row| try self.lookAt(row.name, row.path, only);
    }

    fn lookAt(self: *Checker, name: []const u8, path: []const u8, only: []const u8) api.Error!void {
        if (only.len != 0 and !std.mem.eql(u8, only, name)) return;
        for (self.paths.items) |seen| if (std.mem.eql(u8, seen, path)) return;
        const runner = self.runner;
        try self.names.append(self.arena, try self.arena.dupe(u8, name));
        try self.paths.append(self.arena, try self.arena.dupe(u8, path));

        const was_up = runner.screens.find(name) != null;
        if (!was_up) runner.showScreenNamed(name, false) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.tellBroken(name, path);
        };
        try runner.ops().step(settling);
        // One that goes by itself, or that the game takes down, is looked at as its file is.
        var cold: ?*ui.Instance = null;
        defer if (cold) |instance| screen_ops.closeScratchScreen(runner, instance);
        const instance = runner.screens.find(name) orelse scratch: {
            cold = screen_ops.openScratchScreen(runner, name) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.note("{s} goes at once and could not be looked at", .{name});
            };
            break :scratch cold.?;
        };
        try self.judge(instance, name, path);
        if (cold == null and !was_up) _ = screen_ops.hideScreenNamed(runner, name);
        _ = language_ops.hold(runner, null);
    }

    /// A screen whose file nobody can read never comes up, and nothing else of it can be told.
    fn tellBroken(self: *Checker, name: []const u8, path: []const u8) api.Error!void {
        const runner = self.runner;
        const is_there = runner.project.exists(path);
        var diag = serialization.Diag{};
        const reason: []const u8 = if (!is_there) "there is no such file" else reason: {
            const absolute = runner.project.resolve(self.arena, path) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :reason "it is not in the project";
            };
            var world = World.init(self.arena);
            defer world.deinit();
            serialization.loadSceneDiag(self.arena, &world, &runner.registry, absolute, &diag) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :reason if (diag.message().len != 0) diag.message() else @errorName(err);
            };
            return self.note("{s} could not be shown and was not looked at", .{name});
        };
        try self.faults.append(self.arena, .{
            .rule = @tagName(ui.screen_rules.Rule.broken),
            .severity = "error",
            .screen = name,
            .file = path,
            .widget = name,
            .message = try std.fmt.allocPrint(self.arena, "it never comes up: {s}", .{reason}),
            .fix = if (is_there)
                try std.fmt.allocPrint(self.arena, "mend that in {s} and check again: nothing else of it was looked at", .{path})
            else
                try std.fmt.allocPrint(self.arena, "make {s}, or take its row out of the scene's \"Screens\"", .{path}),
        });
    }

    // --- one screen -----------------------------------------------------------------

    fn judge(self: *Checker, instance: *ui.Instance, name: []const u8, path: []const u8) api.Error!void {
        const runner = self.runner;
        var report = ui.screen_rules.Report{ .arena = self.arena, .scratch = runner.host_allocator };
        const pages = @min(pageCount(instance), max_pages);
        var has_stop = false;
        for (0..pages) |page| {
            if (page != 0) try self.turn(instance);
            for (self.languages, 0..) |language, spoken| {
                _ = language_ops.hold(runner, language);
                for (self.windows, 0..) |_, at| {
                    self.resize(at);
                    try report.judge(&self.lookOf(instance, try self.layOut(instance), at, spoken));
                    try self.judgeOpened(instance, &report, at, spoken);
                }
            }
            // The words do not change where a pad gets to.
            _ = language_ops.hold(runner, self.languages[0]);
            for (self.windows, 0..) |_, at| {
                self.resize(at);
                var laid = Laid{ .checker = self, .instance = instance };
                const found = try ui.reach.walk(self.arena, instance, .{ .ctx = &laid, .nodes = Laid.nodes }, self.handsOf());
                has_stop = has_stop or found.start != null;
                try report.judgeReach(&self.lookOf(instance, try self.layOut(instance), at, 0), &found);
            }
        }
        self.resize(0);
        const last = self.lookOf(instance, try self.layOut(instance), 0, 0);
        if (instance.captures_input) try self.judgeWayOut(instance, &report, &last, name, path, has_stop);
        try self.noteLists(instance, name);

        for (try report.sorted()) |fault| try self.faults.append(self.arena, .{
            .rule = @tagName(fault.rule),
            .severity = if (fault.rule.isError()) "error" else "warning",
            .screen = name,
            .file = path,
            .widget = fault.widget,
            .others = @intCast(fault.others),
            .message = fault.message,
            .fix = fault.fix,
            .where = try self.whereOf(&fault),
        });
    }

    /// The window the game is played in: what scrolls and what opens goes by it.
    fn resize(self: *Checker, at: usize) void {
        self.runner.ui_width = self.windows[at][0];
        self.runner.ui_height = self.windows[at][1];
    }

    fn layOut(self: *Checker, instance: *ui.Instance) error{OutOfMemory}![]const Node {
        const runner = self.runner;
        return ui_ops.layoutOf(runner, &instance.world, &instance.view, instance.focus, runner.ui_width, runner.ui_height, .player, null);
    }

    const Laid = struct {
        checker: *Checker,
        instance: *ui.Instance,

        fn nodes(ctx: *anyopaque) error{OutOfMemory}![]const Node {
            const self: *Laid = @ptrCast(@alignCast(ctx));
            return self.checker.layOut(self.instance);
        }
    };

    fn lookOf(self: *Checker, instance: *const ui.Instance, nodes: []const Node, window: usize, language: usize) ui.screen_rules.Look {
        const runner = self.runner;
        return .{
            .world = &instance.world,
            .nodes = nodes,
            .theme = &runner.theme,
            .fonts = &runner.screen_state.fonts,
            .scale = self.scaleOf(),
            .window = @intCast(window),
            .language = @intCast(@min(language, 63)),
        };
    }

    fn scaleOf(self: *const Checker) f32 {
        return ui.layout.scaleOf(&self.runner.theme, self.runner.ui_width, self.runner.ui_height);
    }

    /// A frame of a pad with nothing pressed.
    fn handsOf(self: *Checker) ui.stack.Input {
        const runner = self.runner;
        return .{
            .is_arrows = true,
            .is_pad = true,
            .tables = &runner.screen_state.tables,
            .fonts = &runner.screen_state.fonts,
            .scale = self.scaleOf(),
            .room = .{ @floatFromInt(runner.ui_width), @floatFromInt(runner.ui_height) },
            .writer = value_ops.writerOf(runner),
        };
    }

    /// The next page of its tabs, as a pad's shoulder button turns to it.
    fn turn(self: *Checker, instance: *ui.Instance) error{OutOfMemory}!void {
        var hands = self.handsOf();
        hands.tab = 1;
        ui.interact.apply(instance, try self.layOut(instance), hands);
        ui.interact.apply(instance, try self.layOut(instance), self.handsOf());
    }

    /// The list of every drop-down, opened: it may be longer than the window is.
    fn judgeOpened(self: *Checker, instance: *ui.Instance, report: *ui.screen_rules.Report, at: usize, spoken: usize) error{OutOfMemory}!void {
        const view = &instance.view;
        for (instance.world.entitiesWith(components.Dropdown)) |entity| {
            const nodes = try self.layOut(instance);
            const spot = for (nodes) |*node| {
                if (node.entity == entity and node.kind == .dropdown and node.focusable) break ui.view.Spot{ .entity = entity, .row = node.row };
            } else continue;
            view.popup = .{ .owner = spot, .lit = 0 };
            view.touch();
            defer {
                view.closePopup();
                view.touch();
            }
            try report.judge(&self.lookOf(instance, try self.layOut(instance), at, spoken));
        }
    }

    // --- the way out ----------------------------------------------------------------

    fn judgeWayOut(self: *Checker, instance: *ui.Instance, report: *ui.screen_rules.Report, look: *const ui.screen_rules.Look, name: []const u8, path: []const u8, has_stop: bool) api.Error!void {
        if (leadsAway(self.runner, instance)) return;
        // Back leaves the pause screen, and a menu that another menu opened.
        if (components.screens_mod.find(&self.runner.world)) |listed| if (std.mem.eql(u8, listed.getPauseScreen(), name)) return;
        if (try self.isNamedElsewhere(name, path)) return;
        const fix = try std.fmt.allocPrint(self.arena, "a Button with \"reactions\": [{{\"on\": \"click\", \"do\": \"hide_screen\", \"target\": \"{s}\"}}], or in its Screen \"captures_input\": false", .{name});
        try report.deadEnd(look, if (has_stop)
            "it takes the player's keys, and nothing on it leads away: no hide_screen, load_scene, start_level, leave_level or quit_game, and no script names it"
        else
            "it takes the player's keys and has nothing to press, and no script names it", fix);
    }

    /// Whether a script or another screen names it: a script may take it down, and a menu
    /// that opened it is come back to.
    fn isNamedElsewhere(self: *Checker, name: []const u8, path: []const u8) api.Error!bool {
        const runner = self.runner;
        const quoted = [_][]const u8{
            try std.fmt.allocPrint(self.arena, "\"{s}\"", .{name}),
            try std.fmt.allocPrint(self.arena, "'{s}'", .{name}),
        };
        for ([_]struct { []const u8, []const u8 }{ .{ screen_files.folder, ".json" }, .{ "scripts", ".lua" } }) |place| {
            const files = try scene_files.listFiles(self.arena, &runner.project, place[0], place[1]);
            for (files) |file| {
                if (std.mem.eql(u8, file, path)) continue;
                const text = runner.project.readFile(self.arena, file, max_searched_bytes) catch continue;
                defer self.arena.free(text);
                for (quoted) |words| if (std.mem.indexOf(u8, text, words) != null) return true;
            }
        }
        return false;
    }

    // --- what is said beside the faults ---------------------------------------------

    fn noteLists(self: *Checker, instance: *ui.Instance, name: []const u8) api.Error!void {
        for (instance.world.entitiesWith(components.List)) |entity| {
            const items = instance.world.getComponent(entity, components.List).?.getItems();
            if (items.len == 0) continue;
            if (self.runner.screen_state.tables.find(items)) |set| if (set.rows.items.len != 0) continue;
            try self.note("{s}: {s} shows the table \"{s}\", which had no rows here, so what a row looks like was not looked at", .{ name, instance.world.getName(entity) orelse "a List", items });
        }
    }

    fn note(self: *Checker, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.notes.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    /// In which of the windows and languages; empty for all of them.
    fn whereOf(self: *Checker, fault: *const ui.screen_rules.Fault) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        self.writeWhere(fault, &out.writer) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeWhere(self: *Checker, fault: *const ui.screen_rules.Fault, out: *std.Io.Writer) std.Io.Writer.Error!void {
        // Where a pad gets to is looked at in one language.
        const is_of_words = fault.rule != .pad and fault.rule != .dead_end;
        var count: usize = 0;
        if (is_of_words and @popCount(fault.languages) != self.languages.len) for (self.language_names, 0..) |name, index| {
            if (index > 63 or fault.languages >> @intCast(index) & 1 == 0) continue;
            try out.print("{s}{s}", .{ if (count == 0) "in " else ", ", name });
            count += 1;
        };
        if (fault.rule == .dead_end or @popCount(fault.windows) == self.windows.len) return;
        if (count != 0) try out.writeAll(" ");
        count = 0;
        for (self.windows, 0..) |size, index| {
            if (fault.windows >> @intCast(index) & 1 == 0) continue;
            try out.print("{s}{d}x{d}", .{ if (count == 0) "at " else ", ", size[0], size[1] });
            count += 1;
        }
    }
};

/// The largest file looked through for a name.
const max_searched_bytes: usize = 8 << 20;

/// How many pages the tabs of a screen have; 1 for one without.
fn pageCount(instance: *const ui.Instance) usize {
    var most: usize = 1;
    for (instance.world.entitiesWith(components.Tabs)) |entity| {
        const tabs = instance.world.getComponent(entity, components.Tabs) orelse continue;
        if (tabs.shoulders) most = @max(most, tabs.tab_count);
    }
    return most;
}

/// Whether something on the screen takes it down or leads away from it by itself.
fn leadsAway(runner: *Session, instance: *const ui.Instance) bool {
    const world = &instance.world;
    if (world.entitiesWith(components.SaveSlots).len != 0 or world.entitiesWith(components.LevelSelect).len != 0) return true;
    for (world.entitiesWith(components.SettingsPage)) |entity| if (world.getComponent(entity, components.SettingsPage).?.back_button) return true;
    for (world.entitiesWith(components.Window)) |entity| if (world.getComponent(entity, components.Window).?.closes) return true;
    for (runner.registry.allMetas()) |*meta| {
        const table = meta.rowTable(components.reactions.table_name) orelse continue;
        if (table.stride != @sizeOf(components.Reaction)) continue;
        const store = world.getStore(meta.type_id) orelse continue;
        for (store.entities()) |entity| {
            const ptr = world.getComponentByMeta(entity, meta) orelse continue;
            for (0..field_access.rowCount(ptr, table)) |index| {
                var row: components.Reaction = .{};
                @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(components.Reaction)]);
                switch (row.do) {
                    .load_scene, .load_game, .show_screen, .hide_screen, .toggle_screen, .quit_game, .start_level, .leave_level, .host_game, .join_game, .leave_game => return true,
                    else => {},
                }
            }
        }
    }
    return false;
}

/// The person's own words go to the log, the reason to whoever asked.
fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

// --- the answer ---------------------------------------------------------------------------

fn copied(allocator: Allocator, checker: *const Checker) api.Error!api.ScreenCheck {
    var out = api.ScreenCheck{};
    errdefer free(allocator, out);
    out.screens = try copyWords(allocator, checker.names.items);
    out.sizes = try allocator.dupe([2]u32, checker.windows);
    out.languages = try copyWords(allocator, checker.language_names);
    out.notes = try copyWords(allocator, checker.notes.items);
    const faults = try allocator.alloc(api.ScreenFault, checker.faults.items.len);
    for (faults) |*fault| fault.* = .{};
    out.faults = faults;
    for (faults, checker.faults.items) |*fault, *told| {
        fault.rule = told.rule;
        fault.severity = told.severity;
        fault.others = told.others;
        inline for (copied_fields) |field| @field(fault, field) = try allocator.dupe(u8, @field(told, field));
    }
    return out;
}

const copied_fields = .{ "screen", "file", "widget", "message", "fix", "where" };

fn copyWords(allocator: Allocator, words: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try allocator.alloc([]const u8, words.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |word| allocator.free(word);
        allocator.free(out);
    }
    for (words) |word| {
        out[count] = try allocator.dupe(u8, word);
        count += 1;
    }
    return out;
}

/// Free a `screen_check` result.
pub fn free(allocator: Allocator, result: api.ScreenCheck) void {
    for ([_][]const []const u8{ result.screens, result.languages, result.notes }) |words| {
        for (words) |word| allocator.free(word);
        allocator.free(words);
    }
    allocator.free(result.sizes);
    for (result.faults) |fault| inline for (copied_fields) |field| allocator.free(@field(fault, field));
    allocator.free(result.faults);
}

test {
    _ = @import("screen_check_tests.zig");
    _ = @import("screen_fixes_tests.zig");
}

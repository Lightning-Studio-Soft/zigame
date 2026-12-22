//! Tests of a settings page's lines, values and focus (`settings_page.zig`),
//! with no session: a map and a player's settings in, widgets out.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const page_mod = @import("../components/settings_page.zig");
const action_map = @import("../runtime/action_map.zig");
const control_rows = @import("../runtime/control_rows.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const settings_page = @import("settings_page.zig");
const stack = @import("stack.zig");

const Page = page_mod.Page;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A screen's world with one page on it, and the facts of one player.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    world: world_mod.World,
    page: settings_page.Entity,
    map: action_map.ActionMap,
    rows: []control_rows.Row,
    player: player_settings.Player = .{},
    machine: player_options.Values = .{},
    focus: settings_page.Entity = settings_page.null_entity,

    fn init(input: []const u8, shape: components.SettingsPage) !Rig {
        var world = world_mod.World.init(allocator);
        errdefer world.deinit();
        const page = try world.createNamedEntity("Page");
        try world.setComponent(page, components.SettingsPage, shape);
        try settings_page.build(&world);
        var map = try action_map.fromManifestJson(allocator, input);
        errdefer map.deinit();
        const rows = try control_rows.build(allocator, &map);
        return .{ .arena = .init(allocator), .world = world, .page = page, .map = map, .rows = rows };
    }

    fn deinit(self: *Rig) void {
        self.arena.deinit();
        self.player.deinit(allocator);
        allocator.free(self.rows);
        self.map.deinit();
        self.world.deinit();
    }

    fn facts(self: *Rig) settings_page.Facts {
        return .{ .map = &self.map, .theirs = &self.map, .rows = self.rows, .settings = &self.player, .machine = &self.machine };
    }

    fn fill(self: *Rig, known: *const settings_page.Facts) !void {
        try settings_page.fill(self.arena.allocator(), &self.world, self.page, known, &self.focus);
    }

    fn widget(self: *Rig) *components.SettingsPage {
        return self.world.getComponentMut(self.page, components.SettingsPage).?;
    }

    /// Choose one of its widgets, as a key does.
    fn press(self: *Rig, known: *const settings_page.Facts, button: settings_page.Entity) !void {
        self.focus = button;
        var frame: stack.Input = .{ .accept = true };
        try expect(try settings_page.input(self.arena.allocator(), &self.world, self.page, known, &.{}, &self.focus, &frame, .{}) == null);
        try self.fill(known);
    }

    fn lines(self: *Rig, known: *const settings_page.Facts) ![]settings_page.Line {
        return settings_page.linesOf(self.arena.allocator(), self.widget(), known);
    }
};

const plain =
    \\{ "input": { "jump": { "keys": ["Space"] }, "run": { "keys": ["Left Shift"] } } }
;

/// Something in it hears of every option there is.
const everything =
    \\{ "input": { "jump": { "keys": ["Space"] }, "run": { "keys": ["Left Shift"] },
    \\  "dash": { "keys": ["Q"], "trigger": "double_tap" },
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] },
    \\  "LookX": { "kind": "axis", "axes": ["MouseDX", "rightx"] }, "LookY": { "kind": "axis", "axes": ["MouseDY", "righty"] } } }
;

test "what nothing in the game hears of is on no page, and a page with nothing on it is not there" {
    const Case = struct { input: []const u8, looking: bool, there: []const player_options.Option, missing: []const player_options.Option };
    const cases = [_]Case{
        // Keys alone, nothing kept down.
        .{
            .input = "{\"input\": {\"jump\": {\"keys\": [\"Space\"]}}}",
            .looking = false,
            .there = &.{ .one_hand, .game_speed, .pad_rumble, .text_size },
            .missing = &.{ .look_mouse, .look_stick, .look_invert_x, .look_invert_y, .gyro_aim, .sticks_dead_zone, .sticks_swapped, .hold_once, .hold_timing },
        },
        // It walks with a stick and looks up and down with the mouse alone.
        .{
            .input = "{\"input\": {\"run\": {\"keys\": [\"Left Shift\"]}, \"dash\": {\"keys\": [\"Q\"], \"trigger\": \"double_tap\"}, \"Horizontal\": {\"kind\": \"axis\", \"axes\": [\"leftx\"]}, \"LookY\": {\"kind\": \"axis\", \"axes\": [\"MouseDY\"]}}}",
            .looking = true,
            .there = &.{ .look_mouse, .look_invert_y, .gyro_aim, .sticks_dead_zone, .sticks_swapped, .hold_once, .hold_timing },
            .missing = &.{ .look_stick, .look_invert_x },
        },
        .{ .input = everything, .looking = true, .there = std.enums.values(player_options.Option), .missing = &.{} },
    };
    for (cases) |case| {
        var rig = try Rig.init(case.input, .{});
        defer rig.deinit();
        var known = rig.facts();
        known.touch = true;
        var buffer: [page_mod.page_count]Page = undefined;
        const pages = settings_page.pagesOf(rig.widget(), &known, &buffer);
        try expectEqual(case.looking, std.mem.indexOfScalar(Page, pages, .looking) != null);
        var listed: std.EnumSet(player_options.Option) = .empty;
        for (pages) |page| {
            rig.widget().page = page;
            for (try rig.lines(&known)) |line| if (line == .option) listed.insert(line.option);
        }
        for (case.there) |option| {
            errdefer std.debug.print("{s} is missing\n", .{option.info().name});
            try expect(listed.contains(option));
        }
        for (case.missing) |option| {
            errdefer std.debug.print("{s} is there\n", .{option.info().name});
            try expect(!listed.contains(option));
        }
    }
}

test "every option is on one page, and each page lists what is its own" {
    var rig = try Rig.init(everything, .{});
    defer rig.deinit();
    var known = rig.facts();
    known.touch = true;
    var seen: usize = 0;
    for (std.enums.values(Page)) |page| {
        rig.widget().page = page;
        for (try rig.lines(&known)) |line| switch (line) {
            .option => |option| {
                try expectEqual(settings_page.groupOf(page).?, option.info().group);
                seen += 1;
            },
            .control => try expect(settings_page.deviceOf(page) != null),
            .once => try expectEqual(Page.timing, page),
            .player => return error.TestUnexpectedResult,
            .heading => {},
        };
    }
    try expectEqual(player_options.table.len, seen);
}

test "the touch page is only where a screen can be touched, and whose settings only where several play" {
    var rig = try Rig.init(plain, .{});
    defer rig.deinit();
    var known = rig.facts();
    var buffer: [page_mod.page_count]Page = undefined;
    try expect(std.mem.indexOfScalar(Page, settings_page.pagesOf(rig.widget(), &known, &buffer), .touch) == null);
    known.touch = true;
    try expect(std.mem.indexOfScalar(Page, settings_page.pagesOf(rig.widget(), &known, &buffer), .touch) != null);
    known.players = 2;
    rig.widget().page = .timing;
    try expect((try rig.lines(&known))[0] == .player);
    // The picture is one for everybody.
    rig.widget().page = .seeing;
    try expect((try rig.lines(&known))[0] != .player);
}

test "the subtitles are on the page of a game that has some, and reading aloud on every one" {
    var rig = try Rig.init(plain, .{});
    defer rig.deinit();
    rig.widget().page = .hearing;
    var known = rig.facts();
    try expectEqual(@as(usize, 6), (try rig.lines(&known)).len);
    known.subtitled = false;
    const left = try rig.lines(&known);
    try expectEqual(@as(usize, 1), left.len);
    try expectEqual(player_options.Option.read_aloud, left[0].option);
}

test "a value is on one of its steps wherever the pointer is, and a choice goes round" {
    try expectEqual(@as(f32, 0.3), settings_page.valueAt(.shake, 0.3049));
    try expectEqual(@as(f32, 0), settings_page.valueAt(.shake, -4));
    try expectEqual(@as(f32, 5), settings_page.valueAt(.look_mouse, 1));
    try expectEqual(@as(f32, 1.1), settings_page.valueStepped(.look_mouse, 1, 1));
    try expectEqual(@as(f32, 5), settings_page.valueStepped(.look_mouse, 5, 1));
    try expectEqual(@as(f32, 0), settings_page.valueStepped(.subtitles, 1, 1));
    const last: f32 = @floatFromInt(player_options.Option.colors.info().kind.choice.len - 1);
    try expectEqual(last, settings_page.valueStepped(.colors, 0, -1));
    try expectEqual(@as(f32, 0), settings_page.valueStepped(.colors, last, 1));
}

test "the two buttons move the list to either end, however few rows are in view" {
    for ([_]u8{ 1, 2, 4 }) |rows| {
        var rig = try Rig.init(plain, .{ .rows = rows });
        defer rig.deinit();
        const known = rig.facts();
        try rig.fill(&known);
        settings_page.open(rig.widget(), .seeing, rig.focus);
        try rig.fill(&known);
        const buttons = rig.widget().widgets;
        const count = (try rig.lines(&known)).len;
        try expect(count > 4);
        for (0..count) |_| try rig.press(&known, buttons.down);
        try expectEqual(count - rows, rig.widget().top);
        for (0..count) |_| try rig.press(&known, buttons.up);
        try expectEqual(@as(u16, 0), rig.widget().top);
        // One line of what was in view stays, to go on reading from.
        try rig.press(&known, buttons.down);
        try expectEqual(@min(count - rows, @max(1, rows - 1)), rig.widget().top);
    }
}

test "the first time the focus is on the first line, and it stays on its line when the list moves" {
    var rig = try Rig.init(plain, .{ .rows = 4 });
    defer rig.deinit();
    const known = rig.facts();
    try rig.fill(&known);
    const row = &rig.widget().widgets.rows[0];
    try expectEqual(row.first, rig.focus);
    // Every widget is called after the page, the last made as the first.
    try expectEqualStrings("Page.tab.keyboard", rig.world.getName(rig.widget().widgets.tabs[0]).?);
    try expectEqualStrings("Page.row4.value", rig.world.getName(rig.widget().widgets.rows[3].value).?);
    try expectEqualStrings("Page.answer4", rig.world.getName(rig.widget().widgets.answers[3]).?);
    // The help line has all of its row until there is a list to move.
    const hint = rig.widget().widgets.hint;
    try expectEqual(@as(f32, 100), rig.world.getComponent(hint, components.Text).?.size[0]);
    // Another page: its first line, wherever the focus was.
    settings_page.open(rig.widget(), .seeing, rig.focus);
    try rig.fill(&known);
    try expectEqual(@as(f32, 86), rig.world.getComponent(hint, components.Text).?.size[0]);
    try expectEqual(row.value, rig.focus);
    try expectEqualStrings("Text and icons", rig.world.getComponent(row.name, components.Text).?.getText());
    // Far down: the line is in view, on the last row.
    rig.widget().line = 5;
    rig.focus = settings_page.null_entity;
    try rig.fill(&known);
    // There are only five; the last one.
    try expectEqual(@as(u16, 4), rig.widget().line);
    try expectEqual(@as(u16, 1), rig.widget().top);
    try expectEqual(rig.widget().widgets.rows[3].value, rig.focus);
}

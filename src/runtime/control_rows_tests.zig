//! Tests of the controls page's rows, clashes and changes (`control_rows.zig`).
const std = @import("std");
const action_map = @import("action_map.zig");
const control_rows = @import("control_rows.zig");
const player_options = @import("player_options.zig");
const player_settings = @import("player_settings.zig");

const ActionMap = action_map.ActionMap;
const Device = player_settings.Device;
const Player = player_settings.Player;
const Row = control_rows.Row;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game's map, its rows, and a player who changes them.
const Page = struct {
    base: ActionMap,
    rows: []Row,
    player: Player = .{},

    fn init(manifest: []const u8) !Page {
        var base = try action_map.fromManifestJson(allocator, manifest);
        errdefer base.deinit();
        return .{ .base = base, .rows = try control_rows.build(allocator, &base) };
    }

    fn deinit(self: *Page) void {
        self.player.deinit(allocator);
        allocator.free(self.rows);
        self.base.deinit();
    }

    /// The row a page calls `label`.
    fn row(self: *const Page, label: []const u8) !usize {
        for (self.rows, 0..) |*candidate, index| {
            var buffer: [64]u8 = undefined;
            if (std.mem.eql(u8, control_rows.labelOf(&self.base, candidate, .{}, &buffer), label)) return index;
        }
        std.debug.print("no row called \"{s}\"\n", .{label});
        return error.NoSuchRow;
    }

    fn set(self: *Page, label: []const u8, device: Device, slot: usize, name: ?[]const u8, way: control_rows.Way) !void {
        const binding = if (name) |given| player_settings.readInput(device, given).? else null;
        try control_rows.assign(allocator, &self.base, &self.player, self.rows, try self.row(label), device, slot, binding, way);
    }

    /// What `label` has on `device`, a space between two.
    fn say(self: *Page, label: []const u8, device: Device, buffer: []u8) ![]const u8 {
        var map = try player_settings.effective(allocator, &self.base, &self.player);
        defer map.deinit();
        const list = control_rows.inputs(&map, &self.rows[try self.row(label)], device);
        var writer: std.Io.Writer = .fixed(buffer);
        for (list.slice(), 0..) |*binding, index| {
            var text: [48]u8 = undefined;
            try writer.print("{s}{s}", .{ if (index == 0) "" else " | ", player_settings.inputText(binding, &text) });
        }
        return writer.buffered();
    }

    fn expectHas(self: *Page, label: []const u8, device: Device, wanted: []const u8) !void {
        var buffer: [256]u8 = undefined;
        try expectEqualStrings(wanted, try self.say(label, device, &buffer));
    }

    /// Who has `name`, were `label` to take it: a row's label, an action's
    /// name in brackets, or "" for nobody.
    fn who(self: *Page, label: []const u8, device: Device, name: []const u8, buffer: []u8) ![]const u8 {
        var map = try player_settings.effective(allocator, &self.base, &self.player);
        defer map.deinit();
        const binding = player_settings.readInput(device, name).?;
        const clash = control_rows.clashOf(&self.base, &map, self.rows, try self.row(label), device, &binding) orelse return "";
        if (clash.row) |index| {
            var text: [64]u8 = undefined;
            return std.fmt.bufPrint(buffer, "{s}", .{control_rows.labelOf(&self.base, &self.rows[index], .{}, &text)});
        }
        return std.fmt.bufPrint(buffer, "[{s}]", .{self.base.slice()[clash.action].getName()});
    }

    fn expectClash(self: *Page, label: []const u8, device: Device, name: []const u8, wanted: []const u8) !void {
        var buffer: [96]u8 = undefined;
        try expectEqualStrings(wanted, try self.who(label, device, name, &buffer));
    }

    fn clashCount(self: *Page) !usize {
        var map = try player_settings.effective(allocator, &self.base, &self.player);
        defer map.deinit();
        var out: [16]control_rows.Found = undefined;
        return control_rows.clashes(&self.base, &map, self.rows, &out);
    }
};

test "control_rows: the map every game starts with is seven rows a person knows" {
    var page = try Page.init("{}");
    defer page.deinit();
    var buffer: [64]u8 = undefined;
    const wanted = [_][]const u8{ "Left", "Right", "Up", "Down", "Jump", "Fire", "Interact" };
    try expectEqual(wanted.len, page.rows.len);
    for (wanted, page.rows) |label, *row| try expectEqualStrings(label, control_rows.labelOf(&page.base, row, .{}, &buffer));
    try page.expectHas("Left", .keyboard, "A | Left");
    try page.expectHas("Left", .pad, "dpleft");
    try page.expectHas("Fire", .keyboard, "Left Ctrl | Mouse1");
    try page.expectHas("Fire", .pad, "west | righttrigger");
    try expectEqual(@as(usize, 0), try page.clashCount());
}

test "control_rows: a game that names its controls has rows for those alone, and another name for one follows it" {
    var page = try Page.init(
        \\{"input": {"controls": ["Horizontal", "jump"]}}
    );
    defer page.deinit();
    var buffer: [64]u8 = undefined;
    const wanted = [_][]const u8{ "Left", "Right", "Jump" };
    try expectEqual(wanted.len, page.rows.len);
    for (wanted, page.rows) |label, *row| try expectEqualStrings(label, control_rows.labelOf(&page.base, row, .{}, &buffer));
    // A key of what is no control of theirs is free to take.
    try page.set("Jump", .keyboard, 0, "E", .swap);
    try expectEqual(@as(usize, 0), try page.clashCount());
    // `left`, which the list leaves out, is Horizontal's other name.
    try page.set("Left", .keyboard, 0, "Q", .swap);
    var map = try player_settings.effective(allocator, &page.base, &page.player);
    defer map.deinit();
    var snapshot: @import("../scripting/input.zig").InputSnapshot = .{};
    try snapshot.setKey("Q", true);
    map.apply(&snapshot);
    try expectEqual(@as(f32, -1), snapshot.axis("Horizontal"));
    try expect(snapshot.actionDown("left"));
}

test "control_rows: a row is called by what the player has of it" {
    var page = try Page.init(
        \\{"input": {
        \\  "debug_west": {"keys": ["A"], "player": false},
        \\  "Horizontal": {"kind": "axis", "keys": ["D"], "negative_keys": ["A"]},
        \\  "debug_fly": {"keys": ["F9"], "player": false}
        \\}}
    );
    defer page.deinit();
    var buffer: [64]u8 = undefined;
    try expectEqual(@as(usize, 2), page.rows.len);
    for ([_][]const u8{ "Left", "Right" }, page.rows) |label, *row| try expectEqualStrings(label, control_rows.labelOf(&page.base, row, .{}, &buffer));
}

test "control_rows: one row changes the axis and the action it stands for" {
    var page = try Page.init("{}");
    defer page.deinit();
    try page.set("Left", .keyboard, 0, "Q", .swap);
    try page.expectHas("Left", .keyboard, "Q | Left");
    var map = try player_settings.effective(allocator, &page.base, &page.player);
    defer map.deinit();
    var snapshot: @import("../scripting/input.zig").InputSnapshot = .{};
    try snapshot.setKey("Q", true);
    map.apply(&snapshot);
    try expectEqual(@as(f32, -1), snapshot.axis("Horizontal"));
    try expect(snapshot.actionDown("left"));
    try expect(control_rows.isChanged(&page.base, &page.player, &page.rows[try page.row("Left")], .keyboard));
    try expect(!control_rows.isChanged(&page.base, &page.player, &page.rows[try page.row("Left")], .pad));
    control_rows.reset(&page.base, &page.player, &page.rows[try page.row("Left")], null);
    try expect(page.player.untouched());
}

test "control_rows: two slots a device, set, moved and cleared" {
    var page = try Page.init("{\"input\": {\"jump\": {\"keys\": [\"Space\"]}, \"map\": {\"keys\": [\"M\", \"Tab\", \"F1\"]}}}");
    defer page.deinit();
    try page.set("Jump", .keyboard, 1, "J", .swap);
    try page.expectHas("Jump", .keyboard, "Space | J");
    // The input of the second slot, asked for in the first, moves there.
    try page.set("Jump", .keyboard, 0, "J", .swap);
    try page.expectHas("Jump", .keyboard, "J");
    try page.set("Jump", .keyboard, 1, "K", .swap);
    try page.set("Jump", .keyboard, 1, "J", .swap);
    try page.expectHas("Jump", .keyboard, "J");
    try page.set("Jump", .keyboard, 0, null, .swap);
    try page.expectHas("Jump", .keyboard, "");
    // A slot that was empty takes the first place.
    try page.set("Jump", .keyboard, 1, "Space", .swap);
    try expect(page.player.untouched());
    // The second slot stands for all the rest.
    try page.set("Map", .keyboard, 0, "N", .swap);
    try page.expectHas("Map", .keyboard, "N | Tab | F1");
    try page.set("Map", .keyboard, 1, "B", .swap);
    try page.expectHas("Map", .keyboard, "N | B");
    // A device the project gave it nothing on is the player's to give.
    try page.set("Map", .pad, 0, "north", .swap);
    try page.expectHas("Map", .pad, "north");
}

test "control_rows: a key somebody has is told, and swapped, taken or shared" {
    var page = try Page.init("{}");
    defer page.deinit();
    try page.expectClash("Jump", .keyboard, "E", "Interact");
    try page.expectClash("Jump", .keyboard, "K", "");
    try page.set("Jump", .keyboard, 0, "E", .swap);
    try page.expectHas("Jump", .keyboard, "E");
    try page.expectHas("Interact", .keyboard, "Space");
    try expectEqual(@as(usize, 0), try page.clashCount());

    try page.set("Fire", .keyboard, 0, "Space", .take);
    try page.expectHas("Fire", .keyboard, "Space | Mouse1");
    try page.expectHas("Interact", .keyboard, "");

    try page.set("Up", .keyboard, 1, "E", .both);
    try page.expectHas("Up", .keyboard, "W | E");
    try page.expectHas("Jump", .keyboard, "E");
    try expectEqual(@as(usize, 1), try page.clashCount());
    // A button the row gives up goes to the second slot of the other, in its place.
    try page.set("Jump", .pad, 0, "righttrigger", .swap);
    try page.expectHas("Jump", .pad, "righttrigger");
    try page.expectHas("Fire", .pad, "west | south");
}

test "control_rows: actions of contexts apart, a tap beside a hold and the author's own sharing are no clash" {
    var page = try Page.init(
        \\{"input": {
        \\  "contexts": [{"name": "on_foot", "on": true}, {"name": "driving", "priority": 1}, {"name": "shop", "menus": true}],
        \\  "jump": {"keys": ["Space"], "contexts": ["on_foot"]},
        \\  "horn": {"keys": ["H"], "contexts": ["driving"]},
        \\  "buy": {"keys": ["B"], "contexts": ["shop"]},
        \\  "map": {"keys": ["M"]},
        \\  "use": {"keys": ["E"], "trigger": "tap"},
        \\  "drop": {"keys": ["G"], "trigger": "hold"},
        \\  "climb": {"keys": ["W", "Up"]}, "peek": {"keys": ["W"]}
        \\}}
    );
    defer page.deinit();
    try page.expectClash("Horn", .keyboard, "Space", "");
    try page.expectClash("Buy", .keyboard, "M", "");
    try page.expectClash("Horn", .keyboard, "M", "Map");
    try page.expectClash("Drop", .keyboard, "E", "");
    try page.expectClash("Map", .keyboard, "E", "Use");
    try page.expectClash("Peek", .keyboard, "Up", "");
    try page.expectClash("Map", .keyboard, "Up", "Climb");
    // A chord has its press to itself.
    try page.expectClash("Map", .keyboard, "Left Ctrl+E", "");
    try expectEqual(@as(usize, 0), try page.clashCount());
}

test "control_rows: the stick that walks and the menu's button are said, and have no swap" {
    var page = try Page.init("{}");
    defer page.deinit();
    try page.expectClash("Interact", .pad, "-lefty", "[Vertical]");
    try page.expectClash("Interact", .pad, "start", "[pause]");
    // Where it walks it is nobody else's.
    try page.expectClash("Up", .pad, "-lefty", "");
    try page.expectClash("Down", .pad, "lefty", "");
    try page.expectClash("Left", .pad, "-lefty", "[Vertical]");
    const interact = &page.rows[try page.row("Interact")];
    const Refusal = control_rows.Refusal;
    try expectEqual(@as(?Refusal, .menu), control_rows.refusal(&page.base, interact, &player_settings.readInput(.keyboard, "Escape").?));
    try expectEqual(@as(?Refusal, .menu), control_rows.refusal(&page.base, interact, &player_settings.readInput(.pad, "start").?));
    try expectEqual(@as(?Refusal, .system), control_rows.refusal(&page.base, interact, &player_settings.readInput(.keyboard, "Left GUI").?));
    try expectEqual(@as(?Refusal, null), control_rows.refusal(&page.base, interact, &player_settings.readInput(.keyboard, "Return").?));
    // `Left` is half of the walking axis too: a stick would push it both ways.
    try expectEqual(@as(?Refusal, .stick), control_rows.refusal(&page.base, &page.rows[try page.row("Left")], &player_settings.readInput(.pad, "-lefty").?));
    try expectEqual(@as(?Refusal, null), control_rows.refusal(&page.base, interact, &player_settings.readInput(.pad, "-lefty").?));
}

test "control_rows: with the sticks swapped, the stick a player picks is the one they get" {
    var page = try Page.init(
        \\{"input": {"jump": {"buttons": ["south"]}, "sprint": {"buttons": ["leftstick"]}}}
    );
    defer page.deinit();
    page.player.options.set(.sticks_swapped, 1);
    // The game's own click changes sides with the sticks; a picked one stays.
    try page.expectHas("Sprint", .pad, "rightstick");
    try page.set("Jump", .pad, 0, "leftstick", .take);
    try page.expectHas("Jump", .pad, "leftstick");
    try page.expectHas("Sprint", .pad, "rightstick");
    // One the game has on that very row is no less picked.
    try page.set("Sprint", .pad, 0, "leftstick", .both);
    try page.expectHas("Sprint", .pad, "leftstick");
    page.player.options.set(.sticks_swapped, 0);
    try page.expectHas("Sprint", .pad, "leftstick");
    try page.expectHas("Jump", .pad, "leftstick");
    page.player.options.set(.sticks_swapped, 1);
    try page.expectHas("Sprint", .pad, "leftstick");
    // The game's own again, by a reset or by hand, changes sides again.
    try page.set("Sprint", .pad, 0, "rightstick", .both);
    try expect(page.player.changeOf("sprint") == null);
    page.player.options.set(.sticks_swapped, 0);
    try page.expectHas("Sprint", .pad, "leftstick");
}

test "control_rows: a project's own jump on the stick is its own business" {
    var page = try Page.init(
        \\{"input": {"Vertical": {"kind": "axis", "axes": ["-lefty"]}, "jump": {"buttons": ["south"], "axes": ["-lefty"], "dead_zone": 0.5}}}
    );
    defer page.deinit();
    try expectEqual(@as(usize, 1), page.rows.len);
    try expectEqual(@as(usize, 0), try page.clashCount());
}

test "control_rows: a label is the author's, by both ends of an axis, else the name in words" {
    var page = try Page.init(
        \\{"input": {
        \\  "keyboard_hands": ["p1_", "p2_"],
        \\  "Horizontal": {"kind": "axis", "keys": ["D"], "negative_keys": ["A"], "label": "Step left / Step right"},
        \\  "Throttle": {"kind": "axis", "keys": ["W"], "negative_keys": ["S"]},
        \\  "Zoom": {"kind": "axis", "keys": ["F1"], "negative_keys": ["F2"]},
        \\  "use_item": {"keys": ["E"]}, "fireBig": {"keys": ["Q"]},
        \\  "roll": {"keys": ["R"], "label": "@controls.roll"},
        \\  "p1_light": {"keys": ["F"]}, "debug_fly": {"keys": ["F9"], "player": false},
        \\  "dive": {"keys": ["F3"], "label": "Dive"},
        \\  "Lean": {"kind": "axis", "keys": ["F4"], "negative_keys": ["F5"]}
        \\}}
    );
    defer page.deinit();
    const Game = struct {
        fn lookup(_: ?*const anyopaque, key: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, key, "controls.roll")) return "Roulade";
            if (std.mem.eql(u8, key, "controls.brake")) return "Freiner";
            // An action's own line: over its label, and for both ends.
            if (std.mem.eql(u8, key, "controls.dive")) return "Plonger";
            if (std.mem.eql(u8, key, "controls.Lean")) return "Pencher à gauche / Pencher à droite";
            return null;
        }
    };
    const wanted = [_][]const u8{ "Step left", "Step right", "Accelerate", "Freiner", "Zoom −", "Zoom +", "Use item", "Fire big", "Roulade", "Light (Left hand)", "Plonger", "Pencher à gauche", "Pencher à droite" };
    try expectEqual(wanted.len, page.rows.len);
    for (wanted, page.rows) |label, *row| {
        var buffer: [64]u8 = undefined;
        try expectEqualStrings(label, control_rows.labelOf(&page.base, row, .{ .lookup = Game.lookup }, &buffer));
    }
}

test "control_rows: player two's keys at the same keyboard are called player two's" {
    var page = try Page.init(
        \\{"input": {"jump": {"keys": ["Space"]}, "p2_jump": {"keys": ["Return"]}, "p2_throw_far": {"keys": ["J"]},
        \\  "p2_Turn": {"kind": "axis", "keys": ["K"], "negative_keys": ["L"]}, "p9_x": {"keys": ["F1"]}}}
    );
    defer page.deinit();
    const French = struct {
        fn lookup(_: ?*const anyopaque, key: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, key, "settings.player")) "Joueur" else null;
        }
    };
    const english = [_][]const u8{ "Jump", "Jump (Player 2)", "Throw far (Player 2)", "Turn (Player 2) −", "Turn (Player 2) +", "P9 x" };
    try expectEqual(english.len, page.rows.len);
    var buffer: [64]u8 = undefined;
    for (english, page.rows) |label, *row| try expectEqualStrings(label, control_rows.labelOf(&page.base, row, .{}, &buffer));
    try expectEqualStrings("Jump (Joueur 2)", control_rows.labelOf(&page.base, &page.rows[1], .{ .lookup = French.lookup }, &buffer));
}

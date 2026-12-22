//! Tests of what a player changed for themselves (`player_settings.zig`).
const std = @import("std");
const action_map = @import("action_map.zig");
const input = @import("../scripting/input.zig");
const player_options = @import("player_options.zig");
const player_settings = @import("player_settings.zig");

const ActionMap = action_map.ActionMap;
const Inputs = player_settings.Inputs;
const Player = player_settings.Player;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A list of keys, or of a controller's buttons.
fn inputs(device: player_settings.Device, names: []const []const u8) Inputs {
    var list: Inputs = .{};
    for (names) |name| list.add(player_settings.readInput(device, name).?);
    return list;
}

fn has(map: *const ActionMap, action: []const u8, name: []const u8) bool {
    for (map.find(action).?.slice()) |*binding| if (std.ascii.eqlIgnoreCase(binding.getName(), name)) return true;
    return false;
}

test "player_settings: a player's key is behind the action and the project's own is gone" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    const jump = base.find("jump").?;
    try player.setInputs(allocator, jump, .keyboard, &inputs(.keyboard, &.{ "J", "Mouse2" }));
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();

    var snapshot: input.InputSnapshot = .{};
    try snapshot.setKey("Space", true);
    map.apply(&snapshot);
    try expect(!snapshot.actionDown("jump"));
    try snapshot.setKey("Space", false);
    try snapshot.setKey("Mouse2", true);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("jump"));
    // The controller's button was not touched.
    try expect(has(&map, "jump", "south"));
    // And the project's map is as it was.
    try expect(has(&base, "jump", "Space"));
}

test "player_settings: every action keeps its place, its name and its kind" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    player.options.set(.sticks_swapped, 1);
    player.options.set(.hold_once, 1);
    for (base.slice()) |*action| {
        try player.setInputs(allocator, action, .keyboard, &inputs(.keyboard, &.{"K"}));
        try player.setInputs(allocator, action, .pad, &inputs(.pad, &.{"north"}));
    }
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    try expectEqual(base.count, map.count);
    for (base.slice(), map.slice()) |*own, *theirs| {
        try expectEqualStrings(own.getName(), theirs.getName());
        try expectEqual(own.kind, theirs.kind);
        // A menu's own actions are nobody's to change: with them on one key
        // there would be no way back.
        if (action_map.isMenuAction(own.getName())) try expect(own.binding_count == theirs.binding_count and !has(&map, own.getName(), "K"));
    }
}

test "player_settings: the two ends of an axis are changed apart, and the stick stays" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    const walk = base.find("Horizontal").?;
    try player.setInputs(allocator, walk, .negative_keyboard, &inputs(.keyboard, &.{"Q"}));
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    var snapshot: input.InputSnapshot = .{};
    try snapshot.setKey("Q", true);
    map.apply(&snapshot);
    try expectEqual(@as(f32, -1), snapshot.axis("Horizontal"));
    try snapshot.setKey("Q", false);
    try snapshot.setKey("D", true);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 1), snapshot.axis("Horizontal"));
    try snapshot.setKey("D", false);
    try snapshot.setKey("A", true);
    try snapshot.setAxis("leftx", -1);
    map.apply(&snapshot);
    try expectEqual(@as(f32, -1), snapshot.axis("Horizontal"));
    try expect(!has(&map, "Horizontal", "A"));
}

test "player_settings: a pedal is a button, and half a stick only for an action that is down or up" {
    var base = try action_map.fromManifestJson(allocator,
        \\{"input": {"Throttle": {"kind": "axis", "axes": ["righttrigger", "-lefttrigger"]},
        \\           "horn": {"buttons": ["north"]}}}
    );
    defer base.deinit();
    const throttle = base.find("Throttle").?;
    try expectEqual(@as(u8, 1), player_settings.inputsOf(throttle, .pad).count);
    try expectEqualStrings("lefttrigger", player_settings.inputsOf(throttle, .negative_pad).items[0].getName());
    var player: Player = .{};
    defer player.deinit(allocator);
    try player.setInputs(allocator, throttle, .pad, &inputs(.pad, &.{ "south", "-lefty" }));
    try player.setInputs(allocator, base.find("horn").?, .pad, &inputs(.pad, &.{"-righty"}));
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    var snapshot: input.InputSnapshot = .{};
    try snapshot.setKey("south", true);
    try snapshot.setAxis("righty", -1);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 1), snapshot.axis("Throttle"));
    try expect(snapshot.actionDown("horn"));
    // Half a stick would have pushed the axis both ways: left out.
    try expect(!has(&map, "Throttle", "lefty"));
    try snapshot.setAxis("lefttrigger", 1);
    try snapshot.setKey("south", false);
    map.apply(&snapshot);
    try expectEqual(@as(f32, -1), snapshot.axis("Throttle"));
}

test "player_settings: the project's own keys again are no change at all" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    const jump = base.find("jump").?;
    try player.setInputs(allocator, jump, .keyboard, &inputs(.keyboard, &.{"J"}));
    try expect(!player.untouched());
    try player.setInputs(allocator, jump, .keyboard, &inputs(.keyboard, &.{"space"}));
    try expect(player.untouched());
    // Forgetting one device leaves the other's.
    try player.setInputs(allocator, jump, .keyboard, &.{});
    try player.setInputs(allocator, jump, .pad, &inputs(.pad, &.{"west"}));
    player.forget("jump", .keyboard);
    try expect(player.changeOf("jump").?.list(.pad) != null and player.changeOf("jump").?.list(.keyboard) == null);
    try player.setOnce(allocator, "fire", true);
    player.forgetAll(.pad);
    try expectEqual(@as(usize, 1), player.changes.items.len);
    player.forgetAll(null);
    try expect(player.untouched());
}

test "player_settings: speed, reversed looking and a worn stick are in the map" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    player.options.set(.look_mouse, 2);
    player.options.set(.look_stick, 0.5);
    player.options.set(.look_invert_y, 1);
    player.options.set(.sticks_dead_zone, 0.4);
    player.options.set(.hold_timing, 2);
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    try expectEqual(@as(f32, 2), map.timing);
    var snapshot: input.InputSnapshot = .{};
    try snapshot.setAxis("mousedx", 0.25);
    try snapshot.setAxis("mousedy", -0.25);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 0.5), snapshot.axis("LookX"));
    try expectEqual(@as(f32, -0.5), snapshot.axis("LookY"));
    try snapshot.setAxis("mousedx", 0);
    try snapshot.setAxis("mousedy", 0);
    try snapshot.setAxis("rightx", 1);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 0.5), snapshot.axis("LookX"));
    // A stick that rests at 0.3 is at rest.
    try snapshot.setAxis("rightx", 0.3);
    try snapshot.setAxis("leftx", 0.3);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 0), snapshot.axis("LookX"));
    try expectEqual(@as(f32, 0), snapshot.axis("Horizontal"));
}

test "player_settings: a file that nests without end is no file of ours" {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"zigame_player_settings\": 1, \"more\": ");
    try text.writer.splatByteAll('[', 300);
    try text.writer.splatByteAll(']', 300);
    try text.writer.writeAll("}");
    try std.testing.expectError(error.Malformed, player_settings.parse(allocator, text.written()));
}

test "player_settings: with the sticks swapped the right one walks" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    player.options.set(.sticks_swapped, 1);
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    var snapshot: input.InputSnapshot = .{};
    try snapshot.setAxis("rightx", 1);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 1), snapshot.axis("Horizontal"));
    try expectEqual(@as(f32, 0), snapshot.axis("LookX"));
    // A menu is walked with the stick it always was.
    try expect(!snapshot.actionDown("ui_right"));
}

test "player_settings: press instead of holding reaches what is held, and one action's own word wins" {
    var base = try action_map.fromManifestJson(allocator,
        \\{"input": {"sprint": {"keys": ["Left Shift"]}, "jump": {"keys": ["Space"]},
        \\           "lean": {"keys": ["Q"], "held": true}, "run_away": {"keys": ["R"], "held": false}}}
    );
    defer base.deinit();
    var player: Player = .{};
    defer player.deinit(allocator);
    player.options.set(.hold_once, 1);
    {
        var map = try player_settings.effective(allocator, &base, &player);
        defer map.deinit();
        try expect(map.find("sprint").?.toggled and map.find("lean").?.toggled);
        // A jump pressed twice would jump once.
        try expect(!map.find("jump").?.toggled and !map.find("run_away").?.toggled);
        try expect(map.remembers());
    }
    try player.setOnce(allocator, "sprint", false);
    try player.setOnce(allocator, "jump", true);
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    try expect(!map.find("sprint").?.toggled and map.find("jump").?.toggled);
}

test "player_settings: the file is the same through text, two players in it" {
    var book: player_settings.Book = .{};
    defer book.deinit(allocator);
    const base = action_map.builtin();
    const one = &book.players[0];
    const three = &book.players[2];
    try one.setInputs(allocator, base.find("jump").?, .keyboard, &inputs(.keyboard, &.{ "Left Ctrl+J", "Mouse2" }));
    try one.setInputs(allocator, base.find("fire").?, .pad, &inputs(.pad, &.{ "-lefty", "righttrigger", "west" }));
    try one.setInputs(allocator, base.find("interact").?, .keyboard, &.{});
    try one.setOnce(allocator, "sprint", true);
    one.options.set(.look_mouse, 1.3);
    one.options.set(.colors, 2);
    one.options.set(.subtitles, 0);
    three.options.set(.pad_rumble, 0);
    const text = try player_settings.write(allocator, &book);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"look.mouse\": 1.3") != null);
    try expect(std.mem.indexOf(u8, text, "\"colors\": \"deutan\"") != null);
    try expect(std.mem.indexOf(u8, text, "\"-lefty\"") != null);
    var again = try player_settings.parse(allocator, text);
    defer again.deinit(allocator);
    const second = try player_settings.write(allocator, &again);
    defer allocator.free(second);
    try expectEqualStrings(text, second);
    try expectEqual(@as(u8, 0), again.players[0].changeOf("interact").?.list(.keyboard).?.count);
    try expect(again.players[1].untouched() and !again.players[2].untouched());
}

test "player_settings: a file edited by hand keeps every line that can be a setting" {
    var book = try player_settings.parse(allocator,
        \\{"zigame_player_settings": 1, "players": [
        \\  {"controls": {"jump": {"keyboard": ["J", 4, "", "Q"], "pad": ["nose", "west"], "once": "yes"},
        \\                "fire": 12, "later": {"keyboard": ["F9"]}, "empty": {}},
        \\   "options": {"shake": "a lot", "look.mouse": 99, "colors": "tritan", "from.tomorrow": 1}},
        \\  7]}
    );
    defer book.deinit(allocator);
    const one = &book.players[0];
    const jump = one.changeOf("jump").?;
    try expectEqual(@as(u8, 2), jump.list(.keyboard).?.count);
    try expectEqual(@as(u8, 1), jump.list(.pad).?.count);
    try expectEqual(@as(?bool, null), jump.once);
    try expect(one.changeOf("fire") == null and one.changeOf("empty") == null and one.changeOf("later") != null);
    try expect(one.options.isDefault(.shake));
    try expectEqual(@as(f32, 5), one.options.get(.look_mouse));
    try expectEqualStrings("tritan", one.options.word(.colors));
    for ([_][]const u8{ "", "[]", "{}", "{\"zigame_player_settings\": 1, \"players\": 3}", "not json" }) |wrong| {
        try std.testing.expectError(error.Malformed, player_settings.parse(allocator, wrong));
    }
}

test "player_settings: a map of more actions than fit in place is changed as well, and freed" {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"input\": {");
    for (0..100) |index| try text.writer.print("{s}\"act{d}\": {{\"keys\": [\"F1\"]}}", .{ if (index == 0) "" else ",", index });
    try text.writer.writeAll("}}");
    var base = try action_map.fromManifestJson(allocator, text.written());
    defer base.deinit();
    var player: Player = .{};
    defer player.deinit(allocator);
    try player.setInputs(allocator, base.find("act90").?, .keyboard, &inputs(.keyboard, &.{"F2"}));
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    try expect(has(&map, "act90", "F2") and has(&base, "act90", "F1"));
}

test "player_settings: turning the controller looks around, always or while aiming, on top of the stick" {
    var base = try action_map.fromManifestJson(allocator,
        \\{ "input": {
        \\  "LookX": { "kind": "axis", "axes": ["rightx", "mousedx"], "dead_zone": 0.2 },
        \\  "LookY": { "kind": "axis", "axes": ["-righty"], "invert": true },
        \\  "aim": { "axes": ["lefttrigger"], "mouse": ["right"] },
        \\  "Horizontal": { "kind": "axis", "axes": ["leftx"] }
        \\} }
    );
    defer base.deinit();
    var player: Player = .{};
    defer player.deinit(allocator);
    try expect(!base.hasMotion() and !player.changesMap());
    player.options.set(.gyro_aim, player_options.parseValue(.gyro_aim, "always").?);
    player.options.set(.gyro_speed, 2);
    try expect(player.changesMap());
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    try expect(map.hasMotion() and !has(&map, "Horizontal", "gyrox"));

    var snapshot: input.InputSnapshot = .{};
    try snapshot.setAxis("gyrox", 0.1);
    try snapshot.setAxis("gyroy", -0.05);
    map.apply(&snapshot);
    // Twice as fast as the hands, and no dead zone.
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), snapshot.axis("LookX"), 1e-6);
    // `righty` down is `LookY` down here, turned round twice; so is the tilt.
    try std.testing.expectApproxEqAbs(@as(f32, -0.1), snapshot.axis("LookY"), 1e-6);
    // With the stick all the way over it takes a little off, or nothing more.
    try snapshot.setAxis("rightx", -1);
    map.apply(&snapshot);
    try std.testing.expectApproxEqAbs(@as(f32, -0.8), snapshot.axis("LookX"), 1e-6);
    try snapshot.setAxis("rightx", 0);

    // A view that is reversed is reversed for the stick, not for the hands.
    player.options.set(.look_invert_y, 1);
    player.options.set(.gyro_aim, player_options.parseValue(.gyro_aim, "aiming").?);
    var aiming = try player_settings.effective(allocator, &base, &player);
    defer aiming.deinit();
    aiming.apply(&snapshot);
    try expectEqual(@as(f32, 0), snapshot.axis("LookX"));
    try snapshot.setAxis("lefttrigger", 1);
    // The aim is down as it is applied, and counts from the next frame at the latest.
    aiming.apply(&snapshot);
    aiming.apply(&snapshot);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), snapshot.axis("LookX"), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.1), snapshot.axis("LookY"), 1e-6);
    try snapshot.setAxis("righty", 1);
    aiming.apply(&snapshot);
    try expect(snapshot.axis("LookY") < 0);
}

test "player_settings: a game with nothing to aim with aims while the left trigger is held" {
    const base = action_map.builtin();
    var player: Player = .{};
    defer player.deinit(allocator);
    player.options.set(.gyro_aim, player_options.parseValue(.gyro_aim, "aiming").?);
    var map = try player_settings.effective(allocator, &base, &player);
    defer map.deinit();
    var snapshot: input.InputSnapshot = .{};
    try snapshot.setAxis("gyrox", 0.5);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 0), snapshot.axis("LookX"));
    try snapshot.setAxis("lefttrigger", 0.8);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 0.5), snapshot.axis("LookX"));
}

test "player_settings: an option is of use where a control of the player's hears it" {
    var whole = action_map.builtin();
    try expect(player_settings.ofUse(&whole, .look_mouse));
    var side = try action_map.fromManifestJson(allocator, "{\"input\": {\"controls\": [\"Horizontal\", \"jump\"]}}");
    defer side.deinit();
    for ([_]player_options.Option{ .look_mouse, .look_invert_y, .gyro_aim }) |option| try expect(!player_settings.ofUse(&side, option));
    try expect(player_settings.ofUse(&side, .sticks_dead_zone));
    try expect(player_settings.ofUse(&side, .text_size));
}

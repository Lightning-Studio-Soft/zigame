//! Tests for the actions that remember (`runtime/action_memory.zig`): taps,
//! holds, chords, combos and the contexts, a stepped frame at a time.
const std = @import("std");
const action_map = @import("action_map.zig");
const action_memory = @import("action_memory.zig");
const input = @import("../scripting/input.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// One player: a map, what it holds and what its actions remember.
const Player = struct {
    map: action_map.ActionMap,
    memory: action_memory.Memory = .{},
    snapshot: input.InputSnapshot = .{},
    contexts: u16 = 0,
    menu: bool = false,
    /// A frame ran since the keys were last changed.
    ran: bool = false,

    fn init(comptime inputs: []const u8) !Player {
        var player = Player{ .map = try action_map.fromManifestJson(allocator, "{\"input\":{" ++ inputs ++ "}}") };
        for (player.map.slice()) |*action| try expect(!action.trouble.any());
        try expect(player.map.remembers());
        player.contexts = player.map.contexts.starting();
        return player;
    }

    fn deinit(self: *Player) void {
        self.memory.deinit();
        self.map.deinit();
    }

    /// As the session does it: a frame ends, then the host's keys come, then
    /// the map is applied.
    fn endFrame(self: *Player) void {
        if (self.ran) self.snapshot.endFrame();
        self.ran = false;
    }

    fn key(self: *Player, name: []const u8, down: bool) !void {
        self.endFrame();
        try self.snapshot.setKey(name, down);
    }

    fn frame(self: *Player) void {
        self.endFrame();
        self.memory.apply(allocator, &self.map, &self.snapshot, self.contexts, self.menu);
        self.ran = true;
    }

    /// `count` frames of `keys` held and nothing else that was: a letter for
    /// each frame `action` was down, a dot for each it was up.
    fn run(self: *Player, keys: []const []const u8, count: usize, action: []const u8, out: []u8) ![]const u8 {
        self.endFrame();
        for (self.snapshot.keys[0..self.snapshot.key_count]) |*state| state.down = false;
        for (keys) |name| try self.key(name, true);
        for (0..count) |index| {
            self.frame();
            out[index] = if (self.snapshot.actionDown(action)) 'D' else '.';
        }
        return out[0..count];
    }
};

/// `frames` more frames of `keys` held, and then what `action` is doing.
fn expectTold(player: *Player, keys: []const []const u8, frames: usize, action: []const u8, wanted: []const u8) !void {
    var ran: [256]u8 = undefined;
    _ = try player.run(keys, frames, action, &ran);
    const index = for (player.map.slice(), 0..) |*row, place| {
        if (std.mem.eql(u8, row.getName(), action)) break place;
    } else return error.NoSuchAction;
    var told: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&told);
    try player.memory.tell(&player.map, index, &player.snapshot, &writer);
    try std.testing.expectEqualStrings(wanted, writer.buffered());
}

fn expectRun(player: *Player, keys: []const []const u8, action: []const u8, wanted: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(wanted, try player.run(keys, wanted.len, action, &buffer));
}

test "a tap and a hold on one button with one time are never both and never neither" {
    // 0.1 s is 6 frames.
    var player = try Player.init(
        \\"dodge":{"keys":["X"],"trigger":"tap","seconds":0.1},"sprint":{"keys":["X"],"trigger":"hold","seconds":0.1}
    );
    defer player.deinit();
    for (1..14) |held| {
        var tapped = false;
        var sprinted = false;
        try player.key("X", true);
        for (0..held) |_| {
            player.frame();
            tapped = tapped or player.snapshot.actionDown("dodge");
            sprinted = sprinted or player.snapshot.actionDown("sprint");
        }
        try expect(!tapped);
        try player.key("X", false);
        player.frame();
        try expectEqual(held <= 6, player.snapshot.actionPressed("dodge"));
        try expectEqual(held > 6, sprinted);
        try expect(!player.snapshot.actionDown("sprint"));
        player.frame();
        try expect(!player.snapshot.actionDown("dodge"));
    }
}

test "a hold is down from its time until the button is let go" {
    var player = try Player.init(
        \\"charge":{"keys":["X"],"trigger":"hold","seconds":0.05}
    );
    defer player.deinit();
    try expectRun(&player, &.{"X"}, "charge", "...DDDD");
    try expectRun(&player, &.{}, "charge", "..");
    try expectRun(&player, &.{"X"}, "charge", "...D");
}

test "a double tap is down from the second press, and two slow ones are two firsts" {
    var player = try Player.init(
        \\"roll":{"keys":["S"],"trigger":"double_tap","seconds":0.1}
    );
    defer player.deinit();
    try expectRun(&player, &.{"S"}, "roll", "..");
    try expectRun(&player, &.{}, "roll", "..");
    try expectRun(&player, &.{"S"}, "roll", "DDD");
    try expectRun(&player, &.{}, "roll", "..");
    // The two are spent: a third is a first again.
    try expectRun(&player, &.{"S"}, "roll", "..");
    try expectRun(&player, &.{}, "roll", "......");
    try expectRun(&player, &.{"S"}, "roll", "..");
    try expectRun(&player, &.{}, "roll", "..");
    try expectRun(&player, &.{"S"}, "roll", "D");
}

test "a repeat presses again and again while it is held, after a wait" {
    var player = try Player.init(
        \\"next":{"keys":["X"],"trigger":"repeat","seconds":0.05,"delay":0.1}
    );
    defer player.deinit();
    try expectRun(&player, &.{"X"}, "next", "D.....D..D..D");
    try expectRun(&player, &.{}, "next", "..");
    try expectRun(&player, &.{"X"}, "next", "D..");
}

test "a toggle is turned on by one press and off by the next, and so is a player's own" {
    var player = try Player.init(
        \\"crouch":{"keys":["C"],"trigger":"toggle"},"aim":{"mouse":["right"],"trigger":"hold","seconds":0.03}
    );
    defer player.deinit();
    try expectRun(&player, &.{"C"}, "crouch", "DD");
    try expectRun(&player, &.{}, "crouch", "DD");
    try expectRun(&player, &.{"C"}, "crouch", "..");
    // A hold the player would rather press once: it stays from the moment it
    // would have begun until it would begin again.
    @constCast(player.map.find("aim").?).toggled = true;
    try expectRun(&player, &.{"Mouse2"}, "aim", "..DD");
    try expectRun(&player, &.{}, "aim", "DD");
    try expectRun(&player, &.{"Mouse2"}, "aim", "DD..");
}

test "what one press keeps down is up behind a menu, whatever is pressed there, and down again when it goes" {
    var player = try Player.init(
        \\"contexts":[{"name":"menu","priority":9,"menus":true}],
        \\"crouch":{"keys":["C"],"trigger":"toggle"},"aim":{"mouse":["right"]},
        \\"legend":{"keys":["L"],"trigger":"toggle","contexts":["menu"]}
    );
    defer player.deinit();
    @constCast(player.map.find("aim").?).toggled = true;
    for ([_][2][]const u8{ .{ "C", "crouch" }, .{ "Mouse2", "aim" } }) |row| {
        const key = [_][]const u8{row[0]};
        const action = row[1];
        errdefer std.debug.print("{s}\n", .{action});
        try expectRun(&player, &key, action, "DD");
        try expectRun(&player, &.{}, action, "DD");
        player.menu = true;
        try expectRun(&player, &.{}, action, "..");
        try expectRun(&player, &key, action, "..");
        // Still held as the menu goes: that press was the menu's.
        player.menu = false;
        try expectRun(&player, &key, action, "DD");
        try expectRun(&player, &.{}, action, "DD");
        // One press turns it off, and it stays off behind a menu too.
        try expectRun(&player, &key, action, "..");
        try expectRun(&player, &.{}, action, "..");
        player.menu = true;
        try expectRun(&player, &key, action, "..");
        player.menu = false;
        try expectRun(&player, &.{}, action, "..");
    }
    // A menu's own answers in it.
    player.menu = true;
    try expectRun(&player, &.{"L"}, "legend", "DD");
    try expectRun(&player, &.{}, "legend", "DD");
    try expectRun(&player, &.{"L"}, "legend", "..");
}

test "a chord is its last key pressed while the others are held, and that key alone is then nothing else" {
    var player = try Player.init(
        \\"back":{"keys":["S"]},"save":{"keys":["Left Ctrl+S"]},"save_as":{"keys":["Left Ctrl+Left Shift+S"]},"crouch":{"keys":["Left Ctrl"]}
    );
    defer player.deinit();
    try expectRun(&player, &.{"S"}, "back", "DD");
    try expectRun(&player, &.{}, "back", ".");
    try expectRun(&player, &.{"Left Ctrl"}, "crouch", "D");
    try expectRun(&player, &.{ "Left Ctrl", "S" }, "save", "DD");
    try expect(!player.snapshot.actionDown("back"));
    try expect(!player.snapshot.actionDown("save_as"));
    // Ctrl let go first: S is still the chord's until it is let go too.
    try expectRun(&player, &.{"S"}, "save", "..");
    try expect(!player.snapshot.actionDown("back"));
    try expectRun(&player, &.{}, "back", ".");
    try expectRun(&player, &.{"S"}, "back", "D");
    // S already down: Ctrl now is only Ctrl, and walking back goes on.
    try expectRun(&player, &.{ "S", "Left Ctrl" }, "save", "..");
    try expect(player.snapshot.actionDown("back"));
    try expectRun(&player, &.{}, "save", ".");
    // The longest wins.
    try expectRun(&player, &.{ "Left Ctrl", "Left Shift" }, "save_as", ".");
    try expectRun(&player, &.{ "Left Ctrl", "Left Shift", "S" }, "save_as", "DD");
    try expect(!player.snapshot.actionDown("save"));
}

test "a pad's chord may hold a trigger, and the keypad's plus is a key" {
    var player = try Player.init(
        \\"swap":{"buttons":["lefttrigger+south"]},"jump":{"buttons":["south"]},"zoom":{"keys":["Keypad +","Left Alt+Keypad +"]}
    );
    defer player.deinit();
    try expectRun(&player, &.{"south"}, "jump", "D");
    try expect(!player.snapshot.actionDown("swap"));
    try expectRun(&player, &.{}, "jump", ".");
    try player.snapshot.setAxis("lefttrigger", 0.9);
    try expectRun(&player, &.{"south"}, "swap", "D");
    try expect(!player.snapshot.actionDown("jump"));
    const zoom = player.map.find("zoom").?.slice();
    try expect(!zoom[0].isChord());
    try std.testing.expectEqualStrings("Keypad +", zoom[1].main());
    try std.testing.expectEqualStrings("Left Alt", zoom[1].held(0));
    try expectRun(&player, &.{"Keypad +"}, "zoom", "D");
}

test "a combo is its actions pressed one after another in time" {
    var player = try Player.init(
        \\"down":{"keys":["S"]},"right":{"keys":["D"]},"fire":{"keys":["F"]},
        \\"fireball":{"combo":["down","right","fire"],"seconds":0.1}
    );
    defer player.deinit();
    try expectRun(&player, &.{"S"}, "fireball", "..");
    try expectRun(&player, &.{ "S", "D" }, "fireball", "..");
    try expectRun(&player, &.{ "D", "F" }, "fireball", "DDD");
    try expectRun(&player, &.{}, "fireball", "..");
    // The last alone is no combo, and neither is one that took too long.
    try expectRun(&player, &.{"F"}, "fireball", "..");
    try expectRun(&player, &.{"S"}, "fireball", "..");
    try expectRun(&player, &.{}, "fireball", "........");
    try expectRun(&player, &.{"D"}, "fireball", "..");
    try expectRun(&player, &.{"F"}, "fireball", "..");
    // Begun again half-way: the first step counts from its last press.
    try expectRun(&player, &.{"S"}, "fireball", "..");
    try expectRun(&player, &.{}, "fireball", "..");
    try expectRun(&player, &.{"S"}, "fireball", "..");
    try expectRun(&player, &.{"D"}, "fireball", "..");
    try expectRun(&player, &.{"F"}, "fireball", "D");
}

test "a combo's step may be two actions at once or an axis pushed one way" {
    var player = try Player.init(
        \\"Horizontal":{"kind":"axis","axes":["leftx"]},"light":{"keys":["J"]},"heavy":{"keys":["K"]},
        \\"grab":{"combo":["-Horizontal","light+heavy"],"seconds":0.2}
    );
    defer player.deinit();
    try player.snapshot.setAxis("leftx", 1);
    try expectRun(&player, &.{}, "grab", "..");
    try expectRun(&player, &.{ "J", "K" }, "grab", "..");
    try player.snapshot.setAxis("leftx", -1);
    try expectRun(&player, &.{}, "grab", "..");
    try expectRun(&player, &.{"J"}, "grab", "..");
    try expectRun(&player, &.{ "J", "K" }, "grab", "D");
}

test "the higher context that is on has the button both want, and gives it back" {
    var player = try Player.init(
        \\"contexts":[{"name":"on_foot","on":true},{"name":"driving","priority":1}],
        \\"jump":{"keys":["Space"],"contexts":["on_foot"]},"crouch":{"keys":["C"],"contexts":["on_foot"]},
        \\"horn":{"keys":["Space"],"contexts":["driving"]},"look":{"keys":["V"]},"ui_accept":{"keys":["Space"]}
    );
    defer player.deinit();
    try expectRun(&player, &.{"Space"}, "jump", "D");
    try expect(!player.snapshot.actionDown("horn"));
    try expectRun(&player, &.{}, "jump", ".");
    player.contexts = 0b11;
    try expectRun(&player, &.{ "Space", "C", "V" }, "horn", "D");
    try expect(!player.snapshot.actionDown("jump"));
    // Nothing above wants C or V, and a menu's own buttons are always its own.
    try expect(player.snapshot.actionDown("crouch"));
    try expect(player.snapshot.actionDown("look"));
    try expect(player.snapshot.actionDown("ui_accept"));
    // Out of the car with Space held: no jump until it is pressed again.
    player.contexts = 0b01;
    try expectRun(&player, &.{"Space"}, "jump", "...");
    try expect(!player.snapshot.actionDown("horn"));
    try expectRun(&player, &.{}, "jump", ".");
    try expectRun(&player, &.{"Space"}, "jump", "D");
}

test "the button that got into the car does not get out of it, and a stick goes on" {
    var player = try Player.init(
        \\"contexts":[{"name":"on_foot","on":true},{"name":"driving","priority":1,"alone":true}],
        \\"enter":{"keys":["E"],"contexts":["on_foot"]},"walk":{"kind":"axis","axes":["leftx"],"contexts":["on_foot"]},
        \\"leave":{"keys":["E"],"contexts":["driving"]},"steer":{"kind":"axis","axes":["leftx"],"keys":["D"],"contexts":["driving"]}
    );
    defer player.deinit();
    try player.snapshot.setAxis("leftx", 1);
    try expectRun(&player, &.{ "E", "D" }, "enter", "D");
    try expectEqual(@as(f32, 1), player.snapshot.axis("walk"));
    player.contexts = 0b10;
    try expectRun(&player, &.{ "E", "D" }, "leave", "...");
    try expect(!player.snapshot.actionDown("enter"));
    try expectEqual(@as(f32, 0), player.snapshot.axis("walk"));
    try expectEqual(@as(f32, 1), player.snapshot.axis("steer"));
    try expectRun(&player, &.{}, "leave", ".");
    try expectRun(&player, &.{"E"}, "leave", "D");
}

test "a menu's context is on while a screen has the input" {
    var player = try Player.init(
        \\"contexts":[{"name":"menu","priority":9,"menus":true}],
        \\"fire":{"keys":["F"]},"next_tab":{"keys":["F"],"contexts":["menu"]}
    );
    defer player.deinit();
    try expectRun(&player, &.{"F"}, "fire", "D");
    try expect(!player.snapshot.actionDown("next_tab"));
    try expectRun(&player, &.{}, "fire", ".");
    player.menu = true;
    try expectRun(&player, &.{"F"}, "next_tab", "D");
    try expect(!player.snapshot.actionDown("fire"));
}

test "a button held through a scene load is still held, and begins no hold, tap or toggle there" {
    var player = try Player.init(
        \\"contexts":[{"name":"on_foot","on":true}],"jump":{"keys":["Space"],"contexts":["on_foot"]},
        \\"charge":{"keys":["X"],"trigger":"hold","seconds":0.05},"skip":{"keys":["X"],"trigger":"tap"},"lamp":{"keys":["X"],"trigger":"toggle"}
    );
    defer player.deinit();
    // The very first frame is a press like any other.
    try expectRun(&player, &.{ "Space", "X" }, "lamp", "DD");
    try expect(player.snapshot.actionDown("jump"));
    player.memory.forget();
    try expectRun(&player, &.{ "Space", "X" }, "charge", ".....");
    try expect(player.snapshot.actionDown("jump"));
    try expect(!player.snapshot.actionDown("lamp"));
    try expectRun(&player, &.{}, "skip", "..");
    try expectRun(&player, &.{"X"}, "charge", "...D");
    try expect(player.snapshot.actionDown("lamp"));
}

test "what a player holds as they change a control is let go before it does anything" {
    const before =
        \\{"input":{"jump":{"keys":["Space"]},"fire":{"axes":["lefttrigger"]},"Horizontal":{"kind":"axis","keys":["D"],"negative_keys":["A"]}}}
    ;
    const after =
        \\{"input":{"jump":{"keys":["K"]},"fire":{"axes":["righttrigger"]},"Horizontal":{"kind":"axis","keys":["J"],"negative_keys":["A"]}}}
    ;
    var player = Player{ .map = try action_map.fromManifestJson(allocator, before) };
    defer player.deinit();
    // A map like any other game's: nothing in it remembers.
    try expect(!player.map.remembers() and !player.memory.holds);
    try player.key("K", true);
    try player.key("J", true);
    try player.snapshot.setAxis("righttrigger", 0.9);
    player.map.apply(&player.snapshot);
    player.ran = true;
    player.map.deinit();
    player.map = try action_map.fromManifestJson(allocator, after);
    player.memory.rebind();
    for (0..3) |_| {
        player.frame();
        try expect(!player.snapshot.actionDown("jump") and !player.snapshot.actionDown("fire"));
        try expectEqual(@as(f32, 0), player.snapshot.axis("Horizontal"));
        try expect(player.memory.holds);
    }
    // Each comes back by itself, as soon as it was let go once.
    try player.key("K", false);
    player.frame();
    try player.key("K", true);
    player.frame();
    try expect(player.snapshot.actionPressed("jump") and !player.snapshot.actionDown("fire"));
    try player.key("J", false);
    try player.snapshot.setAxis("righttrigger", 0);
    player.frame();
    try expect(!player.memory.holds);
    // From here the map does without the memory again.
    player.endFrame();
    try player.snapshot.setAxis("righttrigger", 0.9);
    player.map.apply(&player.snapshot);
    try expect(player.snapshot.actionPressed("fire") and player.snapshot.actionDown("jump"));

    // A key that goes down in the frame of the change is a press.
    player.memory.rebind();
    player.ran = true;
    try player.key("K", false);
    player.frame();
    try player.key("K", true);
    player.memory.rebind();
    player.frame();
    try expect(player.snapshot.actionPressed("jump"));
}

test "a hold of one hand of a split keyboard is the seat's hold, after its time and not before" {
    var player = try Player.init(
        \\"keyboard_hands":[{"prefix":"p1_"},{"prefix":"p2_"}],
        \\"charge":{"buttons":["south"],"trigger":"hold","seconds":0.05},
        \\"p1_charge":{"keys":["F"],"trigger":"hold","seconds":0.05},"p2_charge":{"keys":["J"],"trigger":"hold","seconds":0.05}
    );
    defer player.deinit();
    try player.key("J", true);
    for (0..6) |frame| {
        player.frame();
        // The second hand sits in this seat.
        player.map.applyHand(&player.snapshot, 1, false);
        try expectEqual(frame >= 3, player.snapshot.actionDown("charge"));
        try expect(!player.snapshot.actionDown("p1_charge"));
    }
}

test "slower timing gives every trigger as much longer" {
    var player = try Player.init(
        \\"roll":{"keys":["S"],"trigger":"double_tap","seconds":0.1}
    );
    defer player.deinit();
    try expectRun(&player, &.{"S"}, "roll", ".");
    try expectRun(&player, &.{}, "roll", ".........");
    try expectRun(&player, &.{"S"}, "roll", ".");
    try expectRun(&player, &.{}, "roll", "................");
    player.map.timing = 2;
    try expectRun(&player, &.{"S"}, "roll", ".");
    try expectRun(&player, &.{}, "roll", ".........");
    try expectRun(&player, &.{"S"}, "roll", "D");
}

test "what an action is doing is said in words, and one at rest says nothing" {
    var player = try Player.init(
        \\"contexts":[{"name":"on_foot","on":true},{"name":"driving","priority":1}],
        \\"Horizontal":{"kind":"axis","keys":["D"],"negative_keys":["A"]},
        \\"jump":{"keys":["Space"]},"charge":{"keys":["F"],"trigger":"hold","seconds":0.3},
        \\"dodge":{"keys":["X"],"trigger":"tap","seconds":0.2},"roll":{"keys":["S"],"trigger":"double_tap","seconds":0.3},
        \\"trick":{"combo":["jump","-Horizontal","jump"],"seconds":0.5},
        \\"use":{"keys":["E"],"contexts":["on_foot"]},"horn":{"keys":["E"],"contexts":["driving"]},"wave":{"keys":["V"],"contexts":["driving"]}
    );
    defer player.deinit();
    for ([_][]const u8{ "Horizontal", "jump", "charge", "dodge", "roll", "trick", "use" }) |action| try expectTold(&player, &.{}, 1, action, "");
    try expectTold(&player, &.{ "A", "F" }, 12, "Horizontal", "-1.00");
    try expectTold(&player, &.{"F"}, 3, "charge", "held 0.25 of 0.30 s");
    try expectTold(&player, &.{"F"}, 6, "charge", "down");
    try expectTold(&player, &.{"X"}, 3, "dodge", "pressed; a tap when it is let go within 0.15 s");
    try expectTold(&player, &.{"X"}, 20, "dodge", "held longer than a tap (0.20 s)");
    try expectTold(&player, &.{"S"}, 1, "roll", "one tap, 0.30 s left for the second");
    try expectTold(&player, &.{}, 6, "roll", "one tap, 0.20 s left for the second");
    try expectTold(&player, &.{}, 20, "roll", "");
    try expectTold(&player, &.{"Space"}, 1, "trick", "step 1 of 3 done, 0.50 s left for the next");
    try expectTold(&player, &.{"A"}, 7, "trick", "step 2 of 3 done, 0.40 s left for the next");
    try expectTold(&player, &.{}, 40, "trick", "");
    // Whose button it is, and one held from before it counted.
    try expectTold(&player, &.{"V"}, 1, "wave", "pressed, but none of its contexts is on");
    player.contexts = 0b11;
    try expectTold(&player, &.{"E"}, 1, "use", "pressed, but a higher context has that button");
    player.contexts = 0b01;
    try expectTold(&player, &.{"E"}, 1, "use", "pressed since before it counted: let go first");
}

test "a map of many actions and contexts is divided without comparing each with each" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "{\"input\":{\"contexts\":[{\"name\":\"low\",\"on\":true},{\"name\":\"high\",\"priority\":1,\"on\":true}]");
    for (0..2000) |index| try text.print(allocator, ",\"a{d}\":{{\"keys\":[\"K{d}\"],\"contexts\":[\"{s}\"]}}", .{ index, index / 2, if (index % 2 == 0) "low" else "high" });
    try text.appendSlice(allocator, "}}");
    var map = try action_map.fromManifestJson(allocator, text.items);
    defer map.deinit();
    var memory: action_memory.Memory = .{};
    defer memory.deinit();
    var snapshot = input.InputSnapshot{};
    try snapshot.setKey("K0", true);
    try snapshot.setKey("K2", true);
    memory.apply(allocator, &map, &snapshot, map.contexts.starting(), false);
    try expect(!snapshot.actionDown("a0"));
    try expect(snapshot.actionDown("a1"));
    try expect(!snapshot.actionDown("a4"));
    try expect(snapshot.actionDown("a5"));
}

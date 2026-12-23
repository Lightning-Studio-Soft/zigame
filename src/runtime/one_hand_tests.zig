//! Tests for the whole game in one hand (`runtime/one_hand.zig`): which button
//! of one side does what in each layer, that nothing is out of reach, and the
//! keys either hand is given.
const std = @import("std");
const action_map = @import("action_map.zig");
const action_memory = @import("action_memory.zig");
const one_hand = @import("one_hand.zig");
const scripting_input = @import("../scripting/input.zig");
const player_settings = @import("player_settings.zig");

const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;
const Hand = one_hand.Hand;
const Layer = one_hand.Layer;
const Plan = one_hand.Plan;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Every action that is no menu's with its inputs on one device, a line each;
/// one that has none there is left out.
fn say(map: *const ActionMap, device: player_settings.Device, out: *std.Io.Writer) !void {
    for (map.slice()) |*action| {
        if (action_map.isMenuAction(action.getName()) and !std.mem.eql(u8, action.getName(), "pause")) continue;
        var any = false;
        for (action.slice()) |*binding| {
            const on_pad = switch (binding.source) {
                .button => true,
                .axis => !action_map.isMouseMotion(binding.main()),
                else => false,
            };
            if (on_pad != (device == .pad) or (device == .keyboard and binding.source == .axis)) continue;
            if (!any) try out.print("{s}:", .{action.getName()});
            any = true;
            try out.print(" {s}{s}", .{ if (binding.sign < 0) "-" else "", binding.getName() });
        }
        if (any) try out.writeByte('\n');
    }
}

fn expectPad(base: *const ActionMap, hand: Hand, layer: Layer, wanted: []const u8) !void {
    const plan: Plan = .of(base, hand);
    var map = try base.clone(allocator);
    defer map.deinit();
    one_hand.toPad(&map, &plan, layer);
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try say(&map, .pad, &out);
    try expectEqualStrings(wanted, out.buffered());
}

fn expectKeys(base: *const ActionMap, hand: Hand, player: *const player_settings.Player, wanted: []const u8) !void {
    var map = try base.clone(allocator);
    defer map.deinit();
    one_hand.toKeys(&map, hand, player);
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try say(&map, .keyboard, &out);
    try expectEqualStrings(wanted, out.buffered());
}

test "one_hand: the engine's own controls on either side of a controller, moving first and then looking" {
    const base = &action_map.builtin_map;
    const same =
        \\jump: leftshoulder
        \\fire: dpleft lefttrigger
        \\interact: dpup
        \\pause: back
        \\
    ;
    try expectPad(base, .left, .first,
        \\Horizontal: leftx
        \\Vertical: -lefty
        \\left: -leftx
        \\right: leftx
        \\up: -lefty
        \\down: lefty
        \\
    ++ same);
    try expectPad(base, .left, .second,
        \\LookX: leftx
        \\LookY: -lefty
        \\
    ++ same);
    try expectPad(base, .right, .first,
        \\Horizontal: rightx
        \\Vertical: -righty
        \\left: -rightx
        \\right: rightx
        \\up: -righty
        \\down: righty
        \\jump: rightshoulder
        \\fire: west righttrigger
        \\interact: north
        \\pause: start
        \\
    );
    try expect(Plan.of(base, .left).turns);
}

/// A game that has something on every button, stick and trigger.
const everything =
    \\{ "input": {
    \\  "walk_x": { "kind": "axis", "axes": ["leftx"] }, "walk_y": { "kind": "axis", "axes": ["-lefty"] },
    \\  "look_x": { "kind": "axis", "axes": ["rightx"] }, "look_y": { "kind": "axis", "axes": ["-righty"] },
    \\  "jump": { "buttons": ["south"] }, "roll": { "buttons": ["east"] }, "reload": { "buttons": ["west"] }, "swap": { "buttons": ["north"] },
    \\  "item_up": { "buttons": ["dpup"] }, "item_down": { "buttons": ["dpdown"] }, "item_left": { "buttons": ["dpleft"] }, "item_right": { "buttons": ["dpright"] },
    \\  "lean": { "buttons": ["leftshoulder"] }, "throw": { "buttons": ["rightshoulder"] }, "aim": { "axes": ["lefttrigger"] }, "shoot": { "axes": ["righttrigger"] },
    \\  "sprint": { "buttons": ["leftstick"] }, "kick": { "buttons": ["rightstick"] }, "map": { "buttons": ["back"] },
    \\  "special": { "buttons": ["leftshoulder+south", "paddle1"] }, "zoom": { "buttons": ["leftshoulder+dpup"] },
    \\  "pause": { "buttons": ["start"] }
    \\} }
;

test "one_hand: a game that uses the whole controller has each half in a layer, and its presses of a stick are kept down" {
    var base = try action_map.fromManifestJson(allocator, everything);
    defer base.deinit();
    try expectPad(&base, .left, .first,
        \\walk_x: leftx
        \\walk_y: -lefty
        \\jump: leftshoulder
        \\roll: dpright
        \\reload: dpleft
        \\swap: dpup
        \\throw: dpdown
        \\shoot: lefttrigger
        \\sprint: leftstickhold
        \\special: paddle1
        \\pause: back
        \\
    );
    // A chord of both halves cannot be pressed with one; its other input is.
    try expectPad(&base, .left, .second,
        \\look_x: leftx
        \\look_y: -lefty
        \\item_up: dpup
        \\item_down: dpdown
        \\item_left: dpleft
        \\item_right: dpright
        \\lean: leftshoulder
        \\aim: lefttrigger
        \\kick: leftstickhold
        \\map: back
        \\special: paddle1
        \\zoom: leftshoulder+dpup
        \\
    );
    try expectPad(&base, .right, .second,
        \\look_x: rightx
        \\look_y: -righty
        \\item_up: north
        \\item_down: south
        \\item_left: west
        \\item_right: east
        \\lean: rightshoulder
        \\aim: righttrigger
        \\kick: rightstickhold
        \\map: start
        \\special: paddle1
        \\zoom: rightshoulder+north
        \\
    );
}

test "one_hand: a small game has everything at once, and its stick is pressed as ever" {
    var base = try action_map.fromManifestJson(allocator,
        \\{ "input": {
        \\  "left": { "keys": ["A"], "buttons": ["dpleft"] }, "right": { "keys": ["D"], "buttons": ["dpright"] },
        \\  "jump": { "keys": ["W"], "buttons": ["south"] }, "dash": { "buttons": ["leftshoulder", "leftstick"] }, "aim": { "axes": ["lefttrigger"] }
        \\} }
    );
    defer base.deinit();
    try expect(!Plan.of(&base, .left).turns);
    // Nothing is on the stick, so it walks where the pad's cross did.
    try expectPad(&base, .left, .first,
        \\left: -leftx
        \\right: leftx
        \\jump: leftshoulder
        \\dash: dpdown leftstick
        \\aim: lefttrigger
        \\
    );
}

test "one_hand: what is no control of the player's takes no place, so a game of two controls never turns" {
    var whole = action_map.builtin();
    try expect(Plan.of(&whole, .left).turns);
    var base = try action_map.fromManifestJson(allocator, "{\"input\": {\"controls\": [\"Horizontal\", \"jump\"]}}");
    defer base.deinit();
    try expect(!Plan.of(&base, .left).turns);
    try expectPad(&base, .left, .first,
        \\Horizontal: leftx
        \\left: -leftx
        \\right: leftx
        \\jump: leftshoulder
        \\pause: back
        \\
    );
}

test "one_hand: names for a walk that is on the stick walk with it, and a cross with the game's items does not" {
    var base = try action_map.fromManifestJson(allocator,
        \\{ "input": {
        \\  "move": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] },
        \\  "left": { "keys": ["A"], "buttons": ["dpleft"] },
        \\  "potion": { "keys": ["1"], "buttons": ["dpup"] }
        \\} }
    );
    defer base.deinit();
    try expectPad(&base, .right, .first,
        \\move: rightx
        \\left: -rightx
        \\potion: north
        \\
    );
}

test "one_hand: whatever a game uses is in one layer or the other, and no button does two things it did not" {
    const inputs = [_][]const u8{ "south", "east", "west", "north", "dpup", "dpdown", "dpleft", "dpright", "leftshoulder", "rightshoulder", "lefttrigger", "righttrigger", "leftstick", "rightstick", "back", "leftx", "-lefty", "rightx", "-righty", "paddle2", "misc1" };
    var random: std.Random.DefaultPrng = .init(20);
    for (0..300) |_| {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        try text.writer.writeAll("{ \"input\": { \"pause\": { \"keys\": [\"Escape\"], \"buttons\": [\"start\"] }");
        for (inputs, 0..) |name, index| {
            if (random.random().boolean()) continue;
            const axis = action_map.isKnownAxis(name);
            const analog = axis and std.mem.indexOf(u8, name, "trigger") == null;
            try text.writer.print(", \"act{d}\": {{ {s}\"{s}\": [\"{s}\"] }}", .{ index, if (analog) "\"kind\": \"axis\", " else "", if (axis) "axes" else "buttons", name });
        }
        try text.writer.writeAll(" } }");
        var base = try action_map.fromManifestJson(allocator, text.written());
        defer base.deinit();
        errdefer std.debug.print("{s}\n", .{text.written()});
        for ([_]Hand{ .left, .right }) |hand| {
            const plan: Plan = .of(&base, hand);
            var reached: [action_map.inline_actions]bool = @splat(false);
            for ([_]Layer{ .first, .second }) |layer| {
                if (layer == .second and !plan.turns) continue;
                var map = try base.clone(allocator);
                defer map.deinit();
                one_hand.toPad(&map, &plan, layer);
                for (map.slice(), 0..) |*action, index| {
                    if (std.mem.startsWith(u8, action.getName(), "ui_") or action.binding_count == 0) continue;
                    for (action.slice()) |*binding| if (binding.source != .key) {
                        reached[index] = true;
                    };
                    for (map.slice()[index + 1 ..]) |*other| {
                        if (std.mem.startsWith(u8, other.getName(), "ui_")) continue;
                        for (action.slice()) |*mine| for (other.slice()) |*theirs| {
                            if (mine.source != .key) try expect(!player_settings.sameInput(mine, theirs));
                        };
                    }
                }
            }
            for (base.slice(), 0..) |*action, index| {
                if (std.mem.startsWith(u8, action.getName(), "ui_")) continue;
                errdefer std.debug.print("{t}: {s} is out of reach\n", .{ hand, action.getName() });
                try expect(reached[index]);
            }
        }
    }
}

test "one_hand: a page shows what is pressed, and what is pressed on it is what it shows" {
    var base = try action_map.fromManifestJson(allocator, everything);
    defer base.deinit();
    for ([_]Hand{ .left, .right }) |hand| {
        const plan: Plan = .of(&base, hand);
        for ([_][]const u8{ "south", "east", "west", "north", "rightshoulder" }) |name| {
            const image = plan.imageOf(&Binding.init(.button, name, 1).?);
            try expect(!image.turned);
            try expectEqualStrings(name, plan.originOf(&image.binding).getName());
        }
        const shoulder = plan.imageOf(&Binding.init(.button, "leftshoulder", 1).?);
        try expect(shoulder.turned);
        try expectEqualStrings(if (hand == .left) "leftshoulder" else "rightshoulder", shoulder.binding.getName());
        const trigger = plan.imageOf(&Binding.init(.axis, "righttrigger", 1).?);
        try expectEqual(action_map.Source.axis, trigger.binding.source);
        try expectEqualStrings("righttrigger", plan.originOf(&trigger.binding).getName());
        // The cross of a game that walks with the stick is its items.
        try expect(plan.imageOf(&Binding.init(.button, "dpup", 1).?).turned);
        // Keys and paddles are nobody's side.
        try expectEqualStrings("K", plan.imageOf(&Binding.init(.key, "K", 1).?).binding.getName());
        try expectEqualStrings("paddle1", plan.originOf(&Binding.init(.button, "paddle1", 1).?).getName());
    }
    const plan: Plan = .of(&base, .left);
    try expectEqualStrings("south", plan.originOf(&Binding.init(.button, "leftshoulder", 1).?).getName());
    try expectEqualStrings("east", plan.originOf(&Binding.init(.button, "east", 1).?).getName());
    try expectEqualStrings("leftstick", plan.stick());
}

test "one_hand: a menu is walked, pressed and left with the same hand" {
    var map = try action_map.builtin_map.clone(allocator);
    defer map.deinit();
    one_hand.toPad(&map, &.of(&action_map.builtin_map, .left), .first);
    try expectEqualStrings("leftshoulder", player_settings.inputsOf(map.find("ui_accept").?, .pad).items[0].getName());
    try expectEqualStrings("lefttrigger", player_settings.inputsOf(map.find("ui_back").?, .pad).items[0].getName());
    var other = try action_map.builtin_map.clone(allocator);
    defer other.deinit();
    one_hand.toPad(&other, &.of(&action_map.builtin_map, .right), .second);
    const up = player_settings.inputsOf(other.find("ui_up").?, .pad);
    try expectEqualStrings("righty", up.items[0].getName());
    try expectEqual(@as(i8, -1), up.items[0].sign);
    // What anybody else presses still works.
    try expect(up.has(&Binding.init(.button, "dpup", 1).?));
}

test "one_hand: every key is under the hand, the rest where they were, and a player's own list is theirs" {
    var player: player_settings.Player = .{};
    defer player.deinit(allocator);
    const base = &action_map.builtin_map;
    try expectKeys(base, .right, &player,
        \\Horizontal: -Left Right D -A
        \\Vertical: -Down Up W -S
        \\LookX: -J L
        \\LookY: -K I
        \\left: Left A
        \\right: Right D
        \\up: Up W
        \\down: Down S
        \\jump: Space
        \\fire: Right Ctrl Left Ctrl Mouse1
        \\interact: Right Shift E
        \\pause: Backspace Escape
        \\
    );
    try expectKeys(base, .left, &player,
        \\Horizontal: -A D Right -Left
        \\Vertical: -S W Up -Down
        \\LookX: -F H
        \\LookY: -G T
        \\left: A Left
        \\right: D Right
        \\up: W Up
        \\down: S Down
        \\jump: Space
        \\fire: Left Ctrl Mouse1
        \\interact: E
        \\pause: Escape
        \\
    );
    var theirs: player_settings.Inputs = .{};
    theirs.add(Binding.init(.key, "Q", 1).?);
    try player.setInputs(allocator, base.find("interact").?, .keyboard, &theirs);
    var own = try player_settings.effective(allocator, base, &player);
    defer own.deinit();
    one_hand.toKeys(&own, .right, &player);
    try expectEqualStrings("Q", player_settings.inputsOf(own.find("interact").?, .keyboard).items[0].getName());
    try expectEqual(@as(u8, 1), player_settings.inputsOf(own.find("interact").?, .keyboard).count);
}

test "one_hand: a tap of the stick turns, a long press is the game's, and slower timing gives more time" {
    var stick: one_hand.Stick = .{};
    for (0..15) |_| try expect(!stick.step(true, true, 1));
    try expect(!stick.isHeld(1));
    try expect(stick.step(false, true, 1));
    try expectEqual(Layer.second, stick.layer);
    for (0..16) |_| try expect(!stick.step(true, true, 1));
    try expect(stick.isHeld(1));
    try expect(!stick.step(false, true, 1));
    try expectEqual(Layer.second, stick.layer);
    try expect(!stick.isHeld(1));
    for (0..30) |_| try expect(!stick.step(true, true, 2));
    try expect(!stick.isHeld(2));
    try expect(stick.step(false, true, 2));
    try expectEqual(Layer.first, stick.layer);
    // A menu has the input: its stick is only a stick.
    _ = stick.step(true, false, 1);
    try expect(!stick.step(false, false, 1));
    try expectEqual(Layer.first, stick.layer);
}

/// One player with one hand, a frame at a time, as the session does it
/// (`player_ops.turnHand`, `input_ops.applyMap`).
const Handed = struct {
    plan: Plan,
    layers: [2]ActionMap,
    stick: one_hand.Stick = .{},
    memory: action_memory.Memory = .{},
    snapshot: scripting_input.InputSnapshot = .{},

    fn init(base: *const ActionMap, hand: Hand) !Handed {
        const plan: Plan = .of(base, hand);
        var layers: [2]ActionMap = .{ try base.clone(allocator), try base.clone(allocator) };
        one_hand.toPad(&layers[0], &plan, .first);
        one_hand.toPad(&layers[1], &plan, .second);
        return .{ .plan = plan, .layers = layers };
    }

    fn deinit(self: *Handed) void {
        self.memory.deinit();
        for (&self.layers) |*layer| layer.deinit();
    }

    fn map(self: *Handed) *const ActionMap {
        return &self.layers[@backingInt(self.stick.layer)];
    }

    /// Frames with `button` held, a trigger or a stick pushed; "" is nothing.
    fn run(self: *Handed, button: []const u8, frames: usize) !void {
        for (0..frames) |_| {
            self.snapshot.endFrame();
            for ([_][]const u8{ "leftstick", "leftshoulder", "dpright" }) |name| try self.snapshot.setKey(name, std.mem.eql(u8, name, button));
            try self.snapshot.setAxis("lefttrigger", if (std.mem.eql(u8, "lefttrigger", button)) 1 else 0);
            const before = self.map();
            if (self.stick.step(self.snapshot.isDown(self.plan.stick()), true, 1)) self.memory.turn(allocator, before, self.map(), &self.snapshot, true);
            self.memory.apply(allocator, self.map(), &self.snapshot, 0, false);
        }
    }
};

test "one_hand: what one press turned on goes on over a turn, and the next press of it, back there, turns it off" {
    var base = try action_map.fromManifestJson(allocator,
        \\{"input":{"look":{"kind":"axis","axes":["rightx"]},"jump":{"buttons":["south"]},"aim":{"axes":["lefttrigger"]},"fire":{"axes":["righttrigger"]},
        \\ "use":{"buttons":["east"]},"out":{"buttons":["west"]},"save":{"buttons":["north"]},"ess":{"buttons":["rightshoulder"]},"back":{"buttons":["start"]}}}
    );
    defer base.deinit();
    @constCast(base.find("aim").?).toggled = true;
    var handed = try Handed.init(&base, .left);
    defer handed.deinit();
    const Step = struct { turn: bool, pull: bool, aims: bool, layer: Layer };
    for ([_]Step{
        .{ .turn = true, .pull = true, .aims = true, .layer = .second },
        .{ .turn = false, .pull = false, .aims = true, .layer = .second },
        .{ .turn = true, .pull = false, .aims = true, .layer = .first },
        .{ .turn = false, .pull = false, .aims = true, .layer = .first },
        .{ .turn = true, .pull = true, .aims = false, .layer = .second },
        .{ .turn = false, .pull = false, .aims = false, .layer = .second },
    }, 0..) |step, number| {
        errdefer std.debug.print("step {d}\n", .{number});
        if (step.turn) try handed.run("leftstick", 3);
        try handed.run("", 2);
        if (step.pull) try handed.run("lefttrigger", 3);
        try handed.run("", 3);
        try expectEqual(step.aims, handed.snapshot.actionDown("aim"));
        try expectEqual(step.layer, handed.stick.layer);
    }
}

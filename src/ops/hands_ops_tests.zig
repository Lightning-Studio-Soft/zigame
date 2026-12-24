//! Windows over a running game: whose press is it (`hands_ops.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const input_frame_mod = @import("../net/input_frame.zig");
const kit_mod = @import("screen_test_kit.zig");

const Kit = kit_mod.Kit;
const gameScene = kit_mod.gameScene;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game that counts what reaches it.
const scene = gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/count.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"shots\"},{\"name\":\"firing\"},{\"name\":\"jumps\"},{\"name\":\"walked\"},{\"name\":\"turned\"},{\"name\":\"used\"},{\"name\":\"worn\"}]}",
);
const count_lua =
    \\local function add(name, amount) zigame.vars.set(name, zigame.vars.get(name) + amount) end
    \\function on_update(self, dt)
    \\  if zigame.input.pressed("fire") then add("shots", 1) end
    \\  if zigame.input.down("Mouse1") then add("firing", 1) end
    \\  if zigame.input.pressed("jump") then add("jumps", 1) end
    \\  if zigame.input.axis("Vertical") ~= 0 then add("walked", 1) end
    \\  add("turned", zigame.input.mouse_wheel())
    \\end
;

/// A window of 400 by 300 with its top left corner at `at`: two buttons, 100 px each
/// and one under the other, and words that stand alone beside it.
fn window(comptime name: []const u8, comptime at: []const u8, comptime interactive: []const u8, comptime layer: []const u8) []const u8 {
    const adds = "\"reactions\":[{\"on\":\"click\",\"do\":\"add_to_variable\",\"target\":\"";
    return "{\"zigame_scene\":1,\"entities\":[" ++
        "{\"id\":0,\"name\":\"" ++ name ++ "\",\"components\":{\"Screen\":{\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"" ++ interactive ++ "\",\"layer\":\"" ++ layer ++ "\"}}}," ++
        "{\"id\":1,\"name\":\"Box\",\"parent\":0,\"components\":{\"Panel\":{\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[" ++ at ++ "],\"size\":[400,300],\"padding\":0,\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}," ++
        "{\"id\":2,\"name\":\"Use\",\"parent\":1,\"components\":{\"Button\":{\"label\":\"Use\",\"anchor\":\"top\",\"pivot\":\"top\",\"size\":[200,100]," ++ adds ++ "used\",\"value\":\"1\"}]}}}," ++
        "{\"id\":3,\"name\":\"Wear\",\"parent\":1,\"components\":{\"Button\":{\"label\":\"Wear\",\"anchor\":\"bottom\",\"pivot\":\"bottom\",\"size\":[200,100]," ++ adds ++ "worn\",\"value\":\"1\"}]}}}," ++
        "{\"id\":4,\"name\":\"Hint\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"Drag to move\",\"anchor\":\"top_left\",\"pivot\":\"top_left\",\"offset\":[900,100],\"size\":[300,60],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}}]}";
}

const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;

const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/count.lua", .text = count_lua },
    .{ .path = "ui/pause.json", .text = pause_json },
    .{ .path = "ui/bag.json", .text = window("Bag", "100,100", "pointer", "window") },
    .{ .path = "ui/map.json", .text = window("Map", "300,200", "pointer", "window") },
    .{ .path = "ui/pack.json", .text = window("Pack", "100,100", "focus", "window") },
    .{ .path = "ui/bar.json", .text = window("Bar", "100,100", "pointer", "hud") },
};

fn count(kit: *Kit, name: []const u8) f64 {
    const table = components.variables_mod.tableConst(&kit.session.world) orelse return -1;
    return if (table.get(name)) |found| found.number else -1;
}

fn click(kit: *Kit, x: f32, y: f32) !void {
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = x, .y = y }, 3);
}

test "ops.hands: a click on a window over the running game is not also a shot" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    try click(&kit, 300, 150);
    try expectEqual(@as(f64, 1), count(&kit, "used"));
    try expectEqual(@as(f64, 0), count(&kit, "shots"));
    // On the box between its buttons: nobody's shot either.
    try click(&kit, 300, 250);
    try expectEqual(@as(f64, 0), count(&kit, "shots"));
    // Beside it, and on words that stand alone, the game has the mouse.
    try click(&kit, 700, 700);
    try expectEqual(@as(f64, 1), count(&kit, "shots"));
    try click(&kit, 1000, 130);
    try expectEqual(@as(f64, 2), count(&kit, "shots"));
    try expectEqual(@as(f64, 1), count(&kit, "used"));
}

test "ops.hands: a press belongs to where it began until it is let go" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    // Firing, and the aim passes over the window: it goes on, and presses nothing there.
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .x = 700, .y = 700, .phase = .hold });
    try kit.step(5);
    try kit.inject(.{ .kind = .mouse_move, .x = 300, .y = 150 });
    try kit.step(5);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release });
    try kit.step(3);
    try expectEqual(@as(f64, 10), count(&kit, "firing"));
    try expectEqual(@as(f64, 0), count(&kit, "used"));

    // Begun on the window and let go outside: never a shot.
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .x = 300, .y = 250, .phase = .hold });
    try kit.step(3);
    try kit.inject(.{ .kind = .mouse_move, .x = 700, .y = 700 });
    try kit.step(5);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release });
    try kit.step(3);
    try expectEqual(@as(f64, 10), count(&kit, "firing"));
    try expectEqual(@as(f64, 1), count(&kit, "shots"));
}

test "ops.hands: the wheel turns the camera's distance, and over a window it does not" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    for ([_][3]f32{ .{ 700, 700, 1 }, .{ 300, 250, 1 } }) |case| {
        try kit.inject(.{ .kind = .mouse_move, .x = case[0], .y = case[1] });
        try kit.step(1);
        try kit.inject(.{ .kind = .gamepad_axis, .name = "MouseWheel", .value = case[2] });
        try kit.step(1);
        try kit.inject(.{ .kind = .gamepad_axis, .name = "MouseWheel", .value = 0 });
        try kit.step(1);
    }
    try expectEqual(@as(f64, 1), count(&kit, "turned"));
}

test "ops.hands: Escape closes the windows one by one, then pauses" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bar");
    try kit.show("bag");
    try kit.show("map");
    try kit.step(2);
    // The map lies over half of the bag, which is pressed where it shows: it is the
    // front one now, and goes first.
    try click(&kit, 150, 150);
    try expectEqualStrings("map", kit.session.screens.shown()[1].name());
    try expectEqualStrings("bag", kit.session.screens.shown()[2].name());
    const escape = @TypeOf(kit).tap;
    try escape(&kit, .{ .kind = .key, .name = "Escape" }, 3);
    try expect(!kit.shown("bag") and kit.shown("map") and !kit.shown("pause"));
    try escape(&kit, .{ .kind = .key, .name = "Escape" }, 3);
    try expect(!kit.shown("map") and !kit.shown("pause"));
    // What stays on the glass is no window: the game pauses.
    try escape(&kit, .{ .kind = .key, .name = "Escape" }, 3);
    try expect(kit.shown("bar") and kit.shown("pause"));
}

test "ops.hands: a pad walks a window that has the focus, and the sticks still walk the player" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    // The A that opened it is still down: no press on what comes up under it.
    try kit.inject(.{ .kind = .gamepad_button, .name = "south", .phase = .hold });
    try kit.step(2);
    try kit.show("pack");
    try kit.step(5);
    try expectEqualStrings("Use", kit.focus("pack"));
    try kit.inject(.{ .kind = .gamepad_button, .name = "south", .phase = .release });
    try kit.step(2);
    try expectEqual(@as(f64, 0), count(&kit, "used"));
    try expectEqual(@as(f64, 1), count(&kit, "jumps"));

    const walked = count(&kit, "walked");
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 3);
    try expectEqualStrings("Wear", kit.focus("pack"));
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 3);
    try expectEqual(@as(f64, 1), count(&kit, "worn"));
    try expectEqual(@as(f64, 1), count(&kit, "jumps"));
    try expectEqual(walked, count(&kit, "walked"));

    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = -1 });
    try kit.step(4);
    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = 0 });
    try kit.step(1);
    try expectEqual(walked + 4, count(&kit, "walked"));
    try expectEqualStrings("Wear", kit.focus("pack"));
    // Space is a hand's jump on the keyboard still, and Enter is the window's.
    try kit.tap(.{ .kind = .key, .name = "Space" }, 3);
    try expectEqual(@as(f64, 2), count(&kit, "jumps"));
    try kit.tap(.{ .kind = .key, .name = "Return" }, 3);
    try expectEqual(@as(f64, 2), count(&kit, "worn"));
    // B closes it, and B again is the game's.
    try kit.tap(.{ .kind = .gamepad_button, .name = "east" }, 3);
    try expect(!kit.shown("pack"));
}

test "ops.hands: a window under a menu waits, and lets go of what it lit" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.inject(.{ .kind = .mouse_move, .x = 300, .y = 150 });
    try kit.step(2);
    const bag = kit.session.screens.find("bag").?;
    try expect(bag.view.hover.entity != 0);
    // Pointing gives a window no focus: only a pad, or a press, does.
    try expectEqualStrings("", kit.focus("bag"));
    try kit.show("pause");
    try kit.step(2);
    try expect(bag.view.hover.is(.{}));
    try click(&kit, 300, 150);
    try expectEqual(@as(f64, 0), count(&kit, "used"));
    try expectEqual(@as(f64, 0), count(&kit, "shots"));
}

test "ops.hands: a bar on the glass has no pointer while the game has it locked, a window has" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bar");
    try kit.step(1);
    kit.session.cursor_locked = true;
    try click(&kit, 300, 150);
    try expectEqual(@as(f64, 0), count(&kit, "used"));
    try expectEqual(@as(f64, 1), count(&kit, "shots"));
    try kit.show("bag");
    try expect(kit.session.screens.wantsCursor());
    try click(&kit, 300, 150);
    try expectEqual(@as(f64, 1), count(&kit, "used"));
    try expectEqual(@as(f64, 1), count(&kit, "shots"));
}

test "ops.hands: in a match, what a window took is no part of the frame that is sent" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    const session = kit.session;
    try kit.show("bag");
    session.setNetworkInputs(&.{ .{}, .{} });
    try kit.step(1);
    const fire = input_frame_mod.buttonIndexOf(&session.input_map, "fire").?;
    var sent: u32 = 0;
    for ([_][2]f32{ .{ 700, 700 }, .{ 300, 150 } }) |at| {
        try kit.inject(.{ .kind = .mouse_button, .name = "left", .x = at[0], .y = at[1], .frames = 3 });
        for (0..5) |_| {
            const frame = session.captureInputFrame(1);
            if (frame.buttons & (@as(u64, 1) << @intCast(fire)) != 0) sent += 1;
            session.setNetworkInputs(&.{ frame, .{} });
            try kit.step(1);
        }
    }
    // The three frames beside the window, and none of those on it, which used it once.
    try expectEqual(@as(u32, 3), sent);
    try expectEqual(@as(f64, 1), count(&kit, "used"));
}

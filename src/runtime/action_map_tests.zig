//! Tests for the input map (`runtime/action_map.zig`).
const std = @import("std");
const action_map = @import("action_map.zig");
const input = @import("../scripting/input.zig");

const InputSnapshot = input.InputSnapshot;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

test "an action and a key may share a name without becoming each other" {
    // The default map has an action called `right`; SDL has a key called
    // `Right`. One table would make each the other's answer, which is exactly
    // the bug the snapshot's separate action table exists to prevent.
    const map = action_map.builtin();
    var snapshot = InputSnapshot{};
    try snapshot.setKey("Left", true);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("left"));
    try expect(!snapshot.actionDown("right"));
    try expectEqual(@as(f32, -1), snapshot.axis("Horizontal"));
    // …and the key table still says what the keyboard said, untouched.
    try expect(snapshot.isDown("Left"));
    try expect(!snapshot.isDown("Right"));
}

test "the default map has the eight actions and the four axes every host promised" {
    const map = action_map.builtin();
    for ([_][]const u8{ "left", "right", "up", "down", "jump", "fire", "interact", "pause" }) |name| {
        const action = map.find(name) orelse {
            std.debug.print("no default action called \"{s}\"\n", .{name});
            return error.MissingAction;
        };
        try expectEqual(action_map.Kind.digital, action.kind);
    }
    for ([_][]const u8{ "Horizontal", "Vertical", "LookX", "LookY" }) |name| {
        try expectEqual(action_map.Kind.axis, (map.find(name) orelse return error.MissingAction).kind);
    }
    // Case does not matter: a project may spell an action however it likes.
    try expect(map.find("JUMP") != null);
    try expect(map.find("nope") == null);
}

test "the comptime default map is the same as the one built at run time" {
    const built = action_map.builtin();
    try expectEqual(built.count, action_map.builtin_map.count);
    for (built.slice(), action_map.builtin_map.slice()) |a, b| {
        try expectEqualStrings(a.getName(), b.getName());
        try expectEqual(a.binding_count, b.binding_count);
    }
}

test "a digital action is down when any of its keys, buttons or the trigger is" {
    const map = action_map.builtin();
    var snapshot = InputSnapshot{};

    try expect(!map.down(&snapshot, "fire"));
    try snapshot.setKey("Left Ctrl", true);
    try expect(map.down(&snapshot, "fire"));
    try snapshot.setKey("Left Ctrl", false);
    try expect(!map.down(&snapshot, "fire"));
    // The mouse, a face button and an analogue trigger all press the same action.
    try snapshot.setKey("Mouse1", true);
    try expect(map.down(&snapshot, "fire"));
    try snapshot.setKey("Mouse1", false);
    try snapshot.setKey("west", true);
    try expect(map.down(&snapshot, "fire"));
    try snapshot.setKey("west", false);
    try snapshot.setAxis("righttrigger", 0.9);
    try expect(map.down(&snapshot, "fire"));
    // …and a trigger barely off its rest is NOT a press.
    try snapshot.setAxis("righttrigger", 0.1);
    try expect(!map.down(&snapshot, "fire"));
}

test "an axis action reads keys as full throw and a stick as itself" {
    const map = action_map.builtin();
    var snapshot = InputSnapshot{};

    try snapshot.setKey("D", true);
    try expectEqual(@as(f32, 1), map.value(&snapshot, "Horizontal"));
    try snapshot.setKey("D", false);
    try snapshot.setKey("A", true);
    try expectEqual(@as(f32, -1), map.value(&snapshot, "Horizontal"));
    try snapshot.setKey("A", false);

    // Half over the stick is about half the value, with the dead zone taken out
    // of the bottom of the range rather than out of the travel.
    try snapshot.setAxis("leftx", 0.5);
    const half = map.value(&snapshot, "Horizontal");
    try expect(half > 0.35 and half < 0.55);
    try snapshot.setAxis("leftx", 1);
    try expectEqual(@as(f32, 1), map.value(&snapshot, "Horizontal"));
    // Inside the dead zone is nothing at all.
    try snapshot.setAxis("leftx", 0.1);
    try expectEqual(@as(f32, 0), map.value(&snapshot, "Horizontal"));
}

test "a - prefix flips an axis, which is how the stick agrees with W" {
    const map = action_map.builtin();
    var snapshot = InputSnapshot{};
    // SDL's lefty is positive DOWN; `Vertical` is positive forward, so the
    // default map binds `-lefty` and pushing the stick up reads +1.
    try snapshot.setAxis("lefty", -1);
    try expectEqual(@as(f32, 1), map.value(&snapshot, "Vertical"));
    try snapshot.setAxis("lefty", 0);
    try snapshot.setKey("W", true);
    try expectEqual(@as(f32, 1), map.value(&snapshot, "Vertical"));
}

test "apply writes every action into the snapshot, so edges work on an action" {
    const map = action_map.builtin();
    var snapshot = InputSnapshot{};

    try snapshot.setKey("Space", true);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("jump"));
    try expect(snapshot.actionPressed("jump"));
    // A second frame with the key still held is no longer a press.
    snapshot.endFrame();
    map.apply(&snapshot);
    try expect(snapshot.actionDown("jump"));
    try expect(!snapshot.actionPressed("jump"));
    // Letting go is a release, exactly once.
    snapshot.endFrame();
    try snapshot.setKey("Space", false);
    map.apply(&snapshot);
    try expect(snapshot.actionReleased("jump"));
    // …and an axis action lands as an axis of its own name.
    try snapshot.setAxis("leftx", 1);
    map.apply(&snapshot);
    try expectEqual(@as(f32, 1), snapshot.axis("Horizontal"));
}

test "invert and scale are the player's own settings" {
    var map = action_map.builtin();
    var snapshot = InputSnapshot{};
    try snapshot.setAxis("righty", -1);
    try expectEqual(@as(f32, 1), map.value(&snapshot, "LookY"));

    const look = (try map.ensure(allocator, "LookY")).?;
    look.invert = true;
    try expectEqual(@as(f32, -1), map.value(&snapshot, "LookY"));
    look.invert = false;
    look.scale = 0.5;
    try expectEqual(@as(f32, 0.5), map.value(&snapshot, "LookY"));
}

test "project.json declares the whole map, and no input keeps the defaults" {
    {
        var map = try action_map.fromManifestJson(allocator, "{\"name\":\"X\"}");
        try expectEqual(action_map.builtin().count, map.count);
        map = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{}}");
        try expectEqual(action_map.builtin().count, map.count);
    }
    const map = try action_map.fromManifestJson(allocator,
        \\{ "name": "X",
        \\  "input": {
        \\    "Horizontal": { "kind": "axis", "keys": ["L"], "negative_keys": ["J"], "axes": ["leftx"] },
        \\    "shoot": { "keys": ["F"], "mouse": ["left"], "buttons": ["east"], "description": "Bang" }
        \\  } }
    );
    // A file that declares actions REPLACES the defaults: the file is the
    // truth — except for the eight `ui_` ones (six a menu reads, two the join
    // screen's), which are ADDED when the file does not name them (docs/UI.md
    // -> "Navigation"). A project that never heard of screens must still be
    // able to reach a menu, by keyboard and by pad; a project that DOES name
    // one keeps exactly what it wrote.
    try expectEqual(@as(usize, 10), map.count);
    try expect(map.find("ui_accept") != null);
    try expect(map.find("ui_down") != null);
    try expect(map.find("jump") == null);
    var snapshot = InputSnapshot{};
    try snapshot.setKey("D", true);
    try expectEqual(@as(f32, 0), map.value(&snapshot, "Horizontal"));
    try snapshot.setKey("L", true);
    try expectEqual(@as(f32, 1), map.value(&snapshot, "Horizontal"));
    try snapshot.setKey("J", true);
    try snapshot.setKey("L", false);
    try expectEqual(@as(f32, -1), map.value(&snapshot, "Horizontal"));

    // …and a project that binds `ui_accept` itself keeps its own binding.
    const own = try action_map.fromManifestJson(allocator, "{ \"name\": \"X\", \"input\": { \"ui_accept\": { \"keys\": [\"F\"] } } }");
    const accept = own.find("ui_accept").?;
    try expectEqual(@as(usize, 1), accept.slice().len);
    try expectEqualStrings("F", accept.slice()[0].getName());

    const shoot = map.find("shoot").?;
    try expectEqualStrings("Bang", shoot.getDescription());
    try snapshot.setKey("Mouse1", true);
    try expect(map.down(&snapshot, "shoot"));
}

test "a manifest that is not JSON is Malformed, never a silent empty map" {
    try std.testing.expectError(error.Malformed, action_map.fromManifestJson(allocator, "{oops"));
    // …and one whose `input` is the wrong shape says so rather than reading as
    // "no actions", which would be a game with no controls and no error.
    try std.testing.expectError(error.Malformed, action_map.fromManifestJson(allocator, "{\"input\":[1,2]}"));
}

test "pressNames is what injecting an action presses" {
    const map = action_map.builtin();
    var buffer: [8][]const u8 = undefined;
    const names = map.pressNames("jump", &buffer);
    try expectEqual(@as(usize, 2), names.len);
    try expectEqualStrings("Space", names[0]);
    try expectEqualStrings("south", names[1]);
    // Pressing an AXIS action pushes its positive end — which is what
    // `inject_input {kind:"action", name:"Horizontal"}` should mean.
    const positive = map.pressNames("Horizontal", &buffer);
    // D, Right and the d-pad: the three ways to push it right.
    try expectEqual(@as(usize, 3), positive.len);
    try expectEqualStrings("D", positive[0]);
    try expectEqualStrings("dpright", positive[2]);
    try expectEqual(@as(usize, 0), map.pressNames("nope", &buffer).len);
}

test "the vocabulary a host reports is what check validates against" {
    try expect(action_map.isKnownAxis("leftx"));
    try expect(action_map.isKnownAxis("-lefty"));
    try expect(action_map.isKnownAxis("mousedx"));
    try expect(!action_map.isKnownAxis("leftz"));
    try expect(action_map.isKnownButton("dpright"));
    try expect(!action_map.isKnownButton("triangle"));
    try expect(action_map.isKnownMouse("left"));
    try expect(action_map.isKnownMouse("Mouse2"));
    try expect(!action_map.isKnownMouse("Mouse9"));
}

test "adding, replacing and removing an action" {
    var map = action_map.builtin();
    const before = map.count;
    const sprint = (try map.ensure(allocator, "sprint")).?;
    _ = sprint.bind(.key, "Left Shift", 1);
    try expectEqual(before + 1, map.count);
    try expect((try map.ensure(allocator, "sprint")) == map.find("sprint"));
    try expectEqual(before + 1, map.count);

    // Rebinding replaces that source and leaves the others alone.
    _ = sprint.bind(.button, "leftstick", 1);
    sprint.clearSource(.key, 1);
    _ = sprint.bind(.key, "Left Alt", 1);
    var keys: usize = 0;
    var buttons: usize = 0;
    for (sprint.slice()) |binding| {
        if (binding.source == .key) keys += 1;
        if (binding.source == .button) buttons += 1;
    }
    try expectEqual(@as(usize, 1), keys);
    try expectEqual(@as(usize, 1), buttons);

    try expect(map.remove("sprint"));
    try expectEqual(before, map.count);
    try expect(!map.remove("sprint"));
    // Removing keeps the order of what is left, which is the drawer's order.
    try expectEqualStrings("Horizontal", map.slice()[0].getName());
}

test "the dead zone costs no travel" {
    try expectEqual(@as(f32, 0), action_map.applyDeadZone(0.1, 0.2));
    try expectEqual(@as(f32, 1), action_map.applyDeadZone(1, 0.2));
    try expectEqual(@as(f32, -1), action_map.applyDeadZone(-1, 0.2));
    // Just outside the zone is just above zero, not a jump to 0.3.
    try expect(action_map.applyDeadZone(0.21, 0.2) < 0.05);
    // A nonsense dead zone is clamped rather than dividing by zero.
    try expect(std.math.isFinite(action_map.applyDeadZone(1, 5)));
}

test "input.local_players is how many people play, not an action, and a number there cannot be is one" {
    const two = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"local_players\":2}}");
    try expectEqual(@as(u8, 2), two.local_players);
    try expect(two.find("local_players") == null);
    try expect(two.find("jump") != null);
    for ([_][]const u8{ "0", "9", "\"2\"", "-1", "true" }) |text| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"X\",\"input\":{{\"local_players\":{s}}}}}", .{text});
        defer allocator.free(json);
        const wrong = try action_map.fromManifestJson(allocator, json);
        try expectEqual(@as(u8, 1), wrong.local_players);
        try expect(wrong.local_players_invalid);
    }
}

test "input.haptics is the rumble switch, not an action, and a file with only the switch keeps the default actions" {
    // Absent: on.
    const plain = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"jump\":{\"keys\":[\"Space\"]}}}");
    try expect(plain.haptics);
    try expect(!plain.haptics_invalid);

    // Only the switch: no action was declared, so the defaults stand.
    const only = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"haptics\":false}}");
    try expect(!only.haptics);
    try expectEqual(action_map.builtin().count, only.count);
    try expect(only.find("haptics") == null);

    // Next to actions: the actions replace the defaults as ever, and the
    // switch is never one of them.
    const both = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"haptics\":false,\"jump\":{\"keys\":[\"Space\"]}}}");
    try expect(!both.haptics);
    try expect(both.find("jump") != null);
    try expect(both.find("haptics") == null);
    try expect(both.find("fire") == null);

    // Not a flag: the switch stays on and `check` is told.
    const wrong = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"haptics\":\"no\",\"jump\":{\"keys\":[\"Space\"]}}}");
    try expect(wrong.haptics);
    try expect(wrong.haptics_invalid);
    try expect(wrong.find("jump") != null);

    // An action that is not an object is still a malformed map.
    try std.testing.expectError(error.Malformed, action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"jump\":3}}"));
}

test "a digital action bound to a signed axis answers only its own direction" {
    // `ui_up` is `-lefty` and `ui_down` is `lefty`: the stick pushed DOWN is
    // the menu going down and nothing else. Reading a digital action as the
    // axis's magnitude made one push both at once, so in a menu the stick
    // walked up and straight back down again and could never reach the top
    // (live drive with a ViGEm pad, 2026-09-24).
    const map = action_map.builtin();
    var snapshot = InputSnapshot{};
    try snapshot.setAxis("lefty", 1);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("ui_down"));
    try expect(!snapshot.actionDown("ui_up"));
    try snapshot.setAxis("lefty", -1);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("ui_up"));
    try expect(!snapshot.actionDown("ui_down"));
    try snapshot.setAxis("leftx", -0.9);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("ui_left"));
    try expect(!snapshot.actionDown("ui_right"));
    // An axis ACTION still reads both ends: that is what an axis is.
    try expectEqual(@as(f32, 1), snapshot.axis("Vertical"));
}

test "input.join_screen and input.join_minimum are the join screen's settings, not actions, and a value there cannot be is the default" {
    const plain = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"local_players\":2}}");
    try expect(plain.join_screen);
    try expectEqual(@as(u8, 1), plain.join_minimum);
    const set = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"join_screen\":false,\"join_minimum\":2}}");
    try expect(!set.join_screen);
    try expectEqual(@as(u8, 2), set.join_minimum);
    try expect(set.find("join_screen") == null and set.find("join_minimum") == null);
    // Only the settings: the default actions stand.
    try expectEqual(action_map.builtin().count, set.count);
    for ([_][]const u8{ "0", "9", "\"2\"", "true" }) |text| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"X\",\"input\":{{\"join_minimum\":{s},\"join_screen\":{s}}}}}", .{ text, text });
        defer allocator.free(json);
        const wrong = try action_map.fromManifestJson(allocator, json);
        try expectEqual(@as(u8, 1), wrong.join_minimum);
        try expect(wrong.join_minimum_invalid);
        try expectEqual(!std.mem.eql(u8, text, "true"), wrong.join_screen_invalid);
    }
}

test "the join screen's ui_join_start and ui_join_leave are in the built-in map, added to a file's own, and rebound there" {
    const start = action_map.builtin_map.find("ui_join_start").?;
    var names: [6][]const u8 = undefined;
    const pressed = action_map.builtin_map.pressNames("ui_join_start", &names);
    try expectEqual(@as(usize, 4), pressed.len);
    try expectEqualStrings("Return", pressed[0]);
    try expectEqualStrings("Join screen: play", start.getDescription());
    try expect(action_map.builtin_map.find("ui_join_leave") != null);
    // A file that names only its own verbs still gets both, as written.
    const own = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"jump\":{\"keys\":[\"K\"]}}}");
    try expect(own.find("ui_join_start") != null and own.find("ui_join_leave") != null);
    // A file that rebinds one keeps only its keys.
    const rebound = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"ui_join_start\":{\"keys\":[\"P\"]}}}");
    const keys = rebound.pressNames("ui_join_start", &names);
    try expectEqual(@as(usize, 1), keys.len);
    try expectEqualStrings("P", keys[0]);
}

/// A manifest of `count` digital actions, `act0` … on keys `Key 0` ….
fn manyActions(count: usize) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try text.writer.writeAll("{\"name\":\"X\",\"input\":{");
    for (0..count) |index| {
        if (index > 0) try text.writer.writeByte(',');
        try text.writer.print("\"act{d}\":{{\"keys\":[\"Key {d}\"]}}", .{ index, index });
    }
    try text.writer.writeAll("}}");
    return text.toOwnedSlice();
}

// Run 8: three sets of eight fighter actions and the menu's filled the 32 the
// engine held, so the agent deleted the engine's `ui_join_start`.
test "a map of 40 actions loads whole, beside the menu's and the join screen's, and every one presses" {
    const text = try manyActions(40);
    defer allocator.free(text);
    const map = try action_map.fromManifestJson(allocator, text);
    try expectEqual(@as(usize, 40 + 8), map.slice().len);
    try expect(map.find("ui_join_start") != null and map.find("ui_accept") != null);
    var snapshot = InputSnapshot{};
    var key: [16]u8 = undefined;
    var name: [16]u8 = undefined;
    for (0..40) |index| {
        try snapshot.setKey(try std.fmt.bufPrint(&key, "Key {d}", .{index}), true);
        map.apply(&snapshot);
        try expect(snapshot.actionDown(try std.fmt.bufPrint(&name, "act{d}", .{index})));
    }
}

// 64 was a bigger wall, not none.
test "a map of 200 actions loads whole, beside the menu's and the join screen's, and every one presses" {
    const text = try manyActions(200);
    defer allocator.free(text);
    var map = try action_map.fromManifestJson(allocator, text);
    defer map.deinit();
    try expectEqual(@as(usize, 200 + 8), map.slice().len);
    try expect(map.find("act199") != null and map.find("ui_join_start") != null);
    // The snapshot borrows rows for what its own tables cannot hold.
    const rows = try map.snapshotRows(allocator);
    try expectEqual(@as(usize, 208), rows.actions);
    const keys = try allocator.alloc(input.KeyState, rows.keys);
    defer allocator.free(keys);
    const actions = try allocator.alloc(input.KeyState, rows.actions);
    defer allocator.free(actions);
    var snapshot = InputSnapshot{};
    snapshot.lend(.{ .keys = keys, .actions = actions });
    var key: [16]u8 = undefined;
    var name: [16]u8 = undefined;
    for (0..200) |index| {
        const key_name = try std.fmt.bufPrint(&key, "Key {d}", .{index});
        try snapshot.setKey(key_name, true);
        map.apply(&snapshot);
        try expect(snapshot.actionDown(try std.fmt.bufPrint(&name, "act{d}", .{index})));
        try snapshot.setKey(key_name, false);
        map.apply(&snapshot);
    }
}

test "an ordinary game's map lends its players nothing" {
    try expect(!(try action_map.builtin_map.snapshotRows(allocator)).any());
    const text = try manyActions(56);
    defer allocator.free(text);
    var map = try action_map.fromManifestJson(allocator, text);
    defer map.deinit();
    try expect(map.heap.len == 0);
    try expect(!(try map.snapshotRows(allocator)).any());
}

test "action_map: a name says whose an action is at a shared keyboard" {
    for ([_][]const u8{ "p1_jump", "p2_x", "p8_throw_far" }, [_]u8{ 1, 2, 8 }) |name, seat| {
        try expectEqual(@as(?u8, seat), action_map.seatInName(name));
    }
    for ([_][]const u8{ "", "p", "p2", "p2_", "p0_jump", "p9_jump", "P2_jump", "pa_jump", "p2jump", "jump", "p22_jump" }) |name| {
        try expectEqual(@as(?u8, null), action_map.seatInName(name));
    }
}

/// Run 9's two hands at one keyboard (round-fixes10): the left hand's keys
/// are `p1_`'s, the right hand's `p2_`'s, and `light` takes a seat.
const hands_json =
    \\{"name":"X","input":{
    \\  "local_players": 2,
    \\  "keyboard_hands": ["p1_", {"prefix": "p2_", "name": "Arrows"}],
    \\  "join_actions": ["ui_accept", "ui_join_start", "light"],
    \\  "p1_left": {"keys": ["A"], "buttons": ["dpleft"]},
    \\  "p1_light": {"keys": ["F"], "buttons": ["west"]},
    \\  "p2_left": {"keys": ["Left"], "buttons": ["dpleft"]},
    \\  "p2_light": {"keys": ["J"], "buttons": ["west"]},
    \\  "pause": {"keys": ["Escape"], "buttons": ["start"]}
    \\}}
;

test "an axis a hand lends to is what a script reads, and its own buttons' to whoever asks for those" {
    var map = try action_map.fromManifestJson(allocator,
        \\{"name":"X","input":{"keyboard_hands":["p1_","p2_"],
        \\ "move":{"kind":"axis","axes":["leftx"]},
        \\ "p2_move":{"kind":"axis","keys":["Right"],"negative_keys":["Left"]}}}
    );
    defer map.deinit();
    var snapshot: InputSnapshot = .{};
    try snapshot.setKey("Right", true);
    map.apply(&snapshot);
    map.applyHand(&snapshot, 1, false);
    try expectEqual(@as(f32, 1), snapshot.axis("move"));
    try expectEqual(@as(f32, 0), snapshot.ownAxis("move"));
    try snapshot.setAxis("leftx", -1);
    map.apply(&snapshot);
    map.applyHand(&snapshot, 1, false);
    try expectEqual(@as(f32, -1), snapshot.axis("move"));
    try expectEqual(@as(f32, -1), snapshot.ownAxis("move"));
}

test "input.keyboard_hands splits one keyboard into hands by their actions' prefixes, and input.join_actions names what takes a seat" {
    var map = try action_map.fromManifestJson(allocator, hands_json);
    defer map.deinit();
    try expectEqual(@as(usize, 2), map.hand_count);
    try expectEqualStrings("p1_", map.handPrefix(0));
    // Two hands are the left and the right one unless the file names them.
    try expectEqualStrings("Left hand", map.handName(0));
    try expectEqualStrings("Arrows", map.handName(1));
    try expect(!map.hands_invalid and !map.join_actions_invalid);
    // Settings, not actions.
    try expect(map.find("keyboard_hands") == null and map.find("join_actions") == null);
    try expect(action_map.isReservedKey("keyboard_hands") and action_map.isReservedKey("join_actions"));
    // A key is the hand's whose prefixed action binds it; others are nobody's.
    try expectEqual(@as(?usize, 0), map.keyOwner("F"));
    try expectEqual(@as(?usize, 0), map.keyOwner("a"));
    try expectEqual(@as(?usize, 1), map.keyOwner("J"));
    try expectEqual(@as(?usize, null), map.keyOwner("Escape"));
    try expectEqual(@as(?usize, null), map.keyOwner("Return"));
    try expectEqual(@as(?usize, 1), map.handOf("p2_light"));
    try expectEqual(@as(?usize, null), map.handOf("pause"));
    // What takes a seat: the file's three; each hand's own key for `light`.
    try expectEqual(@as(usize, 3), map.joinActionCount());
    try expectEqualStrings("light", map.joinAction(2));
    try expectEqualStrings("F", map.handJoinKey(0).?);
    try expectEqualStrings("J", map.handJoinKey(1).?);

    // A file that names neither: no hands, and the confirm actions join.
    var plain = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"local_players\":2}}");
    defer plain.deinit();
    try expectEqual(@as(usize, 0), plain.hand_count);
    try expectEqual(@as(usize, 2), plain.joinActionCount());
    try expectEqualStrings("ui_accept", plain.joinAction(0));
    try expectEqualStrings("ui_join_start", plain.joinAction(1));
    // Three or more hands are numbered.
    var three = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"keyboard_hands\":[\"a_\",\"b_\",\"c_\"]}}");
    defer three.deinit();
    try expectEqualStrings("Hand 3", three.handName(2));

    // What cannot be is said, and the rest is kept.
    for ([_][]const u8{ "\"p1_\"", "[\"\"]", "[1]", "[\"a_\",\"a_\"]", "[\"a_\",\"b_\",\"c_\",\"d_\",\"e_\"]", "[\"a_long_prefix_of_twenty\"]" }) |text| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"X\",\"input\":{{\"keyboard_hands\":{s},\"join_actions\":{s}}}}}", .{ text, text });
        defer allocator.free(json);
        var wrong = try action_map.fromManifestJson(allocator, json);
        defer wrong.deinit();
        try expect(wrong.hands_invalid);
        try expect(wrong.hand_count <= action_map.max_hands);
    }
    var bad_join = try action_map.fromManifestJson(allocator, "{\"name\":\"X\",\"input\":{\"join_actions\":[]}}");
    defer bad_join.deinit();
    try expect(bad_join.join_actions_invalid);
    try expectEqual(@as(usize, 2), bad_join.joinActionCount());
}

test "in a seat a keyboard hand holds, its prefixed actions are down by their plain names too, and let go when it leaves" {
    var map = try action_map.fromManifestJson(allocator, hands_json);
    defer map.deinit();
    var snapshot = InputSnapshot{};
    try snapshot.setKey("J", true);
    map.apply(&snapshot);
    try expect(snapshot.actionDown("p2_light"));
    try expect(!snapshot.actionDown("light"));
    // The right hand holds this seat: its `p2_light` is this seat's `light`.
    map.applyHand(&snapshot, 1, false);
    try expect(snapshot.actionDown("light"));
    try expect(!snapshot.actionDown("left"));
    // The left hand's would be, but its keys are not here.
    map.applyHand(&snapshot, 0, false);
    try expect(!snapshot.actionDown("light"));
    // No hand: what a hand lent is let go.
    map.applyHand(&snapshot, 1, false);
    try expect(snapshot.actionDown("light"));
    map.applyHand(&snapshot, null, false);
    try expect(!snapshot.actionDown("light"));
    // A menu with the input takes the lent name as it takes the game's own.
    map.applyHand(&snapshot, 1, true);
    try expect(!snapshot.actionDown("light"));
}

test "input.controls names what a player has, among the engine's own actions or the game's, and leaves the menus theirs" {
    var engines = try action_map.fromManifestJson(allocator, "{\"input\": {\"controls\": [\"Horizontal\", \"JUMP\"]}}");
    defer engines.deinit();
    // A list alone is no action: the engine's own map is still there, whole.
    try expectEqual(action_map.builtin_map.count, engines.count);
    try expect(engines.controls.given and !engines.controls.invalid);
    for ([_][]const u8{ "Horizontal", "jump", "pause", "ui_accept" }) |name| try expect(engines.find(name).?.player);
    for ([_][]const u8{ "left", "Vertical", "LookX", "fire", "interact" }) |name| try expect(!engines.find(name).?.player);

    var own = try action_map.fromManifestJson(allocator,
        \\{"input": {"controls": ["dash", "dahs", "slide"], "dash": {"keys": ["E"]}, "debug": {"keys": ["F9"]}, "slide": {"keys": ["Q"], "player": false}}}
    );
    defer own.deinit();
    try expect(own.find("dash").?.player);
    try expect(!own.find("debug").?.player);
    // What an action says of itself stands.
    try expect(!own.find("slide").?.player);
    try expectEqualStrings("dahs", own.controls.unknown.slice());
}

test "input.controls that is no list of names changes nothing, and an action may still be called that" {
    for ([_][]const u8{
        "{\"input\": {\"controls\": \"jump\"}}",
        "{\"input\": {\"controls\": [\"jump\", 7]}}",
        "{\"input\": {\"controls\": [\"\"]}}",
        "{\"input\": {\"controls\": true, \"dash\": {\"keys\": [\"E\"]}}}",
    }) |text| {
        errdefer std.debug.print("of {s}\n", .{text});
        var map = try action_map.fromManifestJson(allocator, text);
        defer map.deinit();
        try expect(map.controls.invalid and !map.controls.given);
        try expect(map.find("controls") == null);
        for (map.slice()) |*action| try expect(action.player);
    }
    var map = try action_map.fromManifestJson(allocator, "{\"input\": {\"controls\": {\"keys\": [\"F1\"]}}}");
    defer map.deinit();
    try expect(!map.controls.given and !map.controls.invalid);
    try expect(map.find("controls") != null);
    try expect(action_map.sharedName(&map) == null);
    try expect(action_map.setControls(&map, &.{"controls"}) == null);
    try expectEqualStrings("controls", action_map.sharedName(&map).?);
}

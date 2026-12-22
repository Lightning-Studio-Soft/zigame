//! Injected input: the phases, the frame timing, and the promise that an
//! injection changes nothing until a frame is stepped.
const std = @import("std");
const input = @import("input.zig");
const action_map = @import("../runtime/action_map.zig");
const snapshot_mod = @import("../scripting/input.zig");

const InjectedInput = input.InjectedInput;
const InputSnapshot = snapshot_mod.InputSnapshot;

test "injection can preserve every pointer and controller axis a host reports" {
    var injected: InjectedInput = .{};
    var snapshot: InputSnapshot = .{};
    const axes = [_][]const u8{ "leftx", "lefty", "rightx", "righty", "lefttrigger", "righttrigger", "mousedx", "mousedy", "MouseX", "MouseY", "MouseInside" };
    for (axes) |name| try injected.submit(.{ .kind = .gamepad_axis, .name = name, .phase = .hold, .value = 1 });
    injected.apply(&snapshot);
    for (axes) |name| try std.testing.expectEqual(@as(f32, 1), snapshot.axis(name));
}

/// One stepped frame: what `ops.Session.tickSystems` does around a tick.
fn stepOnce(injected: *InjectedInput, snapshot: *InputSnapshot) void {
    injected.apply(snapshot);
    snapshot.endFrame();
    injected.endFrame();
}

test "a press is down for the frames it asked for and up after" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .key, .name = "Space", .phase = .press, .frames = 3 });
    // Nothing has happened yet: an injection lands on the next stepped frame.
    try std.testing.expect(!snapshot.isDown("Space"));

    stepOnce(&injected, &snapshot);
    try std.testing.expect(snapshot.isDown("Space"));
    stepOnce(&injected, &snapshot);
    try std.testing.expect(snapshot.isDown("Space"));
    stepOnce(&injected, &snapshot);
    try std.testing.expect(snapshot.isDown("Space"));
    // Frame four: the automatic release is written, so a script sees it once.
    stepOnce(&injected, &snapshot);
    try std.testing.expect(!snapshot.isDown("Space"));
    try std.testing.expectEqual(@as(usize, 0), injected.hold_count);
}

test "the press edge is visible on the frame the press lands" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .key, .name = "Space", .phase = .press, .frames = 2 });
    injected.apply(&snapshot);
    try std.testing.expect(snapshot.pressed("Space"));
    snapshot.endFrame();
    injected.endFrame();
    injected.apply(&snapshot);
    // Still down, but no longer a fresh press.
    try std.testing.expect(snapshot.isDown("Space"));
    try std.testing.expect(!snapshot.pressed("Space"));
}

test "a hold stays down until it is released" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .key, .name = "A", .phase = .hold });
    for (0..30) |_| stepOnce(&injected, &snapshot);
    try std.testing.expect(snapshot.isDown("A"));

    try injected.submit(.{ .kind = .key, .name = "A", .phase = .release });
    injected.apply(&snapshot);
    try std.testing.expect(!snapshot.isDown("A"));
    try std.testing.expect(snapshot.released("A"));
}

test "an action presses every key bound to it and moves the derived axis" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .action, .name = "right", .phase = .hold });
    injected.apply(&snapshot);
    try std.testing.expect(snapshot.isDown("D"));
    try std.testing.expect(snapshot.isDown("Right"));
    // The injector writes RAW input; the session's map turns it into the
    // game's actions and axes one call later, which is the same path a real
    // keyboard takes (`runtime/action_map.zig`).
    action_map.builtin_map.apply(&snapshot);
    try std.testing.expect(snapshot.actionDown("right"));
    try std.testing.expectEqual(@as(f32, 1), snapshot.axis("Horizontal"));

    try injected.submit(.{ .kind = .action, .name = "right", .phase = .release });
    injected.apply(&snapshot);
    action_map.builtin_map.apply(&snapshot);
    try std.testing.expectEqual(@as(f32, 0), snapshot.axis("Horizontal"));
    try std.testing.expect(!snapshot.actionDown("right"));
}

test "an unknown action is refused, an unknown key is not" {
    var injected = InjectedInput{};
    try std.testing.expectError(error.UnknownInput, injected.submit(.{ .kind = .action, .name = "teleport" }));
    // A raw key name is whatever SDL calls it; the harness does not police it.
    try injected.submit(.{ .kind = .key, .name = "F13" });
    try std.testing.expectError(error.UnknownInput, injected.submit(.{ .kind = .key, .name = "" }));
}

test "a key SDL spells with spaces answers to both spellings" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .key, .name = "Left Shift", .phase = .hold });
    injected.apply(&snapshot);
    try std.testing.expect(snapshot.isDown("Left Shift"));
    try std.testing.expect(snapshot.isDown("LeftShift"));
}

test "mouse movement and buttons arrive as axes and keys" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .mouse_move, .x = 320, .y = 180 });
    try injected.submit(.{ .kind = .mouse_button, .name = "left", .phase = .press, .frames = 1 });
    injected.apply(&snapshot);
    try std.testing.expectEqual(@as(f32, 320), snapshot.axis("MouseX"));
    try std.testing.expectEqual(@as(f32, 180), snapshot.axis("MouseY"));
    try std.testing.expect(snapshot.isDown("Mouse1"));
}

test "a gamepad axis is held at its value until it is changed" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .gamepad_axis, .name = "LeftX", .value = -0.75 });
    injected.apply(&snapshot);
    try std.testing.expectApproxEqAbs(@as(f32, -0.75), snapshot.axis("LeftX"), 1e-6);
    try injected.submit(.{ .kind = .gamepad_axis, .name = "LeftX", .phase = .release });
    injected.apply(&snapshot);
    try std.testing.expectEqual(@as(f32, 0), snapshot.axis("LeftX"));
}

test "clear releases everything it was holding" {
    var injected = InjectedInput{};
    var snapshot = InputSnapshot{};
    try injected.submit(.{ .kind = .action, .name = "jump", .phase = .hold });
    try injected.submit(.{ .kind = .gamepad_axis, .name = "LeftX", .value = 1 });
    injected.apply(&snapshot);
    try std.testing.expect(snapshot.isDown("Space"));

    injected.clear(&snapshot);
    try std.testing.expect(!snapshot.isDown("Space"));
    try std.testing.expectEqual(@as(f32, 0), snapshot.axis("LeftX"));
    try std.testing.expectEqual(@as(usize, 0), injected.heldCount());
}

test "the table refuses more distinct keys than it can hold" {
    var injected = InjectedInput{};
    var name: [4]u8 = .{ 'K', '0', '0', 0 };
    for (0..input.max_holds) |index| {
        name[1] = @intCast('0' + index / 10);
        name[2] = @intCast('0' + index % 10);
        try injected.submit(.{ .kind = .key, .name = name[0..3], .phase = .hold });
    }
    try std.testing.expectError(error.TooManyInputs, injected.submit(.{ .kind = .key, .name = "ZZ", .phase = .hold }));
}

test "actions set by name have as much room as their map has actions, and no more" {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"input\":{\"dodge\":{\"keys\":[\"X\"]}");
    for (0..40) |index| try text.writer.print(",\"move_{d}\":{{\"keys\":[\"F\"]}}", .{index});
    try text.writer.writeAll("}}");
    var map = try action_map.fromManifestJson(std.testing.allocator, text.written());
    defer map.deinit();
    // One nobody gave memory to has the first few alone.
    for ([_]?std.mem.Allocator{ null, std.testing.allocator }) |given| {
        var injected: InjectedInput = .{ .map = &map, .allocator = given };
        defer injected.deinit();
        const room = if (given == null) 32 else map.count;
        for (map.slice()[0..room]) |*action| try injected.submit(.{ .kind = .action_state, .name = action.getName(), .phase = .hold });
        try std.testing.expectError(error.TooManyInputs, injected.submit(.{ .kind = .action_state, .name = "nobody", .phase = .hold }));
        var snapshot: InputSnapshot = .{};
        injected.applyRecorded(&snapshot);
        for (map.slice(), 0..) |*action, index| if (action.kind == .digital) try std.testing.expectEqual(index < room, snapshot.actionDown(action.getName()));
        // One let go makes room for one.
        try injected.submit(.{ .kind = .action_state, .name = "dodge", .phase = .release });
        injected.endFrame();
        try injected.submit(.{ .kind = .action_state, .name = "nobody", .phase = .hold });
        try std.testing.expect(injected.isHeld("nobody") and !injected.isHeld("dodge") and injected.isHeld("move_3"));
    }
}

test "mouse button names accept every spelling a person would try" {
    try std.testing.expectEqualStrings("Mouse1", input.mouseButtonName("left").?);
    try std.testing.expectEqualStrings("Mouse1", input.mouseButtonName("1").?);
    try std.testing.expectEqualStrings("Mouse1", input.mouseButtonName("Mouse1").?);
    try std.testing.expectEqualStrings("Mouse1", input.mouseButtonName("").?);
    try std.testing.expectEqualStrings("Mouse2", input.mouseButtonName("right").?);
    try std.testing.expectEqualStrings("Mouse3", input.mouseButtonName("middle").?);
    try std.testing.expect(input.mouseButtonName("thumb") == null);
}

test "pressing the same key again extends it instead of duplicating it" {
    var injected = InjectedInput{};
    try injected.submit(.{ .kind = .key, .name = "Space", .phase = .press, .frames = 1 });
    try injected.submit(.{ .kind = .key, .name = "Space", .phase = .press, .frames = 10 });
    try std.testing.expectEqual(@as(usize, 1), injected.hold_count);
    try std.testing.expect(injected.isHeld("Space"));
}

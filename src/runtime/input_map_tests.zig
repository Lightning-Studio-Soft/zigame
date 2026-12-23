const std = @import("std");
const input = @import("../scripting/input.zig");
const input_map = @import("input_map.zig");

const expect = std.testing.expect;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

fn held(names: []const []const u8) input_map.HeldKeys {
    var set = input_map.HeldKeys{};
    for (names) |name| set.add(name);
    return set;
}

fn axis(snapshot: *const input.InputSnapshot, name: []const u8) f32 {
    return snapshot.axis(name);
}

test "held keys reject duplicates, empty and oversized names" {
    var set = held(&.{ "W", "w", "", "D" });
    try expect(set.count == 2);
    try expect(set.contains("W"));
    try expect(set.contains("d"));
    const long: [input_map.max_name_len + 1]u8 = @splat('x');
    set.add(&long);
    try expect(set.count == 2);
    for (0..input_map.max_held * 2) |index| {
        var name: [8]u8 = undefined;
        set.add(std.fmt.bufPrint(&name, "F{d}", .{index}) catch unreachable);
    }
    try expect(set.count == input_map.max_held);
}

test "a key feed reports held keys and releases the ones that went up" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};

    const down = held(&.{ "W", "Space" });
    feed.apply(&snapshot, &down);
    try expect(snapshot.isDown("W"));
    try expect(snapshot.isDown("space"));
    try expect(snapshot.pressed("Space"));

    // A frame boundary: this frame's state becomes the previous one.
    snapshot.endFrame();
    const still = held(&.{"W"});
    feed.apply(&snapshot, &still);
    try expect(snapshot.isDown("W"));
    try expect(!snapshot.isDown("Space"));
    try expect(snapshot.released("Space"));
    try expect(!snapshot.pressed("W"));
}

/// What the session does once per stepped frame: the raw input the host
/// reported, then the map on top of it.
fn feedAndMap(feed: *input_map.KeyFeed, snapshot: *input.InputSnapshot, set: *const input_map.HostInput) void {
    feed.apply(snapshot, set);
    input_map.builtin_map.apply(snapshot);
}

test "axes come from WASD and the arrow keys, and cancel when both are held" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};

    const wd = held(&.{ "W", "D" });
    feedAndMap(&feed, &snapshot, &wd);
    try expectApproxEqAbs(@as(f32, 1), axis(&snapshot, "Horizontal"), 0.0001);
    try expectApproxEqAbs(@as(f32, 1), axis(&snapshot, "Vertical"), 0.0001);

    const arrows = held(&.{ "Left", "Down" });
    feedAndMap(&feed, &snapshot, &arrows);
    try expectApproxEqAbs(@as(f32, -1), axis(&snapshot, "Horizontal"), 0.0001);
    try expectApproxEqAbs(@as(f32, -1), axis(&snapshot, "Vertical"), 0.0001);

    const both = held(&.{ "A", "D" });
    feedAndMap(&feed, &snapshot, &both);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "Horizontal"), 0.0001);

    const nothing = held(&.{});
    feedAndMap(&feed, &snapshot, &nothing);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "Horizontal"), 0.0001);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "Vertical"), 0.0001);
}

test "a host reports a stick as a raw axis, and the map makes it Horizontal" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};

    var pad = input_map.HostInput{};
    pad.setAxis("leftx", 1);
    pad.add("south");
    feedAndMap(&feed, &snapshot, &pad);
    try expectApproxEqAbs(@as(f32, 1), axis(&snapshot, "leftx"), 0.0001);
    try expectApproxEqAbs(@as(f32, 1), axis(&snapshot, "Horizontal"), 0.0001);
    // …and the face button is the `jump` action, with no key anywhere.
    try expect(snapshot.actionDown("jump"));

    // Unplugging (nothing reported) zeroes the axis rather than leaving the
    // player walking into a wall forever.
    const nothing = input_map.HostInput{};
    feedAndMap(&feed, &snapshot, &nothing);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "leftx"), 0.0001);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "Horizontal"), 0.0001);
    try expect(!snapshot.actionDown("jump"));
}

test "a quick tap and the wheel's notches wait for the game's next step, however many pictures come before it" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};
    var quick = input_map.Quick{};
    quick.down.add("Space");
    // Three pictures of a game that runs slower than the screen, a notch in each.
    for (1..4) |notches| {
        quick.wheel += 1;
        var host = input_map.HostInput{};
        quick.into(&host);
        feedAndMap(&feed, &snapshot, &host);
        try expectApproxEqAbs(@as(f32, @floatFromInt(notches)), axis(&snapshot, input_map.mouse_wheel_axis), 0.0001);
        try expect(snapshot.actionDown("jump"));
        quick.stepped(0);
    }
    // A step had them: once is enough.
    quick.stepped(1);
    var host = input_map.HostInput{};
    quick.into(&host);
    feedAndMap(&feed, &snapshot, &host);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, input_map.mouse_wheel_axis), 0.0001);
    try expect(!snapshot.actionDown("jump"));
}

test "two controllers reporting the same axis do not fight: the bigger one wins" {
    var pad = input_map.HostInput{};
    pad.setAxis("leftx", 0.2);
    pad.setAxis("leftx", -0.9);
    try expectApproxEqAbs(@as(f32, -0.9), pad.axis("leftx"), 0.0001);
    pad.setAxis("leftx", 0.1);
    try expectApproxEqAbs(@as(f32, -0.9), pad.axis("leftx"), 0.0001);
    try expectApproxEqAbs(@as(f32, 0), pad.axis("righty"), 0.0001);
}

test "release puts every reported key up and zeroes the axes" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};

    var down = held(&.{ "D", "Space" });
    down.setAxis("righttrigger", 1);
    feedAndMap(&feed, &snapshot, &down);
    try expectApproxEqAbs(@as(f32, 1), axis(&snapshot, "Horizontal"), 0.0001);

    feed.release(&snapshot);
    input_map.builtin_map.apply(&snapshot);
    try expect(!snapshot.isDown("D"));
    try expect(!snapshot.isDown("Space"));
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "Horizontal"), 0.0001);
    try expectApproxEqAbs(@as(f32, 0), axis(&snapshot, "righttrigger"), 0.0001);
    try expect(!snapshot.actionDown("fire"));

    // Releasing twice is harmless.
    feed.release(&snapshot);
    try expect(!snapshot.isDown("D"));
}

test "a name SDL spells with spaces is also reported without them" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};

    const shift = held(&.{"Left Shift"});
    feed.apply(&snapshot, &shift);
    try expect(snapshot.isDown("Left Shift"));
    try expect(snapshot.isDown("LeftShift"));

    const nothing = held(&.{});
    feed.apply(&snapshot, &nothing);
    try expect(!snapshot.isDown("Left Shift"));
    try expect(!snapshot.isDown("LeftShift"));
}

test "the snapshot's key limit is reported once, not every frame" {
    var snapshot = input.InputSnapshot{};
    var feed = input_map.KeyFeed{};
    // Fill the snapshot past its capacity a few keys at a time.
    var index: usize = 0;
    while (index < input.max_keys + input_map.max_held) : (index += input_map.max_held) {
        var set = input_map.HeldKeys{};
        for (0..input_map.max_held) |offset| {
            var name: [16]u8 = undefined;
            set.add(std.fmt.bufPrint(&name, "K{d}", .{index + offset}) catch unreachable);
        }
        feed.apply(&snapshot, &set);
    }
    try expect(feed.warned);
}

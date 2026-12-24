//! Input: the snapshot's edge detection on its own, and the same edges seen
//! from Lua across three frames.
const std = @import("std");
const support = @import("test_support.zig");
const input_mod = @import("input.zig");

const Harness = support.Harness;
const Spinner = support.components.Spinner;
const InputSnapshot = input_mod.InputSnapshot;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

test "pressed and released are one-frame edges" {
    var snapshot: InputSnapshot = .{};
    try expect(!snapshot.isDown("Space"));
    try expect(!snapshot.pressed("Space"));

    try snapshot.setKey("Space", true);
    try expect(snapshot.isDown("Space"));
    try expect(snapshot.pressed("Space"));
    try expect(!snapshot.released("Space"));

    snapshot.endFrame();
    try expect(snapshot.isDown("Space"));
    try expect(!snapshot.pressed("Space"));

    try snapshot.setKey("Space", false);
    try expect(!snapshot.isDown("Space"));
    try expect(snapshot.released("Space"));

    snapshot.endFrame();
    try expect(!snapshot.released("Space"));
}

test "any press at all is told apart from what is held, and the frame after it is none" {
    var snapshot: InputSnapshot = .{};
    try expect(!snapshot.anyPressed());
    try snapshot.setKey("Q", true);
    try expect(snapshot.anyPressed());
    snapshot.endFrame();
    try expect(!snapshot.anyPressed());
    try snapshot.setAction("jump", true);
    try expect(snapshot.anyPressed());
    snapshot.endFrame();
    try snapshot.setAction("jump", false);
    try snapshot.setKey("Q", false);
    try expect(!snapshot.anyPressed());
}

test "key names are case-insensitive and axes default to zero" {
    var snapshot: InputSnapshot = .{};
    try snapshot.setKey("LeftShift", true);
    try expect(snapshot.isDown("leftshift"));
    try expect(!snapshot.isDown("RightShift"));

    try expectApprox(@as(f32, 0.0), snapshot.axis("Horizontal"), 1e-6);
    try snapshot.setAxis("Horizontal", -1.0);
    try expectApprox(@as(f32, -1.0), snapshot.axis("horizontal"), 1e-6);

    snapshot.clear();
    try expect(!snapshot.isDown("LeftShift"));
    try expectApprox(@as(f32, 0.0), snapshot.axis("Horizontal"), 1e-6);
}

test "actions written in one order are each found at once, and in any order are the same" {
    const names = [_][]const u8{ "jump", "Fire", "crouch", "map", "dash" };
    var lent: [4]input_mod.KeyState = @splat(.{});
    // A table that is nearly full: some of the rows are its own, some lent.
    var plain: InputSnapshot = .{};
    var filler: [8]u8 = undefined;
    for (0..input_mod.inline_actions - 2) |index| try plain.setAction(try std.mem.print(&filler, "a{d}", .{index}), false);
    var quick = plain;
    plain.lend(.{ .actions = &lent });
    var quick_lent: [4]input_mod.KeyState = @splat(.{});
    quick.lend(.{ .actions = &quick_lent });

    const orders = [_][5]usize{ .{ 0, 1, 2, 3, 4 }, .{ 0, 1, 2, 3, 4 }, .{ 4, 2, 0, 3, 1 }, .{ 0, 1, 2, 3, 4 } };
    for (orders, 0..) |order, frame| {
        var place: usize = 0;
        for (order, 0..) |which, turn| {
            const down = (which + frame) % 3 == 0;
            try plain.setAction(names[which], down);
            try quick.setNextAction(&place, names[which], down);
            // From the second frame on nothing is searched for: the row is
            // the one behind the last.
            if (frame == 1) try expect(turn == 0 or place == input_mod.inline_actions - 2 + turn + 1);
        }
        for (names) |name| {
            try expect(plain.actionDown(name) == quick.actionDown(name));
            try expect(plain.actionPressed(name) == quick.actionPressed(name));
            try expect(plain.actionReleased(name) == quick.actionReleased(name));
        }
        // What a menu took stays up until it is let go, whoever writes it.
        plain.latchAction("jump");
        quick.latchAction("JUMP");
        try expect(!quick.actionDown("jump"));
        plain.endFrame();
        quick.endFrame();
    }
    var place: usize = 99;
    try std.testing.expectError(error.TooManyActions, for (0..8) |index| {
        quick.setNextAction(&place, try std.mem.print(&filler, "b{d}", .{index}), true) catch |err| break err;
    } else {});
    const long_name: [input_mod.max_name_len + 1]u8 = @splat('K');
    try std.testing.expectError(error.NameTooLong, quick.setNextAction(&place, &long_name, true));
}

test "a name that is too long or a full table is an error, not a corruption" {
    var snapshot: InputSnapshot = .{};
    var long_name: [input_mod.max_name_len + 1]u8 = @splat('K');
    try std.testing.expectError(error.NameTooLong, snapshot.setKey(&long_name, true));

    var buffer: [8]u8 = undefined;
    for (0..input_mod.max_keys) |index| {
        const name = try std.mem.print(&buffer, "K{d}", .{index});
        try snapshot.setKey(name, true);
    }
    try std.testing.expectError(error.TooManyKeys, snapshot.setKey("OneTooMany", true));
}

test "scripts see down, pressed, released and axis" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/input.lua",
        \\function on_update(self, dt)
        \\  local value = 0
        \\  if zigame.input.down("Space") then value = value + 1 end
        \\  if zigame.input.pressed("Space") then value = value + 10 end
        \\  if zigame.input.released("Space") then value = value + 100 end
        \\  value = value + zigame.input.axis("Horizontal") * 1000
        \\  self:set("Spinner", { degrees_per_second = value })
        \\end
    );
    const entity = try harness.spawnScript("Player", "scripts/input.lua");
    try harness.world.setComponent(entity, Spinner, .{ .degrees_per_second = 0 });

    try harness.runtime.input.setKey("Space", true);
    try harness.runtime.input.setAxis("Horizontal", 1.0);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 1011.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 1001.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    try harness.runtime.input.setKey("Space", false);
    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 1100.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);

    harness.runtime.update(0.016);
    try expectApprox(@as(f32, 1000.0), harness.world.getComponent(entity, Spinner).?.degrees_per_second, 1e-6);
}

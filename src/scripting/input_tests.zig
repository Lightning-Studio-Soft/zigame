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

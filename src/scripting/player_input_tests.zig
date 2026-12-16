//! `zigame.input.player(n)` — one action state per player slot (docs/SCRIPTING.md
//! → "Input", docs/NETWORKING.md → "Players"). Slot 1 is what `zigame.input`
//! has always read, so every existing script is unchanged; slot 2 and up are
//! the other players at the same keyboard, on their own pads, or on the other
//! end of a network.
const std = @import("std");
const support = @import("test_support.zig");
const action_map = @import("../runtime/action_map.zig");
const input = @import("input.zig");

const Harness = support.Harness;
const Transform = support.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

/// A script that moves along x for player 2's `right` and along z for player
/// 1's, so a test reads which slot a press reached off the Transform.
const two_player_script =
    \\function on_update(self, dt)
    \\  local two = zigame.input.player(2)
    \\  local position = self:get("Transform").position
    \\  if two.action("right") then position.x = position.x + 1 end
    \\  if two:pressed("jump") then position.y = position.y + 1 end
    \\  if zigame.input.action("right") then position.z = position.z + 1 end
    \\  self:set("Transform", { position = position })
    \\end
;

test "a press on player 2 reaches player(2) and never zigame.input" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/two.lua", two_player_script);
    const entity = try harness.spawnScript("Two", "scripts/two.lua");
    try harness.world.setComponent(entity, Transform, .{});

    // The host feeds slot 2's raw keys and the session's map turns them into
    // actions, exactly as it does for slot 1.
    const second = harness.runtime.playerInput(2).?;
    try second.setKey("Right", true);
    try second.setKey("Space", true);
    action_map.builtin_map.apply(second);
    harness.runtime.update(0.0);
    try harness.expectNoErrors();

    const moved = harness.world.getComponent(entity, Transform).?.position;
    try expectApprox(@as(f32, 1), moved[0], 1e-6);
    try expectApprox(@as(f32, 1), moved[1], 1e-6);
    try expectApprox(@as(f32, 0), moved[2], 1e-6);

    // Slot 1 is still its own: a press there moves z alone.
    try second.setKey("Right", false);
    try second.setKey("Space", false);
    action_map.builtin_map.apply(second);
    try harness.runtime.input.setKey("Right", true);
    action_map.builtin_map.apply(&harness.runtime.input);
    harness.runtime.update(0.0);
    try harness.expectNoErrors();
    const again = harness.world.getComponent(entity, Transform).?.position;
    try expectApprox(@as(f32, 1), again[0], 1e-6);
    // `pressed` edged once: the second frame of the hold is not a press.
    try expectApprox(@as(f32, 1), again[1], 1e-6);
    try expectApprox(@as(f32, 1), again[2], 1e-6);
}

test "player(1) is zigame.input, and a slot past the last is a script error naming the range" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try harness.write("scripts/one.lua",
        \\function on_update(self, dt)
        \\  local one = zigame.input.player(1)
        \\  local position = self:get("Transform").position
        \\  if one.action("right") and zigame.input.action("right") then position.x = 5 end
        \\  self:set("Transform", { position = position })
        \\end
    );
    const entity = try harness.spawnScript("One", "scripts/one.lua");
    try harness.world.setComponent(entity, Transform, .{});
    try harness.runtime.input.setKey("Right", true);
    action_map.builtin_map.apply(&harness.runtime.input);
    harness.runtime.update(0.0);
    try harness.expectNoErrors();
    try expectApprox(@as(f32, 5), harness.world.getComponent(entity, Transform).?.position[0], 1e-6);

    try harness.write("scripts/seventeen.lua",
        \\function on_start(self)
        \\  zigame.input.player(17)
        \\end
    );
    _ = try harness.spawnScript("Seventeen", "scripts/seventeen.lua");
    harness.runtime.update(0.0);
    const failure = harness.firstError() orelse return error.ExpectedAScriptError;
    try expect(std.mem.indexOf(u8, failure.message, "1 to 16") != null);
}

test "every slot's snapshot rolls its frame with the runtime, and Stop clears them all" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    try expectEqual(@as(u8, 16), input.max_players);
    try expect(harness.runtime.playerInput(0) == null);
    try expect(harness.runtime.playerInput(input.max_players + 1) == null);
    try expect(harness.runtime.playerInput(1) == &harness.runtime.input);

    const third = harness.runtime.playerInput(3).?;
    try third.setKey("A", true);
    try expect(third.pressed("A"));
    harness.runtime.update(0.0);
    // Rolled: still down, no longer a fresh press.
    try expect(third.isDown("A"));
    try expect(!third.pressed("A"));
    harness.runtime.stopAll();
    try expect(!third.isDown("A"));
    try expectEqual(@as(usize, 0), third.key_count);
}

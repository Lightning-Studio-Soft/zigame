//! **What a script hears of what its own player did** (docs/NETWORKING.md →
//! "Predicted actions"). A coin is taken twice now, once on the player's screen
//! and once where it counts, and a game that answers `collect` was written when
//! only the host heard of it.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("state_sync_test_project.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;

const Session = ops_mod.Session;
const Extra = test_project.Extra;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const score = Extra{ .name = "Score", .json = "{\"Variables\":{\"vars\":[{\"name\":\"coins\",\"number\":0}]},\"Replicated\":{\"fields\":\"Variables\"}}" };
const coin = Extra{ .name = "Coin", .json = "{\"Transform\":{\"position\":[1.8,0.4,0]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Collectible\":{\"radius\":0.6,\"variable\":\"coins\"},\"Replicated\":{}}" };
const bullet = Extra{ .name = "Bullet", .json = "{\"Transform\":{\"position\":[0,40,40],\"scale\":[0.1,0.1,0.1]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"gold\"},\"Projectile\":{\"speed\":5,\"lifetime\":600},\"Replicated\":{}}" };
const spark = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"spark\",\"parent\":null,\"components\":{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"},\"Replicated\":{}}}]}";

/// Slot 2 walks to the coin in the second second and fires for two seconds
/// from the third on.
const Match = struct {
    script: []const u8,
    /// Per screen, at the end.
    coins: [2]u32 = @splat(0),
    sparks: [2]u32 = @splat(0),
    label: [2][64]u8 = @splat(@splat(0)),

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        var frame = InputFrame{};
        if (slot != 2) return frame;
        if (tick >= 60 and tick < 120) frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "right") orelse return frame);
        if (tick >= 180 and tick < 300) frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, "fire") orelse return frame);
        return frame;
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Match = @ptrCast(@alignCast(ctx));
        const screen = slot - 1;
        self.coins[screen] = 0;
        self.sparks[screen] = 0;
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| {
            const name = session.world.getName(entity) orelse continue;
            self.coins[screen] += @intFromBool(std.mem.eql(u8, name, "Coin"));
            self.sparks[screen] += @intFromBool(std.mem.startsWith(u8, name, "spark"));
            const label = session.world.getComponent(entity, components.Label) orelse continue;
            self.label[screen] = @splat(0);
            const text = label.getText();
            const len = @min(text.len, self.label[screen].len);
            @memcpy(self.label[screen][0..len], text[0..len]);
        }
    }

    fn said(self: *const Match, screen: usize) []const u8 {
        return std.mem.sliceTo(&self.label[screen], 0);
    }

    fn play(self: *Match) !void {
        var project = try test_project.createWith(.{
            .players = 2,
            .crates = 0,
            .dropper = false,
            .extra = &.{ score, coin, bullet },
            .files = &.{ .{ "scripts/player.lua", self.script }, .{ "prefabs/spark.json", spark } },
        });
        defer project.deinit();
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .state_sync,
            .peers = 2,
            .ticks = 420,
            .conditions = .{ .latency_ms = 50, .jitter_ms = 10 },
            .seed = 5,
            .drive = .{ .ctx = self, .call = drive },
            .watch = .{ .ctx = self, .call = watch },
        });
        defer report.deinit(allocator);
        try expect(report.in_sync);
    }
};

const walking =
    \\function on_update(self, dt)
    \\  local keys = zigame.input.player(self.slot)
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then zigame.physics.set_velocity(self.id, { x = keys.action("right") and 3 or 0, y = v.y, z = 0 }) end
    \\end
;

test "a game's own answer to a coin happens once: its scripts hear of it where it was decided" {
    var match = Match{ .script =
        \\function on_start(self)
        \\  self.slot = self:get("PlayerSlot").slot
        \\  self:add("Tag", { value = "player" })
        \\  if self.slot ~= 2 then return end
        \\  zigame.on("collect", function(event)
        \\    zigame.after(0.1, function() zigame.world.spawn_prefab("prefabs/spark.json", { x = 3, y = 5, z = 0 }) end)
        \\  end)
        \\end
        \\
    ++ walking };
    try match.play();
    try expectEqual([2]u32{ 0, 0 }, match.coins);
    try expectEqual([2]u32{ 1, 1 }, match.sparks);
}

test "a script that asks hears of its player's coin at once, and of its gun's shots without asking" {
    var match = Match{ .script =
        \\function on_start(self)
        \\  self.slot = self:get("PlayerSlot").slot
        \\  self:add("Tag", { value = "player" })
        \\  if self.slot ~= 2 then return end
        \\  self:add("Shooter", { projectile = zigame.world.find("Bullet"), rate = 5, action = "fire" })
        \\  self:add("Label", { text = "" })
        \\  local shots, coins, score, guess = 0, 0, 0, nil
        \\  local function say() self:set("Label", { text = string.format("%d shots, %d coins, %d scores, guess %s", shots, coins, score, tostring(guess)) }) end
        \\  zigame.on("fire", function(event) shots = shots + 1; say() end)
        \\  zigame.on("collect", function(event) coins = coins + 1; guess = event.predicted; say() end, { predicted = true })
        \\  zigame.on("coins", function(event) score = score + 1; say() end, { predicted = true })
        \\end
        \\
    ++ walking };
    try match.play();
    try expectEqual([2]u32{ 0, 0 }, match.coins);
    try expectEqualStrings("10 shots, 1 coins, 1 scores, guess nil", match.said(0));
    try expectEqualStrings("10 shots, 1 coins, 1 scores, guess true", match.said(1));
}

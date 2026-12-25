//! Faces in a match with rollback (docs/SCRIPTING.md → "Shapes for the picture
//! only"): a correction that follows the camera is another on every machine, and
//! the match stays one as long as it is worn for the picture alone.
const std = @import("std");
const components = @import("../components/mod.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const ops_mod = @import("../ops/ops.zig");
const shown_shapes = @import("../animation/shown_shapes.zig");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");
const Driver = @import("driver.zig").Driver;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Two heads that go where their players send them, and smile as they go. Each
/// machine's window is another, and so what its camera sees: their noses are put
/// right for that with the call in `{s}`.
const player =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self:set("MeshRenderer", {{ mesh = "assets/face.glb" }})
    \\end
    \\function on_update(self, dt)
    \\  local x, y, z = self:position()
    \\  self:set_position(x + zigame.input.player(self.state.slot).axis("Horizontal") * 3 * dt, y, z)
    \\  zigame.animation.set_shapes(self, {{ Shape100 = math.abs(math.sin(x)), Shape002 = 0.5 }})
    \\  zigame.animation.{s}(self, {{ Shape150 = zigame.camera.viewport_size().width / 4000 }})
    \\end
;

const Seen = struct {
    noses: [2]f32 = @splat(0),
    smiles: [2]f32 = @splat(0),

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *ops_mod.Session, _: *Driver) void {
        const self: *Seen = @ptrCast(@alignCast(ctx));
        session.ui_width = @as(u32, slot) * 1000;
        const head = session.findEntityByName("One") orelse return;
        if (session.world.getComponent(head, components.BlendShapes)) |worn| self.smiles[slot - 1] = @max(self.smiles[slot - 1], worn.weight("Shape100"));
        if (shown_shapes.of(&session.world, head)) |shown| self.noses[slot - 1] = shown.weight("Shape150");
    }
};

fn play(comptime call: []const u8, seen: *Seen) !sim_harness.Report {
    var project = try test_project.create();
    defer project.deinit();
    try test_project.writeFile(project.root, "scripts/player.lua", std.fmt.comptimePrint(player, .{call}));
    const bytes = try face_fixture.glb(allocator, .{ .detail = 8 });
    defer allocator.free(bytes);
    try test_project.writeFile(project.root, "assets/face.glb", bytes);
    return sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .ticks = 300,
        .digest_interval = 30,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.4,
        .seed = 12,
        .watch = .{ .ctx = seen, .call = Seen.watch },
    });
}

test "two machines of a rollback match look from two sides, and each puts the faces right for its own" {
    var seen = Seen{};
    var report = try play("set_view_shapes", &seen);
    defer report.deinit(allocator);
    try expect(report.refusal == null);
    try expect(report.in_sync and report.desync == null and report.digests_compared > 0);
    try expect(report.peers[0].resimulated + report.peers[1].resimulated > 0);
    try expectEqual([2]f32{ 0.25, 0.5 }, seen.noses);
    for (seen.smiles) |smile| try expect(smile > 0);
}

test "worn as a part of the game, the same correction takes the machines apart" {
    var seen = Seen{};
    var report = try play("set_shapes", &seen);
    defer report.deinit(allocator);
    try expect(report.desync != null or !report.in_sync);
}

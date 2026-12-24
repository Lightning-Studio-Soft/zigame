//! Limb IK through a real `Session` (docs/RENDERING.md → "Limb IK"): what a
//! script sets and reads (`zigame.animation.reach`, `find`, `plant`,
//! `release`, `set_limb`, `look_at`, `limb`) against Jolt, the errors that
//! name a wrong limb or bone, and Stop putting the limbs back as the scene has
//! them.
const std = @import("std");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The empty template with the climber, a wall whose face is the plane z =
/// 0.4 facing the climber, and one `Climber` with a left hand and the script
/// under test.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    climber: api.Entity,

    fn init(script: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "limbs" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Limbs", .{ .git = false });
        const glb = climb.climberGlb(allocator) catch |err| {
            project.deinit();
            return err;
        };
        defer allocator.free(glb);
        {
            defer project.deinit();
            try project.writeFile("assets/climber.glb", glb);
            try project.writeFile("scripts/climber.lua", script);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        _ = try session.ops().spawn(.{
            .name = "Wall",
            .components_json =
            \\{"Transform":{"position":[0,1.5,0.45]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[1,1.5,0.05]}}
            ,
        });
        const climber = try session.ops().spawn(.{
            .name = "Climber",
            .components_json =
            \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"assets/climber.glb"},
            \\ "LimbIk":{"limbs":[{"name":"LeftHand","bone":"LeftHand","pad":[0.045,-0.015,0],"pole":[0,-1,-0.5],"fade":0.1}],
            \\           "look_bones":"Neck 30, Head 50, LeftEye 25, RightEye 25"},
            \\ "Script":{"path":"scripts/climber.lua"}}
            ,
        });
        return .{ .tmp = tmp, .root = root, .session = session, .climber = climber };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn hand(self: *Fixture) *const components.LimbIkLimb {
        return &self.session.world.getComponent(self.climber, components.LimbIk).?.limbs[0];
    }

    fn ticks(self: *Fixture, count: usize) void {
        for (0..count) |_| self.session.tick(1.0 / 60.0);
    }
};

test "limb IK: a script reaches a hand to a wall, reads it planted and flat, looks, and Stop lets go" {
    var fixture = try Fixture.init(
        \\local frames = 0
        \\function on_start(self)
        \\  zigame.animation.reach(self, "LeftHand", {x = 0.45, y = 1.8, z = 0.4}, {x = 0, y = 0, z = -1})
        \\  zigame.animation.look_at(self, {x = 1, y = 1.6, z = 2})
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local hand = zigame.animation.limb(self, "LeftHand")
        \\  assert(hand.name == "LeftHand" and hand.bone == "LeftHand")
        \\  assert(hand.mode == (frames > 30 and "free" or "reach"), hand.mode)
        \\  assert(zigame.animation.limb(self, 1).name == "LeftHand")
        \\  assert(zigame.animation.limb(self, "Tail") == nil and zigame.animation.limb(self, 2) == nil)
        \\  if frames == 20 then
        \\    assert(hand.planted, "planted")
        \\    assert(hand.palm ~= nil and hand.palm < 1, "palm " .. tostring(hand.palm))
        \\    assert(hand.surface ~= nil and math.abs(hand.surface) < 0.002, "surface " .. tostring(hand.surface))
        \\    assert(hand.reach > 0.5 and hand.reach < 1 and hand.contact ~= nil and not hand.missing)
        \\  end
        \\  if frames == 25 then zigame.animation.set_limb(self, "LeftHand", { weight = 0.5, fade = 0.2 }) end
        \\  if frames == 30 then zigame.animation.release(self, "LeftHand") end
        \\end
    );
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(20);
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    try expect(fixture.hand().planted);
    const ik = fixture.session.world.getComponent(fixture.climber, components.LimbIk).?;
    try expectEqual(@as(f32, 1), ik.look_weight);
    try expectApproxEqAbs(@as(f32, 2), ik.look_target[2], 1e-6);
    // Through Jolt: the palm lies on the box's face.
    try expect(@abs(fixture.hand().surface) < 2e-3);
    // The `limb_stats` op says the same.
    {
        const stats = try fixture.session.ops().limbStats(allocator);
        defer Session.freeLimbStats(allocator, stats);
        try expect(stats.playing);
        try expectEqual(@as(usize, 1), stats.limbs.len);
        const row = stats.limbs[0];
        try expectEqualStrings("Climber", row.name);
        try expectEqualStrings("LeftHand", row.limb);
        try expectEqualStrings("reach", row.mode);
        try expect(row.planted and !row.missing);
        try expect(row.palm.? < 1 and @abs(row.surface.?) < 2e-3);
        try expect(row.drift_mm < 0.1 and row.reach > 0.5 and row.reach < 1);
        try expectApproxEqAbs(@as(f32, 0.4), row.goal[2], 2e-3);
    }
    fixture.ticks(6);
    try expectEqual(@as(f32, 0.5), fixture.hand().weight);
    fixture.ticks(5);
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    try expectEqual(components.LimbIkMode.free, fixture.hand().mode);
    try expect(!fixture.hand().planted);
    // Stop puts the limb back as the scene has it.
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqual(components.LimbIkMode.free, fixture.hand().mode);
    try expectEqual(@as(f32, 1), fixture.hand().weight);
    try expectEqual(@as(f32, 0), fixture.hand().shown);
    // Stopped, the limb is listed with nothing measured.
    const stopped = try fixture.session.ops().limbStats(allocator);
    defer Session.freeLimbStats(allocator, stopped);
    try expect(!stopped.playing);
    try expect(stopped.limbs[0].palm == null and stopped.limbs[0].surface == null);
}

test "limb IK: find casts through Jolt to the wall; plant holds the point the hand touches while the body moves" {
    var fixture = try Fixture.init(
        \\local frames = 0
        \\function on_start(self)
        \\  zigame.animation.find(self, "LeftHand", {x = 0.4, y = 1.7, z = 0.4})
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  if frames == 20 then
        \\    local hand = zigame.animation.limb(self, "LeftHand")
        \\    assert(hand.found and hand.contact ~= nil, "found")
        \\    zigame.animation.plant(self, "LeftHand")
        \\  end
        \\  if frames > 20 and frames <= 30 then
        \\    local at = self:get("Transform").position
        \\    self:set("Transform", { position = {at.x, at.y - 0.005, at.z} })
        \\  end
        \\end
    );
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(20);
    // The script saw it found (its assert held) and planted it where it touches.
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    try expectEqual(components.LimbIkMode.reach, fixture.hand().mode);
    try expect(fixture.hand().planted);
    try expectApproxEqAbs(@as(f32, 0.4), fixture.hand().goal[2], 2e-3);
    fixture.ticks(1);
    const held = fixture.hand().goal;
    fixture.ticks(10);
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    // Five millimetres of body a tick, and the palm held its point.
    try expect(fixture.hand().planted);
    try expect(fixture.hand().drift < 1e-4);
    try expectEqual(held, fixture.hand().goal);
}

test "limb IK: a hand that found a wall lets go when the wall is moved away, and takes hold when it is back" {
    var fixture = try Fixture.init(
        \\function on_start(self)
        \\  zigame.animation.find(self, "LeftHand", {x = 0.45, y = 1.8, z = 0.4}, {x = 0, y = 0, z = 0.3})
        \\end
    );
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(20);
    try expectEqual(@as(usize, 0), fixture.session.script_errors.items.len);
    try expect(fixture.hand().planted);
    const wall = fixture.session.findEntityByName("Wall") orelse return error.TestUnexpectedResult;
    fixture.session.world.getComponentMut(wall, components.Transform).?.position[2] += 1;
    fixture.ticks(2);
    try expect(!fixture.hand().planted);
    // The clip has it back after its fade of a tenth of a second.
    fixture.ticks(8);
    try expectEqual(@as(f32, 0), fixture.hand().shown);
    fixture.session.world.getComponentMut(wall, components.Transform).?.position[2] -= 1;
    fixture.ticks(20);
    try expect(fixture.hand().planted);
}

fn expectError(script: []const u8, message: []const u8) !void {
    var fixture = try Fixture.init(script);
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(2);
    const errors = fixture.session.script_errors.items;
    if (errors.len == 0) return error.NoScriptError;
    if (std.mem.indexOf(u8, errors[0].message, message) == null) {
        std.debug.print("got: {s}\n", .{errors[0].message});
        return error.OtherMessage;
    }
    // A refused write leaves the limb as it was.
    try expectEqual(components.LimbIkMode.free, fixture.hand().mode);
    try expectEqual(@as(f32, 0.1), fixture.hand().fade);
}

test "limb IK: a wrong limb, field or bone is an error that names the right one" {
    try expectError("function on_start(self) zigame.animation.reach(self, 'RightHand', {x = 0, y = 1, z = 0}) end", "has no such limb (it has: LeftHand)");
    try expectError("function on_start(self) zigame.animation.set_limb(self, 'LeftHand', { faed = 1 }) end", "a limb has no field \"faed\"");
    try expectError("function on_start(self) zigame.animation.set_limb(self, 'LeftHand', { bone = 'lefthand' }) end", "no bone called \"lefthand\" (did you mean \"LeftHand\"?)");
    try expectError("function on_start(self) zigame.animation.set_limb(self, 1, { fingers = 'LeftIndex1, LeftMidle1' }) end", "no bone called \"LeftMidle1\" (did you mean \"LeftMiddle1\"?)");
    try expectError("function on_start(self) zigame.animation.plant(self, 'LeftHand') end", "touches nothing yet; give a point");
    try expectError("function on_start(self) zigame.animation.reach(self, 'LeftHand', 0.5) end", "expected a point");
    try expectError("function on_start(self) self:set('LimbIk', { limbs = { { name = 'LeftHand' }, { faed = 1 } } }) end", "LimbIk.limbs[2] has no field \"faed\"");
}

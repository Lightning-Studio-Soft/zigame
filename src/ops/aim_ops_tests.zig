//! `aim` (run 6): an entity's forward (local −Z) ends up on the point it was
//! given, under a turned parent too, at another entity, and level with `flat`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn spawn(self: *Fixture, name: []const u8, components_json: []const u8) !Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = components_json });
    }
};

/// Where `entity`'s forward (local −Z) points in the world, normalised.
fn worldForward(world: *const World, entity: Entity) [3]f32 {
    const rotation = hierarchy.worldTransform(world, entity).rotation;
    const forward = math.rotate(rotation, math.vec3(0, 0, -1));
    const length = @sqrt(forward[0] * forward[0] + forward[1] * forward[1] + forward[2] * forward[2]);
    return .{ forward[0] / length, forward[1] / length, forward[2] / length };
}

fn expectToward(world: *const World, entity: Entity, from: [3]f32, goal: [3]f32) !void {
    const forward = worldForward(world, entity);
    const d = [3]f32{ goal[0] - from[0], goal[1] - from[1], goal[2] - from[2] };
    const length = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    for (0..3) |lane| {
        if (@abs(forward[lane] - d[lane] / length) > 1e-4) {
            std.debug.print("\nforward ({d:.4}, {d:.4}, {d:.4}), wanted ({d:.4}, {d:.4}, {d:.4})\n", .{ forward[0], forward[1], forward[2], d[0] / length, d[1] / length, d[2] / length });
            return error.NotAimed;
        }
    }
}

test "aim turns a camera so its forward looks at the point, down and to the side, with yaw and pitch in degrees" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const camera = try fixture.spawn("Camera", "{\"Transform\":{\"position\":[0,5,8]},\"Camera\":{}}");
    const aimed = try fixture.session.ops().aim(.{ .entity = camera, .at = .{ 0, 0, 0 } });
    try expectToward(&fixture.session.world, camera, .{ 0, 5, 8 }, .{ 0, 0, 0 });
    // Straight down the −Z axis it looks along already, tilted down atan(5/8).
    try expect(@abs(aimed.yaw) < 1e-3);
    try expect(@abs(aimed.pitch - (-32.005)) < 1e-2);
    // Somewhere off to the side and above.
    _ = try fixture.session.ops().aim(.{ .entity = camera, .at = .{ -6, 9, 2 } });
    try expectToward(&fixture.session.world, camera, .{ 0, 5, 8 }, .{ -6, 9, 2 });
    // The position and scale stay where they were.
    const transform = fixture.session.world.getComponent(camera, components.Transform).?;
    try expect(transform.position[1] == 5 and transform.scale[0] == 1);
}

test "aim under a turned, moved parent still looks at the world point" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A rig turned 90 degrees about Y and lifted, the camera on an arm.
    const rig = try fixture.spawn("Rig", "{\"Transform\":{\"position\":[3,2,-1],\"rotation\":[0,0.70710677,0,0.70710677]}}");
    const camera = try fixture.session.ops().spawn(.{ .name = "Camera", .components_json = "{\"Transform\":{\"position\":[0,1,4]},\"Camera\":{}}", .parent = rig });
    const from = hierarchy.worldTransform(&fixture.session.world, camera).position;
    _ = try fixture.session.ops().aim(.{ .entity = camera, .at = .{ 10, 0, 10 } });
    try expectToward(&fixture.session.world, camera, .{ from[0], from[1], from[2] }, .{ 10, 0, 10 });
}

test "aim at another entity, level with flat, and a point it stands on is refused" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const sign = try fixture.spawn("Sign", "{\"Transform\":{\"position\":[0,0,0]}}");
    const player = try fixture.spawn("Player", "{\"Transform\":{\"position\":[4,3,4]}}");
    _ = try fixture.session.ops().aim(.{ .entity = sign, .target = player });
    try expectToward(&fixture.session.world, sign, .{ 0, 0, 0 }, .{ 4, 3, 4 });
    // flat: it turns to face the player but stays upright.
    const level = try fixture.session.ops().aim(.{ .entity = sign, .target = player, .flat = true });
    try expectToward(&fixture.session.world, sign, .{ 0, 0, 0 }, .{ 4, 0, 4 });
    try expect(level.pitch == 0 and @abs(level.yaw - (-135)) < 1e-3);
    try expectError(error.InvalidField, fixture.session.ops().aim(.{ .entity = sign, .at = .{ 0, 0, 0 } }));
    try expectError(error.InvalidField, fixture.session.ops().aim(.{ .entity = sign, .target = sign }));
    try expectError(error.InvalidField, fixture.session.ops().aim(.{ .entity = sign }));
    try expectError(error.NotFound, fixture.session.ops().aim(.{ .entity = 999, .at = .{ 1, 0, 0 } }));
}

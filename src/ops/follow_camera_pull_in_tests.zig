//! **A `FollowCamera` pulls in against walls** (docs/PHYSICS.md → "Queries",
//! `components/follow_camera.zig`): a static collider between the target and
//! the camera's spot moves the camera in front of it, through the real
//! physics world of a Session; a trigger, a moving body or a post thin enough
//! for the fade never does; the camera eases back out once the line is clear;
//! a soft camera never pumps in and out in front of a wall near its spot; a
//! camera still swinging round never looks through a wall; and two runs of
//! the same play end on the same state digest.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The empty template (3D physics) with its camera following a marker 3 m up
/// and 6 m behind it, welded on (damping 30) so a test reads where it settles.
const Rig = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: Entity,
    player: Entity,

    fn init() !Rig {
        return initWith(30);
    }

    /// The same rig with a softer camera: Fox Islands' is 5.5.
    fn initWith(damping: f32) !Rig {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "PullIn", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var rig = Rig{ .tmp = tmp, .root = root, .session = session, .camera = 0, .player = 0 };
        rig.camera = try rig.find("Camera");
        rig.player = try rig.spawn("Player",
            \\{"Transform":{"position":[0,0.5,0]},"MeshRenderer":{"mesh":"cube","material":"red"}}
        );
        const follow = try std.fmt.allocPrint(allocator,
            \\{{"target":{d},"preset":"third_person","offset":[0,3,6],"damping":{d}}}
        , .{ rig.player, damping });
        defer allocator.free(follow);
        try rig.set(rig.camera, "FollowCamera", follow);
        return rig;
    }

    fn deinit(self: *Rig) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Rig) api.Ops {
        return self.session.ops();
    }

    fn find(self: *Rig, name: []const u8) !Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    fn set(self: *Rig, entity: Entity, component: []const u8, fields_json: []const u8) !void {
        return self.ops().setComponent(.{ .entity = entity, .component = component, .fields_json = fields_json });
    }

    fn spawn(self: *Rig, name: []const u8, components_json: []const u8) !Entity {
        return self.ops().spawn(.{ .name = name, .components_json = components_json });
    }

    /// A wall `width` x 5 m, 30 cm thick, square to the line, `distance`
    /// metres from the player toward the camera, with the body given.
    fn wall(self: *Rig, distance: f32, width: f32, body: []const u8) !Entity {
        const json = try std.fmt.allocPrint(allocator,
            \\{{"Transform":{{"position":[0,2.5,{d}]}},"MeshRenderer":{{"mesh":"cube","material":"blue"}},
            \\ "Collider":{{"shape":"box","size":[{d},5,0.3]}},"RigidBody":{s}}}
        , .{ distance, width, body });
        defer allocator.free(json);
        return self.spawn("Wall", json);
    }

    /// How far the camera stands from the player.
    fn gap(self: *Rig) f32 {
        const camera = self.session.world.getComponent(self.camera, components.Transform).?.position;
        const player = self.session.world.getComponent(self.player, components.Transform).?.position;
        const delta = camera - player;
        return @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]);
    }

    fn cameraZ(self: *Rig) f32 {
        return self.session.world.getComponent(self.camera, components.Transform).?.position[2];
    }

    /// Whether any static wall stands on the line from the player to the
    /// camera right now (the physics world's own answer).
    fn sightBlocked(self: *Rig) bool {
        const camera = self.session.world.getComponent(self.camera, components.Transform).?.position;
        const player = self.session.world.getComponent(self.player, components.Transform).?.position;
        const simulation = self.session.physics orelse return false;
        return simulation.castStatic(player, camera, .{ .ignore = &.{ self.camera, self.player } }) != null;
    }

    fn teleportPlayer(self: *Rig, position: [3]f32) void {
        self.session.world.getComponentMut(self.player, components.Transform).?.position = .{ position[0], position[1], position[2], 0 };
    }

    fn playFor(self: *Rig, frames: u32) !void {
        if (self.session.play_state != .playing) try self.ops().setPlayState(.playing);
        try self.ops().step(frames);
    }
};

/// Where the camera settles with nothing in its way: 6.7 m off, at z = 6.
const open_gap: f32 = 6.708;

test "a static wall between the target and the camera pulls the camera in front of it" {
    var rig = try Rig.init();
    defer rig.deinit();
    _ = try rig.wall(3, 4, "{\"motion\":\"static\"}");
    try rig.playFor(60);
    // In front of the wall (z < 3 - 0.15 - the camera's own size), not behind it.
    try expect(rig.cameraZ() < 3 - 0.15 - 0.2);
    try expect(rig.gap() > 0.5);
    // Still looking at the player: its forward points at it.
    const transform = rig.session.world.getComponent(rig.camera, components.Transform).?.*;
    const forward = transform.forward();
    const to_player = rig.session.world.getComponent(rig.player, components.Transform).?.position - transform.position;
    const length = @sqrt(to_player[0] * to_player[0] + to_player[1] * to_player[1] + to_player[2] * to_player[2]);
    const facing = (forward[0] * to_player[0] + forward[1] * to_player[1] + forward[2] * to_player[2]) / length;
    try expect(facing > 0.999);
}

test "with nothing in the way, or pull_in off, the camera keeps its distance" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.playFor(60);
    try std.testing.expectApproxEqAbs(open_gap, rig.gap(), 0.02);

    var walled = try Rig.init();
    defer walled.deinit();
    _ = try walled.wall(3, 4, "{\"motion\":\"static\"}");
    try walled.set(walled.camera, "FollowCamera", "{\"pull_in\":false}");
    try walled.playFor(60);
    try std.testing.expectApproxEqAbs(open_gap, walled.gap(), 0.02);
}

test "a trigger or a moving body never pulls the camera in" {
    for ([_][]const u8{ "{\"motion\":\"static\",\"is_trigger\":true}", "{\"motion\":\"kinematic\"}" }) |body| {
        var rig = try Rig.init();
        defer rig.deinit();
        _ = try rig.wall(3, 4, body);
        try rig.playFor(60);
        try std.testing.expectApproxEqAbs(open_gap, rig.gap(), 0.02);
    }
}

test "a post thinner than a metre is left to the fade, unless the fade is off" {
    var rig = try Rig.init();
    defer rig.deinit();
    _ = try rig.wall(3, 0.4, "{\"motion\":\"static\"}");
    try rig.playFor(60);
    try std.testing.expectApproxEqAbs(open_gap, rig.gap(), 0.02);
    // Fade off: nothing would show the player through it, so it pulls.
    try rig.set(rig.camera, "FollowCamera", "{\"fade_occluders\":false}");
    try rig.playFor(30);
    try expect(rig.cameraZ() < 3 - 0.15 - 0.2);
}

test "once the wall is gone the camera eases back out, and holds still while it is there" {
    var rig = try Rig.init();
    defer rig.deinit();
    const blocker = try rig.wall(3, 4, "{\"motion\":\"static\"}");
    try rig.playFor(60);
    const pulled = rig.gap();
    // Held: frame after frame the same distance, no jitter (a float's last
    // bit aside).
    try rig.playFor(1);
    try std.testing.expectApproxEqAbs(pulled, rig.gap(), 1e-4);
    try rig.playFor(1);
    try std.testing.expectApproxEqAbs(pulled, rig.gap(), 1e-4);
    // The wall goes; for a moment the camera stays (a fence's gaps never
    // make it jump), then it eases out — never in one frame.
    try rig.ops().destroy(blocker);
    try rig.playFor(6);
    try std.testing.expectApproxEqAbs(pulled, rig.gap(), 1e-4);
    try rig.playFor(30);
    const easing = rig.gap();
    try expect(easing > pulled);
    try rig.playFor(120);
    try std.testing.expectApproxEqAbs(open_gap, rig.gap(), 0.02);
}

test "a soft camera stays in front of a wall near its spot while the wall stands: it never pumps in and out" {
    // Fox Islands' damping. The wall stands a metre short of where the camera
    // wants to be, so each frame's step toward that spot lands in front of it.
    var rig = try Rig.initWith(5.5);
    defer rig.deinit();
    _ = try rig.wall(5, 4, "{\"motion\":\"static\"}");
    try rig.playFor(120);
    var nearest = rig.gap();
    var farthest = nearest;
    for (0..180) |_| {
        try rig.playFor(1);
        nearest = @min(nearest, rig.gap());
        farthest = @max(farthest, rig.gap());
        try expect(rig.cameraZ() < 5 - 0.15 - 0.2);
        try expect(!rig.sightBlocked());
    }
    // The nearest and the farthest it stood over three seconds.
    try std.testing.expectApproxEqAbs(nearest, farthest, 0.01);
}

test "a camera still swinging round after its target is pulled in front of a wall its destination's line misses" {
    // A wall off to the side, 4 m long, along the line the camera will sweep.
    var rig = try Rig.initWith(5.5);
    defer rig.deinit();
    _ = try rig.spawn("Side Wall",
        \\{"Transform":{"position":[5,2.5,3]},"MeshRenderer":{"mesh":"cube","material":"blue"},
        \\ "Collider":{"shape":"box","size":[0.3,5,4]},"RigidBody":{"motion":"static"}}
    );
    try rig.playFor(120);
    try std.testing.expectApproxEqAbs(open_gap, rig.gap(), 0.02);
    // The player jumps 8 m right: where the camera wants to be, (8, 3.5, 6),
    // sees it past the wall's end, but the camera on its way there would look
    // at it through the wall for a third of a second.
    rig.teleportPlayer(.{ 8, 0.5, 0 });
    var pulled = false;
    for (0..90) |_| {
        try rig.playFor(1);
        try expect(!rig.sightBlocked());
        pulled = pulled or rig.gap() < open_gap - 0.5;
    }
    try expect(pulled);
}

test "two runs of the same play pull in the same way: one state digest" {
    var digests: [2]u64 = undefined;
    for (&digests) |*digest| {
        var rig = try Rig.initWith(5.5);
        defer rig.deinit();
        _ = try rig.wall(3, 4, "{\"motion\":\"static\"}");
        // The player walks out of the wall's shadow and back behind it.
        try rig.playFor(30);
        rig.teleportPlayer(.{ 3, 0.5, 0 });
        try rig.playFor(45);
        rig.teleportPlayer(.{ 0, 0.5, 0.5 });
        try rig.playFor(45);
        // Ending pulled in, so the digests compare a pull.
        try expect(rig.gap() < open_gap - 1);
        digest.* = rig.session.stateDigest();
    }
    try expectEqual(digests[0], digests[1]);
}

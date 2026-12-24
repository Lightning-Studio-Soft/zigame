//! Voxel ground where a limb holds on (docs/PROCGEN.md → "Streaming"): the rock
//! under a planted hand is the same rock wherever the camera goes, it is there on
//! the very tick a script sends the hand to it, and the land around it is as
//! coarse as ever.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const held_ground_ops = @import("held_ground_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const components = @import("../components/mod.zig");
const chunk_world = @import("../procgen/chunk_world.zig");
const planet = @import("../procgen/planet.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Rock of 25 cm cells near the camera and of 8 m ones at the far end.
const land_json =
    \\{"Transform":{"position":[5,-3,2],"rotation":[0,0.3826834,0,0.9238795]},"TerrainVolume":{"size":[256,64,256],"seed":5,"max_height":20,"resolution":16,"detail":6,"seamless":false,"graph":"assets/rocks.gen.json"}}
;
const rocks_graph =
    \\{"surface": "rocks", "nodes": [{"name": "rocks", "kind": "ridged", "frequency": 0.03, "octaves": 5}]}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: api.Entity,
    land: api.Entity,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "rock" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "rock", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "rock/assets");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rock/assets/rocks.gen.json", .data = rocks_graph });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const land = try session.ops().spawn(.{ .name = "Land", .components_json = land_json });
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        return .{ .tmp = tmp, .root = root, .session = session, .camera = camera, .land = land };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn look(self: *Fixture, from: [3]f32) void {
        self.session.world.getComponentMut(self.camera, Transform).?.position = math.vec3(from[0], from[1], from[2]);
    }

    fn worldOf(self: *Fixture) *planet.ChunkWorld {
        return &self.session.procgen.registry.get(self.land).?.world;
    }

    /// A character that holds on with one hand at `place`, or not yet.
    fn climber(self: *Fixture, place: ?[3]f32) !api.Entity {
        const entity = try self.session.ops().spawn(.{ .name = "Climber", .components_json = "{\"Transform\":{\"position\":[0,0,0]}}" });
        var ik = components.LimbIk{};
        const hand = ik.add("Hand", "Hand").?;
        if (place) |at| hand.plantAt(math.vec3(at[0], at[1], at[2]), math.vec3(0, 1, 0));
        try self.session.world.setComponent(entity, components.LimbIk, ik);
        return entity;
    }

    /// The coarsest leaf wanted within `reach` of a place in the world.
    fn levelAround(self: *Fixture, place: [3]f32, reach: f32) u8 {
        const world = self.worldOf();
        const local = procgen_ops.toLocal(self.session, self.land, place);
        var level: u8 = 0;
        for (world.wantedChunks()) |key| {
            if (chunk_world.distanceToBox(local, world.chunkBox(key)) <= reach) level = @max(level, key.level);
        }
        return level;
    }
};

/// Where the ground is on a line down, asked in the middle of a tick.
const Plumb = struct {
    x: f32,
    z: f32,
    ground: f32 = 0,

    fn drop(ctx: *anyopaque, session: *Session) void {
        const self: *Plumb = @ptrCast(@alignCast(ctx));
        const hit = session.physics.?.raycast(math.vec3(self.x, 60, self.z), math.vec3(0, -1, 0), 200) orelse return;
        self.ground = hit.point[1];
    }
};

test "held_ground: the rock a hand holds stays as it is while the camera comes and goes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var plumb = Plumb{ .x = 21, .z = -34 };
    session.after_physics = .{ .ctx = &plumb, .call = Plumb.drop };
    defer session.after_physics = null;
    const place = [3]f32{ plumb.x, 0, plumb.z };
    fixture.look(.{ place[0] + 2, 20, place[2] });
    try session.ops().setPlayState(.playing);
    // As close as a camera comes: the hand takes hold there.
    try session.ops().step(1);
    fixture.look(.{ place[0], plumb.ground + 1, place[2] });
    try session.ops().step(1);
    const hold = [3]f32{ place[0], plumb.ground, place[2] };
    _ = try fixture.climber(hold);
    var worst: f32 = 0;
    var away: f32 = 0;
    for ([_][3]f32{ .{ 3, 2, 0 }, .{ -8, 6, 5 }, .{ 30, 10, -20 }, .{ -90, 40, 70 }, .{ 100, 30, 120 }, .{ 0, 1, 1 } }) |from| {
        fixture.look(.{ hold[0] + from[0], hold[1] + from[1], hold[2] + from[2] });
        // What is asked for in the step before is what a ray in this one meets.
        try session.ops().step(2);
        worst = @max(worst, @abs(plumb.ground - hold[1]));
        // The land is no finer for it a few metres on.
        away = @max(away, @as(f32, @floatFromInt(fixture.levelAround(.{ hold[0] + 40, hold[1], hold[2] }, 2))));
    }
    if (worst > 1e-3) std.debug.print("the rock under a hand moved by {d:.3} m\n", .{worst});
    try expect(worst <= 1e-3);
    try expect(away >= 3);
    // It lets go, and the land there is as coarse as any.
    fixture.look(.{ hold[0] - 90, hold[1] + 40, hold[2] + 70 });
    try session.ops().step(1);
    try expectEqual(@as(u8, 0), fixture.levelAround(hold, 0.4));
    const climber = session.findEntityByName("Climber").?;
    session.world.getComponentMut(climber, components.LimbIk).?.listMut()[0].release();
    try session.ops().step(1);
    try expect(fixture.levelAround(hold, 0.4) >= 3);
}

/// A script that sends a hand somewhere on one tick.
const Sender = struct {
    climber: api.Entity,
    to: [3]f32,

    fn send(ctx: *anyopaque, session: *Session) void {
        const self: *Sender = @ptrCast(@alignCast(ctx));
        const ik = session.world.getComponentMut(self.climber, components.LimbIk) orelse return;
        ik.listMut()[0].findNear(math.vec3(self.to[0], self.to[1], self.to[2]), math.vec3(0, -4, 0));
    }
};

test "held_ground: a hand sent to far rock meets it as fine as it stays, on the same tick" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var sender = Sender{ .climber = try fixture.climber(null), .to = .{ 60, 4, 60 } };
    fixture.look(.{ -80, 30, -80 });
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    try expect(fixture.levelAround(sender.to, 1) >= 3);
    session.after_physics = .{ .ctx = &sender, .call = Sender.send };
    defer session.after_physics = null;
    try session.ops().step(1);
    try expectEqual(@as(u8, 0), fixture.levelAround(.{ 60, 4, 60 }, 0.5));
    // The whole way of its cast, and no further than it needs to.
    try expectEqual(@as(u8, 0), fixture.levelAround(.{ 60, 6, 60 }, 0.5));
    try expect(fixture.levelAround(.{ 60, 4, 90 }, 2) >= 3);
    // Stopped, nobody holds on.
    try session.ops().setPlayState(.stopped);
    _ = session.pump();
    try expect(fixture.levelAround(sender.to, 1) >= 3);
}

test "held_ground: of a crowd that holds on, the nearest to the camera count" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const across = 12;
    _ = session.pump();
    var spots: [across * across][3]f32 = undefined;
    for (&spots, 0..) |*spot, index| {
        const column: f32 = @floatFromInt(index % across);
        const row: f32 = @floatFromInt(index / across);
        spot.* = .{ -90 + column * 16, 0, -90 + row * 16 };
        const local = procgen_ops.toLocal(session, fixture.land, spot.*);
        // The land stands three metres down.
        spot[1] = fixture.worldOf().surfacePoint(.{ local[0], 0, local[2] })[1] - 3;
        _ = try fixture.climber(spot.*);
    }
    fixture.look(.{ -95, 20, -95 });
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    var held: usize = 0;
    for (spots, 0..) |spot, index| {
        var nearer: usize = 0;
        const own = math.length3(math.vec3(spot[0] + 95, spot[1] - 20, spot[2] + 95))[0];
        for (spots) |other| nearer += @intFromBool(math.length3(math.vec3(other[0] + 95, other[1] - 20, other[2] + 95))[0] < own);
        const world = fixture.worldOf();
        const local = procgen_ops.toLocal(session, fixture.land, spot);
        for (world.wantedChunks()) |key| {
            const inside = chunk_world.distanceToBox(local, world.chunkBox(key)) == 0;
            if (!inside) continue;
            if (nearer < held_ground_ops.most) {
                errdefer std.debug.print("climber {d}, {d} nearer: level {d}\n", .{ index, nearer, key.level });
                try expectEqual(@as(u8, 0), key.level);
                held += 1;
            } else if (own > 60) try expect(key.level > 0);
        }
    }
    try expect(held > 0);
}

//! A `Terrain` on a height map through the Session's doors (docs/RENDERING.md
//! → "Height maps"): `zigame.terrain.*` answers from the map in a process that
//! never drew a frame, and a file that changes is read again.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const landscape = @import("../terrain/landscape.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const HeightMap = height_map.HeightMap;
const Transform = @import("../math/transform.zig").Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const side: u32 = 257;
const scale = height_map.Scale{ .size = 512, .height = 90 };
const land_json =
    \\{"Transform":{"position":[10,-5,20]},"Terrain":{"size":512,"height":90,"heightmap":"land.r16"}}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// What the file holds.
    map: HeightMap,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(std.testing.io, "proj/assets");
        var map = try HeightMap.init(allocator, side, try landscape.samples(allocator, side, .{}));
        errdefer map.deinit();
        var self = Fixture{ .tmp = tmp, .root = root, .session = undefined, .map = map };
        try self.writeMap("proj/assets/land.r16", map.samples);
        self.session = try self.open();
        return self;
    }

    fn open(self: *Fixture) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return session;
    }

    fn reopen(self: *Fixture) !void {
        const fresh = try self.open();
        self.session.deinit();
        self.session = fresh;
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.map.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn writeMap(self: *Fixture, path: []const u8, samples: []const u16) !void {
        const bytes = try allocator.alloc(u8, samples.len * 2);
        defer allocator.free(bytes);
        for (samples, 0..) |sample, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], sample, .little);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// The world height the file puts at a world point, for `land_json`.
    fn groundAt(self: *const Fixture, x: f32, z: f32) ?f32 {
        return (self.map.heightAt(scale, x - 10, z - 20) orelse return null) - 5;
    }

    fn evalNumber(self: *Fixture, source: []const u8) !?f32 {
        const result = try self.session.ops().eval(allocator, .{ .source = source });
        defer Session.freeEvalResult(allocator, result);
        if (result.err.len > 0) {
            std.debug.print("{s}: {s}\n", .{ source, result.err });
            return error.LuaEvalFailed;
        }
        return std.fmt.parseFloat(f32, result.value) catch null;
    }

    fn askHeight(self: *Fixture, x: f32, z: f32) !?f32 {
        var buffer: [96]u8 = undefined;
        return self.evalNumber(try std.fmt.bufPrint(&buffer, "return terrain.height({d}, {d})", .{ x, z }));
    }

    fn ball(self: *Fixture, x: f32, z: f32) !api.Entity {
        var buffer: [320]u8 = undefined;
        return self.session.ops().spawn(.{ .name = "Ball", .components_json = try std.fmt.bufPrint(
            &buffer,
            "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"RigidBody\":{{\"motion\":\"dynamic\"}},\"Collider\":{{\"shape\":\"sphere\",\"size\":[0.2,0.2,0.2]}}}}",
            .{ x, self.groundAt(x, z).? + 12, z },
        ) });
    }

    fn place(self: *Fixture, entity: api.Entity) [3]f32 {
        const position = self.session.world.getComponent(entity, Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }
};

test "height_terrain: a script reads the map's own height and normal before anything was drawn or stepped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.session.ops().spawn(.{ .name = "Land", .components_json = land_json });
    for ([_][2]f32{ .{ 10, 20 }, .{ -240, 270 }, .{ 133.7, -91.2 } }) |spot| {
        const height = (try fixture.askHeight(spot[0], spot[1])) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(fixture.groundAt(spot[0], spot[1]).?, height, 0.001);
        var buffer: [96]u8 = undefined;
        const up = (try fixture.evalNumber(try std.fmt.bufPrint(&buffer, "return terrain.normal({d}, {d}).y", .{ spot[0], spot[1] }))).?;
        try std.testing.expectApproxEqAbs(fixture.map.normalAt(scale, spot[0] - 10, spot[1] - 20).?[1], up, 0.001);
    }
    // Off the square there is no ground.
    try expectEqual(@as(?f32, null), try fixture.askHeight(300, 0));
}

test "height_terrain: a map that is not there leaves no ground, and the game goes on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json =
        \\{"Transform":{},"Terrain":{"size":512,"height":90,"heightmap":"nowhere.r16"}}
    });
    const ball = try fixture.ball(10, 20);
    try expectEqual(@as(?f32, null), try fixture.askHeight(0, 0));
    try ops.setPlayState(.playing);
    try ops.step(120);
    // No map, and no noise in its place either: it fell.
    try expect(fixture.place(ball)[1] < fixture.groundAt(10, 20).?);
}

test "height_terrain: a file that changed is read again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Land", .components_json = land_json });
    const before = (try fixture.askHeight(10, 20)).?;
    try ops.setPlayState(.playing);
    try ops.step(2);

    // Every sample a quarter of the height lower.
    for (fixture.map.samples) |*sample| sample.* = @intCast(@as(u32, sample.*) * 3 / 4);
    try fixture.writeMap("proj/assets/land.r16", fixture.map.samples);
    height_terrain_ops.onAssetChanged(fixture.session, "assets/other.r16");
    try std.testing.expectApproxEqAbs(before, (try fixture.askHeight(10, 20)).?, 0.0001);
    height_terrain_ops.onAssetChanged(fixture.session, "assets/land.r16");
    const after = (try fixture.askHeight(10, 20)).?;
    try std.testing.expectApproxEqAbs((before + 5) * 0.75 - 5, after, 0.01);
    try ops.step(1);
    // The old map is gone.
    try expectEqual(@as(usize, 1), fixture.session.procgen.height_maps.maps.items.len);
}

//! The copies of a `ModelScatter`, put in and taken out one by one (`copies_ops.zig`).
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const places = @import("../assets/places.zig");
const fixtures = @import("../assets/fixtures.zig");
const Project = @import("../project/project.zig").Project;
const Session = @import("ops.zig").Session;
const api = @import("api.zig");

const testing = std.testing;
const allocator = testing.allocator;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    session: *Session,
    stones: api.Entity,

    fn init(place: []const u8) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "yard" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "yard", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(testing.io, "yard/assets");
        // Its own middle is a metre above its foot.
        const mesh = try fixtures.boxGlb(allocator, .{ 0.5, 1, 0.5 });
        defer allocator.free(mesh);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "yard/assets/post.glb", .data = mesh });
        const session = try Session.open(allocator, testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var text: [300]u8 = undefined;
        const stones = try session.ops().spawn(.{ .name = "Old Posts", .components_json = try std.fmt.bufPrint(&text, "{{\"Transform\":{{{s}}},\"ModelScatter\":{{\"mesh\":\"assets/post.glb\",\"solid\":true}}}}", .{place}) });
        return .{ .tmp = tmp, .root = root, .session = session, .stones = stones };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ask(self: *Fixture, request: api.CopiesRequest) !api.Copies {
        var whole = request;
        whole.entity = self.stones;
        whole.checkpoint = false;
        return self.session.ops().copies(allocator, whole);
    }

    fn expectRefused(self: *Fixture, request: api.CopiesRequest, word: []const u8) !void {
        const got = try self.ask(request);
        defer got.deinit();
        errdefer std.debug.print("said: {s}\n", .{got.refused});
        try testing.expect(std.mem.indexOf(u8, got.refused, word) != null);
    }
};

fn expectNear(wanted: [3]f32, got: [3]f32) !void {
    for (wanted, got) |one, other| try testing.expectApproxEqAbs(one, other, 0.002);
}

test "copies are placed, told of and removed in the level's own metres, however the entity stands" {
    var fixture = try Fixture.init("\"position\":[10,2,-5],\"rotation\":[0,0.6,0,0.8],\"scale\":[2,2,2]");
    defer fixture.deinit();
    const session = fixture.session;
    {
        const placed = try fixture.ask(.{ .entity = 0, .standing = true, .place = &.{
            .{ .position = .{ 0, 0, 0 } },
            .{ .position = .{ 30, 1, 4 }, .rotation = .{ 0, 40, 0 }, .scale = .{ 1, 3, 1 } },
            .{ .position = .{ 31, 1, 4 } },
        } });
        defer placed.deinit();
        try testing.expectEqualStrings("", placed.refused);
        try testing.expectEqual(3, placed.placed);
        try testing.expectEqual(3, placed.total);
        try testing.expect(placed.is_new);
        try testing.expectEqualStrings("assets/old-posts.places", placed.file);
    }
    try testing.expectEqualStrings("assets/old-posts.places", session.world.getComponent(fixture.stones, components.ModelScatter).?.getPlaces());
    const told = try fixture.ask(.{ .entity = 0, .most_listed = 2, .around = .{ .center = .{ 30, 4, 4 }, .radius = 5 } });
    defer told.deinit();
    try testing.expectEqual(2, told.found);
    try testing.expectEqual(3, told.total);
    // It stands on the ground: a post three times as high has its middle three metres up.
    try testing.expectEqual(1, told.rows[0].index);
    try expectNear(.{ 30, 4, 4 }, told.rows[0].position);
    try expectNear(.{ 0, 40, 0 }, told.rows[0].rotation);
    try expectNear(.{ 1, 3, 1 }, told.rows[0].scale);
    try expectNear(.{ 31, 2, 4 }, told.rows[1].position);
    // Physics has it where it was asked for.
    _ = session.pump();
    const hit = session.physics.?.raycast(math.vec3(30, 20, 4), math.vec3(0, -1, 0), 40) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 7), hit.point[1], 0.01);

    const one = try fixture.ask(.{ .entity = 0, .nearest_only = true, .remove = .{ .center = .{ 30.6, 2, 4 }, .radius = 3 } });
    defer one.deinit();
    try testing.expectEqual(1, one.removed);
    try testing.expectEqual(2, one.total);
    const rest = try fixture.ask(.{ .entity = 0, .most_listed = 10 });
    defer rest.deinit();
    try expectNear(.{ 30, 4, 4 }, rest.rows[1].position);
    const all = try fixture.ask(.{ .entity = 0, .remove = .{ .center = .{ 0, 0, 0 }, .radius = 100 } });
    defer all.deinit();
    try testing.expectEqual(2, all.removed);
    try testing.expectEqual(0, all.total);
    _ = session.pump();
    try testing.expect(session.physics.?.raycast(math.vec3(30, 20, 4), math.vec3(0, -1, 0), 40) == null);
}

test "the nearest copy is the one a point is on, not the one whose own point is closer" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    (try fixture.ask(.{ .entity = 0, .standing = true, .place = &.{
        .{ .position = .{ 0, 0, 0 }, .scale = .{ 20, 4, 20 } },
        .{ .position = .{ 11, 0, 0 } },
    } })).deinit();
    // On the wall of the large one, a metre and a half from the small.
    const one = try fixture.ask(.{ .entity = 0, .nearest_only = true, .remove = .{ .center = .{ 9.9, 1, 0 }, .radius = 2 } });
    defer one.deinit();
    try testing.expectEqual(1, one.removed);
    const rest = try fixture.ask(.{ .entity = 0, .most_listed = 10 });
    defer rest.deinit();
    try testing.expectEqual(1, rest.rows.len);
    try expectNear(.{ 11, 1, 0 }, rest.rows[0].position);
}

test "a new file has a name that Windows makes a file of" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    const session = fixture.session;
    const at = [_]api.Copy{.{ .position = .{ 1, 0, 1 } }};
    for ([_][]const u8{ "CON", "aux", "Con Man" }, [_][]const u8{ "assets/con-copies.places", "assets/aux-copies.places", "assets/con-man.places" }) |name, wanted| {
        const stones = try session.ops().spawn(.{ .name = name, .components_json = "{\"Transform\":{},\"ModelScatter\":{\"mesh\":\"assets/post.glb\"}}" });
        const got = try session.ops().copies(allocator, .{ .entity = stones, .place = &at, .checkpoint = false });
        defer got.deinit();
        try testing.expectEqualStrings(wanted, got.file);
        try testing.expect(session.project.exists(wanted));
    }
}

test "copies that can't be are refused, and the file stays as it was" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    const session = fixture.session;
    const at = [_]api.Copy{.{ .position = .{ 1, 0, 1 } }};
    (try fixture.ask(.{ .entity = 0, .place = &at })).deinit();
    const before = try session.project.readFile(allocator, "assets/old-posts.places", places.max_bytes);
    defer allocator.free(before);
    try fixture.expectRefused(.{ .entity = 0, .place = &.{.{ .position = .{ 1e30, 0, 0 } }} }, "more than 1,000 km");
    try fixture.expectRefused(.{ .entity = 0, .place = &.{ at[0], .{ .position = .{ 0, 0, -1_000_100 } } } }, "copy 1 stands more than 1,000 km from entity");
    try fixture.expectRefused(.{ .entity = 0, .place = &.{.{ .position = .{ 0, 0, 0 }, .rotation = .{ std.math.nan(f32), 0, 0 } }} }, "copy 0 has a number that is none");
    try fixture.expectRefused(.{ .entity = 0, .place = &.{ at[0], .{ .position = .{ 0, 0, 0 }, .scale = .{ 1, 0, 1 } } } }, "copy 1 has");
    try fixture.expectRefused(.{ .entity = 0, .remove = .{ .center = .{ 0, 0, 0 }, .radius = -1 }, .place = &at }, "radius");
    try session.ops().setPlayState(.playing);
    try fixture.expectRefused(.{ .entity = 0, .place = &at }, "stop the game");
    try session.ops().setPlayState(.stopped);
    session.world.getComponentMut(fixture.stones, components.Transform).?.scale = math.vec3(1, 0, 1);
    try fixture.expectRefused(.{ .entity = 0, .place = &at }, "scale of 0");
    session.world.getComponentMut(fixture.stones, components.Transform).?.scale = math.vec3(1, 1, 1);
    const after = try session.project.readFile(allocator, "assets/old-posts.places", places.max_bytes);
    defer allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    // What is no places file isn't written over.
    try session.project.writeFile("assets/old-posts.places", "my shopping list");
    try fixture.expectRefused(.{ .entity = 0, .place = &at }, "left as it is");
    session.world.getComponentMut(fixture.stones, components.ModelScatter).?.setPlaces("project.json");
    try fixture.expectRefused(.{ .entity = 0, .place = &at }, "no .places file");
    const bare = try session.ops().spawn(.{ .name = "Bare", .components_json = "{\"Transform\":{}}" });
    const none = try session.ops().copies(allocator, .{ .entity = bare });
    defer none.deinit();
    try testing.expect(std.mem.indexOf(u8, none.refused, "no ModelScatter") != null);
}

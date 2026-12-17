//! `place` (run 6): a table of entities and prefab instances into a scene in
//! one call, through the scene and prefab passes, with one checkpoint; a group
//! replaces its own last run and never a hand-placed entity; a screen is
//! written whole into a `ui/` file; a refused row leaves everything as it was.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const place_ops = @import("place_ops.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(options: struct { git: bool = false }) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        if (options.git) {
            try test_project.createWithGit(root, "empty", "proj");
        } else {
            var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
            project.deinit();
        }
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

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn read(self: *Fixture, path: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, path, 1 << 22);
    }

    fn named(self: *Fixture, name: []const u8) ?Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            if (std.mem.eql(u8, self.session.world.getName(entity) orelse "", name)) return entity;
        }
        return null;
    }

    fn checkpoints(self: *Fixture) !usize {
        const log = try self.ops().history(allocator, .{});
        defer log.deinit();
        return log.checkpoints.len;
    }

    fn newestSubject(self: *Fixture, buffer: []u8) ![]const u8 {
        const log = try self.ops().history(allocator, .{});
        defer log.deinit();
        const subject = log.checkpoints[0].subject;
        @memcpy(buffer[0..subject.len], subject);
        return buffer[0..subject.len];
    }
};

/// A table of `count` tree rows, `[{"prefab":…,"position":…,"rotation":…,"scale":…}, …]`.
fn treeRows(how_many: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("[");
    for (0..how_many) |index| {
        if (index > 0) try out.writer.writeAll(",");
        try out.writer.print("{{\"prefab\":\"prefabs/tree.json\",\"position\":[{d},0,-5],\"rotation\":[0,{d},0],\"scale\":1.5}}", .{ index * 2, index * 9 });
    }
    try out.writer.writeAll("]");
    return out.toOwnedSlice();
}

fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

test "place puts forty prefab instances into the open scene as one checkpoint, and placing the group again replaces only its own" {
    var fixture = try Fixture.init(.{ .git = true });
    defer fixture.deinit();
    // A tree prefab, and the one it was made from stays as a hand-placed tree.
    const tree = try fixture.ops().spawn(.{ .name = "Tree", .components_json = "{\"Transform\":{}}" });
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = tree, .checkpoint = true });
    Session.freeMadePrefab(allocator, made);
    const before = try fixture.checkpoints();

    const forty = try treeRows(40);
    defer allocator.free(forty);
    const placed = try fixture.ops().place(allocator, .{ .group = "Tree", .entities_json = forty });
    defer placed.deinit();
    try expectEqualStrings("", placed.refused);
    try expectEqualStrings("scenes/main.json", placed.scene);
    try expect(placed.live);
    try expectEqual(@as(usize, 40), placed.rows);
    try expectEqual(@as(usize, 40), placed.roots.len);
    try expectEqual(@as(usize, 0), placed.removed);
    try expect(placed.commit.len > 0);

    // In the world: Tree 1 … Tree 40 where the rows said, and the hand-placed Tree.
    try expect(fixture.named("Tree") != null);
    const tenth = fixture.named("Tree 10").?;
    const transform = fixture.session.world.getComponent(tenth, components.Transform).?;
    try expect(transform.position[0] == 18 and transform.position[2] == -5 and transform.scale[1] == 1.5);
    // Turned 81 degrees about Y.
    const forward = math.rotate(transform.rotation, math.vec3(0, 0, -1));
    try expect(@abs(forward[0] - (-@sin(std.math.degreesToRadians(@as(f32, 81))))) < 1e-4);

    // In the file: forty-one instance entries, through the prefab pass.
    const text = try fixture.read("scenes/main.json");
    defer allocator.free(text);
    try expectEqual(@as(usize, 41), count(text, "\"prefabs/tree.json\""));
    try expect(count(text, "\"Tree 40\"") == 1);

    // ONE checkpoint for the forty.
    try expectEqual(before + 1, try fixture.checkpoints());
    var subject: [128]u8 = undefined;
    try expectEqualStrings("edit: Placed 40 Tree in scenes/main.json", try fixture.newestSubject(&subject));

    // Again with three: the forty go, the hand-placed Tree stays.
    const three = try treeRows(3);
    defer allocator.free(three);
    const again = try fixture.ops().place(allocator, .{ .group = "Tree", .entities_json = three });
    defer again.deinit();
    try expectEqualStrings("", again.refused);
    try expectEqual(@as(usize, 40), again.removed);
    try expect(fixture.named("Tree 3") != null and fixture.named("Tree 4") == null and fixture.named("Tree") != null);
    const resaved = try fixture.read("scenes/main.json");
    defer allocator.free(resaved);
    try expectEqual(@as(usize, 4), count(resaved, "\"prefabs/tree.json\""));
}

test "place writes a whole screen into a ui file that is not loaded, children nested, and clear replaces it" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const live_before = fixture.session.world.entityCount();
    const screen =
        \\[{"name":"Title","components":{"Screen":{}},"children":[
        \\  {"name":"Menu","components":{"Panel":{}},"children":[
        \\    {"name":"Heading","components":{"Text":{"text":"Sunset Isles"}}},
        \\    {"name":"Start","components":{"Button":{"label":"Start"}}}]}]}]
    ;
    const placed = try fixture.ops().place(allocator, .{ .scene = "ui/title.json", .clear = true, .entities_json = screen, .checkpoint = false });
    defer placed.deinit();
    try expectEqualStrings("", placed.refused);
    try expect(!placed.live);
    try expectEqual(@as(usize, 1), placed.rows);
    try expectEqual(@as(usize, 4), placed.entities);
    // The live world is not touched.
    try expectEqual(live_before, fixture.session.world.entityCount());

    // Again with clear: still the one screen, its text new.
    const changed = try std.mem.replaceOwned(u8, allocator, screen, "Sunset Isles", "Sunset Isles II");
    defer allocator.free(changed);
    const again = try fixture.ops().place(allocator, .{ .scene = "ui/title.json", .clear = true, .entities_json = changed, .checkpoint = false });
    defer again.deinit();
    try expectEqualStrings("", again.refused);
    try expect(again.removed >= 4);

    // It loads as a scene: the four, nested as the rows said.
    try fixture.ops().loadScene("ui/title.json");
    const world = &fixture.session.world;
    try expectEqual(@as(usize, 4), world.entityCount());
    const menu = fixture.named("Menu").?;
    try expectEqual(fixture.named("Title").?, world.getParent(menu).?);
    try expectEqual(menu, world.getParent(fixture.named("Start").?).?);
    const heading = world.getComponent(fixture.named("Heading").?, components.Text).?;
    try expectEqualStrings("Sunset Isles II", heading.text[0..heading.text_len]);
}

test "place into another level writes its prefab rows as instance entries, aimed, and leaves the open scene alone" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const tree = try fixture.ops().spawn(.{ .name = "Tree", .components_json = "{\"Transform\":{}}" });
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = tree });
    Session.freeMadePrefab(allocator, made);
    const main_before = try fixture.read("scenes/main.json");
    defer allocator.free(main_before);
    const rows =
        \\[{"prefab":"prefabs/tree.json","name":"Oak","position":[4,0,4],"look_at":[0,3,0],"flat":true},
        \\ {"name":"Camera","position":[0,5,8],"look_at":[0,0,0],"components":{"Camera":{}}}]
    ;
    const placed = try fixture.ops().place(allocator, .{ .scene = "scenes/level2.json", .entities_json = rows, .checkpoint = false });
    defer placed.deinit();
    try expectEqualStrings("", placed.refused);
    try expect(!placed.live);
    const text = try fixture.read("scenes/level2.json");
    defer allocator.free(text);
    try expectEqual(@as(usize, 1), count(text, "\"prefabs/tree.json\""));
    // The open scene's file is untouched.
    const main_after = try fixture.read("scenes/main.json");
    defer allocator.free(main_after);
    try expectEqualStrings(main_before, main_after);

    // Loaded, the oak faces the origin level and the camera looks down at it.
    try fixture.ops().loadScene("scenes/level2.json");
    const world = &fixture.session.world;
    const oak = hierarchy.worldTransform(world, fixture.named("Oak").?);
    const oak_forward = math.rotate(oak.rotation, math.vec3(0, 0, -1));
    try expect(@abs(oak_forward[1]) < 1e-4 and oak_forward[0] < -0.7 and oak_forward[2] < -0.7);
    const camera = hierarchy.worldTransform(world, fixture.named("Camera").?);
    const camera_forward = math.rotate(camera.rotation, math.vec3(0, 0, -1));
    try expect(camera_forward[1] < -0.5 and camera_forward[2] < -0.8);
}

test "a refused row names itself and changes nothing: no entity, no file, no checkpoint" {
    var fixture = try Fixture.init(.{ .git = true });
    defer fixture.deinit();
    const live_before = fixture.session.world.entityCount();
    const file_before = try fixture.read("scenes/main.json");
    defer allocator.free(file_before);
    const checkpoints_before = try fixture.checkpoints();

    const Case = struct { request: api.PlaceRequest, says: []const u8 };
    const cases = [_]Case{
        .{ .request = .{ .entities_json = "[{\"name\":\"A\"},{\"name\":\"B\",\"positon\":[1,2,3]}]" }, .says = "row 2: \"positon\" is not a row key" },
        .{ .request = .{ .entities_json = "[{\"name\":\"A\",\"components\":{\"Helth\":{}}}]" }, .says = "row 1: unknown component \"Helth\"" },
        .{ .request = .{ .entities_json = "[{\"name\":\"A\",\"children\":[{\"components\":{}}]}]" }, .says = "row 1.1: give it a name" },
        .{ .request = .{ .group = "Rock", .entities_json = "[{\"name\":\"Boulder\"}]" }, .says = "row 1: with group, rows are named" },
        .{ .request = .{ .entities_json = "[{\"prefab\":\"prefabs/nope.json\"}]" }, .says = "row 1: prefab prefabs/nope.json" },
        .{ .request = .{ .entities_json = "[{\"name\":\"A\",\"standing\":true}]" }, .says = "row 1: standing needs a position" },
        .{ .request = .{ .entities_json = "[{\"name\":\"A\",\"scale\":0}]" }, .says = "row 1: scale is a number above 0" },
        .{ .request = .{ .entities_json = "{\"name\":\"A\"}" }, .says = "entities: an array of rows" },
        .{ .request = .{ .scene = "../escape.json", .entities_json = "[]" }, .says = "is not a project scene file" },
        .{ .request = .{ .scene = "levels/x.json", .entities_json = "[]" }, .says = "is not under scenes/ or ui/" },
        // A file that EXISTS is not therefore a scene: project.json (or a
        // prefab, or a hash-pinned package's prefab) was written over.
        .{ .request = .{ .scene = "project.json", .entities_json = "[{\"name\":\"A\"}]" }, .says = "is not under scenes/ or ui/" },
    };
    for (cases) |case| {
        const placed = try fixture.ops().place(allocator, case.request);
        defer placed.deinit();
        if (std.mem.indexOf(u8, placed.refused, case.says) == null) {
            std.debug.print("\nwanted \"{s}\" in \"{s}\"\n", .{ case.says, placed.refused });
            return error.TestUnexpectedResult;
        }
    }
    // While the game plays, nothing.
    try fixture.ops().setPlayState(.playing);
    const playing = try fixture.ops().place(allocator, .{ .entities_json = "[{\"name\":\"A\"}]" });
    defer playing.deinit();
    try expect(std.mem.startsWith(u8, playing.refused, "stop the game first"));
    try fixture.ops().setPlayState(.stopped);

    try expectEqual(live_before, fixture.session.world.entityCount());
    const file_after = try fixture.read("scenes/main.json");
    defer allocator.free(file_after);
    try expectEqualStrings(file_before, file_after);
    try expectEqual(checkpoints_before, try fixture.checkpoints());
    try expect(place_ops.isGroupName("Tree 12", "Tree") and !place_ops.isGroupName("Tree", "Tree") and !place_ops.isGroupName("Tree 1b", "Tree") and !place_ops.isGroupName("Trees 1", "Tree"));
}

test "with two scenes loaded, place into the one not active: its file gets the rows, the active one's does not" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const made = try fixture.ops().place(allocator, .{ .scene = "scenes/level2.json", .entities_json = "[{\"name\":\"Gate\"}]", .checkpoint = false });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try fixture.ops().loadSceneWith(.{ .path = "scenes/level2.json", .mode = .additive });

    const placed = try fixture.ops().place(allocator, .{ .scene = "scenes/level2.json", .group = "Coin", .entities_json = "[{\"position\":[1,1,0]},{\"position\":[2,1,0]}]", .checkpoint = false });
    defer placed.deinit();
    try expectEqualStrings("", placed.refused);
    try expect(placed.live);
    try expect(fixture.named("Coin 2") != null);
    const level2 = try fixture.read("scenes/level2.json");
    defer allocator.free(level2);
    try expect(count(level2, "\"Coin 1\"") == 1 and count(level2, "\"Gate\"") == 1);
    const main = try fixture.read("scenes/main.json");
    defer allocator.free(main);
    try expect(count(main, "Coin") == 0);
}

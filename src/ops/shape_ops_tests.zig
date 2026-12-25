//! `blend_shapes` on a real session (docs/RENDERING.md → "Animation" → "Morph
//! targets"): the shapes of a model named, worn and taken off, kept in the scene and
//! in the one Stop goes back to, and every refusal in words with nothing changed.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const shape_ops = @import("shape_ops.zig");
const components = @import("../components/mod.zig");
const face_fixture = @import("../assets/face_fixture.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A head of 200 shapes under a parent, and a box.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    hero: api.Entity,
    head: api.Entity,

    fn init(model: face_fixture.Options) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        {
            var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
            defer project.deinit();
            const glb = try face_fixture.glb(allocator, model);
            defer allocator.free(glb);
            try project.writeFile("assets/face.glb", glb);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        const hero = try ops.spawn(.{ .name = "Hero", .components_json = "{\"Transform\":{}}" });
        const head = try ops.spawn(.{ .name = "Head", .parent = hero, .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/face.glb\"}}" });
        return .{ .tmp = tmp, .root = root, .session = session, .hero = hero, .head = head };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn wear(self: *Fixture, request: api.BlendShapesRequest) !api.BlendShapesReport {
        return self.session.ops().blendShapes(allocator, request);
    }

    fn worn(self: *Fixture) ?*const components.BlendShapes {
        return self.session.world.getComponent(self.head, components.BlendShapes);
    }

    /// The reason `request` is refused, checked to have changed nothing.
    fn refused(self: *Fixture, request: api.BlendShapesRequest, words: []const u8) !void {
        const before = if (self.worn()) |there| there.* else null;
        var report = try self.wear(request);
        defer report.deinit();
        errdefer std.debug.print("\nrefused: \"{s}\", wanted \"{s}\"\n", .{ report.refused, words });
        try expect(!report.ok and !report.changed);
        try expect(std.mem.indexOf(u8, report.refused, words) != null);
        try expectEqual(before, if (self.worn()) |there| there.* else null);
    }
};

test "with the entity alone it names the model's shapes and changes nothing, and it finds the model under a parent" {
    var fixture = try Fixture.init(.{ .band = true });
    defer fixture.deinit();
    var report = try fixture.wear(.{ .entity = fixture.hero });
    defer report.deinit();
    try expect(report.ok and !report.changed);
    try expectEqual(fixture.head, report.entity);
    try expectEqualStrings("assets/face.glb", report.model);
    try expectEqual(@as(u32, 201), report.shape_count);
    try expectEqual(@as(u32, 200), report.most_in_part);
    try expectEqualStrings("BandOnly", report.shapes[0]);
    try expectEqualStrings("Shape200", report.shapes[200]);
    try expect(fixture.worn() == null);
    var some = try fixture.wear(.{ .entity = fixture.head, .filter = "shape19" });
    defer some.deinit();
    try expectEqual(@as(usize, 10), some.shapes.len);
}

test "shapes are worn by name and by number, more of them on top, and taken off with 0 and null" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    var first = try fixture.wear(.{ .entity = fixture.head, .shapes_json = "{\"Shape105\":0.5,\"Shape002\":1,\"180\":0.25}" });
    defer first.deinit();
    try expect(first.ok and first.changed);
    try expectEqual(@as(usize, 3), first.worn.len);
    try expectEqual(@as(f32, 0.5), fixture.worn().?.weight("Shape105"));
    // The same again changes nothing.
    var again = try fixture.wear(.{ .entity = fixture.head, .shapes_json = "{\"Shape105\":0.5}" });
    defer again.deinit();
    try expect(again.ok and !again.changed);
    var less = try fixture.wear(.{ .entity = fixture.head, .shapes_json = "{\"Shape002\":0,\"180\":null,\"Shape007\":1}" });
    defer less.deinit();
    try expectEqual(@as(usize, 2), fixture.worn().?.list().len);
    var only = try fixture.wear(.{ .entity = fixture.head, .shapes_json = "{\"Shape200\":1}", .only = true, .replace = true });
    defer only.deinit();
    try expectEqual(@as(usize, 1), fixture.worn().?.list().len);
    try expect(fixture.worn().?.replace);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try shape_ops.writeText(&text.writer, &only, false);
    try expect(std.mem.indexOf(u8, text.written(), "Head (entity ") != null);
    try expect(std.mem.indexOf(u8, text.written(), "worn by hand, in place of what clips and the file wear: Shape200 1\n") != null);
}

test "what it can't do it says, and changes nothing" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    var there = try fixture.wear(.{ .entity = fixture.head, .shapes_json = "{\"Shape001\":1}" });
    defer there.deinit();
    const box = try fixture.session.ops().spawn(.{ .name = "Box", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    try fixture.refused(.{ .entity = 9999 }, "there is no entity 9999");
    try fixture.refused(.{ .entity = box }, "draws no model with shapes");
    // One that is right does not land where another is wrong.
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "{\"Shape002\":1,\"shape130\":1}" }, "no shape called \"shape130\" (did you mean \"Shape");
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "{\"200\":1}" }, "has a shape 200: the most one has is 200, counted from 0");
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "{\"Shape002\":\"much\"}" }, "how much of \"Shape002\" is worn is a number");
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "[1,2]" }, "is a JSON object");
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "{" }, "is a JSON object");
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "{\"Shape002\":1e300}" }, "must be a number");
}

test "what an agent has worn while the game plays is there after Stop, what the game wore itself is not" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const ops = fixture.session.agentOps();
    try ops.setPlayState(.playing);
    try fixture.session.world.setComponent(fixture.head, components.BlendShapes, .{});
    try fixture.session.world.getComponentMut(fixture.head, components.BlendShapes).?.set("Shape003", 1);
    var report = try ops.blendShapes(allocator, .{ .entity = fixture.head, .shapes_json = "{\"Shape130\":0.75}" });
    defer report.deinit();
    try expect(report.changed);
    try expectEqual(@as(usize, 2), fixture.worn().?.list().len);
    try ops.setPlayState(.stopped);
    try expectEqual(@as(usize, 1), fixture.worn().?.list().len);
    try expectEqual(@as(f32, 0.75), fixture.worn().?.weight("Shape130"));
}

/// Every shape of the head by its own weight, the way a script would have it in the
/// middle of a word.
fn midWord() !components.BlendShapes {
    var worn = components.BlendShapes{};
    var buffer: [16]u8 = undefined;
    for (0..200) |shape| try worn.set(face_fixture.nameOf(&buffer, shape), 0.0031 * @as(f32, @floatFromInt(shape + 1)));
    return worn;
}

test "a game saved in the middle of a word, and a scene, come back with every shape as it was" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    const word = try midWord();

    // The scene's own file.
    try session.world.setComponent(fixture.head, components.BlendShapes, word);
    try session.world.setComponent(fixture.head, components.Persist, .{});
    try ops.saveScene(session.project.defaultScenePath());
    try session.world.setComponent(fixture.head, components.BlendShapes, .{});
    try session.loadDefaultScene();
    fixture.head = session.findEntityByName("Head").?;
    try expectEqual(word, fixture.worn().?.*);

    // A save of the player's.
    try ops.setPlayState(.playing);
    session.world.getComponentMut(fixture.head, components.BlendShapes).?.clear();
    try session.world.getComponentMut(fixture.head, components.BlendShapes).?.set("Shape150", 0.625);
    try ops.saveGame(.{ .slot = "word" });
    try session.world.setComponent(fixture.head, components.BlendShapes, word);
    try ops.loadGame("word");
    fixture.head = session.findEntityByName("Head").?;
    try expectEqual(@as(usize, 1), fixture.worn().?.list().len);
    try expectEqual(@as(f32, 0.625), fixture.worn().?.weight("Shape150"));
}

test "a model whose shapes have no names is worn by number, and a project made with 1.0 hears what its clips don't reach" {
    var fixture = try Fixture.init(.{ .unnamed = true });
    defer fixture.deinit();
    fixture.session.world.wears_every_shape = false;
    var report = try fixture.wear(.{ .entity = fixture.head, .shapes_json = "{\"130\":1}" });
    defer report.deinit();
    try expect(report.ok and report.held_back);
    try expectEqual(@as(u32, 0), report.shape_count);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try shape_ops.writeText(&text.writer, &report, false);
    try expect(std.mem.indexOf(u8, text.written(), "200 shapes without names") != null);
    try expect(std.mem.indexOf(u8, text.written(), "on wear_every_shape") != null);
    try fixture.refused(.{ .entity = fixture.head, .shapes_json = "{\"Smile\":1}" }, "names none of its shapes: say a shape's number, 0 to 199");
}

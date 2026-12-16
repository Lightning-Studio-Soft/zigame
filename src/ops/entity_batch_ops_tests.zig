//! Many entities in one call: `get_entities` reads many entities with their components'
//! fields, `edit_entities` applies a list of edits all or nothing, and a batch leaves the
//! same scene and digest as the same rows called one by one.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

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

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// The scene as its file would hold it.
    fn scene(self: *Fixture) ![]u8 {
        return self.ops().sceneJson(allocator);
    }

    /// Five balls under a rack, a cue and a table: what the rows below edit.
    fn pool(self: *Fixture) !Pool {
        const ops_door = self.ops();
        var made: Pool = undefined;
        made.table = try ops_door.spawn(.{ .name = "Table", .components_json = "{\"Transform\":{\"scale\":[4,0.2,2]}}" });
        made.rack = try ops_door.spawn(.{ .name = "Rack", .components_json = "{\"Transform\":{}}" });
        for (&made.balls, 0..) |*ball, index| {
            var name_buffer: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "Ball {d}", .{index + 1});
            ball.* = try ops_door.spawn(.{ .name = name, .components_json = "{\"Transform\":{}}", .parent = made.rack });
        }
        made.cue = try ops_door.spawn(.{ .name = "Cue", .components_json = "{\"Transform\":{\"position\":[0,1,3]}}" });
        return made;
    }
};

const Pool = struct {
    table: Entity,
    rack: Entity,
    balls: [5]Entity,
    cue: Entity,
};

/// The rows both doors apply, written for `pool`'s ids.
fn poolRows(buffer: []u8, made: Pool) ![]const u8 {
    return std.fmt.bufPrint(buffer,
        \\[
        \\ {{"entity":{d},"component":"Transform","fields":{{"position":[0.5,1,0]}}}},
        \\ {{"entity":{d},"component":"Transform","fields":{{"position":[0.7,1,0.1],"scale":[0.5,0.5,0.5]}}}},
        \\ {{"do":"set_component","entity":{d},"component":"MeshRenderer","fields":{{"mesh":"sphere"}}}},
        \\ {{"do":"set_component","entity":{d},"component":"RigidBody","fields":{{"mass":0.17}}}},
        \\ {{"do":"remove_component","entity":{d},"component":"RigidBody"}},
        \\ {{"do":"rename","entity":{d},"name":"Eight ball"}},
        \\ {{"do":"destroy","entity":{d}}},
        \\ {{"do":"spawn","name":"Chalk","components":{{"Transform":{{"position":[1,1,1]}}}},"parent":{d}}},
        \\ {{"do":"spawn","name":"Pocket"}}
        \\]
    , .{ made.balls[0], made.balls[1], made.balls[2], made.balls[2], made.balls[2], made.balls[3], made.cue, made.table });
}

test "edit_entities leaves the same scene and digest as the same rows called one by one, in order" {
    var singles = try Fixture.init();
    defer singles.deinit();
    var batch = try Fixture.init();
    defer batch.deinit();
    const one_by_one = try singles.pool();
    const at_once = try batch.pool();
    try expectEqual(one_by_one, at_once);

    // One by one, through the single ops.
    const ops_door = singles.ops();
    try ops_door.setComponent(.{ .entity = one_by_one.balls[0], .component = "Transform", .fields_json = "{\"position\":[0.5,1,0]}" });
    try ops_door.setComponent(.{ .entity = one_by_one.balls[1], .component = "Transform", .fields_json = "{\"position\":[0.7,1,0.1],\"scale\":[0.5,0.5,0.5]}" });
    try ops_door.setComponent(.{ .entity = one_by_one.balls[2], .component = "MeshRenderer", .fields_json = "{\"mesh\":\"sphere\"}" });
    try ops_door.setComponent(.{ .entity = one_by_one.balls[2], .component = "RigidBody", .fields_json = "{\"mass\":0.17}" });
    try ops_door.removeComponent(one_by_one.balls[2], "RigidBody");
    try ops_door.rename(one_by_one.balls[3], "Eight ball");
    try ops_door.destroy(one_by_one.cue);
    const chalk = try ops_door.spawn(.{ .name = "Chalk", .components_json = "{\"Transform\":{\"position\":[1,1,1]}}", .parent = one_by_one.table });
    const pocket = try ops_door.spawn(.{ .name = "Pocket" });

    // At once.
    var buffer: [2048]u8 = undefined;
    const edited = try batch.ops().editEntities(allocator, .{ .edits_json = try poolRows(&buffer, at_once) });
    defer edited.deinit();
    try expectEqualStrings("", edited.refused);
    try expectEqual(@as(usize, 9), edited.rows);
    try expectEqual(@as(usize, 2), edited.spawned.len);
    try expectEqual(chalk, edited.spawned[0]);
    try expectEqual(pocket, edited.spawned[1]);

    const want = try singles.scene();
    defer allocator.free(want);
    const got = try batch.scene();
    defer allocator.free(got);
    try expectEqualStrings(want, got);
    try expectEqual(singles.session.stateDigest(), batch.session.stateDigest());

    // The one line the doors answer counts what the rows did.
    const summary = try edited.summary(allocator);
    defer allocator.free(summary);
    const expected = try std.fmt.allocPrint(allocator, "set 5 fields, added 2 components, removed 1 component, renamed 1, destroyed 1 (with their children) on 5 entities; spawned 2 ({d}, {d}), in 9 rows", .{ chalk, pocket });
    defer allocator.free(expected);
    try expectEqualStrings(expected, summary);
}

test "a refused row changes nothing and is named by its index and why" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const made = try fixture.pool();
    const before = try fixture.scene();
    defer allocator.free(before);
    const digest = fixture.session.stateDigest();

    const Case = struct { rows: []const u8, says: []const []const u8 };
    var buffers: [12][1024]u8 = undefined;
    const cases = [_]Case{
        // A typo in a field, after two good rows (one of them a destroy).
        .{ .rows = try std.fmt.bufPrint(&buffers[0], "[{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[1,2,3]}}}},{{\"do\":\"destroy\",\"entity\":{d}}},{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"positon\":[1,2,3]}}}}]", .{ made.balls[0], made.cue, made.balls[1] }), .says = &.{ "edits[2]:", "positon" } },
        // A component that does not exist.
        .{ .rows = try std.fmt.bufPrint(&buffers[1], "[{{\"entity\":{d},\"component\":\"Transfrom\",\"fields\":{{}}}}]", .{made.balls[0]}), .says = &.{ "edits[0]:", "no component \"Transfrom\"" } },
        // An entity that is not there, and one a row above destroyed with its parent.
        .{ .rows = "[{\"entity\":999,\"component\":\"Transform\",\"fields\":{}}]", .says = &.{ "edits[0]:", "entity 999 is not alive" } },
        .{ .rows = try std.fmt.bufPrint(&buffers[2], "[{{\"do\":\"destroy\",\"entity\":{d}}},{{\"do\":\"rename\",\"entity\":{d},\"name\":\"x\"}}]", .{ made.rack, made.balls[4] }), .says = &.{ "edits[1]:", "a row above destroyed it" } },
        // Removing a component it does not hold.
        .{ .rows = try std.fmt.bufPrint(&buffers[3], "[{{\"do\":\"remove_component\",\"entity\":{d},\"component\":\"RigidBody\"}}]", .{made.balls[0]}), .says = &.{ "edits[0]:", "has no RigidBody" } },
        // ...or one a row above already removed.
        .{ .rows = try std.fmt.bufPrint(&buffers[4], "[{{\"entity\":{d},\"component\":\"RigidBody\",\"fields\":{{}}}},{{\"do\":\"remove_component\",\"entity\":{d},\"component\":\"RigidBody\"}},{{\"do\":\"remove_component\",\"entity\":{d},\"component\":\"RigidBody\"}}]", .{ made.balls[0], made.balls[0], made.balls[0] }), .says = &.{ "edits[2]:", "has no RigidBody" } },
        // A key no row of its kind has, so a typo is not dropped.
        .{ .rows = try std.fmt.bufPrint(&buffers[5], "[{{\"entity\":{d},\"component\":\"Transform\",\"feilds\":{{}}}}]", .{made.balls[0]}), .says = &.{ "edits[0]:", "\"feilds\" is not a key" } },
        .{ .rows = "[{\"do\":\"explode\",\"entity\":1}]", .says = &.{ "edits[0]:", "do \"explode\"" } },
        // A parent that holds the most children it can.
        .{ .rows = try pegs(&buffers[6], made.rack, 12), .says = &.{ "edits[11]:", "already has 16 children" } },
        .{ .rows = "{\"entity\":1}", .says = &.{"a JSON array"} },
        .{ .rows = "[{\"entity\":1,", .says = &.{"not valid JSON"} },
    };
    for (cases) |case| {
        const edited = try fixture.ops().editEntities(allocator, .{ .edits_json = case.rows });
        defer edited.deinit();
        for (case.says) |words| {
            if (std.mem.indexOf(u8, edited.refused, words) == null) {
                std.debug.print("refusal \"{s}\" lacks \"{s}\"\n", .{ edited.refused, words });
                return error.TestExpectedEqual;
            }
        }
        try expectEqual(@as(usize, 0), edited.rows);
        const after = try fixture.scene();
        defer allocator.free(after);
        try expectEqualStrings(before, after);
        try expectEqual(digest, fixture.session.stateDigest());
    }
}

test "a row may remove a component a row above added, and set a field a row above set" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const made = try fixture.pool();
    var buffer: [512]u8 = undefined;
    const rows = try std.fmt.bufPrint(&buffer, "[{{\"entity\":{d},\"component\":\"RigidBody\",\"fields\":{{\"mass\":2}}}},{{\"entity\":{d},\"component\":\"RigidBody\",\"fields\":{{\"mass\":3}}}},{{\"do\":\"remove_component\",\"entity\":{d},\"component\":\"RigidBody\"}},{{\"entity\":{d},\"component\":\"RigidBody\",\"fields\":{{\"mass\":5}}}}]", .{ made.balls[0], made.balls[0], made.balls[0], made.balls[0] });
    const edited = try fixture.ops().editEntities(allocator, .{ .edits_json = rows });
    defer edited.deinit();
    try expectEqualStrings("", edited.refused);
    try expectEqual(@as(usize, 1), edited.entities);
    const read = try fixture.ops().getEntities(allocator, .{ .entities = &.{made.balls[0]}, .components = &.{"RigidBody"} });
    defer read.deinit();
    try expectEqualStrings("{\"RigidBody\":{\"mass\":5}}", read.rows[0].components_json);
}

test "the agent's rows reach the scene Stop restores while the game plays; the person's stay the running game's" {
    for ([_]bool{ true, false }) |agent| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const made = try fixture.pool();
        try fixture.ops().setPlayState(.playing);
        const door = if (agent) fixture.session.agentOps() else fixture.session.ops();
        var buffer: [256]u8 = undefined;
        const rows = try std.fmt.bufPrint(&buffer, "[{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[0,0,9]}}}},{{\"do\":\"rename\",\"entity\":{d},\"name\":\"Long cue\"}}]", .{ made.cue, made.cue });
        const edited = try door.editEntities(allocator, .{ .edits_json = rows });
        defer edited.deinit();
        try expectEqualStrings("", edited.refused);
        try fixture.ops().setPlayState(.stopped);
        const read = try fixture.ops().getEntities(allocator, .{ .entities = &.{made.cue}, .components = &.{"Transform"} });
        defer read.deinit();
        if (agent) {
            try expectEqualStrings("Long cue", read.rows[0].name);
            try expectEqualStrings("{\"Transform\":{\"position\":[0, 0, 9]}}", read.rows[0].components_json);
        } else {
            try expectEqualStrings("Cue", read.rows[0].name);
            try expectEqualStrings("{\"Transform\":{\"position\":[0, 1, 3]}}", read.rows[0].components_json);
        }
    }
}

test "get_entities reads by ids in the order asked, by filter and component, and only the components asked" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const made = try fixture.pool();
    try fixture.ops().setComponent(.{ .entity = made.balls[1], .component = "RigidBody", .fields_json = "{\"mass\":0.17}" });

    // By ids: in the order asked; one that is not there is listed, not fatal.
    const by_id = try fixture.ops().getEntities(allocator, .{ .entities = &.{ made.cue, 999, made.table } });
    defer by_id.deinit();
    try expectEqual(@as(usize, 2), by_id.rows.len);
    try expectEqual(made.cue, by_id.rows[0].id);
    try expectEqualStrings("Cue", by_id.rows[0].name);
    try expectEqual(made.table, by_id.rows[1].id);
    try expectEqual(@as(usize, 1), by_id.missing.len);
    try expectEqual(@as(Entity, 999), by_id.missing[0]);
    // A field at its default is left out: the cue moved, its scale did not.
    try expectEqualStrings("{\"Transform\":{\"position\":[0, 1, 3]}}", by_id.rows[0].components_json);

    // By part of a name, in any case, and by a component held.
    const balls = try fixture.ops().getEntities(allocator, .{ .filter = "BALL" });
    defer balls.deinit();
    try expectEqual(@as(usize, 5), balls.rows.len);
    try expectEqual(made.rack, balls.rows[0].parent.?);
    const heavy = try fixture.ops().getEntities(allocator, .{ .component = "RigidBody", .components = &.{"RigidBody"} });
    defer heavy.deinit();
    try expectEqual(@as(usize, 1), heavy.rows.len);
    try expectEqual(made.balls[1], heavy.rows[0].id);
    try expectEqualStrings("{\"RigidBody\":{\"mass\":0.17}}", heavy.rows[0].components_json);

    // all_fields answers every field, as get_entity does.
    const whole = try fixture.ops().getEntities(allocator, .{ .entities = &.{made.cue}, .components = &.{"Transform"}, .all_fields = true });
    defer whole.deinit();
    try expect(std.mem.indexOf(u8, whole.rows[0].components_json, "\"scale\"") != null);
    try expect(std.mem.indexOf(u8, whole.rows[0].components_json, "\"rotation\"") != null);

    // A component name that does not exist is refused.
    try std.testing.expectError(error.InvalidComponent, fixture.ops().getEntities(allocator, .{ .components = &.{"Transfrom"} }));
}

/// `count` rows that each spawn a peg under `parent`.
fn pegs(buffer: []u8, parent: Entity, count: usize) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try writer.writeByte('[');
    for (0..count) |index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"do\":\"spawn\",\"name\":\"Peg\",\"parent\":{d}}}", .{parent});
    }
    try writer.writeByte(']');
    return writer.buffered();
}

//! **One entity makes many, and an edit reaches the whole group**, through the
//! ops (docs/PROJECT_FORMAT.md → "Spawners", "Many entities in one call"): a
//! Spawner's burst is made at Play and never saved, its velocity row launches
//! each copy's body, `unpack_spawner` makes the copies the scene's own, a
//! variation row naming no field is refused at every door, and a row with a
//! selector edits every entity it matches.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const SpawnCopy = components.spawner_mod.SpawnCopy;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    arena_state: std.heap.ArenaAllocator,

    fn init() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .session = undefined, .arena_state = .init(allocator) };
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = false });
        project.deinit();
        self.session = try Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// `spawn` with its components formatted (a template's id).
    fn spawnf(self: *Fixture, name: []const u8, comptime format: []const u8, format_args: anytype) !Entity {
        return self.ops().spawn(.{ .name = name, .components_json = try std.fmt.allocPrint(self.arena(), format, format_args) });
    }

    /// A ball template: a sphere off to the side, out of the way of its copies.
    fn ball(self: *Fixture, extra: []const u8) !Entity {
        return self.spawnf("Ball", "{{\"Transform\":{{\"position\":[0,-40,0]}},\"MeshRenderer\":{{\"mesh\":\"sphere\"}}{s}}}", .{extra});
    }

    /// How many live entities carry a copy's marker from `spawner`.
    fn copies(self: *Fixture, spawner: Entity) usize {
        var count: usize = 0;
        for (self.session.world.entitiesWith(SpawnCopy)) |copy| {
            if (self.session.world.getComponent(copy, SpawnCopy).?.spawner == spawner) count += 1;
        }
        return count;
    }

    /// How many live entities are called `name`.
    fn named(self: *Fixture, name: []const u8) usize {
        var count: usize = 0;
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            if (std.mem.eql(u8, self.session.world.getName(entity) orelse "", name)) count += 1;
        }
        return count;
    }

    /// The first live entity called `name` (0 when none).
    fn find(self: *Fixture, name: []const u8) Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            if (std.mem.eql(u8, self.session.world.getName(entity) orelse "", name)) return entity;
        }
        return 0;
    }

    fn scene(self: *Fixture) ![]u8 {
        return self.ops().sceneJson(self.arena());
    }

    fn edit(self: *Fixture, rows: []const u8) !api.EditedEntities {
        return self.ops().editEntities(self.arena(), .{ .edits_json = rows });
    }
};

fn has(text: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, text[0..@min(text.len, 1500)] });
    return false;
}

test "unpack_spawner makes a spawner's burst ordinary entities where the editor draws them, and its burst 0" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    const template = try fixture.ball("");
    const spawner = try fixture.spawnf("Balls", "{{\"Transform\":{{\"position\":[0,1,0]}},\"Spawner\":{{\"prefab\":{d},\"burst\":5,\"layout\":\"line\",\"to\":[4,0,0]}}}}", .{template});
    const before = fixture.session.world.entityCount();

    const unpacked = try door.unpackSpawner(spawner);
    try expectEqualStrings("", unpacked.refused);
    try expectEqual(@as(u32, 5), unpacked.copies);
    try expectEqual(before + 5, fixture.session.world.entityCount());
    // On the line from the spawner to `to`, a metre apart, and unmarked.
    for (0..5) |index| {
        const copy = unpacked.first + @as(Entity, @intCast(index));
        const position = fixture.session.world.getComponent(copy, components.Transform).?.position;
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(index)), position[0], 0.0001);
        try std.testing.expectApproxEqAbs(@as(f32, 1), position[1], 0.0001);
        try expect(fixture.session.world.getComponent(copy, SpawnCopy) == null);
    }
    try expectEqual(@as(u32, 0), fixture.session.world.getComponent(spawner, components.Spawner).?.burst);

    // They are the scene's own: saved, read back, and Play makes no more.
    try door.saveScene("scenes/main.json");
    try door.loadScene("scenes/main.json");
    try expectEqual(@as(usize, 6), fixture.named("Ball"));
    try door.setPlayState(.playing);
    try door.step(2);
    try expectEqual(@as(usize, 6), fixture.named("Ball"));

    // Refused while playing, without a Spawner, and with no burst.
    const balls = fixture.find("Balls");
    try expect(has((try door.unpackSpawner(balls)).refused, "stop the game first"));
    try door.setPlayState(.stopped);
    try expect(has((try door.unpackSpawner(template)).refused, "no Spawner"));
    try expect(has((try door.unpackSpawner(balls)).refused, "its burst is 0"));
}

test "a spawner's burst is never saved: the scene file holds the spawner and its template while it plays and after Stop" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    const template = try fixture.ball("");
    const without = (try fixture.scene()).len;
    const spawner = try fixture.spawnf("Balls", "{{\"Transform\":{{\"position\":[0,1,0]}},\"Spawner\":{{\"prefab\":{d},\"burst\":500,\"layout\":\"grid\",\"spacing\":[0.6,0.6,0.6]}}}}", .{template});
    const stopped = try fixture.scene();
    // The spawner is one entity in the file, whatever its burst.
    try expect(stopped.len - without < 1024);
    const entities = fixture.session.world.entityCount();

    try door.setPlayState(.playing);
    try door.step(1);
    try expectEqual(@as(usize, 500), fixture.copies(spawner));
    try expectEqual(entities + 500, fixture.session.world.entityCount());
    // A save while playing writes the scene as it was at Play: the template, no copy.
    try door.saveScene("scenes/playing.json");
    const path = try std.fs.path.join(fixture.arena(), &.{ fixture.root, "scenes", "playing.json" });
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, fixture.arena(), .limited(1 << 20));
    try expectEqual(@as(usize, 1), std.mem.count(u8, saved, "\"name\": \"Ball\""));
    try expect(saved.len < stopped.len + 64);

    try door.setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.copies(spawner));
    try expectEqual(entities, fixture.session.world.entityCount());
    try expectEqualStrings(stopped, try fixture.scene());
}

test "a spawner's velocity row launches each copy's body the way the row drew" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    const template = try fixture.ball(",\"RigidBody\":{\"gravity_scale\":0,\"linear_damping\":0},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.25}");
    const spawner = try fixture.spawnf("Balls",
        \\{{"Transform":{{"position":[0,1,0]}},"Spawner":{{"prefab":{d},"burst":3,"layout":"line","to":[0,0,4],
        \\  "variations":[{{"field":"velocity","min":[2,0,0,0],"max":[2,0,0,0]}}]}}}}
    , .{template});
    try door.setPlayState(.playing);
    // The copies come on the first frame and their bodies on the next.
    try door.step(1);
    try expectEqual(@as(usize, 3), fixture.copies(spawner));
    var starts: [3]f32 = undefined;
    for (fixture.session.world.entitiesWith(SpawnCopy), 0..) |copy, index| starts[index] = fixture.session.world.getComponent(copy, components.Transform).?.position[0];
    try door.step(30);
    for (fixture.session.world.entitiesWith(SpawnCopy), 0..) |copy, index| {
        const moved = fixture.session.world.getComponent(copy, components.Transform).?.position[0] - starts[index];
        // Two metres a second for half a second, give or take a step.
        try expect(moved > 0.9 and moved < 1.1);
    }
}

test "set_component, spawn and edit_entities refuse a spawner variation row naming no field, and change nothing" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    const template = try fixture.ball("");
    const spawner = try fixture.spawnf("Balls", "{{\"Transform\":{{}},\"Spawner\":{{\"prefab\":{d},\"burst\":4}}}}", .{template});
    const bad = "{\"variations\":[{\"field\":\"Nope.x\",\"min\":[0,0,0,0],\"max\":[1,1,1,1]}]}";

    try expectError(error.InvalidField, door.setComponent(.{ .entity = spawner, .component = "Spawner", .fields_json = bad }));
    const settings = fixture.session.world.getComponent(spawner, components.Spawner).?;
    try expectEqual(@as(u8, 0), settings.variation_count);
    try expectEqual(@as(u32, 4), settings.burst);

    const entities = fixture.session.world.entityCount();
    try expectError(error.InvalidField, fixture.spawnf("More", "{{\"Spawner\":{{\"prefab\":{d},\"variations\":[{{\"field\":\"Material.nope\",\"min\":[0,0,0,0],\"max\":[1,1,1,1]}}]}}}}", .{template}));
    try expectEqual(entities, fixture.session.world.entityCount());

    const before = try fixture.scene();
    const rows = try std.fmt.allocPrint(fixture.arena(), "[{{\"entity\":{d},\"component\":\"Spawner\",\"fields\":{s}}}]", .{ spawner, bad });
    const edited = try fixture.edit(rows);
    try expect(has(edited.refused, "edits[0]: Spawner.variations[0].field \"Nope.x\": there is no component named Nope"));
    try expectEqualStrings(before, try fixture.scene());

    // A row naming a real field is taken.
    try door.setComponent(.{ .entity = spawner, .component = "Spawner", .fields_json = "{\"variations\":[{\"field\":\"Transform.scale\",\"min\":[1,1,1,0],\"max\":[2,2,2,0],\"uniform\":true}]}" });
    try expectEqual(@as(u8, 1), fixture.session.world.getComponent(spawner, components.Spawner).?.variation_count);
}

test "spawn_now on a stopped spawner makes ordinary copies the scene saves, the whole burst for a burst spawner" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    const template = try fixture.ball("");
    const burst = try fixture.spawnf("Balls", "{{\"Transform\":{{}},\"Spawner\":{{\"prefab\":{d},\"burst\":3,\"layout\":\"ring\",\"radius\":2}}}}", .{template});
    const single = try fixture.spawnf("Nest", "{{\"Transform\":{{}},\"Spawner\":{{\"prefab\":{d}}}}}", .{template});

    _ = try door.spawnNow(burst);
    try expectEqual(@as(usize, 4), fixture.named("Ball"));
    _ = try door.spawnNow(single);
    try expectEqual(@as(usize, 5), fixture.named("Ball"));
    try expectEqual(@as(usize, 0), fixture.copies(burst) + fixture.copies(single));

    try door.saveScene("scenes/main.json");
    try door.loadScene("scenes/main.json");
    try expectEqual(@as(usize, 5), fixture.named("Ball"));
}

test "edit_entities rows with a selector edit every match: by tag, name, component, prefab and a spawner's copies while it plays" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    for (0..3) |_| _ = try door.spawn(.{ .name = "Coin", .components_json = "{\"Transform\":{},\"Tag\":{\"value\":\"coin\"}}" });
    const crate = try door.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"Tag\":{\"value\":\"crate\"}}" });

    const by_tag = try fixture.edit("[{\"where\":{\"tag\":\"coin\"},\"component\":\"Transform\",\"fields\":{\"scale\":[2,2,2]}}]");
    try expectEqualStrings("", by_tag.refused);
    try expectEqual(@as(usize, 3), by_tag.entities);
    try expectEqual(@as(usize, 1), by_tag.rows);
    try expectEqual(@as(f32, 1), fixture.session.world.getComponent(crate, components.Transform).?.scale[0]);

    const by_name = try fixture.edit("[{\"do\":\"rename\",\"where\":{\"name\":\"Crate\"},\"name\":\"Box\"}]");
    try expectEqual(@as(usize, 1), by_name.entities);
    try expectEqualStrings("Box", fixture.session.world.getName(crate).?);
    const by_component = try fixture.edit("[{\"has\":\"Tag\",\"where\":{\"tag\":\"coin\"},\"component\":\"Transform\",\"fields\":{\"position\":[0,3,0]}}]");
    try expectEqual(@as(usize, 3), by_component.entities);

    // Every instance of a prefab file.
    const made = try door.makePrefab(fixture.arena(), .{ .entity = crate, .path = "prefabs/crate.json" });
    _ = try door.instantiate(.{ .path = made.path });
    const by_prefab = try fixture.edit("[{\"prefab\":\"prefabs/crate.json\",\"component\":\"Transform\",\"fields\":{\"scale\":[3,3,3]}}]");
    try expectEqualStrings("", by_prefab.refused);
    try expectEqual(@as(usize, 2), by_prefab.entities);

    // Refusals change nothing and say why.
    const before = try fixture.scene();
    try expect(has((try fixture.edit("[{\"where\":{\"tag\":\"gem\"},\"component\":\"Transform\",\"fields\":{}}]")).refused, "edits[0]: the selector (tag gem) matches no entity"));
    try expect(has((try fixture.edit("[{\"where\":{\"tag\":\"coin\"},\"entity\":1,\"component\":\"Transform\",\"fields\":{}}]")).refused, "not both"));
    try expect(has((try fixture.edit("[{\"has\":\"Nope\",\"component\":\"Transform\",\"fields\":{}}]")).refused, "has: no component \"Nope\""));
    try expectEqualStrings(before, try fixture.scene());

    // A spawner's copies: stopped, the answer says where the change belongs.
    const template = try fixture.ball(",\"Material\":{}");
    const spawner = try fixture.spawnf("Balls", "{{\"Transform\":{{}},\"Spawner\":{{\"prefab\":{d},\"burst\":6}}}}", .{template});
    const stopped = try std.fmt.allocPrint(fixture.arena(), "[{{\"spawner\":{d},\"component\":\"Material\",\"fields\":{{\"base_color\":[1,0,0,1]}}}}]", .{spawner});
    const refused = (try fixture.edit(stopped)).refused;
    try expect(has(refused, "made at Play and are not in the scene"));
    try expect(has(refused, try std.fmt.allocPrint(fixture.arena(), "template (entity {d}) or its variation rows", .{template})));
    try expect(has(refused, "unpack_spawner"));

    // Playing, one row reaches all six.
    try door.setPlayState(.playing);
    try door.step(1);
    const playing = try fixture.edit(stopped);
    try expectEqualStrings("", playing.refused);
    try expectEqual(@as(usize, 6), playing.entities);
    for (fixture.session.world.entitiesWith(SpawnCopy)) |copy| {
        try expectEqual(@as(f32, 0), fixture.session.world.getComponent(copy, components.MaterialComponent).?.base_color[1]);
    }
}

test "get_entities with a spawner selector reads its copies and says which fields differ" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const door = fixture.ops();
    const template = try fixture.ball(",\"Material\":{}");
    const spawner = try fixture.spawnf("Balls",
        \\{{"Transform":{{}},"Spawner":{{"prefab":{d},"burst":10,"layout":"grid",
        \\  "variations":[{{"field":"Material.base_color","min":[0,0,0,1],"max":[1,1,1,1]}}]}}}}
    , .{template});
    try door.setPlayState(.playing);
    try door.step(1);
    const read = try door.getEntities(allocator, .{ .select = .{ .spawner = spawner }, .components = &.{"Transform"} });
    defer read.deinit();
    try expectEqualStrings("", read.refused);
    try expectEqual(@as(usize, 10), read.rows.len);
    var position = false;
    var colour = false;
    for (read.differs) |name| {
        if (std.mem.eql(u8, name, "Transform.position")) position = true;
        if (std.mem.eql(u8, name, "Material.base_color")) colour = true;
        try expect(!std.mem.eql(u8, name, "MeshRenderer.mesh"));
    }
    try expect(position and colour);
}

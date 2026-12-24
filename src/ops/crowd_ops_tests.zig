//! The crowd's ops and its Lua table through a real `Session` (docs/SCALE.md →
//! "Gameplay queries"): `zigame.crowd.*` driven by the console's `eval` (read
//! only) and the agent's `run_lua` (writing), the refusals at the op door, and
//! what Stop keeps of units spawned while playing.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const scene_ops = @import("scene_ops.zig");
const crowd = @import("../crowd/crowd.zig");
const components = @import("../components/mod.zig");
const world_snapshot = @import("../ecs/world_snapshot.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// A camera, a target tagged `base`, a wall and one crowd with no units yet.
const scene_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,30,40]},"Camera":{"active":true}}},
    \\{"id":1,"name":"Base","parent":null,"components":{"Transform":{"position":[25,0,0]},"Tag":{"value":"base"}}},
    \\{"id":2,"name":"Swarm","parent":null,"components":{"Transform":{"position":[0,0,0]},"Crowd":{"capacity":500,"region_size":60,"target_tag":"base","speed":3,"radius":0.3,"health":2}}},
    \\{"id":3,"name":"Wall","parent":null,"components":{"Transform":{"position":[12,1,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[0.5,1,4]}}}
    \\]}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        return initWith(scene_json);
    }

    fn initWith(scene: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/scenes/main.json", .data = scene });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        session.crowds.threads = 2;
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

    /// A read-only line's rendered value; fails the test on a Lua error.
    fn eval(self: *Fixture, source: []const u8, out: []u8) ![]const u8 {
        const result = try self.ops().eval(allocator, .{ .source = source });
        defer Session.freeEvalResult(allocator, result);
        if (result.err.len > 0) {
            std.debug.print("eval `{s}`: {s}\n", .{ source, result.err });
            return error.LuaError;
        }
        const copied = @min(result.value.len, out.len);
        @memcpy(out[0..copied], result.value[0..copied]);
        return out[0..copied];
    }

    /// A chunk's returned value as JSON text; fails the test on a Lua error.
    fn run(self: *Fixture, source: []const u8, out: []u8) ![]const u8 {
        var result = try self.ops().runLua(allocator, .{ .source = source });
        defer result.deinit();
        if (result.err.len > 0) {
            std.debug.print("run_lua `{s}`: {s}\n", .{ source, result.err });
            return error.LuaError;
        }
        const copied = @min(result.value_json.len, out.len);
        @memcpy(out[0..copied], result.value_json[0..copied]);
        return out[0..copied];
    }
};

test "zigame.crowd: spawn and the read-only queries answer the rows, and eval refuses the writes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var buffer: [256]u8 = undefined;

    // Nothing yet, and no crowd on the camera: 0, an empty table, nil.
    try expectEqualStrings("0", try fixture.eval("crowd.count(2)", &buffer));
    try expectEqualStrings("0", try fixture.eval("crowd.count(0)", &buffer));
    try expectEqualStrings("0", try fixture.eval("#crowd.in_radius(0, {x = 0, y = 0, z = 0}, 5)", &buffer));
    try expectEqualStrings("nil", try fixture.eval("crowd.unit(2, 7)", &buffer));

    // Fifty units in a 3 m disc at the origin, through the writing door.
    try expectEqualStrings("50", try fixture.run("return zigame.crowd.spawn(2, 50, {x = 0, y = 0, z = 0}, 3)", &buffer));
    try expectEqualStrings("50", try fixture.eval("crowd.count(2)", &buffer));
    try expectEqualStrings("50", try fixture.eval("#crowd.in_radius(2, {x = 0, y = 0, z = 0}, 3.5)", &buffer));
    try expectEqualStrings("0", try fixture.eval("#crowd.in_radius(2, {x = 20, y = 0, z = 0}, 3.5)", &buffer));
    // `max` caps the rows, never the count.
    try expectEqualStrings("5", try fixture.eval("#crowd.in_radius(2, {x = 0, y = 0, z = 0}, 3.5, 5)", &buffer));
    // A max past u32 (a 64-bit Lua integer) is the cap, never a panic — in
    // read-only eval as anywhere (2026-11-18).
    try expectEqualStrings("50", try fixture.eval("#crowd.in_radius(2, {x = 0, y = 0, z = 0}, 3.5, 5000000000)", &buffer));
    try expectEqualStrings("50", try fixture.eval("#crowd.in_cone(2, {x = -10, y = 0, z = 0}, {x = 1, z = 0}, 30, 60, 5000000000)", &buffer));
    try expectEqualStrings("50", try fixture.eval("crowd.count_in(2, {x = -4, y = 0, z = -4}, {x = 4, y = 0, z = 4})", &buffer));
    try expectEqualStrings("0", try fixture.eval("crowd.count_in(2, {x = 5, y = 0, z = 5}, {x = 9, y = 0, z = 9})", &buffer));
    // From ten metres west the disc spans ±17°: a 60° cone sees it all, a 10° one does not.
    try expectEqualStrings("50", try fixture.eval("#crowd.in_cone(2, {x = -10, y = 0, z = 0}, {x = 1, z = 0}, 30, 60)", &buffer));
    const narrow = try fixture.eval("#crowd.in_cone(2, {x = -10, y = 0, z = 0}, {1, 0, 0}, 30, 10)", &buffer);
    const narrow_count = try std.fmt.parseInt(u32, narrow, 10);
    try expect(narrow_count > 0 and narrow_count < 50);
    // A ray east along z = 0 hits a unit; one aimed away from the disc hits nothing.
    try expectEqualStrings("\"number\"", try fixture.eval("type(crowd.raycast(2, {x = -10, y = 0, z = 0}, {x = 1, z = 0}, 100, 3).id)", &buffer));
    try expectEqualStrings("nil", try fixture.eval("crowd.raycast(2, {x = -10, y = 0, z = 0}, {x = -1, z = 0}, 100, 3)", &buffer));
    // A unit by its id, and its health.
    try expectEqualStrings("2", try fixture.eval("crowd.unit(2, crowd.in_radius(2, {x = 0, y = 0, z = 0}, 5, 1)[1].id).health", &buffer));

    // The console's read-only line cannot spawn, damage or kill: the `crowd`
    // table it sees has only the questions, and `zigame` is not there at all.
    for ([_][]const u8{
        "crowd.spawn(2, 1)",
        "crowd.damage(2, {x = 0, y = 0, z = 0}, 5)",
        "crowd.kill(2, 1048577)",
        "zigame.crowd.spawn(2, 1)",
    }) |line| {
        const refused = try fixture.ops().eval(allocator, .{ .source = line });
        defer Session.freeEvalResult(allocator, refused);
        try expect(refused.err.len > 0);
        try expect(!refused.changed);
    }
    try expectEqualStrings("50", try fixture.eval("crowd.count(2)", &buffer));
    // An entity proxy names the crowd as well as its id does.
    try expectEqualStrings("50", try fixture.eval("crowd.count(Swarm)", &buffer));
}

test "zigame.crowd.nearest aims at the closest unit and stats counts the crowd's life, from a watch too" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var buffer: [256]u8 = undefined;
    try expectEqualStrings("nil", try fixture.eval("crowd.nearest(2, {x = 0, y = 0, z = 0}, 50)", &buffer));
    try expectEqualStrings("0", try fixture.eval("crowd.stats(2).spawned", &buffer));
    try expectEqualStrings("0", try fixture.eval("crowd.stats(0).alive", &buffer));
    _ = try fixture.run("zigame.crowd.spawn(2, 10, {x = -5, y = 0, z = 0}, 1); return zigame.crowd.spawn(2, 1, {x = 6, y = 0, z = 0})", &buffer);
    // From (8, 0) the lone unit at x = 6 is nearer than the ten round x = -5.
    try expectEqualStrings("6", try fixture.eval("crowd.nearest(2, {x = 8, y = 0, z = 0}, 50).x", &buffer));
    try expectEqualStrings("nil", try fixture.eval("crowd.nearest(2, {x = 8, y = 0, z = 0}, 1)", &buffer));
    try expectEqualStrings("11", try fixture.eval("crowd.stats(2).spawned", &buffer));
    try expectEqualStrings("500", try fixture.eval("crowd.stats(2).capacity", &buffer));
    try expectEqualStrings("11", try fixture.run("return zigame.crowd.damage(2, {x = 0, y = 0, z = 0}, 20)", &buffer));
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);
    try expectEqualStrings("11", try fixture.eval("crowd.stats(2).died", &buffer));
    try expectEqualStrings("0", try fixture.eval("crowd.stats(2).alive", &buffer));
}

test "zigame.crowd.damage and kill: the dead are reaped by the crowd's step and each is a crowd_death row" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var buffer: [256]u8 = undefined;
    try expectEqualStrings("40", try fixture.run("return zigame.crowd.spawn(2, 40, {x = 0, y = 0, z = 0}, 2)", &buffer));
    // A wound of 1 on health 2 kills nobody; a second one kills everyone in reach.
    try expectEqualStrings("40", try fixture.run("return zigame.crowd.damage(2, {x = 0, y = 0, z = 0}, 3, 1)", &buffer));
    try expectEqualStrings("40", try fixture.eval("crowd.count(2)", &buffer));
    try expectEqualStrings("40", try fixture.run("return zigame.crowd.damage(2, {x = 0, y = 0, z = 0}, 3, 1)", &buffer));
    // Marked, not yet reaped: the rows stay until the crowd steps.
    try expectEqual(@as(u32, 40), fixture.session.crowds.instanceOf(2).?.sim.aliveCount());
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);
    try expectEqualStrings("0", try fixture.eval("crowd.count(2)", &buffer));
    const rows = try fixture.ops().events(allocator, .{ .kind = "crowd_death", .max = 200 });
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, crowd.max_death_rows), rows.len);
    try expectEqual(@as(?api.Entity, 2), rows[0].entity);
    try expectEqualStrings("Swarm", rows[0].entity_name);
    try expect(std.mem.indexOf(u8, rows[0].detail_json, "\"unit\":") != null);
    try expect(std.mem.indexOf(u8, rows[0].detail_json, "\"more\":") == null);
    try expect(std.mem.indexOf(u8, rows[rows.len - 1].detail_json, "\"more\":24") != null);
    try fixture.ops().setPlayState(.stopped);

    // Kill by id: once, then the handle is dead.
    try expectEqualStrings("3", try fixture.run("return zigame.crowd.spawn(2, 3, {x = 5, y = 0, z = 5}, 1)", &buffer));
    try expectEqualStrings("true", try fixture.run("return zigame.crowd.kill(2, zigame.crowd.in_radius(2, {x = 5, y = 0, z = 5}, 3, 1)[1].id)", &buffer));
    try expectEqualStrings("false", try fixture.run("return zigame.crowd.kill(2, 99)", &buffer));
    try expectEqualStrings("2", try fixture.eval("#crowd.in_radius(2, {x = 5, y = 0, z = 5}, 3)", &buffer));
}

test "the crowd ops refuse an entity with no Crowd and numbers that make no sense" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    try std.testing.expectError(error.NotFound, ops.crowdSpawn(.{ .entity = 0, .count = 1 }));
    try std.testing.expectError(error.NotFound, ops.crowdSpawn(.{ .entity = 999, .count = 1 }));
    try std.testing.expectError(error.InvalidField, ops.crowdSpawn(.{ .entity = 2, .count = 0 }));
    try std.testing.expectError(error.InvalidField, ops.crowdSpawn(.{ .entity = 2, .count = 1, .radius = -1 }));
    try std.testing.expectError(error.InvalidField, ops.crowdDamage(.{ .entity = 2, .position = .{ 0, 0, 0 }, .radius = 0 }));
    try std.testing.expectError(error.InvalidField, ops.crowdDamage(.{ .entity = 2, .position = .{ 0, 0, 0 }, .radius = 1, .amount = -1 }));
    try std.testing.expectError(error.NotFound, ops.crowdQuery(allocator, .{ .entity = 1, .position = .{ 0, 0, 0 }, .radius = 1 }));
    try std.testing.expectError(error.InvalidField, ops.crowdQuery(allocator, .{ .entity = 2, .position = .{ std.math.nan(f32), 0, 0 }, .radius = 1 }));

    // What fits is what is answered: the capacity is the cap.
    const spawned = try ops.crowdSpawn(.{ .entity = 2, .count = 600, .radius = 4 });
    try expectEqual(@as(u32, 500), spawned.spawned);
    try expectEqual(@as(u32, 500), spawned.alive);
    const query = try ops.crowdQuery(allocator, .{ .entity = 2, .position = .{ 0, 0, 0 }, .radius = 10, .max = 4 });
    defer Session.freeCrowdQuery(allocator, query);
    try expectEqual(@as(u32, 500), query.count);
    try expectEqual(@as(usize, 4), query.units.len);
    try expectEqual(@as(f32, 2), query.units[0].health);
}

test "units spawned while playing are the running game's: Stop forgets them, the field's wall is in the way" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    _ = try ops.crowdSpawn(.{ .entity = 2, .count = 100, .position = .{ 0, 0, 0 }, .radius = 2 });
    try ops.step(120);
    const stats = try ops.crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, stats);
    try expectEqual(@as(u32, 100), stats.crowds[0].alive);
    try expectEqual(@as(u64, 60), stats.crowds[0].ticks);
    try expect(stats.crowds[0].field_rebuilds >= 1);
    // The wall at x = 12 was laid from the scene's static collider.
    const field = &fixture.session.crowds.instanceOf(2).?.sim.field;
    try expect(field.isBlocked(field.cellOf(12.2, 0).?));
    // Two seconds east at 3 m/s: the swarm moved toward the base.
    const query = try ops.crowdQuery(allocator, .{ .entity = 2, .position = .{ 0, 0, 0 }, .radius = 3 });
    defer Session.freeCrowdQuery(allocator, query);
    try expect(query.count < 100);
    try ops.setPlayState(.stopped);
    const after = try ops.crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, after);
    try expectEqual(@as(u32, 0), after.crowds[0].alive);
    try expectEqual(@as(u64, 0), after.crowds[0].ticks);
}

/// A base with health and a collider, a crowd that attacks it, and a gate
/// sending two waves.
const siege_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,30,40]},"Camera":{"active":true}}},
    \\{"id":1,"name":"Base","parent":null,"components":{"Transform":{"position":[20,1,0]},"Tag":{"value":"base"},"Collider":{"shape":"box","size":[2,1,2]},"Health":{"max":100,"current":100,"invulnerable":0,"destroy_on_death":false}}},
    \\{"id":2,"name":"Swarm","parent":null,"components":{"Transform":{"position":[0,0,0]},"Crowd":{"capacity":2000,"region_size":60,"target_tag":"base","speed":4,"radius":0.3,"attack_damage":0.05,"attack_range":0.6}}},
    \\{"id":3,"name":"Gate","parent":null,"components":{"Transform":{"position":[-20,0,0]},"CrowdWaves":{"crowd":2,"count":200,"growth":100,"interval":5,"next_in":0.5,"radius":3,"waves":2}}}
    \\]}
;

fn aliveIn(session: *Session) !u32 {
    const stats = try session.ops().crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, stats);
    return stats.crowds[0].alive;
}

test "a gate's waves reach the base and their attacks take its Health down: hit rows from the swarm" {
    var fixture = try Fixture.initWith(siege_json);
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    try ops.setPlayState(.playing);
    try ops.step(60);
    try expectEqual(@as(u32, 200), try aliveIn(session));
    try expectEqual(@as(u32, 1), session.world.getComponent(3, components.CrowdWaves).?.wave);
    // Fifteen seconds: the second wave (300) came and the swarm reached the base.
    try ops.step(60 * 14);
    try expectEqual(@as(u32, 500), try aliveIn(session));
    try expectEqual(@as(u32, 2), session.world.getComponent(3, components.CrowdWaves).?.wave);
    const health = session.world.getComponent(1, components.Health).?.current;
    std.debug.print("\ncrowd siege: base health {d:.2} after 15 s\n", .{health});
    try expect(health < 100 and health > 0);
    // Each attack is a `hit` about the base from the swarm, like any damage.
    const rows = try ops.events(allocator, .{ .kind = "script_event", .entity = 1, .max = 1000 });
    defer Session.freeEventRecords(allocator, rows);
    var hits: usize = 0;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row.detail_json, "\"event\":\"hit\"") != null and std.mem.indexOf(u8, row.detail_json, "\"other\":2") != null) hits += 1;
    }
    try expect(hits > 0);
    // Stop puts the scene back: full health, no wave sent, no unit.
    try ops.setPlayState(.stopped);
    try expectEqual(@as(f32, 100), session.world.getComponent(1, components.Health).?.current);
    try expectEqual(@as(u32, 0), session.world.getComponent(3, components.CrowdWaves).?.wave);
    try expectEqual(@as(u32, 0), try aliveIn(session));
}

test "a turret placed while playing is an obstacle from the next step: the field goes round it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    try ops.setPlayState(.playing);
    try ops.step(1);
    const field = &session.crowds.instanceOf(2).?.sim.field;
    const rebuilds = field.rebuilds;
    try expect(!field.isBlocked(field.cellOf(6.2, 0.2).?));
    // What a builder's script does: an entity with a static collider.
    const turret = try session.world.createNamedEntity("Turret");
    try session.world.setComponent(turret, components.Transform, .{ .position = .{ 6, 1, 0, 0 } });
    try session.world.setComponent(turret, components.Collider, .{ .shape = .box, .size = .{ 1, 1, 1, 0 } });
    try ops.step(1);
    try expect(field.isBlocked(field.cellOf(6.2, 0.2).?));
    try expect(field.rebuilds == rebuilds + 1);
    // Straight west of it the way to the base now bends round it.
    const ahead = field.directionAt(field.cellOf(4.5, 0.5).?);
    try expect(ahead[1] != 0);
    // Gone again, the way is straight again.
    _ = session.world.destroyEntity(turret);
    try ops.step(1);
    try expect(!field.isBlocked(field.cellOf(6.2, 0.2).?));
}

test "the crowd's save carries a playing siege into a second Session: the same digest, the same future" {
    var first = try Fixture.initWith(siege_json);
    defer first.deinit();
    var second = try Fixture.initWith(siege_json);
    defer second.deinit();
    try first.ops().setPlayState(.playing);
    try second.ops().setPlayState(.playing);
    // Mid-way: one wave out and walking, the next one still to come.
    try first.ops().step(400);
    var world = try world_snapshot.WorldSnapshot.capture(allocator, &first.session.world);
    defer world.deinit(allocator);
    const rows = try first.session.crowds.serialize(allocator);
    defer allocator.free(rows);

    try world.restore(&second.session.world);
    // The side table is made again for the restored world (its hidden
    // handle is this session's), then the rows go back into it.
    second.session.crowds.reset();
    try second.session.crowds.sync(&second.session.world);
    try second.session.crowds.restore(rows);
    const at_save = first.session.stateDigest();
    try expectEqual(at_save, second.session.stateDigest());
    try first.ops().step(400);
    try second.ops().step(400);
    try expectEqual(first.session.stateDigest(), second.session.stateDigest());
    try expect(first.session.stateDigest() != at_save);
    try expectEqual(@as(u32, 500), try aliveIn(second.session));
}

/// The numbers of a crowd of twenty.
const twenty = "\"capacity\":100,\"spawn_at_start\":20,\"region_size\":40";

test "a crowd that a script takes away and makes again in one step is drawn" {
    var fixture = try Fixture.initWith("{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Swarm\",\"parent\":null,\"components\":{\"Transform\":{},\"Crowd\":{" ++ twenty ++ "}}}]}");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(5);
    const swarm = session.findEntityByName("Swarm") orelse return error.TestUnexpectedResult;
    try expect(try drawnBy(session, swarm) == session.crowds.instanceOf(swarm).?);

    var buffer: [64]u8 = undefined;
    _ = try fixture.run(
        \\zigame.world.destroy(zigame.world.find("Swarm"))
        \\local again = zigame.world.spawn("Swarm")
        \\again:add("Transform")
        \\again:add("Crowd", { capacity = 100, spawn_at_start = 20, region_size = 40 })
    , &buffer);
    // The number that was just given back is the first to be given out.
    try expectEqual(@as(?api.Entity, swarm), session.findEntityByName("Swarm"));
    try fixture.ops().step(1);
    try expect(try drawnBy(session, swarm) == session.crowds.instanceOf(swarm).?);
}

test "a level's crowd is drawn when the level's file is read again" {
    var fixture = try Fixture.initWith(
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,30,40]},"Camera":{"active":true}}}]}
    );
    defer fixture.deinit();
    const session = fixture.session;
    const level = "scenes/level.json";
    try session.project.writeFile(level, "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Swarm\",\"parent\":null,\"components\":{\"Transform\":{},\"Crowd\":{" ++ twenty ++ "}}}]}");
    _ = try scene_ops.loadAdditive(session, level);
    session.tick(Session.fixed_dt);
    const swarm = session.findEntityByName("Swarm") orelse return error.TestUnexpectedResult;
    try expect(try drawnBy(session, swarm) == session.crowds.instanceOf(swarm).?);

    // What the watcher does when the file changes: every thing it still has keeps its number.
    scene_ops.reloadAdditive(session, level);
    try expectEqual(@as(?api.Entity, swarm), session.findEntityByName("Swarm"));
    session.tick(Session.fixed_dt);
    try expect(try drawnBy(session, swarm) == session.crowds.instanceOf(swarm).?);
}

/// The crowd the renderer finds on `entity`.
fn drawnBy(session: *Session, entity: api.Entity) !*crowd.Instance {
    const handle = session.world.getComponent(entity, crowd.Handle) orelse return error.NotDrawn;
    return handle.instance;
}

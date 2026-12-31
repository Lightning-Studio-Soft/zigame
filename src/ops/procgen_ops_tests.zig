//! The procedural worlds through the Session's doors (docs/PROCGEN.md): a `Planet` component becomes a streamed world with numbers
//! `planet_stats` answers; an edit while stopped is written to the log file
//! the component names and the scene saved, and a second session replays it
//! to the same digest; an edit while playing is the game's and Stop forgets
//! it; `regenerate_region` drops and rebuilds; the chunks are static bodies a
//! ray hits, dropped with `collision` off; `zigame.planet.dig` digs. One that
//! a person or an agent makes new is drawn as one surface.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const crowd_ops = @import("crowd_ops.zig");
const save_ops = @import("save_ops.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const scene_ops = @import("scene_ops.zig");
const behaviour = @import("../project/behaviour.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const weather_rules = @import("../environment/weather.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A small, fast planet: 40 m, 4 m of relief, 8-cell chunks at 3 levels, drawn
/// in bands, over a graph file of hills and no caves (the default graph's caves
/// open the pole, which is where every test here digs and casts).
const planet_json =
    \\{"Transform":{"position":[0,0,0]},"Planet":{"radius":40,"seed":3,"max_height":4,"resolution":8,"detail":3,"seamless":false,"graph":"assets/hills.gen.json"}}
;
const hills_graph =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3}
    \\]}
;
/// Straight above the north pole: what every flush here streams around.
const above_pole = [3]f32{ 0, 46, 0 };

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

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
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/hills.gen.json", .data = hills_graph });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn reopen(self: *Fixture) !void {
        self.session.deinit();
        self.session = try Session.open(allocator, std.testing.io, self.root);
        try self.session.loadDefaultScene();
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn spawnPlanet(self: *Fixture) !api.Entity {
        return self.ops().spawn(.{ .name = "Home World", .components_json = planet_json });
    }

    fn statsOf(self: *Fixture, entity: api.Entity) !api.PlanetStats {
        const rows = try self.ops().planetStats(allocator, .{ .entity = entity });
        defer Session.freePlanetStats(allocator, rows);
        try expectEqual(@as(usize, 1), rows.len);
        return rows[0];
    }

    fn readFile(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    /// Dig at a place of the world, and answer the file that keeps it.
    fn dig(self: *Fixture, entity: api.Entity, place: [3]f32) !api.EditPlanetResult {
        const result = try self.ops().editPlanet(.{ .entity = entity, .op = .dig, .center = place, .radius = 1.5 });
        try expect(result.saved);
        try expectEqual(@as(usize, 0), result.getProblem().len);
        return result;
    }

    /// A world's edits, as a file holds them. Free with the allocator.
    fn editsOf(self: *Fixture, entity: api.Entity) ![]u8 {
        procgen_ops.sync(self.session);
        const instance = self.session.procgen.registry.get(entity) orelse return error.TestUnexpectedResult;
        return instance.world.edits.toJson(allocator);
    }

    /// Two worlds with other edits each, and a second session finds them so.
    fn expectKeptApart(self: *Fixture, entities: [2]api.Entity, names: [2][]const u8) !void {
        var kept: [2][]u8 = undefined;
        for (&kept, entities) |*text, entity| text.* = try self.editsOf(entity);
        defer for (kept) |text| allocator.free(text);
        try expect(!std.mem.eql(u8, kept[0], kept[1]));
        try self.reopen();
        for (kept, names) |text, name| {
            const read = try self.editsOf(self.session.findEntityByName(name) orelse return error.TestUnexpectedResult);
            defer allocator.free(read);
            try std.testing.expectEqualStrings(text, read);
        }
    }
};

/// Whether the planet or the volume of an entity is drawn as one surface.
fn seamlessOf(session: *Session, entity: api.Entity) !bool {
    if (session.world.getComponent(entity, components.Planet)) |planet| return planet.seamless;
    const volume = session.world.getComponent(entity, components.TerrainVolume) orelse return error.TestUnexpectedResult;
    return volume.seamless;
}

test "a planet or a volume made new is drawn as one surface, unless the request says otherwise" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;

    // Spawned.
    try expect(try seamlessOf(session, try ops.spawn(.{ .name = "Moon", .components_json = "{\"Transform\":{},\"Planet\":{\"radius\":40}}" })));
    const banded = try ops.spawn(.{ .name = "Banded", .components_json = "{\"Transform\":{},\"Planet\":{\"radius\":40,\"seamless\":false}}" });
    try expect(!try seamlessOf(session, banded));
    // One that is there keeps its own, whatever else of it is set.
    try ops.setComponent(.{ .entity = banded, .component = "Planet", .fields_json = "{\"radius\":50}" });
    try expect(!try seamlessOf(session, banded));

    // Added to an entity, with nothing said of it.
    var plain: [2]api.Entity = undefined;
    for (&plain) |*entity| entity.* = try ops.spawn(.{ .name = "Plain", .components_json = "{\"Transform\":{}}" });
    try ops.setComponent(.{ .entity = plain[0], .component = "TerrainVolume", .fields_json = "{}" });
    try expect(try seamlessOf(session, plain[0]));

    // In a batch: added, set where it is, spawned.
    var text: [512]u8 = undefined;
    const rows = try std.fmt.bufPrint(&text,
        \\[{{"entity":{d},"component":"Planet","fields":{{"radius":30}}}},
        \\ {{"entity":{d},"component":"Planet","fields":{{"radius":60}}}},
        \\ {{"do":"spawn","name":"Hill","components":{{"Transform":{{}},"TerrainVolume":{{"size":[16,16,16]}}}}}}]
    , .{ plain[1], banded });
    const edited = try ops.editEntities(allocator, .{ .edits_json = rows });
    defer edited.deinit();
    try std.testing.expectEqualStrings("", edited.refused);
    try expect(try seamlessOf(session, plain[1]));
    try expect(!try seamlessOf(session, banded));
    try expect(try seamlessOf(session, edited.spawned[0]));

    // Placed.
    const placed = try ops.place(allocator, .{ .checkpoint = false, .entities_json =
        \\[{"name":"Field","position":[0,0,0],"components":{"TerrainVolume":{"size":[16,16,16]}}},
        \\ {"name":"Old field","position":[0,0,0],"components":{"TerrainVolume":{"size":[16,16,16],"seamless":false}}}]
    });
    defer placed.deinit();
    try std.testing.expectEqualStrings("", placed.refused);
    try expect(try seamlessOf(session, placed.roots[0]));
    try expect(!try seamlessOf(session, placed.roots[1]));
}

test "what the agent makes new while the game plays is one surface in the scene Stop restores too" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const plain = try fixture.ops().spawn(.{ .name = "Plain", .components_json = "{\"Transform\":{}}" });
    try fixture.ops().setPlayState(.playing);
    try session.agentOps().setComponent(.{ .entity = plain, .component = "TerrainVolume", .fields_json = "{\"size\":[16,16,16]}" });
    try expect(try seamlessOf(session, plain));
    try fixture.ops().setPlayState(.stopped);
    try expect(try seamlessOf(session, plain));
}

test "a scene that does not say how a world is drawn has it in bands, and so has a copy, a prefab of it and what a script adds" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    // As every scene was written before a world could be drawn otherwise.
    try session.project.writeFile("scenes/old.json",
        \\{"zigame_scene": 1, "entities": [{"id": 1, "name": "Old World", "components": {"Transform": {}, "Planet": {"radius": 40}}}]}
    );
    try ops.loadScene("scenes/old.json");
    const old = session.findEntityByName("Old World") orelse return error.TestUnexpectedResult;
    try expect(!try seamlessOf(session, old));
    const copies = try ops.duplicate(allocator, &.{old});
    defer allocator.free(copies);
    try expect(!try seamlessOf(session, copies[0]));
    const made = try ops.makePrefab(allocator, .{ .entity = old });
    defer Session.freeMadePrefab(allocator, made);
    try expect(!try seamlessOf(session, try ops.instantiate(.{ .path = made.path, .name = "Moon" })));
    var script = try ops.runLua(allocator, .{ .source = "zigame.world.spawn('Scripted'):add('Planet', { radius = 40 })" });
    defer script.deinit();
    try std.testing.expectEqualStrings("", script.err);
    try expect(!try seamlessOf(session, session.findEntityByName("Scripted") orelse return error.TestUnexpectedResult));
    // Saved again, it still does not say.
    try ops.saveScene("scenes/old.json");
    const text = try fixture.readFile("scenes/old.json");
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "seamless") == null);
}

test "a Planet component becomes a streamed world with numbers, and an entity without one is NotFound" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const none = try ops.planetStats(allocator, .{});
    defer Session.freePlanetStats(allocator, none);
    try expectEqual(@as(usize, 0), none.len);

    const planet = try fixture.spawnPlanet();
    const before = try fixture.statsOf(planet);
    try std.testing.expectEqualStrings("Home World", before.getName());
    try expectEqual(api.PlanetKind.planet, before.kind);
    try expectEqual(@as(i32, 3), before.seed);
    try expectEqual(@as(u32, 0), before.chunk_builds);

    fixture.session.flushProcgen(above_pole);
    const after = try fixture.statsOf(planet);
    try expect(after.visible > 0);
    try expect(after.triangles > 0);
    try expectEqual(@as(u32, 0), after.pending);
    try expect(after.chunk_builds > 0);
    try expect(after.digest != 0);
    try expect(after.per_level[0] > 0);
    try std.testing.expectEqualStrings("assets/hills.gen.json", after.getGraph());

    const camera = fixture.session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.NotFound, ops.planetStats(allocator, .{ .entity = camera }));
    try std.testing.expectError(error.NotFound, ops.editPlanet(.{ .entity = camera, .center = .{ 0, 0, 0 } }));
    try std.testing.expectError(error.NotFound, ops.regenerateRegion(.{ .entity = camera }));
}

test "before Play a crowd is drawn on the planet it stands on, where its first step puts it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    _ = try fixture.spawnPlanet();
    const swarm = try fixture.ops().spawn(.{ .name = "Swarm", .components_json =
        \\{"Transform":{"position":[0,50,0]},"Crowd":{"capacity":64,"spawn_at_start":40,"spawn_radius":8,"region_size":20,"separation":0,"max_slope":10}}
    });
    crowd_ops.sync(session);
    const sim = &session.crowds.instanceOf(swarm).?.sim;
    var heights: std.ArrayList(f32) = .empty;
    defer heights.deinit(allocator);
    const still = try sim.drawnUnits(allocator, &heights);
    try expectEqual(@as(u32, 40), still.count);
    var ids: [40]u32 = undefined;
    var drawn: [40]f32 = undefined;
    for (&ids, &drawn, 0..) |*id, *height, index| {
        id.* = still.id[index];
        height.* = still.y[index];
        // On the ground (40 m, 4 m of relief), not ten metres up where the crowd is.
        try expect(height.* > 34 and height.* < 45);
        try expectEqual(@as(f32, 50), sim.units.y[index]);
    }
    try session.crowds.tick(&session.world, 1.0 / 30.0);
    try expectEqual(@as(u64, 1), sim.tick_index);
    for (ids, drawn) |id, height| try expectEqual(height, sim.units.y[sim.units.indexOfId(id).?]);
}

test "an edit while stopped remeshes its chunks, names and writes the edit log, saves the scene, and a second session replays it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const untouched = (try fixture.statsOf(planet)).digest;

    const instance = fixture.session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    const surface = instance.world.surfacePoint(.{ 0, 1, 0 });
    const result = try ops.editPlanet(.{ .entity = planet, .op = .dig, .center = surface, .radius = 1.5 });
    try expect(result.chunks >= 1 and result.chunks <= 8);
    try expect(result.saved);
    try expectEqual(@as(u32, 1), result.edits);
    try std.testing.expectEqualStrings("assets/home-world.edits.json", result.getEditsPath());

    // The component names the file, the file holds the edit, the scene has it.
    const component = fixture.session.world.getComponent(planet, components.Planet) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("assets/home-world.edits.json", component.getEdits());
    const log_text = try fixture.readFile("assets/home-world.edits.json");
    defer allocator.free(log_text);
    try expect(std.mem.indexOf(u8, log_text, "\"op\": \"dig\"") != null);
    const scene_text = try fixture.readFile("scenes/main.json");
    defer allocator.free(scene_text);
    try expect(std.mem.indexOf(u8, scene_text, "home-world.edits.json") != null);

    const edited = try fixture.statsOf(planet);
    try expect(edited.digest != untouched);
    try expectEqual(@as(u32, 1), edited.edits);

    // Refusals: a radius of nothing, a bad half extent.
    try std.testing.expectError(error.InvalidField, ops.editPlanet(.{ .entity = planet, .center = surface, .radius = 0 }));
    try std.testing.expectError(error.InvalidField, ops.editPlanet(.{ .entity = planet, .shape = .box, .center = surface, .half_extents = .{ 1, 0, 1 } }));

    // A fresh session reads the scene and the log back and lands on the same chunks.
    try fixture.reopen();
    const reopened = fixture.session.findEntityByName("Home World") orelse return error.TestUnexpectedResult;
    fixture.session.flushProcgen(above_pole);
    const replayed = try fixture.statsOf(reopened);
    try expectEqual(@as(u32, 1), replayed.edits);
    try expectEqual(edited.digest, replayed.digest);
    try std.testing.expectEqualStrings("assets/home-world.edits.json", replayed.getEdits());
}

test "an edit log written by hand right after a dig is read, and the digs themselves are not read back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const planet = try fixture.spawnPlanet();
    const watcher = session.watcher orelse return error.TestUnexpectedResult;
    const dug = try fixture.dig(planet, .{ 0, 40, 0 });
    const once = try fixture.editsOf(planet);
    defer allocator.free(once);
    const by_hand = try std.fmt.allocPrint(allocator, "{s}\n", .{once});
    defer allocator.free(by_hand);
    {
        // The watcher looks at neither before both are there.
        watcher.scan_mutex.lockUncancelable(session.io);
        defer watcher.scan_mutex.unlock(session.io);
        _ = try fixture.dig(planet, .{ 40, 0, 0 });
        try session.project.writeFile(dug.getEditsPath(), by_hand);
    }
    for (0..3) |_| watcher.scanOnce();
    session.applyFileChanges();
    const left = try fixture.editsOf(planet);
    defer allocator.free(left);
    try std.testing.expectEqualStrings(once, left);
    try expectEqual(@as(u32, 0), session.reloads);
}

test "scene guard: an edit log that does not load is never written over" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const surface = fixture.session.procgen.registry.get(planet).?.world.surfacePoint(.{ 0, 1, 0 });
    const request = api.EditPlanetRequest{ .entity = planet, .op = .dig, .center = surface, .radius = 1.5 };
    try expect((try fixture.ops().editPlanet(request)).saved);
    const broken = "{\"version\":2,\"edits\":[]}";
    try fixture.session.project.writeFile("assets/home-world.edits.json", broken);
    const refused = try fixture.ops().editPlanet(request);
    try expect(!refused.saved);
    try std.testing.expectEqualStrings("assets/home-world.edits.json is no edit log, and was left as it is (NotAnEditLog)", refused.getProblem());
    const held = try fixture.readFile("assets/home-world.edits.json");
    defer allocator.free(held);
    try std.testing.expectEqualStrings(broken, held);
}

test "a copy that is dug keeps its digs in a file of its own, and what it is a copy of keeps its" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = try fixture.spawnPlanet();
    _ = try fixture.dig(first, .{ 0, 40, 0 });
    const copies = try fixture.ops().duplicate(allocator, &.{first});
    defer allocator.free(copies);
    // What it was copied with is in its file too.
    const in_copy = try fixture.dig(copies[0], .{ 40, 0, 0 });
    try std.testing.expectEqualStrings("assets/home-world-2.edits.json", in_copy.getEditsPath());
    try expectEqual(@as(u32, 2), in_copy.edits);
    const in_first = try fixture.dig(first, .{ 0, 0, 40 });
    try std.testing.expectEqualStrings("assets/home-world.edits.json", in_first.getEditsPath());
    try expectEqual(@as(u32, 2), in_first.edits);
    // The one that was dug first goes on in its own file, and so does the copy.
    _ = try fixture.dig(copies[0], .{ -40, 0, 0 });
    try fixture.expectKeptApart(.{ first, copies[0] }, .{ "Home World", "Home World_2" });
}

test "an instance of a prefab that is dug keeps its digs to itself" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = try fixture.spawnPlanet();
    _ = try fixture.dig(first, .{ 0, 40, 0 });
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = first });
    defer Session.freeMadePrefab(allocator, made);
    const moon = try fixture.ops().instantiate(.{ .path = made.path, .name = "Moon" });
    const dug = try fixture.dig(moon, .{ 40, 0, 0 });
    try std.testing.expectEqualStrings("assets/moon.edits.json", dug.getEditsPath());
    try expectEqual(@as(u32, 2), dug.edits);
    try fixture.expectKeptApart(.{ first, moon }, .{ "Home World", "Moon" });
}

test "worlds of one name dig into a file each, and never into one that is there already" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Another scene's world of that name, for all this one knows.
    const others = "{\"version\":1,\"edits\":[]}";
    try fixture.session.project.writeFile("assets/home-world-2.edits.json", others);
    for ([3][]const u8{ "assets/home-world.edits.json", "assets/home-world-3.edits.json", "assets/home-world-4.edits.json" }) |path| {
        const dug = try fixture.dig(try fixture.spawnPlanet(), .{ 0, 40, 0 });
        try std.testing.expectEqualStrings(path, dug.getEditsPath());
        try expectEqual(@as(u32, 1), dug.edits);
    }
    const held = try fixture.readFile("assets/home-world-2.edits.json");
    defer allocator.free(held);
    try std.testing.expectEqualStrings(others, held);
}

test "an edit while playing is the running game's: not saved, and Stop forgets it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const clean = (try fixture.statsOf(planet)).digest;
    const instance = fixture.session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    const surface = instance.world.surfacePoint(.{ 0, 1, 0 });

    try ops.setPlayState(.playing);
    const result = try ops.editPlanet(.{ .entity = planet, .op = .fill, .center = .{ surface[0], surface[1] + 1, surface[2] }, .radius = 1.5 });
    try expect(result.chunks >= 1);
    try expect(!result.saved);
    try expectEqual(@as(usize, 0), result.getEditsPath().len);
    try expect((try fixture.statsOf(planet)).digest != clean);
    // The component never learned a file.
    const component = fixture.session.world.getComponent(planet, components.Planet) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(usize, 0), component.getEdits().len);

    try ops.setPlayState(.stopped);
    fixture.session.flushProcgen(above_pole);
    const restored = try fixture.statsOf(planet);
    try expectEqual(@as(u32, 0), restored.edits);
    try expectEqual(clean, restored.digest);
}

test "how the levels of a world meet can change while the game plays, and what it dug stays dug" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const planet = try fixture.spawnPlanet();
    session.flushProcgen(above_pole);
    try fixture.ops().setPlayState(.playing);
    const instance = session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    const serial = instance.serial;
    try expect((procgen_ops.scriptEdit(session, .dig, instance.world.surfacePoint(.{ 0, 1, 0 }), 2) orelse 0) > 0);
    session.flushProcgen(above_pole);
    const in_bands = (try fixture.statsOf(planet)).digest;
    for ([_]bool{ true, false }) |seamless| {
        session.world.getComponentMut(planet, components.Planet).?.seamless = seamless;
        session.flushProcgen(above_pole);
        const now = session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
        const stats = now.world.stats();
        errdefer std.debug.print("seamless {}: {d} edits, {d} chunks drawn, {d} to come\n", .{ seamless, stats.edits, stats.visible, stats.pending });
        try expectEqual(seamless, now.world.currentSpec().seamless);
        try expectEqual(@as(usize, 1), now.world.edits.count());
        try expect(stats.visible > 0 and stats.pending == 0);
        // The same world, so what stands on its ground goes on standing.
        try expectEqual(serial, now.serial);
    }
    try expectEqual(in_bands, (try fixture.statsOf(planet)).digest);
}

test "regenerate_region drops chunks in a region or all of them and builds them back to the same digest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const before = try fixture.statsOf(planet);

    const region = try ops.regenerateRegion(.{ .entity = planet, .center = .{ 0, 40, 0 }, .radius = 6, .now = true });
    try expect(region.dropped > 0 and region.dropped < before.cached);
    try expectEqual(region.dropped, region.rebuilt);
    try expectEqual(before.digest, (try fixture.statsOf(planet)).digest);

    const all = try ops.regenerateRegion(.{ .entity = planet, .now = true });
    try expectEqual(before.cached, all.dropped);
    try expect(all.rebuilt > 0);
    try expectEqual(before.digest, (try fixture.statsOf(planet)).digest);

    // Not now: dropped, pending until the next frames stream them.
    const later = try ops.regenerateRegion(.{ .entity = planet, .center = .{ 0, 40, 0 }, .radius = 6 });
    try expectEqual(@as(u32, 0), later.rebuilt);
    try expect((try fixture.statsOf(planet)).pending > 0);
    try std.testing.expectError(error.InvalidField, ops.regenerateRegion(.{ .entity = planet, .radius = -1 }));
}

test "the visible chunks are static bodies a ray hits, dropped when collision is off or the component goes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const simulation = fixture.session.physics orelse return error.SkipZigTest;
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const stats = try fixture.statsOf(planet);
    try expect(stats.collision_bodies > 0);
    try expectEqual(@as(usize, stats.collision_bodies), simulation.staticMeshCount());

    simulation.step(1.0 / 60.0);
    const hit = simulation.raycast(math.vec3(0, 60, 0), math.vec3(0, -1, 0), 40) orelse return error.TestUnexpectedResult;
    try expectEqual(planet, hit.entity);
    try expect(hit.point[1] > 30 and hit.point[1] < 46);

    try ops.setComponent(.{ .entity = planet, .component = "Planet", .fields_json = "{\"collision\":false}" });
    _ = fixture.session.pump();
    try expectEqual(@as(usize, 0), simulation.staticMeshCount());
    try ops.setComponent(.{ .entity = planet, .component = "Planet", .fields_json = "{\"collision\":true}" });
    _ = fixture.session.pump();
    try expect(simulation.staticMeshCount() > 0);

    // Stop resets the physics world; the bodies come back on the next frame.
    try ops.setPlayState(.playing);
    try ops.setPlayState(.stopped);
    _ = fixture.session.pump();
    try expect(simulation.staticMeshCount() > 0);

    try ops.removeComponent(planet, "Planet");
    _ = fixture.session.pump();
    try expectEqual(@as(usize, 0), simulation.staticMeshCount());
    const none = try ops.planetStats(allocator, .{});
    defer Session.freePlanetStats(allocator, none);
    try expectEqual(@as(usize, 0), none.len);
}

test "ground that comes with the number of ground that went, within one frame, is solid where it stands" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const simulation = fixture.session.physics orelse return error.SkipZigTest;
    const entity = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    simulation.step(1.0 / 60.0);
    const above = math.vec3(0, 60, 0);
    const down = math.vec3(0, -1, 0);
    const before = simulation.raycast(above, down, 40) orelse return error.TestUnexpectedResult;

    // As one snapshot of a match brings them: a smaller planet in as many chunks.
    procgen_ops.destroyWithGround(fixture.session, entity);
    try expectEqual(@as(usize, 0), simulation.staticMeshCount());
    try fixture.session.world.createEntityWithId(entity);
    try fixture.ops().setComponent(.{ .entity = entity, .component = "Transform", .fields_json = "{}" });
    try fixture.ops().setComponent(.{ .entity = entity, .component = "Planet", .fields_json =
        \\{"radius":36,"seed":3,"max_height":4,"resolution":8,"detail":3,"graph":"assets/hills.gen.json"}
    });
    fixture.session.flushProcgen(above_pole);
    simulation.step(1.0 / 60.0);
    const after = simulation.raycast(above, down, 40) orelse return error.TestUnexpectedResult;
    const surface = fixture.session.procgen.registry.get(entity).?.world.surfacePoint(.{ 0, 1, 0 });
    try std.testing.expectApproxEqAbs(surface[1], after.point[1], 0.5);
    try expect(before.point[1] - after.point[1] > 2);
}

test "zigame.planet.dig digs the world under a world point and density reads it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const instance = fixture.session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    const surface = instance.world.surfacePoint(.{ 0, 1, 0 });
    var source_buffer: [512]u8 = undefined;
    const source = try std.fmt.bufPrint(&source_buffer,
        \\local below = zigame.planet.density({d}, {d}, {d})
        \\local chunks = zigame.planet.dig({d}, {d}, {d}, 2)
        \\local after = zigame.planet.density({d}, {d}, {d})
        \\local nowhere = zigame.planet.density(500, 500, 500)
        \\return {{ below = below, chunks = chunks, after = after, nowhere = nowhere }}
    , .{ surface[0], surface[1] - 0.5, surface[2], surface[0], surface[1], surface[2], surface[0], surface[1] - 0.5, surface[2] });
    var result = try ops.runLua(allocator, .{ .source = source });
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.err);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value_json, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try expect(number(object.get("below").?) < 0);
    try expect(number(object.get("chunks").?) >= 1);
    try expect(number(object.get("after").?) > 0);
    // A nil table entry is no entry at all in Lua: absent, or null.
    const nowhere = object.get("nowhere");
    try expect(nowhere == null or nowhere.? == .null);
    try expectEqual(@as(u32, 1), (try fixture.statsOf(planet)).edits);
}

test "a script finds the ground from orbit, the up there, and the ruins the seed placed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    try fixture.session.project.writeFile("assets/ruins.wfc.json",
        \\{"size": [3, 3], "tile_size": 2, "placement": {"count": 3, "slope_max": 5},
        \\ "tiles": [{"name": "stone", "sockets": ["o", "o", "o", "o"], "pieces": [{"mesh": "cube", "offset": [0, 0.5, 0]}]}]}
    );
    const planet = try ops.spawn(.{ .name = "Ruined World", .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"Planet\":{\"radius\":40,\"seed\":3,\"max_height\":4,\"resolution\":8,\"detail\":3,\"seamless\":false,\"graph\":\"assets/hills.gen.json\",\"structures\":\"assets/ruins.wfc.json\"}}" });
    const stats = try fixture.statsOf(planet);
    try expectEqual(@as(u32, 3), stats.structures);
    try expectEqual(@as(u32, 27), stats.structure_pieces);

    var result = try ops.runLua(allocator, .{ .source =
        \\local ground = zigame.planet.ground(0, 400, 0)
        \\local up = zigame.planet.up(0, 400, 0)
        \\local sites = zigame.planet.structures()
        \\local nearest = zigame.planet.nearest_structure(sites[2].x, sites[2].y + 1, sites[2].z)
        \\return { gy = ground.y, gx = ground.x, uy = up.y, count = #sites, pieces = sites[1].pieces,
        \\         nearest = nearest.index, distance = nearest.distance, density = zigame.planet.density(ground.x, ground.y - 0.3, ground.z) }
    });
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.err);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value_json, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    // From 400 m up (outside the octree), the ground straight below: the
    // unedited surface at the pole, to a few centimetres.
    const instance = fixture.session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    const pole = instance.world.surfacePoint(.{ 0, 1, 0 });
    try std.testing.expectApproxEqAbs(@as(f64, pole[1]), number(object.get("gy").?), 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 0), number(object.get("gx").?), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 1), number(object.get("uy").?), 1e-6);
    try expect(number(object.get("density").?) < 0);
    try expectEqual(@as(f64, 3), number(object.get("count").?));
    try expectEqual(@as(f64, 9), number(object.get("pieces").?));
    try expectEqual(@as(f64, 2), number(object.get("nearest").?));
    try expect(number(object.get("distance").?) < 1.5);
}

test "a rollback save forgets a dig made after it, and the world meshes as the save saw it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const planet = try fixture.spawnPlanet();
    fixture.session.flushProcgen(above_pole);
    const untouched = (try fixture.statsOf(planet)).digest;
    try ops.setPlayState(.playing);
    const state_snapshot = @import("../net/state_snapshot.zig");
    const save = try state_snapshot.StateSnapshot.capture(allocator, fixture.session);
    defer save.destroy(fixture.session);

    const instance = fixture.session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    const surface = instance.world.surfacePoint(.{ 0, 1, 0 });
    var source_buffer: [128]u8 = undefined;
    const source = try std.fmt.bufPrint(&source_buffer, "return zigame.planet.dig({d}, {d}, {d}, 2)", .{ surface[0], surface[1], surface[2] });
    var result = try ops.runLua(allocator, .{ .source = source });
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.err);
    const dug = try fixture.statsOf(planet);
    try expectEqual(@as(u32, 1), dug.edits);
    try expect(dug.digest != untouched);

    // The frame the dig happened on is taken back: so is the dig.
    try save.restore(fixture.session);
    const rewound = try fixture.statsOf(planet);
    try expectEqual(@as(u32, 0), rewound.edits);
    try expectEqual(untouched, rewound.digest);
}

test "while playing the world streams around the game's camera, not the editor's; stopped, around the editor's" {
    // Found by the Seedworld live drive: the editor played on its fly camera,
    // so the explorer's ground stayed at the coarsest level while the game
    // camera looked at it — ruins floated over a blurred hill and no pines grew.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const planet = try fixture.spawnPlanet();
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    try ops.setComponent(.{ .entity = camera, .component = "Transform", .fields_json = "{\"position\":[0,46,0]}" });
    // The editor's own camera is under the south pole.
    session.setProcgenFocus(.{ 0, -46, 0 });
    _ = session.pump();
    const instance = session.procgen.registry.get(planet) orelse return error.TestUnexpectedResult;
    try expect(instance.world.camera[1] < 0);

    try ops.setPlayState(.playing);
    for (0..3) |_| {
        _ = session.pump();
        session.tick(Session.fixed_dt);
    }
    try expect(instance.world.camera[1] > 0);
    // Paused, the person looks around with the editor's camera again.
    try ops.setPlayState(.paused);
    _ = session.pump();
    try expect(instance.world.camera[1] < 0);
    // …but a stepped frame is the game's: its chunks are the sim camera's.
    try ops.step(1);
    try expect(instance.world.camera[1] > 0);
}

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => std.math.nan(f64),
    };
}

test "a script reads the density and a screenshot draws the world before the session ever pumped" {
    // What `zigame lua` and `zigame screenshot` are: a fresh process that
    // never pumps. Found live: `zigame.planet.density` answered nil and the
    // screenshot was empty, because only `pump` filled the registry.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    _ = try fixture.spawnPlanet();
    var result = try ops.runLua(allocator, .{ .source = "return zigame.planet.density(0, 0, 0)" });
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.err);
    // The centre of a 40 m planet is rock: a number well below zero, not nil.
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.value_json, .{});
    defer parsed.deinit();
    try expect(number(parsed.value) < -10);

    var recorder = RegistryRecorder{ .session = fixture.session };
    fixture.session.setRenderer(recorder.renderer());
    defer fixture.session.setRenderer(null);
    try ops.screenshot(.{ .path = "captures/first.png", .width = 8, .height = 8 });
    try expectEqual(@as(usize, 1), recorder.worlds_at_render);
}

/// A screenshot backend that renders nothing and counts the procedural
/// worlds the session holds at render time — what the real backends draw.
const RegistryRecorder = struct {
    session: *Session,
    worlds_at_render: usize = 0,

    fn renderer(self: *RegistryRecorder) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderSession = renderSession };

    fn blank(gpa: std.mem.Allocator, width: u32, height: u32) ![]u8 {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return pixels;
    }

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const @import("../ecs/world.zig").World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = world;
        _ = camera;
        _ = time;
        const self: *RegistryRecorder = @ptrCast(@alignCast(ctx));
        self.worlds_at_render = self.session.procgen.registry.count();
        return blank(gpa, width, height);
    }

    fn renderSession(ctx: *anyopaque, gpa: std.mem.Allocator, session: *Session, camera: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        _ = camera;
        const self: *RegistryRecorder = @ptrCast(@alignCast(ctx));
        self.worlds_at_render = session.procgen.registry.count();
        return blank(gpa, width, height);
    }
};

test "the default edit-log path is the entity's name as a slug, or the id" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("assets/home-world.edits.json", procgen_ops.defaultEditsPath(&buffer, "Home World", 3));
    try std.testing.expectEqualStrings("assets/mars-2.edits.json", procgen_ops.defaultEditsPath(&buffer, "  Mars (2) ", 3));
    try std.testing.expectEqualStrings("assets/world-9.edits.json", procgen_ops.defaultEditsPath(&buffer, "!!!", 9));
}

// ─── The floating origin through the Session (docs/PROCGEN.md) ─────────────

test "the floating origin re-centres a playing world on its camera, keeps a falling body's speed, and Stop puts everything back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    try ops.setComponent(.{ .entity = camera, .component = "Transform", .fields_json = "{\"position\":[3000,2,0]}" });
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{}}" });
    const crate = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[3000,40,0]},\"RigidBody\":{\"motion\":\"dynamic\"},\"Collider\":{\"shape\":\"box\"}}" });

    // The host streams around its own camera: that focus moves with the world.
    session.setProcgenFocus(.{ 3000, 2, 0 });
    try ops.setPlayState(.playing);
    // Ten frames of falling, then the frame that re-centres (the first tick
    // already sees the camera 3 km out).
    try ops.step(10);
    try expectEqual([3]f32{ 3000 - 3072, 2, 0 }, session.procgen.focus.?);
    const origin = @import("../procgen/floating_origin.zig").stateOf(&session.world) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(i32, 6), origin.origin[0]);
    try expectEqual(@as(u32, 1), origin.shifts);
    const camera_x = session.world.getComponent(camera, components.Transform).?.position[0];
    try expectEqual(@as(f32, 3000 - 3072), camera_x);
    const crate_at = session.world.getComponent(crate, components.Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 3000 - 3072), crate_at[0], 1e-3);
    // Still falling at the speed ten frames of gravity give it: the physics
    // world was made again from the shifted Transforms, speed carried over.
    const simulation = session.physics orelse return error.TestUnexpectedResult;
    const velocity = simulation.getVelocity(crate) orelse return error.TestUnexpectedResult;
    try expect(velocity[1] < -1.0);
    try ops.step(1);
    try expect(session.world.getComponent(crate, components.Transform).?.position[1] < crate_at[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 3000 - 3072), session.world.getComponent(crate, components.Transform).?.position[0], 1e-3);

    try ops.setPlayState(.stopped);
    const restored = @import("../procgen/floating_origin.zig").stateOf(&session.world) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(i32, 0), restored.origin[0]);
    try expectEqual(@as(f32, 3000), session.world.getComponent(camera, components.Transform).?.position[0]);
}

test "effects: a fire that burns stays over the land when the origin moves" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    try ops.setComponent(.{ .entity = camera, .component = "Transform", .fields_json = "{\"position\":[3000,2,0]}" });
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{}}" });
    try ops.setPlayState(.playing);
    const fire = session.effects.play(&.{ .name = "fire", .place = .{ .position = .{ 3005, 0, 4 } } }) orelse return error.NothingPlays;
    try ops.step(10);
    try expectEqual(@as(u32, 1), @import("../procgen/floating_origin.zig").stateOf(&session.world).?.shifts);
    try expectEqual([3]f32{ 3005 - 3072, 0, 4 }, session.effects.find(fire).?.place.position);
}

/// Whose game it is, for a row of `project/behaviour.zig`: a new one's, one of 1.0.0 as it is, and
/// the same with the row turned on.
const Whose = struct {
    engine: ?[]const u8 = null,
    block: ?[]const u8 = null,

    fn tell(self: Whose, session: *Session) !void {
        if (self.engine) |version| try session.project.setManifestKey(allocator, "engine", version);
        if (self.block) |said| try session.project.setManifestKey(allocator, behaviour.key, said);
    }
};

test "behaviour plant_every_leg: feet are planted on every leg, and in a game of 1.0.0 as they were until that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"plant_every_leg\":true}" },
    }, [_]bool{ true, false, true }) |whose, plants| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        const session = fixture.session;
        try whose.tell(session);
        try ops.setPlayState(.playing);
        try expectEqual(plants, session.world.plants_every_leg);
        // Another world takes its place.
        try ops.setPlayState(.stopped);
        try expectEqual(plants, session.world.plants_every_leg);
    }
}

test "behaviour overlaps_find_all: an overlap in a full place finds who came last, and in a game of 1.0.0 not until that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"overlaps_find_all\":true}" },
    }, [_]bool{ true, false, true }) |whose, finds_all| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        try whose.tell(session);
        // One with a lower number than all the others gets its body after them.
        const last = try session.world.createNamedEntity("Last");
        try session.world.setComponent(last, components.Transform, .{ .position = math.vec3(500, 0, 0) });
        for (0..300) |index| {
            const block = try session.world.createNamedEntity("Block");
            const at: f32 = @floatFromInt(index);
            try session.world.setComponent(block, components.Transform, .{ .position = math.vec3(500, at * 0.01, 0) });
            try session.world.setComponent(block, components.RigidBody, .{ .motion = .static });
            try session.world.setComponent(block, components.Collider, .{ .shape = .box, .size = math.splat3(0.1) });
        }
        try fixture.ops().setPlayState(.playing);
        try fixture.ops().step(2);
        try session.world.setComponent(last, components.RigidBody, .{ .motion = .static });
        try session.world.setComponent(last, components.Collider, .{ .shape = .box, .size = math.splat3(0.1) });
        try fixture.ops().step(2);
        for ([_][]const u8{ "overlap_sphere({x=500,y=0,z=0}, 9)", "overlap_box({x=500,y=0,z=0}, {x=9,y=9,z=9})" }) |call| {
            var source: [256]u8 = undefined;
            var result = try fixture.ops().runLua(allocator, .{ .source = try std.fmt.bufPrint(&source, "local found, last = zigame.physics.{s}, false for _, one in ipairs(found) do last = last or one.name == \"Last\" end return #found, last", .{call}) });
            defer result.deinit();
            errdefer std.debug.print("\n[{s}] {s} {s}\n", .{ call, result.value_json, result.err });
            try expect(std.mem.indexOf(u8, result.value_json, "128") != null);
            try expectEqual(finds_all, std.mem.indexOf(u8, result.value_json, "true") != null);
        }
    }
}

test "behaviour thin_boxes_are_solid: a ball lies on a thin shelf, and in a game of 1.0.0 falls through it until that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"thin_boxes_are_solid\":true}" },
    }, [_]bool{ true, false, true }) |whose, solid| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        try whose.tell(fixture.session);
        _ = try ops.spawn(.{ .name = "Shelf", .components_json = "{\"Transform\":{\"position\":[0,50,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[1,0.02,1]}}" });
        const ball = try ops.spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[0,50.5,0]},\"RigidBody\":{\"restitution\":0},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.2}}" });
        try ops.setPlayState(.playing);
        try ops.step(90);
        const height = fixture.session.world.getComponent(ball, components.Transform).?.position[1];
        errdefer std.debug.print("\nthe ball is at {d} m, the shelf at 50\n", .{height});
        if (solid) try std.testing.expectApproxEqAbs(@as(f32, 50.22), height, 0.03) else try expect(height < 45);
    }
}

test "behaviour saves_follow_origin: a game of 1.0.0 comes back as far off as its origin has moved, as it did, and where it was saved once that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"saves_follow_origin\":true}" },
    }, [_]bool{ true, false, true }) |whose, follows| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        const session = fixture.session;
        try whose.tell(session);
        const player = try ops.spawn(.{ .name = "Player", .components_json = "{\"Transform\":{\"position\":[0,2,0]},\"Persist\":{\"key\":\"player\"}}" });
        const rock = try ops.spawn(.{ .name = "Rock", .components_json = "{\"Transform\":{\"position\":[2900,2,0]}}" });
        var origin_buffer: [64]u8 = undefined;
        _ = try ops.spawn(.{ .name = "Origin", .components_json = try std.fmt.bufPrint(&origin_buffer, "{{\"FloatingOrigin\":{{\"focus\":{d}}}}}", .{player}) });
        try ops.setPlayState(.playing);
        try ops.step(1);

        // Three kilometres out, a hundred metres past the rock: the origin is there now.
        try walk(session, player, 3000);
        try expectEqual(@as(f32, 100), pastRock(session, player, rock));
        try ops.saveGame(.{ .slot = "far" });
        const saved_at = session.world.getComponent(player, components.Transform).?.position[0];
        try expect(saved_at < 3000);

        // Back at the start, where the origin is too.
        try walk(session, player, -3000);
        try expect(pastRock(session, player, rock) < -2800);
        try ops.loadGame("far");
        try expectEqual(if (follows) 100 else saved_at - 2900, pastRock(session, player, rock));

        // And in a game that has only just started.
        try ops.setPlayState(.stopped);
        try ops.setPlayState(.playing);
        try ops.step(1);
        try ops.loadGame("far");
        try expectEqual(if (follows) 100 else saved_at - 2900, pastRock(session, player, rock));
        // Nothing moves again by itself.
        try ops.step(2);
        try expectEqual(if (follows) 100 else saved_at - 2900, pastRock(session, player, rock));

        // A load into the stopped game leaves the scene the numbers its file has.
        try ops.setPlayState(.stopped);
        try ops.loadGame("far");
        try expectEqual(@as(f32, 2900), session.world.getComponent(rock, components.Transform).?.position[0]);

        // A save of 1.0.0's own does not say where its origin was: as far off in any game.
        try forgetOrigin(session, "far");
        try ops.setPlayState(.stopped);
        try ops.setPlayState(.playing);
        try ops.step(1);
        try ops.loadGame("far");
        try expectEqual(saved_at - 2900, pastRock(session, player, rock));
    }
}

test "a save whose entities cannot be read leaves the world and its origin where they were" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const player = try ops.spawn(.{ .name = "Player", .components_json = "{\"Transform\":{\"position\":[0,2,0]},\"Persist\":{\"key\":\"player\"}}" });
    const rock = try ops.spawn(.{ .name = "Rock", .components_json = "{\"Transform\":{\"position\":[2900,2,0]}}" });
    var origin_buffer: [64]u8 = undefined;
    _ = try ops.spawn(.{ .name = "Origin", .components_json = try std.fmt.bufPrint(&origin_buffer, "{{\"FloatingOrigin\":{{\"focus\":{d}}}}}", .{player}) });
    try ops.setPlayState(.playing);
    try ops.step(1);
    try walk(session, player, 3000);
    try ops.saveGame(.{ .slot = "far" });
    try spoilEntities(session, "far");

    try walk(session, player, -3000);
    const rock_at = session.world.getComponent(rock, components.Transform).?.position;
    const origin_at = floating_origin.placeOf(&session.world).?;
    try std.testing.expectError(error.InvalidJson, ops.loadGame("far"));
    try expectEqual(rock_at, session.world.getComponent(rock, components.Transform).?.position);
    try expectEqual(origin_at, floating_origin.placeOf(&session.world).?);
}

test "the gusts stay where they are over the land when a load moves the origin" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const player = try ops.spawn(.{ .name = "Player", .components_json = "{\"Transform\":{\"position\":[0,2,0]},\"Persist\":{\"key\":\"player\"}}" });
    const rock = try ops.spawn(.{ .name = "Rock", .components_json = "{\"Transform\":{\"position\":[2900,2,0]}}" });
    const sky = try ops.spawn(.{ .name = "Weather", .components_json = "{\"Weather\":{\"kind\":\"storm\"}}" });
    var origin_buffer: [64]u8 = undefined;
    _ = try ops.spawn(.{ .name = "Origin", .components_json = try std.fmt.bufPrint(&origin_buffer, "{{\"FloatingOrigin\":{{\"focus\":{d}}}}}", .{player}) });
    try ops.setPlayState(.playing);
    try ops.step(1);
    const weather = session.world.getComponentMut(sky, components.Weather).?;
    weather.now_wind = .{ 20, 6, 150, 40 };
    weather.begun = true;
    const here = gustAt(session, rock);
    const at = floating_origin.placeOf(&session.world).?;
    var far = at;
    far.cells[0] += 3;
    procgen_ops.moveOriginTo(session, far);
    try expect(session.world.getComponent(rock, components.Transform).?.position[0] < 2900);
    for (here, gustAt(session, rock)) |one, other| try std.testing.expectApproxEqAbs(one, other, 0.05);
    procgen_ops.moveOriginTo(session, at);
    for (here, gustAt(session, rock)) |one, other| try std.testing.expectApproxEqAbs(one, other, 0.05);
    // And when the player walks far enough, as a game plays: the gusts are
    // where they were on the land, but for the way of one tick.
    const before = wayTo(session, rock);
    session.world.getComponentMut(player, components.Transform).?.position = .{ 2000, 2, 0, 1 };
    const stood = session.world.getComponent(rock, components.Transform).?.position[0];
    try ops.step(1);
    try expect(session.world.getComponent(rock, components.Transform).?.position[0] < stood - 500);
    try std.testing.expectApproxEqAbs(before, wayTo(session, rock), 1);
}

/// Metres along X from the front of the gusts to `rock`.
fn wayTo(session: *Session, rock: api.Entity) f32 {
    return session.world.getComponent(rock, components.Transform).?.position[0] - weather_rules.windOf(&session.world).?.carried[0];
}

/// The wind where `rock` stands.
fn gustAt(session: *Session, rock: api.Entity) [3]f32 {
    const position = session.world.getComponent(rock, components.Transform).?.position;
    return weather_rules.windOf(&session.world).?.at(.{ position[0], position[1], position[2] });
}

/// The save in `slot`, readable but for its entities.
fn spoilEntities(session: *Session, slot: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const path = try save_ops.saveFilePath(session, arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}.json", .{slot}));
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena.allocator(), .unlimited);
    var save = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    save.object.getPtr("entities").?.* = .{ .string = "gone" };
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = try std.json.Stringify.valueAlloc(arena.allocator(), save, .{}) });
}

/// The save in `slot` as 1.0.0 wrote one: without the origin it counts from.
fn forgetOrigin(session: *Session, slot: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const path = try save_ops.saveFilePath(session, arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}.json", .{slot}));
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena.allocator(), .unlimited);
    var save = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    try expect(save.object.orderedRemove("origin"));
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = try std.json.Stringify.valueAlloc(arena.allocator(), save, .{}) });
}

/// Move `player` along x and let the origin follow.
fn walk(session: *Session, player: api.Entity, metres: f32) !void {
    session.world.getComponentMut(player, components.Transform).?.position[0] += metres;
    try session.ops().step(1);
}

/// How far along x `player` is past `rock`, which nobody saves.
fn pastRock(session: *Session, player: api.Entity, rock: api.Entity) f32 {
    const at = session.world.getComponent(player, components.Transform).?.position;
    return at[0] - session.world.getComponent(rock, components.Transform).?.position[0];
}

test "behaviour scenes_follow_origin: a scene a game of 1.0.0 loads on top comes in at its file's numbers, as it did, and stands where the file says once that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"scenes_follow_origin\":true}" },
    }, [_]bool{ true, false, true }) |whose, follows| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        const session = fixture.session;
        try whose.tell(session);
        try session.project.writeFile("scenes/island.json",
            \\{"zigame_scene": 1, "entities": [
            \\  {"id": 0, "name": "Tower", "components": {"Transform": {"position": [3000, 5, 600]}}},
            \\  {"id": 1, "name": "Flag", "parent": 0, "components": {"Transform": {"position": [0, 8, 0]}}}]}
        );
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        try ops.setComponent(.{ .entity = camera, .component = "Transform", .fields_json = "{\"position\":[3000,2,0]}" });
        _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{}}" });
        // The same place, there from the start.
        const beside = try ops.spawn(.{ .name = "Beside", .components_json = "{\"Transform\":{\"position\":[3000,5,600]}}" });
        try ops.setPlayState(.playing);
        try ops.step(1);

        _ = try scene_ops.loadAdditive(session, "scenes/island.json");
        const tower = session.findEntityByName("Tower") orelse return error.TestUnexpectedResult;
        const flag = session.findEntityByName("Flag") orelse return error.TestUnexpectedResult;
        const wanted = if (follows) session.world.getComponent(beside, components.Transform).?.position else math.vec3(3000, 5, 600);
        const at = session.world.getComponent(tower, components.Transform).?.position;
        inline for (0..3) |axis| try expectEqual(wanted[axis], at[axis]);
        // A child is where its parent has it, whatever the origin does.
        const up = session.world.getComponent(flag, components.Transform).?.position;
        inline for (0..3) |axis| try expectEqual(math.vec3(0, 8, 0)[axis], up[axis]);

        // The next shift moves both alike: no rounding, no second move.
        const camera_at = session.world.getComponentMut(camera, components.Transform).?;
        camera_at.position[2] += 2000;
        try ops.step(1);
        if (!follows) continue;
        const later = session.world.getComponent(tower, components.Transform).?.position;
        const beside_later = session.world.getComponent(beside, components.Transform).?.position;
        inline for (0..3) |axis| try expectEqual(beside_later[axis], later[axis]);
        try expect(later[2] != at[2]);
    }
}

test "behaviour sky_follows_origin: the world of a game of 1.0.0 has its sky over y = 0, as it did, and over the land once that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"sky_follows_origin\":true}" },
    }, [_]bool{ true, false, true }) |whose, follows| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        const session = fixture.session;
        try whose.tell(session);
        try ops.setPlayState(.playing);
        try ops.step(1);
        try expectEqual(follows, session.world.sky_follows_origin);

        // Every way another world takes its place: a snapshot into a running game, Stop, a scene.
        try ops.snapshot(.{ .name = "aloft" });
        try ops.loadSnapshot("aloft");
        try expectEqual(follows, session.world.sky_follows_origin);
        try ops.setPlayState(.stopped);
        try expectEqual(follows, session.world.sky_follows_origin);
        try ops.loadSnapshot("aloft");
        try expectEqual(follows, session.world.sky_follows_origin);
        try ops.setPlayState(.playing);
        try expectEqual(follows, session.world.sky_follows_origin);
    }
}

test "behaviour spin_follows_origin: a spinning body of a game of 1.0.0 stops as the origin moves, as it did, and spins on once that is on" {
    for ([_]Whose{
        .{},
        .{ .engine = "\"1.0.0\"" },
        .{ .engine = "\"1.0.0\"", .block = "{\"spin_follows_origin\":true}" },
    }, [_]f32{ 3, 0, 3 }) |whose, kept| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        const session = fixture.session;
        try whose.tell(session);
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{}}" });
        const satellite = try ops.spawn(.{ .name = "Satellite", .components_json = "{\"Transform\":{\"position\":[0,40,0]},\"RigidBody\":{\"motion\":\"dynamic\",\"gravity_scale\":0,\"linear_damping\":0,\"angular_damping\":0},\"Collider\":{\"shape\":\"box\"}}" });
        try ops.setPlayState(.playing);
        try ops.step(1);
        const simulation = session.physics orelse return error.TestUnexpectedResult;
        try expect(simulation.setVelocity(satellite, math.vec3(0, 0, 2)));
        try expect(simulation.setAngularVelocity(satellite, math.vec3(0, 3, 0)));

        try walk(session, camera, 3000);
        const origin = floating_origin.stateOf(&session.world) orelse return error.TestUnexpectedResult;
        try expectEqual(@as(u32, 1), origin.shifts);
        // Its speed is kept in every game.
        const speed = simulation.getVelocity(satellite) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(@as(f32, 2), speed[2], 1e-3);
        const spin = simulation.getAngularVelocity(satellite) orelse return error.TestUnexpectedResult;
        try std.testing.expectApproxEqAbs(kept, spin[1], 1e-3);
    }
}

test "behaviour ground_made_anew: a graph file that changes on disk makes the ground anew in a game of 1.0.0 too, while it plays" {
    for ([_]Whose{ .{}, .{ .engine = "\"1.0.0\"" } }) |whose| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const ops = fixture.ops();
        const session = fixture.session;
        try whose.tell(session);
        const planet = try fixture.spawnPlanet();
        try ops.setPlayState(.playing);
        _ = session.pump();
        const first = session.procgen.registry.get(planet).?.serial;
        // What the game does itself.
        try ops.setComponent(.{ .entity = planet, .component = "Planet", .fields_json = "{\"seed\":4}" });
        _ = session.pump();
        const second = session.procgen.registry.get(planet).?;
        const serial = second.serial;
        try expect(serial != first);
        try expectEqual(whose.engine == null, second.before == null);

        procgen_ops.onAssetChanged(session, "assets/hills.gen.json");
        _ = session.pump();
        const third = session.procgen.registry.get(planet).?;
        try expect(third.serial != serial and third.before == null);
    }
}

/// Load a level on top whose one thing, called `name` and with `more` on it, is at 40 m along x in
/// its file. Answers where it stands now.
fn openLevel(session: *Session, name: []const u8, more: []const u8) !f32 {
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "scenes/{s}.json", .{name});
    var buffer: [256]u8 = undefined;
    try session.project.writeFile(path, try std.fmt.bufPrint(&buffer, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"{s}\", \"components\": {{\"Transform\": {{\"position\": [40, 5, 0]}}{s}}}}}]}}", .{ name, more }));
    _ = try scene_ops.loadAdditive(session, path);
    return placeOf(session, name);
}

/// Where the entity called `name` is along x.
fn placeOf(session: *Session, name: []const u8) !f32 {
    const entity = session.findEntityByName(name) orelse return error.TestUnexpectedResult;
    return session.world.getComponent(entity, components.Transform).?.position[0];
}

test "a level beside a scene that starts far out has its file's numbers, and one opened far on stands with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{\"origin_x\":11718}}" });
    // In the stopped game: a save writes these numbers into the level's file.
    try expectEqual(@as(f32, 40), try openLevel(session, "Listed", ""));

    try ops.setPlayState(.playing);
    try ops.step(1);
    try walk(session, camera, 3000);
    const listed = try placeOf(session, "Listed");
    try expectEqual(@as(f32, 40 - 3072), listed);
    try expectEqual(listed, try openLevel(session, "Later", ""));

    // A snapshot from out there is where the next run starts, and not where the files are.
    try ops.snapshot(.{ .name = "far" });
    try ops.setPlayState(.stopped);
    try ops.loadSnapshot("far");
    try ops.setPlayState(.playing);
    try ops.step(1);
    try expectEqual(listed, try placeOf(session, "Listed"));
    try expectEqual(listed, try openLevel(session, "Last", ""));
}

test "levels that each have an origin of their own, one after the other, stand where their files say" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const own = ",\"FloatingOrigin\":{}";
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    try ops.setPlayState(.playing);
    try expectEqual(@as(f32, 40), try openLevel(session, "First", own));
    try walk(session, camera, 3000);
    try expectEqual(@as(f32, 40 - 3072), try placeOf(session, "First"));
    try expectEqual(@as(f32, 40 - 3072), try openLevel(session, "Second", own));
    // The first goes, and the second's own is the world's: it is where the first one's was.
    try scene_ops.unload(session, "scenes/First.json");
    try walk(session, camera, 3000);
    const second = try placeOf(session, "Second");
    try expect(second < 40 - 5000);
    try expectEqual(second, try openLevel(session, "Third", own));
}

test "a planet 6 km out is walked near zero: its chunks and its static bodies follow the shift" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    const planet = try ops.spawn(.{ .name = "Far World", .components_json = "{\"Transform\":{\"position\":[6000,0,0]},\"Planet\":{\"radius\":40,\"seed\":3,\"max_height\":4,\"resolution\":8,\"detail\":3,\"seamless\":false,\"graph\":\"assets/hills.gen.json\"}}" });
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    try ops.setComponent(.{ .entity = camera, .component = "Transform", .fields_json = "{\"position\":[6000,46,0]}" });
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{}}" });
    session.flushProcgen(null);
    const before = (try fixture.statsOf(planet)).digest;

    try ops.setPlayState(.playing);
    try ops.step(1);
    const planet_x = session.world.getComponent(planet, components.Transform).?.position[0];
    // 6000 / 512 rounds to 12 cells: 6144 m. The planet stands 144 m back.
    try expectEqual(@as(f32, -144), planet_x);
    session.flushProcgen(null);
    // The camera and the planet moved together: the same chunks are wanted.
    try expectEqual(before, (try fixture.statsOf(planet)).digest);
    // …and the chunks' bodies stand where the planet now is: a ray straight
    // down from the camera hits the ground about 4 m below it.
    const simulation = session.physics orelse return error.TestUnexpectedResult;
    const camera_at = session.world.getComponent(camera, components.Transform).?.position;
    const hit = simulation.raycast(camera_at, math.vec3(0, -1, 0), 50) orelse return error.TestUnexpectedResult;
    try expect(hit.distance < 12);
    try ops.setPlayState(.stopped);
}

/// How far a character that fell lies from where it began, and how fast it
/// goes, some steps after the fall; with the world re-centred under it on the
/// way, or not.
fn fallenAfter(recentred: bool) ![2]math.Vec {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const climber = try @import("../animation/climb_fixture.zig").climberGlb(arena.allocator());
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/climber.glb", .data = climber });
    const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
    _ = try ops.spawn(.{ .name = "Ground", .components_json = "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}" });
    _ = try ops.spawn(.{ .name = "Origin", .components_json = "{\"FloatingOrigin\":{}}" });
    const hero = try ops.spawn(.{ .name = "Hero", .components_json = "{\"Transform\":{\"position\":[0,2.9,0]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3}}" });
    const model = try ops.spawn(.{ .name = "Model", .parent = hero, .components_json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{\"clip\":\"Idle\"},\"Ragdoll\":{}}" });
    try ops.setPlayState(.playing);
    try ops.step(2);
    session.world.getComponentMut(model, components.Ragdoll).?.fall();
    try ops.step(20);
    if (recentred) session.world.getComponentMut(camera, components.Transform).?.position = math.vec3(3000, 2, 0);
    try ops.step(6);
    const origin = @import("../procgen/floating_origin.zig").stateOf(&session.world) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u32, if (recentred) 1 else 0), origin.shifts);
    const ragdoll = session.world.getComponent(model, components.Ragdoll) orelse return error.TestUnexpectedResult;
    try expectEqual(components.RagdollState.limp, ragdoll.state);
    const speed = session.physics.?.getVelocity(hero) orelse return error.TestUnexpectedResult;
    const moved: f32 = if (recentred) -3072 else 0;
    return .{ ragdoll.position - math.vec3(moved, 0, 0), speed };
}

test "a character falls on through a re-centred world: as fast as it did, and to the same place" {
    const alone = try fallenAfter(false);
    const moved = try fallenAfter(true);
    errdefer std.debug.print("\n[origin] {any} at {any}, re-centred {any} at {any}\n", .{ alone[0], alone[1], moved[0], moved[1] });
    try expect(alone[1][1] < -2);
    try expect(math.length3(alone[0] - moved[0])[0] < 0.02);
    try expect(math.length3(alone[1] - moved[1])[0] < 0.2);
}

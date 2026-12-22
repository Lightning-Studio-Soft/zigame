//! What is in a picture and is no model (docs/TESTING.md → "Why is it
//! slow?"), from real frames: the ground, water, cloth, a planet, a crowd and
//! what grows each have a row with their name, and the crates beside them
//! have only what is theirs.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const frame_costs = @import("frame_costs.zig");
const frame_ops = @import("../ops/frame_report_ops.zig");
const report = @import("../harness/frame_report.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const planet = @import("../procgen/planet.zig");
const math = @import("../math/vec.zig");
const Cloths = @import("../cloth/cloth.zig").Cloths;
const Crowds = @import("../crowd/crowd.zig").Crowds;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const allocator = testing.allocator;
const width = 160;
const height = 120;
const whole = width * height;
/// A cube's.
const crate_triangles = 12;

/// A world, a renderer on the device every test shares, and what the last
/// picture was made of.
const Rig = struct {
    world: World,
    renderer: world_renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    arena: std.heap.ArenaAllocator,
    camera: world_renderer.EntityCamera,

    fn init(eye: [3]f32, target: [3]f32) !Rig {
        const device = try headless.sharedDevice();
        return .{
            .world = .init(allocator),
            .renderer = .init(allocator, device.device, device.queue),
            .device = device,
            .arena = .init(allocator),
            .camera = .lookingAt(.{ eye[0], eye[1], eye[2], 1 }, .{ target[0], target[1], target[2], 1 }),
        };
    }

    fn deinit(self: *Rig) void {
        self.arena.deinit();
        self.renderer.deinit();
        self.world.deinit();
    }

    fn put(self: *Rig, name: []const u8, position: [3]f32) !Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = .{ position[0], position[1], position[2], 0 } });
        return entity;
    }

    fn crate(self: *Rig, name: []const u8, position: [3]f32) !void {
        const entity = try self.put(name, position);
        var model = components.MeshRenderer{};
        model.setMesh("cube");
        try self.world.setComponent(entity, components.MeshRenderer, model);
    }

    fn sun(self: *Rig) !void {
        const entity = try self.world.createNamedEntity("Sun");
        try self.world.setComponent(entity, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(1, 0, 0.4)), math.toRadians(-35)));
        try self.world.setComponent(entity, components.LightComponent, .{ .kind = .directional });
    }

    fn draw(self: *Rig) !void {
        allocator.free(try headless.renderToPixels(allocator, &self.renderer, self.device.instance, &self.world, self.camera.camera(), width, height, 0, null));
    }

    fn look(self: *Rig) !report.Picture {
        try self.draw();
        return frame_costs.collect(&self.renderer, self.arena.allocator(), &self.world, .{ .camera = self.camera.camera(), .width = width, .height = height });
    }
};

fn find(picture: *const report.Picture, name: []const u8) !*const report.Drawn {
    for (picture.drawn) |*drawn| if (std.mem.eql(u8, drawn.who.name, name)) return drawn;
    for (picture.drawn) |*drawn| std.debug.print("\n{t} {s}: {d} triangles, {d} pixels", .{ drawn.sort, drawn.who.name, drawn.triangles, drawn.pixels });
    return error.NotInTheReport;
}

fn trianglesIn(picture: *const report.Picture) u64 {
    var all: u64 = 0;
    for (picture.drawn) |*drawn| all += drawn.triangles;
    return all;
}

/// The part of a pass of `ms` that each row is told.
fn share(picture: *const report.Picture, ms: f64) report.Facts {
    const passes = struct {
        var main = [1]report.Pass{.{ .name = "main", .ms = 0 }};
    };
    passes.main[0].ms = ms;
    var facts = report.Facts{ .budget_ms = 16.7, .width = width, .height = height, .passes = &passes.main };
    frame_ops.shareModels(&facts, picture.drawn);
    return facts;
}

test "a picture's ground, water and cloth are rows with their names, and a crate on them has only its own" {
    var rig: Rig = try .init(.{ 0, 14, 22 }, .{ 0, 0, 0 });
    defer rig.deinit();
    try rig.sun();
    const hills = try rig.put("Hills", .{ 0, 0, 0 });
    try rig.world.setComponent(hills, components.Terrain, .{ .size = 40, .resolution = 33, .height = 4 });
    const lake = try rig.put("Lake", .{ 0, 2, 0 });
    try rig.world.setComponent(lake, components.Water, .{ .size = .{ 10, 10, 0, 0 }, .resolution = 17 });
    for ([2][]const u8{ "Flag 1", "Flag 2" }, [2]f32{ -4, 4 }) |name, across| {
        const flag = try rig.put(name, .{ across, 7, 4 });
        try rig.world.setComponent(flag, components.Cloth, .{ .cols = 9, .rows = 9, .width = 3, .height = 2 });
    }
    var cloths: Cloths = .init(allocator, testing.io);
    defer cloths.deinit();
    try cloths.tick(&rig.world, null, 1.0 / 60.0);
    try rig.crate("Crate 1", .{ -2, 5, 6 });
    try rig.crate("Crate 2", .{ 2, 5, 6 });

    const picture = try rig.look();
    const ground = try find(&picture, "Hills");
    try testing.expectEqual(report.Sort.terrain, ground.sort);
    try testing.expectEqual(@as(?u32, hills), ground.who.entity);
    try testing.expectEqual(32 * 32 * 2, ground.triangles);
    const water = try find(&picture, "Lake");
    try testing.expectEqual(report.Sort.water, water.sort);
    try testing.expect(water.triangles != 0);
    const flags = try find(&picture, "Flag");
    try testing.expectEqual(report.Sort.cloth, flags.sort);
    try testing.expectEqual(2, flags.who.copies);
    try testing.expect(flags.triangles >= 2 * 8 * 8 * 2);
    const crates = try find(&picture, "Crate");
    try testing.expectEqual(2 * crate_triangles, crates.triangles);
    // Nothing is in the picture without a row.
    try testing.expectEqual(rig.renderer.frameStats().triangles, trianglesIn(&picture));
    // The ground is what the picture is full of.
    try testing.expect(ground.pixels > whole / 2 and ground.pixels <= whole);
    for ([3]*const report.Drawn{ water, flags, crates }) |small| try testing.expect(small.pixels > 20 and small.pixels < ground.pixels / 2);
    try testing.expectEqualStrings("Hills", picture.caster.?.name);

    // Of ten milliseconds, the crates are told their own part and no more.
    _ = share(&picture, 10);
    try testing.expect(ground.ms > crates.ms * 5);
    try testing.expect(crates.ms < 1.5);
    const all_ms = ground.ms + water.ms + flags.ms + crates.ms;
    try testing.expect(all_ms > 8.5 and all_ms <= 10.0001);
}

const hills_json =
    \\{"surface": "hills", "materials": ["#3f7a34", "#c9b784"], "nodes": [
    \\  {"name": "hills", "kind": "fbm", "frequency": 0.03, "octaves": 3},
    \\  {"name": "biome", "kind": "biome", "rules": [{"id": 1, "height_min": 0.2}, {"id": 0}]}
    \\], "biome": "biome"}
;

test "a planet's ground is a row with the planet's name, however many pieces it is drawn in" {
    var rig: Rig = try .init(.{ 0, 56, 0.01 }, .{ 0, 0, 0 });
    defer rig.deinit();
    try rig.sun();
    const home = try rig.put("Homeworld", .{ 0, 0, 0 });
    try rig.world.setComponent(home, components.Planet, .{ .radius = 40, .max_height = 4, .resolution = 8, .detail = 3 });
    try rig.crate("Rover", .{ 0, 46, 0 });
    var registry: planet.Registry = .init(allocator);
    defer registry.deinit();
    const graph = try planet.Graph.parse(allocator, hills_json);
    const instance = try registry.create(home, graph, .{ .kind = .planet, .radius = 40, .seed = 3, .max_height = 4, .resolution = 8, .detail = 3 }, .{}, 1);
    instance.setFallbackMaterial("ground");
    rig.renderer.chunk_source = &registry;
    rig.renderer.chunk_stream_on_render = true;

    const picture = try rig.look();
    try testing.expectEqual(2, picture.drawn.len);
    const ground = try find(&picture, "Homeworld");
    try testing.expectEqual(report.Sort.planet, ground.sort);
    try testing.expectEqual(@as(?u32, home), ground.who.entity);
    try testing.expectEqual(1, ground.who.copies);
    try testing.expectEqual(rig.renderer.frameStats().triangles - crate_triangles, ground.triangles);
    try testing.expect(ground.triangles > 500);
    try testing.expect(ground.pixels > whole / 2 and ground.pixels <= whole);

    _ = share(&picture, 10);
    try testing.expect((try find(&picture, "Rover")).ms < 1);
    try testing.expect(ground.ms > 8);
}

test "a crowd is a row with its name, its units' triangles and what they take of the picture" {
    var rig: Rig = try .init(.{ 0, 5, 14 }, .{ 0, 0, 0 });
    defer rig.deinit();
    try rig.sun();
    const swarm = try rig.put("Swarm", .{ 0, 0, 0 });
    try rig.world.setComponent(swarm, components.Crowd, .{ .capacity = 64, .spawn_at_start = 40, .spawn_radius = 4, .region_size = 20, .radius = 0.4, .unit_height = 1.5 });
    try rig.crate("Barrel", .{ 5, 0, 3 });
    var crowds: Crowds = .init(allocator, testing.io);
    defer crowds.deinit();
    try crowds.sync(&rig.world);
    // How many units a picture shows, the card counts: known a picture later.
    try rig.draw();
    const counts = try rig.renderer.crowd_draw.readCountsNow(rig.device.instance, swarm);
    try testing.expect(counts.mesh > 20);

    const picture = try rig.look();
    const units = try find(&picture, "Swarm");
    try testing.expectEqual(report.Sort.crowd, units.sort);
    try testing.expectEqual(@as(?u32, swarm), units.who.entity);
    try testing.expect(units.triangles >= counts.mesh * crate_triangles);
    const barrel = try find(&picture, "Barrel");
    // Forty of them, each about as large as the barrel.
    try testing.expect(units.pixels > barrel.pixels * 5 and units.pixels <= whole);
    _ = share(&picture, 10);
    try testing.expect(units.ms > barrel.ms * 5);
}

test "what grows on a ground is a row, though none of it is an entity" {
    const side = 129;
    const samples = try allocator.alloc(u16, side * side);
    @memset(samples, 0);
    var map = try height_map.HeightMap.init(allocator, side, samples);
    defer map.deinit();
    var rig: Rig = try .init(.{ 0, 6, 20 }, .{ 0, 0, 0 });
    defer rig.deinit();
    try rig.sun();
    const land = try rig.put("Meadow", .{ 0, 0, 0 });
    var terrain = components.Terrain{ .size = side - 1, .height = 40 };
    terrain.setHeightmap("flat.r16");
    try rig.world.setComponent(land, components.Terrain, terrain);
    try rig.world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
    var growth = components.TerrainScatter{};
    var trees = components.ScatterRule{ .density = 0.2, .spacing = 1, .slope_max = 90, .draw_distance = 60, .seed = 3 };
    trees.setMesh("cone");
    _ = growth.add(trees);
    try rig.world.setComponent(land, components.TerrainScatter, growth);
    try rig.crate("Barrel", .{ 1, 0, 12 });

    const picture = try rig.look();
    const ground = try find(&picture, "Meadow");
    try testing.expectEqual(report.Sort.terrain, ground.sort);
    const grown = try find(&picture, "what grows on Meadow");
    try testing.expectEqual(report.Sort.scattered, grown.sort);
    try testing.expectEqual(@as(?u32, land), grown.who.entity);
    try testing.expect(grown.triangles > 500);
    // It stands on ground that has a row: the barrel is not told it either.
    try testing.expectEqual(crate_triangles, (try find(&picture, "Barrel")).triangles);
    try testing.expectEqual(rig.renderer.frameStats().triangles, trianglesIn(&picture));
}

test "of what the card shaded, a model has what it covers, and the rest is told to be nobody's" {
    var drawn = [2]report.Drawn{
        .{ .who = .{ .name = "Crate" }, .ms = 0, .pixels = 1000, .triangles = 12 },
        .{ .who = .{ .name = "Barrel" }, .ms = 0, .pixels = 1000, .triangles = 12 },
    };
    // A sky and what no row is about: a hundred thousand pixels of the pass.
    var passes = [1]report.Pass{.{ .name = "main", .ms = 20, .fragments = 100_000 }};
    var facts = report.Facts{ .budget_ms = 16.7, .width = 400, .height = 250, .passes = &passes };
    frame_ops.shareModels(&facts, &drawn);
    try testing.expectApproxEqAbs(0.2, drawn[0].ms, 0.02);
    try testing.expectApproxEqAbs(19.6, facts.undrawn_ms, 0.1);
    // The two cover all that was shaded: the time is theirs, half each.
    passes[0].fragments = 2050;
    frame_ops.shareModels(&facts, &drawn);
    try testing.expectApproxEqAbs(10, drawn[1].ms, 0.01);
    try testing.expectEqual(0, facts.undrawn_ms);
    // One that was timed has its own time, and the others what is left of it.
    drawn[0].how = .without;
    drawn[0].ms = 15;
    frame_ops.shareModels(&facts, &drawn);
    try testing.expectEqual(15, drawn[0].ms);
    try testing.expectApproxEqAbs(5, drawn[1].ms, 0.01);
}

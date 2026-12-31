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
const Settings = @import("../project/rendering_settings.zig").Settings;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const effects = @import("../effects/system.zig");
const effect_format = @import("../effects/format.zig");

const parts = @import("../harness/parts.zig");
const bench = @import("../harness/bench.zig");
const particles = @import("../particles/particles.zig");
const png = @import("../image/png.zig");
const WalkerDir = @import("pose_cache_render_tests.zig").WalkerDir;

const testing = std.testing;
const allocator = testing.allocator;
const width = 160;
const height = 120;
const whole = width * height;
/// A cube's.
const crate_triangles = 12;

/// Every look at it takes a millisecond: what is timed has some.
pub const Looked = struct {
    looks: i96 = 0,

    pub fn clock(self: *Looked) bench.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }

    fn read(ctx: *anyopaque) i96 {
        const self: *Looked = @ptrCast(@alignCast(ctx));
        self.looks += 1;
        return self.looks * std.time.ns_per_ms;
    }
};

/// A world, a renderer on the device every test shares, and what the last
/// picture was made of.
const Rig = struct {
    looked: Looked = .{},
    world: World,
    renderer: world_renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    arena: std.heap.ArenaAllocator,
    camera: world_renderer.EntityCamera,
    settings: Settings = .{},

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

    /// What the processor made for the last picture: `kinds`, and no other.
    fn expectMade(self: *const Rig, kinds: []const parts.Kind) !void {
        var made: std.EnumSet(parts.Kind) = .empty;
        for (std.enums.values(parts.Kind)) |kind| if (self.renderer.work.times.get(kind) != 0) made.insert(kind);
        try testing.expectEqual(std.EnumSet(parts.Kind).initMany(kinds), made);
    }

    fn draw(self: *Rig) !void {
        self.renderer.work = .{ .clock = self.looked.clock() };
        defer self.renderer.work.clock = null;
        allocator.free(try headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &self.world, self.camera.camera(), width, height, 0, null, self.settings));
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

    try rig.expectMade(&.{ .waves, .drawn_ground, .drawn_cloth });

    // Of ten milliseconds, the crates are told their own part and no more.
    _ = share(&picture, 10);
    try testing.expect(ground.ms > crates.ms * 5);
    try testing.expect(crates.ms < 1.5);
    const all_ms = ground.ms + water.ms + flags.ms + crates.ms;
    try testing.expect(all_ms > 8.5 and all_ms <= 10.0001);
}

test "a ground with depth in it or wear on it can be drawn without, and one of several materials has neither" {
    var project = try WalkerDir.init();
    defer project.deinit();
    var pixels: [32 * 32 * 4]u8 = @splat(255);
    for (0..32 * 32) |index| pixels[index * 4] = @truncate(index * 37);
    const slopes = try png.encodeRgba(allocator, 32, 32, &pixels);
    defer allocator.free(slopes);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/slopes.png", .data = slopes });
    try project.tmp.dir.createDirPath(testing.io, "assets/materials");
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/materials/cobbles.json", .data = "{\"height_texture\":\"assets/slopes.png\",\"depth\":0.1}" });
    const side = 33;
    const samples = try allocator.alloc(u16, side * side);
    @memset(samples, 0);
    var map = try height_map.HeightMap.init(allocator, side, samples);
    defer map.deinit();

    const Look = enum { plain, worn, deep, of_a_file, of_several };
    // Made from numbers, and out of a picture of its heights: only that one
    // can be of several materials.
    for ([_]bool{ false, true }) |mapped| for (std.enums.values(Look)) |look| {
        if (look == .of_several and !mapped) continue;
        errdefer std.debug.print("\n{t}, {s}\n", .{ look, if (mapped) "from a height map" else "from numbers" });
        var rig: Rig = try .init(.{ 0, 8, 12 }, .{ 0, 0, 0 });
        defer rig.deinit();
        rig.renderer.setAssetRoot(project.root());
        const world = &rig.world;
        const hills = try rig.put("Hills", .{ 0, 0, 0 });
        var terrain = components.Terrain{ .size = side - 1, .resolution = side, .height = 4 };
        if (mapped) {
            terrain.setHeightmap("flat.r16");
            try world.setComponent(hills, height_map.Handle, .{ .map = &map, .id = 1 });
        }
        if (look == .of_a_file) terrain.setMaterial("assets/materials/cobbles.json");
        try world.setComponent(hills, components.Terrain, terrain);
        if (look != .plain and look != .deep) try world.setComponent(hills, components.SurfaceWear, .{ .moss = 0.5 });
        if (look == .deep) {
            var material = components.MaterialComponent{ .depth = 0.1 };
            material.setHeightTexture("assets/slopes.png");
            try world.setComponent(hills, components.MaterialComponent, material);
        }
        if (look == .of_several) {
            var set = components.TerrainMaterials{};
            var grass = components.GroundMaterial{ .tile = 3 };
            grass.setMaterial("assets/slopes.png");
            _ = set.add(grass);
            try world.setComponent(hills, components.TerrainMaterials, set);
        }
        const picture = try rig.look();
        const row = try find(&picture, "Hills");
        try testing.expectEqual(report.Sort.terrain, row.sort);
        try testing.expectEqual(look == .deep or look == .of_a_file, row.deep);
        try testing.expectEqual(look == .worn or look == .of_a_file, row.worn);
        try testing.expectEqual(look == .of_a_file, row.of_file);
        try testing.expectEqualStrings(if (look == .of_a_file) "assets/materials/cobbles.json" else "", row.material);
        // Only then does a run have something to draw it without.
        try testing.expectEqualSlices(u32, if (row.deep or row.worn) &.{hills} else &.{}, row.members);
    };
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
    try rig.expectMade(&.{.drawn_ground});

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
    try rig.expectMade(&.{.drawn_crowds});
    // Forty of them, each about as large as the barrel.
    try testing.expect(units.pixels > barrel.pixels * 5 and units.pixels <= whole);
    _ = share(&picture, 10);
    try testing.expect(units.ms > barrel.ms * 5);

    // A scene drawn at half the size has a quarter of the pixels in it.
    rig.settings = .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } };
    const smaller = try rig.look();
    const fewer = try find(&smaller, "Swarm");
    try testing.expectApproxEqRel(0.25, @as(f64, @floatFromInt(fewer.pixels)) / @as(f64, @floatFromInt(units.pixels)), 0.1);
}

test "a crowd on high ground covers what the picture shows of it before its first step, not what its own height would" {
    var rig: Rig = try .init(.{ 0, 45, 14 }, .{ 0, 40, 0 });
    defer rig.deinit();
    try rig.sun();
    const swarm = try rig.put("Swarm", .{ 0, 0, 0 });
    try rig.world.setComponent(swarm, components.Crowd, .{ .capacity = 64, .spawn_at_start = 40, .spawn_radius = 4, .region_size = 20, .radius = 0.4, .unit_height = 1.5, .separation = 0 });
    const hills = try rig.put("Hills", .{ 0, 40, 0 });
    try rig.world.setComponent(hills, components.Terrain, .{ .size = 40, .resolution = 33, .height = 1 });
    var crowds: Crowds = .init(allocator, testing.io);
    defer crowds.deinit();
    try crowds.sync(&rig.world);
    // How many units a picture shows, the card counts: known a picture later.
    try rig.draw();
    _ = try rig.renderer.crowd_draw.readCountsNow(rig.device.instance, swarm);
    const still = (try find(&(try rig.look()), "Swarm")).pixels;
    try testing.expect(still > 0);
    // The first step puts them where they were drawn.
    try crowds.tick(&rig.world, 1.0 / 30.0);
    const played = (try find(&(try rig.look()), "Swarm")).pixels;
    try testing.expectApproxEqRel(@as(f64, @floatFromInt(played)), @as(f64, @floatFromInt(still)), 0.001);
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
    try rig.expectMade(&.{.drawn_ground});
    // It stands on ground that has a row: the barrel is not told it either.
    try testing.expectEqual(crate_triangles, (try find(&picture, "Barrel")).triangles);
    try testing.expectEqual(rig.renderer.frameStats().triangles, trianglesIn(&picture));
}

test "what effects throw is one row, solid and clear, and casts under that name" {
    var rig: Rig = try .init(.{ 0, 3, 12 }, .{ 0, 1, 0 });
    defer rig.deinit();
    try rig.sun();
    // Nothing is there that casts: nobody is told to cast the most.
    try testing.expectEqual(null, (try rig.look()).caster);

    var system: effects.System = .init(allocator, "");
    defer system.deinit();
    var why: effect_format.Diag = .{};
    errdefer std.debug.print("{s}\n", .{why.message()});
    _ = try system.library.put("shards",
        \\{"length": 4, "emitters": [
        \\  {"name": "solid", "burst": 24, "life": 4, "draw": "mesh", "mesh": "sphere", "size": 0.5, "shape": {"kind": "sphere", "radius": 2}, "offset": [0, 1, 0], "speed": 0},
        \\  {"name": "clear", "burst": 12, "life": 4, "draw": "mesh", "mesh": "sphere", "size": 0.5, "shape": {"kind": "sphere", "radius": 2}, "offset": [0, 1, 0], "speed": 0, "color": "#ffffff80"}]}
    , &why);
    rig.world.effects = &system;
    _ = system.play(&.{ .name = "shards" }) orelse return error.NothingPlays;
    for (0..4) |_| {
        system.tick(&.{}, 1.0 / 60.0);
        system.enter(system.frame + 1, false);
    }
    const alone = try rig.look();
    const shards = try find(&alone, "what effects throw");
    try testing.expectEqual(report.Sort.thrown, shards.sort);
    try testing.expectEqual(null, shards.who.entity);
    // All there is, and none of it grows anywhere.
    try testing.expectEqual(1, alone.drawn.len);
    try testing.expectEqual(rig.renderer.frameStats().triangles, shards.triangles);
    try testing.expectEqualStrings("what effects throw", alone.caster.?.name);
    // The clear ones, a third of them, cast nothing.
    try testing.expect(alone.casting_triangles < shards.triangles and 2 * alone.casting_triangles > shards.triangles);
    // A crate among them has only its own.
    try rig.crate("Barrel", .{ 4, 0, 0 });
    const together = try rig.look();
    try testing.expectEqual(crate_triangles, (try find(&together, "Barrel")).triangles);
    try testing.expectEqual(shards.triangles, (try find(&together, "what effects throw")).triangles);
}

test "whatever else the processor makes for a picture has a time of its own, and models and lights have none" {
    var project = try WalkerDir.init();
    defer project.deinit();
    const sheet = try png.encodeRgba(allocator, 16, 8, &@as([16 * 8 * 4]u8, @splat(200)));
    defer allocator.free(sheet);
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/tiles.png", .data = sheet });
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/level.tiles.txt", .data = "0,1,0,1\n1,0,1,0\n" });

    const Thing = enum { crate, smoke, trail, walker, coin, level, stain, mirror };
    for (std.enums.values(Thing)) |thing| {
        var rig: Rig = try .init(.{ 0, 3, 8 }, .{ 0, 0, 0 });
        defer rig.deinit();
        rig.renderer.setAssetRoot(project.root());
        try rig.sun();
        try rig.crate("Crate", .{ 2, 0, 0 });
        const it = try rig.put(@tagName(thing), .{ 0, 0, 0 });
        const world = &rig.world;
        switch (thing) {
            .crate => {},
            .smoke, .trail => {
                try world.setComponent(it, components.ParticleEmitter, .{ .burst = 20, .lifetime = 5, .render = if (thing == .trail) .trail else .billboard });
                for (0..3) |_| particles.tick(world, 1.0 / 60.0);
            },
            .walker => {
                var model = components.MeshRenderer{};
                model.setMesh("assets/walker.glb");
                try world.setComponent(it, components.MeshRenderer, model);
                var animator = components.Animator{ .time = 0.25 };
                animator.setClip("Idle");
                try world.setComponent(it, components.Animator, animator);
            },
            .coin => try world.setComponent(it, components.Sprite, .{}),
            .level => {
                var map = components.Tilemap{ .tile_size = .{ 8, 8, 0, 0 }, .columns = 2, .width = 4, .height = 2 };
                map.setTileset("assets/tiles.png");
                map.setMap("assets/level.tiles.txt");
                try world.setComponent(it, components.Tilemap, map);
            },
            .stain => try world.setComponent(it, components.Decal, .{ .size = .{ 2, 2, 2, 0 } }),
            .mirror => try world.setComponent(it, components.ReflectionProbe, .{ .resolution = 16, .realtime = true }),
        }
        errdefer std.debug.print("\n{t}:\n", .{thing});
        const picture = try rig.look();
        try rig.expectMade(switch (thing) {
            .crate => &.{},
            .smoke, .trail => &.{.drawn_particles},
            .walker => &.{.poses},
            .coin, .level => &.{.sprites},
            .stain => &.{.decals},
            .mirror => &.{.probes},
        });
        // A map's tiles are counted, so that it can be the one with the most.
        try testing.expectEqual(@intFromBool(thing == .level), picture.tiles.len);
        for (picture.tiles) |*tiles| try testing.expectEqual(report.Named{ .entity = it, .name = tiles.name, .copies = 8 }, tiles.*);
        // Nobody asks: no clock is looked at.
        const looks = rig.looked.looks;
        allocator.free(try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &rig.world, rig.camera.camera(), width, height, 0, null));
        try testing.expectEqual(looks, rig.looked.looks);
    }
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

test "frame costs: light that bounces has the time it takes the processor, and none where it is off" {
    var rig: Rig = try .init(.{ 0, 2, 6 }, .{ 0, 0, 0 });
    defer rig.deinit();
    rig.renderer.bounced.rounds = 1;
    try rig.crate("Crate", .{ 0, 0, 0 });
    const sky = try rig.world.createNamedEntity("Sky");
    try rig.world.setComponent(sky, components.Environment, .{ .bounced_light = .low });
    try rig.draw();
    try rig.expectMade(&.{.bounced_light});
    rig.world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
    try rig.draw();
    try rig.expectMade(&.{});
}

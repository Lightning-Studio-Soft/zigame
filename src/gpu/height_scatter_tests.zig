//! **What grows on the ground, on a real device** (docs/RENDERING.md → "What
//! grows on the ground"): red cones grown by rule on a flat map are drawn
//! near the eye, fewer where the eye stands far enough that the growth thins,
//! none past its draw distance; a cell nobody looks at is let go. And what is
//! drawn is the shape that stops a body, corner for corner.
const std = @import("std");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const height_scatter = @import("height_scatter.zig");
const scatter = @import("../terrain/scatter.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const solid_forms = @import("../physics/growth.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const HeightMap = height_map.HeightMap;

const width: u32 = 400;
const height: u32 = 300;
const side: u32 = 257;
/// The ground stands 10 m over black.
const ground: f32 = 10;

fn flatWorld(world: *World, map: *const HeightMap) !void {
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = side - 1, .height = 40 };
    terrain.setHeightmap("flat.r16");
    terrain.setMaterial("#8a8a8a");
    try world.setComponent(land, components.Terrain, terrain);
    try world.setComponent(land, height_map.Handle, .{ .map = map, .id = 1 });
    var growth = components.TerrainScatter{};
    var cones = components.ScatterRule{ .density = 0.05, .spacing = 1.5, .slope_max = 90, .draw_distance = 60, .scale = .{ 0.6, 2, 0.6, 0 }, .seed = 3 };
    cones.setMesh("cone");
    cones.setMaterial("#d02020");
    _ = growth.add(cones);
    try world.setComponent(land, components.TerrainScatter, growth);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.3, -1, 0.2))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
}

const Seen = struct { drawn: usize, red: usize };

fn look(device: *headless.HeadlessDevice, renderer: *world_renderer.WorldRenderer, world: *World, eye: [3]f32, target: [3]f32, name: []const u8) !Seen {
    const forward = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    const across = math.normalize3(math.cross3(forward, math.vec3(0, 1, 0.001)));
    const camera = world_renderer.EntityCamera{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = forward, .up = math.cross3(across, forward), .fov_y = 1.05, .near = 0.1, .far = 4000 };
    const pixels = try headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);
    if (std.c.getenv("ZIGAME_TERRAIN_PNG_DIR")) |folder| {
        const bytes = try png.encodeRgba(allocator, width, height, pixels);
        defer allocator.free(bytes);
        const path = try std.fs.path.join(allocator, &.{ std.mem.span(folder), name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
    }
    var red: usize = 0;
    for (0..height) |row| for (0..width) |column| {
        const pixel = support.pixelAt(pixels, width, @intCast(column), @intCast(row));
        if (pixel[0] > 90 and @as(u32, pixel[0]) > @as(u32, pixel[1]) * 2 and @as(u32, pixel[0]) > @as(u32, pixel[2]) * 2) red += 1;
    };
    return .{ .drawn = renderer.height_scatter.drawn, .red = red };
}

fn reachOf(world: *World, metres: f32) void {
    const land = world.entitiesWith(components.TerrainScatter)[0];
    world.getComponentMut(land, components.TerrainScatter).?.rules[0].draw_distance = metres;
}

fn apart(one: [3]f32, other: [3]f32) f32 {
    const off = [3]f32{ one[0] - other[0], one[1] - other[1], one[2] - other[2] };
    return @sqrt(off[0] * off[0] + off[1] * off[1] + off[2] * off[2]);
}

fn middleOf(corners: [3][3]f32) [3]f32 {
    var middle: [3]f32 = undefined;
    for (&middle, corners[0], corners[1], corners[2]) |*lane, one, two, three| lane.* = (one + two + three) / 3;
    return middle;
}

test "height_scatter: what is drawn is the shape that stops a body, corner for corner" {
    for ([_]struct { mesh: world_renderer.Primitive, form: solid_forms.Form }{
        .{ .mesh = .cylinder, .form = .drum },
        .{ .mesh = .cone, .form = .cone },
        .{ .mesh = .sphere, .form = .boulder },
        .{ .mesh = .torus, .form = .ring },
    }) |case| {
        errdefer std.debug.print("a {s} is not the {s}\n", .{ @tagName(case.mesh), @tagName(case.form) });
        var mesh = try case.mesh.build(allocator);
        defer mesh.deinit();
        const solid = (try solid_forms.solidOf(allocator, case.form)) orelse return error.TestUnexpectedResult;
        defer solid.deinit(allocator);
        for (mesh.vertices) |vertex| {
            const drawn = [3]f32{ vertex.px, vertex.py, vertex.pz };
            // The middle of a cap, which is no corner of anything.
            if (drawn[0] == 0 and drawn[2] == 0 and case.form == .drum) continue;
            if (drawn[0] == 0 and drawn[2] == 0 and drawn[1] < 0 and case.form == .cone) continue;
            var nearest: f32 = 1;
            for (solid.corners) |corner| nearest = @min(nearest, apart(drawn, corner));
            try expect(nearest < 1e-5);
        }
        for (solid.corners) |corner| {
            var nearest: f32 = 1;
            for (mesh.vertices) |vertex| nearest = @min(nearest, apart(corner, .{ vertex.px, vertex.py, vertex.pz }));
            try expect(nearest < 1e-5);
        }
        if (solid.triangles.len == 0) continue;
        // Cut the same way too: the other diagonal of a face lies deeper.
        var middles: std.ArrayList([3]f32) = .empty;
        defer middles.deinit(allocator);
        var index: usize = 0;
        while (index < solid.triangles.len) : (index += 3) {
            const corners = solid.triangles[index..][0..3];
            try middles.append(allocator, middleOf(.{ solid.corners[corners[0]], solid.corners[corners[1]], solid.corners[corners[2]] }));
        }
        var drawn: usize = 0;
        index = 0;
        while (index < mesh.indices.len) : (index += 3) {
            var corners: [3][3]f32 = undefined;
            for (&corners, mesh.indices[index..][0..3]) |*corner, at| corner.* = .{ mesh.vertices[at].px, mesh.vertices[at].py, mesh.vertices[at].pz };
            // At a pole two corners of a face are one.
            if (apart(corners[0], corners[1]) < 1e-5 or apart(corners[1], corners[2]) < 1e-5 or apart(corners[2], corners[0]) < 1e-5) continue;
            drawn += 1;
            var nearest: f32 = 1;
            for (middles.items) |middle| nearest = @min(nearest, apart(middle, middleOf(corners)));
            try expect(nearest < 1e-5);
        }
        try std.testing.expectEqual(middles.items.len, drawn);
    }
    // A box and a sheet have their size alone.
    for ([_]struct { mesh: world_renderer.Primitive, half: [3]f32 }{
        .{ .mesh = .cube, .half = .{ 0.5, 0.5, 0.5 } },
        .{ .mesh = .plane, .half = .{ 5, 0, 5 } },
    }) |case| {
        var mesh = try case.mesh.build(allocator);
        defer mesh.deinit();
        for (mesh.vertices) |vertex| for ([3]f32{ vertex.px, vertex.py, vertex.pz }, case.half) |lane, half| try expect(@abs(lane) == half);
    }
}

test "terrain_shader: full-map UV, white colour, normal and bound texture on height tiles and noise" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    try tmp.dir.createDirPath(std.testing.io, "assets/shaders");
    const shader = "assets/shaders/soil.wgsl";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = shader, .data =
        \\fn surface(s: Surface) -> vec4<f32> {
        \\    let uv = s.world_position.xz / 256.0 + vec2<f32>(0.5);
        \\    let correct = all(abs(s.uv - uv) < vec2<f32>(0.003)) && all(s.color > vec4<f32>(0.99))
        \\        && s.normal.y > 0.99 && s.base_color.g > 0.3 && s.base_color.r < 0.05;
        \\    return select(vec4<f32>(0.0,0.0,1.0,1.0), vec4<f32>(1.0,0.0,0.0,1.0), correct);
        \\}
    });
    const green = try png.encodeRgba(allocator, 1, 1, &.{ 0, 255, 0, 255 });
    defer allocator.free(green);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/green.png", .data = green });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/soil.json", .data =
        \\{"shader":"assets/shaders/soil.wgsl","base_color_texture":"assets/green.png"}
    });
    const samples = try allocator.alloc(u16, side * side);
    @memset(samples, @intFromFloat(ground / 40 * 65535));
    var map = try HeightMap.init(allocator, side, samples);
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try flatWorld(&world, &map);
    const land = world.entitiesWith(components.TerrainScatter)[0];
    world.getComponentMut(land, components.TerrainScatter).?.rule_count = 0;
    const terrain = world.getComponentMut(land, components.Terrain).?;
    terrain.setMaterial("assets/soil.json");
    var rows = components.TerrainMaterials{};
    _ = rows.add(.{});
    try world.setComponent(land, components.TerrainMaterials, rows);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root[0..length]);
    renderer.setInstance(device.instance);
    // The view crosses tile boundaries in both directions.
    for (0..3) |pass| {
        if (pass == 1) {
            terrain.setMaterial("white");
            var material = components.MaterialComponent{};
            material.setShader(shader);
            material.setBaseColorTexture("assets/green.png");
            try world.setComponent(land, components.MaterialComponent, material);
        } else if (pass == 2) {
            terrain.setHeightmap("");
            terrain.height = 0;
        }
        const seen = try look(device, &renderer, &world, .{ 0, 110, 0 }, .{ 0, 0, 0 }, "terrain_shader.png");
        try expect(seen.red > width * height * 9 / 10);
    }
}

test "ModelScatter: a TerrainScatter glTF rule draws the model on the height map" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    try tmp.dir.createDirPath(std.testing.io, "assets");
    const model = try @import("../assets/fixtures.zig").boxGlbAt(allocator, .{ 0.5, 0.5, 0.5 }, .{ 0, 0.5, 0 });
    defer allocator.free(model);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/stone.glb", .data = model });
    const samples = try allocator.alloc(u16, side * side);
    @memset(samples, @intFromFloat(ground / 40 * 65535));
    var map = try HeightMap.init(allocator, side, samples);
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try flatWorld(&world, &map);
    const land = world.entitiesWith(components.TerrainScatter)[0];
    world.getComponentMut(land, components.TerrainScatter).?.rules[0].setMesh("assets/stone.glb");
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root[0..length]);
    renderer.setInstance(device.instance);
    const seen = try look(device, &renderer, &world, .{ 0, ground + 5, 12 }, .{ 0, ground, 0 }, "model-rule.png");
    try expect(seen.red > 100);
    try expect(renderer.assets.mesh("assets/stone.glb") != null);

    // A game of 1.0.0 grew none (behaviour `rules_grow_models`), and what else it
    // grew it does still.
    world.rules_grow_models = false;
    const older = try look(device, &renderer, &world, .{ 0, ground + 5, 12 }, .{ 0, ground, 0 }, "model-rule-1.0.png");
    try expect(older.red == 0 and older.drawn == 0);
    world.getComponentMut(land, components.TerrainScatter).?.rules[0].setMesh("cube");
    try expect((try look(device, &renderer, &world, .{ 0, ground + 5, 12 }, .{ 0, ground, 0 }, "model-rule-cube.png")).red > 100);
}

test "height_scatter: the growth is drawn near the eye, thinned farther off and gone past its draw distance" {
    const device = try headless.sharedDevice();
    const samples = try allocator.alloc(u16, side * side);
    @memset(samples, @intFromFloat(ground / 40 * 65535));
    var map = try HeightMap.init(allocator, side, samples);
    defer map.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try flatWorld(&world, &map);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    // Standing in it, looking along the ground.
    const near = try look(device, &renderer, &world, .{ 0, ground + 4, 30 }, .{ 0, ground, 0 }, "scatter-near.png");
    // 50 m straight over it: everything in view is 50 to 60 m off, where a
    // reach of 60 m keeps half or less; a reach of 1000 m keeps it all.
    const over = [3]f32{ 0, ground + 50, 0.5 };
    const thinned = try look(device, &renderer, &world, over, .{ 0, ground, 0 }, "scatter-thinned.png");
    reachOf(&world, 1000);
    const whole = try look(device, &renderer, &world, over, .{ 0, ground, 0 }, "scatter-whole.png");
    reachOf(&world, 60);
    // 200 m up: nothing within reach.
    const far = try look(device, &renderer, &world, .{ 0, ground + 200, 0.5 }, .{ 0, ground, 0 }, "scatter-far.png");
    if (support.printMode()) std.debug.print("\n[scatter] drawn near {d} ({d} red px); 50 m over it {d} with a reach of 60 m, {d} with 1000 m; 200 m up {d} ({d} red px); {d} places kept\n", .{ near.drawn, near.red, thinned.drawn, whole.drawn, far.drawn, far.red, renderer.height_scatter.held });
    try expect(near.drawn > 100);
    try expect(near.red > 2000);
    try expect(thinned.drawn > 0 and thinned.drawn * 2 <= whole.drawn);
    try std.testing.expectEqual(@as(usize, 0), far.drawn);
    try std.testing.expectEqual(@as(usize, 0), far.red);
    try expect(renderer.height_scatter.held <= height_scatter.most_held);
}

test "height_scatter: a cell nobody has looked at for a while is let go" {
    var world = World.init(allocator);
    defer world.deinit();
    var cache = height_scatter.Cache{};
    defer cache.deinit(allocator);
    const placed = try allocator.alloc(scatter.Placed, 10);
    @memset(placed, std.mem.zeroes(scatter.Placed));
    _ = try cache.hold(allocator, .{ .entity = 1, .rule = 0, .x = 0, .z = 0 }, .{ .placed = placed, .low = 0, .high = 0, .signature = 1, .seen = 0 });
    for (0..500) |_| cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(@as(usize, 1), cache.cells.count());
    for (0..200) |_| cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(@as(usize, 0), cache.cells.count());
    try std.testing.expectEqual(@as(usize, 0), cache.held);
}

test "height_scatter: the wind of the frame before is kept beside this frame's, but not over a jump in time" {
    var world = World.init(allocator);
    defer world.deinit();
    var cache = height_scatter.Cache{};
    defer cache.deinit(allocator);
    cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(@as(u32, 0), cache.air[0].blows);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Weather, .{ .kind = .clear, .begun = true, .now_wind = .{ 22, 6, 0, 0 } });
    // The first windy frame has nothing before it.
    cache.begin(allocator, &world, 0);
    const first = cache.air[0];
    try std.testing.expectEqual(@as(u32, 1), first.blows);
    try std.testing.expectEqual(first, cache.air[1]);
    world.getComponentMut(sky, components.Weather).?.age += 9;
    cache.begin(allocator, &world, 0);
    const second = cache.air[0];
    try expect(second.round != first.round);
    try std.testing.expectEqual(first, cache.air[1]);
    // The other half of a split screen, drawn at the same moments: its own last
    // frame was the first moment too, not the picture drawn right before it.
    cache.begin(allocator, &world, 1);
    world.getComponentMut(sky, components.Weather).?.age += 9;
    cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(second, cache.air[1]);
    const third = cache.air[0];
    cache.begin(allocator, &world, 1);
    try std.testing.expectEqual(third, cache.air[0]);
    try std.testing.expectEqual(second, cache.air[1]);
    // The same moment drawn again stands still.
    cache.begin(allocator, &world, 0);
    try std.testing.expectEqual(third, cache.air[0]);
    try std.testing.expectEqual(third, cache.air[1]);
    world.getComponentMut(sky, components.Weather).?.age += 100;
    cache.begin(allocator, &world, 0);
    try expect(cache.air[0].round != third.round);
    try std.testing.expectEqual(cache.air[0], cache.air[1]);
}

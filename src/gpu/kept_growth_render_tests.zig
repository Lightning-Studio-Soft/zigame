//! **What grows on the ground is the same drawn from what the GPU keeps of it
//! as composed for every frame** (docs/RENDERING.md → "What grows on the
//! ground"). `kept_draws_render_tests.zig`'s two renderers draw one hilly land
//! with trees, rocks and tufts on it: one keeps them, the other composes each
//! of them every frame. After every change they can be made from, over a flight,
//! and where there is no room for all of them, the two pictures are the same
//! bytes; and a land that stands still writes nothing again.
const std = @import("std");
const kept_growth = @import("kept_growth.zig");
const height_scatter = @import("height_scatter.zig");
const headless = @import("headless.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const gpu_errors = @import("gpu_errors.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const height_map = @import("../terrain/height_map.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Pair = kept_tests.Pair;
const Way = kept_tests.Way;

/// Metres of a land's side, two from one sample to the next.
const across: f32 = 256;
const side: u32 = 129;
/// Metres from black to white.
const tallest: f32 = 60;

/// A ridge across the middle, and bumps that `phase` moves.
pub fn hillsAt(x: f32, z: f32, phase: f32) f32 {
    return 8 + 22 * @exp(-(z * z) / 400) + 3 * @sin(x * 0.07 + phase) * @cos(z * 0.05);
}

pub fn hills(phase: f32) !height_map.HeightMap {
    const samples = try allocator.alloc(u16, side * side);
    for (samples, 0..) |*sample, index| {
        const x = @as(f32, @floatFromInt(index % side)) * 2 - across / 2;
        const z = @as(f32, @floatFromInt(index / side)) * 2 - across / 2;
        sample.* = @intFromFloat(hillsAt(x, z, phase) / tallest * 65535);
    }
    return .init(allocator, side, samples);
}

/// A land over `map`, with trees, rocks and tufts on it.
pub fn layLand(world: *World, name: []const u8, map: *const height_map.HeightMap, id: u64) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident);
    var terrain = components.Terrain{ .size = across, .height = tallest };
    terrain.setHeightmap("hills.r16");
    terrain.setMaterial("#8a8a8a");
    try world.setComponent(entity, components.Terrain, terrain);
    try world.setComponent(entity, height_map.Handle, .{ .map = map, .id = id });
    var growth = components.TerrainScatter{};
    var trees = components.ScatterRule{ .density = 0.02, .spacing = 2, .slope_max = 90, .draw_distance = 170, .scale = .{ 1.4, 4, 1.4, 0 }, .seed = 3 };
    trees.setMesh("cone");
    trees.setMaterial("#208030");
    _ = growth.add(trees);
    var rocks = components.ScatterRule{ .density = 0.03, .slope_max = 90, .draw_distance = 110, .scale = .{ 1.3, 0.8, 1.1, 0 }, .sink = 0.1, .tilt = 1, .seed = 5 };
    rocks.setMesh("cube");
    rocks.setMaterial("#a09070");
    _ = growth.add(rocks);
    var tufts = components.ScatterRule{ .density = 0.4, .slope_max = 40, .draw_distance = 40, .scale = .{ 0.5, 1, 0.5, 0 }, .seed = 7, .cast_shadows = false };
    tufts.setMesh("plane");
    tufts.setMaterial("#90a040");
    _ = growth.add(tufts);
    try world.setComponent(entity, components.TerrainScatter, growth);
    return entity;
}

const Land = struct {
    pair: *Pair,
    maps: [2]height_map.HeightMap,
    entity: Entity,

    fn create(way: Way) !Land {
        const pair = try Pair.create(way);
        errdefer pair.destroy();
        var maps = [2]height_map.HeightMap{ try hills(0), undefined };
        errdefer maps[0].deinit();
        maps[1] = try hills(2);
        // Every cell in the first frame that sees it.
        for (&pair.renderers) |*renderer| renderer.chunk_stream_on_render = true;
        const sun = try pair.world.createNamedEntity("Sun");
        try pair.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3(1, 0.3, 0), -0.9));
        try pair.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2, .cast_shadows = true, .shadow_distance = 120 });
        return .{ .pair = pair, .maps = maps, .entity = undefined };
    }

    /// Once this stands where it stays: the land keeps a pointer to its map.
    fn build(self: *Land) !void {
        self.entity = try self.lay("Land", 0);
        for ([_]f32{ -6, 5 }) |x| _ = try self.pair.mesh("cube", "#4050b0", Transform.ident.withScale(3).translate(.{ x, hillsAt(x, 40, 0), 40, 0 }));
        self.stand(0, 60);
    }

    fn destroy(self: *Land) void {
        self.pair.destroy();
        for (&self.maps) |*map| map.deinit();
    }

    fn lay(self: *Land, name: []const u8, map: usize) !Entity {
        return layLand(&self.pair.world, name, &self.maps[map], map + 1);
    }

    fn at(self: *Land) *Transform {
        return self.pair.world.getComponentMut(self.entity, Transform).?;
    }

    fn terrain_of(self: *Land) *components.Terrain {
        return self.pair.world.getComponentMut(self.entity, components.Terrain).?;
    }

    fn rule(self: *Land, index: usize) *components.ScatterRule {
        return &self.pair.world.getComponentMut(self.entity, components.TerrainScatter).?.rules[index];
    }

    /// Three metres over the ground at `x`, `z`, looking towards the ridge.
    fn stand(self: *Land, x: f32, z: f32) void {
        self.pair.view = .lookingAt(.{ x, hillsAt(x, z, 0) + 3, z, 1 }, .{ x * 0.5, hillsAt(x * 0.5, 0, 0), 0, 1 });
    }

    fn cache(self: *Land) *height_scatter.Cache {
        return &self.pair.kept().height_scatter;
    }

    fn growth_of(self: *Land) *kept_growth.Growth {
        return &self.cache().growth;
    }

    fn rowsOfRule(self: *Land, index: u32) usize {
        var sum: usize = 0;
        var cells = self.cache().cells.iterator();
        while (cells.next()) |cell| if (cell.key_ptr.rule == index and cell.value_ptr.*.rows.first != null) {
            sum += cell.value_ptr.*.placed.len;
        };
        return sum;
    }

    /// Draw it both ways, and look through the books: no row is two cells', and
    /// none that is given out is nobody's.
    fn frame(self: *Land, what: []const u8) !bool {
        const changed = try self.pair.frame(what);
        errdefer std.debug.print("\n[kept growth] {s}\n", .{what});
        const ranges = &self.growth_of().ranges;
        const taken = try allocator.alloc(bool, ranges.size);
        defer allocator.free(taken);
        @memset(taken, false);
        var used: usize = 0;
        var cells = self.cache().cells.valueIterator();
        while (cells.next()) |cell| {
            const first = cell.*.rows.first orelse continue;
            for (taken[first..][0..cell.*.placed.len]) |*row| {
                try expect(!row.*);
                row.* = true;
            }
            used += cell.*.placed.len;
        }
        try expectEqual(used, ranges.used);
        return changed;
    }

    /// Two frames nothing changes between: the second writes nothing.
    fn settle(self: *Land) !void {
        _ = try self.frame("settling");
        const written = self.growth_of().written;
        _ = try self.frame("a still frame");
        try expectEqual(written, self.growth_of().written);
    }
};

/// One thing the growth is made from, changed.
const Change = struct {
    name: []const u8,
    make: *const fn (land: *Land) anyerror!void,
    /// Its instances have to be written again.
    writes: bool = true,
};

const changes = [_]Change{
    .{ .name = "the land moved", .make = struct {
        fn make(land: *Land) !void {
            land.at().position += .{ 3, 0.5, -2, 0 };
        }
    }.make },
    .{ .name = "the land turned", .make = struct {
        fn make(land: *Land) !void {
            land.at().* = land.at().withRotation(math.vec3_up, 0.3);
        }
    }.make },
    .{ .name = "trees of another colour", .make = struct {
        fn make(land: *Land) !void {
            land.rule(0).setMaterial("#c05020");
        }
    }.make },
    .{ .name = "trees made of metal", .make = struct {
        fn make(land: *Land) !void {
            land.rule(0).setMaterial("metal");
        }
    }.make },
    .{ .name = "rocks that throw no shadow", .make = struct {
        fn make(land: *Land) !void {
            land.rule(1).cast_shadows = false;
        }
    }.make },
    .{ .name = "nothing on it that receives one", .make = struct {
        fn make(land: *Land) !void {
            land.terrain_of().receive_shadows = false;
        }
    }.make },
    .{ .name = "cones for rocks", .make = struct {
        fn make(land: *Land) !void {
            land.rule(1).setMesh("cone");
        }
    }.make },
    .{ .name = "tufts that stand up", .make = struct {
        fn make(land: *Land) !void {
            land.rule(2).setMesh("cylinder");
        }
    }.make },
    .{ .name = "other hills", .make = struct {
        fn make(land: *Land) !void {
            try land.pair.world.setComponent(land.entity, height_map.Handle, .{ .map = &land.maps[1], .id = 2 });
        }
    }.make },
    .{ .name = "taller hills", .make = struct {
        fn make(land: *Land) !void {
            land.terrain_of().height = tallest * 1.1;
        }
    }.make },
    .{ .name = "more trees", .make = struct {
        fn make(land: *Land) !void {
            land.rule(0).density = 0.03;
        }
    }.make },
    .{ .name = "trees that end nearer", .make = struct {
        fn make(land: *Land) !void {
            land.rule(0).draw_distance = 70;
        }
    }.make },
    .{ .name = "the eye elsewhere", .make = struct {
        fn make(land: *Land) !void {
            land.stand(60, 100);
        }
    }.make },
    .{ .name = "the eye turned back to where it was", .writes = false, .make = struct {
        fn make(land: *Land) !void {
            land.stand(0, 60);
        }
    }.make },
    // The probe sees what is behind the eye.
    .{ .name = "a metal ball in a reflection probe", .make = struct {
        fn make(land: *Land) !void {
            const middle = math.vec4(0, hillsAt(0, 48, 0) + 3, 48, 0);
            _ = try land.pair.mesh("sphere", "metal", Transform.ident.withScale(3).translate(middle));
            const probe = try land.pair.world.createNamedEntity("Probe");
            try land.pair.world.setComponent(probe, Transform, Transform.ident.translate(middle));
            try land.pair.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 12, 12, 12, 0 }, .resolution = 32 });
        }
    }.make },
    .{ .name = "a second land on the first", .make = struct {
        fn make(land: *Land) !void {
            const other = try land.lay("Other", 0);
            land.pair.world.getComponentMut(other, Transform).?.position = .{ 20, 1, 0, 0 };
        }
    }.make },
    .{ .name = "the first gone", .writes = false, .make = struct {
        fn make(land: *Land) !void {
            land.pair.world.destroyEntity(land.entity);
        }
    }.make },
};

test "kept growth: whatever is done to the land, the picture is the one composed anew" {
    for ([_]Way{ .here, .gpu, .hiding }) |way| {
        var land = try Land.create(way);
        defer land.destroy();
        try land.build();
        _ = try land.frame("the first look");
        try expect(land.growth_of().written > 1000);
        try land.settle();
        for (changes) |change| {
            const written = land.growth_of().written;
            try change.make(&land);
            const shown = try land.frame(change.name);
            errdefer std.debug.print("\n[kept growth] {s}: shown {}, written {d} before and {d} after\n", .{ change.name, shown, written, land.growth_of().written });
            try expect(shown);
            // One change right after the other in two of the ways, and each by
            // itself in the third: what is written does not hang on the way.
            if (way != .hiding) continue;
            try expectEqual(change.writes, land.growth_of().written > written);
            try land.settle();
        }
        if (way == .hiding) try expect(land.pair.hidden().tested > 0);
    }
}

test "kept growth: rocks smooth enough mirror the screen, by a number or by a picture" {
    for ([_]Way{ .gpu, .hiding }) |way| {
        var land = try Land.create(way);
        defer land.destroy();
        try land.build();
        const pair = land.pair;
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        // The number alone says it is as rough as can be.
        const smooth = try fixtures.checkerPng(allocator, 2, 4, .{ 0, 20, 255, 255 }, .{ 0, 20, 255, 255 });
        defer allocator.free(smooth);
        try pair.write("assets/smooth.png", smooth);
        try pair.write("assets/materials/wet.json", "{\"roughness\": 1, \"metallic\": 1, \"metallic_roughness_texture\": \"assets/smooth.png\"}");
        for ([_][]const u8{ "gold", "assets/materials/wet.json" }) |material| {
            land.rule(1).setMaterial(material);
            try pair.world.setComponent(eye, components.PostProcess, .{});
            _ = try land.frame("without reflections");
            try pair.world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
            try expect(try land.frame(material));
        }
        try expect(land.growth_of().picks.items.len > 1000);
    }
}

/// `frames` frames of a camera on its way over the land while its rules, its
/// place and its colours change now and then, some of them for several frames.
fn fly(way: Way, post: ?components.PostProcess, rows: ?u32, picks: ?usize, frames: usize, seed: u64) !void {
    var land = try Land.create(way);
    defer land.destroy();
    try land.build();
    // A few cells a frame, as in a game.
    for (&land.pair.renderers) |*renderer| renderer.chunk_stream_on_render = false;
    if (rows) |most| land.growth_of().most_rows = most;
    if (picks) |most| land.growth_of().most_picks = most;
    const eye = try land.pair.world.createNamedEntity("Camera");
    try land.pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    if (post) |settings| try land.pair.world.setComponent(eye, components.PostProcess, settings);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var moving: usize = 0;
    var most_hidden: u64 = 0;
    for (0..frames) |step| {
        const turn = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(frames)) * std.math.tau;
        land.stand(@sin(turn) * 90, @cos(turn) * 70);
        land.pair.time += 1.0 / 60.0;
        switch (random.uintLessThan(u8, 10)) {
            0 => land.rule(random.uintLessThan(usize, 2)).setMaterial(if (random.boolean()) "#c05020" else "gold"),
            1 => land.rule(random.uintLessThan(usize, 3)).draw_distance = 40 + random.float(f32) * 130,
            2 => land.rule(random.uintLessThan(usize, 3)).seed = random.int(u32),
            3, 4 => moving = 1 + random.uintLessThan(usize, 4),
            else => {},
        }
        if (moving > 0) {
            moving -= 1;
            land.at().position[0] += 0.4;
        }
        var name: [40]u8 = undefined;
        _ = try land.frame(try std.fmt.bufPrint(&name, "frame {d} over the land", .{step}));
        if (way == .hiding) most_hidden = @max(most_hidden, land.pair.hidden().instances);
        try expect(land.growth_of().picks.items.len <= land.growth_of().most_picks);
    }
    if (rows) |most| try expect(land.growth_of().ranges.size <= most);
    if (way == .hiding) try expect(most_hidden > 0);
}

test "kept growth: a flight over a land that changes is the same film" {
    try fly(.gpu, null, null, null, 24, 0x7ee5);
}

test "kept growth: and so with what is hidden left out" {
    try fly(.hiding, null, null, null, 40, 0x7ee5);
    try fly(.shadows, null, null, null, 16, 0x7ee5);
}

test "kept growth: motion vectors and the eye's history see the same" {
    try fly(.gpu, .{ .motion_blur = 1, .taa = true }, null, null, 16, 0xb1a7);
    try fly(.hiding, .{ .motion_blur = 1, .taa = true }, null, null, 24, 0xb1a7);
}

test "kept growth: where there is no room for all of it the rest is composed as before" {
    // Rows for a part of it, then picks for a part, then neither for all.
    try fly(.gpu, null, 900, null, 16, 0xf011);
    try fly(.gpu, null, null, 1100, 16, 0xf011);
    try fly(.hiding, .{ .motion_blur = 1, .taa = true }, 900, 1100, 16, 0xf011);
}

test "kept growth: what is in the picture takes its rows from what is not" {
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    const growth = land.growth_of();
    growth.most_rows = 1_500;
    try land.settle();
    try expect(growth.full);
    // The eye turns round: all of it is new.
    land.pair.view = .lookingAt(.{ 0, hillsAt(0, 60, 0) + 3, 60, 1 }, .{ 0, hillsAt(0, 120, 0), 120, 1 });
    _ = try land.frame("behind the eye");
    const written = growth.written;
    try land.settle();
    try expect(growth.written - written > 500);
}

test "kept growth: a table that grows keeps what stands in it" {
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    try land.settle();
    const growth = land.growth_of();
    const size = growth.ranges.size;
    const written = growth.written;
    land.rule(2).density = 2;
    land.rule(2).draw_distance = 130;
    _ = try land.frame("a meadow as well");
    try expect(growth.ranges.size > size);
    // The tufts alone were written; the trees and rocks came along.
    try expectEqual(land.rowsOfRule(2), growth.written - written);
    try expect(land.rowsOfRule(0) > 0 and land.rowsOfRule(1) > 0);
}

test "kept growth: and is written again when a GPU error loses it on the way to more room" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    try land.settle();
    const growth = land.growth_of();
    const size = growth.ranges.size;
    land.rule(2).density = 2;
    land.rule(2).draw_distance = 130;
    // The copy into the larger buffer is the first thing the frame submits.
    gpu_errors.report("validation", "one a test makes");
    try land.pair.kept().renderWithSettings(&land.pair.world, land.pair.view.camera(), &land.pair.targets[0], land.pair.time, .{});
    try expectEqual(1, gpu_errors.droppedSubmits());
    try expect(growth.ranges.size > size);
    _ = try land.frame("the one after");
    try land.settle();
}

test "kept growth: an eye on the move writes only what it had not seen" {
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    _ = try land.frame("the first look");
    const growth = land.growth_of();
    // Each cell once, whole, however few of its places the distance leaves.
    try expectEqual(growth.ranges.used, growth.written);
    var last = growth.written;
    for (1..12) |step| {
        land.stand(@as(f32, @floatFromInt(step)) * 6, 60);
        _ = try land.frame("a step to the side");
        try expectEqual(growth.ranges.used, growth.written);
        try expect(growth.written - last < land.cache().drawn / 2);
        last = growth.written;
    }
    try expect(land.cache().drawn > 1000);
}

test "kept growth: what looks another way every frame is composed for each, and kept again when it stops" {
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    try land.settle();
    const growth = land.growth_of();
    for (0..6) |step| {
        // Once may be the only time: that is written down.
        const written = growth.written;
        land.at().position[0] += 0.3;
        _ = try land.frame("the land on its way");
        try expectEqual(step == 0, growth.written > written);
        try expectEqual(step == 0, growth.picks.items.len > 0);
    }
    const written = growth.written;
    _ = try land.frame("the land come to rest");
    try expect(growth.written > written);
    try land.settle();
}

test "kept growth: a cell that is let go gives its rows back, and the last one the memory" {
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    try land.settle();
    const cache = land.cache();
    try expect(cache.growth.gather != null);
    try expect(cache.growth.ranges.size > 0);
    land.pair.world.removeComponent(land.entity, components.TerrainScatter);
    for (0..700) |_| cache.begin(allocator, &land.pair.world, 0);
    _ = try land.frame("bare hills");
    try expectEqual(0, cache.cells.count());
    try expectEqual(0, cache.growth.ranges.size);
    try expect(cache.growth.gather == null);
}

test "kept growth: a few things are not worth a pass of their own" {
    var land = try Land.create(.here);
    defer land.destroy();
    try land.build();
    for (0..3) |index| land.rule(index).density = 0.005;
    _ = try land.frame("a few");
    try expect(land.cache().drawn > 100 and land.cache().drawn < 1000);
    try expect(land.growth_of().gather == null);
    land.rule(0).density = 0.05;
    _ = try land.frame("and many");
    try expect(land.growth_of().gather != null);
}

/// How many pixels of two pictures are not nearly the same.
fn apart(one: []const u8, other: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (at < one.len) : (at += 4) {
        for (one[at..][0..3], other[at..][0..3]) |a, b| if (@max(a, b) - @min(a, b) > 24) {
            count += 1;
            break;
        };
    }
    return count;
}

/// The two renderers' pictures of the world as it is.
fn bothPictures(pair: *Pair) ![2][]u8 {
    return picturesWith(pair, .{});
}

fn picturesWith(pair: *Pair, settings: rendering_settings.Settings) ![2][]u8 {
    var pictures: [2][]u8 = undefined;
    for (&pair.renderers, &pair.targets, &pictures, 0..) |*renderer, *target, *picture, index| {
        errdefer for (pictures[0..index]) |made| allocator.free(made);
        try renderer.renderWithSettings(&pair.world, pair.view.camera(), target, pair.time, settings);
        picture.* = try headless.readback(allocator, pair.device.instance, pair.device.device, pair.device.queue, target);
    }
    return pictures;
}

test "kept growth: the wind leans what is kept as it leans what is composed, and writes nothing for it" {
    for ([_]Way{ .gpu, .hiding }) |way| for ([_]bool{ false, true }) |blurred| {
        var land = try Land.create(way);
        defer land.destroy();
        try land.build();
        const pair = land.pair;
        if (blurred) {
            const eye = try pair.world.createNamedEntity("Camera");
            try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
            try pair.world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        }
        const sky = try pair.world.createNamedEntity("Sky");
        try pair.world.setComponent(sky, components.Weather, .{ .kind = .clear, .begun = true, .now_wind = .{ 22, 6, 0, 0 } });
        var last: ?[]u8 = null;
        defer if (last) |picture| allocator.free(picture);
        var written: u64 = 0;
        for (0..6) |step| {
            const weather = pair.world.getComponentMut(sky, components.Weather).?;
            weather.age += 9;
            weather.now_wind[2] += 22.0 * 9.0 / 60.0;
            weather.now_wind[3] += 6.0 * 9.0 / 60.0;
            const pictures = try bothPictures(pair);
            defer allocator.free(pictures[1]);
            const pixels = pictures[0].len / 4;
            errdefer std.debug.print("\n[kept growth] {s}, blurred {}, step {d}: {d} of {d} pixels apart\n", .{ @tagName(way), blurred, step, apart(pictures[0], pictures[1]), pixels });
            // The two work it out on two processors: an edge may fall on the
            // other side of a pixel's middle here and there.
            if (pair.renderers[0].kept.ready) try expect(apart(pictures[0], pictures[1]) < pixels / 400);
            if (last) |before| {
                // They moved, and nothing was written again for it.
                try expect(apart(before, pictures[0]) > pixels / 400);
                if (step > 2) try expectEqual(written, land.growth_of().written);
                allocator.free(before);
            }
            last = pictures[0];
            written = land.growth_of().written;
        }
        try expect(land.growth_of().picks.items.len > 0);
    };
}

test "kept growth: what the wind leans says where it was to a picture that follows only what moves" {
    for ([_]Way{ .gpu, .hiding }) |way| {
        var land = try Land.create(way);
        defer land.destroy();
        try land.build();
        const pair = land.pair;
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try pair.world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        const sky = try pair.world.createNamedEntity("Sky");
        try pair.world.setComponent(sky, components.Weather, .{ .kind = .clear, .begun = true, .now_wind = .{ 22, 6, 0, 0 } });
        const settings = rendering_settings.Settings{ .resolution = .{ .upscaler = .spatial } };
        for (0..5) |step| {
            const weather = pair.world.getComponentMut(sky, components.Weather).?;
            if (step < 4) weather.age += 9;
            const pictures = try picturesWith(pair, settings);
            defer for (pictures) |picture| allocator.free(picture);
            const pixels = pictures[0].len / 4;
            errdefer std.debug.print("\n[kept growth] {s}, step {d}: {d} of {d} pixels apart\n", .{ @tagName(way), step, apart(pictures[0], pictures[1]), pixels });
            // The one composed anew has each instance and where it was on the CPU.
            if (pair.renderers[0].kept.ready) try expect(apart(pictures[0], pictures[1]) < pixels / 400);
            if (step == 0) continue;
            // Wind that stands still moves nothing, and draws no vector.
            try expectEqual(step < 4, pair.renderers[0].velocity.?.drew);
        }
    }
}

test "kept growth: a rule that takes no wind stands still in it, as it does without weather" {
    var land = try Land.create(.gpu);
    defer land.destroy();
    try land.build();
    const pair = land.pair;
    for (0..3) |rule| land.rule(rule).weather_wind = 0;
    try land.settle();
    const sky = try pair.world.createNamedEntity("Sky");
    try pair.world.setComponent(sky, components.Weather, .{ .kind = .clear, .begun = true, .now_wind = .{ 22, 6, 0, 0 } });
    const written = land.growth_of().written;
    _ = try land.frame("wind that nothing takes");
    try expectEqual(written, land.growth_of().written);
    pair.world.getComponentMut(sky, components.Weather).?.age += 40;
    try expect(!try land.frame("and later"));
    // With its share again the trees are written once, and lean.
    land.rule(0).weather_wind = 1;
    const pictures = try bothPictures(pair);
    defer for (pictures) |picture| allocator.free(picture);
    try expect(land.growth_of().written > written);
    try expect(apart(pictures[0], pair.last) > pictures[0].len / 4 / 400);
}

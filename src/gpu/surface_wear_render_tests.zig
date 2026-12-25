//! What time leaves on a surface, drawn (docs/RENDERING.md → "Wear"): each of
//! it gathers where it would, as much of it as the number says, over whatever
//! the surface is made of, and a surface with none pays nothing.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const adapter_class = @import("adapter_class.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const surface_render = @import("surface_render_tests.zig");
const surface_layout = @import("surface_layout_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const fixtures = @import("../assets/fixtures.zig");
const png = @import("../image/png.zig");
const png_fixture = @import("../image/png_fixture.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const height_map = @import("../terrain/height_map.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Adapter = adapter_class.Adapter;
const EntityCamera = world_renderer.EntityCamera;
const Material = components.MaterialComponent;
const SurfaceWear = components.SurfaceWear;
const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const Texel = surface_render.Texel;
const size = surface_render.size;
const metres = surface_render.metres;

/// From far over the floor, `span` metres of it from edge to edge: every point
/// of it is seen from the same side.
pub fn above(span: f32) EntityCamera {
    return .{ .pos = .{ 0, 400, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 0.55, .near = 100, .far = 500, .mode = .orthographic, .ortho_size = span / 2 };
}

pub const gray = Material{ .base_color = .{ 0.35, 0.35, 0.35, 1 }, .roughness = 1 };
/// What dust shows on as well.
const dark = Material{ .base_color = .{ 0.06, 0.06, 0.06, 1 }, .roughness = 1 };

fn put(slab: *Slab, worn: SurfaceWear) !void {
    try slab.world.setComponent(slab.floor, SurfaceWear, worn);
}

fn mean(shot: Shot) f32 {
    var total: f64 = 0;
    for (0..size) |y| for (0..size) |x| {
        total += shot.luma(x, y);
    };
    return @floatCast(total / (size * size));
}

/// The share of the pixels that are at least `levels` from what they were.
pub fn changed(one: Shot, other: Shot, levels: f32) f32 {
    var count: f32 = 0;
    for (0..size) |y| for (0..size) |x| {
        if (@abs(one.luma(x, y) - other.luma(x, y)) >= levels) count += 1;
    };
    return count / (size * size);
}

/// Four joints across the picture, a sixty-fourth of it wide, in a surface that
/// is flat between them.
const joint = 1.0 / 64.0;
fn joints(u: f32, _: f32) Texel {
    return @splat(if (@abs(@mod(u * 4, 1) - 0.5) < joint * 2) 0 else 1);
}

/// The same joints as a normal map: they slope down 0.8 to their middle.
fn jointNormals(u: f32, _: f32) Texel {
    const from = (@mod(u * 4, 1) - 0.5) / 4;
    const slope: f32 = if (@abs(from) < joint / 2.0) std.math.copysign(@as(f32, 0.8), from) else 0;
    const long = @sqrt(slope * slope + 1);
    return .{ (-slope / long + 1) / 2, 0.5, (1 / long + 1) / 2 };
}

/// Metres along x of the middle of joint `index` of 4.
fn jointAt(index: usize) f32 {
    return ((@as(f32, @floatFromInt(index)) + 0.5) / 4 - 0.5) * metres;
}

/// How far the points `aside` metres from each joint are from what they were,
/// on average: below 0 where they got darker.
fn beside(shot: Shot, clean: Shot, camera: *const EntityCamera, aside: f32) f32 {
    var total: f32 = 0;
    for (0..4) |index| for (0..24) |row| {
        const point = [3]f32{ jointAt(index) + aside, 0, (@as(f32, @floatFromInt(row)) - 11.5) / 13 };
        total += shot.at(camera, point) - clean.at(camera, point);
    };
    return total / 96;
}

test "wear: a surface with none of it is drawn as before, and a frame makes nothing for it" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const camera = EntityCamera.lookingAt(math.vec3(1.4, 1.6, 1.8), math.vec3(0, 0, 0));
    const before = try slab.shoot(gray, camera);
    defer before.deinit();
    try put(&slab, .{});
    const after = try slab.draw(camera);
    defer after.deinit();
    try std.testing.expectEqualSlices(u8, before.pixels, after.pixels);
    try expect(slab.renderer.pipeline.surfaced.made == null);
    try std.testing.expectEqual(@as(usize, 0), slab.renderer.surfaces.params.items.len);
}

test "wear: what falls lies on what faces up, moss on nothing that faces down, and half of it covers about half" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.box();
    try slab.world.setComponent(slab.floor, Transform, .{ .scale = math.vec3(1.4, 1.4, 1.4) });
    try slab.wear(dark);
    const Side = struct { name: []const u8, eye: math.Vec, sun: [3]f32 };
    const sides = [_]Side{
        .{ .name = "top", .eye = math.vec3(0, 2.8, 0.01), .sun = .{ 0.3, 1, 0.4 } },
        .{ .name = "side", .eye = math.vec3(0, 0, 2.8), .sun = .{ 0.3, 0.4, 1 } },
        .{ .name = "under", .eye = math.vec3(0, -2.8, 0.01), .sun = .{ 0.3, -1, 0.4 } },
    };
    const Kind = enum { snow, dust, moss };
    for (sides, 0..) |side, index| {
        try slab.sunFrom(side.sun);
        const camera = EntityCamera.lookingAt(side.eye, math.vec3(0, 0, 0));
        try put(&slab, .{});
        const clean = try slab.draw(camera);
        defer clean.deinit();
        const without = surface_layout.meanLight(clean, true);
        for (std.enums.values(Kind)) |kind| {
            // The share of the picture that is not what it was, and how much
            // light the whole of it adds.
            var share: [4]f32 = undefined;
            var light: [4]f32 = undefined;
            for ([_]f32{ 1, 0.8, 0.5, 0.2 }, &share, &light) |amount, *out, *added| {
                var worn = SurfaceWear{ .patch_size = 0.15 };
                switch (kind) {
                    .snow => worn.snow = amount,
                    .dust => worn.dust = amount,
                    .moss => worn.moss = amount,
                }
                try put(&slab, worn);
                const shot = try slab.draw(camera);
                defer shot.deinit();
                out.* = changed(shot, clean, 6);
                added.* = surface_layout.meanLight(shot, true) - without;
            }
            const most = light[0];
            std.debug.print("wear: {t} on the {s}: all of it on {d:.3} of the picture, and of what that changes 0.8 {d:.2}, half {d:.2}, 0.2 {d:.2}\n", .{ kind, side.name, share[0], light[1] / most, light[2] / most, light[3] / most });
            const lies = index == 0 or (index == 1 and kind == .moss);
            if (!lies) {
                for (share) |one| try expect(one == 0);
                continue;
            }
            // The box fills a third of the picture, and all of it has some.
            try expect(share[0] > 0.3);
            try expect(light[1] > most * 0.75 and light[3] < most * 0.3);
            // A wall gets less moss than a floor.
            const half = light[2] / most;
            try expect(half > @as(f32, if (index == 1) 0.1 else 0.38) and half < @as(f32, if (index == 1) 0.4 else 0.62));
        }
    }
}

test "wear: dirt fills the joints first, and what sticks out is rubbed bare first" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("joints", joints);
    try slab.paint("normals", jointNormals);
    const camera = above(metres);
    var right = true;
    // The heights of a surface that is drawn flat, those its normal map makes,
    // and the heights of one with depth.
    for ([_]enum { heights, normals, deep }{ .heights, .normals, .deep }) |from| {
        var look = gray;
        switch (from) {
            .heights => look.setHeightTexture("assets/joints.png"),
            .normals => look.setNormalTexture("assets/normals.png"),
            .deep => {
                look.setHeightTexture("assets/joints.png");
                look.depth = 0.02;
                look.depth_shadow = 0;
            },
        }
        try put(&slab, .{});
        const clean = try slab.shoot(look, camera);
        defer clean.deinit();
        // Patches so small that each line crosses many.
        try put(&slab, .{ .dirt = 0.4, .patch_size = 0.2 });
        const dirty = try slab.draw(camera);
        defer dirty.deinit();
        try put(&slab, .{ .edge_wear = 0.6, .edge_color = .{ 0.9, 0.9, 0.9, 1 }, .patch_size = 0.2 });
        const bare = try slab.draw(camera);
        defer bare.deinit();
        // Just past where a joint ends: a thin line.
        var rim: f32 = -1000;
        for ([_]f32{ 0.55, 0.625, 0.7, 0.8 }) |past| for ([_]f32{ -1, 1 }) |way| {
            rim = @max(rim, beside(bare, clean, &camera, way * metres * joint * past));
        };
        const found = [_]f32{
            beside(dirty, clean, &camera, 0),           beside(dirty, clean, &camera, metres / 8.0),
            beside(bare, clean, &camera, 0),            rim,
            beside(bare, clean, &camera, metres / 8.0),
        };
        std.debug.print("wear: with {t}, dirt changes the joints {d:.1} and what is between {d:.1}; rubbing the joints {d:.1}, their edges {d:.1}, what is between {d:.1}\n", .{ from, found[0], found[1], found[2], found[3], found[4] });
        // All of it lies over all of it.
        try put(&slab, .{ .dirt = 1 });
        const full = try slab.draw(camera);
        defer full.deinit();
        right = right and found[0] < -40 and @abs(found[1]) < 6 and found[3] > 10 and @abs(found[2]) < 8 and @abs(found[4]) < 6 and changed(full, clean, 40) > 0.95;
    }
    try expect(right);
}

/// A normal map that bends nowhere.
fn unbent(_: f32, _: f32) Texel {
    return .{ 0.5, 0.5, 1 };
}

test "wear: a height map that is not there tells of no hollow, however large the normal map beside it is" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("unbent", unbent);
    const one = try png_fixture.encodeStored(allocator, 1, 1, &.{ 128, 128, 255, 255 });
    defer allocator.free(one);
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/one.png", .data = one });
    try put(&slab, .{ .dirt = 0.4, .edge_wear = 0.4 });
    const camera = EntityCamera.lookingAt(math.vec3(1.1, 1.5, 1.7), math.vec3(0, 0, 0));

    var look = Material{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9, .depth = 0.1 };
    look.setHeightTexture("assets/missing.png");
    look.setNormalTexture("assets/one.png");
    const small = try slab.shoot(look, camera);
    defer small.deinit();
    look.setNormalTexture("assets/unbent.png");
    const large = try slab.shoot(look, camera);
    defer large.deinit();
    const others = changed(small, large, 2);
    errdefer std.debug.print("wear: {d:.3} of the pixels differ by the size of a flat normal map\n", .{others});
    try std.testing.expectEqual(0, others);
}

test "wear: water darkens what soaks it up, and stands and mirrors on what is level" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const middle = [3]f32{ 0, 0, 0 };
    const place = world_renderer.plane_size;
    // A level floor, and one on a slope of 25 degrees with the sun and the eye
    // turned with it: the water runs off.
    var seen: [2][3][2]f32 = undefined;
    for ([_]f32{ 0, 25 }, &seen) |degrees, *row| {
        const lean = std.math.degreesToRadians(degrees);
        const up = [2]f32{ -@sin(lean), @cos(lean) };
        try slab.world.setComponent(slab.floor, Transform, Transform.ident.withRotation(math.vec3(0, 0, 1), lean).withScaleVec(math.vec3(metres / place, 1, metres / place)));
        try slab.sunFrom(.{ up[0], up[1], 1 });
        // Into the sun's mirror image, and from right over it, where there is
        // none.
        var into = EntityCamera.lookingAt(math.vec3(up[0] * 3, up[1] * 3, -3), math.vec3(0, 0, 0));
        into.up = math.vec3(up[0], up[1], 0);
        var over = EntityCamera.lookingAt(math.vec3(up[0] * 4, up[1] * 4, 0), math.vec3(0, 0, 0));
        over.up = math.vec3(0, 0, -1);
        for ([_]f32{ 0, 0.3, 1 }, row) |wetness, *out| {
            try put(&slab, .{ .wetness = wetness, .patch_size = 0.1 });
            const mirrored = try slab.shoot(gray, into);
            defer mirrored.deinit();
            const plain = try slab.draw(over);
            defer plain.deinit();
            // Down the slope's level lines, over many patches.
            var total: f32 = 0;
            for (0..17) |step| total += plain.at(&over, .{ 0, 0, (@as(f32, @floatFromInt(step)) - 8) * 0.1 });
            out.* = .{ total / 17, mirrored.at(&into, middle) };
        }
        std.debug.print("wear: on a slope of {d} degrees, from over it and in the sun's image: dry {d:.0} {d:.0}, damp {d:.0} {d:.0}, soaked {d:.0} {d:.0}\n", .{ degrees, row[0][0], row[0][1], row[1][0], row[1][1], row[2][0], row[2][1] });
        // A third of it is wet, and then all of it.
        try expect(row[1][0] < row[0][0] - 4 and row[2][0] < row[1][0] - 20);
        try expect(row[0][1] - row[0][0] < 12);
    }
    // Standing water is a mirror; what only wets a slope shines, and is dull
    // beside one.
    try expect(seen[0][2][1] > 250);
    try expect(seen[1][2][1] > seen[1][0][1] and seen[1][2][1] < 245);
}

test "wear: a puddle mirrors the screen on a floor that is dull when it is dry" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.world.setComponent(try slab.world.createNamedEntity("Sky"), components.Environment, .{});
    const eye = try slab.world.createNamedEntity("Camera");
    try slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try slab.world.setComponent(eye, components.PostProcess, .{ .ssr = 1 });
    const box = try slab.world.createNamedEntity("Box");
    try slab.world.setComponent(box, Transform, .{ .position = math.vec3(0, 0.6, -0.8), .scale = math.vec3(1.4, 1, 0.2) });
    var cube = components.MeshRenderer{ .cast_shadows = false };
    cube.setMesh("cube");
    try slab.world.setComponent(box, components.MeshRenderer, cube);
    try slab.world.setComponent(box, Material, .{ .base_color = .{ 0.9, 0.02, 0.02, 1 }, .unlit = true });
    const camera = EntityCamera.lookingAt(math.vec3(0, 0.7, 3.4), math.vec3(0, 0.1, 0));
    const point = [3]f32{ 0, 0, 0.1 };
    try slab.wear(.{ .base_color = .{ 0.1, 0.1, 0.1, 1 }, .roughness = 1 });
    var redness: [2]f32 = undefined;
    for ([_]f32{ 0, 1 }, &redness) |wetness, *red| {
        try put(&slab, .{ .wetness = wetness });
        const shot = try slab.draw(camera);
        defer shot.deinit();
        red.* = shot.rednessAt(&camera, point);
    }
    std.debug.print("wear: a red box in a dry floor {d:.1} redder than blue, in a puddle {d:.1}\n", .{ redness[0], redness[1] });
    try expect(redness[1] > redness[0] + 12);
}

/// Write `assets/mask.png`, whose texel at `u`, `v` is `of(u, v)`, alpha too.
fn paintMask(slab: *Slab, comptime of: fn (u: f32, v: f32) [4]f32) !void {
    const side = 64;
    var rgba: [side * side * 4]u8 = undefined;
    for (0..side * side) |index| {
        const u = (@as(f32, @floatFromInt(index % side)) + 0.5) / side;
        const v = (@as(f32, @floatFromInt(index / side)) + 0.5) / side;
        for (rgba[index * 4 ..][0..4], of(u, v)) |*out, value| out.* = @intFromFloat(@round(value * 255));
    }
    const bytes = try png.encodeRgba(allocator, side, side, &rgba);
    defer allocator.free(bytes);
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/mask.png", .data = bytes });
}

test "wear: a painted mask says where each of it lies, once over the mesh however its maps repeat" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    // A lane a quarter of the floor's width.
    try paintMask(&slab, struct {
        fn of(u: f32, _: f32) [4]f32 {
            var out: [4]f32 = @splat(0);
            const lane: usize = @intFromFloat(@min(u * 4, 3));
            out[lane] = 1;
            return out;
        }
    }.of);
    var look = dark;
    look.uv_scale = .{ 5, 7, 0.3, 0.1 };
    const camera = above(metres);
    try put(&slab, .{});
    const clean = try slab.shoot(look, camera);
    defer clean.deinit();
    const all = [_]struct { worn: SurfaceWear, lane: usize }{
        .{ .worn = .{ .dirt = 1 }, .lane = 0 },
        .{ .worn = .{ .dust = 1 }, .lane = 0 },
        .{ .worn = .{ .moss = 1 }, .lane = 1 },
        .{ .worn = .{ .snow = 1 }, .lane = 1 },
        .{ .worn = .{ .wetness = 1 }, .lane = 2 },
        .{ .worn = .{ .edge_wear = 1, .edge_color = .{ 0.9, 0.9, 0.9, 1 } }, .lane = 3 },
    };
    for (all) |one| {
        var worn = one.worn;
        worn.setMaskTexture("assets/mask.png");
        try put(&slab, worn);
        const shot = try slab.draw(camera);
        defer shot.deinit();
        var lanes: [4]f32 = undefined;
        for (&lanes, 0..) |*lane, index| {
            // All the way down it.
            var total: f32 = 0;
            for (0..17) |step| {
                const point = [3]f32{ ((@as(f32, @floatFromInt(index)) + 0.5) / 4 - 0.5) * metres, 0, (@as(f32, @floatFromInt(step)) - 8) * 0.1 };
                total += @abs(shot.at(&camera, point) - clean.at(&camera, point));
            }
            lane.* = total / 17;
        }
        std.debug.print("wear: lane {d} painted, changes {any}\n", .{ one.lane, lanes });
        for (lanes, 0..) |lane, index| try expect(if (index == one.lane) lane > 5 else lane < 1);
    }
    // One that is not there: nobody knows where it lies, so it does not.
    var lost = SurfaceWear{ .snow = 1 };
    lost.setMaskTexture("assets/nothing.png");
    try put(&slab, lost);
    const without = try slab.draw(camera);
    defer without.deinit();
    try std.testing.expectEqual(@as(u8, 0), without.furthest(clean));
}

test "wear: two things alike but for what is painted on their masks wear each its own" {
    for ([_]kept_tests.Way{ .here, .gpu }) |way| {
        const pair = try kept_tests.Pair.create(way);
        defer pair.destroy();
        const sun = try pair.world.createEntity();
        try pair.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
        try pair.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
        const masks = [2][]const u8{ "assets/snowed.png", "assets/bare.png" };
        for (masks, [_]u8{ 255, 0 }) |path, green| try pair.checker(path, .{ 0, green, 0, 255 }, .{ 0, green, 0, 255 });
        var blocks: [2]@TypeOf(sun) = undefined;
        for (&blocks, [_]f32{ -1.2, 1.2 }) |*block, x| block.* = try pair.mesh("cube", "#402a15", Transform.ident.withScale(2).translate(.{ x, 0, 0, 0 }));
        pair.view = .lookingAt(.{ 0, 5, 3, 1 }, .{ 0, 0, 0, 1 });
        for (0..2) |first| {
            for (blocks, 0..) |block, side| {
                var worn = SurfaceWear{ .snow = 1 };
                worn.setMaskTexture(masks[(side + first) % 2]);
                try pair.world.setComponent(block, SurfaceWear, worn);
            }
            for (0..2) |_| _ = try pair.frame("snow on one of two");
            // How light each half of the picture is.
            var light: [2]f32 = @splat(0);
            for (std.mem.bytesAsSlice([4]u8, pair.last), 0..) |texel, index| {
                const across = index % kept_tests.width;
                light[across / (kept_tests.width / 2)] += @as(f32, @floatFromInt(texel[1])) / (kept_tests.width / 2 * kept_tests.height);
            }
            errdefer std.debug.print("\nwear: with snow on block {d} the halves are {any} light\n", .{ first, light });
            try expect(light[first] > light[1 - first] + 10);
        }
    }
}

/// A floor of 2 x 2 m in the slab's place whose vertices are painted: snow on
/// its left ones and none on its right ones. Its maps repeat twice over it, and
/// it has a morph target that moves it by less than its place can hold: a copy
/// is made for it, and stands where the mesh does.
fn paintedFloor(slab: *Slab) !void {
    const half = metres / 2.0;
    const positions = [_]f32{ -half, 0, -half, half, 0, -half, half, 0, half, -half, 0, half };
    const normals = [_]f32{ 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0 };
    const colors = [_]f32{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0 };
    const layout = [_]f32{ 0, 0, 2, 0, 2, 2, 0, 2 };
    const still = [_]f32{ 1e-12, 0, 0, 1e-12, 0, 0, 1e-12, 0, 0, 1e-12, 0, 0 };
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    for ([_][]const f32{ &positions, &normals, &colors, &layout, &still }) |values| for (values) |value| {
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @bitCast(value), .little);
        try bin.appendSlice(allocator, &word);
    };
    for ([_]u16{ 0, 2, 1, 0, 3, 2 }) |index| {
        var word: [2]u8 = undefined;
        std.mem.writeInt(u16, &word, index, .little);
        try bin.appendSlice(allocator, &word);
    }
    const uri = try fixtures.dataUri(allocator, bin.items);
    defer allocator.free(uri);
    const text = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d},"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":48}},{{"buffer":0,"byteOffset":96,"byteLength":64}},{{"buffer":0,"byteOffset":160,"byteLength":32}},{{"buffer":0,"byteOffset":192,"byteLength":48}},{{"buffer":0,"byteOffset":240,"byteLength":12}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3","min":[-1,0,-1],"max":[1,0,1]}},{{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":2,"componentType":5126,"count":4,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC2"}},{{"bufferView":4,"componentType":5126,"count":4,"type":"VEC3","min":[0,0,0],"max":[0,0,0]}},{{"bufferView":5,"componentType":5123,"count":6,"type":"SCALAR"}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"COLOR_0":2,"TEXCOORD_0":3}},"targets":[{{"POSITION":4}}],"indices":5}}]}}],
        \\"nodes":[{{"mesh":0}}],"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ bin.items.len, uri });
    defer allocator.free(text);
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/floor.gltf", .data = text });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/floor.gltf");
    try slab.world.setComponent(slab.floor, components.MeshRenderer, mesh);
    try slab.world.setComponent(slab.floor, Transform, .{});
}

test "wear: a mesh's own colours are the mask when they are asked for, and one without them is whole" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const camera = above(metres);
    const left = [3]f32{ -0.85, 0, 0.1 };
    const right = [3]f32{ 0.95, 0, 0.1 };
    try slab.wear(gray);
    var change: [3][2]f32 = undefined;
    for (&change, 0..) |*out, index| {
        if (index == 1) try paintedFloor(&slab);
        try put(&slab, .{});
        const clean = try slab.draw(camera);
        defer clean.deinit();
        try put(&slab, .{ .snow = 1, .vertex_mask = index < 2 });
        const shot = try slab.draw(camera);
        defer shot.deinit();
        out.* = .{ shot.at(&camera, left) - clean.at(&camera, left), shot.at(&camera, right) - clean.at(&camera, right) };
    }
    std.debug.print("wear: snow by the mesh's colours, left and right: without colours {any}, with {any}, not asked for {any}\n", .{ change[0], change[1], change[2] });
    try expect(@min(change[0][0], change[0][1]) > 40);
    try expect(change[1][0] > 40 and @abs(change[1][1]) < 2);
    try expect(@min(change[2][0], change[2][1]) > 40);
}

fn low(_: f32, _: f32) Texel {
    return .{ 0, 0, 0 };
}

test "wear: a mesh in a morph keeps what is painted on it, and where its surface ends" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("low", low);
    try paintedFloor(&slab);
    const camera = EntityCamera.lookingAt(math.vec3(3, 3, 0), math.vec3(0, 0, 0));
    // Snow where it is painted, on a surface that ends with the mesh.
    var deep = gray;
    deep.depth = 0.1;
    deep.depth_cut = true;
    deep.setHeightTexture("assets/low.png");
    try slab.wear(deep);
    try put(&slab, .{ .snow = 1, .vertex_mask = true });
    var shots: [2]Shot = undefined;
    for (&shots, [_]f32{ 0, 1 }, 0..) |*shot, weight, index| {
        errdefer for (shots[0..index]) |done| done.deinit();
        try slab.world.setComponent(slab.floor, components.Morph, .{ .weights = .{ weight, 0, 0, 0 } });
        shot.* = try slab.draw(camera);
        try std.testing.expectEqual(index, slab.renderer.morph_buffers.count());
    }
    defer for (shots) |shot| shot.deinit();
    const snowed = [3]f32{ -0.6, 0, 0.3 };
    const bare = [3]f32{ 0.9, 0, 0.3 };
    std.debug.print("wear: where it is painted {d:.1}, where not {d:.1}; in a morph {d:.1} and {d:.1}\n", .{ shots[0].at(&camera, snowed), shots[0].at(&camera, bare), shots[1].at(&camera, snowed), shots[1].at(&camera, bare) });
    try expect(shots[0].at(&camera, snowed) > shots[0].at(&camera, bare) + 30);
    try std.testing.expectEqual(@as(u8, 0), shots[1].furthest(shots[0]));
}

test "wear: what a parent without a mesh wears is on every mesh under it, but for one with its own" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const camera = above(metres);
    const clean = try slab.shoot(gray, camera);
    defer clean.deinit();
    const street = try slab.world.createNamedEntity("Street");
    const house = try slab.world.createNamedEntity("House");
    try slab.world.setParent(house, street);
    try slab.world.setParent(slab.floor, house);
    try slab.world.setComponent(street, SurfaceWear, .{ .snow = 1 });
    const snowed = try slab.draw(camera);
    defer snowed.deinit();
    try expect(mean(snowed) > mean(clean) + 40);
    // Nearer ones first.
    try slab.world.setComponent(house, SurfaceWear, .{ .dirt = 1 });
    const dirty = try slab.draw(camera);
    defer dirty.deinit();
    try expect(mean(dirty) < mean(clean) - 20);
    // Its own, even if that is none at all.
    try put(&slab, .{});
    const kept = try slab.draw(camera);
    defer kept.deinit();
    try std.testing.expectEqual(@as(u8, 0), kept.furthest(clean));
    // A thing with a mesh wears it itself.
    slab.world.removeComponent(slab.floor, SurfaceWear);
    slab.world.removeComponent(house, SurfaceWear);
    try slab.world.setComponent(street, Transform, Transform.ident.translate(math.vec3(50, 0, 0)));
    try slab.world.setComponent(slab.floor, Transform, slab.world.getComponent(slab.floor, Transform).?.translate(math.vec3(-50, 0, 0)));
    var cube = components.MeshRenderer{};
    cube.setMesh("cube");
    try slab.world.setComponent(street, components.MeshRenderer, cube);
    const alone = try slab.draw(camera);
    defer alone.deinit();
    try expect(@abs(mean(alone) - mean(clean)) < 1);
}

test "wear: ground is snowed on where it is level, whether noise or a height map shapes it, and not where it is steep" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const camera = above(4);
    // Out of the picture.
    try slab.world.setComponent(slab.floor, Transform, Transform.ident.translate(math.vec3(90, 0, 0)));
    // Level, then 8 m up within one of its 4, then level again.
    const samples = try allocator.alloc(u16, 65 * 65);
    for (samples, 0..) |*sample, index| sample.* = @intCast(std.math.clamp(@as(i32, @intCast(index % 65)) - 24, 0, 16) * 4095);
    var map = try height_map.HeightMap.init(allocator, 65, samples);
    defer map.deinit();
    const land = try slab.world.createNamedEntity("Land");
    try slab.world.setComponent(land, Transform, .{});
    try slab.world.setComponent(land, Material, gray);
    for ([_]bool{ false, true }) |mapped| {
        var terrain = components.Terrain{ .size = 4, .resolution = 4, .height = if (mapped) 8 else 0 };
        if (mapped) {
            terrain.setHeightmap("land.r16");
            try slab.world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
        }
        try slab.world.setComponent(land, components.Terrain, terrain);
        slab.world.removeComponent(land, SurfaceWear);
        const bare = try slab.draw(camera);
        defer bare.deinit();
        try slab.world.setComponent(land, SurfaceWear, .{ .snow = 1 });
        const snowy = try slab.draw(camera);
        defer snowy.deinit();
        var brighter: [3]f32 = undefined;
        for (&brighter, [_]f32{ -1.4, 0, 1.4 }) |*out, across| out.* = snowy.at(&camera, .{ across, 0, 0.3 }) - bare.at(&camera, .{ across, 0, 0.3 });
        std.debug.print("wear: snow makes {s} brighter by {d:.1}, {d:.1}, {d:.1}\n", .{ if (mapped) "a step from a height map" else "level ground", brighter[0], brighter[1], brighter[2] });
        try expect(brighter[0] > 40 and brighter[2] > 40);
        try expect(if (mapped) @abs(brighter[1]) < 2 else brighter[1] > 40);
    }
}

test "wear: patches stay where they are in the world, or on the thing when it moves" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const camera = above(metres);
    const from = slab.world.getComponent(slab.floor, Transform).?.*;
    const step = [2]f32{ 0.5, 0.25 };
    const pixels = [2]usize{ step[0] / metres * size, step[1] / metres * size };
    for ([_]bool{ false, true }) |moves| {
        try put(&slab, .{ .snow = 0.5, .patch_size = 0.3, .moves = moves });
        try slab.world.setComponent(slab.floor, Transform, from);
        const before = try slab.shoot(gray, camera);
        defer before.deinit();
        try slab.world.setComponent(slab.floor, Transform, from.translate(math.vec3(step[0], 0, step[1])));
        const after = try slab.draw(camera);
        defer after.deinit();
        // The same pixel, and the one the same point of the floor went to.
        var same: f64 = 0;
        var gone: f64 = 0;
        const last = [2]usize{ size - pixels[0] - 8, size - pixels[1] - 8 };
        for (8..last[1]) |y| for (8..last[0]) |x| {
            same += @abs(before.luma(x + pixels[0], y + pixels[1]) - after.luma(x + pixels[0], y + pixels[1]));
            gone += @abs(before.luma(x, y) - after.luma(x + pixels[0], y + pixels[1]));
        };
        const count: f64 = @floatFromInt((last[0] - 8) * (last[1] - 8));
        std.debug.print("wear: moves {}: a place in the world {d:.2} levels from what it was, a place of the thing {d:.2}\n", .{ moves, same / count, gone / count });
        const stays = if (moves) gone else same;
        const goes = if (moves) same else gone;
        try expect(stays / count < 1.5 and goes / count > 8);
    }
}

test "wear: from far off a surface is as light as its patches are on average" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.world.setComponent(slab.floor, Transform, .{ .scale = math.vec3(60, 1, 60) });
    const Kind = enum { dirt, dust, moss, snow, edge_wear };
    for (std.enums.values(Kind)) |kind| {
        try slab.wear(if (kind == .dirt) gray else dark);
        try put(&slab, .{});
        const clean = try slab.draw(above(12));
        defer clean.deinit();
        const without = surface_layout.meanLight(clean, true);
        for ([_]f32{ 0.3, 0.5, 0.7 }) |amount| {
            var worn = SurfaceWear{ .patch_size = 0.5, .edge_color = .{ 0.9, 0.9, 0.9, 1 } };
            switch (kind) {
                // A flat floor has no edges: it is rubbed bare last.
                .edge_wear => worn.edge_wear = 0.6 + 0.4 * amount,
                inline else => |tag| @field(worn, @tagName(tag)) = amount,
            }
            try put(&slab, worn);
            const near = try slab.draw(above(12));
            defer near.deinit();
            const far = try slab.draw(above(500));
            defer far.deinit();
            const light = [2]f32{ surface_layout.meanLight(near, true) - without, surface_layout.meanLight(far, true) - without };
            try put(&slab, all: {
                var full = worn;
                switch (kind) {
                    inline else => |tag| @field(full, @tagName(tag)) = 1,
                }
                break :all full;
            });
            const covered = try slab.draw(above(12));
            defer covered.deinit();
            const most = surface_layout.meanLight(covered, true) - without;
            std.debug.print("wear: {t} at {d:.2}: of what all of it changes, {d:.2} near and {d:.2} far\n", .{ kind, amount, light[0] / most, light[1] / most });
            try expect(@abs(light[0] - light[1]) < 0.1 * @abs(most));
        }
    }
}

/// Whether the card is through with all it was given, `seconds` from now at the
/// latest: to wait for a picture has no end.
pub fn throughWithin(shared: *headless.HeadlessDevice, seconds: i64) !bool {
    var done: std.atomic.Value(bool) = .init(false);
    _ = wgpu.wgpuQueueOnSubmittedWorkDone(shared.queue, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn through(_: wgpu.WGPUQueueWorkDoneStatus, _: wgpu.WGPUStringView, userdata: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(userdata));
                flag.store(true, .release);
            }
        }.through,
        .userdata1 = @ptrCast(&done),
        .userdata2 = null,
    });
    const io = std.testing.io;
    const began = std.Io.Timestamp.now(io, .awake);
    while (!done.load(.acquire)) {
        if (began.untilNow(io, .awake).toSeconds() >= seconds) return false;
        wgpu.wgpuInstanceProcessEvents(shared.instance);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return true;
}

/// Round stones.
fn stones(u: f32, v: f32) Texel {
    return @splat(0.5 + 0.5 * @sin(u * 5 * std.math.tau) * @sin(v * 5 * std.math.tau));
}

test "wear: a frame of depth, patches, a second scale and wear at once has an end on every card" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("stones", stones);
    try put(&slab, .{ .snow = 0.7 });
    const shared = try headless.sharedDevice();
    var target: world_renderer.ColorTarget = try .create(shared.device, 160, 160);
    defer target.deinit();
    const camera = EntityCamera.lookingAt(math.vec3(1.1, 1.5, 1.7), math.vec3(0, 0, 0));
    // What it is drawn through is made before the frame goes on.
    slab.renderer.readback = true;
    // The two that were seen to have none, on Windows' software renderer.
    for ([_]components.MaterialMapping{ .object, .world }) |mapping| {
        var look = Material{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.9, .depth = 0.1, .far_scale = 4, .tiling = .scattered, .mapping = mapping };
        look.setHeightTexture("assets/stones.png");
        try slab.wear(look);
        try slab.renderer.renderWithSettings(&slab.world, camera.camera(), &target, 0, .{});
        try std.testing.expectEqual(0, slab.renderer.pipeline.builder.lacked);
        // Whatever comes after it in this process would wait for it for good.
        if (!try throughWithin(shared, 120)) std.debug.panic("no end in two minutes: a frame with depth, patches, a second scale and wear, laid out on the {t}", .{mapping});
    }
}

test "wear: only Windows' software renderer draws depth, patches, a second scale and wear at once without the depth" {
    const software = Adapter{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_D3D12 };
    for ([_]wgpu.WGPUAdapterType{ wgpu.WGPUAdapterType_DiscreteGPU, wgpu.WGPUAdapterType_IntegratedGPU, wgpu.WGPUAdapterType_CPU, wgpu.WGPUAdapterType_Unknown }) |kind| {
        for ([_]wgpu.WGPUBackendType{ wgpu.WGPUBackendType_D3D12, wgpu.WGPUBackendType_Vulkan, wgpu.WGPUBackendType_Metal, wgpu.WGPUBackendType_Undefined }) |backend| {
            const same = kind == software.type and backend == software.backend;
            try std.testing.expectEqual(same, surface_pipeline.isDrawnFlat(.full, .{ .type = kind, .backend = backend }));
        }
    }
    const four = [_]surface_pipeline.Part{ .depth, .scatter, .far, .wear };
    try expect(surface_pipeline.isDrawnFlat(.initMany(&four), software));
    for (four) |part| {
        var parts: surface_pipeline.PartSet = .full;
        parts.remove(part);
        try expect(!surface_pipeline.isDrawnFlat(parts, software));
    }

    // And so it is drawn: this process says it is on that one, and on another.
    const here = adapter_class.current();
    defer adapter_class.note(here);
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("stones", stones);
    try put(&slab, .{ .dirt = 0.4, .edge_wear = 0.4 });
    var look = Material{ .roughness = 0.9, .depth = 0.1, .depth_shadow = 0.5, .far_scale = 4, .tiling = .scattered };
    look.setHeightTexture("assets/stones.png");
    const camera = EntityCamera.lookingAt(math.vec3(1.1, 1.5, 1.7), math.vec3(0, 0, 0));
    adapter_class.note(software);
    const there = try slab.shoot(look, camera);
    defer there.deinit();
    if (!here.isWindowsSoftware()) {
        adapter_class.note(here);
        slab.renderer.forgetKept();
        const deep = try slab.shoot(look, camera);
        defer deep.deinit();
        try expect(!std.mem.eql(u8, deep.pixels, there.pixels));
    }
    look.depth = 0;
    const flat = try slab.shoot(look, camera);
    defer flat.deinit();
    try std.testing.expectEqualSlices(u8, flat.pixels, there.pixels);
}

test "wear: what is drawn by other shaders wears nothing" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const camera = above(metres);
    var toon = gray;
    toon.model = .toon;
    var unlit = gray;
    unlit.unlit = true;
    var coated = gray;
    coated.clearcoat = 1;
    for ([_]Material{ toon, unlit, coated }) |look| {
        slab.world.removeComponent(slab.floor, SurfaceWear);
        const before = try slab.shoot(look, camera);
        defer before.deinit();
        try put(&slab, .{ .snow = 1, .dirt = 1 });
        const after = try slab.draw(camera);
        defer after.deinit();
        try std.testing.expectEqualSlices(u8, before.pixels, after.pixels);
    }
}

//! Where what time leaves on a surface lies, drawn (docs/RENDERING.md →
//! "Wear"): on as much of it as the number says, each in places of its own, on
//! the skin of what bends, and still there when the world's origin moves.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const surface_render = @import("surface_render_tests.zig");
const surface_wear = @import("surface_wear_render_tests.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png_fixture = @import("../image/png_fixture.zig");
const floating_origin = @import("../procgen/floating_origin.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const SurfaceWear = components.SurfaceWear;
const Texel = surface_render.Texel;
const above = surface_wear.above;
const gray = surface_wear.gray;
const metres = surface_render.metres;
const size = surface_render.size;

fn put(slab: *Slab, worn: SurfaceWear) !void {
    try slab.world.setComponent(slab.floor, SurfaceWear, worn);
}

/// How far the pixels of two pictures are from each other, on average, of 255.
fn apart(one: Shot, other: Shot) f32 {
    var total: f64 = 0;
    for (one.pixels, other.pixels) |x, y| total += @floatFromInt(@max(x, y) - @min(x, y));
    return @floatCast(total / @as(f64, @floatFromInt(one.pixels.len / 4 * 3)));
}

/// Which pixels are at least half as far from `clean` as `whole` has them.
const Covered = struct {
    there: std.StaticBitSet(size * size),

    fn of(part: Shot, clean: Shot, whole: Shot) Covered {
        var out = Covered{ .there = .empty };
        for (0..size) |y| for (0..size) |x| {
            const now = clean.luma(x, y);
            if (@abs(part.luma(x, y) - now) > @abs(whole.luma(x, y) - now) / 2) out.there.set(y * size + x);
        };
        return out;
    }
};

/// The light a lit pixel shows as `byte`: the picture's encoding and the tone
/// curve (`tonemap.wgsl`) undone.
fn lightOf(byte: usize) f32 {
    const shown = std.math.pow(f32, @as(f32, @floatFromInt(byte)) / 255, 2.2);
    const steep = 2.51 - 2.43 * shown;
    const low = 0.59 * shown - 0.03;
    return (low + @sqrt(low * low + 4 * steep * 0.14 * shown)) / (2 * steep);
}

/// How much of `clean` is covered in `part` when all of it is in `whole`: in
/// light, where a pixel that is half covered is half way between the two.
fn coverOf(part: Shot, clean: Shot, whole: Shot) f32 {
    var light: [256]f32 = undefined;
    for (&light, 0..) |*of, byte| of.* = lightOf(byte);
    var covered: f64 = 0;
    var all: f64 = 0;
    for (part.pixels, clean.pixels, whole.pixels) |now, before, after| {
        covered += @abs(light[now] - light[before]);
        all += @abs(light[after] - light[before]);
    }
    return @floatCast(covered / all);
}

test "wear: the number is the share of a flat floor that is covered" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    // Forty patches a side: so many that their mean is what it is anywhere.
    const across = 2 * metres;
    var flat = slab.world.getComponent(slab.floor, Transform).?.*;
    flat.scale *= math.vec3(2, 1, 2);
    try slab.wear(gray);
    var right = true;
    // Where the noise has its own numbers, and between two of them.
    for ([_]f32{ 0, 0.037 }) |high| {
        try slab.world.setComponent(slab.floor, Transform, flat.translate(math.vec3(0, high, 0)));
        try put(&slab, .{});
        const clean = try slab.draw(above(across));
        defer clean.deinit();
        inline for (.{ "snow", "dirt", "moss" }) |name| {
            var worn = SurfaceWear{ .patch_size = 0.1 };
            @field(worn, name) = 1;
            try put(&slab, worn);
            const whole = try slab.draw(above(across));
            defer whole.deinit();
            for ([_]f32{ 0.1, 0.25, 0.5, 0.75, 0.9 }) |amount| {
                @field(worn, name) = amount;
                try put(&slab, worn);
                const part = try slab.draw(above(across));
                defer part.deinit();
                const share = coverOf(part, clean, whole);
                std.debug.print("wear: at {d} m a number of {d:.2} covers {d:.3} with {s}\n", .{ high, amount, share, name });
                if (@abs(share - amount) > 0.07) right = false;
            }
        }
    }
    try expect(right);
}

/// The floor with half of `name` on it, and where that lies.
fn half(slab: *Slab, clean: Shot, comptime name: []const u8) !struct { shot: Shot, covered: Covered } {
    var worn = SurfaceWear{ .patch_size = 0.1 };
    @field(worn, name) = 1;
    try put(slab, worn);
    const whole = try slab.draw(above(metres));
    defer whole.deinit();
    @field(worn, name) = 0.5;
    try put(slab, worn);
    const shot = try slab.draw(above(metres));
    return .{ .shot = shot, .covered = .of(shot, clean, whole) };
}

test "wear: moss and snow take different places" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const clean = try slab.shoot(gray, above(metres));
    defer clean.deinit();
    const moss = try half(&slab, clean, "moss");
    defer moss.shot.deinit();
    const snow = try half(&slab, clean, "snow");
    defer snow.shot.deinit();
    try put(&slab, .{ .patch_size = 0.1, .moss = 0.5, .snow = 0.5 });
    const both = try slab.draw(above(metres));
    defer both.deinit();
    const shared = @as(f32, @floatFromInt(moss.covered.there.intersectWith(snow.covered.there).count())) / (size * size);
    const seen = surface_wear.changed(both, snow.shot, 10);
    std.debug.print("wear: half of each: both want {d:.2} of the floor, and beside the snow moss is seen on {d:.2} of it\n", .{ shared, seen });
    try expect(shared < 0.1 and seen > 0.3);
}

test "wear: snow hides what is behind glass, and fills no hole in its picture" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const behind = try slab.world.createNamedEntity("Behind");
    const floor = slab.world.getComponent(slab.floor, Transform).?.*;
    try slab.world.setComponent(behind, Transform, floor.translate(math.vec3(0, -0.3, 0)));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("plane");
    try slab.world.setComponent(behind, components.MeshRenderer, mesh);
    // Nothing on the left, a pane on the right.
    const nothing = [4]u8{ 255, 255, 255, 0 };
    const pane_texel: [4]u8 = @splat(255);
    const picture = try png_fixture.encodeStored(allocator, 4, 1, &(nothing ++ nothing ++ pane_texel ++ pane_texel));
    defer allocator.free(picture);
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/pane.png", .data = picture });
    var glass = gray;
    glass.alpha = 0.3;
    glass.setBaseColorTexture("assets/pane.png");
    try slab.wear(glass);

    const camera = above(metres);
    for ([_]f32{ 0, 1 }) |snow| {
        try put(&slab, .{ .snow = snow });
        var seen: [2][2]f32 = undefined;
        for (&seen, [_]f32{ 0, 1 }) |*sides, white| {
            try slab.world.setComponent(behind, components.MaterialComponent, .{ .base_color = .{ white, white, white, 1 }, .unlit = true });
            const shot = try slab.draw(camera);
            defer shot.deinit();
            sides.* = .{ shot.at(&camera, .{ -0.5, 0, 0 }), shot.at(&camera, .{ 0.5, 0, 0 }) };
        }
        const hole = seen[1][0] - seen[0][0];
        const pane = seen[1][1] - seen[0][1];
        std.debug.print("wear: with snow {d}, white behind is {d:.0} brighter than black through the hole, {d:.0} through the pane\n", .{ snow, hole, pane });
        try expect(hole > 200);
        try expect(if (snow == 1) @abs(pane) < 1 else pane > 100);
    }
}

/// How far a bone, or a morph, lifts `liftable`'s sheet.
const lift = 0.4;

/// Make the floor a sheet that the clip `Lift` of its one bone (`skinned`), and
/// a morph, lift straight up: from over it nothing is seen of that. Its file has it
/// `aside` metres along X, and it stands where it would without that.
fn liftable(slab: *Slab, skinned: bool, aside: f32) !void {
    const edge = metres / 2.0;
    var builder = anim_fixtures.Builder{ .allocator = allocator };
    defer builder.deinit();
    const positions = try builder.floats(&.{ aside - edge, 0, -edge, aside + edge, 0, -edge, aside + edge, 0, edge, aside - edge, 0, edge }, "VEC3", 4);
    const normals = try builder.floats(&.{ 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0 }, "VEC3", 4);
    const indices = try builder.unsignedBytes(&.{ 0, 2, 1, 0, 3, 2 }, "SCALAR", 6);
    const raised = try builder.floats(&.{ 0, lift, 0, 0, lift, 0, 0, lift, 0, 0, lift, 0 }, "VEC3", 4);
    const joints = try builder.unsignedBytes(&@as([16]u8, @splat(0)), "VEC4", 4);
    const weights = try builder.floats(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, "VEC4", 4);
    const bind = try builder.floats(&.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }, "MAT4", 1);
    const times = try builder.floats(&.{ 0, 1 }, "SCALAR", 2);
    const heights = try builder.floats(&.{ 0, 0, 0, 0, lift, 0 }, "VEC3", 2);
    var skin: [64]u8 = undefined;
    const bones = if (skinned) try std.fmt.bufPrint(&skin, ",\"JOINTS_0\":{d},\"WEIGHTS_0\":{d}", .{ joints, weights }) else "";
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"meshes":[{{"weights":[0],"primitives":[{{"attributes":{{"POSITION":{d},"NORMAL":{d}{s}}},"indices":{d},"targets":[{{"POSITION":{d}}}]}}]}}],
        \\"skins":[{{"joints":[1],"inverseBindMatrices":{d}}}],
        \\"animations":[{{"name":"Lift","samplers":[{{"input":{d},"output":{d},"interpolation":"LINEAR"}}],"channels":[{{"sampler":0,"target":{{"node":1,"path":"translation"}}}}]}}],
        \\"nodes":[{{"name":"Sheet","mesh":0{s}}},{{"name":"Bone"}}],"scenes":[{{"nodes":[0,1]}}],"scene":0}}
    , .{ builder.bin.items.len, builder.views.items, builder.accessors.items, positions, normals, bones, indices, raised, bind, times, heights, if (skinned) ",\"skin\":0" else "" });
    defer allocator.free(json);
    const bytes = try gltf.encodeGlb(allocator, json, builder.bin.items);
    defer allocator.free(bytes);
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/sheet.glb", .data = bytes });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/sheet.glb");
    try slab.world.setComponent(slab.floor, components.MeshRenderer, mesh);
    try slab.world.setComponent(slab.floor, Transform, .{ .position = math.vec3(0.3 - 0.8 * aside, 0, -0.2), .scale = math.vec3(0.8, 0.8, 0.8) });
}

test "wear: patches that go with a thing lie on it as it is now when its model loads again" {
    // What it wore first, what it wears once the file has it elsewhere, and what one
    // wears that never was the first.
    var shots: [3]Shot = undefined;
    var taken: usize = 0;
    defer for (shots[0..taken]) |shot| shot.deinit();
    for ([_][]const f32{ &.{ 0, 0.7 }, &.{0.7} }) |loads| {
        var slab: Slab = undefined;
        try slab.init();
        defer slab.deinit();
        try put(&slab, .{ .snow = 0.5, .patch_size = 0.3, .moves = true });
        try slab.world.setComponent(slab.floor, components.Morph, .{ .weights = .{ 1, 0, 0, 0 } });
        for (loads) |aside| {
            try liftable(&slab, false, aside);
            slab.renderer.assets.invalidate("assets/sheet.glb");
            shots[taken] = try slab.shoot(gray, above(metres));
            taken += 1;
        }
    }
    std.debug.print("wear: a model loads again: {d:.2} levels from what it was, {d:.2} from one that is new\n", .{ apart(shots[0], shots[1]), apart(shots[1], shots[2]) });
    try expect(apart(shots[0], shots[2]) > 6);
    try expect(apart(shots[1], shots[2]) < 0.5);
}

test "wear: patches that go with a thing stay on its skin when a bone or a morph moves that" {
    for (std.enums.values(enum { bone, morph, both })) |by| {
        var slab: Slab = undefined;
        try slab.init();
        defer slab.deinit();
        try liftable(&slab, by != .morph, 0);
        for ([_]bool{ true, false }) |moves| {
            try put(&slab, .{ .snow = 0.5, .patch_size = 0.3, .moves = moves });
            var shots: [2]Shot = undefined;
            for (&shots, [_]f32{ 0, 1 }, 0..) |*shot, amount, index| {
                errdefer for (shots[0..index]) |done| done.deinit();
                if (by != .morph) {
                    var animator = components.Animator{ .playing = false, .loop = false, .time = amount };
                    animator.setClip("Lift");
                    try slab.world.setComponent(slab.floor, components.Animator, animator);
                }
                if (by != .bone) try slab.world.setComponent(slab.floor, components.Morph, .{ .weights = .{ amount, 0, 0, 0 } });
                shot.* = try slab.shoot(gray, above(metres));
            }
            defer for (shots) |shot| shot.deinit();
            const moved = apart(shots[0], shots[1]);
            std.debug.print("wear: lifted by a {t}, going with it {}: {d:.2} levels from what it was\n", .{ by, moves, moved });
            try expect(if (moves) moved < 0.5 else moved > 6);
        }
    }
}

fn colors(u: f32, v: f32) Texel {
    return .{ 0.55 + 0.35 * @sin(u * std.math.tau), 0.5 + 0.35 * @cos(v * std.math.tau), 0.3 + 0.4 * @abs(u - 0.5) * @abs(v - 0.5) * 4 };
}

fn bumps(u: f32, v: f32) Texel {
    return .{ 0.5 + 0.3 * @sin(u * std.math.tau), 0.5 + 0.3 * @cos(v * std.math.tau), 0.9 };
}

test "wear: patches, and maps laid out in metres, stay where they are when the world's origin moves" {
    // Laid by the mesh nothing moves: that much is the camera's and the numbers'.
    const Kind = enum { mesh, worn, metres, uneven, far, detail, scattered, all };
    var stayed = true;
    for (std.enums.values(Kind)) |kind| {
        var slab: Slab = undefined;
        try slab.init();
        defer slab.deinit();
        try slab.paint("colors", colors);
        try slab.paint("bumps", bumps);
        var look = gray;
        look.setBaseColorTexture("assets/colors.png");
        switch (kind) {
            .mesh => {},
            .worn => try put(&slab, .{ .snow = 0.4, .dirt = 0.4, .moss = 0.4, .patch_size = 0.3 }),
            .metres, .uneven, .far, .detail, .scattered, .all => {
                look.mapping = .world;
                look.uv_scale = .{ 0.7, if (kind == .uneven) 0.45 else 0.7, 0, 0 };
            },
        }
        switch (kind) {
            // A repeat is an eighth of the picture: it shows the larger ones too.
            .far, .all => {
                look.uv_scale = .{ 4.3, 3.9, 0, 0 };
                look.far_scale = 3;
            },
            .detail => look.setDetailNormalTexture("assets/bumps.png"),
            .scattered => look.tiling = .scattered,
            else => {},
        }
        if (kind == .all) {
            look.setDetailNormalTexture("assets/bumps.png");
            look.tiling = .scattered;
        }
        try slab.wear(look);
        const flat = slab.world.getComponent(slab.floor, Transform).?.*;
        const origin = try slab.world.createNamedEntity("Origin");
        // The world's middle, and a place six thousand kilometres from it.
        for ([_][3]i32{ .{ 0, 0, 0 }, .{ 11718, -3, -20001 } }) |start| {
            try slab.world.setComponent(slab.floor, Transform, flat.translate(math.vec3(1100, 0, -1300)));
            try slab.world.setComponent(origin, components.FloatingOrigin, .{ .focus = slab.floor, .origin_x = start[0], .origin_y = start[1], .origin_z = start[2] });
            var shots: [2]Shot = undefined;
            for (&shots, 0..) |*shot, index| {
                errdefer for (shots[0..index]) |done| done.deinit();
                if (index == 1) _ = floating_origin.recentre(&slab.world) orelse return error.TheOriginStayed;
                var eye = above(metres);
                const at = slab.world.getComponent(slab.floor, Transform).?.position;
                eye.pos[0] += at[0];
                eye.pos[2] += at[2];
                shot.* = try slab.draw(eye);
            }
            defer for (shots) |shot| shot.deinit();
            const moved = apart(shots[0], shots[1]);
            std.debug.print("wear: the origin moves from {any} on, {t}: {d:.2} levels from what it was\n", .{ start, kind, moved });
            if (moved > 1) stayed = false;
        }
    }
    try expect(stayed);
}

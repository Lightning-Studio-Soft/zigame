//! Decals that are more than a picture on whatever is there (docs/RENDERING.md
//! → "Decals"), drawn: a lit one is what a sheet of its material would be, lying
//! there; every one lies where the surface under it is seen, and on whom it is
//! for; and one that asks for none of it costs what it did.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const surface_render = @import("surface_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Decal = components.Decal;
const EntityCamera = world_renderer.EntityCamera;
const Material = components.MaterialComponent;
const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const Texel = surface_render.Texel;
const pixelOf = surface_render.pixelOf;
const size = surface_render.size;

/// From right over the floor, its far side at the top.
const overhead = EntityCamera{ .pos = .{ 0, 4, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 0.55, .near = 0.1, .far = 100 };
const oblique = EntityCamera.lookingAt(math.vec3(1.1, 1.3, 1.5), math.vec3(0, 0, 0));
const low = EntityCamera.lookingAt(math.vec3(-0.6, 0.6, 1.7), math.vec3(0, 0, 0));

const Paint = struct {
    /// Soft stripes both ways, no two corners alike.
    fn colors(u: f32, v: f32) Texel {
        return .{ 0.55 + 0.35 * @sin(u * 12), 0.5 + 0.35 * @cos(v * 15), 0.3 + 0.4 * u * v };
    }
    /// Round bumps, three across, as steep as 35 degrees.
    fn bumps(u: f32, v: f32) Texel {
        const across = 0.7 * @sin(u * 3 * std.math.tau) * (0.5 + 0.5 * @cos(v * 3 * std.math.tau));
        const down = 0.7 * @sin(v * 3 * std.math.tau) * (0.5 + 0.5 * @cos(u * 3 * std.math.tau));
        const long = @sqrt(across * across + down * down + 1);
        return .{ (across / long + 1) / 2, (-down / long + 1) / 2, (1 / long + 1) / 2 };
    }
    /// Red how much of the sky it sees, green how rough it is, blue metal.
    fn surface(u: f32, v: f32) Texel {
        return .{ 0.3 + 0.7 * u, 0.25 + 0.7 * v, 0.5 + 0.5 * @sin((u + v) * 7) };
    }
    fn shade(u: f32, v: f32) Texel {
        return @splat(0.2 + 0.8 * @abs(u - v));
    }
    fn glow(u: f32, v: f32) Texel {
        const bright = std.math.clamp(1.5 - std.math.hypot(u - 0.3, v - 0.7) * 10, 0, 1);
        return .{ bright, bright * 0.6, 0 };
    }
    /// A groove down the middle of the picture, a fifth of it wide, its sides
    /// 0.6 steep: down to its middle and up again.
    fn groove(u: f32, _: f32) Texel {
        const from = u - 0.5;
        const slope: f32 = if (@abs(from) < 0.1) std.math.copysign(@as(f32, 0.6), from) else 0;
        const long = @sqrt(slope * slope + 1);
        return .{ (-slope / long + 1) / 2, 0.5, (1 / long + 1) / 2 };
    }
    fn black(_: f32, _: f32) Texel {
        return @splat(0);
    }
    /// The same all over, and a stone of the picture's colour in it.
    fn low(u: f32, v: f32) Texel {
        return @splat(if (std.math.hypot(u - 0.5, v - 0.5) < 0.12) 1 else 0);
    }
};

fn put(slab: *Slab, name: []const u8, place: Transform, decal: Decal, look: ?Material) !Entity {
    const entity = try slab.world.createNamedEntity(name);
    try slab.world.setComponent(entity, Transform, place);
    try slab.world.setComponent(entity, Decal, decal);
    if (look) |material| try slab.world.setComponent(entity, Material, material);
    return entity;
}

/// A cube `wide` metres a side.
fn cube(slab: *Slab, name: []const u8, wide: f32, at: math.Vec) !Entity {
    const entity = try slab.world.createNamedEntity(name);
    try slab.world.setComponent(entity, Transform, Transform.ident.withScale(wide).translate(at));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    mesh.setMaterial("#ffffff");
    try slab.world.setComponent(entity, components.MeshRenderer, mesh);
    try slab.world.setComponent(entity, Material, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    return entity;
}

/// The floor as light as its `Material` says.
fn bareFloor(slab: *Slab, look: Material) !void {
    var mesh = components.MeshRenderer{};
    mesh.setMesh("plane");
    mesh.setMaterial("#ffffff");
    try slab.world.setComponent(slab.floor, components.MeshRenderer, mesh);
    try slab.wear(look);
}

const Apart = struct {
    /// Of 255, over every channel of every point.
    mean: f32,
    worst: f32,
    /// Points more than 6 off.
    off: usize,
};

/// Points each way that `apart` compares.
const points = 200;

/// How far two pictures of `camera`'s are from each other where they show what
/// lies within `reach` metres of the middle of the floor, at `height`.
fn apart(one: Shot, other: Shot, camera: *const EntityCamera, reach: f32, height: f32) Apart {
    var out = Apart{ .mean = 0, .worst = 0, .off = 0 };
    for (0..points) |row| for (0..points) |column| {
        const at = pixelOf(camera, .{ side(column) * reach, height, side(row) * reach });
        const index = (@as(usize, @intFromFloat(at[1])) * size + @as(usize, @intFromFloat(at[0]))) * 4;
        var most: f32 = 0;
        for (one.pixels[index..][0..3], other.pixels[index..][0..3]) |x, y| {
            const away: f32 = @floatFromInt(@max(x, y) - @min(x, y));
            out.mean += away / (3 * points * points);
            most = @max(most, away);
        }
        out.worst = @max(out.worst, most);
        if (most > 6) out.off += 1;
    };
    return out;
}

fn side(index: usize) f32 {
    return (@as(f32, @floatFromInt(index)) + 0.5) / points * 2 - 1;
}

/// A metre of paper right over the floor, for `offTheSheet`.
fn sheetOver(slab: *Slab) !Entity {
    const sheet = try slab.world.createNamedEntity("Sheet");
    const scale = 1.0 / world_renderer.plane_size;
    try slab.world.setComponent(sheet, Transform, .{ .position = math.vec3(0, 0.0004, 0), .scale = math.vec3(scale, 1, scale) });
    return sheet;
}

/// How far what `camera` sees of `decal` is from what it sees with `sheet` lying
/// there instead, in `look`.
fn offTheSheet(slab: *Slab, decal: Entity, sheet: Entity, look: Material, camera: EntityCamera) !Apart {
    // The plane's picture has v against z, a decal's goes with it.
    var turned = look;
    turned.uv_scale[1] = -look.uv_scale[1];
    turned.uv_offset[1] = look.uv_offset[1] + look.uv_scale[1];
    try slab.world.setComponent(sheet, Material, turned);
    var flat = components.MeshRenderer{ .cast_shadows = false, .receive_decals = false };
    flat.setMesh("plane");
    flat.setMaterial("#ffffff");
    slab.world.getComponentMut(decal, Decal).?.color[3] = 0;
    try slab.world.setComponent(sheet, components.MeshRenderer, flat);
    // Both with maps of their own: what the lamps' were for the last
    // picture has a hand in how large they are.
    slab.renderer.shadow_maps.forget();
    const paper = try slab.draw(camera);
    defer paper.deinit();
    slab.world.getComponentMut(decal, Decal).?.color[3] = 1;
    slab.world.removeComponent(sheet, components.MeshRenderer);
    slab.renderer.shadow_maps.forget();
    const marked = try slab.draw(camera);
    defer marked.deinit();
    return apart(marked, paper, &camera, 0.46, 0);
}

test "lit decal: it is what a sheet of its material would be, lying there, in every light" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("colors", Paint.colors);
    try slab.paint("bumps", Paint.bumps);
    try slab.paint("surface", Paint.surface);
    try slab.paint("shade", Paint.shade);
    try slab.paint("glow", Paint.glow);
    var look = Material{ .base_color = .{ 0.9, 0.7, 0.8, 1 }, .roughness = 1, .metallic = 1, .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 0.8 };
    look.setBaseColorTexture("assets/colors.png");
    look.setNormalTexture("assets/bumps.png");
    look.setMetallicRoughnessTexture("assets/surface.png");
    look.setOcclusionTexture("assets/surface.png");
    look.setEmissiveTexture("assets/glow.png");
    try bareFloor(&slab, .{ .base_color = .{ 0.2, 0.25, 0.2, 1 }, .roughness = 0.9 });
    // Its shadow lies across both.
    _ = try cube(&slab, "Post", 0.16, math.vec3(0.25, 0.5, 0.3));

    const decal = try put(&slab, "Decal", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .lit = true }, look);
    const sheet = try sheetOver(&slab);

    const Setting = enum { sun, lamp, own_shade, sky, probe, atlas, air, graded };
    // Each with all that was there before it.
    for (std.enums.values(Setting)) |setting| {
        switch (setting) {
            .sun => {},
            .lamp => {
                const lamp = try slab.world.createNamedEntity("Lamp");
                try slab.world.setComponent(lamp, Transform, .{ .position = math.vec3(-0.5, 0.6, 0.2) });
                try slab.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .range = 3, .intensity = 2, .color = .{ 0.4, 0.6, 1, 1 }, .cast_shadows = true });
            },
            .own_shade => {
                look.setOcclusionTexture("assets/shade.png");
                try slab.world.setComponent(decal, Material, look);
            },
            .sky => {
                const air = try slab.world.createNamedEntity("Air");
                try slab.world.setComponent(air, components.Environment, .{ .fog = .linear, .fog_start = 0, .fog_end = 9 });
            },
            .probe => {
                const wall = try cube(&slab, "Wall", 1.5, math.vec3(-1.9, 0.75, 0));
                try slab.world.setComponent(wall, Material, .{ .base_color = .{ 1, 0.1, 0.05, 1 }, .unlit = true });
                const probe = try slab.world.createNamedEntity("Probe");
                try slab.world.setComponent(probe, Transform, .{ .position = math.vec3(0, 0.5, 0) });
                try slab.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 2.2, 2.2, 2.2, 0 }, .resolution = 64 });
            },
            .atlas, .air => {
                const weather = slab.world.getComponentMut(slab.world.entitiesWith(components.Environment)[0], components.Environment).?;
                if (setting == .atlas) weather.shadow_lights = 8;
                if (setting == .air) weather.air = true;
                weather.air_density = 0.1;
            },
            .graded => {
                const eye = try slab.world.createNamedEntity("Camera");
                try slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
                try slab.world.setComponent(eye, components.PostProcess, .{});
            },
        }
        for ([_]EntityCamera{ overhead, oblique, low }, [_][]const u8{ "overhead", "oblique", "low" }) |camera, view| {
            const off = try offTheSheet(&slab, decal, sheet, look, camera);
            std.debug.print("lit decal: {t}, {s}: {d:.2} levels from the sheet, at most {d:.0}, {d} of {d} points more than 6\n", .{ setting, view, off.mean, off.worst, off.off, points * points });
            try expect(off.mean < 0.8 and off.off < points * points / 400);
        }
    }
}

test "lit decal: paint of the surface's own colour and roughness cannot be told from it, bumps and all" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("bumps", Paint.bumps);
    try slab.sunAt(35);
    const air = try slab.world.createNamedEntity("Air");
    try slab.world.setComponent(air, components.Environment, .{});
    var stone = Material{ .base_color = .{ 0.5, 0.4, 0.3, 1 }, .roughness = 0.35 };
    stone.setNormalTexture("assets/bumps.png");
    try bareFloor(&slab, stone);
    for ([_]EntityCamera{ overhead, low }) |camera| {
        const bare = try slab.draw(camera);
        defer bare.deinit();
        const paint = try put(&slab, "Paint", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .color = stone.base_color, .lit = true }, .{ .roughness = stone.roughness });
        const marked = try slab.draw(camera);
        defer marked.deinit();
        const same = apart(marked, bare, &camera, 0.46, 0);
        // Unlit, it is one colour.
        slab.world.getComponentMut(paint, Decal).?.lit = false;
        const poster = try slab.draw(camera);
        defer poster.deinit();
        const other = apart(poster, bare, &camera, 0.46, 0);
        std.debug.print("lit decal: paint is {d:.2} levels from the bumps it lies on, at most {d:.0}; unlit {d:.2}\n", .{ same.mean, same.worst, other.mean });
        try expect(same.mean < 0.8 and same.off < points * points / 400);
        try expect(other.mean > 10);
        slab.world.destroyEntity(paint);
    }
}

test "decal: on a surface with depth it lies where that is seen, and not on the mesh over it" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("colors", Paint.colors);
    try slab.paint("black", Paint.black);
    const depth = 0.2;
    const plain = Material{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 0.9 };
    var deep = plain;
    deep.setHeightTexture("assets/black.png");
    deep.depth = depth;
    // From over the mesh down past what is seen of it.
    var picture = Decal{ .size = .{ 1, 0.6, 1, 0 } };
    picture.setTexture("assets/colors.png");
    const decal = try put(&slab, "Decal", Transform.ident.translate(math.vec3(0, -0.15, 0)), picture, .{ .roughness = 0.9 });
    const level = slab.world.getComponent(slab.floor, Transform).?.*;
    for ([_]bool{ false, true }) |lit| for ([_]EntityCamera{ overhead, oblique }) |camera| {
        slab.world.getComponentMut(decal, Decal).?.lit = lit;
        // A floor that is really that low, and one that only shows so.
        try bareFloor(&slab, plain);
        try slab.world.setComponent(slab.floor, Transform, level.translate(math.vec3(0, -depth, 0)));
        const real = try slab.draw(camera);
        defer real.deinit();
        try slab.world.setComponent(slab.floor, Transform, level);
        const on_top = try slab.draw(camera);
        defer on_top.deinit();
        try slab.wear(deep);
        const shown = try slab.draw(camera);
        defer shown.deinit();
        const off = apart(shown, real, &camera, 0.44, -depth);
        const mesh = apart(on_top, real, &camera, 0.44, -depth);
        std.debug.print("decal: 20 cm under the mesh, lit {}: {d:.2} levels from one on a floor there, at most {d:.0}; on the mesh {d:.2}\n", .{ lit, off.mean, off.worst, mesh.mean });
        try expect(off.mean < 1.2 and off.off < points * points / 100);
        try expect(mesh.mean > 3 and mesh.off > points * points / 5);
    };
}

/// How much redder than blue a point got.
fn redder(now: Shot, before: Shot, point: [3]f32) f32 {
    return now.rednessAt(&overhead, point) - before.rednessAt(&overhead, point);
}

test "decal: one for its parent lies on it and on what hangs under it, and on nothing else in its box" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    const cart = try cube(&slab, "Cart", 0.4, math.vec3(-0.5, 0.2, 0));
    const wheel = try cube(&slab, "Wheel", 0.5, math.vec3(1.2, 0, 0));
    try slab.world.setParent(wheel, cart);
    const stranger = try cube(&slab, "Stranger", 0.3, math.vec3(0.5, 0.15, 0));
    // The middle of each one's top, and the floor between them.
    const on_cart = [3]f32{ -0.5, 0.4, 0 };
    const on_wheel = [3]f32{ -0.02, 0.3, 0 };
    const on_stranger = [3]f32{ 0.5, 0.3, 0 };
    const on_floor = [3]f32{ 0.2, 0, 0.5 };
    const clean = try slab.draw(overhead);
    defer clean.deinit();

    // 2.4 metres each way round the cart: everything is in it.
    const red = try put(&slab, "Red", .ident, .{ .size = .{ 6, 6, 6, 0 }, .color = .{ 1, 0, 0, 1 }, .normal_fade = 0 }, null);
    try slab.world.setParent(red, cart);
    for ([_]bool{ false, true }) |lit| {
        const mark = slab.world.getComponentMut(red, Decal).?;
        mark.lit = lit;
        mark.only_parent = false;
        const all = try slab.draw(overhead);
        defer all.deinit();
        for ([_][3]f32{ on_cart, on_wheel, on_stranger, on_floor }) |point| try expect(redder(all, clean, point) > 90);

        mark.only_parent = true;
        const own = try slab.draw(overhead);
        defer own.deinit();
        std.debug.print("decal: for its parent alone, lit {}: {d:.0} redder on it, {d:.0} on what hangs under it, {d:.0} on another, {d:.0} on the floor\n", .{ lit, redder(own, clean, on_cart), redder(own, clean, on_wheel), redder(own, clean, on_stranger), redder(own, clean, on_floor) });
        try expect(redder(own, clean, on_cart) > 90 and redder(own, clean, on_wheel) > 90);
        try expect(@abs(redder(own, clean, on_stranger)) < 1 and @abs(redder(own, clean, on_floor)) < 1);

        // What hangs under it has one of its own, over the other.
        const blue = try put(&slab, "Blue", .ident, .{ .size = .{ 9, 9, 9, 0 }, .color = .{ 0, 0, 1, 1 }, .normal_fade = 0, .lit = lit, .only_parent = true, .order = 1 }, null);
        try slab.world.setParent(blue, wheel);
        const both = try slab.draw(overhead);
        defer both.deinit();
        try expect(redder(both, clean, on_cart) > 90 and redder(both, clean, on_wheel) < -90);
        try expect(@abs(redder(both, clean, on_stranger)) < 1 and @abs(redder(both, clean, on_floor)) < 1);
        // Nothing of that one is seen: the first is still on both.
        slab.world.getComponentMut(blue, Decal).?.color[3] = 0;
        const under = try slab.draw(overhead);
        defer under.deinit();
        try expect(redder(under, clean, on_cart) > 90 and redder(under, clean, on_wheel) > 90);
        slab.world.destroyEntity(blue);

        // It goes where the cart goes.
        try slab.world.setComponent(cart, Transform, Transform.ident.withScale(0.4).translate(math.vec3(-0.5, 0.2, 0.55)));
        const gone = try slab.draw(overhead);
        defer gone.deinit();
        try expect(redder(gone, clean, .{ -0.5, 0.4, 0.55 }) > 90 and @abs(gone.rednessAt(&overhead, .{ -0.5, 0, 0 })) < 1);
        try slab.world.setComponent(cart, Transform, Transform.ident.withScale(0.4).translate(math.vec3(-0.5, 0.2, 0)));

        // One that takes no decals has none, whoever it is for.
        mark.only_parent = false;
        slab.world.getComponentMut(stranger, components.MeshRenderer).?.receive_decals = false;
        const spared = try slab.draw(overhead);
        defer spared.deinit();
        try expect(@abs(redder(spared, clean, on_stranger)) < 1);
        try expect(redder(spared, clean, on_cart) > 90 and redder(spared, clean, on_floor) > 90);
        slab.world.getComponentMut(stranger, components.MeshRenderer).?.receive_decals = true;
    }
}

test "decal: one for its parent lies on the nearest thing over it that has a mesh" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    const arm = try cube(&slab, "Arm", 0.4, math.vec3(-0.5, 0.2, 0));
    const lamp = try cube(&slab, "Lamp", 0.3, math.vec3(0.5, 0.15, 0));
    const on_arm = [3]f32{ -0.5, 0.4, 0 };
    const on_lamp = [3]f32{ 0.5, 0.3, 0 };
    const on_floor = [3]f32{ 0, 0, 0.5 };
    const clean = try slab.draw(overhead);
    defer clean.deinit();

    // A badge on a holder on a holder on the arm; neither has a mesh.
    const outer = try slab.world.createNamedEntity("Outer");
    const inner = try slab.world.createNamedEntity("Inner");
    try slab.world.setComponent(outer, Transform, .ident);
    try slab.world.setComponent(inner, Transform, .ident);
    try slab.world.setParent(outer, arm);
    try slab.world.setParent(inner, outer);
    const badge = try put(&slab, "Badge", .ident, .{ .size = .{ 6, 6, 6, 0 }, .color = .{ 1, 0, 0, 1 }, .normal_fade = 0, .only_parent = true }, null);
    try slab.world.setParent(badge, inner);
    const held = try slab.draw(overhead);
    defer held.deinit();
    std.debug.print("decal: under a holder on the arm: {d:.0} redder on that, {d:.0} on the lamp, {d:.0} on the floor\n", .{ redder(held, clean, on_arm), redder(held, clean, on_lamp), redder(held, clean, on_floor) });
    try expect(redder(held, clean, on_arm) > 90);
    try expect(@abs(redder(held, clean, on_lamp)) < 1 and @abs(redder(held, clean, on_floor)) < 1);

    // A holder with meshes under it is what it lies on, both of them.
    const pair = try slab.world.createNamedEntity("Pair");
    try slab.world.setComponent(pair, Transform, .ident);
    try slab.world.setParent(arm, pair);
    try slab.world.setParent(lamp, pair);
    try slab.world.setParent(badge, pair);
    try slab.world.setComponent(badge, Transform, .{ .scale = math.vec3(1, 1, 1) });
    const shared = try slab.draw(overhead);
    defer shared.deinit();
    try expect(redder(shared, clean, on_arm) > 90 and redder(shared, clean, on_lamp) > 90);
    try expect(@abs(redder(shared, clean, on_floor)) < 1);
}

test "decal: a mesh that takes none has none with a shader of the game's own either" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/own.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> {\n    return vec4<f32>(pbr_lighting(in).rgb, in.alpha);\n}\n" });
    slab.renderer.assets.clear();
    const crate = try cube(&slab, "Crate", 0.4, math.vec3(0.3, 0.2, 0));
    slab.world.getComponentMut(crate, Material).?.setShader("assets/own.wgsl");
    const on_crate = [3]f32{ 0.3, 0.4, 0 };
    const clean = try slab.draw(overhead);
    defer clean.deinit();
    _ = try put(&slab, "Red", .ident, .{ .size = .{ 2, 2, 2, 0 }, .color = .{ 1, 0, 0, 1 }, .normal_fade = 0 }, null);
    for ([_]bool{ true, false }) |takes| {
        slab.world.getComponentMut(crate, components.MeshRenderer).?.receive_decals = takes;
        const marked = try slab.draw(overhead);
        defer marked.deinit();
        std.debug.print("decal: a crate with a shader of its own, taking them {}, is {d:.0} redder under one\n", .{ takes, redder(marked, clean, on_crate) });
        try expect(if (takes) redder(marked, clean, on_crate) > 90 else @abs(redder(marked, clean, on_crate)) < 1);
        try expect(redder(marked, clean, .{ -0.5, 0, 0.5 }) > 90);
    }
}

test "decal: a mesh lies in shadow however many others have decals of their own" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    // A roof over the camera: all that is seen is in its shadow.
    const roof = try cube(&slab, "Roof", 1, math.vec3(0, 7, 0));
    try slab.world.setComponent(roof, Transform, .{ .position = math.vec3(0, 7, 0), .scale = math.vec3(40, 0.2, 40) });
    const mark = Decal{ .size = .{ 0.02, 0.02, 0.02, 0 }, .color = .{ 1, 0, 0, 1 }, .only_parent = true };
    // 510 owners get the numbers 2 to 511, the one after them 512.
    for (0..510) |index| {
        const at = math.vec3(-0.9 + 0.036 * @as(f32, @floatFromInt(index % 51)), 0.01, -0.9 + 0.05 * @as(f32, @floatFromInt(index / 51)));
        const one = try cube(&slab, "One", 0.02, at);
        try slab.world.setParent(try put(&slab, "Mark", .ident, mark, null), one);
    }
    const last = try cube(&slab, "Last", 0.4, math.vec3(0.3, 0.2, 0.5));
    const on_last = [3]f32{ 0.4, 0.4, 0.6 };
    const clean = try slab.draw(overhead);
    defer clean.deinit();
    try slab.world.setParent(try put(&slab, "Mark", .ident, mark, null), last);
    const marked = try slab.draw(overhead);
    defer marked.deinit();
    std.debug.print("decal: a crate in a roof's shadow reads {d:.0}, and {d:.0} once it is the 511th with a decal of its own\n", .{ clean.at(&overhead, on_last), marked.at(&overhead, on_last) });
    try expect(@abs(clean.at(&overhead, on_last) - marked.at(&overhead, on_last)) < 2);
}

test "decal: it fades out over the last fifth of its distance and is gone past it" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    const bare = try slab.draw(overhead);
    defer bare.deinit();
    const mark = try put(&slab, "Mark", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .color = .{ 1, 0, 0, 1 } }, null);
    const whole = try slab.draw(overhead);
    defer whole.deinit();
    const all = redder(whole, bare, .{ 0, 0, 0 });
    // The camera is 4 metres off.
    for ([_]f32{ 6, 5, 4.4444, 4 }, [_]f32{ 1, 1, 0.5, 0 }) |distance, share| {
        slab.world.getComponentMut(mark, Decal).?.fade_distance = distance;
        const shot = try slab.draw(overhead);
        defer shot.deinit();
        try std.testing.expectApproxEqAbs(share * all, redder(shot, bare, .{ 0, 0, 0 }), 2);
        try std.testing.expectEqual(share > 0, slab.renderer.decal_instances.items.len == 1);
    }
}

test "lit decal: a tint with bumps darkens one side of a groove and lightens the other, in the surface's own colour" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("groove", Paint.groove);
    // From the right, 50 degrees up.
    try slab.sunFrom(.{ 0.8391, 1, 0 });
    try bareFloor(&slab, .{ .base_color = .{ 0.5, 0.25, 0.1, 1 }, .roughness = 0.9 });
    const bare = try slab.draw(overhead);
    defer bare.deinit();
    var bumps = Material{};
    bumps.setNormalTexture("assets/groove.png");
    _ = try put(&slab, "Groove", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .blend = .multiply, .lit = true }, bumps);
    const marked = try slab.draw(overhead);
    defer marked.deinit();
    const left = [3]f32{ -0.05, 0, 0.1 };
    const right = [3]f32{ 0.05, 0, 0.1 };
    const beside = [3]f32{ 0.3, 0, 0.1 };
    std.debug.print("lit decal: a groove is {d:.1} on the left, {d:.1} on the right, {d:.1} beside it, on {d:.1}\n", .{ marked.at(&overhead, left), marked.at(&overhead, right), marked.at(&overhead, beside), bare.at(&overhead, beside) });
    // Its left side looks at the sun.
    try expect(marked.at(&overhead, left) > bare.at(&overhead, left) + 10);
    try expect(marked.at(&overhead, right) < bare.at(&overhead, right) - 20);
    try expect(@abs(marked.at(&overhead, beside) - bare.at(&overhead, beside)) <= 1);
    // The same hue: linear light in the same proportions.
    for ([_][3]f32{ left, right }) |point| {
        const was = linearAt(bare, point);
        const is = linearAt(marked, point);
        try std.testing.expectApproxEqRel(was[0] / was[1], is[0] / is[1], 0.08);
    }
}

test "lit decal: a white tint without bumps or roughness leaves a smooth floor and its highlight as they were" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("bumps", Paint.bumps);
    // The sun's image is in the middle of the floor.
    try slab.sunFrom(.{ 0, 1, 0 });
    var floor = Material{ .base_color = .{ 0.3, 0.3, 0.3, 1 }, .roughness = 0.25 };
    floor.setNormalTexture("assets/bumps.png");
    try bareFloor(&slab, floor);
    const bare = try slab.draw(overhead);
    defer bare.deinit();
    const film = try put(&slab, "Film", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .blend = .multiply, .lit = true }, .{ .roughness = 0.9 });
    const marked = try slab.draw(overhead);
    defer marked.deinit();
    const same = apart(marked, bare, &overhead, 0.46, 0);
    try expect(same.worst <= 2);
    // Made rough by a map, it dulls the highlight.
    try slab.paint("shade", Paint.shade);
    var rough = Material{ .roughness = 1 };
    rough.setMetallicRoughnessTexture("assets/shade.png");
    try slab.world.setComponent(film, Material, rough);
    const dulled = try slab.draw(overhead);
    defer dulled.deinit();
    const other = apart(dulled, bare, &overhead, 0.46, 0);
    std.debug.print("lit decal: a white tint is {d:.0} levels from the floor at most, one with a roughness map {d:.2} on average\n", .{ same.worst, other.mean });
    try expect(other.mean > 3);
}

test "lit decal: turned away from it, the sides of what stands in it stay clean" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    _ = try cube(&slab, "Crate", 0.4, math.vec3(0, 0.2, 0));
    const bare = try slab.draw(low);
    defer bare.deinit();
    const mark = try put(&slab, "Mark", Transform.ident.translate(math.vec3(0, 0.2, 0)), .{ .size = .{ 1.2, 0.6, 1.2, 0 }, .color = .{ 1, 0, 0, 1 }, .lit = true, .normal_fade = 0 }, null);
    const over_top = [3]f32{ 0, 0.4, 0 };
    const on_side = [3]f32{ 0, 0.2, 0.2 };
    for ([_]f32{ 0, 1 }) |fade| {
        slab.world.getComponentMut(mark, Decal).?.normal_fade = fade;
        const shot = try slab.draw(low);
        defer shot.deinit();
        try expect(shot.rednessAt(&low, over_top) - bare.rednessAt(&low, over_top) > 60);
        const side_of_it = shot.rednessAt(&low, on_side) - bare.rednessAt(&low, on_side);
        try expect(if (fade == 0) side_of_it > 60 else @abs(side_of_it) < 1);
    }
}

/// What the picture's encoding stands for at a point: red and green, before the
/// tone curve is undone, which both went through.
fn linearAt(shot: Shot, point: [3]f32) [2]f32 {
    const at = pixelOf(&overhead, point);
    const index = (@as(usize, @intFromFloat(at[1])) * size + @as(usize, @intFromFloat(at[0]))) * 4;
    var out: [2]f32 = undefined;
    for (&out, shot.pixels[index..][0..2]) |*value, byte| value.* = std.math.pow(f32, @as(f32, @floatFromInt(byte)) / 255, 2.2);
    return out;
}

test "lit decal: it is dark where no light falls, but for what glows, and an unlit one is as bright as by day" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("glow", Paint.glow);
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    // Off, and not gone: a scene with no light at all is given a sun.
    slab.world.getComponentMut(slab.sun, components.LightComponent).?.intensity = 0;
    const night = try slab.world.createNamedEntity("Night");
    try slab.world.setComponent(night, components.Environment, .{ .sky_intensity = 0, .ambient_intensity = 0, .reflection_intensity = 0 });
    var arrow = Material{ .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 3 };
    arrow.setEmissiveTexture("assets/glow.png");
    const mark = try put(&slab, "Mark", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .color = .{ 0.9, 0.9, 0.9, 1 }, .lit = true }, arrow);
    const lit = try slab.draw(overhead);
    defer lit.deinit();
    // The glow is at u 0.3, v 0.7 of the picture.
    const bright = [3]f32{ -0.2, 0, 0.2 };
    const dull = [3]f32{ 0.3, 0, -0.3 };
    std.debug.print("lit decal: at night {d:.1} where it glows, {d:.1} beside\n", .{ lit.at(&overhead, bright), lit.at(&overhead, dull) });
    try expect(lit.at(&overhead, bright) > 150 and lit.at(&overhead, dull) < 3);
    slab.world.getComponentMut(mark, Decal).?.lit = false;
    const unlit = try slab.draw(overhead);
    defer unlit.deinit();
    try expect(unlit.at(&overhead, dull) > 200);
    // Nor does light fall on what lies on a surface that is unlit.
    slab.world.getComponentMut(mark, Decal).?.lit = true;
    try slab.wear(.{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .unlit = true });
    const on_screen = try slab.draw(overhead);
    defer on_screen.deinit();
    try expect(on_screen.at(&overhead, dull) > 200);
}

test "lit decal: one whose material is unlit shows its part of the sheet and its glow, by night as by day" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("colors", Paint.colors);
    try slab.paint("glow", Paint.glow);
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    // A quarter of its pictures, what glows among it.
    var look = Material{ .unlit = true, .base_color = .{ 0.9, 0.7, 0.8, 1 }, .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 0.4, .uv_scale = .{ 0.5, 0.5, 0, 0 }, .uv_offset = .{ 0.1, 0.4, 0, 0 } };
    look.setBaseColorTexture("assets/colors.png");
    look.setEmissiveTexture("assets/glow.png");
    const decal = try put(&slab, "Decal", .ident, .{ .size = .{ 1, 0.2, 1, 0 }, .lit = true }, look);
    const sheet = try sheetOver(&slab);
    // Each with what was there before it.
    for (std.enums.values(enum { day, night, graded })) |setting| {
        switch (setting) {
            .day => {},
            .night => {
                slab.world.getComponentMut(slab.sun, components.LightComponent).?.intensity = 0;
                const night = try slab.world.createNamedEntity("Night");
                try slab.world.setComponent(night, components.Environment, .{ .sky_intensity = 0, .ambient_intensity = 0, .reflection_intensity = 0 });
            },
            .graded => {
                const eye = try slab.world.createNamedEntity("Camera");
                try slab.world.setComponent(eye, components.CameraComponent, .{ .active = true });
                try slab.world.setComponent(eye, components.PostProcess, .{});
            },
        }
        const off = try offTheSheet(&slab, decal, sheet, look, overhead);
        std.debug.print("lit decal: unlit, {t}: {d:.2} levels from the sheet, at most {d:.0}\n", .{ setting, off.mean, off.worst });
        try expect(off.mean < 0.5 and off.worst <= 4);
    }
}

test "lit decal: with an unlit material and all of one picture it is what one that is not lit shows" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("colors", Paint.colors);
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    const bare = try slab.draw(overhead);
    defer bare.deinit();
    var picture = Decal{ .size = .{ 1, 0.2, 1, 0 }, .color = .{ 0.9, 0.7, 0.8, 1 } };
    picture.setTexture("assets/colors.png");
    const mark = try put(&slab, "Mark", .ident, picture, .{ .unlit = true });
    for (std.enums.values(components.DecalBlend)) |blend| {
        var shots: [2]Shot = undefined;
        for (&shots, [_]bool{ false, true }) |*shot, lit| {
            const decal = slab.world.getComponentMut(mark, Decal).?;
            decal.blend = blend;
            decal.lit = lit;
            shot.* = try slab.draw(overhead);
        }
        defer for (shots) |shot| shot.deinit();
        const off = apart(shots[1], shots[0], &overhead, 0.46, 0);
        std.debug.print("lit decal: unlit, {t}: {d:.2} levels from one that is not lit, at most {d:.0}\n", .{ blend, off.mean, off.worst });
        // What tints puts out half of it and has the blend double it again: that
        // costs lavapipe 0.6 of a level on average, and WARP nothing.
        try expect(off.mean < 1 and off.worst <= 4 and apart(shots[0], bare, &overhead, 0.46, 0).mean > 10);
    }
}

test "lit decal: those of one look are one draw, and the order they land in is the one they ask for" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("bumps", Paint.bumps);
    try slab.paint("surface", Paint.surface);
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    var looks = [3]Material{ .{ .roughness = 0.5 }, .{ .roughness = 0.6 }, .{ .roughness = 0.7 } };
    looks[1].setNormalTexture("assets/bumps.png");
    looks[2].setMetallicRoughnessTexture("assets/surface.png");
    for (0..12) |index| {
        const across = (@as(f32, @floatFromInt(index % 4)) - 1.5) * 0.4;
        const along = (@as(f32, @floatFromInt(index / 4)) - 1) * 0.4;
        _ = try put(&slab, "Many", Transform.ident.translate(math.vec3(across, 0, along)), .{ .size = .{ 0.3, 0.2, 0.3, 0 }, .lit = true }, looks[index % 3]);
    }
    const many = try slab.draw(overhead);
    defer many.deinit();
    try std.testing.expectEqual(3, slab.renderer.decal_draws.items.len);
    try std.testing.expectEqual(12, slab.renderer.decal_instances.items.len);

    // Two on one spot, of two looks, each on top in turn.
    const spot = [3]f32{ 0.8, 0, 0.8 };
    const place = Transform.ident.translate(math.vec3(spot[0], 0, spot[2]));
    const red = try put(&slab, "Red", place, .{ .size = .{ 0.3, 0.2, 0.3, 0 }, .color = .{ 1, 0, 0, 1 }, .lit = true, .order = 2 }, looks[0]);
    const blue = try put(&slab, "Blue", place, .{ .size = .{ 0.3, 0.2, 0.3, 0 }, .color = .{ 0, 0, 1, 1 }, .lit = true, .order = 1 }, looks[1]);
    const first = try slab.draw(overhead);
    defer first.deinit();
    try expect(first.rednessAt(&overhead, spot) > 60);
    slab.world.getComponentMut(red, Decal).?.order = 1;
    slab.world.getComponentMut(blue, Decal).?.order = 2;
    const second = try slab.draw(overhead);
    defer second.deinit();
    try expect(second.rednessAt(&overhead, spot) < -60);
}

fn redPaint(_: f32, _: f32) Texel {
    return .{ 0.9, 0.05, 0.05 };
}

fn bluePaint(_: f32, _: f32) Texel {
    return .{ 0.05, 0.1, 0.9 };
}

test "lit decal: which of two lies on top does not change with who else is there, in view or half faded" {
    // Two pictures, and one in two colours.
    for ([_]bool{ true, false }) |two_pictures| {
        var slab: Slab = undefined;
        try slab.init();
        defer slab.deinit();
        try slab.paint("red", redPaint);
        try slab.paint("blue", bluePaint);
        try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
        var red = Decal{ .size = .{ 0.5, 0.2, 0.5, 0 }, .lit = true };
        var blue = red;
        if (two_pictures) {
            red.setTexture("assets/red.png");
            blue.setTexture("assets/blue.png");
        } else {
            red.color = .{ 0.9, 0.05, 0.05, 1 };
            blue.color = .{ 0.05, 0.1, 0.9, 1 };
        }
        // Made in this order, all of order 0: a red one to the side, a blue one,
        // and a red one over half of that.
        const place = Transform.ident.translate(math.vec3(-0.7, 0, 0));
        const aside = try put(&slab, "Aside", place, red, null);
        _ = try put(&slab, "Blue", Transform.ident.translate(math.vec3(0.2, 0, 0)), blue, null);
        _ = try put(&slab, "Red", Transform.ident.translate(math.vec3(0.45, 0, 0)), red, null);
        const both = [3]f32{ 0.33, 0, 0 };
        const first = try slab.draw(overhead);
        defer first.deinit();
        try expect(@abs(first.rednessAt(&overhead, both)) > 60);
        var same = true;
        for (std.enums.values(enum { away, fading, faded, gone, another })) |change| {
            switch (change) {
                .away => try slab.world.setComponent(aside, Transform, Transform.ident.translate(math.vec3(40, 0, 0))),
                // It is 4.06 metres from the camera.
                .fading => {
                    try slab.world.setComponent(aside, Transform, place);
                    slab.world.getComponentMut(aside, Decal).?.fade_distance = 4.4;
                },
                .faded => slab.world.getComponentMut(aside, Decal).?.fade_distance = 3,
                .gone => slab.world.destroyEntity(aside),
                .another => {
                    try slab.paint("another", redPaint);
                    var other = red;
                    other.setTexture("assets/another.png");
                    _ = try put(&slab, "Another", place, other, null);
                },
            }
            const now = try slab.draw(overhead);
            defer now.deinit();
            const redness = [2]f32{ first.rednessAt(&overhead, both), now.rednessAt(&overhead, both) };
            std.debug.print("decal: where two overlap, two pictures {}: {d:.0} redder than blue, and {d:.0} with a third one {t}\n", .{ two_pictures, redness[0], redness[1], change });
            if (@abs(redness[0] - redness[1]) > 2) same = false;
        }
        try expect(same);
    }
}

test "lit decal: two of one model lie under it each in a pose of its own" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    try slab.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/walker.glb", .data = bytes });
    slab.world.destroyEntity(slab.floor);
    try slab.sunFrom(.{ 0, 0.3, 1 });
    const ahead = EntityCamera.lookingAt(math.vec3(0, 0.7, 3), math.vec3(0, 0.7, 0));
    // One stands. The other is on its way: half a metre nearer, a leg out.
    var walkers: [2]Entity = undefined;
    for (&walkers, [2]f32{ -0.5, 0.5 }, [2]f32{ 0, 0.25 }) |*walker, x, time| {
        walker.* = try slab.world.createEntity();
        try slab.world.setComponent(walker.*, Transform, Transform.ident.translate(math.vec3(x, 0, 0)));
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("assets/walker.glb");
        try slab.world.setComponent(walker.*, components.MeshRenderer, mesh);
        var animator = components.Animator{ .time = time };
        animator.setClip("Walk");
        try slab.world.setComponent(walker.*, components.Animator, animator);
    }
    const bare = try slab.draw(ahead);
    defer bare.deinit();
    // From the front, over both.
    _ = try put(&slab, "Paint", Transform.ident.withRotation(math.vec3_right, math.toRadians(90)).translate(math.vec3(0, 0.6, 0.25)), .{ .size = .{ 3, 2, 3, 0 }, .color = .{ 0, 1, 0, 1 }, .lit = true, .normal_fade = 0 }, null);
    const both = try slab.draw(ahead);
    defer both.deinit();
    for (0..2) |half| {
        // What each half shows when the other one is behind the camera.
        const other = slab.world.getComponentMut(walkers[1 - half], Transform).?;
        other.position[2] += 60;
        const alone = try slab.draw(ahead);
        defer alone.deinit();
        slab.world.getComponentMut(walkers[1 - half], Transform).?.position[2] -= 60;
        var painted: usize = 0;
        var different: usize = 0;
        for (0..size) |row| for (half * size / 2..(half + 1) * size / 2) |column| {
            const at = (row * size + column) * 4;
            painted += @intFromBool(!std.mem.eql(u8, alone.pixels[at..][0..4], bare.pixels[at..][0..4]));
            different += @intFromBool(!std.mem.eql(u8, alone.pixels[at..][0..4], both.pixels[at..][0..4]));
        };
        errdefer std.debug.print("\nhalf {d}: {d} pixels painted, {d} not as they are alone\n", .{ half, painted, different });
        try expect(painted > 200);
        try std.testing.expectEqual(0, different);
    }
}

test "decal: only what one that is lit lies on is drawn a second time, and nothing for a picture on what is flat" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("black", Paint.black);
    try bareFloor(&slab, .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 1 });
    _ = try cube(&slab, "Crate", 0.3, math.vec3(-0.6, 0.15, -0.6));
    const none = try slab.draw(overhead);
    defer none.deinit();
    try expect(slab.renderer.decal_surface == null and pipelines(&slab) == 4);
    const mark = try put(&slab, "Mark", Transform.ident.translate(math.vec3(0.5, 0, 0.5)), .{ .size = .{ 0.4, 0.2, 0.4, 0 } }, null);
    const flat = try slab.draw(overhead);
    defer flat.deinit();
    try expect(slab.renderer.decal_surface == null and pipelines(&slab) == 4);

    slab.world.getComponentMut(mark, Decal).?.lit = true;
    const lit = try slab.draw(overhead);
    defer lit.deinit();
    try std.testing.expectEqual(1, slab.renderer.decal_marks.list.items.len);
    try expect(pipelines(&slab) > 4);
    // Off the picture there is nothing to know.
    try slab.world.setComponent(mark, Transform, Transform.ident.translate(math.vec3(40, 0, 0)));
    const away = try slab.draw(overhead);
    defer away.deinit();
    try std.testing.expectEqual(0, slab.renderer.decal_marks.list.items.len);
    try std.testing.expectEqualSlices(u8, none.pixels, away.pixels);
}

/// The pipelines decals have: four from the start on, for those that are not lit.
fn pipelines(slab: *const Slab) usize {
    var count: usize = 0;
    for (slab.renderer.decal_pipeline.pipelines) |made| count += @intFromBool(made.pipeline != null);
    return count;
}

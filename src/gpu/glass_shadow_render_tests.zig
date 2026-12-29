//! **Glass lets light in** (`ResolvedMaterial.letsLight`, docs/RENDERING.md →
//! "Glass lets light in"), drawn: the ground behind a pane is as light as without
//! it, under the sun and under a lamp, and as dark as behind a board where the
//! project keeps what 1.0 did (`World.glass_lets_light_in` off).
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const lit_stage = @import("sun_meets_render_tests.zig");
const fixture = @import("../assets/material_fixture.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Light = lit_stage.Light;

test "a pane throws no shadow, and a solid one in a project that keeps 1.0's, from one frame to the next" {
    const stage = try lit_stage.Stage.create(.lookingAt(math.vec3(0, 6, 0.1), math.vec3(0, 0, 0)), 160, 90);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    // On edge as the camera sees it: next to nothing of the picture is the pane itself.
    const pane = try stage.box(.{ 0, 1, 0 }, .{ 0.01, 2, 2 });
    const lamp = lit_stage.Lamp{ .kind = .point, .away = 3 };
    const sun = lit_stage.Sun{ .height = 45, .way = -90 };
    // How much darker than without it: `apart` of a sun and of a lamp.
    const Look = struct { transmission: f32, lets: bool, dark: bool, glow: f32 = 0 };
    for ([_]Look{
        .{ .transmission = 0, .lets = true, .dark = true },
        .{ .transmission = 1, .lets = true, .dark = false },
        .{ .transmission = 1, .lets = false, .dark = true },
        .{ .transmission = 1, .lets = true, .dark = false },
        .{ .transmission = 0.6, .lets = true, .dark = false },
        // More of itself than of what is behind it, and a pane that is there for its own light.
        .{ .transmission = 0.5, .lets = true, .dark = true },
        .{ .transmission = 0.01, .lets = true, .dark = true },
        .{ .transmission = 1, .lets = true, .dark = true, .glow = 0.2 },
    }) |look| {
        const material = stage.world.getComponentMut(pane, components.MaterialComponent).?;
        material.transmission = look.transmission;
        material.emissive = .{ look.glow, look.glow, look.glow, 1 };
        stage.world.glass_lets_light_in = look.lets;
        for ([_]bool{ true, false }) |under_sun| {
            // The rows of a thing at rest are kept after some frames.
            for (0..6) |_| allocator.free(if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true));
            const bare = if (under_sun) try stage.draw(sun, null) else try stage.light(lamp, null);
            defer allocator.free(bare);
            const picture = if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true);
            defer allocator.free(picture);
            const apart = Light.between(bare, picture);
            errdefer std.debug.print("{any} under {s}: {any} apart\n", .{ look, if (under_sun) "the sun" else "a lamp", apart });
            if (look.dark) try expect(apart.most > 40 and apart.sum > 20_000) else try expect(apart.most <= 1);
        }
    }
}

test "where light bounces a pane throws no shadow, in a project that keeps 1.0's glass too" {
    // Its rays go through clear glass. With a shadow on the floor the walls would be lit by a patch of sun that isn't there.
    const stage = try lit_stage.Stage.create(.lookingAt(math.vec3(0, 6, 0.1), math.vec3(0, 0, 0)), 160, 90);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    const pane = try stage.box(.{ 0, 1, 0 }, .{ 0.01, 2, 2 });
    stage.world.glass_lets_light_in = false;
    const sun = lit_stage.Sun{ .height = 45, .way = -90 };
    const lamp = lit_stage.Lamp{ .kind = .point, .away = 3 };
    const Look = struct { bounced: @FieldType(lit_stage.Stage, "bounced"), transmission: f32, dark: bool };
    for ([_]Look{
        .{ .bounced = .off, .transmission = 1, .dark = true },
        .{ .bounced = .low, .transmission = 1, .dark = false },
        .{ .bounced = .low, .transmission = 0, .dark = true },
        .{ .bounced = .off, .transmission = 1, .dark = true },
    }) |look| {
        stage.bounced = look.bounced;
        stage.world.getComponentMut(pane, components.MaterialComponent).?.transmission = look.transmission;
        for ([_]bool{ true, false }) |under_sun| {
            // The rows of a thing at rest are kept after some frames.
            for (0..6) |_| allocator.free(if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true));
            const picture = if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true);
            defer allocator.free(picture);
            for (0..6) |_| allocator.free(if (under_sun) try stage.draw(sun, null) else try stage.light(lamp, null));
            const bare = if (under_sun) try stage.draw(sun, null) else try stage.light(lamp, null);
            defer allocator.free(bare);
            const apart = Light.between(bare, picture);
            errdefer std.debug.print("{any} under {s}: {any} apart\n", .{ look, if (under_sun) "the sun" else "a lamp", apart });
            if (look.dark) try expect(apart.most > 40 and apart.sum > 20_000) else try expect(apart.most <= 2);
        }
    }
}

test "a pane that moves throws no shadow either" {
    // What moves is drawn into a map of its own, over the kept one.
    const stage = try lit_stage.Stage.create(.lookingAt(math.vec3(0, 6, 0.1), math.vec3(0, 0, 0)), 160, 90);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    const pane = try stage.box(.{ 0, 1, 0 }, .{ 0.01, 2, 2 });
    const lamp = lit_stage.Lamp{ .kind = .point, .away = 3 };
    const sun = lit_stage.Sun{ .height = 45, .way = -90 };
    for ([_]bool{ true, false }) |under_sun| for ([_]f32{ 0, 1 }) |transmission| {
        stage.world.getComponentMut(pane, components.MaterialComponent).?.transmission = transmission;
        for (0..12) |step| {
            // It stands long enough for its row to be kept, and then it goes.
            if (step > 6) stage.world.getComponentMut(pane, Transform).?.position[0] = @as(f32, @floatFromInt(step)) * 0.02;
            allocator.free(if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true));
        }
        stage.world.getComponentMut(pane, Transform).?.position[0] = 0.25;
        const picture = if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true);
        defer allocator.free(picture);
        const bare = if (under_sun) try stage.draw(sun, null) else try stage.light(lamp, null);
        defer allocator.free(bare);
        const apart = Light.between(bare, picture);
        errdefer std.debug.print("{d} of transmission under {s}: {any} apart\n", .{ transmission, if (under_sun) "the sun" else "a lamp", apart });
        if (transmission == 0) try expect(apart.most > 40 and apart.sum > 20_000) else try expect(apart.most <= 1);
    };
}

test "a figure of glass throws no shadow as it moves" {
    // Posed anew each frame, so it is drawn by itself: no kept row, and not among those the GPU picks.
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(std.testing.io, "assets");
    const body = try toon_fixtures.humanoidGlb(allocator);
    defer allocator.free(body);
    try files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/body.glb", .data = body });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try files.dir.realPath(std.testing.io, &buffer)];
    const stage = try lit_stage.Stage.create(.lookingAt(math.vec3(0, 6, 0.1), math.vec3(0, 0, 0)), 160, 90);
    defer stage.destroy();
    stage.renderer.setAssetRoot(root);
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
    const figure = try stage.put("assets/body.glb", .ident);
    var animator = components.Animator{ .playing = false };
    animator.setClip("Wave");
    try stage.world.setComponent(figure, components.Animator, animator);
    const lamp = lit_stage.Lamp{ .kind = .point, .away = 3 };
    const sun = lit_stage.Sun{ .height = 45, .way = -90 };
    for ([_]bool{ true, false }) |under_sun| for ([_]f32{ 0, 1 }) |transmission| {
        stage.world.getComponentMut(figure, components.MaterialComponent).?.transmission = transmission;
        for (0..8) |step| {
            stage.world.getComponentMut(figure, components.Animator).?.time = @as(f32, @floatFromInt(step)) * 0.05;
            allocator.free(if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true));
        }
        const picture = if (under_sun) try stage.draw(sun, true) else try stage.light(lamp, true);
        defer allocator.free(picture);
        const bare = if (under_sun) try stage.draw(sun, null) else try stage.light(lamp, null);
        defer allocator.free(bare);
        const apart = Light.between(bare, picture);
        errdefer std.debug.print("{d} of transmission under {s}: {any} apart\n", .{ transmission, if (under_sun) "the sun" else "a lamp", apart });
        if (transmission == 0) try expect(apart.most > 40 and apart.sum > 10_000) else try expect(apart.most <= 1);
    };
}

test "a model whose map marks which part of it is glass keeps its whole shadow" {
    // A car of one material: the map says glass at the windows, and the body around them is no glass.
    var files = std.testing.tmpDir(.{});
    defer files.cleanup();
    const glass = "{\"doubleSided\":true,\"extensions\":{\"KHR_materials_transmission\":{\"transmissionFactor\":1";
    for ([_][]const u8{ "clear.glb", "car.glb" }, [_][]const u8{ glass ++ "}}}", glass ++ ",\"transmissionTexture\":{\"index\":0}}}}" }) |name, materials| {
        const file = try fixture.glb(allocator, .{ .materials = materials, .pictures = &.{fixture.Picture.halves(.{ 255, 0, 0, 255 }, .{ 0, 0, 0, 255 })} });
        defer allocator.free(file);
        try files.dir.createDirPath(std.testing.io, "assets");
        const path = try std.fmt.allocPrint(allocator, "assets/{s}", .{name});
        defer allocator.free(path);
        try files.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = file });
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try files.dir.realPath(std.testing.io, &buffer)];
    const sun = lit_stage.Sun{ .height = 45, .way = -90 };
    for ([_][]const u8{ "clear.glb", "car.glb" }, [_]bool{ false, true }) |name, dark| {
        const stage = try lit_stage.Stage.create(.lookingAt(math.vec3(0, 6, 0.1), math.vec3(0, 0, 0)), 160, 90);
        defer stage.destroy();
        stage.renderer.setAssetRoot(root);
        _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
        // On edge as the camera sees it.
        const model = try stage.world.createEntity();
        try stage.world.setComponent(model, Transform, .{ .position = math.vec3(0, 1, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), std.math.degreesToRadians(90)) });
        var drawn = components.MeshRenderer{};
        drawn.setMesh(name);
        try stage.world.setComponent(model, components.MeshRenderer, drawn);
        const bare = try stage.draw(sun, null);
        defer allocator.free(bare);
        const picture = try stage.draw(sun, true);
        defer allocator.free(picture);
        const apart = Light.between(bare, picture);
        errdefer std.debug.print("{s}: {any} apart\n", .{ name, apart });
        if (dark) try expect(apart.most > 40 and apart.sum > 20_000) else try expect(apart.most <= 1);
    }
}

test "of two panes alike but for how clear they are, only the one that is more glass than not lets light in" {
    // One mesh and the same maps: what is alike is drawn as one, and it was one that threw a shadow or none that did.
    const sun = lit_stage.Sun{ .height = 45, .way = -90 };
    var pictures: [3][]u8 = undefined;
    for ([_][2]f32{ .{ 0.6, 0.6 }, .{ 0.6, 0.5 }, .{ 0.5, 0.6 } }, &pictures) |clear, *picture| {
        const stage = try lit_stage.Stage.create(.lookingAt(math.vec3(0, 6, 0.1), math.vec3(0, 0, 0)), 160, 90);
        defer stage.destroy();
        _ = try stage.box(.{ 0, -0.5, 0 }, .{ 60, 1, 60 });
        for (clear, [_]f32{ -1.5, 1.5 }) |transmission, z| {
            const pane = try stage.box(.{ 0, 1, z }, .{ 0.01, 2, 1 });
            stage.world.getComponentMut(pane, components.MaterialComponent).?.transmission = transmission;
        }
        for (0..6) |_| allocator.free(try stage.draw(sun, true));
        picture.* = try stage.draw(sun, true);
    }
    defer for (pictures) |picture| allocator.free(picture);
    // Upper and lower half of the picture: the pane further off lies in the upper one.
    const half = pictures[0].len / 2;
    for (pictures[1..], [_]bool{ false, true }) |picture, upper| {
        const above = Light.between(pictures[0][0..half], picture[0..half]);
        const below = Light.between(pictures[0][half..], picture[half..]);
        errdefer std.debug.print("above {any}, below {any}\n", .{ above, below });
        const dark, const light = if (upper) .{ above, below } else .{ below, above };
        try expect(dark.most > 40 and dark.sum > 10_000);
        try expect(light.most <= 1);
    }
}

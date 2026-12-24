//! What a glTF file's material looks like drawn (docs/ASSETS.md → "glTF
//! materials"): the maps it names, the UV set each is laid out by, and how the
//! `Material` component meets them. Each test writes a small model
//! (`assets/material_fixture.zig`), draws it head on and reads pixels back.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const fixture = @import("../assets/material_fixture.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Picture = fixture.Picture;
const Material = components.MaterialComponent;

pub const size: u32 = 128;

/// A temporary project to draw models from, and one renderer for all of them.
pub const Stage = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    /// A sun along the view axis, its strength (0: none).
    sun: f32 = 0,
    /// A point light here instead of the sun.
    lamp: ?[3]f32 = null,
    lamp_power: f32 = 40,
    environment: ?components.Environment = null,
    /// What stands behind the model: half red on its left, half green on its
    /// right, each glowing by itself.
    backdrop: bool = false,
    /// `MeshRenderer.variant`.
    variant: []const u8 = "",
    settings: rendering_settings.Settings = .{},
    models: u32 = 0,

    pub fn init(self: *Stage) !void {
        const device = try headless.sharedDevice();
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .device = device, .renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue) };
        self.root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        self.renderer.setAssetRoot(self.root_buffer[0..self.root_len]);
    }

    pub fn deinit(self: *Stage) void {
        self.renderer.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Stage, sub_path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = bytes });
    }

    /// `spec` drawn 3 m in front of the camera, with `material` over it.
    pub fn draw(self: *Stage, spec: fixture.Spec, material: ?Material) !Shot {
        const bytes = try fixture.glb(allocator, spec);
        defer allocator.free(bytes);
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "assets/model{d}.glb", .{self.models});
        self.models += 1;
        try self.write(name, bytes);
        var world = World.init(allocator);
        defer world.deinit();
        // A light the model is out of reach of: a scene with none gets a sun.
        const light = try world.createNamedEntity("Light");
        try world.setComponent(light, Transform, Transform.ident);
        try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = self.sun, .cast_shadows = false });
        if (self.lamp) |at| {
            try world.setComponent(light, Transform, .{ .position = math.vec3(at[0], at[1], at[2]) });
            try world.setComponent(light, components.LightComponent, .{ .kind = .point, .intensity = self.lamp_power, .range = 20, .cast_shadows = false });
        }
        if (self.environment) |environment| try world.setComponent(light, components.Environment, environment);
        const entity = try world.createNamedEntity("Model");
        try world.setComponent(entity, Transform, Transform.ident);
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh(name);
        mesh.setVariant(self.variant);
        try world.setComponent(entity, components.MeshRenderer, mesh);
        if (material) |value| try world.setComponent(entity, Material, value);
        if (self.backdrop) for ([_]f32{ -2, 2 }, [_]math.Vec{ .{ 0.5, 0, 0, 1 }, .{ 0, 0.5, 0, 1 } }) |x, color| {
            const wall = try world.createNamedEntity("Wall");
            try world.setComponent(wall, Transform, .{ .position = math.vec3(x, 0, -2), .scale = math.vec3(4, 8, 0.1) });
            var cube = components.MeshRenderer{ .cast_shadows = false };
            cube.setMesh("cube");
            try world.setComponent(wall, components.MeshRenderer, cube);
            try world.setComponent(wall, Material, .{ .base_color = color, .unlit = true });
        };
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));
        return .{ .pixels = try headless.renderToPixelsWithSettings(allocator, &self.renderer, self.device.instance, &world, camera.camera(), size, size, 0, null, self.settings) };
    }
};

pub const Shot = struct {
    pixels: []u8,

    pub fn deinit(self: Shot) void {
        allocator.free(self.pixels);
    }

    /// The mean of the 5 × 5 pixels at `x`, `y`, each 0 to 1 across the picture.
    pub fn at(self: Shot, x: f32, y: f32) [3]f32 {
        const column: usize = @intFromFloat(x * size);
        const row: usize = @intFromFloat(y * size);
        var total = [3]f32{ 0, 0, 0 };
        for (row - 2..row + 3) |py| for (column - 2..column + 3) |px| {
            for (&total, 0..) |*lane, channel| lane.* += @floatFromInt(self.pixels[(py * size + px) * 4 + channel]);
        };
        for (&total) |*lane| lane.* /= 25;
        return total;
    }

    pub fn luma(self: Shot, x: f32, y: f32) f32 {
        const rgb = self.at(x, y);
        return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
    }
};

/// A colour to print.
pub fn whole(rgb: [3]f32) [3]u32 {
    return .{ @intFromFloat(@round(rgb[0])), @intFromFloat(@round(rgb[1])), @intFromFloat(@round(rgb[2])) };
}

/// Where the quad's left and right halves are in the picture.
const left = 0.35;
const right = 0.65;
const middle = 0.5;

const grey = "\"baseColorFactor\":[0.6,0.6,0.6,1],\"metallicFactor\":0,\"roughnessFactor\":1";

test "gltf_material: a baked occlusion map darkens the light from around, and not the sun's" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    // Red is the occlusion: black on the left, white on the right.
    const pictures = [_]Picture{Picture.halves(.{ 0, 255, 255, 255 }, .{ 255, 255, 255, 255 })};
    const full = fixture.Spec{ .pictures = &pictures, .materials = "{\"pbrMetallicRoughness\":{" ++ grey ++ "},\"occlusionTexture\":{\"index\":0}}" };
    const half = fixture.Spec{ .pictures = &pictures, .materials = "{\"pbrMetallicRoughness\":{" ++ grey ++ "},\"occlusionTexture\":{\"index\":0,\"strength\":0.5}}" };

    const ambient = try stage.draw(full, null);
    defer ambient.deinit();
    const weaker = try stage.draw(half, null);
    defer weaker.deinit();
    stage.sun = 2;
    const sunlit = try stage.draw(full, null);
    defer sunlit.deinit();
    std.debug.print("occlusion: in the dark {d:.1} and {d:.1}, at strength 0.5 {d:.1}; in the sun {d:.1} and {d:.1}\n", .{ ambient.luma(left, middle), ambient.luma(right, middle), weaker.luma(left, middle), sunlit.luma(left, middle), sunlit.luma(right, middle) });
    // Not quite black: the halves bleed half a percent into each other.
    try expect(ambient.luma(left, middle) < 16);
    try expect(ambient.luma(right, middle) > 60);
    // Half the light from around.
    try expect(weaker.luma(left, middle) > 30 and weaker.luma(left, middle) < ambient.luma(right, middle) - 15);
    // The sun still lights the occluded side: glTF's occlusion is indirect.
    try expect(sunlit.luma(left, middle) > 150 and sunlit.luma(left, middle) < sunlit.luma(right, middle));
}

test "gltf_material: each map is laid out by the UV set and transform the file gives it" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    const pictures = [_]Picture{
        // Base colour: red, then green.
        Picture.halves(.{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }),
        // Occlusion: black, then white.
        Picture.halves(.{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 }),
        Picture.halves(.{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 }),
    };
    // The second set is the first one's mirror: the occluded half is the right.
    const mirrored = [4][2]f32{ .{ 1, 1 }, .{ 0, 1 }, .{ 0, 0 }, .{ 1, 0 } };
    const base = "\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0},\"metallicFactor\":0}";
    const second_set = try stage.draw(.{ .uv1 = mirrored, .pictures = &pictures, .materials = "{" ++ base ++ ",\"occlusionTexture\":{\"index\":1,\"texCoord\":1}}" }, null);
    defer second_set.deinit();
    // The same mirror through `KHR_texture_transform` on the map alone, and
    // through the base colour's being on the second set.
    const transformed = try stage.draw(.{ .pictures = &pictures, .materials = "{" ++ base ++ ",\"emissiveFactor\":[0,0,1],\"emissiveTexture\":{\"index\":1,\"extensions\":{\"KHR_texture_transform\":{\"offset\":[1,0],\"scale\":[-1,1]}}}}" }, null);
    defer transformed.deinit();
    const swapped = try stage.draw(.{ .uv1 = mirrored, .pictures = &pictures, .materials = "{\"pbrMetallicRoughness\":{\"baseColorTexture\":{\"index\":0,\"texCoord\":1},\"metallicFactor\":0},\"emissiveFactor\":[0,0,1],\"emissiveTexture\":{\"index\":2}}" }, null);
    defer swapped.deinit();

    const red = second_set.at(left, middle);
    const dark = second_set.at(right, middle);
    const glowing = transformed.at(left, middle);
    const plain = transformed.at(right, middle);
    const swapped_left = swapped.at(left, middle);
    const swapped_right = swapped.at(right, middle);
    std.debug.print("second UV set: {any} and {any}; a transform of its own: {any} and {any}; base on the second: {any} and {any}\n", .{ whole(red), whole(dark), whole(glowing), whole(plain), whole(swapped_left), whole(swapped_right) });
    // The halves bleed half a percent into each other: 13 of 255 on screen.
    try expect(red[0] > 80 and red[1] < 20);
    try expect(dark[0] < 20 and dark[1] < 20);
    try expect(glowing[0] > 60 and glowing[2] > 200);
    try expect(plain[1] > 60 and plain[2] < 60);
    try expect(swapped_left[1] > 60 and swapped_left[0] < 20 and swapped_left[2] > 200);
    try expect(swapped_right[0] > 60 and swapped_right[1] < 20 and swapped_right[2] < 60);
}

test "gltf_material: a model wears its own normal, metallic-roughness and emissive maps" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.sun = 1;
    const pictures = [_]Picture{
        // Leaning 45 degrees to the right, then straight out.
        Picture.halves(.{ 218, 128, 218, 255 }, .{ 128, 128, 255, 255 }),
        // Rough and not metal, then rough and metal.
        Picture.halves(.{ 0, 255, 0, 255 }, .{ 0, 255, 255, 255 }),
        Picture.halves(.{ 0, 0, 0, 255 }, .{ 0, 255, 0, 255 }),
    };
    const rough = "\"pbrMetallicRoughness\":{" ++ grey ++ "}";
    const bent = try stage.draw(.{ .pictures = &pictures, .materials = "{" ++ rough ++ ",\"normalTexture\":{\"index\":0}}" }, null);
    defer bent.deinit();
    const barely = try stage.draw(.{ .pictures = &pictures, .materials = "{" ++ rough ++ ",\"normalTexture\":{\"index\":0,\"scale\":0.2}}" }, null);
    defer barely.deinit();
    const metal = try stage.draw(.{ .pictures = &pictures, .materials = "{\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.6,0.6,0.6,1],\"metallicRoughnessTexture\":{\"index\":1}}}" }, null);
    defer metal.deinit();
    const glow = try stage.draw(.{ .pictures = &pictures, .materials = "{" ++ rough ++ ",\"emissiveFactor\":[1,1,1],\"emissiveTexture\":{\"index\":2}}" }, null);
    defer glow.deinit();
    std.debug.print("normal map: {d:.1} and {d:.1}, at scale 0.2 {d:.1}; metal map: {d:.1} and {d:.1}; emissive map: {any} and {any}\n", .{ bent.luma(left, middle), bent.luma(right, middle), barely.luma(left, middle), metal.luma(left, middle), metal.luma(right, middle), whole(glow.at(left, middle)), whole(glow.at(right, middle)) });
    try expect(bent.luma(left, middle) < bent.luma(right, middle) - 12);
    try expect(barely.luma(left, middle) > bent.luma(left, middle) + 8);
    // A metal has no diffuse light, and this one is too rough to mirror the sun.
    try expect(@abs(metal.luma(left, middle) - metal.luma(right, middle)) > 15);
    try expect(glow.at(right, middle)[1] > glow.at(left, middle)[1] + 30);
    try expect(@abs(glow.at(right, middle)[0] - glow.at(left, middle)[0]) < 3);
}

test "gltf_material: a normal map leans the way it was baked: red to the right, green up" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    const pictures = [_]Picture{
        // Both halves lean 45 degrees: to the picture's right, and up it.
        Picture.halves(.{ 218, 128, 218, 255 }, .{ 128, 218, 218, 255 }),
    };
    const spec = fixture.Spec{ .pictures = &pictures, .materials = "{\"pbrMetallicRoughness\":{" ++ grey ++ "},\"normalTexture\":{\"index\":0}}" };
    var lit: [4]Shot = undefined;
    for (&lit, [_][3]f32{ .{ 4, 0, 1 }, .{ -4, 0, 1 }, .{ 0, 4, 1 }, .{ 0, -4, 1 } }) |*shot, at| {
        stage.lamp = at;
        shot.* = try stage.draw(spec, null);
    }
    defer for (lit) |shot| shot.deinit();
    std.debug.print("a texel leaning right, lit from the right {d:.1}, from the left {d:.1}; one leaning up, from above {d:.1}, from below {d:.1}\n", .{ lit[0].luma(left, middle), lit[1].luma(left, middle), lit[2].luma(right, middle), lit[3].luma(right, middle) });
    try expect(lit[0].luma(left, middle) > lit[1].luma(left, middle) + 40);
    try expect(lit[2].luma(right, middle) > lit[3].luma(right, middle) + 40);
}

test "gltf_material: a mesh wears the variant its renderer names, with that material's own maps" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    const spec = fixture.Spec{
        .uv1 = .{ .{ 1, 1 }, .{ 0, 1 }, .{ 0, 0 }, .{ 1, 0 } },
        .pictures = &.{ .halves(.{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }), .halves(.{ 0, 0, 255, 255 }, .{ 0, 0, 0, 255 }) },
        .materials =
        \\{"extensions":{"KHR_materials_unlit":{}},"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}},
        \\{"pbrMetallicRoughness":{"baseColorFactor":[0,0,0,1]},"emissiveFactor":[1,1,1],"emissiveTexture":{"index":1,"texCoord":1}},
        \\{"pbrMetallicRoughness":{"baseColorFactor":[0,0,0,1]},"emissiveFactor":[1,1,1],"emissiveTexture":{"index":1}}
        ,
        .head = "\"extensions\":{\"KHR_materials_variants\":{\"variants\":[{\"name\":\"Day\"},{\"name\":\"Night\"},{\"name\":\"Turned\"}]}},",
        .primitive = ",\"extensions\":{\"KHR_materials_variants\":{\"mappings\":[{\"material\":2,\"variants\":[1]},{\"material\":1,\"variants\":[2]}]}}",
    };
    var seen: [5][2][3]u32 = undefined;
    for ([_][]const u8{ "", "day", "Night", "Turned", "Dusk" }, &seen) |name, *pair| {
        stage.variant = name;
        const shot = try stage.draw(spec, null);
        defer shot.deinit();
        pair.* = .{ whole(shot.at(left, middle)), whole(shot.at(right, middle)) };
    }
    std.debug.print("gm: variants: its own {any}, day {any}, night {any}, turned {any}, unknown {any}\n", .{ seen[0], seen[1], seen[2], seen[3], seen[4] });
    try expect(seen[0][0][0] > 200 and seen[0][0][2] < 20 and seen[0][1][1] > 200);
    // One that names nothing for this mesh, and one the file does not have, are its own look.
    try std.testing.expectEqual(seen[0], seen[1]);
    try std.testing.expectEqual(seen[0], seen[4]);
    // Blue on the left; the third look reads the second layout, whose left is the picture's right.
    try expect(seen[2][0][2] > 150 and seen[2][0][0] < 20 and seen[2][1][2] < 60);
    try expect(seen[3][1][2] > 150 and seen[3][1][0] < 20 and seen[3][0][2] < 60);
}

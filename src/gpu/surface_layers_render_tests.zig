//! What each surface layer looks like drawn (docs/RENDERING.md → "Surface
//! layers"): from a glTF file's `KHR_materials_*` extensions, from the
//! `Material` component, and that a surface without one is untouched.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const rendered = @import("gltf_material_render_tests.zig");
const fixture = @import("../assets/material_fixture.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");
const tracesFast = @import("trace_test_support.zig").tracesFast;

const expect = std.testing.expect;
const Picture = fixture.Picture;
const Material = components.MaterialComponent;
const Stage = rendered.Stage;
const Shot = rendered.Shot;
const whole = rendered.whole;

/// Where the quad's left and right halves are in the picture.
const left = 0.35;
const right = 0.65;
const middle = 0.5;

/// At the camera: what it lights shines back at the eye in the middle.
const at_the_eye = [3]f32{ 0, 0, 3 };

const sky = components.Environment{};

/// A material with a dull grey base and `extensions`.
fn spec(comptime base: []const u8, comptime extensions: []const u8) fixture.Spec {
    return .{ .materials = "{\"pbrMetallicRoughness\":{" ++ base ++ "},\"extensions\":{" ++ extensions ++ "}}" };
}

const black = "\"baseColorFactor\":[0,0,0,1],\"metallicFactor\":0,\"roughnessFactor\":1";
const white = "\"baseColorFactor\":[1,1,1,1],\"metallicFactor\":0,\"roughnessFactor\":0";

fn withPictures(base: fixture.Spec, pictures: []const Picture) fixture.Spec {
    var out = base;
    out.pictures = pictures;
    return out;
}

/// The largest difference between two pictures in any channel of any pixel.
fn furthest(a: Shot, b: Shot) u8 {
    var most: u8 = 0;
    for (a.pixels, b.pixels) |x, y| most = @max(most, @max(x, y) - @min(x, y));
    return most;
}

/// One drawing of `what` under `material`, in the middle of the picture.
fn centre(stage: *Stage, what: fixture.Spec, material: ?Material) ![3]f32 {
    const shot = try stage.draw(what, material);
    defer shot.deinit();
    return shot.at(middle, middle);
}

fn luma(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

test "gltf_material: a layer its map takes away leaves the plain surface, and a frame with none makes nothing" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.environment = sky;
    stage.lamp = .{ 1.5, 1.5, 2.5 };
    const dark = [_]Picture{Picture.solid(.{ 0, 0, 0, 0 })};
    const base = "\"baseColorFactor\":[0.7,0.4,0.2,1],\"metallicFactor\":0.2,\"roughnessFactor\":0.35";
    var plain = fixture.Spec{ .shape = .ball, .materials = "{\"pbrMetallicRoughness\":{" ++ base ++ "}}" };
    const reference = try stage.draw(plain, null);
    defer reference.deinit();
    try expect(stage.renderer.pipeline.layered.made == null);
    inline for (.{
        "\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatTexture\":{\"index\":0}}",
        "\"KHR_materials_sheen\":{\"sheenColorFactor\":[1,1,1],\"sheenRoughnessFactor\":0.5,\"sheenColorTexture\":{\"index\":0}}",
        "\"KHR_materials_anisotropy\":{\"anisotropyStrength\":1,\"anisotropyTexture\":{\"index\":0}}",
        "\"KHR_materials_iridescence\":{\"iridescenceFactor\":1,\"iridescenceTexture\":{\"index\":0}}",
        "\"KHR_materials_transmission\":{\"transmissionFactor\":1,\"transmissionTexture\":{\"index\":0}}",
        "\"KHR_materials_diffuse_transmission\":{\"diffuseTransmissionFactor\":1,\"diffuseTransmissionTexture\":{\"index\":0}}",
    }, 1..) |extension, built| {
        plain = withPictures(spec(base, extension), &dark);
        plain.shape = .ball;
        const shot = try stage.draw(plain, null);
        defer shot.deinit();
        const off = furthest(reference, shot);
        std.debug.print("gm: {s}: {d} levels from the plain surface\n", .{ extension[0..28], off });
        try expect(off <= 2);
        // One pipeline for each, built as it was first drawn.
        try std.testing.expectEqual(built, stage.renderer.pipeline.layered.built);
    }
}

test "gltf_material: where light bounces, a layer its map takes away leaves the plain surface too" {
    if (!try tracesFast()) return error.SkipZigTest;
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.environment = .{ .bounced_light = .low };
    stage.lamp = .{ 1.5, 1.5, 2.5 };
    const dark = [_]Picture{Picture.solid(.{ 0, 0, 0, 0 })};
    const base = "\"baseColorFactor\":[0.7,0.4,0.2,1],\"metallicFactor\":0.2,\"roughnessFactor\":0.35";
    const plain = try stage.draw(.{ .shape = .ball, .materials = "{\"pbrMetallicRoughness\":{" ++ base ++ "}}" }, null);
    defer plain.deinit();
    inline for (.{
        "\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatTexture\":{\"index\":0}}",
        "\"KHR_materials_sheen\":{\"sheenColorFactor\":[1,1,1],\"sheenRoughnessFactor\":0.5,\"sheenColorTexture\":{\"index\":0}}",
        "\"KHR_materials_anisotropy\":{\"anisotropyStrength\":1,\"anisotropyTexture\":{\"index\":0}}",
    }) |extension| {
        var layered = withPictures(spec(base, extension), &dark);
        layered.shape = .ball;
        const shot = try stage.draw(layered, null);
        defer shot.deinit();
        const off = furthest(plain, shot);
        std.debug.print("gm: where light bounces, {s}: {d} levels from the plain surface\n", .{ extension[0..28], off });
        // At the ball's edge, where a surface mirrors most, as in its middle.
        try expect(off <= 2);
    }
}

test "gltf_material: a clear coat shines on a dull surface, where its map has it and as rough as it is" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.lamp = at_the_eye;
    const dull = try centre(&stage, spec(black, ""), null);
    const smooth = try centre(&stage, spec(black, "\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatRoughnessFactor\":0.2}"), null);
    const rough = try centre(&stage, spec(black, "\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatRoughnessFactor\":0.6}"), null);
    const component = try centre(&stage, spec(black, ""), .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 1, .clearcoat = 1, .clearcoat_roughness = 0.2 });
    std.debug.print("gm: coat: none {d:.1}, smooth {d:.1}, rough {d:.1}, the component's {d:.1}\n", .{ luma(dull), luma(smooth), luma(rough), luma(component) });
    try expect(luma(smooth) > luma(dull) + 60);
    try expect(luma(rough) > luma(dull) + 4 and luma(rough) < luma(smooth) - 30);
    try expect(@abs(luma(component) - luma(smooth)) < 2);
    // Its map: none on the left, all of it on the right.
    const halves = [_]Picture{Picture.halves(.{ 0, 0, 0, 255 }, .{ 255, 0, 0, 255 })};
    const shot = try stage.draw(withPictures(spec(black, "\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatRoughnessFactor\":0.5,\"clearcoatTexture\":{\"index\":0}}"), &halves), null);
    defer shot.deinit();
    std.debug.print("gm: coat by its map: left {d:.1}, right {d:.1}\n", .{ shot.luma(left, middle), shot.luma(right, middle) });
    try expect(shot.luma(right, middle) > shot.luma(left, middle) + 10);
}

test "gltf_material: sheen lights the edge of cloth and not its face" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.environment = sky;
    var cloth = spec(black, "\"KHR_materials_sheen\":{\"sheenColorFactor\":[0.2,0.4,1],\"sheenRoughnessFactor\":0.3}");
    cloth.shape = .ball;
    var bare = spec(black, "");
    bare.shape = .ball;
    const with = try stage.draw(cloth, null);
    defer with.deinit();
    const without = try stage.draw(bare, null);
    defer without.deinit();
    // The ball's edge is 0.31 of the picture from its middle.
    const edge = with.at(0.5 - 0.29, middle)[2] - without.at(0.5 - 0.29, middle)[2];
    const face = with.at(middle, middle)[2] - without.at(middle, middle)[2];
    std.debug.print("gm: sheen adds {d:.1} blue at the edge, {d:.1} on the face; the edge is {any}\n", .{ edge, face, whole(with.at(0.5 - 0.29, middle)) });
    try expect(edge > 25 and edge > face * 4);
    try expect(with.at(0.5 - 0.29, middle)[2] > with.at(0.5 - 0.29, middle)[0] + 20);
}

test "gltf_material: specular and the index of refraction set how much a plastic mirrors, and its colour" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.lamp = at_the_eye;
    const glossy = "\"baseColorFactor\":[0,0,0,1],\"metallicFactor\":0,\"roughnessFactor\":0.5";
    const plain = try centre(&stage, spec(glossy, ""), null);
    const none = try centre(&stage, spec(glossy, "\"KHR_materials_specular\":{\"specularFactor\":0}"), null);
    const red = try centre(&stage, spec(glossy, "\"KHR_materials_specular\":{\"specularColorFactor\":[1,0,0]}"), null);
    const water = try centre(&stage, spec(glossy, "\"KHR_materials_ior\":{\"ior\":1.2}"), null);
    const diamond = try centre(&stage, spec(glossy, "\"KHR_materials_ior\":{\"ior\":2.4}"), null);
    std.debug.print("gm: specular: plain {any}, none {any}, red {any}; index 1.2 {any}, 2.4 {any}\n", .{ whole(plain), whole(none), whole(red), whole(water), whole(diamond) });
    try expect(luma(none) < luma(plain) - 20);
    try expect(red[0] > luma(plain) - 4 and red[1] < luma(plain) - 20);
    try expect(luma(water) < luma(plain) - 10 and luma(diamond) > luma(plain) + 20);
    const named = try centre(&stage, spec(glossy, ""), .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 0.5, .ior = 2.4 });
    try expect(@abs(luma(named) - luma(diamond)) < 2);
}

test "gltf_material: anisotropy stretches the highlight along the grain, and its rotation turns it" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.lamp = at_the_eye;
    const metal = "\"baseColorFactor\":[0.6,0.6,0.6,1],\"metallicFactor\":1,\"roughnessFactor\":0.35";
    const round = try stage.draw(spec(metal, ""), null);
    defer round.deinit();
    const along = try stage.draw(spec(metal, "\"KHR_materials_anisotropy\":{\"anisotropyStrength\":0.8}"), null);
    defer along.deinit();
    const turned = try stage.draw(spec(metal, "\"KHR_materials_anisotropy\":{\"anisotropyStrength\":0.8,\"anisotropyRotation\":1.5707963}"), null);
    defer turned.deinit();
    const eighth = try stage.draw(spec(metal, "\"KHR_materials_anisotropy\":{\"anisotropyStrength\":0.8,\"anisotropyRotation\":0.7853982}"), null);
    defer eighth.deinit();
    std.debug.print("gm: highlight beside and above the middle: round {d:.1} {d:.1}, along u {d:.1} {d:.1}, turned {d:.1} {d:.1}; an eighth turn, up right {d:.1}, up left {d:.1}\n", .{
        round.luma(right, middle),  round.luma(middle, left),
        along.luma(right, middle),  along.luma(middle, left),
        turned.luma(right, middle), turned.luma(middle, left),
        eighth.luma(0.6, 0.4),      eighth.luma(0.4, 0.4),
    });
    try expect(@abs(round.luma(right, middle) - round.luma(middle, left)) < 6);
    try expect(along.luma(right, middle) > along.luma(middle, left) + 20);
    try expect(turned.luma(middle, left) > turned.luma(right, middle) + 20);
    // Counter-clockwise: the grain leans up to the right.
    try expect(eighth.luma(0.6, 0.4) > eighth.luma(0.4, 0.4) + 10);
}

test "gltf_material: a thin film colours the highlight by its thickness" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.lamp = at_the_eye;
    stage.lamp_power = 4;
    const dark = "\"baseColorFactor\":[0,0,0,1],\"metallicFactor\":0,\"roughnessFactor\":0.4";
    const plain = try centre(&stage, spec(dark, ""), null);
    const thin = try centre(&stage, spec(dark, "\"KHR_materials_iridescence\":{\"iridescenceFactor\":1,\"iridescenceIor\":1.8,\"iridescenceThicknessMaximum\":250}"), null);
    const thick = try centre(&stage, spec(dark, "\"KHR_materials_iridescence\":{\"iridescenceFactor\":1,\"iridescenceIor\":1.8,\"iridescenceThicknessMaximum\":400}"), null);
    const component = try centre(&stage, spec(dark, ""), .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 0.4, .iridescence = 1, .iridescence_ior = 1.8, .iridescence_thickness = 250 });
    std.debug.print("gm: film: none {any}, 250 nm {any}, 400 nm {any}\n", .{ whole(plain), whole(thin), whole(thick) });
    const spread = struct {
        fn of(rgb: [3]f32) f32 {
            return @max(rgb[0], rgb[1], rgb[2]) - @min(rgb[0], rgb[1], rgb[2]);
        }
    }.of;
    try expect(spread(plain) < 6);
    try expect(spread(thin) > 20 and spread(thick) > 20);
    var apart: f32 = 0;
    for (thin, thick) |a, b| apart = @max(apart, @abs(a - b));
    try expect(apart > 20);
    for (thin, component) |a, b| try expect(@abs(a - b) < 2);
}

test "gltf_material: glass shows what is behind it, blurred by its roughness and tinted by its depth" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.backdrop = true;
    const solid = try stage.draw(spec(white, ""), null);
    defer solid.deinit();
    const clear = try stage.draw(spec(white, "\"KHR_materials_transmission\":{\"transmissionFactor\":1}"), null);
    defer clear.deinit();
    std.debug.print("gm: glass: solid {any}, clear left {any} right {any}; beside it {any}\n", .{ whole(solid.at(left, middle)), whole(clear.at(left, middle)), whole(clear.at(right, middle)), whole(clear.at(0.06, middle)) });
    // The wall's own colours, as they are beside the pane, less what the two
    // faces of the glass mirror away.
    const red = clear.at(left, middle);
    const green = clear.at(right, middle);
    try expect(@abs(red[0] - clear.at(0.06, middle)[0]) < 12 and red[1] < 40);
    try expect(@abs(green[1] - clear.at(0.94, middle)[1]) < 12 and green[0] < 40);
    try expect(solid.at(left, middle)[1] > 40);
    // Whatever is not the glass is the same, the unlit walls too.
    const strip = rendered.size / 8 * 4;
    var beside: [2][rendered.size * strip]u8 = undefined;
    for (&beside, [_][]const u8{ solid.pixels, clear.pixels }) |*part, pixels| {
        for (0..rendered.size) |row| @memcpy(part[row * strip ..][0..strip], pixels[row * rendered.size * 4 ..][0..strip]);
    }
    try reference_picture.expectSame(&beside[0], &beside[1]);

    const frosted = try stage.draw(spec("\"metallicFactor\":0,\"roughnessFactor\":0.6", "\"KHR_materials_transmission\":{\"transmissionFactor\":1}"), null);
    defer frosted.deinit();
    const near = 0.47;
    std.debug.print("gm: the wall's green just left of its edge: clear {d:.1}, frosted {d:.1}\n", .{ clear.at(near, middle)[1], frosted.at(near, middle)[1] });
    try expect(frosted.at(near, middle)[1] > clear.at(near, middle)[1] + 40);

    // Two metres of a glass that lets half the red through after one.
    const tinted = "\"KHR_materials_transmission\":{\"transmissionFactor\":1},\"KHR_materials_ior\":{\"ior\":1},\"KHR_materials_volume\":{\"thicknessFactor\":2,\"attenuationDistance\":1,\"attenuationColor\":[0.5,1,1]}";
    const deep = try stage.draw(spec(white, tinted), null);
    defer deep.deinit();
    const named = try stage.draw(spec(white, ""), .{ .roughness = 0, .transmission = 1, .ior = 1, .thickness = 2, .attenuation_distance = 1, .attenuation_color = .{ 0.5, 1, 1, 1 } });
    defer named.deinit();
    std.debug.print("gm: two metres of blue glass: red {any}, green {any}; the component's {any}\n", .{ whole(deep.at(left, middle)), whole(deep.at(right, middle)), whole(named.at(left, middle)) });
    try expect(deep.at(left, middle)[0] < red[0] - 40);
    try expect(@abs(deep.at(right, middle)[1] - green[1]) < 14);
    try expect(@abs(deep.at(left, middle)[0] - named.at(left, middle)[0]) < 2);

    // A thick ball of diamond bends so far that each side shows the other's.
    var ball = spec(white, "\"KHR_materials_transmission\":{\"transmissionFactor\":1},\"KHR_materials_ior\":{\"ior\":2.4},\"KHR_materials_volume\":{\"thicknessFactor\":4}");
    ball.shape = .ball;
    const turned = try stage.draw(ball, null);
    defer turned.deinit();
    std.debug.print("gm: through a diamond ball: left {any}, right {any}\n", .{ whole(turned.at(0.3, middle)), whole(turned.at(0.7, middle)) });
    try expect(turned.at(0.3, middle)[1] > turned.at(0.3, middle)[0] and turned.at(0.7, middle)[0] > turned.at(0.7, middle)[1]);
}

test "gltf_material: light behind a leaf comes through it" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.lamp = .{ 0, 0, -2 };
    stage.lamp_power = 8;
    const leaf = "\"baseColorFactor\":[0.3,0.3,0.3,1],\"metallicFactor\":0,\"roughnessFactor\":1";
    const solid = try centre(&stage, spec(leaf, ""), null);
    const thin = try centre(&stage, spec(leaf, "\"KHR_materials_diffuse_transmission\":{\"diffuseTransmissionFactor\":0.6,\"diffuseTransmissionColorFactor\":[0.2,1,0.2]}"), null);
    const component = try centre(&stage, spec(leaf, ""), .{ .roughness = 1, .diffuse_transmission = 0.6, .diffuse_transmission_color = .{ 0.2, 1, 0.2, 1 } });
    std.debug.print("gm: lit from behind: solid {any}, a leaf {any}\n", .{ whole(solid), whole(thin) });
    try expect(thin[1] > solid[1] + 60 and thin[1] > thin[0] + 30);
    for (thin, component) |a, b| try expect(@abs(a - b) < 2);
}

test "gltf_material: the component's layers replace the file's, or join them when it keeps the base; a toon surface has none" {
    var stage: Stage = undefined;
    try stage.init();
    defer stage.deinit();
    stage.lamp = at_the_eye;
    const varnished = spec(black, "\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatRoughnessFactor\":0.3}");
    const own = luma(try centre(&stage, varnished, null));
    const plain = luma(try centre(&stage, spec(black, ""), null));
    const replaced = luma(try centre(&stage, varnished, .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 1 }));
    const kept = luma(try centre(&stage, varnished, .{ .keep_base = true }));
    const renamed = luma(try centre(&stage, varnished, .{ .keep_base = true, .clearcoat = 0.3, .clearcoat_roughness = 0.3 }));
    const toon = luma(try centre(&stage, varnished, .{ .keep_base = true, .model = .toon }));
    std.debug.print("gm: the file's coat {d:.1}, none {d:.1}; replaced {d:.1}, kept {d:.1}, a weaker one named {d:.1}, toon {d:.1}\n", .{ own, plain, replaced, kept, renamed, toon });
    try expect(own > plain + 30);
    try expect(@abs(replaced - plain) < 2 and @abs(kept - own) < 2);
    try expect(renamed > plain + 8 and renamed < own - 8);
    try expect(toon < own - 20);
}

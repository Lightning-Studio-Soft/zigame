//! **The inside-out sphere, as pixels** — the rendered half of the winding
//! contract (`scene/mesh/mesh_winding_tests.zig` is the geometric half,
//! docs/RENDERING.md -> "The winding contract" is the rule).
//!
//! Why this rig and not the usual 45-degree probe camera: the defect is only
//! legible from a viewpoint where the near side of the surface is the thing
//! being culled. The fixture is the `top_down_2d` template's own view — an
//! orthographic camera 14 m up looking straight down, its sun, its ground —
//! because that is where a person saw it: a gold pickup sunk 10 cm into the
//! floor drew as a RING with the ground visible through the middle, and a
//! pickup standing on the floor drew as a flat disc of one colour with no
//! highlight anywhere on it.
//!
//! The numbers, measured on an RTX 4080 SUPER (Vulkan) at 1280x720:
//!
//! | probe | inside-out | fixed |
//! | --- | --- | --- |
//! | sphere centre (804,488), sunk to y = -0.10 | its own shadow on the ground, (83, 85, 90) | gold, (208, 193, 137) |
//! | gold pixels in the 17.9 px disc | 0 of 997 | 892 (the cap above the floor is 17.11 px, so 919) |
//! | brightest pixel on a sphere at y = +0.35 | a flat (142, 124, 74) | a clipped (255, 255, 255) highlight |
//! | green pixels on the `cylinder` top cap | 0 of 2053 | 2034 |
//!
//! Needs a GPU; without an adapter it skips.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const gltf = @import("../assets/gltf.zig");
const fixtures = @import("../assets/fixtures.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");

const Vec = math.Vec;
const allocator = std.testing.allocator;

const width: u32 = 1280;
const height: u32 = 720;

/// Where the gold pickup sits in the template: 0.7 of a 0.5 m sphere, i.e. a
/// 0.35 m radius. Sunk to y = -0.10 it shows a cap of radius
/// `sqrt(0.35^2 - 0.10^2)` = 0.3354 m, which is 17.25 px at this camera.
const sphere_scale: f32 = 0.7;
const sphere_radius: f32 = 0.5 * sphere_scale;
const sphere_x: f32 = 3.2;
const sphere_z: f32 = 2.5;

/// The `top_down_2d` template's camera, exactly: 14 m up, rotated -90 degrees
/// about +X so it looks straight down with -Z as screen up, orthographic with
/// a half-height of 7 m.
fn topDownCamera() world_renderer.EntityCamera {
    const placed = Transform.ident
        .withRotation(math.vec3_right, math.toRadians(-90.0))
        .translate(math.vec3(0, 14, 0));
    return world_renderer.EntityCamera.fromTransform(placed, .{
        .mode = .orthographic,
        .ortho_size = 7,
        .near = 0.1,
        .far = 1000,
    });
}

/// A pixel of the readback image. Named rather than anonymous: three helpers
/// below take one, and two anonymous structs written the same way are two
/// different types.
const Pixel = struct { x: usize, y: usize };

/// Where `point` lands in the readback image (rows top to bottom). The same
/// projection the renderer uses, per the house rule in
/// `material_render_tests.zig`: a hand-counted pixel silently measures the
/// wrong thing the moment the camera moves.
fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec) Pixel {
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    const px = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
    const py = (1.0 - (ndc_y * 0.5 + 0.5)) * @as(f32, @floatFromInt(height));
    return .{
        .x = @intFromFloat(std.math.clamp(px, 1.0, @as(f32, @floatFromInt(width - 2)))),
        .y = @intFromFloat(std.math.clamp(py, 1.0, @as(f32, @floatFromInt(height - 2)))),
    };
}

/// How many pixels one metre covers, from the projection rather than from
/// arithmetic on the ortho size — the disc radii below are derived from it.
fn pixelsPerMetre(camera: *const world_renderer.EntityCamera) f32 {
    const origin = pixelOf(camera, math.vec3(0, 0, 0));
    const along = pixelOf(camera, math.vec3(1, 0, 0));
    return @floatFromInt(along.x - origin.x);
}

const Rgb = [3]u8;

fn rgbAt(pixels: []const u8, x: usize, y: usize) Rgb {
    const index = (y * width + x) * 4;
    return .{ pixels[index], pixels[index + 1], pixels[index + 2] };
}

/// Gold as the eye reads it: warm, and not the blue-grey `ground` preset
/// (0.42, 0.44, 0.48), whose channels run the other way.
fn isGold(rgb: Rgb) bool {
    return rgb[0] > @as(u16, rgb[1]) + 10 and rgb[1] > @as(u16, rgb[2]) + 20 and rgb[0] > 90;
}

/// The `green` preset (0.2, 0.8, 0.3): green well clear of both neighbours.
fn isGreen(rgb: Rgb) bool {
    return rgb[1] > @as(u16, rgb[0]) + 20 and rgb[1] > @as(u16, rgb[2]) + 20;
}

/// How many pixels inside `radius` of `centre` satisfy `predicate`, and how
/// many pixels the disc holds at all.
fn countInDisc(
    pixels: []const u8,
    centre: Pixel,
    radius: f32,
    predicate: *const fn (Rgb) bool,
) struct { hits: usize, total: usize } {
    var hits: usize = 0;
    var total: usize = 0;
    const span: isize = @intFromFloat(@ceil(radius));
    var dy: isize = -span;
    while (dy <= span) : (dy += 1) {
        var dx: isize = -span;
        while (dx <= span) : (dx += 1) {
            const fx: f32 = @floatFromInt(dx);
            const fy: f32 = @floatFromInt(dy);
            if (fx * fx + fy * fy > radius * radius) continue;
            const x = @as(isize, @intCast(centre.x)) + dx;
            const y = @as(isize, @intCast(centre.y)) + dy;
            if (x < 0 or y < 0 or x >= width or y >= height) continue;
            total += 1;
            if (predicate(rgbAt(pixels, @intCast(x), @intCast(y)))) hits += 1;
        }
    }
    return .{ .hits = hits, .total = total };
}

/// The brightest (highest Rec.709 luma) pixel inside `radius` of `centre`.
fn brightestInDisc(pixels: []const u8, centre: Pixel, radius: f32) Rgb {
    var best: Rgb = .{ 0, 0, 0 };
    var best_luma: f32 = -1;
    const span: isize = @intFromFloat(@ceil(radius));
    var dy: isize = -span;
    while (dy <= span) : (dy += 1) {
        var dx: isize = -span;
        while (dx <= span) : (dx += 1) {
            const fx: f32 = @floatFromInt(dx);
            const fy: f32 = @floatFromInt(dy);
            if (fx * fx + fy * fy > radius * radius) continue;
            const x = @as(isize, @intCast(centre.x)) + dx;
            const y = @as(isize, @intCast(centre.y)) + dy;
            if (x < 0 or y < 0 or x >= width or y >= height) continue;
            const rgb = rgbAt(pixels, @intCast(x), @intCast(y));
            const luma = 0.2126 * @as(f32, @floatFromInt(rgb[0])) +
                0.7152 * @as(f32, @floatFromInt(rgb[1])) +
                0.0722 * @as(f32, @floatFromInt(rgb[2]));
            if (luma > best_luma) {
                best_luma = luma;
                best = rgb;
            }
        }
    }
    return best;
}

/// The template's world: its ground, its sun, a gold `sphere` at `sphere_y`
/// and the green `cylinder` its finish line is made of.
fn topDownWorld(sphere_y: f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();

    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, Transform.ident.withScaleVec(math.vec3(3, 1, 3)));
    var ground_mesh = components.MeshRenderer{ .cast_shadows = false, .receive_shadows = true };
    ground_mesh.setMesh("plane");
    ground_mesh.setMaterial("ground");
    try world.setComponent(ground, components.MeshRenderer, ground_mesh);

    // The template's sun, quaternion and all: not axis-aligned, so it lights
    // the top of a sphere off-centre and a highlight has somewhere to be.
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{
        .position = math.vec3(0, 10, 0),
        .rotation = math.vec4(-0.4082, 0.2346, 0.1094, 0.8754),
        .scale = math.vec3_one,
    });
    try world.setComponent(sun, components.LightComponent, .{
        .kind = .directional,
        .color = math.vec4(1, 0.96, 0.9, 1),
        .intensity = 2,
        .cast_shadows = true,
    });

    const pickup = try world.createNamedEntity("Pickup");
    try world.setComponent(pickup, Transform, Transform.ident
        .translate(math.vec3(sphere_x, sphere_y, sphere_z))
        .withScale(sphere_scale));
    var pickup_mesh = components.MeshRenderer{};
    pickup_mesh.setMesh("sphere");
    pickup_mesh.setMaterial("gold");
    try world.setComponent(pickup, components.MeshRenderer, pickup_mesh);

    // The template's finish line: a unit cylinder at y = 0.4, so its top cap
    // is at y = 0.9 and is the ONLY part of it a top-down camera can see (the
    // side wall is exactly edge-on).
    const finish = try world.createNamedEntity("Finish");
    try world.setComponent(finish, Transform, Transform.ident.translate(math.vec3(5.5, 0.4, -5.5)));
    var finish_mesh = components.MeshRenderer{};
    finish_mesh.setMesh("cylinder");
    finish_mesh.setMaterial("green");
    try world.setComponent(finish, components.MeshRenderer, finish_mesh);

    return world;
}

fn renderTopDown(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = topDownCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, null);
}

test "a sphere seen from above is a lit ball, not a hole in the floor" {
    const device = try headless.sharedDevice();
    const camera = topDownCamera();
    const per_metre = pixelsPerMetre(&camera);

    // **Everything is measured and printed before anything is asserted.** All
    // four probes read the same defect from a different angle, and a reader
    // who has just broken the winding wants the whole table, not whichever
    // assertion happens to come first.

    // 1 + 2. Sunk 10 cm into the floor: the report.
    var sunk = try topDownWorld(-0.10);
    defer sunk.deinit();
    const pixels = try renderTopDown(device, &sunk);
    defer allocator.free(pixels);

    const centre = pixelOf(&camera, math.vec3(sphere_x, -0.10, sphere_z));
    const middle = rgbAt(pixels, centre.x, centre.y);
    // Inside out, this pixel is the GROUND seen through the sphere: the near
    // hemisphere's front faces are culled and the far one's are facing away,
    // so the middle of the ring is floor.
    const centre_is_gold = isGold(middle);

    // The cap that stands above the floor, and nothing else, should be gold:
    // `sqrt(r^2 - depth^2)` metres of it.
    const cap_radius_m = @sqrt(sphere_radius * sphere_radius - 0.10 * 0.10);
    const disc = countInDisc(pixels, centre, sphere_radius * per_metre, isGold);
    const gold: f32 = @floatFromInt(disc.hits);
    const wanted: f32 = std.math.pi * cap_radius_m * per_metre * cap_radius_m * per_metre;

    // 3. Resting ON the floor: the highlight. The other half of the symptom.
    // An inside-out sphere is not just dark, it is FLAT — every pixel of it
    // reads the same ambient-only colour, because what is being shaded is the
    // inside of the far side, whose normals all lean away from the eye. A
    // specular highlight is the proof the NEAR surface is the one being drawn.
    var resting = try topDownWorld(sphere_radius);
    defer resting.deinit();
    const lit = try renderTopDown(device, &resting);
    defer allocator.free(lit);

    const top = pixelOf(&camera, math.vec3(sphere_x, sphere_radius, sphere_z));
    const brightest = brightestInDisc(lit, top, sphere_radius * per_metre);

    // 4. The cylinder's top cap. Both of its caps were reversed too, and from
    // directly above the top cap is ALL there is to see: the side wall is
    // exactly edge-on and covers nothing, so a reversed cap means looking
    // straight through the object at the floor behind it.
    const cap = pixelOf(&camera, math.vec3(5.5, 0.9, -5.5));
    const green = countInDisc(lit, cap, 0.5 * per_metre, isGreen);
    const green_hits: f32 = @floatFromInt(green.hits);
    const green_total: f32 = @floatFromInt(green.total);

    std.debug.print("sphere centre ({d},{d}), sunk to y = -0.10: rgb ({d},{d},{d}) -- gold: {}\n", .{
        centre.x, centre.y, middle[0], middle[1], middle[2], centre_is_gold,
    });
    std.debug.print("gold in the {d:.1} px disc: {d} of {d} px (the cap above the floor is {d:.2} px, so {d:.0} px)\n", .{
        sphere_radius * per_metre, disc.hits, disc.total, cap_radius_m * per_metre, wanted,
    });
    std.debug.print("brightest pixel on the sphere resting at y = +{d:.2}: ({d},{d},{d})\n", .{
        sphere_radius, brightest[0], brightest[1], brightest[2],
    });
    std.debug.print("green on the cylinder's top cap at y = 0.9: {d} of {d} px\n", .{ green.hits, green.total });

    // Pin the fixture: this is the pixel every number above was measured at.
    try std.testing.expectApproxEqAbs(@as(f32, 805), @as(f32, @floatFromInt(centre.x)), 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 489), @as(f32, @floatFromInt(centre.y)), 1.0);
    try std.testing.expect(centre_is_gold);
    try std.testing.expect(gold > wanted * 0.85);
    try std.testing.expect(gold < wanted * 1.15);
    // The flat ambient reading of the inside-out version, measured: 140,122,73.
    try std.testing.expect(brightest[0] > 160);
    try std.testing.expect(brightest[1] > 140);
    try std.testing.expect(brightest[2] > 100);
    try std.testing.expect(green_hits > green_total * 0.9);
}

test "a mesh that arrives from a FILE owes the same winding contract" {
    // **The other consumer of the culled pipeline.** `assets/gltf.zig` builds
    // the same `Mesh` out of a file's own indices, so an inside-out model is
    // exactly the same defect arriving by a different door -- and the engine's
    // own cube fixture is what several render tests draw, with a comment in
    // `assets/fixtures.zig` claiming "CCW, outward normals" that nothing
    // checked. The census does not care where a mesh came from.
    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    var model = try gltf.parse(allocator, glb, null, null);
    defer model.deinit();
    try std.testing.expect(model.primitives.len > 0);
    for (model.primitives) |primitive| {
        const census = mesh_mod.windingCensus(&primitive.mesh);
        std.debug.print("gltf '{s}': {d} of {d} triangles outward, {d} INWARD, {d} degenerate\n", .{
            primitive.name, census.outward(), census.triangles, census.inward, census.degenerate,
        });
        try std.testing.expect(census.outward() > 0);
        try std.testing.expectEqual(@as(usize, 0), census.inward);
        try std.testing.expectEqual(@as(usize, 0), census.out_of_range);
    }
}

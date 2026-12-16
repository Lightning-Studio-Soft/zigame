//! Tests for `inspect_drawer.zig`, grouped to match its own three sections:
//! picking math (against a known camera and hand-placed spheres), the field →
//! widget mapping (exhaustive over every `FieldType`), and the drawer's state
//! machine (selection, the drawer's open/close, Esc, slide timing). None of
//! this touches dvui — the file is pure until `InspectDrawer.draw`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const layout = @import("layout.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const component_registry = @import("../ecs/component_registry.zig");
const serialization = @import("../scene/serialization.zig");
const scene_tree = @import("scene_tree.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const ops_mod = @import("../ops/ops.zig");
const context_mod = @import("context.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const MeshRenderer = components.MeshRenderer;
const FieldDescriptor = component_meta.FieldDescriptor;
const FieldType = component_meta.FieldType;
const ComponentRegistry = component_registry.ComponentRegistry;
const Selection = context_mod.Selection;
const Widget = inspect_drawer.Widget;

/// What `ops.spawn` does with a `components_json`, without a `Session`: parse
/// the object, then apply each component through the registry. Keeping the
/// palette's payloads on the same parser is the whole point of the tests below.
fn applyComponents(
    world: *World,
    registry: *const ComponentRegistry,
    entity: Entity,
    json: []const u8,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    var iterator = parsed.value.object.iterator();
    while (iterator.next()) |entry| {
        const meta = registry.getMetaByName(entry.key_ptr.*) orelse {
            std.debug.print("unknown component \"{s}\"\n", .{entry.key_ptr.*});
            return error.UnknownComponent;
        };
        const ptr = try world.ensureComponentByMeta(entity, meta);
        try serialization.applyComponentJson(meta, ptr, entry.value_ptr.*);
    }
}

fn meshEntity(world: *World, name: []const u8, mesh: []const u8, transform: Transform) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, transform);
    var renderer = MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, MeshRenderer, renderer);
    return entity;
}

/// A perspective camera at `pos` aimed at `target` — the same convention as
/// `preview_scene.FlyCamera`, rebuilt here so this file stays independent of
/// the dvui-drawing half of the module.
fn cameraAt(pos: math.Vec, target: math.Vec, aspect: f32) struct { view: math.Mat, proj: math.Mat } {
    const forward = math.normalize3(target - pos);
    return .{
        .view = math.lookAtRh(pos, pos + forward, math.vec3_up),
        .proj = math.perspectiveFovRh(math.toRadians(60.0), aspect, 0.1, 100.0),
    };
}

// ─── Picking ────────────────────────────────────────────────────────────────

test "rayThroughPixel aims down the camera's forward axis at the viewport center" {
    const cam = cameraAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0), 800.0 / 600.0);
    const ray = inspect_drawer.rayThroughPixel(cam.view, cam.proj, 800, 600, 400, 300);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ray.direction[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), ray.direction[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1), ray.direction[2], 1e-4);
    // The near point sits in front of the camera, on the way to the target.
    try std.testing.expect(ray.origin[2] < 5.0);
}

test "rayThroughPixel: screen left is -X for a camera looking down -Z" {
    const cam = cameraAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0), 800.0 / 600.0);
    const left = inspect_drawer.rayThroughPixel(cam.view, cam.proj, 800, 600, 100, 300);
    const right = inspect_drawer.rayThroughPixel(cam.view, cam.proj, 800, 600, 700, 300);
    try std.testing.expect(left.direction[0] < 0);
    try std.testing.expect(right.direction[0] > 0);
}

test "rayThroughPixel: screen top is +Y for a camera looking down -Z" {
    const cam = cameraAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0), 800.0 / 600.0);
    const top = inspect_drawer.rayThroughPixel(cam.view, cam.proj, 800, 600, 400, 50);
    const bottom = inspect_drawer.rayThroughPixel(cam.view, cam.proj, 800, 600, 400, 550);
    try std.testing.expect(top.direction[1] > 0);
    try std.testing.expect(bottom.direction[1] < 0);
}

test "raySphere hits a sphere ahead of the ray at the near distance" {
    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 0, 0), .direction = math.vec3(0, 0, -1) };
    const distance = inspect_drawer.raySphere(ray, math.vec3(0, 0, -10), 2).?;
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), distance, 1e-4);
}

test "raySphere misses a sphere off to the side" {
    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 0, 0), .direction = math.vec3(0, 0, -1) };
    try std.testing.expect(inspect_drawer.raySphere(ray, math.vec3(0, 5, -10), 1) == null);
}

test "raySphere starting inside the sphere reports the exit point" {
    const center = math.vec3(1, 2, 3);
    const ray = inspect_drawer.Ray{ .origin = center, .direction = math.vec3(1, 0, 0) };
    const distance = inspect_drawer.raySphere(ray, center, 2).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), distance, 1e-4);
}

test "raySphere behind the ray misses" {
    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 0, 0), .direction = math.vec3(0, 0, -1) };
    try std.testing.expect(inspect_drawer.raySphere(ray, math.vec3(0, 0, 10), 1) == null);
}

test "entitySphere reads a cube's Transform, unscaled" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const cube = try meshEntity(&world, "Cube", "cube", .{ .position = math.vec3(1, 2, 3) });

    const sphere = inspect_drawer.entitySphere(&world, cube).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), sphere.center[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), sphere.center[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3), sphere.center[2], 1e-5);
    try std.testing.expectApproxEqAbs(@sqrt(3.0) / 2.0, sphere.radius, 1e-5);
    try std.testing.expect(!sphere.ground);
}

test "entitySphere scales the radius by the largest scale lane" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const cube = try meshEntity(&world, "Big", "cube", .{ .scale = math.vec3(2, 1, 1) });
    const sphere = inspect_drawer.entitySphere(&world, cube).?;
    try std.testing.expectApproxEqAbs(@sqrt(3.0), sphere.radius, 1e-4);
}

test "entitySphere marks the plane primitive as ground" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const floor = try meshEntity(&world, "Floor", "plane", Transform.ident);
    const sphere = inspect_drawer.entitySphere(&world, floor).?;
    try std.testing.expect(sphere.ground);
    try std.testing.expectApproxEqAbs(world_renderer.plane_size * @sqrt(2.0) / 2.0, sphere.radius, 1e-4);
}

test "entitySphere is null for an invisible renderer or a missing Transform" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const hidden = try world.createNamedEntity("Hidden");
    try world.setComponent(hidden, Transform, Transform.ident);
    var hidden_renderer = MeshRenderer{};
    hidden_renderer.setMesh("cube");
    hidden_renderer.visible = false;
    try world.setComponent(hidden, MeshRenderer, hidden_renderer);
    try std.testing.expect(inspect_drawer.entitySphere(&world, hidden) == null);

    const bare = try world.createNamedEntity("Bare");
    var bare_renderer = MeshRenderer{};
    bare_renderer.setMesh("cube");
    try world.setComponent(bare, MeshRenderer, bare_renderer);
    try std.testing.expect(inspect_drawer.entitySphere(&world, bare) == null);
}

test "entitySphere falls back to unknown_mesh_radius for a glTF mesh" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const custom = try meshEntity(&world, "Custom", "assets/thing.glb", .{ .scale = math.vec3(2, 2, 2) });
    const sphere = inspect_drawer.entitySphere(&world, custom).?;
    try std.testing.expectApproxEqAbs(inspect_drawer.unknown_mesh_radius * 2.0, sphere.radius, 1e-5);
}

test "pick returns the nearest non-ground hit" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const near = try meshEntity(&world, "Near", "sphere", .{ .position = math.vec3(0, 0, -5) });
    _ = try meshEntity(&world, "Far", "sphere", .{ .position = math.vec3(0, 0, -10) });
    _ = try meshEntity(&world, "Floor", "plane", Transform.ident);

    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 0, 0), .direction = math.vec3(0, 0, -1) };
    try std.testing.expectEqual(near, inspect_drawer.pick(&world, ray).?);
}

test "pick prefers any non-ground hit over a nearer ground hit" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Floor", "plane", Transform.ident);
    const behind_floor = try meshEntity(&world, "Behind", "sphere", .{ .position = math.vec3(0, -2, 0) });

    // The background surface cannot mask an ordinary object.
    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 3, 0), .direction = math.vec3(0, -1, 0) };
    try std.testing.expectEqual(behind_floor, inspect_drawer.pick(&world, ray).?);
}

test "background deselection: the floor is a placement surface but not a click selection" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Floor", "plane", Transform.ident);
    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 3, 0), .direction = math.vec3(0, -1, 0) };
    try std.testing.expect(inspect_drawer.rayHit(&world, ray) != null);
    try std.testing.expect(inspect_drawer.pick(&world, ray) == null);
}

test "background deselection: a cube is picked by its transformed box rather than the gray area around it" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Floor", "plane", Transform.ident);
    const cube = try meshEntity(&world, "Player", "cube", .{ .position = math.vec3(0, 0.45, 0), .scale = math.vec3(0.7, 0.9, 0.7) });
    const down = math.vec3(0, -1, 0);
    try std.testing.expectEqual(cube, inspect_drawer.pick(&world, .{ .origin = math.vec3(0.3, 3, -0.3), .direction = down }).?);
    try std.testing.expect(inspect_drawer.pick(&world, .{ .origin = math.vec3(0.45, 3, -0.45), .direction = down }) == null);

    const parent = try world.createEntity();
    const rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), std.math.pi / 4.0);
    try world.setComponent(parent, Transform, .{ .position = math.vec3(2, 0, 3), .rotation = rotation, .scale = math.vec3(2, 1, 0.5) });
    try world.setParent(cube, parent);
    const composed = world.getComponent(parent, Transform).?.*;
    for ([_]f32{ 0.3, 0.45 }) |edge| {
        const local = math.vec3(edge, 3, -edge);
        const origin = composed.position + math.rotate(rotation, local * composed.scale);
        const picked = inspect_drawer.pick(&world, .{ .origin = origin, .direction = down });
        if (edge < 0.35) try std.testing.expectEqual(cube, picked.?) else try std.testing.expect(picked == null);
    }
}

test "visual quality: picking sky or beyond a finite floor clears selection" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const floor = try meshEntity(&world, "Floor", "plane", Transform.ident);
    try std.testing.expect(inspect_drawer.pick(&world, .{ .origin = math.vec3(0, 2, 0), .direction = math.vec3(0, 1, 0) }) == null);
    try std.testing.expect(inspect_drawer.pick(&world, .{ .origin = math.vec3(6, 2, 0), .direction = math.vec3(0, -1, 0) }) == null);
    try std.testing.expect(inspect_drawer.pick(&world, .{ .origin = math.vec3(0, 2, 0), .direction = math.vec3(0, -1, 0) }) == null);
    try std.testing.expect(inspect_drawer.rayHit(&world, .{ .origin = math.vec3(0, 2, 0), .direction = math.vec3(0, -1, 0) }) != null);
    const parent = try world.createEntity();
    try world.setComponent(parent, Transform, .{ .position = math.vec3(10, 0, 0), .scale = math.vec3(0.5, 1, 0.5) });
    try world.setParent(floor, parent);
    try std.testing.expect(inspect_drawer.pick(&world, .{ .origin = math.vec3(10, 2, 0), .direction = math.vec3(0, -1, 0) }) == null);
    try std.testing.expect(inspect_drawer.rayHit(&world, .{ .origin = math.vec3(10, 2, 0), .direction = math.vec3(0, -1, 0) }) != null);
    try std.testing.expect(inspect_drawer.pick(&world, .{ .origin = math.vec3(13, 2, 0), .direction = math.vec3(0, -1, 0) }) == null);
    try std.testing.expect(inspect_drawer.rayHit(&world, .{ .origin = math.vec3(13, 2, 0), .direction = math.vec3(0, -1, 0) }) == null);
}

test "pick returns null when the ray hits nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Cube", "cube", .{ .position = math.vec3(50, 50, 50) });
    const ray = inspect_drawer.Ray{ .origin = math.vec3(0, 0, 0), .direction = math.vec3(0, 0, -1) };
    try std.testing.expect(inspect_drawer.pick(&world, ray) == null);
}

test "projectSphere centers a sphere directly ahead of the camera" {
    const cam = cameraAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0), 800.0 / 600.0);
    const sphere = inspect_drawer.Sphere{ .center = math.vec3(0, 0, 0), .radius = 1 };
    const box = inspect_drawer.projectSphere(cam.view, cam.proj, 800, 600, sphere).?;
    try std.testing.expectApproxEqAbs(@as(f32, 400), box.x + box.w / 2, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 300), box.y + box.h / 2, 1.0);
    try std.testing.expect(box.w > 0 and box.h > 0);
}

test "a long flat cube's selection outline hugs the cube, not the sphere around it" {
    // Found by the Phase 13 live drive (2026-09-25): the 9 m walkway's outline
    // was a square 720 px across — the projection of its pick SPHERE — mostly
    // over empty space, while picking already used the cube's box.
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const walkway = try meshEntity(&world, "Walkway", "cube", .{ .position = math.vec3(0, 0, 0), .scale = math.vec3(9, 1, 3) });
    const cam = cameraAt(math.vec3(0, 0, 20), math.vec3(0, 0, 0), 800.0 / 600.0);
    const box = inspect_drawer.projectEntity(&world, walkway, cam.view, cam.proj, 800, 600).?;
    // Nine metres wide and one tall, seen from the front: a band, not a square.
    try std.testing.expect(box.w > 3 * box.h);
    // …and still around every corner of it.
    const view_proj = math.mul(cam.view, cam.proj);
    for ([_]f32{ -4.5, 4.5 }) |x| for ([_]f32{ -0.5, 0.5 }) |y| for ([_]f32{ -1.5, 1.5 }) |z| {
        const clip = math.mul(math.vec4(x, y, z, 1), view_proj);
        const screen_x = (clip[0] / clip[3] * 0.5 + 0.5) * 800;
        const screen_y = (1 - (clip[1] / clip[3] * 0.5 + 0.5)) * 600;
        try std.testing.expect(screen_x >= box.x - 0.5 and screen_x <= box.x + box.w + 0.5);
        try std.testing.expect(screen_y >= box.y - 0.5 and screen_y <= box.y + box.h + 0.5);
    };
}

test "projectSphere returns null for a sphere behind the camera" {
    const cam = cameraAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0), 800.0 / 600.0);
    const sphere = inspect_drawer.Sphere{ .center = math.vec3(0, 0, 20), .radius = 1 };
    try std.testing.expect(inspect_drawer.projectSphere(cam.view, cam.proj, 800, 600, sphere) == null);
}

test "meshRadius covers every primitive and falls back for unknown meshes" {
    try std.testing.expectApproxEqAbs(@sqrt(3.0) / 2.0, inspect_drawer.meshRadius("cube"), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), inspect_drawer.meshRadius("sphere"), 1e-5);
    try std.testing.expect(inspect_drawer.meshRadius("plane") > 7.0);
    try std.testing.expectApproxEqAbs(inspect_drawer.unknown_mesh_radius, inspect_drawer.meshRadius("assets/thing.glb"), 1e-5);
}

test "isGroundMesh is true only for the plane primitive" {
    try std.testing.expect(inspect_drawer.isGroundMesh("plane"));
    try std.testing.expect(!inspect_drawer.isGroundMesh("cube"));
}

// ─── The drop (`End`) ───────────────────────────────────────────────────────

test "entityBounds is the box the mesh really covers, plane included" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const floor = try meshEntity(&world, "Ground", "plane", Transform.ident);
    const box = inspect_drawer.entityBounds(&world, floor).?;
    // 10 m across, zero thick — nothing like the 7.07 m sphere the picker uses.
    try std.testing.expectApproxEqAbs(-world_renderer.plane_size / 2, box.min[0], 1e-5);
    try std.testing.expectApproxEqAbs(world_renderer.plane_size / 2, box.max[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), box.min[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), box.max[1], 1e-5);

    const crate = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(0, 3, 0) });
    const crate_box = inspect_drawer.entityBounds(&world, crate).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), crate_box.min[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), crate_box.max[1], 1e-5);
}

test "a crate above a plane lands on the plane, at plane y plus half its height" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const floor = try meshEntity(&world, "Ground", "plane", Transform.ident);
    const crate = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(0, 3, 0) });

    // The counter-example, kept so nobody puts the spheres back: the ground's
    // pick sphere is 7.07 m and the crate's centre is inside it, so `raySphere`
    // hands back the sphere's UNDERSIDE and the drop ends up below the floor.
    const ground_sphere = inspect_drawer.entitySphere(&world, floor).?;
    const crate_sphere = inspect_drawer.entitySphere(&world, crate).?;
    const sphere_hit = inspect_drawer.raySphere(
        .{ .origin = crate_sphere.center, .direction = math.vec3(0, -1, 0) },
        ground_sphere.center,
        ground_sphere.radius,
    ).?;
    try std.testing.expect(3 - (sphere_hit - crate_sphere.radius) < -5);

    // ⚠ The regression: with bounding spheres the crate started INSIDE the
    // ground's 7.07 m sphere, `raySphere` reported the sphere's underside, and
    // `End` put it at y = −5.9849 (measured on the gate run 2026-09-04).
    switch (inspect_drawer.dropToSurface(&world, crate, &.{})) {
        .fall => |distance| {
            try std.testing.expectApproxEqAbs(@as(f32, 2.5), distance, 1e-5);
            // 3 − 2.5 = 0.5: the crate's bottom on the plane's surface.
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), 3 - distance, 1e-5);
        },
        else => return error.TestExpectedAFall,
    }
}

test "a crate already resting on the plane does not move" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Ground", "plane", Transform.ident);
    const crate = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(0, 0.5, 0) });
    try std.testing.expectEqual(
        inspect_drawer.Drop.resting,
        inspect_drawer.dropToSurface(&world, crate, &.{}),
    );
}

test "a crate with nothing below it says so, rather than falling through the world" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Ground", "plane", Transform.ident);
    // Past the finite quad's edge (the plane is 10 m across, so ±5 m). The old
    // bounding sphere reached 7.07 m and would have caught this.
    const crate = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(20, 3, 0) });
    try std.testing.expectEqual(
        inspect_drawer.Drop.nothing,
        inspect_drawer.dropToSurface(&world, crate, &.{}),
    );

    // And an empty world has nothing to land on at all.
    var bare = World.init(std.testing.allocator);
    defer bare.deinit();
    const alone = try meshEntity(&bare, "Alone", "cube", .{ .position = math.vec3(0, 5, 0) });
    try std.testing.expectEqual(
        inspect_drawer.Drop.nothing,
        inspect_drawer.dropToSurface(&bare, alone, &.{}),
    );
}

test "the drop lands on the first surface below, never on one it is inside" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Ground", "plane", Transform.ident);
    // A platform whose top is at y = 2.
    _ = try meshEntity(&world, "Platform", "cube", .{
        .position = math.vec3(0, 1, 0),
        .scale = math.vec3(4, 2, 4),
    });
    const crate = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(0, 6, 0) });
    switch (inspect_drawer.dropToSurface(&world, crate, &.{})) {
        // 5.5 (the crate's bottom) down to 2 (the platform's top), not to the
        // ground at 0 and not to the platform's underside at 0.
        .fall => |distance| try std.testing.expectApproxEqAbs(@as(f32, 3.5), distance, 1e-5),
        else => return error.TestExpectedAFall,
    }

    // Buried inside a RAISED slab (spanning y 5–7, well clear of the ground):
    // the box it is standing in is not a surface to land on, so the answer is
    // the ground 2.5 m down and never that box's underside 0.5 m down.
    _ = try meshEntity(&world, "Slab", "cube", .{
        .position = math.vec3(3.5, 6, 0),
        .scale = math.vec3(4, 2, 4),
    });
    const buried = try meshEntity(&world, "Buried", "cube", .{ .position = math.vec3(3.5, 6, 0) });
    switch (inspect_drawer.dropToSurface(&world, buried, &.{})) {
        .fall => |distance| try std.testing.expectApproxEqAbs(@as(f32, 5.5), distance, 1e-5),
        else => return error.TestExpectedAFall,
    }
}

test "a drop never crosses more than max_drop metres" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Ground", "plane", Transform.ident);
    const far = try meshEntity(&world, "Far", "cube", .{
        .position = math.vec3(0, inspect_drawer.max_drop + 50, 0),
    });
    try std.testing.expectEqual(
        inspect_drawer.Drop.nothing,
        inspect_drawer.dropToSurface(&world, far, &.{}),
    );
}

test "the drop skips the rest of the selection and the caster's own children" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Ground", "plane", Transform.ident);
    const pile = try meshEntity(&world, "Pile", "cube", .{ .position = math.vec3(0, 4, 0) });
    const child = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(0, -2, 0) });
    try world.setParent(child, pile);

    // The child hangs 2 m under the pile; the pile must fall to the GROUND, not
    // land on the crate it carries.
    switch (inspect_drawer.dropToSurface(&world, pile, &.{})) {
        .fall => |distance| try std.testing.expectApproxEqAbs(@as(f32, 3.5), distance, 1e-5),
        else => return error.TestExpectedAFall,
    }

    // Two crates dropped together do not stack onto each other either.
    const first = try meshEntity(&world, "A", "cube", .{ .position = math.vec3(3, 5, 0) });
    const second = try meshEntity(&world, "B", "cube", .{ .position = math.vec3(3, 3, 0) });
    const together = [_]Entity{ first, second };
    switch (inspect_drawer.dropToSurface(&world, first, &together)) {
        .fall => |distance| try std.testing.expectApproxEqAbs(@as(f32, 4.5), distance, 1e-5),
        else => return error.TestExpectedAFall,
    }
}

test "a scaled plane is still tested as the quad it is" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    // Half size (5 m across, so ±2.5) and lifted to y = 1.
    _ = try meshEntity(&world, "Ledge", "plane", .{
        .position = math.vec3(0, 1, 0),
        .scale = math.vec3(0.5, 1, 0.5),
    });
    const over = try meshEntity(&world, "Over", "cube", .{ .position = math.vec3(2, 5, 0) });
    switch (inspect_drawer.dropToSurface(&world, over, &.{})) {
        .fall => |distance| try std.testing.expectApproxEqAbs(@as(f32, 3.5), distance, 1e-5),
        else => return error.TestExpectedAFall,
    }
    // 3 m out is past the scaled quad's edge.
    const past = try meshEntity(&world, "Past", "cube", .{ .position = math.vec3(3, 5, 0) });
    try std.testing.expectEqual(
        inspect_drawer.Drop.nothing,
        inspect_drawer.dropToSurface(&world, past, &.{}),
    );
}

test "a sphere is dropped onto a sphere, not onto its bounding box" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    _ = try meshEntity(&world, "Ball", "sphere", Transform.ident);
    // Straight over the middle: the top of a 0.5 m sphere is y = 0.5.
    const dropped = try meshEntity(&world, "Drop", "sphere", .{ .position = math.vec3(0, 4, 0) });
    switch (inspect_drawer.dropToSurface(&world, dropped, &.{})) {
        .fall => |distance| try std.testing.expectApproxEqAbs(@as(f32, 3.0), distance, 1e-4),
        else => return error.TestExpectedAFall,
    }
    // Off to the side by 0.4 m the sphere's surface is lower, so the fall is
    // longer — a box would have answered the same 3.0 for both.
    const beside = try meshEntity(&world, "Beside", "sphere", .{ .position = math.vec3(0.4, 4, 0) });
    switch (inspect_drawer.dropToSurface(&world, beside, &.{})) {
        .fall => |distance| try std.testing.expect(distance > 3.15),
        else => return error.TestExpectedAFall,
    }
}

// ─── Field → widget mapping ─────────────────────────────────────────────────

fn descriptor(field_type: FieldType, min: f64, max: f64) FieldDescriptor {
    return .{ .name = "f", .field_type = field_type, .min = min, .max = max };
}

test "widgetFor maps every FieldType, numeric ranges only with two finite bounds" {
    const inf = std.math.inf(f64);
    try std.testing.expectEqual(Widget.number, inspect_drawer.widgetFor(&descriptor(.float, -inf, inf)));
    try std.testing.expectEqual(Widget.number_range, inspect_drawer.widgetFor(&descriptor(.float, -10, 10)));
    try std.testing.expectEqual(Widget.number, inspect_drawer.widgetFor(&descriptor(.float, -10, inf)));
    try std.testing.expectEqual(Widget.integer, inspect_drawer.widgetFor(&descriptor(.int, -inf, inf)));
    try std.testing.expectEqual(Widget.integer_range, inspect_drawer.widgetFor(&descriptor(.int, 0, 100)));
    try std.testing.expectEqual(Widget.toggle, inspect_drawer.widgetFor(&descriptor(.bool, -inf, inf)));
    try std.testing.expectEqual(Widget.vector, inspect_drawer.widgetFor(&descriptor(.vec2, -inf, inf)));
    try std.testing.expectEqual(Widget.vector, inspect_drawer.widgetFor(&descriptor(.vec3, -inf, inf)));
    try std.testing.expectEqual(Widget.vector, inspect_drawer.widgetFor(&descriptor(.vec4, -inf, inf)));
    try std.testing.expectEqual(Widget.color, inspect_drawer.widgetFor(&descriptor(.color, -inf, inf)));
    try std.testing.expectEqual(Widget.text, inspect_drawer.widgetFor(&descriptor(.string, -inf, inf)));
    try std.testing.expectEqual(Widget.choice, inspect_drawer.widgetFor(&descriptor(.enum_field, -inf, inf)));
    try std.testing.expectEqual(Widget.entity_ref, inspect_drawer.widgetFor(&descriptor(.entity, -inf, inf)));
}

test "hasRange requires two finite bounds with max strictly above min" {
    const inf = std.math.inf(f64);
    try std.testing.expect(!inspect_drawer.hasRange(&descriptor(.float, -inf, inf)));
    try std.testing.expect(!inspect_drawer.hasRange(&descriptor(.float, 0, 0)));
    try std.testing.expect(!inspect_drawer.hasRange(&descriptor(.float, 5, -5)));
    try std.testing.expect(inspect_drawer.hasRange(&descriptor(.float, 0, 1)));
}

test "fieldLabel prefers display_name, falls back to the field name" {
    const named = FieldDescriptor{ .name = "hp", .display_name = "Health", .field_type = .float };
    try std.testing.expectEqualStrings("Health", inspect_drawer.fieldLabel(&named));
    const bare = FieldDescriptor{ .name = "hp", .field_type = .float };
    try std.testing.expectEqualStrings("hp", inspect_drawer.fieldLabel(&bare));
}

// ─── The drawer's state machine ─────────────────────────────────────────────

test "State.select and selectAndOpen" {
    var state = inspect_drawer.State{};
    try std.testing.expect(state.selected() == null);

    state.select(7);
    try std.testing.expectEqual(@as(?Entity, 7), state.selected());
    try std.testing.expect(!state.open);

    state.selectAndOpen(9);
    try std.testing.expectEqual(@as(?Entity, 9), state.selected());
    try std.testing.expect(state.open);

    state.select(null);
    try std.testing.expect(state.selected() == null);
}

test "State.addSelected and toggleSelected drive the shared Selection" {
    var state = inspect_drawer.State{};
    state.select(3);
    state.addSelected(4);
    try std.testing.expectEqual(@as(usize, 2), state.selection.count());
    // The drawer edits the newest one; the rest become the "+N more" chip.
    try std.testing.expectEqual(@as(?Entity, 4), state.selected());
    state.toggleSelected(4);
    try std.testing.expectEqual(@as(usize, 1), state.selection.count());
    try std.testing.expectEqual(@as(?Entity, 3), state.selected());
    // A plain click replaces the whole set, never adds to it.
    state.select(9);
    try std.testing.expectEqual(@as(usize, 1), state.selection.count());
}

test "State.toggle flips open" {
    var state = inspect_drawer.State{};
    state.toggle();
    try std.testing.expect(state.open);
    state.toggle();
    try std.testing.expect(!state.open);
}

test "State.escape closes the drawer before it clears the selection" {
    var state = inspect_drawer.State{ .open = true };
    state.select(3);
    try std.testing.expect(state.escape());
    try std.testing.expect(!state.open);
    try std.testing.expectEqual(@as(?Entity, 3), state.selected());

    try std.testing.expect(state.escape());
    try std.testing.expect(state.selected() == null);

    try std.testing.expect(!state.escape());
}

test "State.validate drops a selection whose entity is gone" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const kept = try world.createEntity();
    const doomed = try world.createEntity();

    var state = inspect_drawer.State{};
    state.select(kept);
    state.addSelected(doomed);
    state.validate(&world);
    try std.testing.expectEqual(@as(usize, 2), state.selection.count());

    world.destroyEntity(doomed);
    state.validate(&world);
    try std.testing.expectEqual(@as(usize, 1), state.selection.count());
    try std.testing.expectEqual(@as(?Entity, kept), state.selected());
}

test "InspectDrawer.advance slides fully open and fully closed, clamped" {
    var drawer = inspect_drawer.InspectDrawer{};
    try std.testing.expect(!drawer.visible());

    drawer.state.open = true;
    drawer.advance(inspect_drawer.slide_seconds);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), drawer.reveal, 1e-5);
    try std.testing.expectApproxEqAbs(inspect_drawer.width, drawer.coverWidth(), 1e-4);
    try std.testing.expect(drawer.visible());

    // Overshooting the duration still clamps at the target.
    drawer.advance(inspect_drawer.slide_seconds * 10);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), drawer.reveal, 1e-5);

    drawer.state.open = false;
    drawer.advance(inspect_drawer.slide_seconds * 10);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), drawer.reveal, 1e-5);
    try std.testing.expect(!drawer.visible());
}

test "InspectDrawer.advance moves proportionally to dt" {
    var drawer = inspect_drawer.InspectDrawer{};
    drawer.state.open = true;
    drawer.advance(inspect_drawer.slide_seconds / 2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), drawer.reveal, 1e-4);
}

test "InspectDrawer.selectionLabel names the selected entity and clears with it" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const cube = try world.createNamedEntity("Cube");

    var drawer = inspect_drawer.InspectDrawer{};
    try std.testing.expect(drawer.selectionLabel() == null);

    drawer.state.select(cube);
    drawer.refreshLabel(&world);
    var buffer: [32]u8 = undefined;
    const expected = std.fmt.bufPrint(&buffer, "Cube · {d}", .{cube}) catch unreachable;
    try std.testing.expectEqualStrings(expected, drawer.selectionLabel().?);

    drawer.state.select(null);
    drawer.refreshLabel(&world);
    try std.testing.expect(drawer.selectionLabel() == null);
}

test "the entity picker offers every entity in a scene, not the first 64" {
    // The cap was 64, and hitting it looked exactly like the entity you wanted
    // not existing: the dropdown simply did not list it, with nothing said.
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const count = 500;
    var names: [count][8]u8 = undefined;
    for (0..count) |index| {
        const name = try std.fmt.bufPrint(&names[index], "E{d}", .{index});
        _ = try world.createNamedEntity(name);
    }

    var drawer = inspect_drawer.InspectDrawer{};
    const offered = drawer.fillEntityChoices(&world);
    // "(none)" plus every entity.
    try std.testing.expectEqual(@as(usize, count + 1), offered);
    try std.testing.expect(count + 1 <= inspect_drawer.entity_pick_limit);
    try std.testing.expectEqualStrings("(none)", drawer.entity_names[0]);
    try std.testing.expectEqualStrings("E499", drawer.entity_names[count]);
}

// ─── The add palette ────────────────────────────────────────────────────────

test "every palette entry spawns a valid scene component object" {
    // The palette's payloads are hand-written JSON, and the only thing standing
    // between a typo and a broken `+` button is this test: each one goes through
    // the very parser `ops.spawn` uses.
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    for (inspect_drawer.palette) |entry| {
        var buffer: [inspect_drawer.palette_json_bytes]u8 = undefined;
        const json = try inspect_drawer.spawnJson(entry, null, &buffer);
        const entity = try world.createNamedEntity(entry.base_name);
        applyComponents(&world, &registry, entity, json) catch |err| {
            std.debug.print("palette entry {s}: {s}\nJSON: {s}\n", .{ entry.title, @errorName(err), json });
            return err;
        };
        // World objects use the gizmo; screen widgets use their own 2D layout.
        try std.testing.expectEqual(!entry.screen_space, world.hasComponent(entity, Transform));
    }
}

test "a palette spawn lands at the placement point, or at the origin" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const cube = inspect_drawer.palette[1];
    try std.testing.expectEqual(inspect_drawer.PaletteKind.cube, cube.kind);

    var buffer: [inspect_drawer.palette_json_bytes]u8 = undefined;
    const at_origin = try inspect_drawer.spawnJson(cube, null, &buffer);
    const first = try world.createNamedEntity("Cube");
    try applyComponents(&world, &registry, first, at_origin);
    const origin_transform = world.getComponent(first, Transform).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), origin_transform.position[0], 1e-6);

    var placed_buffer: [inspect_drawer.palette_json_bytes]u8 = undefined;
    const placed_json = try inspect_drawer.spawnJson(cube, math.vec3(1.5, 2.25, -3), &placed_buffer);
    const second = try world.createNamedEntity("Cube_2");
    try applyComponents(&world, &registry, second, placed_json);
    const placed = world.getComponent(second, Transform).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), placed.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.25), placed.position[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -3), placed.position[2], 1e-5);

    // The mesh came along with the placement.
    const renderer = world.getComponent(second, MeshRenderer).?;
    try std.testing.expectEqualStrings("cube", renderer.getMesh());
}

test "the sun keeps its angle and the new camera is inactive" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    for (inspect_drawer.palette) |entry| {
        var buffer: [inspect_drawer.palette_json_bytes]u8 = undefined;
        const json = try inspect_drawer.spawnJson(entry, null, &buffer);
        const entity = try world.createNamedEntity(entry.base_name);
        try applyComponents(&world, &registry, entity, json);
        switch (entry.kind) {
            .sun => {
                // A directional light aimed straight down -Z lights nothing you
                // can see; the template's 45-degree tilt comes with it.
                const transform = world.getComponent(entity, Transform).?;
                try std.testing.expect(@abs(transform.rotation[0]) > 0.3);
                try std.testing.expectEqual(
                    components.LightKind.directional,
                    world.getComponent(entity, components.LightComponent).?.kind,
                );
            },
            .point_light => try std.testing.expectEqual(
                components.LightKind.point,
                world.getComponent(entity, components.LightComponent).?.kind,
            ),
            // A second ACTIVE camera would silently take over the game view.
            .camera => try std.testing.expect(!world.getComponent(entity, components.CameraComponent).?.active),
            else => {},
        }
    }
}

test "palette titles and names are unique, and every kind is offered" {
    var seen: std.EnumSet(inspect_drawer.PaletteKind) = .empty;
    for (inspect_drawer.palette, 0..) |entry, index| {
        try std.testing.expect(!seen.contains(entry.kind));
        seen.insert(entry.kind);
        try std.testing.expect(entry.title.len > 0);
        try std.testing.expect(entry.hint.len > 0);
        try std.testing.expect(entry.base_name.len > 0);
        for (inspect_drawer.palette[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, entry.title, other.title));
        }
    }
    try std.testing.expectEqual(seen.count(), inspect_drawer.palette.len);
}

// ─── The tree's scroll window ───────────────────────────────────────────────

test "visibleRowWindow builds only the rows on screen, plus the overscan" {
    // 5,000 rows must not become 5,000 dvui widgets: the list draws the window
    // and two spacers, so the scrollbar still reflects the whole tree.
    // Everything here is in ROWS, from `row_height`: a window that only holds
    // when a row is 22 px tall is a test of a constant, not of the arithmetic.
    const row = inspect_drawer.row_height;
    const viewport = row * 10;
    const window = inspect_drawer.visibleRowWindow(0, viewport, 5000);
    try std.testing.expectEqual(@as(usize, 0), window.first);
    try std.testing.expect(window.last <= 24);
    try std.testing.expect(window.last >= 10);

    const scrolled = inspect_drawer.visibleRowWindow(row * 100, viewport, 5000);
    try std.testing.expect(scrolled.first > 90);
    try std.testing.expect(scrolled.last - scrolled.first <= 24);
}

test "visibleRowWindow never runs past the end, and copes with an empty tree" {
    const row = inspect_drawer.row_height;
    const viewport = row * 10;
    try std.testing.expectEqual(@as(usize, 0), inspect_drawer.visibleRowWindow(0, viewport, 0).first);
    try std.testing.expectEqual(@as(usize, 0), inspect_drawer.visibleRowWindow(0, viewport, 0).last);

    const short = inspect_drawer.visibleRowWindow(0, viewport, 4);
    try std.testing.expectEqual(@as(usize, 0), short.first);
    try std.testing.expectEqual(@as(usize, 4), short.last);

    // Scrolled to the bottom of a long list.
    const bottom = inspect_drawer.visibleRowWindow(5000 * row - viewport, viewport, 5000);
    try std.testing.expectEqual(@as(usize, 5000), bottom.last);
    try std.testing.expect(bottom.first < 5000);
}

test "visibleRowWindow shows a screenful before the scroll area has measured itself" {
    // Frame one: the viewport height is still zero. Drawing nothing would blink
    // the tree empty every time the drawer opens.
    const first_frame = inspect_drawer.visibleRowWindow(0, 0, 5000);
    try std.testing.expectEqual(@as(usize, 0), first_frame.first);
    try std.testing.expect(first_frame.last > 4);
}

// ─── Row clicks, the eye and Delete ─────────────────────────────────────────

test "a plain row click replaces the set; Ctrl toggles; Shift takes the range" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: scene_tree.SceneTree = .{};
    defer tree.deinit(std.testing.allocator);

    var entities: [5]Entity = undefined;
    for (0..5) |index| {
        var name_buffer: [8]u8 = undefined;
        entities[index] = try world.createNamedEntity(try std.fmt.bufPrint(&name_buffer, "E{d}", .{index}));
    }
    try tree.build(std.testing.allocator, &world, &components.builtin_metas, "");

    var selection: Selection = .{};
    var anchor: ?Entity = null;

    anchor = inspect_drawer.applyRowClick(&tree, &selection, anchor, entities[1], .{});
    try std.testing.expectEqualSlices(Entity, &.{entities[1]}, selection.slice());
    try std.testing.expectEqual(@as(?Entity, entities[1]), anchor);

    // Shift takes everything between the anchor and the row clicked.
    anchor = inspect_drawer.applyRowClick(&tree, &selection, anchor, entities[3], .{ .shift = true });
    try std.testing.expectEqualSlices(Entity, &.{ entities[1], entities[2], entities[3] }, selection.slice());
    try std.testing.expectEqual(@as(?Entity, entities[3]), selection.primary());
    // The anchor did NOT move, so shift-clicking back shrinks the range.
    try std.testing.expectEqual(@as(?Entity, entities[1]), anchor);
    anchor = inspect_drawer.applyRowClick(&tree, &selection, anchor, entities[2], .{ .shift = true });
    try std.testing.expectEqualSlices(Entity, &.{ entities[1], entities[2] }, selection.slice());

    // Ctrl adds one that is not in the range...
    anchor = inspect_drawer.applyRowClick(&tree, &selection, anchor, entities[4], .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 3), selection.count());
    // ...and removes one that is.
    anchor = inspect_drawer.applyRowClick(&tree, &selection, anchor, entities[1], .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 2), selection.count());
    try std.testing.expect(!selection.isSelected(entities[1]));

    // A plain click still wipes the set.
    _ = inspect_drawer.applyRowClick(&tree, &selection, anchor, entities[0], .{});
    try std.testing.expectEqualSlices(Entity, &.{entities[0]}, selection.slice());
}

test "the first Shift-click with no anchor just adds, rather than doing nothing" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var tree: scene_tree.SceneTree = .{};
    defer tree.deinit(std.testing.allocator);
    const first = try world.createNamedEntity("A");
    const second = try world.createNamedEntity("B");
    try tree.build(std.testing.allocator, &world, &components.builtin_metas, "");

    var selection: Selection = .{};
    selection.set(first);
    const anchor = inspect_drawer.applyRowClick(&tree, &selection, null, second, .{ .shift = true });
    try std.testing.expectEqual(@as(usize, 2), selection.count());
    try std.testing.expectEqual(@as(?Entity, second), anchor);
}

test "the eye writes a MeshRenderer partial update the serializer accepts" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const crate = try world.createNamedEntity("Crate");
    var renderer = MeshRenderer{};
    renderer.setMesh("cube");
    try world.setComponent(crate, MeshRenderer, renderer);

    const meta = registry.getMetaByName("MeshRenderer").?;
    const ptr = try world.ensureComponentByMeta(crate, meta);
    var diag = serialization.Diag{};
    try serialization.applyComponentJsonText(std.testing.allocator, meta, ptr, inspect_drawer.visibleJson(false), &diag);
    try std.testing.expect(!world.getComponent(crate, MeshRenderer).?.visible);
    // The mesh name survived: it is a PARTIAL update, not a replacement.
    try std.testing.expectEqualStrings("cube", world.getComponent(crate, MeshRenderer).?.getMesh());

    try serialization.applyComponentJsonText(std.testing.allocator, meta, ptr, inspect_drawer.visibleJson(true), &diag);
    try std.testing.expect(world.getComponent(crate, MeshRenderer).?.visible);
}

test "Delete arms for a window and then disarms" {
    // The first click only arms; nothing is destroyed until a second click
    // inside the window.
    try std.testing.expect(!inspect_drawer.deleteArmed(100, -1000));
    try std.testing.expect(inspect_drawer.deleteArmed(100, 100));
    try std.testing.expect(inspect_drawer.deleteArmed(101, 100));
    try std.testing.expect(!inspect_drawer.deleteArmed(200, 100));
}

test "the Delete button says how many it will take" {
    var buffer: [40]u8 = undefined;
    try std.testing.expectEqualStrings("Delete entity", inspect_drawer.deleteCaption(&buffer, 1, false));
    try std.testing.expectEqualStrings("Delete 4 entities", inspect_drawer.deleteCaption(&buffer, 4, false));
    try std.testing.expectEqualStrings("Confirm delete", inspect_drawer.deleteCaption(&buffer, 1, true));
    try std.testing.expectEqualStrings("Confirm delete of 4", inspect_drawer.deleteCaption(&buffer, 4, true));
}

test "scrollToRow only moves when the row is off screen, and stops at the ends" {
    // A viewport of exactly ten rows, whatever a row is.
    const row = inspect_drawer.row_height;
    const viewport = row * 10;
    try std.testing.expectApproxEqAbs(@as(f32, 0), inspect_drawer.scrollToRow(0, viewport, 3, 100), 1e-4);
    // Below the fold: bring it to the bottom edge, not to the top.
    try std.testing.expectApproxEqAbs(row * 15 - viewport + row, inspect_drawer.scrollToRow(0, viewport, 15, 100), 1e-4);
    // Above: bring it to the top edge.
    try std.testing.expectApproxEqAbs(row * 4, inspect_drawer.scrollToRow(row * 10, viewport, 4, 100), 1e-4);
    // The last row cannot scroll past the end of the list.
    const at_end = inspect_drawer.scrollToRow(0, viewport, 99, 100);
    try std.testing.expectApproxEqAbs(100 * row - viewport, at_end, 1e-4);
    // An empty tree is a no-op rather than a divide by nothing.
    try std.testing.expectApproxEqAbs(@as(f32, 7), inspect_drawer.scrollToRow(7, viewport, 0, 0), 1e-4);
}

// ─── Reparent targets ───────────────────────────────────────────────────────

test "the tree scrolls to the primary when something outside it moves the selection" {
    // Nothing selected: nowhere to go.
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.followTarget(null, null));
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.followTarget(4, null));
    // First selection, and every later change: follow it.
    try std.testing.expectEqual(@as(?Entity, 4), inspect_drawer.followTarget(null, 4));
    try std.testing.expectEqual(@as(?Entity, 9), inspect_drawer.followTarget(4, 9));
    // Already there: no scroll, so a click on a visible row does not jump the
    // list under the pointer.
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.followTarget(4, 4));

    // …and what the scroll then does is `scrollToRow`, which only moves when
    // the row is off screen. A palette add appends the new row at the bottom of
    // a long tree: 40 rows of 22 px in a 208 px viewport scrolled to the top.
    const moved = inspect_drawer.scrollToRow(0, 208, 39, 40);
    try std.testing.expect(moved > 0);
    // The last row is now inside the viewport.
    try std.testing.expect(39 * 22 + 22 <= moved + 208 + 0.01);
    // A row already on screen does not move it.
    try std.testing.expectEqual(moved, inspect_drawer.scrollToRow(moved, 208, 39, 40));

    // ⚠ …and the follow is not one-shot. On the frame a hidden list comes back
    // dvui has forgotten the scroll area's size, and the container clamps any
    // offset we write straight back to zero; a follow that cleared its flag
    // there scrolled nowhere and never tried again, which is exactly what a
    // palette add did to its own brand-new row.
    try std.testing.expect(!inspect_drawer.followSettled(0, 0, moved));
    try std.testing.expect(!inspect_drawer.followSettled(208, 0, moved));
    // Settled once the viewport is measured AND already showing what the row
    // needs — i.e. the previous frame's write survived.
    try std.testing.expect(inspect_drawer.followSettled(208, moved, moved));
    // A row that is already visible settles on the first frame: `scrollToRow`
    // answers with the offset it was given.
    try std.testing.expect(inspect_drawer.followSettled(208, 0, inspect_drawer.scrollToRow(0, 208, 1, 40)));
}

test "a row drag highlights the row it would drop onto, and nothing else" {
    // No drag: no target, whatever the pointer is over.
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.dropTargetRow(null, 7));
    // Dragging over a row: that row.
    try std.testing.expectEqual(@as(?Entity, 7), inspect_drawer.dropTargetRow(3, 7));
    // Dragging over ITSELF is the no-op `reparentTargets` refuses, so it is not
    // promised with a highlight either.
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.dropTargetRow(3, 3));
    // Dragging over empty space below the last row: nothing to land on.
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.dropTargetRow(3, null));
}

test "the palette says where the entity will go, and the toggle moves it to the root" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const pile = try world.createNamedEntity("Pile");

    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(std.testing.allocator);

    // Nothing selected: the root, and the toggle is not even offered.
    try std.testing.expectEqual(@as(?Entity, null), drawer.paletteParent());
    // Selected: under it — the behaviour that surprised the gate run, now said
    // out loud in the palette rather than in a header nobody reads.
    drawer.state.select(pile);
    try std.testing.expectEqual(@as(?Entity, pile), drawer.paletteParent());
    // Toggled: the scene root, and the choice is remembered across opens.
    drawer.palette_at_root = true;
    try std.testing.expectEqual(@as(?Entity, null), drawer.paletteParent());
    drawer.palette_open = false;
    drawer.palette_open = true;
    try std.testing.expectEqual(@as(?Entity, null), drawer.paletteParent());

    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("at the scene root", inspect_drawer.paletteDestination(&buffer, ""));
    try std.testing.expectEqualStrings("under Pile", inspect_drawer.paletteDestination(&buffer, "Pile"));
}

test "reparentTargets refuses the cycle, the target itself and the no-op" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try world.createNamedEntity("Pile");
    const crate = try world.createNamedEntity("Crate");
    const sticker = try world.createNamedEntity("Sticker");
    const loose = try world.createNamedEntity("Loose");
    const other = try world.createNamedEntity("Other");
    try world.setParent(crate, pile);
    try world.setParent(sticker, crate);

    var out: [8]Entity = undefined;

    // Dropping a set onto Crate: Pile would make a cycle (Crate is under it),
    // Sticker is already there, Crate cannot parent itself. Loose survives.
    var count = inspect_drawer.reparentTargets(&world, &.{ pile, sticker, crate, loose }, crate, &out);
    try std.testing.expectEqualSlices(Entity, &.{loose}, out[0..count]);

    // To the scene root: only the ones that have a parent move.
    count = inspect_drawer.reparentTargets(&world, &.{ crate, loose, sticker }, null, &out);
    try std.testing.expectEqualSlices(Entity, &.{ crate, sticker }, out[0..count]);

    // A plain move is allowed and keeps the given order.
    count = inspect_drawer.reparentTargets(&world, &.{ loose, other }, pile, &out);
    try std.testing.expectEqualSlices(Entity, &.{ loose, other }, out[0..count]);

    // A dead entity is dropped rather than logged about once per drag.
    world.destroyEntity(other);
    count = inspect_drawer.reparentTargets(&world, &.{ other, loose }, pile, &out);
    try std.testing.expectEqualSlices(Entity, &.{loose}, out[0..count]);
}

test "a reparent that keeps the world transform is the hierarchy plan, applied" {
    // The drawer calls `ops.reparent`, which recomputes the local Transform; the
    // rule it must produce is `hierarchy.reparentPlan`, and this pins the two
    // together so a change to one shows up as a failure here.
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try world.createNamedEntity("Pile");
    try world.setComponent(pile, Transform, .{
        .position = math.vec3(2, 1, -4),
        .rotation = math.quatFromAxisAngle(math.vec3(0, 1, 0), 0.9),
        .scale = math.vec3(2, 2, 2),
    });
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(5, 0.5, 1) });

    var out: [4]Entity = undefined;
    const count = inspect_drawer.reparentTargets(&world, &.{crate}, pile, &out);
    try std.testing.expectEqual(@as(usize, 1), count);

    const before = hierarchy.worldTransform(&world, crate);
    const local = try hierarchy.reparentPlan(&world, crate, pile, true);
    try world.setParent(crate, pile);
    try world.setComponent(crate, Transform, local);
    const after = hierarchy.worldTransform(&world, crate);
    inline for (0..3) |lane| {
        try std.testing.expectApproxEqAbs(before.position[lane], after.position[lane], 1e-5);
        try std.testing.expectApproxEqAbs(before.scale[lane], after.scale[lane], 1e-5);
    }
}

test "ops.reparent and hierarchy.reparentPlan agree to 1e-5" {
    // Two implementations of one rule: the op recomputes the local Transform
    // itself (`ops.zig`), and `hierarchy.reparentPlan` is the pure, tested
    // description of the same composition. They must not drift, so this runs
    // both over the same scene and compares.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();

    const pile = try ops.spawn(.{
        .name = "Pile",
        .components_json = "{\"Transform\":{\"position\":[3,1,-2],\"rotation\":[0,0.3826834,0,0.9238795],\"scale\":[2,2,2]}}",
    });
    const crate = try ops.spawn(.{
        .name = "Crate",
        .components_json = "{\"Transform\":{\"position\":[1,0.5,4],\"rotation\":[0.2588190,0,0,0.9659258],\"scale\":[1.5,1.5,1.5]}}",
    });

    // What the pure plan says the new local Transform must be…
    const planned = try hierarchy.reparentPlan(&session.world, crate, pile, true);
    // …and what the op actually writes.
    try ops.reparent(.{ .entity = crate, .parent = pile, .keep_world = true });
    const written = session.world.getComponent(crate, Transform).?.*;

    inline for (0..3) |lane| {
        try std.testing.expectApproxEqAbs(planned.position[lane], written.position[lane], 1e-5);
        try std.testing.expectApproxEqAbs(planned.scale[lane], written.scale[lane], 1e-5);
    }
    var dot: f32 = 0;
    inline for (0..4) |lane| dot += planned.rotation[lane] * written.rotation[lane];
    const sign: f32 = if (dot < 0) -1 else 1;
    inline for (0..4) |lane| {
        try std.testing.expectApproxEqAbs(planned.rotation[lane], sign * written.rotation[lane], 1e-5);
    }

    // And the point of both: the crate did not move.
    const back = try hierarchy.reparentPlan(&session.world, crate, null, true);
    try ops.reparent(.{ .entity = crate, .parent = null, .keep_world = true });
    const rooted = session.world.getComponent(crate, Transform).?.*;
    inline for (0..3) |lane| {
        try std.testing.expectApproxEqAbs(back.position[lane], rooted.position[lane], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, if (lane == 0) 1 else if (lane == 1) 0.5 else 4), rooted.position[lane], 1e-4);
    }
}

// ─── Keep what you tuned while playing ──────────────────────────────────────

test "a field commit lands in the play-edit log while playing, and not while stopped" {
    var log: context_mod.PlayEditLog = .{};

    // Stopped: the edit goes straight into the edit-mode scene and IS the saved
    // state, so there is nothing to offer back.
    inspect_drawer.recordPlayEdit(&log, .stopped, 7, "Transform", "{\"position\":[1,2,3]}");
    try std.testing.expect(log.isEmpty());

    // Playing: Stop is about to throw the world away, so it is written down.
    inspect_drawer.recordPlayEdit(&log, .playing, 7, "Transform", "{\"position\":[1,2,3]}");
    try std.testing.expectEqual(@as(usize, 1), log.count());
    try std.testing.expectEqual(@as(Entity, 7), log.slice()[0].entity);
    try std.testing.expectEqualStrings("Transform", log.slice()[0].componentName());
    try std.testing.expectEqualStrings("{\"position\":[1,2,3]}", log.slice()[0].json());

    // Paused counts as playing: pause freezes the tick, not the snapshot.
    inspect_drawer.recordPlayEdit(&log, .paused, 8, "RigidBody", "{\"restitution\":0.9}");
    try std.testing.expectEqual(@as(usize, 2), log.count());
}

test "a slider dragged while playing is one entry, not one per frame" {
    var log: context_mod.PlayEditLog = .{};
    for ([_][]const u8{
        "{\"restitution\":0.5}",
        "{\"restitution\":0.6}",
        "{\"restitution\":0.9}",
    }) |json| {
        inspect_drawer.recordPlayEdit(&log, .playing, 4, "RigidBody", json);
    }
    try std.testing.expectEqual(@as(usize, 1), log.count());
    // The last value wins, which is the one the person left it on.
    try std.testing.expectEqualStrings("{\"restitution\":0.9}", log.slice()[0].json());

    // A different field of the same component is its own change, so tuning two
    // does not lose one.
    inspect_drawer.recordPlayEdit(&log, .playing, 4, "RigidBody", "{\"friction\":0.1}");
    try std.testing.expectEqual(@as(usize, 2), log.count());
}

test "the eye and Add component are keepable; a null log is simply inert" {
    var log: context_mod.PlayEditLog = .{};

    // The eye's payload replays as `set_component` verbatim.
    inspect_drawer.recordPlayEdit(&log, .playing, 3, "MeshRenderer", inspect_drawer.visibleJson(false));
    try std.testing.expectEqualStrings("{\"visible\":false}", log.slice()[0].json());
    // "Add component" is an empty partial update, which replays as "add it with
    // its registered defaults" — the same thing it did the first time.
    inspect_drawer.recordPlayEdit(&log, .playing, 3, "Spinner", "{}");
    try std.testing.expectEqual(@as(usize, 2), log.count());
    try std.testing.expectEqualStrings("{}", log.slice()[1].json());

    // Before the preview pane hands the drawer the log (and in every test that
    // never does), recording is a no-op rather than a crash.
    inspect_drawer.recordPlayEdit(null, .playing, 3, "Transform", "{\"position\":[0,0,0]}");
}

test "a component removed while playing is kept as a removal" {
    var log: context_mod.PlayEditLog = .{};

    // Stopped: the edit-mode world already has it, nothing to offer back.
    inspect_drawer.recordPlayRemoval(&log, .stopped, 5, "RigidBody");
    try std.testing.expect(log.isEmpty());

    // Tuned, then taken off while playing: ONE entry, the removal, so Keep
    // deletes the component instead of re-adding it with defaults.
    inspect_drawer.recordPlayEdit(&log, .playing, 5, "RigidBody", "{\"restitution\":0.9}");
    inspect_drawer.recordPlayRemoval(&log, .playing, 5, "RigidBody");
    try std.testing.expectEqual(@as(usize, 1), log.count());
    try std.testing.expectEqual(context_mod.PlayEditKind.remove, log.slice()[0].kind);
    try std.testing.expectEqualStrings("RigidBody", log.slice()[0].componentName());

    // Paused counts as playing here too.
    inspect_drawer.recordPlayRemoval(&log, .paused, 6, "Spinner");
    try std.testing.expectEqual(@as(usize, 2), log.count());
    // …and a null log is inert.
    inspect_drawer.recordPlayRemoval(null, .playing, 6, "Spinner");
}

// ─── Number fields: the text on screen is text this file wrote ──────────────

test "a number field's rendered text is the number, and comes back unchanged" {
    var buffer: [inspect_drawer.number_text_max]u8 = undefined;
    // The one that was broken: every float, int and vector field rendered an
    // empty pill, and nothing in the repo could have caught it because the
    // characters were formatted inside dvui.
    try std.testing.expectEqualStrings("1.25", inspect_drawer.writeNumberText(&buffer, 1.25));
    try std.testing.expectEqualStrings("0", inspect_drawer.writeNumberText(&buffer, 0));
    try std.testing.expectEqualStrings("-3.5", inspect_drawer.writeNumberText(&buffer, -3.5));
    try std.testing.expectEqualStrings("180", inspect_drawer.writeNumberText(&buffer, 180));
    // `{d}` on a SIGNED integer prints a `+` when it is given a width on this
    // Zig master; a field must never show "+30".
    try std.testing.expectEqualStrings("30", inspect_drawer.writeIntText(&buffer, 30));
    try std.testing.expectEqualStrings("-7", inspect_drawer.writeIntText(&buffer, -7));

    try std.testing.expectEqual(@as(?f32, 1.25), inspect_drawer.parseNumberText("1.25"));
    try std.testing.expectEqual(@as(?f32, 1.25), inspect_drawer.parseNumberText("  1.25 "));
    try std.testing.expectEqual(@as(?i64, -7), inspect_drawer.parseIntText("-7"));
    // A field cleared mid-edit is NOT zero: committing 0 over a position being
    // retyped is how a stray Backspace moves a crate to the origin.
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.parseNumberText(""));
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.parseNumberText("   "));
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.parseNumberText("banana"));
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.parseNumberText("inf"));
    try std.testing.expectEqual(@as(?i64, null), inspect_drawer.parseIntText("1.5"));

    // Round trip: what the field shows parses back to what it was given.
    for ([_]f32{ 1.25, -0.5, 90, 0.1, 1234.5 }) |value| {
        const text = inspect_drawer.writeNumberText(&buffer, value);
        try std.testing.expectEqual(value, inspect_drawer.parseNumberText(text).?);
    }

    // A number too long for the column is ROUNDED to fit rather than pushing
    // the lane beside it off the drawer's edge — a Transform.position of
    // 0.65175986 took the whole Z lane with it (seen live 2026-09-04). The
    // stored value is untouched: a field only writes when someone types.
    try std.testing.expectEqualStrings("0.6518", inspect_drawer.writeNumberText(&buffer, 0.65175986));
    try std.testing.expectEqualStrings("0.9724", inspect_drawer.writeNumberText(&buffer, 0.97243404));
    for ([_]f32{ 0.65175986, 1.0 / 3.0, -12345.6789, 0.1234567 }) |value| {
        const text = inspect_drawer.writeNumberText(&buffer, value);
        try std.testing.expect(text.len <= inspect_drawer.number_display_max);
    }
    // …and a short one is still exact, to its last digit.
    try std.testing.expectEqualStrings("1.25", inspect_drawer.writeNumberText(&buffer, 1.25));
    try std.testing.expectEqualStrings("-0.5", inspect_drawer.writeNumberText(&buffer, -0.5));
}

test "a number field's buffer holds exactly what the field renders, and nothing after it" {
    // ⚠ The bug this pins: `writeNumberText` used to `bufPrint` the exact value
    // into the caller's buffer and then `@memcpy` a SHORTER rounded spelling
    // over its front, without terminating. The returned slice was right; the
    // BUFFER — which is what the drawer hands dvui — kept the tail. A stored
    // 0.9017979 rendered `0.9018979`.
    for ([_]f32{ 0.9017979, 0.65175986, 0.97243404, 1e-7, -0.0, 123456.789, 1.0 / 3.0, -12345.6789, 3.4028235e38, -3.4028235e38, 1e-30, 1.25, 0, 180, -3.5 }) |value| {
        var buffer: [inspect_drawer.number_text_max]u8 = @splat(0xAA);
        const shown = inspect_drawer.writeNumberText(&buffer, value);
        try std.testing.expectEqualStrings(shown, std.mem.sliceTo(&buffer, 0));
        // Every finite f32 fits the column: `{e:.0}` is the last candidate and
        // is never more than six characters.
        try std.testing.expect(shown.len <= inspect_drawer.number_display_max);
    }
    // The same for an integer field's buffer.
    var int_buffer: [inspect_drawer.number_text_max]u8 = @splat(0xAA);
    const int_shown = inspect_drawer.writeIntText(&int_buffer, -7);
    try std.testing.expectEqualStrings("-7", int_shown);
    try std.testing.expectEqualStrings(int_shown, std.mem.sliceTo(&int_buffer, 0));

    // A magnitude decimal cannot spell in eight characters is spelled
    // scientifically — exactly, when that fits.
    var buffer: [inspect_drawer.number_text_max]u8 = @splat(0);
    try std.testing.expectEqualStrings("1e-7", inspect_drawer.writeNumberText(&buffer, 1e-7));
    try std.testing.expectEqualStrings("1e-30", inspect_drawer.writeNumberText(&buffer, 1e-30));
    try std.testing.expectEqualStrings("-0", inspect_drawer.writeNumberText(&buffer, -0.0));
}

test "a hundred focus/blur cycles leave the stored number exactly where it was" {
    // The live symptom, modelled end to end: the field renders the value,
    // FOCUS seeds the edit buffer from what the field is showing, BLUR commits
    // whatever the buffer says. With a stale tail in the buffer that walked the
    // value one digit per glance — 0.9017979 → 0.9018979 → 0.9019979, on disk.
    for ([_]f32{ 0.9017979, 0.65175986, 1e-7, -0.0, 123456.789, 0.97243404, 1.0 / 3.0, -12345.6789, 1, 0, -3, 180, 1.25 }) |start| {
        var stored = start;
        var buffer: [inspect_drawer.number_text_max]u8 = @splat(0);
        for (0..100) |_| {
            const shown = inspect_drawer.writeNumberText(&buffer, stored);
            const typed = std.mem.sliceTo(&buffer, 0);
            // What FOCUS copies into the edit buffer is what the field renders.
            try std.testing.expectEqualStrings(shown, typed);
            // What BLUR commits, having typed nothing: nothing.
            if (inspect_drawer.committedNumber(typed, stored, null, null)) |value| stored = value;
        }
        try std.testing.expectEqual(start, stored);
    }
}

test "a number field commits what was typed, clamped, and nothing when it was not touched" {
    // Typed something else: that is what lands.
    try std.testing.expectEqual(@as(?f32, 2.5), inspect_drawer.committedNumber("2.5", 1, null, null));
    // Typed the same value back: no write.
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("1", 1, null, null));
    // Cleared mid-edit, or nonsense: no write (never a 0 over the value).
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("", 1, null, null));
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("banana", 1, null, null));
    // Bounds (a colour lane is 0..1).
    try std.testing.expectEqual(@as(?f32, 1), inspect_drawer.committedNumber("4", 0.5, 0, 1));
    try std.testing.expectEqual(@as(?f32, 0), inspect_drawer.committedNumber("-4", 0.5, 0, 1));
    // The rounded text the field SHOWS is not a value anyone typed.
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("0.9018", 0.9017979, null, null));
    // … but the same characters typed over a different stored value are.
    try std.testing.expectEqual(@as(?f32, 0.9018), inspect_drawer.committedNumber("0.9018", 0.5, null, null));

    try std.testing.expectEqual(@as(?i64, 12), inspect_drawer.committedInt("12", 3, null, null));
    try std.testing.expectEqual(@as(?i64, null), inspect_drawer.committedInt("3", 3, null, null));
    try std.testing.expectEqual(@as(?i64, 8), inspect_drawer.committedInt("99", 3, null, 8));
}

test "a focused number field shows the exact value, at rest the rounded one" {
    // The gate's own number. `{d:.4}` — what a lane has room for — rounds it,
    // and a person who cannot READ the value cannot retype it either.
    var buffer: [inspect_drawer.number_text_max]u8 = @splat(0);
    try std.testing.expectEqualStrings("0.9018", inspect_drawer.writeNumberText(&buffer, 0.9017979));
    try std.testing.expectEqualStrings("0.9017979", inspect_drawer.writeExactNumberText(&buffer, 0.9017979));

    // Both spellings round-trip, which is the only property that matters: the
    // shorter one wins, and `{d}` breaks the tie because a decimal reads like
    // a number. `{d}` on 3.4028235e38 is FORTY characters, so `{e}` takes it.
    try std.testing.expectEqualStrings("2.5", inspect_drawer.writeExactNumberText(&buffer, 2.5));
    try std.testing.expectEqualStrings("0", inspect_drawer.writeExactNumberText(&buffer, 0));
    try std.testing.expectEqualStrings("-0.5", inspect_drawer.writeExactNumberText(&buffer, -0.5));
    try std.testing.expectEqualStrings("3.4028235e38", inspect_drawer.writeExactNumberText(&buffer, 3.4028235e38));
    try std.testing.expectEqualStrings("1e-7", inspect_drawer.writeExactNumberText(&buffer, 1e-7));

    // Every finite f32 fits the field's buffer, and reads back as itself.
    var value: f32 = 1e-30;
    while (value < 1e30) : (value *= 3.7) {
        for ([2]f32{ value, -value }) |candidate| {
            const text = inspect_drawer.writeExactNumberText(&buffer, candidate);
            try std.testing.expect(text.len > 0 and text.len < inspect_drawer.number_text_max);
            try std.testing.expectEqual(candidate, try std.fmt.parseFloat(f32, text));
            // The buffer holds exactly what was returned — nothing after it.
            try std.testing.expectEqualStrings(text, std.mem.sliceTo(&buffer, 0));
        }
    }

    // A blur with the text unchanged writes nothing, in EITHER spelling: the
    // rounded one the field shows at rest, and the exact one focus put there.
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("0.9018", 0.9017979, null, null));
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("0.9017979", 0.9017979, null, null));
}

test "vector lanes are equal, on screen, on the pixel grid, and only the focused one is wide" {
    // The span a row really gives the lane group is dvui's to say; the RULE is
    // ours, and it is what keeps a `vec3`'s Z lane and a `vec4`'s W lane from
    // being pushed off the drawer's edge.
    const gap = inspect_drawer.laneGap();
    for ([3]f32{ 1, 1.75, 2 }) |scale| {
        for ([3]usize{ 2, 3, 4 }) |count| {
            const span: f32 = 240;
            const widths = inspect_drawer.laneWidths(span, count, null, scale);
            var total: f32 = 0;
            for (widths[0..count]) |width| total += width;
            // Every lane within one PHYSICAL pixel of every other — exactly
            // equal is not available once every boundary has to land on the
            // grid, and one pixel is what "reads as one value" costs.
            for (widths[0..count]) |width| {
                try std.testing.expect(@abs(widths[0] - width) <= 1 / scale + 1e-4);
                // …and every one of them a whole number of physical pixels.
                const physical = width * scale;
                try std.testing.expect(@abs(physical - @round(physical)) <= 0.01);
            }
            // Together with the gaps, the span: nothing overflows, nothing is
            // left over.
            const gaps = @as(f32, @floatFromInt(count - 1)) * layout.snapAt(gap, scale);
            try std.testing.expectApproxEqAbs(layout.snapAt(span - gaps, scale), total, 1e-3);
        }
    }

    // Focused: that lane takes what is left after the others keep their floor,
    // and the others are still on screen — narrower, never absent.
    const focused = inspect_drawer.laneWidths(240, 4, 2, 1);
    try std.testing.expect(focused[2] > focused[0]);
    try std.testing.expect(focused[0] > 0 and focused[1] > 0 and focused[3] > 0);
    var wide_total: f32 = 0;
    for (focused[0..4]) |width| wide_total += width;
    try std.testing.expectApproxEqAbs(@as(f32, 240), wide_total + 3 * gap, 1e-3);

    // A span too small for the floor still answers with four usable lanes
    // rather than three and a gap (the row overflows; the RULE does not lie).
    const cramped = inspect_drawer.laneWidths(10, 4, null, 1);
    for (cramped) |width| try std.testing.expect(width > 0);
}

test "a span narrower than the lanes' floor is shared out, never overflowed" {
    // A Light's colour row at the drawer's width: the group is 226 px, the
    // swatch and its gap take 26 of them, and four lanes at `lane_min_width`
    // want 220 of the 200 left. Rounding the span UP to the floor made the
    // cells 20 px wider than the row, and dvui gave the LAST lane what was
    // left: a 3 px A box (`drawer_multi_tests.zig`, 2026-09-24).
    const gap = inspect_drawer.laneGap();
    for ([3]f32{ 1, 1.75, 2 }) |scale| {
        // A span dvui gives is a whole number of physical pixels, and so are
        // the swatch and the gap that come off it.
        const group = layout.snapAt(226, scale);
        const span = group - inspect_drawer.colorSwatchOuter(scale) - layout.snapAt(gap, scale);
        const widths = inspect_drawer.laneWidths(span, 4, null, scale);
        var total: f32 = 3 * layout.snapAt(gap, scale);
        for (widths[0..4]) |width| {
            try std.testing.expect(width > 0);
            total += width;
        }
        try std.testing.expect(total <= span + 1e-3);
        // Every lane the same width, give or take the pixel grid.
        for (widths[0..4]) |width| try std.testing.expect(@abs(widths[0] - width) <= 1 / scale + 1e-4);
        // …and a lane with the keyboard does not push its neighbours out
        // either: short of room, the four stay equal.
        const focused = inspect_drawer.laneWidths(span, 4, 1, scale);
        var focused_total: f32 = 3 * layout.snapAt(gap, scale);
        for (focused[0..4]) |width| focused_total += width;
        try std.testing.expect(focused_total <= span + 1e-3);
    }
}

test "a committed field says what changed, in the words a person would use" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const transform = registry.getMetaByName("Transform").?;
    var position: ?*const FieldDescriptor = null;
    for (transform.fields) |*candidate| {
        if (std.mem.eql(u8, candidate.name, "position")) position = candidate;
    }
    const field = position.?;

    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    inspect_drawer.writeFieldCaption(&writer, "Cube_2", transform, field, .{ .lane = 0, .value = "2.5" });
    try std.testing.expectEqualStrings("Set Cube_2 Transform.position.x to 2.5", writer.buffered());

    // A scalar has no lane, and a colour's lanes are named for their channels.
    writer = std.Io.Writer.fixed(&buffer);
    inspect_drawer.writeFieldCaption(&writer, "Ball", transform, field, .{ .value = "on" });
    try std.testing.expectEqualStrings("Set Ball Transform.position to on", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    inspect_drawer.writeFieldCaption(&writer, "Sun", transform, field, .{ .lane = 3, .value = "1", .color = true });
    try std.testing.expectEqualStrings("Set Sun Transform.position.a to 1", writer.buffered());

    // Two writes of ONE lane are the same edit; a different lane, a different
    // field or a different entity are not.
    const one = inspect_drawer.fieldEditKey(4, transform, field, 0);
    try std.testing.expectEqual(one, inspect_drawer.fieldEditKey(4, transform, field, 0));
    try std.testing.expect(one != inspect_drawer.fieldEditKey(4, transform, field, 1));
    try std.testing.expect(one != inspect_drawer.fieldEditKey(4, transform, field, null));
    try std.testing.expect(one != inspect_drawer.fieldEditKey(5, transform, field, 0));
    try std.testing.expect(inspect_drawer.fieldEditKey(4, transform, field, 0) != 0);
}

test "three lanes of a vec3 fit the drawer at their narrowest" {
    // dvui does not shrink a horizontal box that overflows — it pushes the last
    // child off the edge, so a `vec3` that does not fit loses its Z lane with no
    // warning anywhere (seen live 2026-09-04).
    // The guarantee is per CARD: however long its labels are, the column it is
    // given still leaves its widest vector row its narrowest usable lanes.
    for ([3]f32{ 1, 1.75, 2 }) |scale| {
        for ([3]usize{ 2, 3, 4 }) |lanes| {
            const column = inspect_drawer.columnWidthFor(1000, lanes, scale);
            try std.testing.expect(column + inspect_drawer.laneCellsWidth(lanes) <= inspect_drawer.fieldRowWidth());
            try std.testing.expect(inspect_drawer.laneRowWidth(lanes, scale) <= inspect_drawer.fieldRowWidth());
        }
    }
    // And the widest text any lane can ever be asked to show is bounded, which
    // is what keeps the fields from growing past their minimum in the first
    // place: `number_display_max` characters.
    var buffer: [inspect_drawer.number_text_max]u8 = @splat(0);
    var value: f32 = 1e-38;
    while (value < 1e38) : (value *= 7.3) {
        try std.testing.expect(inspect_drawer.writeNumberText(&buffer, value).len <= inspect_drawer.number_display_max);
        try std.testing.expect(inspect_drawer.writeNumberText(&buffer, -value).len <= inspect_drawer.number_display_max);
    }
}

test "a caption counts what it acted on, or names it when there is one" {
    var buffer: [inspect_drawer.count_text_max]u8 = undefined;
    try std.testing.expectEqualStrings("1 entity", inspect_drawer.countText(&buffer, 1));
    try std.testing.expectEqualStrings("6 entities", inspect_drawer.countText(&buffer, 6));

    var subject: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Crate", inspect_drawer.subjectText(&subject, "Crate", 1));
    try std.testing.expectEqualStrings("3 entities", inspect_drawer.subjectText(&subject, "Crate", 3));
    // An unnamed entity falls back to the count rather than saying "Deleted ".
    try std.testing.expectEqualStrings("1 entity", inspect_drawer.subjectText(&subject, "", 1));
}

// ─── Every direct edit is one checkpoint, in the words a person would use ───

/// A project + session in a temp dir, for the verb tests below.
const VerbFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,

    fn init() !VerbFixture {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
        const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *VerbFixture) void {
        self.session.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Spawn one palette entry by kind, the way a click on its row does.
fn addFromPalette(drawer: *inspect_drawer.InspectDrawer, session: *ops_mod.Session, kind: inspect_drawer.PaletteKind) void {
    for (inspect_drawer.palette) |entry| {
        if (entry.kind != kind) continue;
        drawer.spawnFromPalette(session, entry);
        return;
    }
}

test "every direct edit the drawer makes writes one caption" {
    var fixture = try VerbFixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(std.testing.allocator);

    // Nothing has happened yet.
    try std.testing.expectEqual(@as(?inspect_drawer.Edit, null), drawer.takeEdit());

    // The add palette. The caption says WHERE it went: the palette parents
    // under the primary selection unless the "at scene root" toggle says
    // otherwise, and that used to be visible only in a header nobody reads.
    addFromPalette(&drawer, session, .cube);
    try std.testing.expectEqualStrings("Added Cube at the scene root", drawer.takeEdit().?.caption);
    // Taken once: the pane drains it, and a frame where nothing happened must
    // not record the previous frame's edit a second time.
    try std.testing.expectEqual(@as(?inspect_drawer.Edit, null), drawer.takeEdit());
    const cube = drawer.state.selection.primary().?;

    // Rename.
    drawer.renameTo(session, cube, "Pile");
    try std.testing.expectEqualStrings("Renamed Cube to Pile", drawer.takeEdit().?.caption);
    // A rename to the name it already has is not an edit.
    drawer.renameTo(session, cube, "Pile");
    try std.testing.expectEqual(@as(?inspect_drawer.Edit, null), drawer.takeEdit());

    // The eye. (The lock beside it is view state and deliberately writes none.)
    drawer.setVisible(session, cube, false);
    try std.testing.expectEqualStrings("Hid Pile", drawer.takeEdit().?.caption);
    drawer.setVisible(session, cube, true);
    try std.testing.expectEqualStrings("Showed Pile", drawer.takeEdit().?.caption);

    // Duplicate.
    drawer.state.selection.set(cube);
    drawer.duplicateSelection(session);
    try std.testing.expectEqualStrings("Duplicated Pile", drawer.takeEdit().?.caption);
    const copy = drawer.state.selection.primary().?;

    // Duplicate AGAIN, on the copy: the person is pressing the key a second
    // time on the crate they just copied, so the caption keeps the first name
    // and the burst reads "Duplicated Pile x2" rather than counting entities.
    // ⚠ This is also the aliasing case: the caption comes back out of the very
    // buffer it is stored in, and `@memcpy` on two overlapping slices is
    // illegal behaviour — the editor died on the second `Ctrl+D`.
    drawer.duplicateSelection(session);
    try std.testing.expectEqualStrings("Duplicated Pile", drawer.takeEdit().?.caption);
    const copy_of_copy = drawer.state.selection.primary().?;
    try std.testing.expect(copy_of_copy != copy);
    // Something else entirely starts a new subject.
    drawer.state.selection.set(cube);
    drawer.duplicateSelection(session);
    try std.testing.expectEqualStrings("Duplicated Pile", drawer.takeEdit().?.caption);

    // Reparent, both ways.
    drawer.reparentTo(session, &.{copy}, cube);
    try std.testing.expectEqualStrings("Parented Pile_2 under Pile", drawer.takeEdit().?.caption);
    drawer.reparentTo(session, &.{copy}, null);
    try std.testing.expectEqualStrings("Moved Pile_2 to the scene root", drawer.takeEdit().?.caption);

    // Delete names the one it takes.
    drawer.state.selection.set(copy);
    drawer.deleteSelection(session);
    const caption = drawer.takeEdit().?.caption;
    try std.testing.expect(std.mem.startsWith(u8, caption, "Deleted Pile"));
}

test "a caption counts several entities rather than naming the primary" {
    var fixture = try VerbFixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var drawer: inspect_drawer.InspectDrawer = .{};
    defer drawer.deinit(std.testing.allocator);

    addFromPalette(&drawer, session, .empty);
    const pile = drawer.state.selection.primary().?;
    drawer.renameTo(session, pile, "Pile");
    _ = drawer.takeEdit();

    var made: [6]Entity = undefined;
    for (0..made.len) |index| {
        // A palette add lands under the selection, so clear it first.
        drawer.state.selection.clear();
        addFromPalette(&drawer, session, .cube);
        made[index] = drawer.state.selection.primary().?;
    }
    _ = drawer.takeEdit();

    drawer.state.selection.clear();
    for (made) |entity| drawer.state.selection.add(entity);
    drawer.reparentTo(session, &made, pile);
    try std.testing.expectEqualStrings("Parented 6 entities under Pile", drawer.takeEdit().?.caption);

    drawer.state.selection.clear();
    for (made[0..3]) |entity| drawer.state.selection.add(entity);
    drawer.deleteSelection(session);
    try std.testing.expectEqualStrings("Deleted 3 entities", drawer.takeEdit().?.caption);
}

test "a box with an edge rule always carries its own background" {
    // dvui draws a NON-UNIFORM border as a big rect with the background on
    // top, so one without a background makes it force one on and log
    // `borderAndBackground … forcing background on` EVERY frame — 5,502 lines
    // in one session, with the editor's status light red the whole time.
    const fill: dvui.Color = .{ .r = 20, .g = 20, .b = 22, .a = 255 };
    const rule: dvui.Color = .{ .r = 60, .g = 60, .b = 64, .a = 255 };
    for ([_]dvui.Rect{
        .{ .h = 1 }, // a rule under a header
        .{ .y = 1 }, // a rule over a footer
        .{ .x = 1 }, // the drawer's own left edge
    }) |edge| {
        const options = inspect_drawer.edgeOpts(edge, fill, rule);
        try std.testing.expect(options.background.?);
        try std.testing.expect(options.color_fill != null);
        try std.testing.expectEqual(edge, options.border.?);
    }
}

test "a child is picked where it is DRAWN, not at its local position" {
    // The gate run's second blocker seen from the editor's side: parent
    // transforms were composed only in the ops layer, so a crate parented under
    // a moved Pile still picked, framed and gizmo'd at its LOCAL position —
    // metres from the thing on screen.
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const pile = try world.createNamedEntity("Pile");
    try world.setComponent(pile, Transform, .{ .position = math.vec3(10, 0, -4) });

    const crate = try meshEntity(&world, "Crate", "cube", .{ .position = math.vec3(1, 0, 0) });
    try world.setParent(crate, pile);

    const sphere = inspect_drawer.entitySphere(&world, crate).?;
    try std.testing.expectApproxEqAbs(@as(f32, 11), sphere.center[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), sphere.center[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -4), sphere.center[2], 1e-5);

    // A ray down the crate's WORLD position hits it; one down its local
    // position — where the picker used to look — hits nothing.
    const at_world = inspect_drawer.Ray{ .origin = math.vec3(11, 5, -4), .direction = math.vec3(0, -1, 0) };
    try std.testing.expectEqual(crate, inspect_drawer.pick(&world, at_world).?);
    const at_local = inspect_drawer.Ray{ .origin = math.vec3(1, 5, 0), .direction = math.vec3(0, -1, 0) };
    try std.testing.expectEqual(@as(?Entity, null), inspect_drawer.pick(&world, at_local));

    // A parent's scale reaches the radius too: the sphere grows with what is
    // drawn, so a click on the edge of a doubled crate still lands on it.
    try world.setComponent(pile, Transform, .{ .position = math.vec3(10, 0, -4), .scale = math.vec3(2, 2, 2) });
    const scaled = inspect_drawer.entitySphere(&world, crate).?;
    try std.testing.expectApproxEqAbs(sphere.radius * 2, scaled.radius, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 12), scaled.center[0], 1e-4);
}

// ─── The design system's pin ────────────────────────────────────────────────

test "the pinned design system tells a decorative line from a structural one" {
    // **The pin canary.** `ds.thinLine` does not exist in dvui-ds `88b89b1`;
    // it arrived with `70bba41`, together with the glass panel that snaps its
    // own rect and draws its edge exactly one physical pixel wide. Referencing
    // it here is what makes "the build really is on the new package" a compile
    // error rather than a silent no-op — a re-pinned URL and hash can be
    // ignored by a cached configuration and build green against the old one
    // (`/zig-toolchain` → Gotchas).
    //
    // The drawer is one of those glass panels, and `preview_pane.glassEdges`
    // models the same edge, so the distinction is load-bearing here: exactly
    // one physical pixel for decoration, at least one for structure.
    for ([_]f32{ 1.0, 1.25, 1.5, 1.75, 2.0 }) |scale| {
        try std.testing.expectApproxEqAbs(@as(f32, 1), ds.thinLine(scale) * scale, 0.0001);
        try std.testing.expect(ds.hairline(scale) * scale >= 1);
        try std.testing.expect(ds.thinLine(scale) <= ds.hairline(scale) + 0.0001);
    }
    // At 175 % the two genuinely differ, which is the case that made the tool
    // bar reserve two physical pixels it no longer draws.
    try std.testing.expect(ds.hairline(1.75) > ds.thinLine(1.75));
}

test "the pinned design system derives its accent surfaces instead of alpha-ing them" {
    // **The second pin canary.** `ds.chipCurrentRingColor` does not exist
    // before dvui-ds `d800c43`, and neither do the derived accent surfaces the
    // editor now paints every selected row with. Referencing them is what makes
    // "the build really is on the colour ruling's package" a compile error
    // rather than a silent no-op.
    const theme = theme_dvui.tokens;
    _ = ds.chipCurrentRingColor();
    _ = ds.chipStateColors(.active);
    _ = ds.pillToneColors(.accent);
    _ = ds.buttonDisabledColors(.filled);

    // …and the property that makes the ruling true: a tonal surface is a MIX,
    // so it is LIGHTER than the near-black it sits on, where the old
    // `accent.opacity(0.24)` composite was barely lighter at all.
    const soft = theme.accentSoft();
    const hover = theme.accentSoftHover();
    try std.testing.expect(ds.relativeLuminance(soft) > ds.relativeLuminance(theme.surface_0));
    // The hover surface is the brighter of the two — the tree's primary row
    // takes it for exactly that reason (`drawTreeRow`).
    try std.testing.expect(ds.relativeLuminance(hover) > ds.relativeLuminance(soft));
    // Text on a tonal surface is readable: WCAG AA for body text.
    try std.testing.expect(ds.contrastRatio(theme.accentOnSoft(), soft) >= 4.5);
}

// ─── Several selected: the set the cards edit ──────────────────────────────

/// The field of `meta` called `name`.
fn fieldNamed(meta: *const component_meta.ComponentMeta, name: []const u8) !*const FieldDescriptor {
    for (meta.fields) |*candidate| {
        if (std.mem.eql(u8, candidate.name, name)) return candidate;
    }
    return error.NoSuchField;
}

test "mixedLanes: per lane, exact, and a rotation's degrees within a tolerance" {
    const euler = @import("../math/euler.zig");
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const transform = registry.getMetaByName("Transform").?;
    const light = registry.getMetaByName("Light").?;
    const position = try fieldNamed(transform, "position");
    const rotation = try fieldNamed(transform, "rotation");
    const intensity = try fieldNamed(light, "intensity");
    const shadows = try fieldNamed(light, "cast_shadows");

    var lamps: [3]Entity = undefined;
    const places = [3]math.Vec{ math.vec3(0, 1, 0), math.vec3(2, 1, -1), math.vec3(4, 1, 1) };
    // Every lamp turned 45 degrees about Y, and each a different amount about X.
    const pitches = [3]f32{ 10, 20, 30 };
    for (&lamps, places, pitches) |*lamp, place, pitch| {
        lamp.* = try world.createEntity();
        const quat = euler.quatFromDegrees(.{ pitch, 45, 0 });
        try world.setComponent(lamp.*, Transform, .{ .position = place, .rotation = .{ quat[0], quat[1], quat[2], quat[3] } });
        try world.setComponent(lamp.*, components.LightComponent, .{ .intensity = 2 });
    }

    // X and Z differ, Y does not.
    const moved = inspect_drawer.mixedLanes(&world, transform, position, &lamps);
    try std.testing.expect(moved.lane(0) and !moved.lane(1) and moved.lane(2));
    try std.testing.expect(moved.any());
    // The pitch differs; the 45 degrees of yaw all three were given is ONE
    // value, however the quaternions round it.
    const turned = inspect_drawer.mixedLanes(&world, transform, rotation, &lamps);
    try std.testing.expect(turned.lane(0) and !turned.lane(1) and !turned.lane(2));
    // Scalars: the same intensity is not mixed; one lamp off by a little is.
    try std.testing.expect(!inspect_drawer.mixedLanes(&world, light, intensity, &lamps).any());
    world.getComponentMut(lamps[2], components.LightComponent).?.intensity = 2.0001;
    try std.testing.expect(inspect_drawer.mixedLanes(&world, light, intensity, &lamps).lane(0));
    world.getComponentMut(lamps[1], components.LightComponent).?.cast_shadows = false;
    try std.testing.expect(inspect_drawer.mixedLanes(&world, light, shadows, &lamps).any());
    // One entity is never mixed, whatever it holds.
    try std.testing.expect(!inspect_drawer.mixedLanes(&world, transform, position, lamps[0..1]).any());
}

test "sharedBy and carriedBy: a card is what EVERY selected entity carries" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const spinner = registry.getMetaByName("Spinner").?;
    const transform = registry.getMetaByName("Transform").?;

    const first = try world.createEntity();
    const second = try world.createEntity();
    try world.setComponent(first, Transform, .{});
    try world.setComponent(second, Transform, .{});
    try world.setComponent(first, components.Spinner, .{});

    try std.testing.expect(inspect_drawer.sharedBy(&world, transform, &.{ first, second }));
    try std.testing.expect(!inspect_drawer.sharedBy(&world, spinner, &.{ first, second }));
    try std.testing.expectEqual(@as(usize, 1), inspect_drawer.carriedBy(&world, spinner, &.{ first, second }));
    // One entity: shared means "has it", which is the old drawer exactly.
    try std.testing.expect(inspect_drawer.sharedBy(&world, spinner, &.{first}));
    // Nothing selected carries nothing.
    try std.testing.expect(!inspect_drawer.sharedBy(&world, transform, &.{}));
}

test "a set edit copies one whole field, or sets one lane and leaves the others" {
    const euler = @import("../math/euler.zig");
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const transform = registry.getMetaByName("Transform").?;
    const mesh_meta = registry.getMetaByName("MeshRenderer").?;

    // A string goes through its length byte.
    var source = MeshRenderer{};
    source.setMesh("sphere");
    var target = MeshRenderer{};
    target.setMesh("cube");
    const source_bytes: [*]const u8 = @ptrCast(std.mem.asBytes(&source));
    const target_bytes: [*]u8 = @ptrCast(std.mem.asBytes(&target));
    try inspect_drawer.copyField(target_bytes, source_bytes, try fieldNamed(mesh_meta, "mesh"));
    try std.testing.expectEqualStrings("sphere", target.getMesh());

    // One lane of a vector: X becomes 5, this entity's own Y and Z stay.
    var moved: Transform = .{ .position = math.vec3(4, 1, -1) };
    inspect_drawer.setShownLane(@ptrCast(std.mem.asBytes(&moved)), try fieldNamed(transform, "position"), 0, 5);
    try std.testing.expectEqual(@as(f32, 5), moved.position[0]);
    try std.testing.expectEqual(@as(f32, 1), moved.position[1]);
    try std.testing.expectEqual(@as(f32, -1), moved.position[2]);

    // One DEGREE lane of a rotation, through the quaternion: the yaw becomes
    // 45 and the pitch this entity already had is kept.
    const start = euler.quatFromDegrees(.{ 10, 0, 0 });
    var turned: Transform = .{ .rotation = .{ start[0], start[1], start[2], start[3] } };
    inspect_drawer.setShownLane(@ptrCast(std.mem.asBytes(&turned)), try fieldNamed(transform, "rotation"), 1, 45);
    const angles = euler.degreesFromQuat(.{ turned.rotation[0], turned.rotation[1], turned.rotation[2], turned.rotation[3] });
    try std.testing.expectApproxEqAbs(@as(f32, 10), angles[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 45), angles[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), angles[2], 1e-3);
}

test "a mixed number commits whatever parses, even the primary's own value" {
    // The plain rule refuses a value equal to what is stored…
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedNumber("1", 1, null, null));
    // …the mixed one cannot: the field showed a dash, so there was no "stored"
    // to compare with, and "1" for all three lamps is a real write.
    try std.testing.expectEqual(@as(?f32, 1), inspect_drawer.committedMixedNumber("1", null, null));
    try std.testing.expectEqual(@as(?f32, 100), inspect_drawer.committedMixedNumber("150", 0, 100));
    // Nothing typed, or nothing a number: nothing written.
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedMixedNumber("", null, null));
    try std.testing.expectEqual(@as(?f32, null), inspect_drawer.committedMixedNumber("-", null, null));
    try std.testing.expectEqual(@as(?i64, 5), inspect_drawer.committedMixedInt("7", 0, 5));
    try std.testing.expectEqual(@as(?i64, 3), inspect_drawer.committedMixedInt("3", null, null));
    try std.testing.expectEqual(@as(?i64, null), inspect_drawer.committedMixedInt("", null, null));
}

test "a set edit is one edit per set, field and lane, and its caption counts the set" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const light = registry.getMetaByName("Light").?;
    const transform = registry.getMetaByName("Transform").?;
    const intensity = try fieldNamed(light, "intensity");
    const position = try fieldNamed(transform, "position");

    const three = [_]Entity{ 3, 4, 5 };
    const key = inspect_drawer.fieldEditKeySet(&three, light, intensity, null);
    // A slider dragged across the set is the SAME edit every frame…
    try std.testing.expectEqual(key, inspect_drawer.fieldEditKeySet(&three, light, intensity, null));
    // …and a different set, field or lane is a different one.
    try std.testing.expect(key != inspect_drawer.fieldEditKeySet(three[0..2], light, intensity, null));
    try std.testing.expect(key != inspect_drawer.fieldEditKeySet(&three, transform, position, 0));
    try std.testing.expect(inspect_drawer.fieldEditKeySet(&three, transform, position, 0) != inspect_drawer.fieldEditKeySet(&three, transform, position, 1));

    var subject: [32]u8 = undefined;
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    inspect_drawer.writeFieldCaption(&writer, inspect_drawer.setSubjectText(&subject, 3), light, intensity, .{ .value = "2" });
    try std.testing.expectEqualStrings("Set 3 entities' Light.intensity to 2", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    inspect_drawer.writeFieldCaption(&writer, inspect_drawer.setSubjectText(&subject, 3), transform, position, .{ .lane = 0, .value = "5" });
    try std.testing.expectEqualStrings("Set 3 entities' Transform.position.x to 5", writer.buffered());
}

test "the palette's destination row says each place once, in one phrasing" {
    // Live drive, 2026-09-24: with the toggle on, the row read "at the scene
    // root" beside a checkbox labelled "at scene root" — the same place, twice,
    // in two phrasings. The row now offers the two places a new entity can go,
    // each said once, whichever is chosen.
    var buffer: [64]u8 = undefined;
    for ([_]bool{ false, true }) |at_root| {
        const phrases = inspect_drawer.paletteRowPhrases(&buffer, "Pile", at_root);
        var root_count: usize = 0;
        var under_count: usize = 0;
        for (phrases) |phrase| {
            if (std.mem.indexOf(u8, phrase, "scene root") != null) root_count += 1;
            if (std.mem.eql(u8, phrase, "under Pile")) under_count += 1;
        }
        if (root_count != 1 or under_count != 1) {
            std.debug.print("at_root={}: \"{s}\" | \"{s}\"\n", .{ at_root, phrases[0], phrases[1] });
            return error.DestinationSaidTwice;
        }
    }
    // Nothing selected: no choice, one line.
    const alone = inspect_drawer.paletteRowPhrases(&buffer, null, false);
    try std.testing.expectEqualStrings("at the scene root", alone[0]);
    try std.testing.expectEqualStrings("", alone[1]);
}

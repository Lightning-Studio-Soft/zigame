//! Picking and dropping for the inspect drawer (pure): a ray through a preview
//! pixel, tested against one bounding volume per entity. `pick` is the selection
//! rule — the nearest non-ground hit wins, ground planes only when nothing else is
//! hit — `projectSphere` / `projectEntity` turn the winner back into the screen box
//! the preview outlines, and `dropToSurface` finds the surface a dropped thing
//! stands on. No GPU state is involved: the camera matrices come from
//! `preview_scene.PreviewScene.cameraMatrices`. Re-exported by `inspect_drawer.zig`.

const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const api = @import("../ops/api.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const Transform = @import("../math/transform.zig").Transform;
const gizmo = @import("gizmo.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const World = world_mod.World;
const Entity = api.Entity;
const Vec = math.Vec;
const Mat = math.Mat;

// ─── 1. Picking ─────────────────────────────────────────────────────────────

/// A world-space ray. `direction` is unit length. Defined in `gizmo.zig`, which
/// owns the unproject maths both picking and the gizmo handles are built on —
/// two copies of "the ray through this pixel" is exactly the pair that silently
/// diverges.
pub const Ray = gizmo.Ray;

/// One entity's pick volume.
pub const Sphere = struct {
    center: Vec,
    radius: f32,
    /// A background plane: selected from the object list, not the viewport.
    ground: bool = false,
};

/// The ray through pixel (`x`, `y`) of a `viewport_width` × `viewport_height`
/// render of `view` × `proj` (`gizmo.rayThroughPixel`). Pixel coordinates are
/// relative to the viewport's top-left corner, y down; orthographic cameras
/// work too, since the two unprojected points come from the inverse matrix
/// rather than from a camera model.
pub const rayThroughPixel = gizmo.rayThroughPixel;

/// Distance along `ray` to the nearest intersection with the sphere, or null
/// when it misses. A ray starting inside the sphere reports the exit point, so
/// clicking while the camera is inside an object still selects it.
pub fn raySphere(ray: Ray, center: Vec, radius: f32) ?f32 {
    const to_center = ray.origin - center;
    const along = math.dot3(to_center, ray.direction)[0];
    const outside = math.dot3(to_center, to_center)[0] - radius * radius;
    const discriminant = along * along - outside;
    if (discriminant < 0) return null;
    const root = @sqrt(discriminant);
    const near = -along - root;
    if (near >= 0) return near;
    const far = -along + root;
    if (far >= 0) return far;
    return null;
}

/// Half-diagonal of the unit cube: the primitive meshes in
/// `gpu/world_renderer.zig` are all centred on the entity's origin, so one
/// radius per primitive is the whole bounds table.
const cube_radius: f32 = @sqrt(3.0) / 2.0;
/// A mesh nothing has measured: a name the renderer does not know, or a glTF
/// model before the preview's first `model_bounds.sync` (or whose file will
/// not load). A measured model uses its own box (`localBox`). Big enough to
/// click, small enough not to swallow its neighbours.
pub const unknown_mesh_radius: f32 = 0.75;

/// Local-space bounding radius of a `MeshRenderer.mesh` name.
pub fn meshRadius(mesh: []const u8) f32 {
    const primitive = world_renderer.Primitive.fromName(mesh) orelse return unknown_mesh_radius;
    return switch (primitive) {
        .cube => cube_radius,
        .sphere => 0.5,
        // The plane is `plane_size` metres across, centred, and flat.
        .plane => world_renderer.plane_size * @sqrt(2.0) / 2.0,
        // Radius 0.5, height 1, centred: half the diagonal of the section.
        .cylinder, .cone => @sqrt(0.5 * 0.5 + 0.5 * 0.5),
        // Major radius plus the tube.
        .torus => 0.5 + 0.15,
    };
}

/// True for the meshes that are floors: huge, flat, and almost always behind
/// what the user meant to click.
pub fn isGroundMesh(mesh: []const u8) bool {
    return std.mem.eql(u8, mesh, "plane");
}

/// The pick volume of one entity, or null when it is not ray-pickable: picking
/// covers entities that are actually drawn (a visible `MeshRenderer` with a
/// `Transform`). Lights, cameras and empties have no size on screen and are
/// selected from the drawer's entity list instead.
pub fn entitySphere(world: *const World, entity: Entity) ?Sphere {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    if (!renderer.visible) return null;
    if (!world.hasComponent(entity, Transform)) return null;
    // **Composed, not local.** A child's own `Transform` is relative to its
    // parent, so picking a crate inside a moved `Pile` used to test a sphere at
    // the crate's LOCAL position — metres from where it is drawn. `hierarchy`
    // owns the composition the renderer, the ops layer and this share.
    // TODO(world_matrices): swap to `scene/world_matrices.worldOf` once the
    // hierarchy stream's accessor is on master; it is the same maths under the
    // name every consumer is meant to share.
    const composed = hierarchy.worldTransform(world, entity);
    const scale = composed.scale;
    const largest = @max(@abs(scale[0]), @max(@abs(scale[1]), @abs(scale[2])));
    const mesh = renderer.getMesh();
    const box = localBox(world, entity, mesh);
    // A measured model is the sphere around its OWN box, wherever the file
    // put its origin — a post whose origin is its foot is centred half way up.
    if (box.measured) return .{
        .center = composed.position + math.rotate(composed.rotation, box.center * scale),
        .radius = @max(math.length3(box.half * scale)[0], 0.0001),
    };
    return .{
        .center = composed.position,
        .radius = meshRadius(mesh) * @max(largest, 0.0001),
        .ground = isGroundMesh(mesh),
    };
}

// ─── 1b. Dropping onto the surface below ────────────────────────────────────

// `End` cannot use the picker's bounding SPHERES, and this is where that is
// paid for. The sandbox's `Ground` is a `plane`, whose sphere is
// `plane_size · √2/2` = 7.07 m and is centred on the origin — so a crate
// standing on it starts INSIDE that sphere, `raySphere` answers with the
// sphere's exit point, and the crate lands metres UNDER the floor (measured
// y = −5.9849 on the gate run, 2026-09-04). Every rule below tests a mesh as
// the shape it is, straight down from the caster's own lowest point.

/// A world-space axis-aligned box.
pub const Box = struct {
    min: Vec,
    max: Vec,

    /// The middle of the box; the drop casts from here in x and z.
    pub fn center(self: Box) Vec {
        return (self.min + self.max) * math.splat3(0.5);
    }
};

/// Furthest `End` will move anything, in metres. Without a bound a crate over
/// open space falls onto whatever distant floor happens to be under it, which
/// is not a drop, it is a teleport.
pub const max_drop: f32 = 200;

/// Closer to the surface than this and the entity is already resting on it.
pub const drop_settle: f32 = 1e-4;

/// Half-extents of a primitive mesh in its own local space. `meshRadius` is the
/// sphere AROUND this box; the drop needs the box, because a `plane` is 10 m
/// across and 0 m thick and a sphere around it is neither.
pub fn meshExtent(mesh: []const u8) Vec {
    const primitive = world_renderer.Primitive.fromName(mesh) orelse
        return math.vec3(unknown_mesh_radius, unknown_mesh_radius, unknown_mesh_radius);
    return switch (primitive) {
        .cube, .sphere, .cylinder, .cone => math.vec3(0.5, 0.5, 0.5),
        .plane => math.vec3(world_renderer.plane_size / 2, 0, world_renderer.plane_size / 2),
        // Major radius plus the tube across, the tube alone vertically.
        .torus => math.vec3(0.65, 0.15, 0.65),
    };
}

/// An entity's mesh as a box in its own frame, `center ± half`. A primitive is
/// centred on its origin (`meshExtent`); a glTF model is its MEASURED box —
/// node transforms and import sidecar applied (`assets/model_bounds.zig`) —
/// once the preview has synced it, and the stand-in until then.
pub const LocalBox = struct { center: Vec, half: Vec, measured: bool };

/// `entity`'s mesh (named `mesh`) as a `LocalBox`.
pub fn localBox(world: *const World, entity: Entity, mesh: []const u8) LocalBox {
    if (model_bounds.isModelReference(mesh)) {
        if (model_bounds.of(world, entity)) |box| {
            const low = math.vec3(box.min[0], box.min[1], box.min[2]);
            const high = math.vec3(box.max[0], box.max[1], box.max[2]);
            return .{ .center = (low + high) * math.splat3(0.5), .half = (high - low) * math.splat3(0.5), .measured = true };
        }
    }
    return .{ .center = math.vec3(0, 0, 0), .half = meshExtent(mesh), .measured = false };
}

/// The world-space box an entity's mesh occupies, or null when it has no mesh
/// to speak of (the same gate `entitySphere` applies: a visible `MeshRenderer`
/// and a `Transform`). Built from the eight corners of the local extent box, so
/// a rotated mesh reports the box it really covers.
pub fn entityBounds(world: *const World, entity: Entity) ?Box {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    if (!renderer.visible) return null;
    if (!world.hasComponent(entity, Transform)) return null;
    const composed = hierarchy.worldTransform(world, entity);
    const box = localBox(world, entity, renderer.getMesh());
    const half = box.half;
    var low = math.vec3(std.math.inf(f32), std.math.inf(f32), std.math.inf(f32));
    var high = math.vec3(-std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32));
    for (0..8) |corner| {
        const local = math.vec3(
            if (corner & 1 != 0) half[0] else -half[0],
            if (corner & 2 != 0) half[1] else -half[1],
            if (corner & 4 != 0) half[2] else -half[2],
        );
        const scaled = (box.center + local) * composed.scale;
        const point = composed.position + math.rotate(composed.rotation, scaled);
        // ⚠ A runtime `@Vector` index is not comptime known — `inline for`.
        inline for (0..3) |lane| {
            low[lane] = @min(low[lane], point[lane]);
            high[lane] = @max(high[lane], point[lane]);
        }
    }
    return .{ .min = low, .max = high };
}

/// How far straight down from `from` the mesh of `entity` first presents a
/// surface, or null when there is none under that point.
///
/// Null also covers `from` being INSIDE the mesh: a hit taken from the inside
/// is the far wall, and landing on that drops the caster through the thing it
/// is standing in — the `End` bug in its second form. Every shape test below
/// reports the ENTRY point only, and refuses a negative one.
pub fn surfaceBelow(world: *const World, entity: Entity, from: Vec) ?f32 {
    return surfaceAlong(world, entity, from, math.vec3_down);
}

/// **Where a ray from anywhere enters the nearest mesh in the scene**, in
/// metres along `ray.direction`, or null when it enters none.
///
/// `surfaceBelow` asks the same question of one entity, straight down;
/// selection uses this box for cubes and cheaper pick spheres for other meshes.
/// A dropped file needs the actual surface: the point a
/// model stands on has to be the surface a person aimed at, so this walks the
/// real shapes and keeps the nearest entry.
///
/// Hidden meshes and ground planes are included — a picture dropped on the
/// floor lands on the floor — but an entity with no `MeshRenderer` is not a
/// surface at all.
pub fn rayHit(world: *const World, ray: Ray) ?f32 {
    var nearest: ?f32 = null;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const distance = surfaceAlong(world, entity, ray.origin, ray.direction) orelse continue;
        if (nearest == null or distance < nearest.?) nearest = distance;
    }
    return nearest;
}

/// The shared body of `surfaceBelow` and `rayHit`: the entry point of a ray
/// into one entity's mesh, in metres along `direction`.
///
/// Null also covers `from` being INSIDE the mesh: a hit taken from the inside
/// is the far wall, and landing on that drops the caster through the thing it
/// is standing in. Every shape test below reports the ENTRY point only, and
/// refuses a negative one.
fn surfaceAlong(world: *const World, entity: Entity, from: Vec, direction_world: Vec) ?f32 {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return null;
    if (!renderer.visible) return null;
    if (!world.hasComponent(entity, Transform)) return null;
    const composed = hierarchy.worldTransform(world, entity);
    const scale = composed.scale;
    inline for (0..3) |lane| {
        if (@abs(scale[lane]) < 1e-6) return null;
    }
    // World → local: undo the translation, then the rotation, then the scale.
    // The transform is affine, so the ray parameter `t` is the SAME number in
    // both spaces and the answer comes back in metres with no second transform.
    const inverse = math.vec4(-composed.rotation[0], -composed.rotation[1], -composed.rotation[2], composed.rotation[3]);
    const local_from = math.rotate(inverse, from - composed.position);
    const local_down = math.rotate(inverse, direction_world);
    const origin = math.vec3(local_from[0] / scale[0], local_from[1] / scale[1], local_from[2] / scale[2]);
    const direction = math.vec3(local_down[0] / scale[0], local_down[1] / scale[1], local_down[2] / scale[2]);

    const mesh = renderer.getMesh();
    // A measured model is its own box, off-centre when the file says so.
    const box = localBox(world, entity, mesh);
    if (box.measured) return rayBoxEntry(origin - box.center, direction, box.half);
    const primitive = world_renderer.Primitive.fromName(mesh) orelse
        // Nothing has measured this mesh yet, so it keeps the stand-in sphere.
        return raySphereEntry(origin, direction, unknown_mesh_radius);
    return switch (primitive) {
        // A finite quad in its own transform — the whole point of this section.
        .plane => rayQuadEntry(origin, direction, world_renderer.plane_size / 2),
        .sphere => raySphereEntry(origin, direction, 0.5),
        // A cube is its box exactly. A cylinder's box top IS its flat cap;
        // a cone's and a torus's are generous by design, which lands a crate
        // slightly high rather than inside them.
        .cube, .cylinder, .cone, .torus => rayBoxEntry(origin, direction, meshExtent(mesh)),
    };
}

/// Nearest `t >= 0` where `origin + t·direction` ENTERS a sphere of `radius`
/// centred on the local origin, or null. `direction` need not be unit length:
/// the local-space ray of a scaled entity is not.
fn raySphereEntry(origin: Vec, direction: Vec, radius: f32) ?f32 {
    const along = math.dot3(direction, direction)[0];
    if (along <= 0) return null;
    const middle = 2 * math.dot3(origin, direction)[0];
    const outside = math.dot3(origin, origin)[0] - radius * radius;
    const discriminant = middle * middle - 4 * along * outside;
    if (discriminant < 0) return null;
    const entry = (-middle - @sqrt(discriminant)) / (2 * along);
    return if (entry >= 0) entry else null;
}

/// The same for an axis-aligned box of `half` extents centred on the local
/// origin (the slab test).
fn rayBoxEntry(origin: Vec, direction: Vec, half: Vec) ?f32 {
    var near: f32 = -std.math.inf(f32);
    var far: f32 = std.math.inf(f32);
    inline for (0..3) |lane| {
        const start = origin[lane];
        const step = direction[lane];
        const bound = @abs(half[lane]);
        if (@abs(step) < 1e-9) {
            if (start < -bound or start > bound) return null;
        } else {
            const first = (-bound - start) / step;
            const second = (bound - start) / step;
            near = @max(near, @min(first, second));
            far = @min(far, @max(first, second));
        }
    }
    if (far < near or far < 0) return null;
    return if (near >= 0) near else null;
}

/// The same for a finite quad at local y = 0, `half` across in x and z — what
/// the `plane` primitive actually is.
fn rayQuadEntry(origin: Vec, direction: Vec, half: f32) ?f32 {
    if (@abs(direction[1]) < 1e-9) return null;
    const distance = -origin[1] / direction[1];
    if (distance < 0) return null;
    const across = origin[0] + distance * direction[0];
    const along = origin[2] + distance * direction[2];
    if (@abs(across) > half or @abs(along) > half) return null;
    return distance;
}

/// What `End` does to one entity.
pub const Drop = union(enum) {
    /// Move it straight down this many metres and its lowest point rests on the
    /// first surface below it.
    fall: f32,
    /// It is already on that surface; moving it would be a lie.
    resting,
    /// Nothing under it within `max_drop`.
    nothing,
};

/// Where `entity` lands if it falls straight down: the first surface under its
/// own lowest point, among every other entity that is not in `skip` and is not
/// part of `entity`'s own subtree (a `Pile` must not land on its own crates).
pub fn dropToSurface(world: *const World, entity: Entity, skip: []const Entity) Drop {
    const bounds = entityBounds(world, entity) orelse return .nothing;
    const middle = bounds.center();
    // From the BOTTOM, not the centre: the answer is then the distance to move,
    // with no radius to subtract and nothing to get wrong about which radius.
    const from = math.vec3(middle[0], bounds.min[1], middle[2]);
    var nearest: ?f32 = null;
    var iterator = world.entityIterator();
    while (iterator.next()) |candidate| {
        if (candidate == entity) continue;
        if (std.mem.indexOfScalar(Entity, skip, candidate) != null) continue;
        if (hierarchy.isDescendant(world, entity, candidate)) continue;
        const distance = surfaceBelow(world, candidate, from) orelse continue;
        if (distance > max_drop) continue;
        if (nearest == null or distance < nearest.?) nearest = distance;
    }
    const fall = nearest orelse return .nothing;
    if (fall <= drop_settle) return .resting;
    return .{ .fall = fall };
}

/// Pick the nearest ordinary object, using its transformed box for a cube and a
/// measured glTF model, and a pick sphere for other meshes. Ground planes are
/// the viewport background: clicking them clears selection, and their
/// object-list row selects them for editing. Placement and drop rays still hit
/// them through `rayHit`/`surfaceAlong`. A Spawner's copy, and a copy it shows
/// before Play (`pickGhost`), pick the Spawner: the copies are its one row.
pub fn pick(world: *const World, ray: Ray) ?Entity {
    var best: ?Entity = null;
    var best_distance: f32 = std.math.inf(f32);
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const sphere = entitySphere(world, entity) orelse continue;
        if (sphere.ground) continue;
        const renderer = world.getComponent(entity, components.MeshRenderer).?;
        // A cube and a measured model are picked by their box; the rest by a sphere.
        const by_box = std.mem.eql(u8, renderer.getMesh(), "cube") or localBox(world, entity, renderer.getMesh()).measured;
        const distance = (if (by_box)
            surfaceAlong(world, entity, ray.origin, ray.direction)
        else
            raySphere(ray, sphere.center, sphere.radius)) orelse continue;
        if (distance < best_distance) {
            best_distance = distance;
            best = entity;
        }
    }
    if (pickGhost(world, ray, &best_distance)) |spawner| return spawner;
    const hit = best orelse return null;
    return spawnerAbove(world, hit) orelse hit;
}

/// The Spawner whose copy `entity` is, or is inside; null for anything else.
fn spawnerAbove(world: *const World, entity: Entity) ?Entity {
    var node: ?Entity = entity;
    var depth: usize = 0;
    while (node) |current| : (depth += 1) {
        if (depth > 64) return null;
        if (components.spawner_mod.spawnerOf(world, current)) |spawner| return spawner;
        node = world.getParent(current);
    }
    return null;
}

/// **The copies a Spawner shows before Play** (`world_spawner_ghosts.zig`
/// draws them): each where it will start, by its template's pick sphere. The
/// Spawner of the nearest one nearer than `best_distance`, which it lowers.
fn pickGhost(world: *const World, ray: Ray, best_distance: *f32) ?Entity {
    var best: ?Entity = null;
    for (world.entitiesWith(components.Spawner)) |entity| {
        const settings = world.getComponent(entity, components.Spawner) orelse continue;
        if (settings.started) continue;
        const shown = components.spawner_mod.shownCopies(world, entity);
        if (shown == 0 or !world.isAlive(settings.prefab)) continue;
        const sphere = entitySphere(world, settings.prefab) orelse continue;
        const here = world.getComponent(entity, Transform) orelse continue;
        // Where the template's sphere sits from its own origin.
        const lift = sphere.center - hierarchy.worldTransform(world, settings.prefab).position;
        const seed = settings.seedFor(entity);
        for (0..shown) |index| {
            const start = components.spawner_mod.layout.startPosition(here.position, settings.layoutSettings(), seed, @intCast(index));
            const distance = raySphere(ray, start + lift, sphere.radius) orelse continue;
            if (distance < best_distance.*) {
                best_distance.* = distance;
                best = entity;
            }
        }
    }
    return best;
}

/// A box in viewport pixels (top-left origin, y down).
pub const ScreenBox = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

/// Where a pick sphere lands on screen, for the selection outline. Null when the
/// sphere's centre is behind the camera. The box is the projection of the
/// sphere's silhouette approximated by its four camera-aligned extremes, which
/// is what an outline needs and costs four transforms.
pub fn projectSphere(view: Mat, proj: Mat, viewport_width: f32, viewport_height: f32, sphere: Sphere) ?ScreenBox {
    const view_proj = math.mul(view, proj);
    const camera_to_world = zm.inverse(view);
    const right = math.vec3(camera_to_world[0][0], camera_to_world[0][1], camera_to_world[0][2]);
    const up = math.vec3(camera_to_world[1][0], camera_to_world[1][1], camera_to_world[1][2]);
    const offset = math.splat3(sphere.radius);
    const corners = [_]Vec{
        sphere.center + right * offset,
        sphere.center - right * offset,
        sphere.center + up * offset,
        sphere.center - up * offset,
    };
    const center = projectPoint(view_proj, viewport_width, viewport_height, sphere.center) orelse return null;
    var min_x = center.x;
    var max_x = center.x;
    var min_y = center.y;
    var max_y = center.y;
    for (corners) |corner| {
        const point = projectPoint(view_proj, viewport_width, viewport_height, corner) orelse continue;
        min_x = @min(min_x, point.x);
        max_x = @max(max_x, point.x);
        min_y = @min(min_y, point.y);
        max_y = @max(max_y, point.y);
    }
    return .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
}

/// Where `entity` lands on screen, for the selection outline. Null when it
/// has no pick volume or nothing of it can be projected. What is picked by
/// its box (a cube, a measured model — `pick`) is outlined by the eight
/// corners of that box, so a long flat walkway is a band around the walkway
/// and not the square around its bounding sphere (seen live, Phase 13); the
/// rest, and a box with a corner behind the camera, by the sphere.
pub fn projectEntity(world: *const World, entity: Entity, view: Mat, proj: Mat, viewport_width: f32, viewport_height: f32) ?ScreenBox {
    const sphere = entitySphere(world, entity) orelse return null;
    const mesh = world.getComponent(entity, components.MeshRenderer).?.getMesh();
    const box = localBox(world, entity, mesh);
    if (!(std.mem.eql(u8, mesh, "cube") or box.measured)) return projectSphere(view, proj, viewport_width, viewport_height, sphere);
    const composed = hierarchy.worldTransform(world, entity);
    const view_proj = math.mul(view, proj);
    var min_x: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    var min_y: f32 = std.math.inf(f32);
    var max_y: f32 = -std.math.inf(f32);
    for (0..8) |corner_index| {
        const sign = math.vec3(
            if (corner_index & 1 == 0) -1 else 1,
            if (corner_index & 2 == 0) -1 else 1,
            if (corner_index & 4 == 0) -1 else 1,
        );
        const local = box.center + box.half * sign;
        const corner = composed.position + math.rotate(composed.rotation, local * composed.scale);
        const point = projectPoint(view_proj, viewport_width, viewport_height, corner) orelse
            return projectSphere(view, proj, viewport_width, viewport_height, sphere);
        min_x = @min(min_x, point.x);
        max_x = @max(max_x, point.x);
        min_y = @min(min_y, point.y);
        max_y = @max(max_y, point.y);
    }
    return .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
}

const ScreenPoint = struct { x: f32, y: f32 };

fn projectPoint(view_proj: Mat, viewport_width: f32, viewport_height: f32, point: Vec) ?ScreenPoint {
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    if (clip[3] <= 1e-6) return null;
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    return .{
        .x = (ndc_x * 0.5 + 0.5) * viewport_width,
        .y = (1.0 - (ndc_y * 0.5 + 0.5)) * viewport_height,
    };
}

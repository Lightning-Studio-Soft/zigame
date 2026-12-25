//! **World-space labels** — a name tag over an entity (docs/UI.md → "World
//! labels", docs/HUD.md).
//!
//! A `Label` with `world` on is not pinned to a corner of the screen: it is
//! projected from the entity's own position through the scene's camera, so it
//! follows the thing it names. Two rules make it usable rather than clever:
//!
//!  - **held at the edge**: when its entity has walked off the side, the point
//!    the tag sits on is pulled back to the edge of the frame and reported as
//!    `on_screen = false`, so a host can fade it, draw an arrow, or skip it.
//!    The words are centred on that point, so the frame cuts half of them;
//!    `Label.keep_inside` moves the whole line in (`gpu/hud.zig` `corner`);
//!  - **behind the camera is not "far to the left"**: a point behind the eye
//!    projects to a mirrored position, which is the classic tag-on-the-wrong-
//!    side bug. `place` answers null for it.
//!
//! Pure arithmetic over the world and a camera, so it is testable with no
//! device — `gpu/hud.zig` calls exactly this.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const fight_camera = @import("../fighting/camera.zig");
const film_lens = @import("../story/film_lens.zig");
const shaking = @import("../effects/shaking.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Where a tag ended up, in the target's pixels.
pub const Placement = struct {
    x: f32,
    y: f32,
    /// False when the entity is outside the frame (or behind the camera) and
    /// the position has been clamped to the edge.
    on_screen: bool,
    /// Distance from the camera along its forward axis, in metres — what a
    /// host sorts or fades by.
    distance: f32,
};

/// The camera a world label is seen through: the active `CameraComponent` with
/// the highest priority, lowest entity id on a tie.
///
/// ⚠ This is the same rule `gpu/world_renderer.gameCamera` follows, written
/// again because that file is in the GPU tier and this one must stay in core.
/// `world_label_tests.zig` pins the rule (priority, then id) so the two cannot
/// drift silently.
pub const CameraView = struct {
    position: math.Vec,
    forward: math.Vec,
    up: math.Vec,
    fov_y: f32,
    near: f32,
    far: f32,
    mode: components.ProjectionMode,
    ortho_size: f32,
    /// A film's camera shows more above and below in a tall window.
    lens: film_lens.Lens = .{},

    pub fn viewProjection(self: CameraView, aspect: f32) math.Mat {
        const view = math.lookAtRh(self.position, self.position + self.forward, self.up);
        const half = self.ortho_size * self.lens.taller(aspect);
        const projection = switch (self.mode) {
            .perspective => math.perspectiveFovRh(self.lens.angleIn(self.fov_y, aspect), aspect, self.near, self.far),
            .orthographic => math.orthographicOffCenterRh(-half * aspect, half * aspect, half, -half, self.near, self.far),
        };
        return math.mul(view, projection);
    }
};

/// The scene's camera, or null when it has none: the game's own, the same on
/// every machine, which a script's questions are answered with.
pub fn activeCamera(world: *const World) ?CameraView {
    return cameraWith(world, 1);
}

/// The same with `share` of what shakes it: 1 is the game's, and what whoever
/// looks has asked for (`World.viewer`) the one the picture is drawn from.
fn cameraWith(world: *const World, share: f32) ?CameraView {
    var best: ?Entity = null;
    var best_priority: i32 = std.math.minInt(i32);
    for (world.entitiesWith(components.CameraComponent)) |entity| {
        const camera = world.getComponent(entity, components.CameraComponent) orelse continue;
        if (!camera.active) continue;
        if (best == null or camera.priority > best_priority or (camera.priority == best_priority and entity < best.?)) {
            best = entity;
            best_priority = camera.priority;
        }
    }
    const entity = best orelse return null;
    var camera = world.getComponent(entity, components.CameraComponent).?.*;
    var transform = world_matrices.transformOf(world, entity);
    if (share != 1) {
        camera.shake_intensity *= share;
        if (fight_camera.shownAt(world, entity, share)) |calmer| transform = calmer;
    }
    const lens = film_lens.of(world, entity);
    if (lens) |known| transform = known.shownAt(transform, share, 1);
    const shake = camera.shakeOffset();
    const right = transform.right();
    const up = transform.up();
    const shaken_pos = transform.position + right * math.splat3(shake[0]) + up * math.splat3(shake[1]);
    return .{
        .position = shaken_pos,
        .forward = transform.forward(),
        .up = up,
        .fov_y = math.toRadians(std.math.clamp(camera.fov, 1.0, 179.0)),
        .near = @max(camera.near, 0.001),
        .far = @max(camera.far, camera.near + 0.01),
        .mode = camera.mode,
        .ortho_size = camera.ortho_size,
        .lens = lens orelse .{},
    };
}

/// A world-space picking ray produced from a screen pixel (`screenToRay`).
pub const Ray = struct {
    origin: math.Vec,
    direction: math.Vec,
};

/// Project an arbitrary world point through the scene's active camera.
pub fn projectPoint(world: *const World, point: math.Vec, width: u32, height: u32) ?Placement {
    if (width == 0 or height == 0) return null;
    const camera = activeCamera(world) orelse return null;
    return project(camera, math.Vec{ point[0], point[1], point[2], 1 }, width, height);
}

/// Unproject screen pixel `(x, y)` (top-left origin, physical pixels) through
/// `camera` into a world-space ray (works for both perspective and orthographic).
pub fn screenToRay(camera: CameraView, x: f32, y: f32, width: u32, height: u32) ?Ray {
    if (width == 0 or height == 0) return null;
    const wide: f32 = @floatFromInt(width);
    const tall: f32 = @floatFromInt(height);
    const aspect = wide / tall;
    const ndc_x = (x / wide) * 2.0 - 1.0;
    const ndc_y = 1.0 - (y / tall) * 2.0;

    const fwd = math.normalize3(camera.forward);
    const right = math.normalize3(math.cross3(fwd, camera.up));
    const up = math.cross3(right, fwd);

    switch (camera.mode) {
        .perspective => {
            const half_h = @tan(camera.lens.angleIn(camera.fov_y, aspect) * 0.5);
            const half_w = half_h * aspect;
            const dir = math.normalize3(fwd + right * math.splat3(ndc_x * half_w) + up * math.splat3(ndc_y * half_h));
            return .{ .origin = camera.position, .direction = dir };
        },
        .orthographic => {
            const half_h = camera.ortho_size * camera.lens.taller(aspect);
            const half_w = half_h * aspect;
            const origin = camera.position + right * math.splat3(ndc_x * half_w) + up * math.splat3(ndc_y * half_h);
            return .{ .origin = origin, .direction = fwd };
        },
    }
}

/// Where `entity`'s world label goes, in the pixels of a `width × height`
/// target. Null when the scene has no camera, the entity has no `Transform`,
/// or the point is behind the eye.
pub fn place(world: *const World, entity: Entity, width: u32, height: u32) ?Placement {
    if (width == 0 or height == 0) return null;
    const transform = world_matrices.transformOf(world, entity);
    var offset = math.Vec{ 0, 0, 0, 0 };
    if (world.getComponent(entity, components.Label)) |label| {
        offset = label.world_offset;
    }
    const point = math.Vec{
        transform.position[0] + offset[0],
        transform.position[1] + offset[1],
        transform.position[2] + offset[2],
        1,
    };
    var camera = cameraWith(world, world.viewer.shake) orelse return null;
    // An effect near it may shake the picture (docs/EFFECTS.md -> "Shakes").
    if (shaking.stand(world, camera.position, camera.forward, camera.up, 0)) |thrown| {
        camera.position = thrown.position;
        camera.up = thrown.up;
    }
    return project(camera, point, width, height);
}

/// One world point through a camera onto a target. Exposed so a test (and a
/// host drawing something other than a `Label`) can use it directly.
pub fn project(camera: CameraView, point: math.Vec, width: u32, height: u32) ?Placement {
    const wide: f32 = @floatFromInt(width);
    const tall: f32 = @floatFromInt(height);
    const view_projection = camera.viewProjection(wide / tall);
    const clip = math.mul(math.Vec{ point[0], point[1], point[2], 1 }, view_projection);
    // Behind the eye: `w <= 0` mirrors x and y, which is what puts a tag on the
    // wrong side of the screen when nobody checks.
    const w = clip[3];
    const toward = math.dot3(point - camera.position, camera.forward)[0];
    if (camera.mode == .perspective and !(w > 0.0001)) return null;
    if (camera.mode == .orthographic and toward <= 0) return null;

    const divisor = if (camera.mode == .perspective) w else 1;
    const ndc_x = clip[0] / divisor;
    const ndc_y = clip[1] / divisor;
    const raw_x = (ndc_x * 0.5 + 0.5) * wide;
    // NDC y is up; a screen's y is down.
    const raw_y = (0.5 - ndc_y * 0.5) * tall;
    const inside = raw_x >= 0 and raw_x <= wide and raw_y >= 0 and raw_y <= tall;
    return .{
        .x = @round(std.math.clamp(raw_x, 0, wide)),
        .y = @round(std.math.clamp(raw_y, 0, tall)),
        .on_screen = inside,
        .distance = toward,
    };
}

test {
    _ = @import("world_label_tests.zig");
}

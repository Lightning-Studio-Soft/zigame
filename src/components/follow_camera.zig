//! **FollowCamera** — the camera keeps the player in frame, without a script.
//!
//! Put it on the entity that has the `Camera` component, name the target, pick
//! a preset, and the three numbers a person actually tunes are sliders:
//! `damping` (how quickly it catches up), `dead_zone` (how far the target may
//! drift before it bothers) and `look_ahead` (how far in front of the target's
//! own motion it looks).
//!
//! **The offset is where you put the camera.** Left at `[0, 0, 0]` the
//! component measures the gap between the camera and its target when play
//! starts and keeps exactly that — so framing a shot by dragging the camera in
//! the viewport is how you author it, and the preset only decides *which axes
//! follow*:
//!
//! | preset | follows | faces the target |
//! | --- | --- | --- |
//! | `third_person` | x, y, z | yes |
//! | `top_down` | x, z (height stays put) | no |
//! | `side_scroller` | x, y (depth stays put) | no |
//! | `free` | x, y, z | no |
//!
//! It runs at the very end of the behaviour phase, after everything else has
//! finished moving, so the camera never trails a frame behind what it is
//! watching.
//!
//! **Nothing stands between the player and the camera.** With
//! `fade_occluders` on (the default) the renderer draws any mesh that comes
//! between this camera and its target — or sits within `fade_near` of the
//! lens — through a screen door, eased in and out over a quarter of a second
//! (docs/RENDERING.md → "Fading what is in the way"). It works on every prop,
//! collider or not, and it is draw-only: the four `fade_*` fields are
//! `presentation`, so they never change the game, its digest or a replay.
//! Only this camera's own view fades — the editor's fly camera draws
//! everything whole — and the target and whatever hangs under it never fade.
//!
//! **It pulls in against walls.** With `pull_in` on (the default, for the
//! `third_person` and `free` presets) a static collider between the target and
//! the camera moves the camera in front of it: rays through the physics world
//! (`PhysicsWorld.castStatic`, docs/PHYSICS.md → "Queries") from the target to
//! where the camera wants to be AND to where this frame's damped step takes
//! it, each to the spot and to the corners of the camera's own size around it,
//! the camera stopping `pull_in_radius` short of the nearest hit. It snaps in —
//! a lens is never behind a wall — holds there while the wall is in the way
//! and for 0.4 s after it was last seen (so a fence's gaps never make it
//! jitter), then eases back out at `damping`. Triggers, characters and
//! anything that moves never pull it; with the fade on, neither do posts and
//! trunks under a metre across (the fade shows the player through those, and
//! a camera pumping in and out of every tree in a forest is worse than
//! either). Unlike the fade this moves the camera's `Transform`, so it is the
//! game's own state: the rays are the same on every machine, in a replay and
//! in lockstep. The line starts at the target's position (a `CharacterBody`'s
//! is its capsule's middle); the target, everything under it and the camera
//! are never walls. A 2D game (Box2D) never pulls in.
//!
//! | field | default | what |
//! | --- | --- | --- |
//! | `fade_occluders` | on | draw-only: fade what stands between camera and target |
//! | `fade_radius` | 0.75 m | draw-only: how far off the line still counts, at the camera |
//! | `fade_near` | 1 m | draw-only: anything this close to the lens fades |
//! | `fade_opacity` | 0.25 | draw-only: how much of a faded mesh is still drawn |
//! | `pull_in` | on | move in front of a static wall between camera and target |
//! | `pull_in_radius` | 0.3 m | how far in front of the wall it stops (its own size) |
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Which axes follow, and whether the camera turns to face the target.
pub const Preset = enum(u8) {
    /// Behind and above, turning to face: the usual 3D chase camera.
    third_person = 0,
    /// Straight down on the action: follows x and z, keeps its height.
    top_down = 1,
    /// A side view: follows x and y, keeps its depth.
    side_scroller = 2,
    /// Follows all three axes and keeps the rotation you authored.
    free = 3,
};

pub const FollowCamera = struct {
    /// The entity to watch.
    target: Entity = sparse_set.null_entity,
    /// Which axes follow, and whether the camera turns to face the target.
    preset: Preset = .third_person,
    /// Where the camera sits relative to the target, in metres. All zero (the
    /// default) keeps the gap the camera already had when play started.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// How quickly it catches up, per second. 0 never moves, 4 is a soft
    /// follow, 20 is nearly welded on.
    damping: f32 = 6,
    /// Metres the target may drift from the framing before the camera moves.
    dead_zone: f32 = 0,
    /// Metres in front of the target's own motion to look.
    look_ahead: f32 = 0,
    /// Keep the camera inside `bounds_min` … `bounds_max`.
    use_bounds: bool = false,
    /// The lowest corner of the box the camera may be in, in metres.
    bounds_min: math.Vec = .{ -100, -100, -100, 0 },
    /// The highest corner.
    bounds_max: math.Vec = .{ 100, 100, 100, 0 },
    /// Off leaves the camera where it is.
    enabled: bool = true,
    /// **Draw-only**: fade whatever stands between this camera and the target,
    /// or right in front of the lens, so the player is never hidden
    /// (docs/RENDERING.md → "Fading what is in the way"). On by default: a
    /// tree in front of the player is the first thing a person notices.
    fade_occluders: bool = true,
    /// Draw-only: how far from the line between the camera and the target a
    /// mesh may stand and still fade, in metres, at the camera's end — the
    /// reach narrows to nothing at the target, so the ground it stands on
    /// never fades.
    fade_radius: f32 = 0.75,
    /// Draw-only: anything closer to the camera than this fades too, in metres.
    fade_near: f32 = 1.0,
    /// Draw-only: how much of a faded mesh is still drawn, 0 (gone) … 1 (not
    /// faded at all).
    fade_opacity: f32 = 0.25,
    /// When a wall (a static collider) stands between the target and the
    /// camera, move the camera in front of it and ease back out once the line
    /// is clear. `third_person` and `free` only. On by default.
    pull_in: bool = true,
    /// How far in front of a wall the camera stops, in metres: the camera's
    /// own size, so its lens never pokes through.
    pull_in_radius: f32 = 0.3,

    /// Runtime only (never serialised): the offset actually in use, once it has
    /// been captured from the scene.
    live_offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `live_offset` has been captured.
    captured: bool = false,
    /// Runtime only: where the target was last frame, for the look-ahead.
    last_target: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `last_target` holds anything.
    has_last: bool = false,
    /// Runtime only: the smoothed look-ahead lead, so it does not snap.
    lead: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether a wall holds the camera in (`pull_limit`).
    pulled: bool = false,
    /// Runtime only: how far from the target the camera may be while pulled.
    pull_limit: f32 = 0,
    /// Runtime only: seconds the pull holds after the wall was last seen.
    pull_hold: f32 = 0,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "The entity the camera watches." },
    .{ .name = "preset", .display_name = "Preset", .field_type = .enum_field, .tooltip = "third_person follows everything and faces the target; top_down keeps its height; side_scroller keeps its depth; free follows without turning." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the camera sits relative to the target. All zero keeps the gap it had when play started." },
    .{ .name = "damping", .display_name = "Damping", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.1, .tooltip = "How quickly it catches up, per second. 0 never moves; 20 is nearly welded on." },
    .{ .name = "dead_zone", .display_name = "Dead Zone", .field_type = .float, .min = 0.0, .max = 50.0, .speed = 0.05, .tooltip = "Metres the target may drift before the camera bothers to move." },
    .{ .name = "look_ahead", .display_name = "Look Ahead", .field_type = .float, .min = 0.0, .max = 50.0, .speed = 0.05, .tooltip = "Metres in front of the target's own motion to look." },
    .{ .name = "use_bounds", .display_name = "Use Bounds", .field_type = .bool, .tooltip = "Keep the camera inside the box below (a level's edges)." },
    .{ .name = "bounds_min", .display_name = "Bounds Min", .field_type = .vec3, .speed = 0.5, .tooltip = "The lowest corner of the box the camera may be in, in metres." },
    .{ .name = "bounds_max", .display_name = "Bounds Max", .field_type = .vec3, .speed = 0.5, .tooltip = "The highest corner of the box the camera may be in, in metres." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off leaves the camera exactly where it is." },
    .{ .name = "fade_occluders", .display_name = "Fade", .field_type = .bool, .presentation = true, .tooltip = "Fade any mesh that stands between the camera and the target, or right in front of the lens, so the player is never hidden behind a tree or a wall. Draw-only: the game itself never changes." },
    .{ .name = "fade_radius", .display_name = "Fade Radius", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .presentation = true, .tooltip = "Metres from the line between the camera and the target that still count as in the way, at the camera's end; it narrows to nothing at the target, so the ground it stands on never fades." },
    .{ .name = "fade_near", .display_name = "Fade Near", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .presentation = true, .tooltip = "Anything closer to the camera than this many metres fades too (a branch brushing the lens). 0 fades only what is in the way." },
    .{ .name = "fade_opacity", .display_name = "Fade Alpha", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = "How much of a faded mesh is still drawn: 0 hides it completely, 0.25 leaves a ghost of it, 1 does not fade at all." },
    .{ .name = "pull_in", .display_name = "Pull In", .field_type = .bool, .tooltip = "When a wall (a static collider) stands between the target and the camera, the camera moves in front of it and eases back out once the line is clear (third_person and free). With Fade on, posts and trunks under a metre across are faded instead." },
    .{ .name = "pull_in_radius", .display_name = "Pull Radius", .field_type = .float, .min = 0.05, .max = 2.0, .speed = 0.01, .tooltip = "How far in front of a wall the camera stops, in metres: the camera's own size, so its lens never pokes through the wall." },
};

pub const meta = component_meta.describe(FollowCamera, .{
    .name = "FollowCamera",
    .category = "Behaviour",
    .description = "Keeps the camera on a target with damping, a dead zone, look-ahead and optional bounds; fades whatever stands between it and the target and pulls in against walls.",
    .also = "camera shake third person first person orbit chase zoom",
}, &fields);

/// Below this the offset counts as "not authored" and is captured from the
/// scene instead.
const zero_offset_epsilon: f32 = 1e-4;
/// Seconds the camera stays pulled in after the wall was last in the way: a
/// fence's posts, hit and missed frame by frame, never make it jitter.
pub const pull_hold_seconds: f32 = 0.4;
/// With the fade on, a static body narrower than this many metres on both x
/// and z (a post, a tree trunk) never pulls the camera in: it is faded.
pub const thin_width: f32 = 1.0;
/// Most entities a pull-in passes through: the target, what it carries, the
/// camera.
const max_pull_ignored: usize = 16;
/// Metres within which the camera counts as on its spot: the pull-in casts
/// one line, not two.
const settled_epsilon: f32 = 0.01;

/// One frame of every enabled `FollowCamera`. Runs last in the behaviour phase:
/// everything else has already moved.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(FollowCamera)) |entity| {
        tickOne(ctx, entity, dt);
    }
}

fn tickOne(ctx: *reactions.Context, entity: Entity, dt: f32) void {
    const world = ctx.world;
    const follow = world.getComponentMut(entity, FollowCamera) orelse return;
    if (!follow.enabled) return;
    const target = follow.target;
    if (target == sparse_set.null_entity or !world.isAlive(target)) return;
    const goal_transform = world.getComponent(target, Transform) orelse return;
    const goal = goal_transform.position;
    const here = (world.getComponent(entity, Transform) orelse return).position;

    if (!follow.captured) {
        const authored = math.length3(follow.offset)[0];
        follow.live_offset = if (authored > zero_offset_epsilon) follow.offset else here - goal;
        follow.captured = true;
    }

    // Look-ahead: where the target is going, smoothed so a change of direction
    // does not throw the camera.
    var lead = math.vec3_zero;
    if (follow.look_ahead > 0) {
        if (follow.has_last) {
            const velocity = (goal - follow.last_target) / math.splat(dt);
            const speed = math.length3(velocity)[0];
            if (speed > zero_offset_epsilon) {
                lead = math.normalize3(velocity) * math.splat(follow.look_ahead);
            }
        }
        follow.lead = approach(follow.lead, lead, follow.damping, dt);
        lead = follow.lead;
    }
    follow.last_target = goal;
    follow.has_last = true;

    var wanted = goal + follow.live_offset + lead;
    // The axes this preset does not follow keep the camera where it is.
    switch (follow.preset) {
        .third_person, .free => {},
        .top_down => wanted[1] = here[1],
        .side_scroller => wanted[2] = here[2],
    }

    const gap = wanted - here;
    const distance = math.length3(gap)[0];
    var moved = here;
    if (distance > follow.dead_zone) {
        // Only the part of the gap outside the dead zone is worth chasing, so
        // the camera settles instead of jittering around the target.
        const scale = (distance - follow.dead_zone) / distance;
        moved = approach(here, here + gap * math.splat(scale), follow.damping, dt);
    }
    if (follow.use_bounds) {
        // Vectors are indexed at comptime only, so the three lanes are clamped
        // as arrays and put back.
        var lanes: [4]f32 = moved;
        const low: [4]f32 = follow.bounds_min;
        const high: [4]f32 = follow.bounds_max;
        for (0..3) |axis| {
            lanes[axis] = std.math.clamp(lanes[axis], @min(low[axis], high[axis]), @max(low[axis], high[axis]));
        }
        moved = lanes;
    }
    // In front of any wall between the target and the camera (third_person
    // and free: the other presets keep an axis put that a pull would move).
    if (follow.pull_in and (follow.preset == .third_person or follow.preset == .free)) {
        if (ctx.physics) |physics| {
            if (physics.cast_static) |cast| {
                const sight = Sight{ .hook = physics.ctx, .cast = cast, .goal = goal, .radius = pullRadius(follow), .min_width = if (follow.fade_occluders) thin_width else 0 };
                moved = pullIn(world, follow, sight, entity, target, wanted, moved, dt);
            }
        }
    }

    const transform = world.getComponentMut(entity, Transform) orelse return;
    transform.position = .{ moved[0], moved[1], moved[2], transform.position[3] };
    if (follow.preset == .third_person) faceTowards(transform, goal);
}

/// The physics hook's cast (`reactions.Physics.cast_static`).
const CastStatic = *const fn (ctx: *anyopaque, from: [4]f32, to: [4]f32, ignore: []const Entity, min_width: f32) ?f32;

/// `pull_in_radius`, kept to its slider's range (a hand-edited NaN is 0.3).
fn pullRadius(follow: *const FollowCamera) f32 {
    const radius = if (std.math.isFinite(follow.pull_in_radius)) follow.pull_in_radius else 0.3;
    return std.math.clamp(radius, 0.05, 2.0);
}

/// One frame's question to physics: how far from the target at `goal` the
/// first wall stands toward a spot.
const Sight = struct {
    hook: *anyopaque,
    cast: CastStatic,
    goal: math.Vec,
    radius: f32,
    min_width: f32,

    /// **The nearest wall toward `spot`**, as metres from the target, or null
    /// when the way is clear: five rays, to the spot and to four points
    /// `radius` around it square to the line (the camera's own size), each
    /// from `radius` along the line — never from inside the floor the target
    /// stands on.
    fn nearestWall(self: Sight, spot: math.Vec, ignore: []const Entity) ?f32 {
        const offset = spot - self.goal;
        const distance = math.length3(offset)[0];
        if (!(distance > self.radius)) return null;
        const along = offset / math.splat(distance);
        // Two axes square to the line: across it, and up it.
        const helper = if (@abs(along[1]) < 0.9) math.vec3_up else math.vec3_right;
        const across = math.normalize3(math.cross3(along, helper));
        const up = math.cross3(across, along);
        const start = self.goal + along * math.splat(self.radius);
        const corners = [5]math.Vec{ math.vec3_zero, across, -across, up, -up };
        var nearest: ?f32 = null;
        for (corners) |corner| {
            const end = spot + corner * math.splat(self.radius);
            const share = self.cast(self.hook, start, end, ignore, self.min_width) orelse continue;
            const reach = self.radius + share * math.length3(end - start)[0];
            nearest = if (nearest) |sofar| @min(sofar, reach) else reach;
        }
        return nearest;
    }
};

/// **The pull-in**: `moved` (where the camera would go this frame) brought in
/// front of the nearest static wall between the target and either where the
/// camera WANTS to be or where it is going this frame (`Sight.nearestWall`
/// toward both) — the camera may be no farther from the target than that
/// wall less `pull_in_radius`. Toward `wanted`, because a soft camera's next
/// step lands short of the wall it was pulled in front of, and a hold judged
/// on that line alone let go of a wall still standing (the camera pumped in
/// and out every half second at damping 5.5); toward `moved`, because a
/// camera still swinging round after its target passes behind walls the line
/// to its destination misses. The limit holds while any ray hits and
/// `pull_hold_seconds` after, then lets go, and the damping eases the camera
/// back out from where it was.
fn pullIn(world: *World, follow: *FollowCamera, sight: Sight, camera: Entity, target: Entity, wanted: math.Vec, moved: math.Vec, dt: f32) math.Vec {
    // Nothing the camera watches or carries stops its own line.
    var ignored: [max_pull_ignored]Entity = undefined;
    ignored[0] = camera;
    ignored[1] = target;
    var ignored_count: usize = 2;
    var next: usize = 0;
    while (next < ignored_count) : (next += 1) {
        for (world.getChildren(ignored[next]) orelse &.{}) |child| {
            if (ignored_count == ignored.len) break;
            ignored[ignored_count] = child;
            ignored_count += 1;
        }
    }
    const ignore = ignored[0..ignored_count];

    var nearest = sight.nearestWall(wanted, ignore);
    // Settled on its spot, the camera's own line is the one just cast.
    if (math.length3(moved - wanted)[0] > settled_epsilon) {
        if (sight.nearestWall(moved, ignore)) |reach| nearest = if (nearest) |sofar| @min(sofar, reach) else reach;
    }
    if (nearest) |hit| {
        follow.pulled = true;
        follow.pull_limit = @max(hit - sight.radius, sight.radius);
        follow.pull_hold = pull_hold_seconds;
    } else if (follow.pulled) {
        follow.pull_hold -= dt;
        if (follow.pull_hold <= 0) follow.pulled = false;
    }
    if (!follow.pulled) return moved;
    const offset = moved - sight.goal;
    const distance = math.length3(offset)[0];
    if (!(distance > follow.pull_limit)) return moved;
    return sight.goal + offset * math.splat(follow.pull_limit / distance);
}

/// An exponential approach that is the same at any frame rate: after `dt` the
/// remaining gap has shrunk by `1 - exp(-rate * dt)`.
fn approach(from: math.Vec, to: math.Vec, rate: f32, dt: f32) math.Vec {
    if (rate <= 0) return from;
    const blend = 1 - @exp(-rate * dt);
    return from + (to - from) * math.splat(blend);
}

/// Point the camera's forward (local −Z) at `goal`, tilting as well as turning:
/// a chase camera above the player has to look down at it.
fn faceTowards(transform: *Transform, goal: math.Vec) void {
    const delta = goal - transform.position;
    const flat = @sqrt(delta[0] * delta[0] + delta[2] * delta[2]);
    if (flat < zero_offset_epsilon and @abs(delta[1]) < zero_offset_epsilon) return;
    const yaw = std.math.atan2(-delta[0], -delta[2]);
    const pitch = std.math.atan2(delta[1], flat);
    const turn = math.quatFromAxisAngle(math.vec3_up, yaw);
    const tilt = math.quatFromAxisAngle(math.vec3_right, pitch);
    transform.rotation = math.qmul(tilt, turn);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("follow_camera_tests.zig");
}

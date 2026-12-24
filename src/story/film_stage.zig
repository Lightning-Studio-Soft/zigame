//! **A shot in a real world** (docs/STORY.md → "Cameras"): what a `Shot` may
//! ask about the people in it, and the camera entity its picture is taken with.
//! A time line films through its own entity; every conversation films through
//! one camera the engine keeps for them all.
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const camera_rig = @import("camera_rig.zig");
const cast_mod = @import("timeline_cast.zig");
const file_mod = @import("timeline_file.zig");
const Lens = @import("film_lens.zig").Lens;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Camera = components.CameraComponent;
const View = camera_rig.View;

/// **The camera conversations film with**: a mark beside the entity, in the
/// world so that a rollback has it too, and in no file. It is made when the
/// first conversation with a camera begins and stays, switched off, after the
/// last: an entity that came and went at the pace somebody reads would give
/// everything made after it another id.
pub const TalkCamera = struct {
    /// The conversation that has it.
    talk: Entity = world_mod.null_entity,
};

/// The distance to the first wall between two places.
pub const Wall = *const fn (ctx: *anyopaque, from: [3]f32, to: [3]f32) ?f32;

/// Where the face on a character's model is, in what it plays.
pub const FaceOf = *const fn (ctx: *anyopaque, world: *const World, model: Entity) ?camera_rig.Face;

/// One world as the shots of one file see it, this step.
pub const Set = struct {
    world: *const World,
    cast: *const cast_mod.Cast,
    models: ?model_bounds.Lookup = null,
    /// Whose `wall` and `face` they are.
    ctx: *anyopaque,
    wall: ?Wall = null,
    face: ?FaceOf = null,
    /// The shape its bars give the picture, or null without any.
    bars: ?f32 = null,

    pub fn stage(self: *const Set) camera_rig.Stage {
        return .{
            .ctx = self,
            .body = bodyOf,
            .camera = cameraOf,
            .wall = if (self.wall != null) wallOf else null,
            .here = hereOf,
            .aspect = self.bars orelse camera_rig.default_aspect,
            .shape = self.bars orelse camera_rig.default_shape,
        };
    }

    fn from(ctx: *const anyopaque) *const Set {
        return @ptrCast(@alignCast(ctx));
    }

    fn who(self: *const Set, name: []const u8) ?Entity {
        const found = self.cast.find(name) orelse return null;
        return if (self.world.isAlive(found)) found else null;
    }

    fn bodyOf(ctx: *const anyopaque, name: []const u8) ?camera_rig.Body {
        const self = from(ctx);
        const entity = self.who(name) orelse return null;
        var body = cast_mod.bodyOf(self.world, entity, self.models);
        const face = self.face orelse return body;
        if (!body.character) return body;
        if (cast_mod.modelOf(self.world, entity)) |model| body.face = face(self.ctx, self.world, model);
        return body;
    }

    fn cameraOf(ctx: *const anyopaque, name: []const u8) ?View {
        const self = from(ctx);
        const entity = if (std.mem.eql(u8, name, file_mod.Shot.game_camera)) playersCamera(self.world) else self.who(name);
        return viewOf(self.world, entity orelse return null);
    }

    fn wallOf(ctx: *const anyopaque, start: [3]f32, finish: [3]f32) ?f32 {
        const self = from(ctx);
        return self.wall.?(self.ctx, start, finish);
    }

    fn hereOf(ctx: *const anyopaque, place: [3]f32) [3]f32 {
        return floating_origin.driftOf(from(ctx).world).now(place);
    }
};

/// What a camera of the world sees, or null for an entity that has none.
pub fn viewOf(world: *const World, entity: Entity) ?View {
    const camera = world.getComponent(entity, Camera) orelse return null;
    const place = world_matrices.transformOf(world, entity);
    var view: View = .{
        .position = .{ place.position[0], place.position[1], place.position[2] },
        .rotation = .{ place.rotation[0], place.rotation[1], place.rotation[2], place.rotation[3] },
        .fov = camera.fov,
        .flat = if (camera.mode == .orthographic) camera.ortho_size else 0,
        .film = 0,
        .look = if (world.hasComponent(entity, components.PostProcess)) entity else world_mod.null_entity,
    };
    if (world.getComponent(entity, Lens)) |lens| {
        view.focus = lens.focus;
        view.blur = lens.blur;
        view.film = lens.film;
        view.shape = lens.shape;
        view.swing = lens.swing;
        view.lean = lens.lean;
        if (view.look == world_mod.null_entity) view.look = lens.look;
    }
    return view;
}

/// The camera the player sees with when nothing films: the highest priority,
/// the lowest id among equals, as for every picture (`camera.zig`), leaving out
/// the ones stories film with.
pub fn playersCamera(world: *const World) ?Entity {
    return best(world, false);
}

/// The camera under a conversation's own: the player's, or a time line's.
pub fn cameraUnder(world: *const World) ?Entity {
    return best(world, true);
}

fn best(world: *const World, films: bool) ?Entity {
    var found: ?Entity = null;
    var priority: i32 = 0;
    for (world.entitiesWith(Camera)) |entity| {
        const camera = world.getComponent(entity, Camera) orelse continue;
        if (!camera.active or world.hasComponent(entity, TalkCamera)) continue;
        if (!films and world.hasComponent(entity, components.Timeline)) continue;
        if (found == null or camera.priority > priority or (camera.priority == priority and entity < found.?)) {
            found = entity;
            priority = camera.priority;
        }
    }
    return found;
}

/// What a picture has to do with the one the same camera took before it.
pub const Join = enum {
    /// It goes on from it.
    goes_on,
    /// The camera had none: it comes on where another camera's picture is.
    comes_on,
    /// It is another picture.
    cuts,
};

/// Take the picture `view` is with `entity`, over every camera of a lower
/// `priority`. What a view does not say (near and far) is the player's camera's.
pub fn take(world: *World, entity: Entity, view: View, priority: i32, join: Join) !void {
    var camera: Camera = .{};
    if (playersCamera(world)) |game| {
        const own = world.getComponent(game, Camera).?;
        camera = .{ .ortho_size = own.ortho_size, .near = own.near, .far = own.far };
    }
    camera.mode = if (view.flat > 0) .orthographic else .perspective;
    if (view.flat > 0) camera.ortho_size = view.flat;
    camera.fov = view.fov;
    camera.priority = priority;
    var lens: Lens = .{
        .focus = view.focus,
        .blur = view.blur,
        .shape = view.shape,
        .film = view.film,
        .before = reachOf(&camera),
        .look = view.look,
        .swing = view.swing,
        .lean = view.lean,
        .swing_before = view.swing,
        .lean_before = view.lean,
    };
    const was = world.getComponent(entity, Camera);
    if (world.getComponent(entity, Lens)) |last| {
        lens.cuts = last.cuts +% @intFromBool(join == .cuts);
        if (join == .goes_on and was != null and was.?.mode == camera.mode) lens.before = reachOf(was.?);
        if (join == .goes_on) {
            lens.swing_before = last.swing;
            lens.lean_before = last.lean;
        }
    }
    // A shake somebody asked for goes on from picture to picture.
    if (was) |last| {
        camera.shake_intensity = last.shake_intensity;
        camera.shake_duration = last.shake_duration;
        camera.shake_elapsed = last.shake_elapsed;
    }
    try world.setComponent(entity, Lens, lens);
    try world.setComponent(entity, Camera, camera);
    var place: Transform = .{};
    place.position = math.vec3(view.position[0], view.position[1], view.position[2]);
    place.rotation = view.rotation;
    try world.setComponent(entity, Transform, world_matrices.localOf(world, entity, place));
}

/// How much of the world a camera sees: its angle, or half its height when flat.
fn reachOf(camera: *const Camera) f32 {
    return if (camera.mode == .orthographic) camera.ortho_size else camera.fov;
}

/// The picture is another camera's again: `entity` has nothing of a film left,
/// and says whether that was a cut.
pub fn rest(world: *World, entity: Entity, cut: bool) void {
    if (world.getComponentMut(entity, Camera)) |camera| camera.active = false;
    if (world.getComponentMut(entity, Lens)) |lens| lens.* = .{ .cuts = lens.cuts +% @intFromBool(cut) };
}

test {
    _ = @import("film_stage_tests.zig");
}

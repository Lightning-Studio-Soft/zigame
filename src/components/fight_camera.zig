//! **FightCamera** — the camera of a fight (roadmap Phase 24, docs/FIGHTING.md
//! → "Presentation").
//!
//! On a camera entity: it frames both fighters of its `FightStage` from in
//! front of the stage's plane, pulls back as they separate, shakes on every
//! hit by the hit's hit-stop, and cuts to a close shot of the fighter who
//! starts a super. It writes only the entity's `Transform`, from integers the
//! fight already agreed on and arithmetic with no `exp` or `atan2` in it, so
//! the camera is as reproducible as the fight.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Entity = sparse_set.Entity;

pub const FightCamera = struct {
    /// The `FightStage` whose fighters it frames.
    stage: Entity = sparse_set.null_entity,
    /// Metres in front of the stage's plane, at the closest.
    distance: f32 = 3.2,
    /// The farthest back it pulls, in metres.
    max_distance: f32 = 6.5,
    /// Extra metres back per metre the fighters are apart.
    zoom: f32 = 0.6,
    /// Height of the camera above the stage's origin, in metres.
    height: f32 = 1.3,
    /// Height of the point it looks at, in metres.
    look_height: f32 = 1.0,
    /// How quickly it catches up, as the share of the gap closed per second
    /// (a linear step each frame; 60 or more snaps).
    follow: f32 = 12,
    /// Metres it shakes per frame of a hit's hit-stop.
    shake: f32 = 0.006,
    /// Cut to a close shot of the fighter who starts a super.
    cinematic: bool = true,
    /// The close shot, relative to that fighter: forward, up, and toward the
    /// camera's side of the plane, in metres.
    cinematic_offset: math.Vec = .{ 1.1, 1.3, 1.6, 0 },

    /// Runtime only (never serialised): where the framing is now (before shake).
    position: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: the point it looks at now.
    target: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `position` has been set.
    ready: bool = false,
    /// Runtime only: whether it was on a close shot last frame (a change is a cut).
    in_cinematic: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "stage", .display_name = "Stage", .field_type = .entity, .tooltip = "The FightStage whose fighters it frames." },
    .{ .name = "distance", .display_name = "Distance", .field_type = .float, .min = 0.5, .max = 50.0, .speed = 0.05, .tooltip = "Metres in front of the stage's plane when the fighters are close." },
    .{ .name = "max_distance", .display_name = "Max Distance", .field_type = .float, .min = 0.5, .max = 100.0, .speed = 0.05, .tooltip = "The farthest back it pulls, in metres." },
    .{ .name = "zoom", .display_name = "Zoom", .field_type = .float, .min = 0.0, .max = 5.0, .speed = 0.01, .tooltip = "Extra metres back for every metre the fighters are apart." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = -10.0, .max = 50.0, .speed = 0.05, .tooltip = "Height of the camera above the stage's origin." },
    .{ .name = "look_height", .display_name = "Look Height", .field_type = .float, .min = -10.0, .max = 50.0, .speed = 0.05, .tooltip = "Height of the point between the fighters it looks at. Fixed: it does not rise with a jump." },
    .{ .name = "follow", .display_name = "Follow", .field_type = .float, .min = 0.0, .max = 120.0, .speed = 0.1, .tooltip = "How quickly it catches up (share of the gap per second; 60 or more snaps)." },
    .{ .name = "shake", .display_name = "Shake", .field_type = .float, .min = 0.0, .max = 0.2, .speed = 0.001, .tooltip = "Metres it shakes per frame of a hit's hit-stop; 0 never shakes." },
    .{ .name = "cinematic", .display_name = "Cinematic", .field_type = .bool, .tooltip = "Cut to a close shot of the fighter who starts a super." },
    .{ .name = "cinematic_offset", .display_name = "Cinematic Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "The close shot relative to that fighter: forward, up, and toward the camera's side, in metres." },
};

pub const meta = component_meta.describe(FightCamera, .{
    .name = "FightCamera",
    .category = "Fighting",
    .description = "Frames both fighters of a FightStage, pulls back as they separate, shakes on hits and cuts to a close shot for supers. It goes on the camera, and follows no jump.",
}, &fields);

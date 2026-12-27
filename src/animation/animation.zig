//! Animation (docs/RENDERING.md → "Animation"): glTF skinned-animation
//! evaluation (`animator.zig` — sampling a clip into joint matrices) plus the
//! per-tick system that advances `Animator.time` (`system.zig`). Pure Zig, no
//! C or GPU dependency, so it lives in the core layer and `zig build test`
//! covers it with no device.
const std = @import("std");

pub const animator = @import("animator.zig");
pub const system = @import("system.zig");
/// Every node's TRS before composition, and blending between two of them.
pub const pose = @import("pose.zig");
pub const Pose = pose.Pose;
/// What a skeleton is doing this frame as a recipe of weighted clip samples.
pub const motion = @import("motion.zig");
pub const Recipe = motion.Recipe;
/// The clips and trees laid over the `Animator`'s (`AnimationLayers`).
pub const layers = @import("layers.zig");
pub const Plan = layers.Plan;
/// Which clip, tree or bone a layer's name is, and the nearest real one.
pub const layer_names = @import("layer_names.zig");
/// Blend-tree weights and cycles.
pub const blend = @import("blend.zig");
/// The simulation's models by path (blend-tree cycles, root motion, foot IK).
pub const library = @import("library.zig");
pub const Library = library.Library;
/// The clip's travel moves the entity; the pose keeps the mesh on it.
pub const root_motion = @import("root_motion.zig");
/// Two-bone foot IK: the solver, and the targets the tick finds.
pub const foot_ik = @import("foot_ik.zig");
/// Where a character's face is as it plays, for whoever films it.
pub const face = @import("face.zig");
/// What a bone's name says it is, and a whole skeleton understood: the hips,
/// the trunk, which chains are legs, arms, a tail.
pub const bone_names = @import("bone_names.zig");
pub const rig = @import("rig.zig");
pub const Rig = rig.Rig;
/// Morph-target weights and the vertices they move.
pub const morph = @import("morph.zig");
/// Where a mesh is in a pose, without making the pose.
pub const pose_reach = @import("pose_reach.zig");
/// Animation state machines: the step, the file a machine is, its `when`
/// conditions, and the machines the session has read.
pub const states = @import("states.zig");
pub const states_machine = @import("states_machine.zig");
pub const states_condition = @import("states_condition.zig");
pub const states_file = @import("states_file.zig");
pub const Machine = states_machine.Machine;
pub const EventHook = states.EventHook;
/// Any limb to a point on a surface, the palm or sole turned to it, the
/// fingers closed, the body after what a limb cannot reach (`LimbIk`).
pub const limb_ik = @import("limb_ik.zig");
pub const limb_chain = @import("limb_chain.zig");
pub const limb_match = @import("limb_match.zig");
/// The head and eyes toward a point, each bone within its limit.
pub const look_at = @import("look_at.zig");
/// Poses kept as a file beside a model, and how every loader gets them as
/// clips.
pub const pose_file = @import("pose_file.zig");
pub const clip_file = @import("clip_file.zig");
pub const kept_clips = @import("kept_clips.zig");
/// Bones turned by hand (`PosedBones`), over what the clips play.
pub const bone_turns = @import("bone_turns.zig");
/// Shapes worn for this machine's picture alone, over what the game wears.
pub const shown_shapes = @import("shown_shapes.zig");
pub const rest_frame = @import("rest_frame.zig");
/// Where each limb goes this tick, whether it holds or steps, what it measured.
pub const limb_ik_tick = @import("limb_ik_tick.zig");
/// What a character's physics body makes of its pose, over everything else.
pub const body_pose = @import("body_pose.zig");
/// Where the parts of that body are in the pose a character is drawn in.
pub const body_sample = @import("body_sample.zig");

pub const evaluateLocals = animator.evaluateLocals;
pub const worldMatrices = animator.worldMatrices;
pub const jointMatrices = animator.jointMatrices;
pub const evaluateSkin = animator.evaluateSkin;
pub const skinPosition = animator.skinPosition;
pub const sampleVec3 = animator.sampleVec3;
pub const sampleQuat = animator.sampleQuat;
pub const sampleWeights = animator.sampleWeights;

/// Advances every playing `Animator` (`components.Animator`) by `dt`.
pub const tick = system.tick;
/// `tick` with the engine's hooks (the session's model library).
pub const tickWith = system.tickWith;
pub const Hooks = system.Hooks;
pub const FinishedHook = system.FinishedHook;
pub const BonePose = system.BonePose;
pub const boneWorldTransform = system.boneWorldTransform;
pub const Raycast = system.Raycast;
pub const RayHit = system.RayHit;
pub const PlacedElsewhere = system.PlacedElsewhere;

test {
    std.testing.refAllDecls(@This());
    _ = @import("face.zig");
    _ = @import("bone_names.zig");
    _ = @import("rig.zig");
    _ = @import("states.zig");
    _ = @import("states_machine.zig");
    _ = @import("states_condition.zig");
    _ = @import("states_file.zig");
    _ = @import("body_pose.zig");
    _ = @import("body_sample.zig");
    _ = @import("pose_file.zig");
    _ = @import("clip_file.zig");
    _ = @import("kept_clips.zig");
    _ = @import("bone_turns.zig");
    _ = @import("shown_shapes.zig");
    _ = @import("figure_fixture.zig");
    _ = @import("bone_pairs.zig");
    _ = @import("retarget.zig");
    _ = @import("rest_frame.zig");
    _ = @import("pose_reach.zig");
}

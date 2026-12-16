//! **A fighter's animation, from the fight** (docs/FIGHTING.md → "Animation").
//!
//! Which clip a fighter's model plays and where in it is a function of the
//! fight's state and nothing else: a move plays its clip at the move's frame,
//! a stance or a stun plays the state's clip at the frames it has lasted —
//! at 60 clip frames a second, the fight's own, so a pose is authored on the
//! frame the move's boxes are (a jab whose hit box is out on frames 5–7 shows
//! its extended pose on clip frames 5–7). Hit-stop freezes the pose because
//! it freezes the frame; a rollback re-poses correctly because it restores
//! the frame. There is no animation clock to drift or to save.
//!
//! Stepped animation ("on twos") is integer here too: a pose is held `step`
//! frames, counted from a state's first frame, so frame 5 of a jab on twos is
//! still its frame 5 — never `@floor` of a float time a hair under a whole
//! step (the renderer's own `Animator.step_fps` works in float seconds).
//! Pure, core tier, no allocation.
const std = @import("std");
const match = @import("match.zig");
const frame_data = @import("frame_data.zig");

const Moveset = frame_data.Moveset;
const ClipRef = frame_data.ClipRef;

/// Clip frames in a second: the fight's frame rate.
pub const frames_per_second: u16 = 60;

/// What the model shows this frame.
pub const Pose = struct {
    /// The glTF animation's name (borrowed from the moveset).
    clip: []const u8,
    /// The clip frame, already stepped and held.
    frame: u16,
    /// Whether the clip wraps (the idle and the walks).
    loop: bool,

    /// The clip time in seconds (what `Animator.time` holds).
    pub fn seconds(self: Pose) f32 {
        return @as(f32, @floatFromInt(self.frame)) / @as(f32, @floatFromInt(frames_per_second));
    }
};

/// `frame` held on steps of `step` frames, counted from frame 1: on twos,
/// frames 1 and 2 show 1, frames 3 and 4 show 3. Frame 0 (a state's first
/// frame before it has advanced) is 0.
pub fn stepped(frame: u16, step: u8) u16 {
    if (frame == 0 or step <= 1) return frame;
    return frame - (frame - 1) % step;
}

/// **The pose a fighter in `state` shows**, from its moveset's clips.
pub fn poseFor(state: match.State, set: *const Moveset) Pose {
    const clips = set.animation;
    return switch (state.action) {
        .attack => if (state.move != match.no_move and state.move < set.moves.len) movePose(set.moves[state.move], state.frame, clips.step) else statePose(clips.idle, state.frame, clips.step, true),
        .idle => statePose(clips.idle, state.frame, clips.step, true),
        .walk_forward => statePose(clips.walk_forward, state.frame, clips.step, true),
        .walk_back => statePose(clips.walk_back, state.frame, clips.step, true),
        .crouch => statePose(clips.crouch, state.frame, clips.step, false),
        .jump => statePose(clips.jump, state.frame, clips.step, false),
        .hitstun => statePose(clips.hitstun, state.frame, clips.step, false),
        .blockstun => statePose(clips.blockstun, state.frame, clips.step, false),
        .knockdown => statePose(clips.knockdown, state.frame, clips.step, false),
        .landing => statePose(clips.landing, state.frame, clips.step, false),
        .thrown => statePose(clips.thrown, state.frame, clips.step, false),
        .ko => statePose(clips.ko, state.frame, clips.step, false),
    };
}

fn movePose(move: frame_data.Move, frame: u16, default_step: u8) Pose {
    const step = if (move.step > 0) move.step else default_step;
    return .{ .clip = move.clipName(), .frame = stepped(frame, step), .loop = false };
}

fn statePose(ref: ClipRef, frame: u16, step: u8, loop: bool) Pose {
    const shown = stepped(frame, step);
    if (ref.hold > 0) return .{ .clip = ref.name, .frame = @min(shown, ref.hold), .loop = false };
    return .{ .clip = ref.name, .frame = shown, .loop = loop };
}

test {
    _ = @import("animation_tests.zig");
}

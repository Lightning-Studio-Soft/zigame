//! **FightStage** — where two `Fighter`s fight, and the rounds (roadmap
//! Phase 24, docs/FIGHTING.md).
//!
//! The stage's `Transform` is the fight's origin: fighters stand on its X
//! axis, `y` up. Its walls, the camera's reach and the start marks are here;
//! so are the rounds — a timer, wins, and the phase (intro, fight, round over,
//! match over). The live values are written by the fighting system every
//! frame (a HUD binds `time_left` and the wins); the match's own frame
//! counters are runtime only.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const match = @import("../fighting/match.zig");
const training = @import("../fighting/training.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Entity = sparse_set.Entity;

/// Where a match is.
pub const Phase = enum(u8) {
    /// Fighters at their marks, no input yet.
    intro,
    fight,
    /// A KO or the timer: the round's result shows.
    round_over,
    /// Someone won enough rounds.
    match_over,
};

/// Who drives fighter B in training mode.
pub const DummyMode = enum(u8) {
    /// Player two, as in a match.
    player,
    stand,
    crouch,
    jump,
    /// Blocks everything, low against a low.
    block_all,
    /// Player two drives it and every frame is kept (ten seconds at most).
    record,
    /// Plays the recording back, looping.
    playback,
};

pub const FightStage = struct {
    /// The left-hand fighter at the start.
    fighter_a: Entity = sparse_set.null_entity,
    /// The right-hand fighter at the start.
    fighter_b: Entity = sparse_set.null_entity,
    /// Walls at ± this many metres from the stage's origin.
    half_width: f32 = 4.5,
    /// The farthest apart the two may be, in metres (the camera's reach).
    max_distance: f32 = 3.5,
    /// How far apart the fighters start, in metres.
    start_distance: f32 = 2.4,
    /// Seconds in a round (0: no timer).
    round_seconds: u16 = 99,
    /// Rounds a fighter needs to win the match.
    rounds_to_win: u8 = 2,
    /// Frames of the intro before a round starts.
    intro_frames: u16 = 60,
    /// Frames the round's result shows before the next round.
    outro_frames: u16 = 120,
    /// Live: seconds left in the round.
    time_left: u16 = 99,
    /// Live: the round being fought (1-based).
    round: u8 = 1,
    /// Live: rounds fighter A has won.
    wins_a: u8 = 0,
    /// Live: rounds fighter B has won.
    wins_b: u8 = 0,
    /// Live: where the match is.
    phase: Phase = .intro,
    /// Training mode: no timer, health refilled after every combo, fighter B
    /// driven by `dummy`, and `advantage` measured after every hit or block.
    training: bool = false,
    /// Who drives fighter B in training mode.
    dummy: DummyMode = .player,
    /// Live, training: the last hit's or block's frame advantage for the
    /// attacker (positive: the attacker acts first).
    advantage: i32 = 0,

    /// Runtime only (never serialised): frames spent in `phase`.
    phase_frames: u32 = 0,
    /// Runtime only: frames the round has been fought.
    round_frames: u32 = 0,
    /// Runtime only: the match's hit-stop, its thaw and its frame counter.
    hitstop: u8 = 0,
    thawed: u8 = 0,
    frame: u32 = 0,
    /// Runtime only: how hard the camera shakes (the last hit's hit-stop,
    /// decaying one a frame) — for a camera or a script to read.
    shake: u8 = 0,
    /// Runtime only: whether the round's fighters have been set up.
    ready: bool = false,
    /// Runtime only (training): the advantage readout and the dummy's recording.
    readout: training.Advantage = .{},
    recorder: training.Dummy = .{},
    /// Runtime only: the dummy mode last frame (a change starts a recording or a playback).
    dummy_last: DummyMode = .player,
    /// Runtime only: who started a super (1 fighter A, 2 fighter B, 0 nobody)
    /// and the frames its close shot still holds — a `FightCamera` cuts to it.
    cinematic_side: u8 = 0,
    cinematic_frames: u16 = 0,
    /// Runtime only: active deterministic fighting projectiles (fireballs, etc.).
    projectiles: [match.max_projectiles]match.Projectile = @splat(.{}),
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "fighter_a", .display_name = "Fighter A", .field_type = .entity, .tooltip = "The fighter who starts on the left." },
    .{ .name = "fighter_b", .display_name = "Fighter B", .field_type = .entity, .tooltip = "The fighter who starts on the right." },
    .{ .name = "half_width", .display_name = "Half Width", .field_type = .float, .min = 1.0, .max = 100.0, .speed = 0.1, .tooltip = "The walls, this many metres either side of the stage's origin." },
    .{ .name = "max_distance", .display_name = "Max Distance", .field_type = .float, .min = 0.5, .max = 100.0, .speed = 0.1, .tooltip = "The farthest apart the fighters may be (what the camera can frame), in metres." },
    .{ .name = "start_distance", .display_name = "Start Distance", .field_type = .float, .min = 0.2, .max = 100.0, .speed = 0.1, .tooltip = "How far apart the fighters start each round, in metres." },
    .{ .name = "round_seconds", .display_name = "Round Seconds", .field_type = .int, .min = 0, .max = 999, .tooltip = "Seconds in a round; 0 has no timer." },
    .{ .name = "rounds_to_win", .display_name = "Rounds To Win", .field_type = .int, .min = 1, .max = 9, .tooltip = "Rounds a fighter needs to win the match." },
    .{ .name = "intro_frames", .display_name = "Intro Frames", .field_type = .int, .min = 0, .max = 600, .tooltip = "Frames at the marks before a round starts (60 is a second)." },
    .{ .name = "outro_frames", .display_name = "Outro Frames", .field_type = .int, .min = 0, .max = 1200, .tooltip = "Frames the round's result shows before the next one." },
    .{ .name = "time_left", .display_name = "Time Left", .field_type = .int, .min = 0, .max = 999, .tooltip = "Seconds left in the round (the fight writes it; bind a Text to it)." },
    .{ .name = "round", .display_name = "Round", .field_type = .int, .min = 1, .max = 99, .tooltip = "The round being fought (the fight writes it)." },
    .{ .name = "wins_a", .display_name = "Wins A", .field_type = .int, .min = 0, .max = 9, .tooltip = "Rounds fighter A has won." },
    .{ .name = "wins_b", .display_name = "Wins B", .field_type = .int, .min = 0, .max = 9, .tooltip = "Rounds fighter B has won." },
    .{ .name = "phase", .display_name = "Phase", .field_type = .enum_field, .tooltip = "Where the match is: intro, fight, round_over, match_over (the fight writes it)." },
    .{ .name = "training", .display_name = "Training", .field_type = .bool, .tooltip = "Training mode: no timer, health refilled after every combo, fighter B driven by Dummy, the frame advantage measured." },
    .{ .name = "dummy", .display_name = "Dummy", .field_type = .enum_field, .tooltip = "Who drives fighter B in training: player (player two), stand, crouch, jump, block_all, record (player two drives it and it is kept), playback (the recording, looping)." },
    .{ .name = "advantage", .display_name = "Advantage", .field_type = .int, .min = -200, .max = 200, .tooltip = "Training: the last hit's or block's frame advantage for the attacker; positive means the attacker acts first (the fight writes it)." },
};

pub const meta = component_meta.describe(FightStage, .{
    .name = "FightStage",
    .category = "Fighting",
    .description = "Two Fighters, the stage they stand on (walls, the camera's reach, start marks) and the rounds: timer, wins, phase. How to build a fight: .zigame/recipes/fighting.md.",
}, &fields);

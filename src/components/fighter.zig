//! **Fighter** — a character in a fight (roadmap Phase 24, docs/FIGHTING.md).
//!
//! The entity's moves are a file (`moveset`, a `*.moves.json` under
//! `assets/`); a `FightStage` names two fighters and the fighting system
//! (`fighting/system.zig`) steps them as one integer match every frame,
//! writing their `Transform` from it. The fields below `input_prefix` are the
//! fight's live values, written by the system each frame so a HUD `Bar` can
//! bind `health`, a script can read `action`, and the state digest covers
//! them; the whole simulation state (`state`, `input`) is runtime only.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const match = @import("../fighting/match.zig");
const motion = @import("../fighting/motion.zig");
const frame_data = @import("../fighting/frame_data.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Longest moveset path.
pub const moveset_capacity: usize = 128;
/// Longest input prefix.
pub const prefix_capacity: usize = 16;
/// Boxes a fighter shows in one frame, at most (the overlay's).
pub const max_shown: usize = 12;

/// One box the fighter shows this frame, in world metres on the stage's
/// plane — what the debug draw's `hitboxes` layer outlines.
pub const ShownBox = struct {
    kind: frame_data.BoxKind = .hurt,
    min: [2]f32 = .{ 0, 0 },
    max: [2]f32 = .{ 0, 0 },
};

pub const Fighter = struct {
    /// Project-relative moveset file, e.g. `assets/fighters/rei.moves.json`.
    moveset: [moveset_capacity]u8 = @splat(0),
    moveset_len: u8 = 0,
    /// Which player drives it (1 or 2): that player's own controller, or, for
    /// player 1, the keyboard.
    player: u8 = 1,
    /// Player 1's actions of this prefix drive it too (`p2_` reads `p2_left`,
    /// `p2_light`, …), so two people share one keyboard's map.
    input_prefix: [prefix_capacity]u8 = @splat(0),
    input_prefix_len: u8 = 0,
    /// Turn the entity to face its opponent (yaw ±90°: a model that faces +Z).
    turn_model: bool = true,
    /// Live: health left (the moveset's full value at each round's start).
    health: i32 = 0,
    /// Live: meter (supers spend it).
    meter: i32 = 0,
    /// Live: hits taken in the current combo.
    combo: u16 = 0,
    /// Live: what the fighter is doing.
    action: match.Action = .idle,

    /// Runtime only (never serialised): the fighter's simulation state.
    state: match.State = .{},
    /// Runtime only: its input buffer.
    input: motion.Buffer = .{},
    /// Runtime only: whether `state` has been set up from the moveset.
    ready: bool = false,
    /// Runtime only: the boxes it shows this frame (hurt, push, and the hit
    /// and throw boxes that are out), written by the fight for the overlay.
    shown: [max_shown]ShownBox = @splat(.{}),
    shown_count: u8 = 0,
    /// Runtime only: the depth (world z) of the stage's plane.
    plane_z: f32 = 0,
    /// Runtime only: one-frame scripted/AI input override (`zigame.fight.set_input`).
    override_active: bool = false,
    override_input: match.Input = .{},

    /// The boxes shown this frame.
    pub fn shownBoxes(self: *const Fighter) []const ShownBox {
        return self.shown[0..self.shown_count];
    }

    pub fn movesetPath(self: *const Fighter) []const u8 {
        return self.moveset[0..self.moveset_len];
    }

    pub fn inputPrefix(self: *const Fighter) []const u8 {
        return self.input_prefix[0..self.input_prefix_len];
    }

    /// Set the moveset path (cut to the capacity).
    pub fn setMoveset(self: *Fighter, path: []const u8) void {
        const length = @min(path.len, moveset_capacity - 1);
        @memcpy(self.moveset[0..length], path[0..length]);
        self.moveset[length] = 0;
        self.moveset_len = @intCast(length);
    }

    /// Set the input prefix (cut to the capacity).
    pub fn setInputPrefix(self: *Fighter, prefix: []const u8) void {
        const length = @min(prefix.len, prefix_capacity - 1);
        @memcpy(self.input_prefix[0..length], prefix[0..length]);
        self.input_prefix[length] = 0;
        self.input_prefix_len = @intCast(length);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "moveset", .display_name = "Moveset", .field_type = .string, .len_field = "moveset_len", .tooltip = "Project-relative moves file, e.g. assets/fighters/juniper.moves.json: its boxes, frames and commands. Every key is in .zigame/fighting/moves.md." },
    .{ .name = "player", .display_name = "Player", .field_type = .int, .min = 1, .max = 8, .tooltip = "Which player drives this fighter." },
    .{ .name = "input_prefix", .display_name = "Input Prefix", .field_type = .string, .len_field = "input_prefix_len", .tooltip = "Put before every action name it reads: p2_ reads p2_left, p2_light and so on, so two players share one keyboard." },
    .{ .name = "turn_model", .display_name = "Turn Model", .field_type = .bool, .tooltip = "Turn the entity to face its opponent (a model that faces +Z). Turned, not mirrored: facing left, it shows its other side." },
    .{ .name = "health", .display_name = "Health", .field_type = .int, .min = 0, .max = 1_000_000, .tooltip = "Health left. Set from the moveset at each round's start; the fight writes it every frame (bind a Bar to it)." },
    .{ .name = "meter", .display_name = "Meter", .field_type = .int, .min = 0, .max = 1_000_000, .tooltip = "Super meter. Hits fill it; a super spends it." },
    .{ .name = "combo", .display_name = "Combo", .field_type = .int, .min = 0, .max = 1000, .tooltip = "Hits taken in the current combo (the fight writes it)." },
    .{ .name = "action", .display_name = "Action", .field_type = .enum_field, .tooltip = "What the fighter is doing now (the fight writes it): idle, walking, crouching, jumping, attacking, in hitstun or blockstun, knocked down, landing, thrown, KO." },
};

pub const meta = component_meta.describe(Fighter, .{
    .name = "Fighter",
    .category = "Fighting",
    .description = "A character in a fight: its moves come from a *.moves.json file (the format: .zigame/fighting/moves.md), a FightStage steps it frame by frame.",
}, &fields);

test {
    _ = @import("fighter_tests.zig");
}

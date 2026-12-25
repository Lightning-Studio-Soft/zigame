//! **An emitter as numbers** (docs/EFFECTS.md -> "How it runs"): the plain
//! structs the simulation and the drawing read, the same bytes on the
//! processor and in the shaders (`shaders/effects_common.wgsl` mirrors them
//! field by field; `gpu/effects_sim_tests.zig` checks sizes and results).
//!
//! `compile.zig` fills `Emitter` once from the file; a `Step` says what moved
//! and what is born in one sixtieth of a second.
const std = @import("std");
const definition_mod = @import("definition.zig");
const curve_mod = @import("curve.zig");

/// The simulation's step, in seconds of the effect's own time.
pub const step_seconds: f32 = 1.0 / 60.0;
pub const steps_per_second = 60;

/// Particles a compute workgroup steps at once: an emitter's places in the
/// buffer are a whole number of these.
pub const block_size = 64;

/// The places on its way that a particle which draws a trail remembers.
pub const trail_samples = 16;

/// One particle. `life` 0 is an empty place.
pub const Particle = extern struct {
    position: [3]f32 = .{ 0, 0, 0 },
    age: f32 = 0,
    velocity: [3]f32 = .{ 0, 0, 0 },
    life: f32 = 0,
    size: f32 = 0,
    turn: f32 = 0,
    spin: f32 = 0,
    /// A number of its own, 0..1: which frame, how bright, which light.
    own: f32 = 0,
    /// Which `Emitter` it belongs to.
    emitter: u32 = 0,
    /// Which particle of the emitter it is, from its first.
    serial: u32 = 0,
    flags: u32 = 0,
    /// Metres it has gone.
    travelled: f32 = 0,

    pub fn isAlive(self: *const Particle) bool {
        return self.life > 0;
    }

    /// How fast it goes, in metres per second.
    pub fn speed(self: *const Particle) f32 {
        const way = self.velocity;
        return @sqrt(way[0] * way[0] + way[1] * way[1] + way[2] * way[2]);
    }
};

/// What happened to a particle in the step just made (`Particle.flags`): what
/// its emitter's children look for.
pub const born: u32 = 1;
pub const died: u32 = 2;
pub const hit: u32 = 4;
/// It came to rest on what it hit (`on_hit: stick`) and moves no more.
pub const stuck: u32 = 8;
/// Bits 8..15 count its hits, so each hit's children have places of their own.
pub const hits_shift = 8;
pub const events_mask: u32 = born | died | hit;
/// How many hits in a row keep their children apart.
pub const hit_places = 3;

/// One force, in the effect's own directions and metres.
pub const Force = extern struct {
    /// kind (`ForceKind`), octaves, toward (`Toward`), 0.
    kind: [4]u32 = .{ 0, 0, 0, 0 },
    /// strength, grip, radius, arrive.
    amount: [4]f32 = .{ 0, 0, 0, 0 },
    /// Its middle; the width of one curl.
    at: [4]f32 = .{ 0, 0, 0, 1 },
    /// The axis or the direction; how fast the noise changes.
    axis: [4]f32 = .{ 0, 1, 0, 0 },
    /// inward, lift, gust, 0.
    more: [4]f32 = .{ 0, 0, 0, 0 },
};

/// One emitter of one playing effect. Lengths are metres of the effect at its
/// own size: a `Step` carries how much larger it plays.
pub const Emitter = extern struct {
    /// First place in the particle buffer, places, seed, flags (`flag_*`).
    places: [4]u32 = .{ 0, 0, 0, 0 },
    /// First table row, forces, the sprite's layer, the sprite's flags.
    refer: [4]u32 = .{ 0, 0, 0, 0 },
    /// The parent's first place, its places, children a parent's place, event (`EventKind`).
    parent: [4]u32 = .{ 0, 0, 0, 0 },
    /// Shape kind, collide, on_hit, first surface point.
    kinds: [4]u32 = .{ 0, 0, 0, 0 },
    /// radius, inner, arc (radians), spread (radians).
    shape: [4]f32 = .{ 0, 0, 0, 0 },
    /// A box's sides or a line's end; children a second (`alive`).
    extent: [4]f32 = .{ 0, 0, 0, 0 },
    /// Where it is in the effect; outward.
    offset: [4]f32 = .{ 0, 0, 0, 0 },
    /// Which way (length 1); how much of the effect's movement it takes.
    direction: [4]f32 = .{ 0, 1, 0, 0 },
    /// speed low and high, life low and high.
    speed_life: [4]f32 = .{ 0, 0, 1, 1 },
    /// size low and high, turn low and high (radians).
    size_turn: [4]f32 = .{ 0, 0, 0, 0 },
    /// spin low and high (radians a second), gravity (metres per second squared), drag.
    motion: [4]f32 = .{ 0, 0, 0, 0 },
    /// bounce, slide, surface points, how firmly the weather's wind takes it.
    contact: [4]f32 = .{ 0, 0, 0, 0 },
    /// glow, width over height, stretch, vary.
    look: [4]f32 = .{ 1, 1, 0, 0 },
    /// lit, soft, nearer, distort.
    surface: [4]f32 = .{ 0, 0, 0, 0 },
    /// columns, rows, frames a second, frames.
    sheet: [4]f32 = .{ 1, 1, 0, 1 },
    /// The slowest the curves by speed know, one over how much faster the
    /// fastest is, 0, 0.
    by_speed: [4]f32 = .{ 0, 0, 0, 0 },
    forces: [definition_mod.max_forces]Force = @splat(.{}),
};

/// `Emitter.places[3]`.
pub const flag_effect_space: u32 = 1;
pub const flag_additive: u32 = 2;
/// It has a `heat` gradient, and its sprite hot parts.
pub const flag_heat: u32 = 4;
pub const flag_sheet_loop: u32 = 8;
pub const flag_sheet_random: u32 = 16;
pub const flag_sheet_blend: u32 = 32;
pub const flag_face_up: u32 = 64;
pub const flag_face_out: u32 = 128;
pub const flag_distort: u32 = 256;
pub const flag_face_front: u32 = 512;
/// It looks different when it is fast: its last two rows are read as well.
pub const flag_by_speed: u32 = 1024;

/// What moved and what is born in one step of one emitter.
pub const Step = extern struct {
    /// Where the effect is at the end of the step; how much larger it plays.
    place: [4]f32 = .{ 0, 0, 0, 1 },
    /// Where it was at the start of the step; the effect's time at its end.
    before: [4]f32 = .{ 0, 0, 0, 0 },
    /// How it is turned (a quaternion).
    turned: [4]f32 = .{ 0, 0, 0, 1 },
    /// Its velocity; seconds in this step.
    velocity: [4]f32 = .{ 0, 0, 0, step_seconds },
    /// Where its target is; the height of its ground.
    target: [4]f32 = .{ 0, 0, 0, 0 },
    /// First particle born, how many, 0, 0.
    birth: [4]u32 = .{ 0, 0, 0, 0 },
    /// The weather's wind there, in metres a second of its own time; 0.
    wind: [4]f32 = .{ 0, 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(Particle) == 64);
    std.debug.assert(@sizeOf(Force) == 80);
    std.debug.assert(@sizeOf(Emitter) == 16 * 16 + definition_mod.max_forces * 80);
    std.debug.assert(@sizeOf(Step) == 112);
}

/// Rows of an emitter's table, each `curve.table_size` samples from birth to
/// death, the last two from slow to fast.
pub const row_color = 0;
/// The heat's gradient, coolest to hottest (not over life).
pub const row_heat = 1;
/// size, glow, heat over life, 0.
pub const row_scale = 2;
/// How strong forces 0..3 and 4..5 are.
pub const row_forces = 3;
pub const row_forces_more = 4;
pub const row_speed_color = 5;
/// size, glow, heat by speed, 1.
pub const row_speed_scale = 6;
pub const table_rows = 7;

/// The curves of one emitter as samples: what the shaders read.
pub const Table = [table_rows][curve_mod.table_size][4]f32;

/// Column of `row` at `along` (0..1), straight between two samples: the same
/// arithmetic the shaders use.
pub fn readTable(table: *const Table, row: usize, along: f32) [4]f32 {
    const place = std.math.clamp(along, 0, 1) * (curve_mod.table_size - 1);
    const low: usize = @min(@as(usize, @intFromFloat(place)), curve_mod.table_size - 2);
    const share = place - @as(f32, @floatFromInt(low));
    var out: [4]f32 = undefined;
    for (&out, table[row][low], table[row][low + 1]) |*lane, first, second| lane.* = first + (second - first) * share;
    return out;
}

/// What a particle's curves make of it at one moment.
pub const Look = struct {
    /// How many times its size, its glow and its heat; 0.
    scale: [4]f32,
    color: [4]f32,
};

/// How a particle of `emitter` looks `along` its life at `speed`, in metres
/// per second of an effect at its own size: what the shaders work out too.
pub fn lookAt(emitter: *const Emitter, table: *const Table, along: f32, speed: f32) Look {
    var out: Look = .{ .scale = readTable(table, row_scale, along), .color = readTable(table, row_color, along) };
    if (emitter.places[3] & flag_by_speed == 0) return out;
    const share = (speed - emitter.by_speed[0]) * emitter.by_speed[1];
    for (&out.scale, readTable(table, row_speed_scale, share)) |*lane, factor| lane.* *= factor;
    for (&out.color, readTable(table, row_speed_color, share)) |*lane, factor| lane.* *= factor;
    return out;
}

/// A place on a surface or a bone that a particle can start from.
pub const SurfacePoint = extern struct {
    position: [3]f32 = .{ 0, 0, 0 },
    /// A surface: how far to the next such place, in metres. A particle starts
    /// anywhere between them.
    apart: f32 = 0,
    normal: [3]f32 = .{ 0, 1, 0 },
    pad: f32 = 0,
};

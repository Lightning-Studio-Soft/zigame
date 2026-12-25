//! **What an effect file says** (docs/EFFECTS.md): every block and every field
//! of `effects/<name>.effect.json`, with its default, its limits and one line
//! of help. Nothing else lists them: the parser and the writer
//! (`format.zig`), the checks, the generated docs table and the tool that
//! answers "what can an emitter do" all read the declarations here.
//!
//! A new field is added with today's behaviour as its default: a file that
//! does not write it plays as before.
const std = @import("std");
const curve = @import("curve.zig");

pub const Range = curve.Range;
pub const Curve = curve.Curve;
pub const Gradient = curve.Gradient;
pub const Color = curve.Color;

/// The most parts of one kind a file holds.
pub const max_parts = 16;
/// The most forces one emitter feels.
pub const max_forces = 6;
/// The most places something comes into one box of a fluid.
pub const max_pours = 4;
/// The most settings a file declares, and the most fields one of them drives.
pub const max_settings = 8;
pub const max_drives = 24;
/// The most particles one emitter keeps alive: simulated on the processor,
/// and on the graphics card.
pub const max_cpu_particles = 4096;
pub const max_gpu_particles = 262_144;
/// The share of its own size a part that does not turn to the camera fades
/// over where it meets a wall or the ground, if its file does not say over how
/// many metres. (One that does is a ball there, `effects_soft.wgsl`.)
pub const own_soft: f32 = 0.15;
/// The picture of a beam that names none: a bright line with soft sides, so a
/// strip of it has soft ends too (`gpu/effects_strips.zig`: `Round`).
pub const beam_sprite = "beam";

/// A name or a path of at most `capacity` bytes, held in place.
pub fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: u8 = 0,

        const Self = @This();
        pub const max_len = capacity;

        /// `text`, or null when it is too long.
        pub fn of(text: []const u8) ?Self {
            if (text.len > capacity) return null;
            var self: Self = .{ .len = @intCast(text.len) };
            @memcpy(self.bytes[0..text.len], text);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(self: *const Self, text: []const u8) bool {
            return std.mem.eql(u8, self.slice(), text);
        }
    };
}

pub const Name = Text(31);
pub const Path = Text(127);
pub const Sentence = Text(200);

/// A field's one line of help and what it accepts.
pub const Info = struct {
    help: []const u8,
    /// The least and the most a number in it may be (each end of a range,
    /// each key of a curve, each lane of a place).
    least: f32 = -1e6,
    most: f32 = 1e6,
};

/// How much a scene misses an effect that a budget leaves out.
pub const Importance = enum(u8) { low = 0, normal = 1, high = 2 };

/// A number or a colour the game sets by name.
pub const Setting = struct {
    name: Name = .{},
    about: Sentence = .{},
    number: ?f32 = null,
    color: ?Color = null,
    least: f32 = 0,
    most: f32 = 100,
    drives: []Path = &.{},

    pub const info = struct {
        pub const name: Info = .{ .help = "What the game calls it: `color`, `strength`, `density`. `size`, `speed`, `target`, `seed` and `weather_wind` are every effect's own and need no entry." };
        pub const about: Info = .{ .help = "One line on what it changes." };
        pub const number: Info = .{ .help = "Its value when nobody sets it. What it drives is multiplied by (value / this): twice this number doubles the rate, the size or the brightness it drives." };
        pub const color: Info = .{ .help = "The effect's main colour, instead of `number`. Setting another turns every colour it drives the same way: the main one becomes exactly that colour, a white core stays white.", .least = 0, .most = 64 };
        pub const least: Info = .{ .help = "The least a game may set `number` to." };
        pub const most: Info = .{ .help = "The most a game may set `number` to." };
        pub const drives: Info = .{ .help = "The fields it changes, as `part.field`: `flames.rate`, `glow.strength`, `sparks.shape.radius`, `sparks.forces.noise.strength`. What a particle `plays` has it too, when its file has one of that name." };
    };
};

/// Where an emitter's particles appear.
pub const ShapeKind = enum(u8) { point = 0, line = 1, disc = 2, ring = 3, sphere = 4, shell = 5, box = 6, cone = 7, mesh = 8, skeleton = 9 };

pub const Shape = struct {
    kind: ShapeKind = .point,
    radius: f32 = 0.5,
    inner: f32 = 0,
    size: [3]f32 = .{ 1, 1, 1 },
    to: [3]f32 = .{ 0, 0, 1 },
    arc: f32 = 360,
    mesh: Path = .{},
    bones: Path = .{},

    pub const info = struct {
        pub const kind: Info = .{ .help = "point; line (to `to`); disc, ring (flat, facing `direction`); sphere, shell (its skin); box; cone (a disc that opens by `spread`); mesh (the surface of `mesh`, or of what the effect is on); skeleton (along the bones of the character it is on)." };
        pub const radius: Info = .{ .help = "Metres, for disc, ring, sphere, shell and cone; how far off the bone for skeleton.", .least = 0, .most = 1000 };
        pub const inner: Info = .{ .help = "The hole in a disc, a sphere or a ring's width inwards, as a share of `radius`.", .least = 0, .most = 1 };
        pub const size: Info = .{ .help = "A box's width, height and depth in metres.", .least = 0, .most = 1000 };
        pub const to: Info = .{ .help = "Where a line ends, in metres from the emitter." };
        pub const arc: Info = .{ .help = "How much of a disc or a ring is used, in degrees.", .least = 0, .most = 360 };
        pub const mesh: Info = .{ .help = "A model of the project (`assets/rock.glb`) or cube, sphere, plane; empty takes the model of the entity the effect is on." };
        pub const bones: Info = .{ .help = "Only the bones whose name holds this text; empty is every bone." };
    };
};

/// What pushes particles about.
pub const ForceKind = enum(u8) { push = 0, wind = 1, vortex = 2, noise = 3, pull = 4 };

/// What a force or a beam points at.
pub const Toward = enum(u8) { place = 0, target = 1 };

pub const Force = struct {
    name: Name = .{},
    kind: ForceKind = .noise,
    strength: f32 = 1,
    grip: f32 = 4,
    at: [3]f32 = .{ 0, 0, 0 },
    axis: [3]f32 = .{ 0, 1, 0 },
    to: [3]f32 = .{ 0, 0, 0 },
    toward: Toward = .place,
    radius: f32 = 0,
    scale: f32 = 1,
    speed: f32 = 0.5,
    octaves: u32 = 1,
    inward: f32 = 0,
    lift: f32 = 0,
    gust: f32 = 0,
    arrive: f32 = 0,
    over_life: Curve = .flat(1),

    pub const info = struct {
        pub const name: Info = .{ .help = "What a setting's `drives` calls it; its kind when empty." };
        pub const kind: Info = .{ .help = "push (one steady direction, `to`); wind (air moving at `to`); vortex (air turning about `axis`); noise (air that curls and never piles up); pull (towards `at` or the target, or away with a negative strength)." };
        pub const strength: Info = .{ .help = "Metres per second squared for push, noise and pull; the turning speed in metres per second for vortex; a multiplier of `to` for wind.", .least = -10000, .most = 10000 };
        pub const grip: Info = .{ .help = "How firmly wind and a vortex carry a particle, per second: 1 is a stone, 10 is a feather.", .least = 0, .most = 60 };
        pub const at: Info = .{ .help = "Its middle, in metres from the effect." };
        pub const axis: Info = .{ .help = "What a vortex turns about." };
        pub const to: Info = .{ .help = "The direction of a push, or the air's velocity in metres per second for wind." };
        pub const toward: Info = .{ .help = "place (its own `at`) or target (the effect's target, which the game sets)." };
        pub const radius: Info = .{ .help = "It fades out this far from its middle, in metres; 0 reaches everywhere.", .least = 0, .most = 10000 };
        pub const scale: Info = .{ .help = "How wide one curl of the noise is, in metres.", .least = 0.01, .most = 1000 };
        pub const speed: Info = .{ .help = "How fast the noise changes, in curls a second.", .least = 0, .most = 100 };
        pub const octaves: Info = .{ .help = "Finer curls inside the big ones: 1, 2 or 3.", .least = 1, .most = 3 };
        pub const inward: Info = .{ .help = "Metres per second towards a vortex's axis (negative: outwards).", .least = -1000, .most = 1000 };
        pub const lift: Info = .{ .help = "Metres per second along a vortex's axis.", .least = -1000, .most = 1000 };
        pub const gust: Info = .{ .help = "How much of the wind comes and goes: 0 steady, 1 in gusts.", .least = 0, .most = 1 };
        pub const arrive: Info = .{ .help = "A particle a pull brings this close, in metres, is done; 0 never.", .least = 0, .most = 100 };
        pub const over_life: Info = .{ .help = "How strong it is over a particle's life.", .least = -100, .most = 100 };
    };
};

/// What an emitter whose particles come from another's waits for.
pub const EventKind = enum(u8) { birth = 0, death = 1, hit = 2, alive = 3 };

/// Particles that come from another emitter's particles.
pub const ParentEvent = struct {
    emitter: Name = .{},
    on: EventKind = .death,
    count: u32 = 8,
    rate: f32 = 20,

    pub const info = struct {
        pub const emitter: Info = .{ .help = "The emitter of this file whose particles start these." };
        pub const on: Info = .{ .help = "birth, death, hit (it ran into something) or alive (all the time it lives, `rate` a second: smoke behind a spark)." };
        pub const count: Info = .{ .help = "How many each birth, death or hit starts.", .least = 1, .most = 1024 };
        pub const rate: Info = .{ .help = "How many a second each living one leaves behind, for `alive`.", .least = 0, .most = 1000 };
    };
};

/// When a particle plays another effect.
pub const PlayOn = enum(u8) { birth = 0, death = 1, hit = 2 };

/// Another effect that begins where one of an emitter's particles is.
pub const Plays = struct {
    effect: Path = .{},
    on: PlayOn = .hit,
    size: Range = .one(1),
    most: u32 = 8,

    pub const info = struct {
        pub const effect: Info = .{ .help = "The effect that begins there: `explosion`, `hit_stone`, a file of the project. One that loops goes once through." };
        pub const on: Info = .{ .help = "hit (it ran into something: what it plays stands on that), death or birth." };
        pub const size: Info = .{ .help = "How large it plays, as a share of this effect's own size.", .least = 0.01, .most = 100 };
        pub const most: Info = .{ .help = "How many of them this emitter has going at once; one more is left out. A mark that still lies there does not count.", .least = 1, .most = 64 };
    };
};

/// What a particle looks like by how fast it is, on top of what it looks like
/// by its age.
pub const BySpeed = struct {
    speed: Range = .between(0, 10),
    size: Curve = .flat(1),
    color: Gradient = .flat(curve.white),
    glow: Curve = .flat(1),
    heat: Curve = .flat(1),

    pub const info = struct {
        pub const speed: Info = .{ .help = "The slow end and the fast end of the curves, in metres per second; what is slower or faster than that looks like the nearer end.", .least = 0, .most = 1000 };
        pub const size: Info = .{ .help = "Multiplies its size, from slow to fast.", .least = 0, .most = 100 };
        pub const color: Info = .{ .help = "Multiplies its colour, from slow to fast: `[\"#ff3a08\", \"#ffffff\"]` is red when it is slow and its own colour when it is fast.", .least = 0, .most = 64 };
        pub const glow: Info = .{ .help = "Multiplies `glow`, from slow to fast.", .least = 0, .most = 100 };
        pub const heat: Info = .{ .help = "Multiplies how hot its hot parts are, from slow to fast.", .least = 0, .most = 4 };
    };
};

/// Whether particles stay where they were left or move with the effect.
pub const Space = enum(u8) { world = 0, effect = 1 };
pub const Collide = enum(u8) { none = 0, ground = 1, physics = 2, screen = 3 };
pub const OnHit = enum(u8) { bounce = 0, stick = 1, die = 2 };
pub const Draw = enum(u8) { sprite = 0, mesh = 1, trail = 2 };
pub const Facing = enum(u8) { camera = 0, up = 1, out = 2, front = 3 };
pub const Blend = enum(u8) { alpha = 0, additive = 1 };
pub const Play = enum(u8) { once = 0, loop = 1, random = 2 };

/// A picture that holds many frames.
pub const Sheet = struct {
    columns: u32 = 1,
    rows: u32 = 1,
    play: Play = .once,
    fps: f32 = 12,
    blend: bool = true,

    pub const info = struct {
        pub const columns: Info = .{ .help = "Frames across the sprite's picture.", .least = 1, .most = 16 };
        pub const rows: Info = .{ .help = "Frames down it.", .least = 1, .most = 16 };
        pub const play: Info = .{ .help = "once (over the particle's life), loop (at `fps`), random (each keeps one frame)." };
        pub const fps: Info = .{ .help = "Frames a second, for loop.", .least = 0, .most = 120 };
        pub const blend: Info = .{ .help = "Fade between frames, so few frames still move smoothly." };
    };
};

/// Small lights some of an emitter's particles carry.
pub const ParticleLight = struct {
    strength: f32 = 0,
    range: f32 = 2,
    one_in: u32 = 4,

    pub const info = struct {
        pub const strength: Info = .{ .help = "How bright a particle's own light is; 0 is none.", .least = 0, .most = 1000 };
        pub const range: Info = .{ .help = "How far it reaches, in metres.", .least = 0.01, .most = 100 };
        pub const one_in: Info = .{ .help = "One particle in this many carries a light; at most eight an emitter.", .least = 1, .most = 1000 };
    };
};

/// **Many small things that live and die**: flames, sparks, smoke, rain.
pub const Emitter = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0,
    rate: f32 = 0,
    rate_over_time: Curve = .flat(1),
    burst: Range = .{},
    burst_every: f32 = 0,
    per_metre: f32 = 0,
    most: u32 = 0,
    parent: ?ParentEvent = null,
    plays: ?Plays = null,

    life: Range = .one(1),
    where: Toward = .place,
    offset: [3]f32 = .{ 0, 0, 0 },
    shape: Shape = .{},
    direction: [3]f32 = .{ 0, 1, 0 },
    speed: Range = .{},
    spread: f32 = 0,
    outward: f32 = 0,
    inherit: f32 = 0,
    space: Space = .world,

    gravity: f32 = 0,
    drag: f32 = 0,
    drift: f32 = 0,
    forces: []Force = &.{},
    collide: Collide = .none,
    bounce: f32 = 0.35,
    slide: f32 = 0.7,
    on_hit: OnHit = .bounce,

    draw: Draw = .sprite,
    sprite: Path = Path.of("soft").?,
    sheet: Sheet = .{},
    facing: Facing = .camera,
    size: Range = .one(0.2),
    size_over_life: Curve = .flat(1),
    aspect: f32 = 1,
    stretch: f32 = 0,
    turn: Range = .{},
    spin: Range = .{},
    color: Gradient = .flat(curve.white),
    vary: f32 = 0,
    heat: ?Gradient = null,
    heat_over_life: Curve = .flat(1),
    glow: f32 = 1,
    glow_over_life: Curve = .flat(1),
    by_speed: ?BySpeed = null,
    blend: Blend = .alpha,
    lit: f32 = 0,
    normal: Path = .{},
    soft: ?f32 = null,
    nearer: f32 = 0,
    distort: f32 = 0,
    mesh: Path = .{},
    trail: f32 = 0.3,
    light: ParticleLight = .{},

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it; each part of a file has its own name." };
        pub const at: Info = .{ .help = "Seconds into the effect it starts.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it goes on making particles; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const rate: Info = .{ .help = "Particles a second.", .least = 0, .most = 200000 };
        pub const rate_over_time: Info = .{ .help = "Multiplies `rate` from its start to its end.", .least = 0, .most = 100 };
        pub const burst: Info = .{ .help = "How many appear at once when it starts.", .least = 0, .most = 200000 };
        pub const burst_every: Info = .{ .help = "Seconds between bursts; 0 is one burst.", .least = 0, .most = 600 };
        pub const per_metre: Info = .{ .help = "Particles for each metre the effect moves.", .least = 0, .most = 1000 };
        pub const most: Info = .{ .help = "The most alive at once; 0 is worked out from the rate, the bursts and the life.", .least = 0, .most = max_gpu_particles };
        pub const parent: Info = .{ .help = "Its particles come from another emitter's: `{\"emitter\": \"rocket\", \"on\": \"death\", \"count\": 60}`." };
        pub const plays: Info = .{ .help = "Its particles play another effect where they land, die or appear: `{\"effect\": \"explosion\", \"on\": \"hit\"}`." };
        pub const life: Info = .{ .help = "Seconds one lives.", .least = 0.01, .most = 120 };
        pub const where: Info = .{ .help = "place (it is where the effect is) or target (where the effect's target is: the sparks at the end of a ray)." };
        pub const offset: Info = .{ .help = "Where it is, in metres from the effect, or from its target." };
        pub const shape: Info = .{ .help = "Where its particles appear." };
        pub const direction: Info = .{ .help = "Which way they start, turned with the effect." };
        pub const speed: Info = .{ .help = "Metres per second they start with.", .least = -1000, .most = 1000 };
        pub const spread: Info = .{ .help = "Degrees they may start off `direction`: 0 a straight jet, 90 half a ball, 180 every way.", .least = 0, .most = 180 };
        pub const outward: Info = .{ .help = "How much of the speed goes away from the shape's middle instead of along `direction`.", .least = 0, .most = 1 };
        pub const inherit: Info = .{ .help = "How much of the effect's own movement (or of the parent particle's) they start with.", .least = -4, .most = 4 };
        pub const space: Info = .{ .help = "world (they stay where they were left) or effect (they move with it)." };
        pub const gravity: Info = .{ .help = "How much they fall: 1 is a stone, 0 floats, below 0 rises.", .least = -100, .most = 100 };
        pub const drag: Info = .{ .help = "How fast the air stops them, per second.", .least = 0, .most = 60 };
        pub const drift: Info = .{ .help = "How firmly the wind of the scene's `Weather` takes them along, per second: 0 not at all, 0.3 smoke, 1.5 a snowflake. A sprite that keeps its place (`space`: `effect`) leans in it instead: 1 for a flame.", .least = 0, .most = 60 };
        pub const forces: Info = .{ .help = "What pushes them about; at most six." };
        pub const collide: Info = .{ .help = "none; ground (the level of the effect's place); physics (the game's colliders; for a few hundred); screen (whatever the camera sees, for thousands)." };
        pub const bounce: Info = .{ .help = "How much speed a hit gives back.", .least = 0, .most = 1 };
        pub const slide: Info = .{ .help = "How much speed along the surface a hit leaves.", .least = 0, .most = 1 };
        pub const on_hit: Info = .{ .help = "bounce, stick (stay there) or die." };
        pub const draw: Info = .{ .help = "sprite (a picture that faces the camera), mesh (`mesh`, lit like the world, for up to a few hundred), trail (the line each one leaves)." };
        pub const sprite: Info = .{ .help = "A built-in picture (soft, glow, spark, smoke, fire, ... `zigame effect <project> sprites` lists them) or a PNG of the project." };
        pub const sheet: Info = .{ .help = "How a picture that holds many frames is cut and played; the built-in ones know their own." };
        pub const facing: Info = .{ .help = "camera, up (flat on the ground, turned with the effect: a ring, a circle of light), front (upright, the way the effect faces: a portal) or out (away from the shape's middle)." };
        pub const size: Info = .{ .help = "Metres across.", .least = 0, .most = 1000 };
        pub const size_over_life: Info = .{ .help = "Multiplies `size` from birth to death.", .least = 0, .most = 100 };
        pub const aspect: Info = .{ .help = "Width over height: 1 is square, 0.2 a needle.", .least = 0.01, .most = 100 };
        pub const stretch: Info = .{ .help = "Metres of length for each metre per second, along its movement: a spark, a raindrop.", .least = 0, .most = 10 };
        pub const turn: Info = .{ .help = "Degrees it is turned when it appears.", .least = -3600, .most = 3600 };
        pub const spin: Info = .{ .help = "Degrees a second it turns.", .least = -3600, .most = 3600 };
        pub const color: Info = .{ .help = "One colour, or colours from birth to death; the last two digits of `#rrggbbaa` are how solid it is.", .least = 0, .most = 64 };
        pub const vary: Info = .{ .help = "How much brightness differs from one to the next.", .least = 0, .most = 1 };
        pub const heat: Info = .{ .help = "The light of a sprite's hot parts (`fire`, `blast`), from the coolest to the hottest; the cold parts keep `color`.", .least = 0, .most = 64 };
        pub const heat_over_life: Info = .{ .help = "How hot it is from birth to death: 1 as drawn, 0 burnt out.", .least = 0, .most = 4 };
        pub const glow: Info = .{ .help = "How bright its light is; past 1 it blooms.", .least = 0, .most = 1000 };
        pub const glow_over_life: Info = .{ .help = "Multiplies `glow` from birth to death.", .least = 0, .most = 100 };
        pub const by_speed: Info = .{ .help = "Its size, colour and light by how fast it moves: `{\"speed\": [1, 8], \"color\": [\"#ff3a08\", \"#ffffff\"]}`." };
        pub const blend: Info = .{ .help = "alpha (it covers what is behind: smoke, dust) or additive (it adds light: fire, sparks, magic)." };
        pub const lit: Info = .{ .help = "How much the scene's lights and shadows shade it: 0 its own colour, 1 like the world.", .least = 0, .most = 1 };
        pub const normal: Info = .{ .help = "The normal map of a sprite of your own, for `lit`; the built-in smoke has its own." };
        pub const soft: Info = .{ .help = "Metres over which it fades where it meets a wall or the ground. Without it, what turns to the camera meets it as a ball would, what does not fades over 0.15 of its own size, and what lies flat (`facing` up) is cut; 0 cuts hard.", .least = 0, .most = 100 };
        pub const nearer: Info = .{ .help = "Metres nearer to the camera it is drawn, to settle what covers what.", .least = -100, .most = 100 };
        pub const distort: Info = .{ .help = "How much it bends the picture behind it instead of covering it: heat over a fire, the edge of a shock wave.", .least = 0, .most = 4 };
        pub const mesh: Info = .{ .help = "The model each one is, for `draw: mesh`: cube, sphere or a model of the project." };
        pub const trail: Info = .{ .help = "Seconds of its path a `draw: trail` particle shows.", .least = 0.02, .most = 10 };
        pub const light: Info = .{ .help = "Small lights some of them carry, so sparks light the floor." };
    };
};

/// **A line of light between two places**: a ray, a laser, lightning.
pub const Beam = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0,
    from: [3]f32 = .{ 0, 0, 0 },
    to: [3]f32 = .{ 0, 0, 5 },
    toward: Toward = .target,
    strands: u32 = 1,
    width: f32 = 0.1,
    width_along: Curve = .flat(1),
    width_over_time: Curve = .flat(1),
    color: Gradient = .flat(curve.white),
    fade_over_time: Curve = .flat(1),
    glow: f32 = 4,
    blend: Blend = .additive,
    sprite: Path = Path.of(beam_sprite).?,
    repeat: f32 = 0,
    scroll: f32 = 0,
    jagged: f32 = 0,
    kinks: u32 = 16,
    strikes: f32 = 18,
    branches: u32 = 0,
    sag: f32 = 0,
    soft: ?f32 = null,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it appears.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it shows; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const from: Info = .{ .help = "Where it starts, in metres from the effect." };
        pub const to: Info = .{ .help = "Where it ends when it has no target, in metres from the effect." };
        pub const toward: Info = .{ .help = "target (it ends at the target the game sets) or place (always at `to`)." };
        pub const strands: Info = .{ .help = "How many run side by side, each with its own kinks.", .least = 1, .most = 8 };
        pub const width: Info = .{ .help = "Metres across.", .least = 0.001, .most = 100 };
        pub const width_along: Info = .{ .help = "Multiplies the width from one end to the other.", .least = 0, .most = 100 };
        pub const width_over_time: Info = .{ .help = "Multiplies the width from its start to its end in time.", .least = 0, .most = 100 };
        pub const color: Info = .{ .help = "Its colour from one end to the other.", .least = 0, .most = 64 };
        pub const fade_over_time: Info = .{ .help = "How solid it is from its start to its end in time.", .least = 0, .most = 1 };
        pub const glow: Info = .{ .help = "How bright its light is; past 1 it blooms.", .least = 0, .most = 1000 };
        pub const blend: Info = .{ .help = "additive (light) or alpha (a rope, a tentacle)." };
        pub const sprite: Info = .{ .help = "The picture along it: `beam`, or one of the project." };
        pub const repeat: Info = .{ .help = "Metres one copy of the picture covers; 0 stretches one over the whole of it.", .least = 0, .most = 1000 };
        pub const scroll: Info = .{ .help = "Metres a second the picture runs along it.", .least = -1000, .most = 1000 };
        pub const jagged: Info = .{ .help = "How far lightning jumps off the straight line, as a share of its length; 0 is a straight ray.", .least = 0, .most = 1 };
        pub const kinks: Info = .{ .help = "How many pieces it has: more follow a sag or a jump more closely.", .least = 1, .most = 64 };
        pub const strikes: Info = .{ .help = "How many times a second lightning takes a new path; 0 keeps one.", .least = 0, .most = 60 };
        pub const branches: Info = .{ .help = "How many side branches lightning throws.", .least = 0, .most = 8 };
        pub const sag: Info = .{ .help = "Metres its middle hangs down.", .least = -100, .most = 100 };
        pub const soft: Info = .{ .help = "Metres over which it fades where it meets something. Without it, it meets it as a round rod would; 0 cuts hard.", .least = 0, .most = 100 };
    };
};

/// **What a blade, a wing or a hand leaves behind it**: a band between the
/// paths of two points.
pub const Ribbon = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0,
    from: [3]f32 = .{ 0, 0, 0 },
    to: [3]f32 = .{ 0, 1, 0 },
    seconds: f32 = 0.25,
    width_over_age: Curve = .flat(1),
    color: Gradient = .flat(curve.white),
    glow: f32 = 2,
    blend: Blend = .additive,
    sprite: Path = Path.of("slash").?,
    smooth: u32 = 4,
    soft: ?f32 = null,
    distort: f32 = 0,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it starts to draw.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it goes on; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const from: Info = .{ .help = "One edge, in metres from what it follows (a blade's root)." };
        pub const to: Info = .{ .help = "The other edge (the blade's tip)." };
        pub const seconds: Info = .{ .help = "How long the path stays.", .least = 0.02, .most = 5 };
        pub const width_over_age: Info = .{ .help = "How much of the band is left, from its newest end to its oldest: `[1, 0]` closes on the tip.", .least = 0, .most = 4 };
        pub const color: Info = .{ .help = "Its colour from the newest end to the oldest.", .least = 0, .most = 64 };
        pub const glow: Info = .{ .help = "How bright its light is; past 1 it blooms.", .least = 0, .most = 1000 };
        pub const blend: Info = .{ .help = "additive (light) or alpha." };
        pub const sprite: Info = .{ .help = "The picture along it: `slash`, or one of the project." };
        pub const smooth: Info = .{ .help = "Pieces between two steps of the path, so a fast swing is round.", .least = 1, .most = 8 };
        pub const soft: Info = .{ .help = "Metres over which it fades where it meets something. Without it, 0.15 of its own width; 0 cuts hard.", .least = 0, .most = 100 };
        pub const distort: Info = .{ .help = "How much it bends the picture behind it.", .least = 0, .most = 4 };
    };
};

/// Where smoke, heat and fuel come into a `Fluid`.
pub const Pour = struct {
    at: f32 = 0,
    lasts: f32 = 0,
    place: [3]f32 = .{ 0, 0.1, 0 },
    radius: f32 = 0.25,
    disc: bool = false,
    fuel: f32 = 0,
    heat: f32 = 0,
    smoke: f32 = 0,
    speed: [3]f32 = .{ 0, 0, 0 },
    outward: f32 = 0,
    ragged: f32 = 0.6,
    rags: f32 = 0.15,
    flicker: f32 = 3,

    pub const info = struct {
        pub const at: Info = .{ .help = "Seconds after the box appears it begins.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it goes on; 0 is for good. A blast lasts 0.08, a puff 0.3.", .least = 0, .most = 600 };
        pub const place: Info = .{ .help = "Where, in metres from the middle of the box's floor." };
        pub const radius: Info = .{ .help = "How far it reaches, in metres.", .least = 0.01, .most = 100 };
        pub const disc: Info = .{ .help = "Flat, as a burner or a puddle is, not a ball." };
        pub const fuel: Info = .{ .help = "What burns, a second: 15 a camp fire, 40 for a moment a blast.", .least = 0, .most = 1000 };
        pub const heat: Info = .{ .help = "Heat a second, for smoke that is hot by itself and rises.", .least = 0, .most = 1000 };
        pub const smoke: Info = .{ .help = "Smoke a second.", .least = 0, .most = 1000 };
        pub const speed: Info = .{ .help = "How fast the air there moves, in metres a second: a jet, a breath." };
        pub const outward: Info = .{ .help = "How fast it is blown away from the middle, in metres a second.", .least = -200, .most = 200 };
        pub const ragged: Info = .{ .help = "How uneven its edge is: 0 a clean ball, 1 torn.", .least = 0, .most = 4 };
        pub const rags: Info = .{ .help = "How wide the uneven bits are, in metres.", .least = 0.005, .most = 100 };
        pub const flicker: Info = .{ .help = "How many times a second they change.", .least = 0, .most = 60 };
    };
};

/// **Smoke and fire that flow**: a small box of air the graphics card moves
/// cell by cell.
pub const Fluid = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0,
    offset: [3]f32 = .{ 0, 0, 0 },
    size: [3]f32 = .{ 1.6, 2.4, 1.6 },
    cells: u32 = 72,
    flat: bool = false,
    floor: bool = true,
    pours: []Pour = &.{},
    lift: f32 = 12,
    sink: f32 = 0.6,
    drag: f32 = 0.2,
    burning: f32 = 6,
    burn_heat: f32 = 1,
    burn_smoke: f32 = 0.1,
    burn_room: f32 = 0.4,
    cooling: f32 = 3,
    fading: f32 = 1,
    swirl: f32 = 6,
    stir: f32 = 8,
    stir_size: f32 = 0.3,
    stir_speed: f32 = 1,
    wind: [3]f32 = .{ 0, 0, 0 },
    grip: f32 = 0,
    drift: f32 = 0,
    color: Color = .{ 0.55, 0.53, 0.5, 1 },
    thick: f32 = 6,
    flame: Gradient = fire_colors,
    glow: f32 = 2.4,
    lit: bool = true,
    soft: f32 = 0.1,
    instead: Name = .{},

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it appears.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it stays; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const offset: Info = .{ .help = "Where the middle of its floor is, in metres from the effect." };
        pub const size: Info = .{ .help = "The box's width, height and depth in metres. Smoke thins out before its walls: leave room.", .least = 0.05, .most = 200 };
        pub const cells: Info = .{ .help = "Cells along its longest side: 48 is quick, 72 usual, 128 for a hero's fire or for baking.", .least = 8, .most = 160 };
        pub const flat: Info = .{ .help = "One cell deep, on a card that turns to the camera: far cheaper." };
        pub const floor: Info = .{ .help = "Whether air stops at the bottom of the box; turn it off in mid-air." };
        pub const pours: Info = .{ .help = "Where smoke, heat and fuel come in: up to 4." };
        pub const lift: Info = .{ .help = "How fast heat rises.", .least = -200, .most = 200 };
        pub const sink: Info = .{ .help = "How heavy smoke is.", .least = -200, .most = 200 };
        pub const drag: Info = .{ .help = "How fast moving air slows down.", .least = 0, .most = 60 };
        pub const burning: Info = .{ .help = "How fast fuel burns: 3 lazy, 9 a blast.", .least = 0, .most = 60 };
        pub const burn_heat: Info = .{ .help = "How hot it burns.", .least = 0, .most = 20 };
        pub const burn_smoke: Info = .{ .help = "How much smoke it leaves: 0.05 gas, 0.9 oil.", .least = 0, .most = 20 };
        pub const burn_room: Info = .{ .help = "How much it swells while it burns: 1 is an explosion.", .least = 0, .most = 20 };
        pub const cooling: Info = .{ .help = "How fast heat goes: more is a shorter flame.", .least = 0, .most = 60 };
        pub const fading: Info = .{ .help = "How fast smoke goes.", .least = 0, .most = 60 };
        pub const swirl: Info = .{ .help = "How lively its curls are kept.", .least = 0, .most = 60 };
        pub const stir: Info = .{ .help = "How strongly it is stirred, so that no two flames are alike.", .least = 0, .most = 200 };
        pub const stir_size: Info = .{ .help = "How wide the stirring's clumps are, in metres.", .least = 0.01, .most = 100 };
        pub const stir_speed: Info = .{ .help = "How fast the stirring changes.", .least = 0, .most = 60 };
        pub const wind: Info = .{ .help = "Wind through the box, in metres a second." };
        pub const grip: Info = .{ .help = "How firmly the wind takes it along; 0 is no wind.", .least = 0, .most = 60 };
        pub const drift: Info = .{ .help = "How much it leans in the wind of the scene's `Weather`, its foot where it is: 1 for a fire, 3 for smoke.", .least = 0, .most = 60 };
        pub const color: Info = .{ .help = "The smoke's own colour: near white is steam, near black is soot.", .least = 0, .most = 1 };
        pub const thick: Info = .{ .help = "How much light a metre of it stops.", .least = 0, .most = 1000 };
        pub const flame: Info = .{ .help = "The fire's colour from cool to hot.", .least = 0, .most = 64 };
        pub const glow: Info = .{ .help = "How bright the fire is; past 1 it blooms.", .least = 0, .most = 1000 };
        pub const lit: Info = .{ .help = "Whether the world's lights fall on the smoke." };
        pub const soft: Info = .{ .help = "Metres over which it fades where it meets something.", .least = 0, .most = 100 };
        pub const instead: Info = .{ .help = "An emitter of the file that is drawn where the box is not: far away, in a browser, or when four boxes are live already." };
    };
};

/// From a dull red to white, as fire is.
pub const fire_colors: Gradient = .even(&.{
    .{ 0.005, 0.0006, 0, 1 },
    .{ 0.195, 0.006, 0.0003, 1 },
    .{ 0.745, 0.045, 0.0018, 1 },
    .{ 1, 0.254, 0.0116, 1 },
    .{ 1, 0.578, 0.117, 1 },
});

/// **A light the effect throws on the world.**
pub const Light = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0,
    where: Toward = .place,
    offset: [3]f32 = .{ 0, 0, 0 },
    color: Gradient = .flat(curve.white),
    strength: f32 = 4,
    strength_over_time: Curve = .flat(1),
    range: f32 = 6,
    flicker: f32 = 0,
    flicker_speed: f32 = 8,
    shadows: bool = false,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it comes on.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it shines; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const where: Info = .{ .help = "place (it is where the effect is) or target (where its target is)." };
        pub const offset: Info = .{ .help = "Where it is, in metres from the effect, or from its target." };
        pub const color: Info = .{ .help = "Its colour, from its start to its end.", .least = 0, .most = 64 };
        pub const strength: Info = .{ .help = "How bright it is, on the scale of a `Light` component.", .least = 0, .most = 10000 };
        pub const strength_over_time: Info = .{ .help = "Multiplies `strength` from its start to its end: `[1, 0]` is a flash.", .least = 0, .most = 100 };
        pub const range: Info = .{ .help = "How far it reaches, in metres.", .least = 0.01, .most = 1000 };
        pub const flicker: Info = .{ .help = "How much it flickers: 0 steady, 0.3 a fire, 1 on and off.", .least = 0, .most = 1 };
        pub const flicker_speed: Info = .{ .help = "How fast it flickers, in times a second.", .least = 0, .most = 60 };
        pub const shadows: Info = .{ .help = "Whether it casts shadows (at most eight such lights in a scene do)." };
    };
};

/// **A mark left on whatever is there**: a scorch, a crack, a circle.
pub const Decal = struct {
    name: Name = .{},
    at: f32 = 0,
    stays: f32 = 6,
    fade_in: f32 = 0.05,
    fade_out: f32 = 1.5,
    where: Toward = .place,
    offset: [3]f32 = .{ 0, 0, 0 },
    sprite: Path = Path.of("scorch").?,
    size: Range = .one(1),
    depth: f32 = 0.5,
    turn: Range = .between(0, 360),
    spin: f32 = 0,
    color: Gradient = .flat(curve.white),
    glow: f32 = 0,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it appears.", .least = 0, .most = 600 };
        pub const stays: Info = .{ .help = "Seconds it stays; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const fade_in: Info = .{ .help = "Seconds it takes to appear.", .least = 0, .most = 60 };
        pub const fade_out: Info = .{ .help = "Seconds it takes to go, at the end of `stays`.", .least = 0, .most = 60 };
        pub const where: Info = .{ .help = "place (it is where the effect is) or target (where its target is)." };
        pub const offset: Info = .{ .help = "Where it is, in metres from the effect, or from its target. It falls on what is below, or on the surface the effect was given." };
        pub const sprite: Info = .{ .help = "A built-in mark (scorch, crack, circle, splash) or a PNG of the project." };
        pub const size: Info = .{ .help = "Metres across.", .least = 0.001, .most = 1000 };
        pub const depth: Info = .{ .help = "How deep it reaches, in metres: more follows rougher ground.", .least = 0.01, .most = 100 };
        pub const turn: Info = .{ .help = "Degrees it is turned.", .least = -3600, .most = 3600 };
        pub const spin: Info = .{ .help = "Degrees a second it turns (a magic circle).", .least = -3600, .most = 3600 };
        pub const color: Info = .{ .help = "Its colour while it stays, from its start to its end.", .least = 0, .most = 64 };
        pub const glow: Info = .{ .help = "How much it shines by itself: 0 is a stain that darkens what it lies on, 2 a circle of light.", .least = 0, .most = 1000 };
    };
};

/// **A sound at a moment of the effect.**
pub const Sound = struct {
    name: Name = .{},
    at: f32 = 0,
    clip: Path = .{},
    volume: Range = .one(1),
    pitch: Range = .one(1),
    bus: Name = Name.of("sfx").?,
    reach: f32 = 40,
    loop: bool = false,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it plays.", .least = 0, .most = 600 };
        pub const clip: Info = .{ .help = "A sound file of the project (`assets/audio/boom.wav`), or `made:<name>` for one the engine makes (explosion, hit, laser, magic, portal, ...)." };
        pub const volume: Info = .{ .help = "How loud, picked anew each time.", .least = 0, .most = 4 };
        pub const pitch: Info = .{ .help = "How high, picked anew each time: 1 is as recorded.", .least = 0.1, .most = 8 };
        pub const bus: Info = .{ .help = "The mixer bus it goes through." };
        pub const reach: Info = .{ .help = "How far it is heard, in metres.", .least = 0.1, .most = 10000 };
        pub const loop: Info = .{ .help = "Goes on until the effect stops (a fire's crackle)." };
    };
};

/// **The camera shakes**, less the further it is.
pub const Shake = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0.35,
    strength: f32 = 0.1,
    reach: f32 = 25,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it starts.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it takes to settle.", .least = 0.01, .most = 10 };
        pub const strength: Info = .{ .help = "Metres the camera moves when the effect is right beside it.", .least = 0, .most = 5 };
        pub const reach: Info = .{ .help = "A camera further away than this, in metres, does not shake.", .least = 0.1, .most = 10000 };
    };
};

/// **The whole picture answers**: a flash, a dark edge, a blur, a tint.
pub const Screen = struct {
    name: Name = .{},
    at: f32 = 0,
    lasts: f32 = 0.3,
    over_time: Curve = .even(&.{ 1, 0 }),
    color: Color = curve.white,
    flash: f32 = 0,
    edge: f32 = 0,
    tint: f32 = 0,
    blur: f32 = 0,
    split: f32 = 0,
    grey: f32 = 0,
    reach: f32 = 20,

    pub const info = struct {
        pub const name: Info = .{ .help = "What the file calls it." };
        pub const at: Info = .{ .help = "Seconds into the effect it starts.", .least = 0, .most = 600 };
        pub const lasts: Info = .{ .help = "Seconds it shows; 0 is to the end of the effect.", .least = 0, .most = 600 };
        pub const over_time: Info = .{ .help = "How strong all of it is, from its start to its end.", .least = 0, .most = 4 };
        pub const color: Info = .{ .help = "The colour of the flash, the edge and the tint.", .least = 0, .most = 64 };
        pub const flash: Info = .{ .help = "How much of the picture turns into the colour.", .least = 0, .most = 1 };
        pub const edge: Info = .{ .help = "How much of the colour comes in from the picture's edges.", .least = 0, .most = 1 };
        pub const tint: Info = .{ .help = "How much the picture is multiplied by the colour.", .least = 0, .most = 1 };
        pub const blur: Info = .{ .help = "How far the picture smears away from the effect.", .least = 0, .most = 1 };
        pub const split: Info = .{ .help = "How far red and blue come apart at the edges.", .least = 0, .most = 1 };
        pub const grey: Info = .{ .help = "How much of the picture's colour goes.", .least = 0, .most = 1 };
        pub const reach: Info = .{ .help = "It is weaker the further the camera is, and gone at this many metres.", .least = 0.1, .most = 100000 };
    };
};

/// **A whole effect**: its parts on one time line.
pub const Definition = struct {
    about: Sentence = .{},
    length: f32 = 1,
    loop: bool = false,
    warm: f32 = 0,
    size: f32 = 1,
    speed: f32 = 1,
    far: f32 = 90,
    importance: Importance = .normal,
    target: [3]f32 = .{ 0, 0, 4 },
    settings: []Setting = &.{},
    emitters: []Emitter = &.{},
    beams: []Beam = &.{},
    ribbons: []Ribbon = &.{},
    fluids: []Fluid = &.{},
    lights: []Light = &.{},
    decals: []Decal = &.{},
    sounds: []Sound = &.{},
    shakes: []Shake = &.{},
    screens: []Screen = &.{},

    pub const info = struct {
        pub const about: Info = .{ .help = "One sentence on what it looks like, for lists and for the agent." };
        pub const length: Info = .{ .help = "Seconds of its time line: how long it goes on starting things.", .least = 0.01, .most = 600 };
        pub const loop: Info = .{ .help = "Starts its time line again at the end, until it is stopped (a fire, a portal)." };
        pub const warm: Info = .{ .help = "Seconds it has already run when it appears, so a fire is there at once.", .least = 0, .most = 30 };
        pub const size: Info = .{ .help = "All of it this many times as large as the file says, before the size a game gives it.", .least = 0.001, .most = 1000 };
        pub const speed: Info = .{ .help = "All of it this many times as fast, before the speed a game gives it: 0.5 is slow motion.", .least = 0.01, .most = 32 };
        pub const far: Info = .{ .help = "Metres from the camera past which it is not drawn; its detail thins out on the way.", .least = 1, .most = 100000 };
        pub const importance: Info = .{ .help = "What a full budget keeps: low goes first (dust), high last (the boss's attack)." };
        pub const target: Info = .{ .help = "Where its target is when the game sets none, in metres from the effect." };
        pub const settings: Info = .{ .help = "The numbers and colours a game sets by name." };
        pub const emitters: Info = .{ .help = "Flames, sparks, smoke, rain: many small things." };
        pub const beams: Info = .{ .help = "Rays and lightning between two places." };
        pub const ribbons: Info = .{ .help = "The band a blade or a wing leaves." };
        pub const fluids: Info = .{ .help = "Smoke and fire that flow, moved cell by cell on the graphics card." };
        pub const lights: Info = .{ .help = "Lights it throws on the world." };
        pub const decals: Info = .{ .help = "Marks it leaves on the ground and the walls." };
        pub const sounds: Info = .{ .help = "Sounds, each at its moment." };
        pub const shakes: Info = .{ .help = "Camera shake." };
        pub const screens: Info = .{ .help = "What the whole picture does: flash, dark edges, blur, tint." };
    };

    /// Every part there is, of any kind.
    pub fn partCount(self: *const Definition) usize {
        var total: usize = 0;
        inline for (part_lists) |list| total += @field(self, list).len;
        return total;
    }
};

/// The lists of `Definition` that hold parts: each part has a `name` of its
/// own in the whole file.
pub const part_lists = [_][]const u8{ "emitters", "beams", "ribbons", "fluids", "lights", "decals", "sounds", "shakes", "screens" };

/// The settings every effect has without declaring them.
pub const own_settings = [_][]const u8{ "size", "speed", "target", "seed", "weather_wind" };

test {
    std.testing.refAllDecls(@This());
    _ = @import("definition_tests.zig");
}

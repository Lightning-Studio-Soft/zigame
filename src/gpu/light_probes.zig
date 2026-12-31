//! **Light probes the engine places by itself** (docs/RENDERING.md → "Bounced
//! light"): grids of them around the camera, each twice as wide as the one
//! inside it, that move with it by whole steps. A probe knows for every
//! direction the light that arrives there and how far away things are; a lit
//! surface takes its bounced light from the eight around it that can see it
//! (`shaders/light_probes.wgsl`).
//!
//! Probes learn from rays (`shaders/light_probe_update.wgsl`), a budget of them
//! a frame, spent first on those that know least. One that has learned enough is
//! left alone until something changes, so a scene at rest costs no rays and
//! can't flicker. Which probes get them is decided here, from what happened in
//! the scene and never from what the graphics card found: the same frames give
//! the same light.
//!
//! After Majercik and others, "Dynamic Diffuse Global Illumination with
//! Ray-Traced Irradiance Fields" (2019) and "Scaling Probe-Based Real-Time
//! Dynamic Global Illumination for Production" (2021).
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const trace_bvh = @import("trace_bvh.zig");
const together = @import("together.zig");
const trace_pass = @import("trace_pass.zig");
const trace_scene = @import("trace_scene.zig");
const trace_visit = @import("trace_visit.zig");
const path_tracer = @import("path_tracer.zig");
const gpu_types = @import("gpu_types.zig");
const environment_maps = @import("environment_maps.zig");
const LampNumbers = @import("lamp_numbers.zig").LampNumbers;
const light_picture = @import("light_picture.zig");
const Movers = @import("light_movers.zig");
const ProbeLight = @import("probe_light.zig").ProbeLight;
const env_uniforms = @import("../environment/uniforms.zig");
const ibl = @import("../environment/ibl.zig");

const Allocator = std.mem.Allocator;
const Box = trace_bvh.Box;
const EnvUniforms = env_uniforms.EnvUniforms;
const text = trace_pass.text;

/// Everything about them: for a shader whose surfaces show what the probes have to show.
pub const shader = before_probes ++ probes_shader ++ @embedFile("../shaders/light_probe_update.wgsl");
const before_probes = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++
    @embedFile("../shaders/trace_scene.wgsl");
const probes_shader = @embedFile("../shaders/light_probes.wgsl");
/// The same for the probes' own rays, which have what is known (`probe_light.zig`).
const learning_shader = before_probes ++ knowing: {
    const shown = "return textureSampleLevel(env_brdf_lut, env_sampler, at, 0.0);";
    @setEvalBranchQuota(1_000_000);
    const at = std.mem.indexOf(u8, probes_shader, shown).?;
    break :knowing probes_shader[0..at] ++ "return probe_lit_known(at);" ++ probes_shader[at + shown.len ..];
} ++ @embedFile("../shaders/light_probe_update.wgsl");

/// Levels a shader has room for (`EnvUniforms.probe_levels`).
pub const most_levels = 5;

/// How many probes there are and how many rays they get.
pub const Shape = struct {
    /// Probes along the sides of a level. They learn in pairs side by side, so
    /// the first is even.
    size: [3]u32,
    levels: u32,
    /// Metres between two probes of the first level; twice that in the next.
    spacing: f32,
    /// Groups of 64 rays a frame may trace.
    groups: u32,
    /// While nothing new is shown until enough is known of it (`LightProbes.held`), and while
    /// the light rises afterwards.
    rush: u32 = 0,
    /// And for a picture after a cut (`catchUp`).
    cut: u32 = 12288,
    /// How many pixels of a picture 1920 x 1080 a texel of its light is wide (`light_picture.Room`).
    coarse: u32 = 2,
    /// And of a larger one at most.
    coarsest: u32 = 4,
    /// How those texels ask.
    asks: light_picture.Asks = .{},
    /// Whether a toon surface keeps its tinted shadow side only where light gets round to (docs/RENDERING.md -> "Toon shading"), or wherever it is.
    toon_follows: bool = true,

    /// The most groups there are in a round of one frame.
    fn room(self: Shape) u32 {
        return @max(self.groups * burst, self.rush);
    }

    pub fn probes(self: Shape) u32 {
        return self.size[0] * self.size[1] * self.size[2] * self.levels;
    }

    fn pairs(self: Shape) u32 {
        return self.probes() / 2;
    }

    /// Texels down to where the probes' light begins (`probe_light_top`).
    fn lightTop(self: Shape) u32 {
        return @max(table_side, self.size[2] * self.levels);
    }

    /// The sides of the texture for what they know of light (`probe_light.zig`): two
    /// pictures a probe, and a row of means below for each row of them.
    fn knownTexels(self: Shape) [2]u32 {
        // `probe_has` has as many words, and there a probe has its lamps' shares behind its light (`PROBE_HELD` in light_probe_show.wgsl).
        comptime std.debug.assert(2 * light_texels * light_texels + 1 + LampNumbers.count / 4 <= light_texels * (2 * light_texels + 1));
        const rows = self.size[2] * self.levels;
        return .{ self.size[0] * self.size[1] * light_texels, rows * (2 * light_texels + 1) };
    }

    /// The sides of the texture they are kept in.
    pub fn texels(self: Shape) [2]u32 {
        const rows = self.size[2] * self.levels;
        return .{
            @max(self.size[0] * self.size[1] * light_texels, self.size[0] / 2 * self.size[1] * reach_texels, table_side + (2 + LampNumbers.count / 4) * self.size[0] * self.size[1]),
            self.lightTop() + rows * 2 * light_texels + rows * reach_texels,
        };
    }
};

pub const Quality = enum {
    low,
    medium,
    high,

    pub fn shape(self: Quality) Shape {
        return switch (self) {
            .low => .{ .size = .{ 16, 8, 16 }, .levels = 4, .spacing = 1, .groups = 512, .rush = 2048, .coarse = 3, .asks = .{ .every_other = true, .ways = 4, .apart = true } },
            .medium => .{ .size = .{ 20, 10, 20 }, .levels = 5, .spacing = 0.75, .groups = 1024, .rush = 3072, .asks = .{ .every_other = true } },
            .high => .{ .size = .{ 24, 12, 24 }, .levels = 5, .spacing = 0.5, .groups = 2048, .rush = 4096, .cut = 16384, .coarsest = 2 },
        };
    }
};

const table_side = environment_maps.brdf_lut_size;
/// Texels along a probe's two pictures of light and its one of distance.
const light_texels = 7;
const reach_texels = 15;
const texture_format = wgpu.WGPUTextureFormat_RGBA16Float;
/// Of a texture, by WebGPU's default limits.
pub const largest_side = @import("render_scale.zig").longest_side;
const rays_in_group = 64;
/// `vec2<u32>` of `probe_memory` a pair needs, and bytes of a probe's guide and
/// of its `ProbePlace`.
const memory_words = 4 * light_texels * light_texels + reach_texels * reach_texels;
const guide_bytes = 128 + 4 * @as(u64, LampNumbers.count);
pub const place_bytes = 176;
/// What a ray tells beside its light (`probe_ray_tells`).
const ray_tells_bytes = 4;

/// Rounds a pair of probes learns with much weight on the new, so that light
/// gets around (`PROBE_QUICK`), and how many more it learns for smoothness. Then
/// it rests.
const quick_rounds = 16;
const slow_rounds = 96;
pub const all_rounds = quick_rounds + slow_rounds;
/// Groups of rays a pair in a window gets after those rounds, in pictures that have nothing else to
/// learn: a still's pair has up to `most_each` in every one of its rounds. With those of a frame alone,
/// chance leaves a patch here and there that then stays. As many again are enough, since they count
/// alike, and three times as many had a large hall learn for 45 seconds.
pub const late_groups = all_rounds;
/// Rounds the finest level's probes have when all learn at once (`catchUp`). What they
/// light is most of the picture, and in a dark place every ray too few is seen there.
pub const near_rounds = quick_rounds;
/// Rounds in which a probe that is new, or has just asked, may still look for a better
/// place. A new one has more of them: where a lamp hangs under a ceiling it comes out of the
/// ceiling, then out of the lamp and then clear of it, and not every round has a ray that shows
/// it the way.
const opening_moves = quick_rounds;
const moving_rounds = 4;
/// Rounds without news of another shape after which a probe near one asks whether it
/// stands where it should: it was pushed off what is gone now, or is inside what came.
const steady_sights = 1;
/// Rounds after which a probe knows nothing of distances that it knew before (`PROBE_LONGEST`).
const long_sights = 128;
/// Rounds in which a probe takes up the distances to what is another shape bit by bit, for
/// somebody who has stopped beside it (`PROBE_EASES`), or at once where something `large` is.
const opening_sights = 39;
/// And for how many it goes on so where that comes slowly (`PROBE_FREE`).
const gentle_sights = 67;
/// For how many the light of a probe beside a door that has stopped still leaps from one to the next: as long as it takes the leaf
/// a little at a time (`PROBE_SHUTS_FOR`), and some more.
const shutting_sights = 24;
/// Steps between two places that are another shape, up to which they are one.
const one_place = 0.5;
/// Steps from which a probe sees that something is another shape: no surface asks one
/// farther away.
const shape_reach = 2.5;
/// Things that are another shape in one picture, up to which each pair is told where those
/// near it are. Of more it hears where they are together.
const few_shapes = 8;
const everywhere = Box{ .min = @splat(-1.0e6), .max = @splat(1.0e6) };
pub const nowhere = Box{ .min = @splat(1.0e6), .max = @splat(-1.0e6) };
/// Groups of rays one probe gets in a round at most.
const most_each = 4;
/// Milliseconds from one update to the next, where nobody says how many.
pub const usual_passes = 17;
/// Where light has just changed a frame may trace so many times its groups, for
/// so many frames, and then not again before it was quiet for as long: things
/// that never stop get the usual.
const burst = 2;
const burst_updates = 40;
/// The same after a sun or a sky that leapt: every probe has to learn anew.
const leapt_updates = 80;
/// And in a place where nothing was known (`catchUp`): as many rays as there is room for in each of
/// its first pictures, or its light goes on moving for seconds.
const opening_updates = 60;
/// The last of them, in which every pair has a turn.
const last_turns = 8;
/// Groups of rays in a round of a still picture, which isn't in a frame's hurry.
const still_groups = 4096;
/// The share of a frame's rays that goes around among all who still learn, so
/// that something that never stops moving can't keep them from it.
const shared_out = 4;
/// What a change does to the probes around it: up to so many times its own size
/// away, no more than so many rounds of what a pair has learned still count.
/// How much of its light then gives way, the graphics card finds out from the
/// rays (`judge_probes`).
pub const waves = [_]struct { reach: f32, rounds: u16 }{
    .{ .reach = 3, .rounds = 20 },
    .{ .reach = 10, .rounds = 44 },
    .{ .reach = 40, .rounds = 60 },
};
/// Rounds in which one alone may prove that a pair's light is another one, after
/// it was told of a change (`judge_probes`). So few rays are off by a lot now and
/// then, and where nothing has changed that is all it can be. Many rounds that are
/// off to the same side prove it at any time.
const wary_rounds = 40;
/// Rounds without news after which what changed has come to a stop: the light
/// goes where it will stay. From then on only what a pair learned since counts, and
/// so many rounds more: whatever was before is gone by the time the pair rests.
const quiet_rounds = 4;
const known_rounds = 20;
/// Rounds from which a pair that has heard of nothing keeps all it learned, whatever a round of its
/// rays says, unless many agree (`PROBE_KEEPS`, `PROBE_AGREE`): one that meets something small and bright is off by a lot, and were it to
/// forget the others for it in one of its last rounds, that ray would be all it has when it rests.
const keeping_rounds = wary_rounds;
/// Rounds from which what it learns is chance for the most part, and is shown slowly.
const creeping_rounds = quick_rounds;
/// More than any pair's: all that it knows counts (`PROBE_OLDEST`).
const endless_rounds: f32 = 1.0e6;
/// While sun and sky go on changing (`LightProbes.pace`), how many steps the light may be
/// behind them: the faster they go, the fewer rounds of what a pair knows count.
const most_behind = 4;
/// Updates in which they change by one step when that begins to matter.
const slowest_pace = 64;
/// How many turns a pair whose light the camera sees has meanwhile for one of another's,
/// and how wide its view is taken to be, as the cosine of its corners.
const seen_sooner = 4;
const seen_wide = 0.6;
/// The part of what is known and not yet shown that an update shows. After light has waited
/// it is less at first: so much more at each update, up to the most.
const shown_share = 0.15;
const shown_rise = 0.06;
const shown_most = 0.3;
/// Levels whose light waits when something changes all of a sudden, and rounds the first
/// one's probes and the others' learn before anything of that is shown.
const news_levels = 2;
const news_rounds = [2]u8{ 4, 1 };
/// Updates the light of a lamp that went on waits at least.
const flash_updates = 8;
/// Metres from which a thing that starts to move, or stops, may let light in, as a door does or a
/// hole: along one side, and along another as well. Somebody who walks by is as tall, and never does.
const large = trace_scene.large;
const broad = trace_scene.broad;
/// How many rounds count at most of what a probe knew when sun or sky are somewhere else.
const leapt_rounds = 12;
/// Updates nothing new is shown at most, and in all when more happens meanwhile.
pub const most_held = 8;
pub const most_waited = 12;
/// Updates before those for which it waits at most while a door swings, and pictures in
/// which something didn't move after which it stands.
pub const longest_swing = 18;
const swing_stops = 2;
/// Pictures after that by which the scene has said so.
const most_said_later = trace_scene.stop_commits + 2;
/// What part of its size something is off at most from one picture to the next when it goes on
/// moving.
const leap_part = trace_scene.leap_part;
/// Updates in which the shown light rises to its usual pace, and until what was shown is
/// nearly what is known.
const rising_updates = 12;
const settled_updates = 20;
/// How much of an update with news still counts in the next one, and how many may count for
/// the light to wait again: beside what never stops it doesn't.
const busy_kept = 0.97;
const most_busy = 2;
const shown_updates = 32;
/// The same for a pair that has heard of nothing: it goes over so slowly that nobody sees it
/// (`PROBE_CREEPS` in light_probe_show.wgsl).
const creeping_updates = 300;
/// Updates a moving thing's surroundings count as a place to light after it left.
const passing_updates = 60;
/// How far beyond a surface a point asks for light, in steps (`PROBE_LIFT`), and
/// a little more for one level's rounding.
const reach_out = 0.3;
/// And how much farther who is on their way does, before a surface and behind it (`PROBE_LIFT_GOING`).
const mover_reach = 0.25;
/// Where probe 0 stands, in steps (`PROBE_SHIFT`).
pub const shift = [3]f32{ 0.38, 0.4, 0.38 };
/// Strides the levels may be ahead of the camera, and from how many steps of the
/// first level on they go there at once.
const most_strides = 12;
const leap = 8;
/// By how many steps a level moves along each side: the pairs lie along x.
pub const strides = [3]f32{ 2, 1, 1 };
/// How many steps what the levels lie around may be off a level's own middle
/// before the level moves (`PROBE_SWAY`): a little more than half of that, so
/// that it doesn't move to and fro over one line.
pub const sway = [3]f32{ 1.1, 0.6, 0.6 };
/// How far below a camera that looks down the levels' middles lie, of their
/// heights: what is to be seen is there. It is half of that when it looks
/// straight ahead, because it is nearer to the ground than to a ceiling, and
/// nothing when it looks up.
const sunken = 0.125;
/// The last part of that, over which a level draws in, and how much of it it
/// spreads out again in a frame. In half a second a wall that both levels light differently has
/// another light all at once for who walks towards it, a level after the other.
const draw_in = 0.2;
const spread_a_frame = 1.0 / 96.0;
/// How far from a level's end what surfaces ask of it stops, in steps (`PROBE_EDGE`).
const unasked = 0.75;
/// Over so many steps the finest level gives way to the next for who comes from nowhere: that is as far as they have all of it.
const narrow_end = 0.8;
/// And once its ends move, over this part of its width. Over one step a dark patch came in a third of a second for who walks up to a wall.
/// ⚠ Not more: whoever runs and stops has what they missed on the way only seconds later (`creep`). Over an eighth, the floor before a lit door
/// six metres ahead was 15 of 255 too dark at `low` a fifth of a second after they stopped.
/// ⚠ Not up and down: a level is half as high as it is wide, and at `low` a room's ceiling would have next to nothing of the finest.
const wide_end = 0.1;
/// But over no more than so many where an end gives way for who stands, so that the level goes back to the middle: with `narrow_end` it took over half a
/// metre of all its light along for who had gone backwards, and brought it again.
const steep_end = 0.4;
/// So many steps longer than it has to the finest level stays where it is while somebody goes away from what they look at.
const stays = 3;
/// So much of `sway` it may lie behind who goes where they look. ⚠ Not nothing: a way of a few whole steps ends on that line, and rounding would say
/// where the level lies then.
pub const behind = 0.1;
/// How much faster than somebody walks an end may go while it catches up. Once it has, it goes along with them.
const haste = 1.5;
/// So many metres to and fro are no way that somebody has gone: a camera that shakes when something bursts, or a head that nods.
const nods = 0.3;
/// So much of the light a place has in the end the finest level brings it a second while somebody stands: who looks at a shadow has all of it after
/// some ten seconds, and never sees it come.
const creep = 0.3;
/// For so many seconds the finest level may lie too far off for who stands before it gives way: who looks round and back finds the light as it was.
/// ⚠ Not where it lies too far off behind their back: who ran, stopped and turned right round had the floor before them 30 of 255 too dark until then.
const patience = 3;
/// So many steps an end goes out for each radian that the view turns: what somebody sees goes by much faster then.
const sweeps = 2;
/// Who hasn't moved for less than so many seconds hasn't stopped: a network match goes on 60 times a second and may be drawn 480 times, and each of
/// those pictures counts as `usual_passes`.
const pause = 0.2;
/// But for so many only while the view turns, three steps of such a match: its ends go out with the turn. ⚠ Not at once: who runs would stand between two
/// steps, and every look over the shoulder would fetch the level back.
const turning_pause = 0.05;
/// A picture's way counts as so many as have this length at most, in metres.
const stretch = 0.05;
/// Who is so many metres farther on from one picture to the next, and so many times as far as in all but one of the four before, has leapt. ⚠ Not
/// for the metres alone: a fast car goes as far in every picture, or in every other where a game moves it more seldom than it is drawn. All but one,
/// for a leap may follow another.
const bound = 3;
const times_farther = 3;

/// How many strides from a level's end its rim is. What the rays of a pair there meet lies past the
/// level's last probes, and the next level lights it, whose steps may be longer than a shed is deep:
/// it has the day in there. So once the level has moved on and a pair lies farther in, it goes back to
/// `keeping_rounds` and learns from what the level itself knows now. Of what it learned at the rim a
/// hundredth is left then, and what is shown creeps there. Else it would rest with that, and who walks
/// up to a shed would see the day on its back wall until the next finer level is there.
const rim = 2;

/// Rounds until light that has changed has got around.
const fresh_rounds = waves[0].rounds + quick_rounds;

/// How many times its own size away a change still matters most.
pub const first_wave = waves[0].reach;

/// A thing that changed, and with it the light around it.
pub const Disturbance = struct {
    /// Where it was, and where it is.
    box: Box,
    /// How many metres across it is.
    size: f32,
    /// It stands still, so what the probes near it see is another shape.
    shape: bool,
    /// It hasn't been changing all the time: light that comes with it, or goes, does so at
    /// once.
    news: bool = false,
    /// It only takes light away.
    dims: bool = false,
    /// It starts and stops again and again: that is no news any more.
    usual: bool = false,
    /// All of it is somebody, or a thing like them, that lets no light in when it goes (`trace_scene.Change.body`).
    body: bool = false,
    /// All of it came there bit by bit and stands now (`trace_scene.Change.stops`).
    stops: bool = false,
};

/// Something large that moves, as a door does: it lets in more light with every picture. What
/// a probe learns meanwhile is never the light there is, and each learns it at another moment.
const Swing = struct {
    box: Box,
    size: f32,
    /// It has begun to with this picture.
    begins: bool = true,
    /// Pictures since it last moved, and whether it has moved after the first.
    rests: u32 = 0,
    moved: bool = false,
    /// The light waits for it. If not, it did for as long as it may.
    waits: bool,
    /// It stands, and the light around it has begun anew since.
    stands: bool = false,
};

/// What the rays need to know of the world.
pub const Inputs = struct {
    /// As of its last `commit`.
    scene: *trace_scene.TraceScene,
    /// The sky, whose uniforms `describe` has been at.
    sky: path_tracer.Sky,
};

/// `ProbeFrame` in the shader.
const Frame = extern struct {
    groups_each: u32,
    waits: u32,
    rises: u32,
    spare: u32 = 0,
    before: [most_levels][4]f32,
};

/// `ProbePair` in the shader.
const Work = extern struct {
    number: [3]i32,
    level: u32,
    sights: f32,
    turn: u32,
    flags: u32,
    rounds: f32,
    low: [3]f32,
    sights_before: f32,
    high: [3]f32,
    passed: f32,
    low_before: [3]f32,
    spare_low_before: u32 = 0,
    high_before: [3]f32,
    spare_high_before: u32 = 0,
};

const flag_new: u32 = 1;
const flag_moves: u32 = 2;
const flag_still: u32 = 4;
const flag_sure: u32 = 8;
const flag_quiet: u32 = 16;
const flag_asks: u32 = 32;
const flag_renews: u32 = 64;
const flag_decides: u32 = 128;
const flag_again: u32 = 256;
const flag_lost: u32 = 512;
const flag_leapt: u32 = 1024;
const flag_asked: u32 = 2048;
const flag_opens: u32 = 4096;
const flag_keeps: u32 = 8192;
const flag_late: u32 = 16384;
const flag_gently: u32 = 32768;
const flag_relit: u32 = 65536;
const flag_stops: u32 = 131072;
/// Of a pair in `due_pairs` that `creeps`, and from which bit on it says for how many updates yet.
const due_creeps: u32 = 1 << 31;
const due_left = 20;

const Pair = struct {
    /// Rounds since the light around it last changed.
    rounds: u16 = 0,
    /// Groups of rays each of its probes has had since it had all its rounds (`late_groups`).
    late: u16 = 0,
    /// Rounds since what stands near it last did, and where that was, in steps of its level:
    /// where it isn't in the way the pair sees what it saw.
    sights: u16 = 0,
    changed: Box = nowhere,
    /// Where something was another shape before that, elsewhere, and rounds since: what lies between the
    /// two is as it was.
    sights_before: u16 = long_sights,
    changed_before: Box = nowhere,
    /// Something `large` was among it, less than `opening_sights` ago.
    opens: bool = false,
    /// It came there bit by bit and stopped, less than `gentle_sights` ago: a door that has swung open or shut.
    stops: bool = false,
    /// Rounds since it came to be: which rays the next one has.
    turn: u16 = 0,
    /// Rounds left until it no longer matters that something changed.
    wary: u16 = 0,
    /// Rounds left in which one alone may prove that its light is another one.
    jumpy: u16 = 0,
    /// Rounds left in which it may move.
    moves: u8 = opening_moves,
    /// What stands near it is another shape, and it hasn't asked for its place since. Whether
    /// it moves because it has.
    asks: bool = false,
    asked: bool = false,
    /// The update until which there is something near to light.
    needed: u32 = 0,
    /// The batch it was last in, and when that was (`LightProbes.clock`).
    taught: u32 = 0,
    taught_at: u32 = 0,
    /// Updates until all it knows is shown, and whether that goes slowly.
    unshown: u16 = 0,
    creeps: bool = false,
    /// The camera saw what it lights, the last time that mattered (`noteSeen`).
    seen: bool = false,
    /// Rounds since it last began anew, and whether it hasn't yet decided what of its new
    /// light is another one: it does after so many. Once more before it did (`flag_again`).
    heard: u8 = 0,
    renewed: bool = false,
    wants: u8 = 0,
    again: bool = false,
    /// The light itself became another one then: a lamp, the sun or the sky, not something that set off.
    relit: bool = false,

    const always = std.math.maxInt(u32);

    /// Its light may be another one: no more than `rounds` of what it learned count. Where
    /// it is `sudden`, one round may prove it.
    fn stir(self: *Pair, rounds: u16, sudden: bool) void {
        self.rounds = @min(self.rounds, rounds);
        self.wary = wary_rounds;
        if (sudden) self.jumpy = wary_rounds;
    }

    /// What stands in `changed` is another shape, something `large` among it. In a picture that waits for
    /// the light all of it came `at_once`: its things are told one after the other, and nothing was before.
    fn reshape(self: *Pair, changed: Box, opens: bool, stops: bool, at_once: bool) void {
        self.stops = !opens and (stops or (self.stops and self.sights < gentle_sights));
        self.opens = !stops and (opens or (self.opens and self.sights < opening_sights));
        if (self.sights >= long_sights or self.changed.min[0] > self.changed.max[0]) {
            self.changed_before = nowhere;
            self.sights_before = long_sights;
            self.changed = changed;
        } else if (at_once or isNear(self.changed, changed)) {
            self.changed = trace_bvh.joined(self.changed, changed);
        } else {
            // Only the last two are told apart. Of three what was before them is one.
            self.changed_before = if (self.sights_before >= opening_sights) self.changed else trace_bvh.joined(self.changed_before, self.changed);
            self.sights_before = self.sights;
            self.changed = changed;
        }
        self.sights = 0;
        self.asks = true;
    }

    /// Whether two places are so near each other that they are one.
    fn isNear(one: Box, other: Box) bool {
        return for (one.min, one.max, other.min, other.max) |low, high, other_low, other_high| {
            if (@max(low, other_low) - @min(high, other_high) > one_place) break false;
        } else true;
    }

    /// Whether what changed around it has come to a stop, or never did change.
    fn isQuiet(self: *const Pair) bool {
        return self.wary <= wary_rounds - quiet_rounds;
    }
};

const Level = struct {
    /// The number of the lowest probe in the endless grid.
    low: [3]i32 = .{ 0, 0, 0 },
    placed: bool = false,
    /// How much of it surfaces may ask: 1 for all, 0 for no more than is there
    /// wherever the levels' middle lies between two steps. A level draws in
    /// before it moves and spreads out again afterwards, so nothing jumps.
    spread: f32 = 1,
    /// Of the finest, how far it has its ends from what the levels lie around, in steps: along each axis, down it and up it.
    ends: [3][2]f32 = @splat(@splat(0)),
    /// And how far surfaces have all of it.
    full: [3][2]f32 = @splat(@splat(0)),
    /// What the levels lay around then, in its steps, so that its next place says how far somebody has walked.
    walked: [3]f32 = @splat(0),
    /// Of the finest: what follows them at `nods` metres, in its steps. As far as that is pulled they have gone.
    follows: [3]f32 = @splat(0),
    /// And whether they stand.
    stands: bool = false,
    /// For how many seconds it has lain farther off along each axis than it may for who stands.
    waited: [3]f32 = @splat(0),
    /// Whether it has come to lie, along an axis, as for somebody who comes from nowhere since they stopped.
    settled: [3]bool = @splat(false),
    /// For how many seconds nobody has gone anywhere.
    still: f32 = 0,
    /// Where the graphics card has it.
    there: [3]i32 = .{ 0, 0, 0 },
    there_placed: bool = false,
    /// What stands still has to be looked at again to know where probes are needed.
    stale: bool = true,
};

/// Probes that came with a step of the camera and haven't been looked at.
const Fresh = struct { level: u32, low: [3]i32, high: [3]i32 };

/// The pairs of a level that lie along x, a bit each. What a hundred boxes cover
/// together is found out in these, and a pair is visited once.
const Row = u16;

const Entry = enum { forget_probes, remember_light, remember_reach, trace_probes, judge_probes, blend_light, blend_reach, blend_guides };

pub const LightProbes = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    shape: Shape,
    /// All the probes know, and the ambient's table: `env_brdf_lut` while they are on.
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    /// Its sides: below what they know there may be room for a picture of the light
    /// (`makeRoom`).
    sides: [2]u32,
    /// The light as they know it, on its way there.
    known: ProbeLight,
    /// How many pairs don't show all they know yet, and which those are (`ProbeDue` in
    /// light_probe_show.wgsl).
    unshown: u32 = 0,
    due_pairs: []u32,
    /// News: updates it may still take until every probe near it has decided, and nothing
    /// new is shown before; how many it took by now; whether they are all of light that went
    /// out; and that what is shown is not what was known when they came.
    held: u32 = 0,
    waited: u32 = 0,
    dims: bool = false,
    /// It waits for a door that swung, not for something sudden: it comes in at half the pace (`shareShown`).
    calmly: bool = false,
    lost: bool = false,
    /// It takes at least so many, and all light is another one.
    least: u32 = 0,
    all_new: bool = false,
    /// What began to move with the last news of that kind, and the update in which the light
    /// began to wait.
    swing: ?Swing = null,
    /// Who is on their way, for the picture of the light and for which probes learn.
    movers: Movers = .{},
    stalled: u32 = 0,
    /// Updates since then, and which of the first ones the next is, or 0 (`shown_rise`).
    since: u32 = settled_updates,
    rising: u32 = 0,
    /// Updates with news of late, and for which one it was said whether the light waits.
    busy: f32 = 0,
    asked: u32 = 0,
    may_wait: bool = false,
    /// Rounds every one of them still has to have before the picture after a cut has all
    /// its light, or 0. And whether that picture waits for it.
    catching: u16 = 0,
    patient: bool = false,
    /// Groups of rays that picture still has.
    left: u64 = 0,
    frame: wgpu.WGPUBuffer,
    work: wgpu.WGPUBuffer,
    rays: wgpu.WGPUBuffer,
    memory: wgpu.WGPUBuffer,
    places: wgpu.WGPUBuffer,
    guides: wgpu.WGPUBuffer,
    /// Of the passes that read the texture, and of those that write it.
    reading: wgpu.WGPUBindGroupLayout,
    writing: wgpu.WGPUBindGroupLayout,
    pipelines: std.EnumArray(Entry, ?wgpu.WGPUComputePipeline) = .initFill(null),
    levels: [most_levels]Level = @splat(.{}),
    pairs: []Pair,
    /// For each wave, for what is another shape, for what is news, for what the light waits
    /// for, and for what is another shape and `large`, the rows of one level.
    rows: []Row,
    fresh: std.ArrayList(Fresh) = .empty,
    /// With room for the largest round there is.
    batch: std.ArrayList(Work),
    /// What each pair of the batch was before it.
    was: []Pair,
    batches: u32 = 0,
    /// Where the light of each level's pairs leaps, for something large beside them has opened or closed, in this update
    /// and in the one before it (`placedAnew`).
    anew: [2][most_levels]Box = @splat(@splat(nowhere)),
    /// Surfaces are matte and nothing else: a test's.
    matte: bool = false,
    /// Rounds a pair learns for, and then groups of rays until it rests.
    rounds: u16 = all_rounds,
    late: u16 = 0,
    /// Which of its rounds a pair's rays begin with: a test's, whose light has to be right whatever they meet.
    turned: u16 = 0,
    /// Whose turn it is among those that have had their rounds.
    late_cursor: usize = 0,
    /// Updates of a new place that still have more rays.
    opening: u32 = 0,
    /// Rounds from which a pair may keep all it knows (`keeping_rounds`).
    keeping: u16 = keeping_rounds,
    /// And from which it shows what it learns slowly.
    creeping: u16 = creeping_rounds,
    /// Groups of rays there have been.
    groups_traced: u64 = 0,
    /// How often they have been updated.
    updates: u32 = 0,
    /// Milliseconds of the scene that have passed, and how many do with the next update.
    clock: u32 = 0,
    passes: u32 = usual_passes,
    /// How many updates a picture has: more than one in a film that is written out.
    a_picture: u32 = 1,
    /// Groups of rays a round has room for.
    room: u32,
    /// Whether they are for pictures that wait for them.
    still: bool,
    /// Updates that may still trace `burst` times as much.
    credit: u32 = burst_updates,
    /// The pair the shared-out rays go on from.
    cursor: usize = 0,
    /// Whose turn it is among those who know equally little (`choose`), by `Pair.seen`.
    due: [2]u32 = .{ 0, 0 },
    /// How many steps of what counts as another light sun and sky change by in an update.
    pace: f32 = 0,
    /// How many rounds count at most because of that, by `Pair.seen`.
    oldest: [2]f32 = @splat(endless_rounds),
    /// Where the camera is, and which way it looks.
    eye: [3]f32 = .{ 0, 0, 0 },
    looks: [3]f32 = .{ 0, 0, 0 },
    /// And which way they looked in the picture before.
    looked: [3]f32 = .{ 0, 0, 0 },
    /// The next picture is another shot: whoever looks sees no end move from here to there.
    cut: bool = false,
    /// How many metres they went in each of the last pictures, the newest last.
    paces: [4]f32 = @splat(0),
    /// None of the finest level's probes is one it had the picture before: the
    /// camera is somewhere else. Whoever reacts to it takes it back.
    elsewhere: bool = false,
    /// Rounds are made at once, not one a frame (`catchUp`).
    hurried: bool = false,
    /// The scene's still tree the levels were last looked at with.
    still_version: u64 = 0,
    /// What the levels lie around, and how far ahead of the camera that is: on
    /// its way to `aim`, null before there was one.
    middle: [3]f32 = .{ 0, 0, 0 },
    ahead: f32 = 0,
    /// Where the levels' grids begin (`shiftOrigin`).
    origin: [3]f32 = .{ 0, 0, 0 },
    /// How far below `middle` each level's own lies, of its height.
    sinks: f32 = 0,
    aim: ?f32 = null,

    /// `still`: for pictures that wait until everything is learned (`settle`).
    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, shape: Shape, still: bool) !LightProbes {
        std.debug.assert(shape.levels >= 1 and shape.levels <= most_levels);
        std.debug.assert(shape.size[0] % 2 == 0 and shape.size[0] / 2 <= @bitSizeOf(Row));
        const pairs = try allocator.alloc(Pair, shape.pairs());
        errdefer allocator.free(pairs);
        @memset(pairs, .{});
        const due_pairs = try allocator.alloc(u32, pairs.len + ProbeLight.due_begins);
        errdefer allocator.free(due_pairs);
        const rows = try allocator.alloc(Row, (waves.len + 5) * shape.size[1] * shape.size[2]);
        errdefer allocator.free(rows);
        const room = if (still) @max(shape.groups, still_groups) else shape.room();
        var batch: std.ArrayList(Work) = try .initCapacity(allocator, room / 2);
        errdefer batch.deinit(allocator);
        const was = try allocator.alloc(Pair, room / 2);
        errdefer allocator.free(was);
        const sides = shape.texels();
        const texture = try makeTexture(device, sides);
        errdefer trace_pass.dropTexture(texture, null);
        try writeTable(allocator, queue, texture);
        var known: ProbeLight = try .init(device, queue, shape.knownTexels(), shape.pairs());
        errdefer known.deinit();
        const shared = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.uniformBufferEntry(8),
            compute.uniformBufferEntry(20),
            compute.storageBufferEntry(21, true),
            compute.storageBufferEntry(22, false),
            compute.storageBufferEntry(23, false),
            compute.storageBufferEntry(24, false),
            compute.storageBufferEntry(25, false),
        };
        return .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .shape = shape,
            .texture = texture,
            .view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory,
            .sides = sides,
            .known = known,
            .frame = compute.createUniformBuffer(device, "probe_frame", std.mem.asBytes(&std.mem.zeroes(Frame))),
            .work = storage(device, "probe_work", room / 2 * @sizeOf(Work)),
            .rays = storage(device, "probe_rays", room * rays_in_group * (16 + ray_tells_bytes)),
            .memory = storage(device, "probe_memory", room / 2 * memory_words * 8),
            .places = storage(device, "probe_places", @as(u64, shape.probes()) * place_bytes),
            .guides = storage(device, "probe_guides", @as(u64, shape.probes()) * guide_bytes),
            .reading = trace_pass.bindGroupLayout(device, "light_probes_read", &(shared ++ [_]wgpu.WGPUBindGroupLayoutEntry{
                compute.uniformBufferEntry(0),
                trace_pass.textureEntry(9, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
                trace_pass.textureEntry(11, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
                trace_pass.samplerEntry(12),
                trace_pass.textureEntry(17, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
            })),
            .writing = trace_pass.bindGroupLayout(device, "light_probes_write", &(shared ++ [_]wgpu.WGPUBindGroupLayoutEntry{
                trace_pass.storageTextureEntry(26, wgpu.WGPUTextureViewDimension_2D, texture_format),
                trace_pass.storageTextureEntry(27, wgpu.WGPUTextureViewDimension_2D, texture_format),
            })),
            .pairs = pairs,
            .due_pairs = due_pairs,
            .rows = rows,
            .batch = batch,
            .was = was,
            .room = room,
            .still = still,
        };
    }

    pub fn deinit(self: *LightProbes) void {
        for (self.pipelines.values) |held| if (held) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        trace_pass.dropTexture(self.texture, self.view);
        self.known.deinit();
        for ([_]wgpu.WGPUBuffer{ self.frame, self.work, self.rays, self.memory, self.places, self.guides }) |buffer| trace_pass.dropBuffer(buffer);
        pipeline_share.releaseBindGroupLayout(self.reading);
        pipeline_share.releaseBindGroupLayout(self.writing);
        self.allocator.free(self.pairs);
        self.allocator.free(self.due_pairs);
        self.allocator.free(self.rows);
        self.fresh.deinit(self.allocator);
        self.batch.deinit(self.allocator);
        self.allocator.free(self.was);
        self.* = undefined;
    }

    /// How many pipelines they learn and are shown through.
    pub const pipeline_count = std.enums.values(Entry).len + 1;

    /// Whether the one with that `number` is there.
    pub fn hasPipeline(self: *const LightProbes, number: usize) bool {
        return if (number == pipeline_count - 1) self.known.pipeline != null else self.pipelines.values[number] != null;
    }

    /// Make that one, on whatever thread. `scene` is the layout of what rays read
    /// (`TraceScene.layout`).
    pub fn makePipeline(self: *LightProbes, scene: wgpu.WGPUBindGroupLayout, number: usize) void {
        if (number == pipeline_count - 1) return self.known.make();
        const entry: Entry = @fromBackingInt(@intCast(number));
        self.pipelines.set(entry, switch (entry) {
            .trace_probes => trace_pass.pipeline(self.device, @tagName(entry), learning_shader, @tagName(entry), &.{ self.reading, scene }, &.{ .{ .name = "PROBE_SHINE", .value = if (self.matte) 0 else 1 }, .{ .name = "PROBE_TOLD", .value = 1 } }),
            .remember_light, .remember_reach => trace_pass.pipeline(self.device, @tagName(entry), learning_shader, @tagName(entry), &.{self.reading}, &.{}),
            else => trace_pass.pipeline(self.device, @tagName(entry), learning_shader, @tagName(entry), &.{self.writing}, &.{}),
        });
    }

    fn ensurePipelines(self: *LightProbes, scene: wgpu.WGPUBindGroupLayout) void {
        const Missing = struct {
            probes: *LightProbes,
            scene: wgpu.WGPUBindGroupLayout,

            pub fn has(work: @This(), number: usize) bool {
                return work.probes.hasPipeline(number);
            }

            pub fn make(work: @This(), number: usize) void {
                work.probes.makePipeline(work.scene, number);
            }
        };
        together.ensure(pipeline_count, Missing{ .probes = self, .scene = scene });
    }

    /// Bytes of GPU memory the probes hold.
    pub fn byteCount(self: *const LightProbes) u64 {
        const room: u64 = self.room;
        return @as(u64, self.sides[0]) * self.sides[1] * 8 + self.known.byteCount() + room / 2 * @sizeOf(Work) + room * rays_in_group * (16 + ray_tells_bytes) + room / 2 * memory_words * 8 +
            @as(u64, self.shape.probes()) * (place_bytes + guide_bytes);
    }

    fn makeTexture(device: wgpu.WGPUDevice, sides: [2]u32) !wgpu.WGPUTexture {
        return wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = text("light_probes"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopyDst | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
            .format = texture_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        }) orelse error.OutOfMemory;
    }

    /// Room for a picture of `wanted` texels below what the probes know, or none with null
    /// (`light_picture.zig`, whose first row is `shape.texels()[1]`). Whether the texture is
    /// another one now. One as large as a card may not have is not made: `hasRoom`.
    pub fn makeRoom(self: *LightProbes, wanted: ?[2]u32) !bool {
        const own = self.shape.texels();
        var sides = own;
        if (wanted) |picture| {
            const both = [2]u32{ @max(own[0], picture[0]), own[1] + picture[1] };
            if (both[0] <= largest_side and both[1] <= largest_side) sides = both;
        }
        if (std.mem.eql(u32, &sides, &self.sides)) return false;
        // A picture that changes its size a little all the time finds room in what there is.
        if (wanted) |picture| if (self.hasRoom(picture) and @as(u64, self.sides[0]) * self.sides[1] <= 2 * @as(u64, sides[0]) * sides[1]) return false;
        try self.resize(sides);
        return true;
    }

    /// Make that texture as large as `sides`, with all that the probes know in it.
    pub fn resize(self: *LightProbes, sides: [2]u32) !void {
        const own = self.shape.texels();
        const texture = try makeTexture(self.device, sides);
        errdefer trace_pass.dropTexture(texture, null);
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory;
        errdefer wgpu.wgpuTextureViewRelease(view);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = text("light_probes") }) orelse return error.OutOfMemory;
        wgpu.wgpuCommandEncoderCopyTextureToTexture(
            encoder,
            &.{ .texture = self.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .texture = texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .width = own[0], .height = own[1], .depthOrArrayLayers = 1 },
        );
        if (!submit.submitEncoderChecked(self.queue, encoder, "light_probes")) return error.OutOfMemory;
        trace_pass.dropTexture(self.texture, self.view);
        self.texture = texture;
        self.view = view;
        self.sides = sides;
    }

    /// Whether there is room for a picture `sides` large.
    pub fn hasRoom(self: *const LightProbes, sides: [2]u32) bool {
        const own = self.shape.texels();
        return self.sides[0] >= sides[0] and self.sides[1] >= own[1] + sides[1];
    }

    fn storage(device: wgpu.WGPUDevice, label: []const u8, size: u64) wgpu.WGPUBuffer {
        return compute.createStorageBuffer(device, label, size);
    }

    /// The ambient's table goes in the texture's corner (`env_brdf`).
    fn writeTable(allocator: Allocator, queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture) Allocator.Error!void {
        const pairs = try ibl.brdfLut(allocator, table_side, environment_maps.brdf_lut_samples);
        defer allocator.free(pairs);
        const texels = try allocator.alloc([4]f16, table_side * table_side);
        defer allocator.free(texels);
        for (texels, 0..) |*texel, index| texel.* = .{ @floatCast(pairs[index * 2]), @floatCast(pairs[index * 2 + 1]), 0, 1 };
        wgpu.wgpuQueueWriteTexture(
            queue,
            &.{ .texture = texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            texels.ptr,
            texels.len * 8,
            &.{ .offset = 0, .bytesPerRow = table_side * 8, .rowsPerImage = table_side },
            &.{ .width = table_side, .height = table_side, .depthOrArrayLayers = 1 },
        );
    }

    // ─── Where they are ───────────────────────────────────────────────────────

    /// Metres between two probes of level `index`.
    pub fn spacingOf(self: *const LightProbes, index: usize) f32 {
        return self.shape.spacing * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(index)));
    }

    /// How many steps of level `index` past its probe 0 a place is, `at` metres along `axis`.
    fn stepsTo(self: *const LightProbes, index: usize, axis: usize, at: f32) f32 {
        return (at - self.origin[axis]) / self.spacingOf(index) - shift[axis];
    }

    /// And where that many steps lead.
    fn metresTo(self: *const LightProbes, index: usize, axis: usize, steps: f32) f32 {
        return (steps + shift[axis]) * self.spacingOf(index) + self.origin[axis];
    }

    /// The world's origin moved, and all there is stands `by` metres from where it
    /// stood. The probes go along with what they know.
    pub fn shiftOrigin(self: *LightProbes, by: [3]f64) void {
        if (self.swing) |*swing| for (&swing.box.min, &swing.box.max, by) |*least, *most, metres| {
            least.* = @floatCast(least.* + metres);
            most.* = @floatCast(most.* + metres);
        };
        const coarsest = self.shape.levels - 1;
        for (by, 0..) |metres, axis| {
            // Whole times across the coarsest level are whole times across all of
            // them, and a probe that far on is kept in the same place.
            const across: f64 = self.spacingOf(coarsest) * @as(f32, @floatFromInt(self.shape.size[axis]));
            const begins = self.origin[axis] + metres;
            const times = @round(begins / across);
            if (!(@abs(times) < 1.0e5)) return self.forget();
            self.origin[axis] = @floatCast(begins - times * across);
            const steps = @as(i32, @intFromFloat(times)) * @as(i32, @intCast(self.shape.size[axis]));
            for (self.levels[0..self.shape.levels], 0..) |*level, index| {
                level.low[axis] += steps << @intCast(coarsest - index);
                level.there[axis] += steps << @intCast(coarsest - index);
            }
            // And where the finest had them, or it takes this for a way somebody has gone and pulls its ends in.
            const along_with: f32 = @floatFromInt(steps << @intCast(coarsest));
            self.levels[0].walked[axis] += along_with;
            self.levels[0].follows[axis] += along_with;
            for (self.fresh.items) |*slab| {
                slab.low[axis] += steps << @intCast(coarsest - slab.level);
                slab.high[axis] += steps << @intCast(coarsest - slab.level);
            }
            const count = self.pairs.len / self.shape.levels;
            for (self.pairs, 0..) |*pair, number| {
                const farther: f32 = @floatFromInt(steps << @intCast(coarsest - number / count));
                for ([_]*Box{ &pair.changed, &pair.changed_before }) |changed| {
                    // Nothing near it has changed.
                    if (changed.min[axis] > changed.max[axis]) continue;
                    changed.min[axis] += farther;
                    changed.max[axis] += farther;
                }
            }
        }
    }

    /// Put the levels where they are of most use to a camera at `eye` that looks
    /// `ahead`: around it, or, when nothing of `scene` that stands still is near
    /// it, around the first thing it looks at.
    pub fn place(self: *LightProbes, scene: *const trace_scene.TraceScene, eye: [3]f32, ahead: [3]f32) void {
        self.eye = eye;
        self.looks = ahead;
        const aim = self.lookAhead(scene, eye, ahead);
        const off = aim - self.ahead;
        const leaps = self.aim == null or @abs(off) > leap * self.shape.spacing;
        self.ahead = if (leaps or @abs(off) < 0.01) aim else self.ahead + off * 0.1;
        self.aim = aim;
        // Around what a far camera looks at they lie as they are.
        const near = 1 - std.math.clamp(self.ahead / self.halfHigh(0), 0, 1);
        self.sinks = sunken * near * std.math.clamp(0.5 - ahead[1], 0, 1);
        self.follow(along(eye, ahead, self.ahead));
    }

    /// How far ahead of the camera that is, in strides as long as the room there
    /// is. It stays what it was while something still is near there.
    fn lookAhead(self: *const LightProbes, scene: *const trace_scene.TraceScene, eye: [3]f32, ahead: [3]f32) f32 {
        const near = self.halfHigh(0);
        if (self.aim) |kept| {
            const alone = !trace_visit.meets(scene, around(eye, near), self.shape.spacing);
            if (alone == (kept > 0) and trace_visit.meets(scene, around(along(eye, ahead, kept), near * 1.5), self.shape.spacing)) return kept;
        }
        var gone: f32 = 0;
        for (0..most_strides) |_| {
            var room_there: f32 = 0;
            for (0..self.shape.levels) |level| {
                const half = self.halfHigh(level);
                if (trace_visit.meets(scene, around(along(eye, ahead, gone), half), self.spacingOf(level))) break;
                room_there = half;
            }
            if (room_there == 0) return gone;
            gone += room_there;
        }
        // Nothing is to be seen that way.
        return 0;
    }

    /// Half the height of a level.
    fn halfHigh(self: *const LightProbes, level: usize) f32 {
        return @as(f32, @floatFromInt(self.shape.size[1] - 1)) / 2 * self.spacingOf(level);
    }

    fn along(from: [3]f32, way: [3]f32, far: f32) [3]f32 {
        return .{ from[0] + way[0] * far, from[1] + way[1] * far, from[2] + way[2] * far };
    }

    fn around(middle: [3]f32, half: f32) Box {
        return .{
            .min = .{ middle[0] - half, middle[1] - half, middle[2] - half },
            .max = .{ middle[0] + half, middle[1] + half, middle[2] + half },
        };
    }

    /// Put the levels around `middle`. They move by whole steps, and a probe that
    /// is still in its level stays where it is and keeps what it knows.
    pub fn follow(self: *LightProbes, middle: [3]f32) void {
        for (&self.middle, middle) |*at, wanted| at.* = if (std.math.isFinite(wanted)) std.math.clamp(wanted, -4.0e6, 4.0e6) else 0;
        const far = self.went();
        for (self.levels[0..self.shape.levels], 0..) |*level, index| {
            const goes_on = index == 0 and level.placed and !self.cut and !self.jumped(far);
            var low = level.low;
            if (goes_on) low = self.walkOn(level, far);
            var spread: f32 = 1;
            for (&low, self.wantedLow(index), strides, sway) |*number, wanted, stride, most| {
                var off = @abs(@as(f32, @floatFromInt(number.*)) - wanted);
                if (!goes_on and (!level.placed or off > most)) {
                    number.* = @intFromFloat(@round(wanted / stride) * stride);
                    off = @abs(wanted - @as(f32, @floatFromInt(number.*)));
                }
                spread = @min(spread, (most - off) / draw_in);
            }
            const moves = !level.placed or !std.mem.eql(i32, &low, &level.low);
            const alone = !level.placed or self.apart(low, level.low);
            if (index == 0 and alone) self.elsewhere = true;
            level.spread = if (alone) spread else if (moves) 0 else @min(spread, level.spread + spread_a_frame);
            const before: ?[3]i32 = if (level.placed) level.low else null;
            level.low = low;
            if (index == 0 and !goes_on) self.placeEnds(level);
            if (!moves) continue;
            level.placed = true;
            self.forgetPairs(index, before);
            self.noteFresh(@intCast(index), before) catch {
                // Without the memory to say which probes are new, all are looked at.
                level.stale = true;
            };
        }
        self.looked = self.looks;
        self.paces = self.paces[1..].* ++ .{far};
        self.cut = false;
    }

    /// By how many radians the view has turned since the last picture.
    fn turnedBy(self: *const LightProbes) f32 {
        var off: f32 = 0;
        var any: f32 = 0;
        for (self.looks, self.looked) |is, was| {
            off += (is - was) * (is - was);
            any += was * was;
        }
        return if (any == 0) 0 else @sqrt(off);
    }

    /// How many metres whoever looks is from where they were in the last picture.
    fn went(self: *const LightProbes) f32 {
        var far: f32 = 0;
        for (self.wantedLow(0), self.levels[0].walked) |wanted, was| far += (wanted - was) * (wanted - was);
        return @sqrt(far) * self.spacingOf(0);
    }

    /// Whether whoever looks is somewhere else now, `far` metres on, and has not gone there. The finest level is there at once then, and its ends
    /// with it. ⚠ Its ends go no faster than somebody walks and none moves for who stands: after a leap of four metres the level ended half a metre
    /// before them for good.
    fn jumped(self: *const LightProbes, far: f32) bool {
        const finest = &self.levels[0];
        var shorter: usize = 0;
        for (self.paces) |pace| shorter += @intFromBool(far > times_farther * pace);
        if (far > bound and shorter + 1 >= self.paces.len) return true;
        return for (self.wantedLow(0), finest.low, self.shape.size) |wanted, low, count| {
            if (@abs(wanted - @as(f32, @floatFromInt(low))) > @as(f32, @floatFromInt(count)) / 2) break true;
        } else false;
    }

    /// Whether one sees what lies on that side of the finest level: not behind one's back. ⚠ From far away all of it is seen.
    fn sees(self: *const LightProbes, axis: usize, sign: f32) bool {
        return self.ahead != 0 or self.looks[axis] * sign > -0.5;
    }

    /// How many steps farther towards that side than it should the finest level may lie before it moves away from there.
    /// Who stands somewhere sees both sides alike, unless they look at one of them. ⚠ Who goes where they look never has it behind them: there they
    /// see its light come. At `low` it lay up to 60 centimetres back, and whoever ran up to a lit door saw the light before it a tenth of a second late.
    fn mayLag(self: *const LightProbes, axis: usize, sign: f32, stands: bool) f32 {
        if (axis == 1 or self.ahead != 0) return sway[axis];
        const looks = self.looks[axis] * sign;
        const back = if (stands) 1 else std.math.clamp(2 + 2 * looks, behind, 1);
        return sway[axis] * back + stays * std.math.clamp(looks + @as(f32, if (stands) 0 else 0.5), 0, 1);
    }

    /// Half of what surfaces may ask of the finest level, in steps.
    fn halfAsked(self: *const LightProbes, axis: usize) f32 {
        return @as(f32, @floatFromInt(self.shape.size[axis])) / 2 - unasked;
    }

    /// By how many steps the finest level moves along an axis. ⚠ Away from a side one sees only as far as nobody asks for what it gives up
    /// there: its end would jump.
    fn finestSteps(self: *const LightProbes, level: *const Level, low: i32, now: f32, axis: usize) i32 {
        const ahead = @as(f32, @floatFromInt(low)) - now;
        const sign: f32 = if (ahead < 0) -1 else 1;
        const from_there = (level.follows[axis] - now) * sign > nods / 3.0 / self.spacingOf(0);
        // Whoever comes to rest softly stands for the last of the way. ⚠ They have what a walk there would have given them, or they lack a stride of it.
        const comes = self.looks[axis] * sign <= -0.5 and from_there;
        const stands = level.stands and !comes;
        // Who has turned away from there has it where somebody who comes from nowhere has it. It goes there once, however often they look to and fro.
        const turned = axis != 1 and stands and !self.sees(axis, sign);
        if (stands and !turned and level.waited[axis] <= patience) return 0;
        const stride = strides[axis];
        // Who goes there, or neither there nor away, leaves it where it lies, up to a stride ahead of them, wherever they look. ⚠ Else every look over the
        // shoulder at a run fetched it back, and the next step sent it on again.
        const least: f32 = if (axis != 1 and !stands and !from_there and self.ahead == 0) stride else 0;
        // ⚠ A little more than half a stride once it lies so, or a camera that breathes sends it to and fro over that line. Not before: one place in
        // twenty had it a whole stride off after half a turn, and the floor there 21 of 255 too light at `medium`.
        const lag = if (turned) stride / 2 + @as(f32, if (level.settled[axis]) behind else 0) else @max(self.mayLag(axis, sign, stands), least);
        var times = @ceil((@abs(ahead) - lag) / stride);
        if (self.sees(axis, sign)) times = @min(times, (self.halfAsked(axis) + @abs(ahead) - level.ends[axis][@intFromBool(ahead >= 0)]) / stride);
        return @intFromFloat(-sign * stride * @max(@floor(times), 0));
    }

    /// Who comes from nowhere has all that is there.
    fn placeEnds(self: *const LightProbes, level: *Level) void {
        level.walked = self.wantedLow(0);
        level.follows = level.walked;
        for (&level.ends, &level.full, level.walked, level.low, 0..) |*ends, *full, now, low, axis| {
            for (ends, full, [2]f32{ -1, 1 }) |*end, *all, sign| {
                end.* = self.halfAsked(axis) + (@as(f32, @floatFromInt(low)) - now) * sign;
                all.* = end.* - narrow_end;
            }
        }
    }

    /// Where the finest level has its ends, on each side by itself. They stay in the world where they are, so that a place that has its light
    /// keeps it, until the level has to give up what is there; and they go out again as far as it reaches, for who walks there.
    /// ⚠ No end that somebody sees runs over a wall faster than they walk, and one that is steep the slower for it: a wall that both levels
    /// light differently has another light all at once where one does. For who stands they go out to all that is there, too slowly to be seen (`creep`).
    fn moveEnds(self: *const LightProbes, level: *Level, places: [3]i32, now: [3]f32, way: f32, seconds: f32, turns: f32) void {
        var away: f32 = 0;
        for (now, level.follows) |at, follows| away += (at - follows) * (at - follows);
        away = @sqrt(away);
        const gone = @max(away - nods / self.spacingOf(0), 0);
        // Who goes half as fast as the slowest end does then is served by that, too: it has to come in well before the level lies behind them.
        const slowly = creep * seconds * steep_end;
        const slow = way <= slowly * self.spacingOf(0) / 2;
        level.stands = gone == 0 or slow;
        // ⚠ Only for those: pulled along with a camera that goes a little faster it would never tell that somebody goes.
        if (away > 0) for (&level.follows, now) |*follows, at| {
            follows.* += (at - follows.*) * @min(if (slow) slowly else gone, away) / away;
        };
        for (&level.ends, &level.full, now, &level.walked, level.follows, places, 0..) |*ends, *full, at, *was, follows, low, axis| {
            const over = if (axis == 1) 1 else @as(f32, @floatFromInt(self.shape.size[axis])) * wide_end;
            const lies = @as(f32, @floatFromInt(low)) - at;
            // Who has just come doesn't wait for it: only somebody who stands looks round.
            const waited = if (level.stands) level.waited[axis] + seconds else patience + seconds;
            level.waited[axis] = if (@abs(lies) > self.mayLag(axis, std.math.sign(lies), true)) waited else 0;
            const waits = level.waited[axis] <= patience;
            for (ends, full, [2]f32{ -1, 1 }) |*end, *all, sign| {
                const nearer = (at - was.*) * sign;
                const has = self.halfAsked(axis) + (@as(f32, @floatFromInt(low)) - at) * sign;
                // What it has there wherever it lies while somebody goes away from that side.
                const keeps = self.halfAsked(axis) + self.mayLag(axis, sign, false) - strides[axis];
                // And what wherever it lies while they go towards it.
                const gets = self.halfAsked(axis) - self.mayLag(axis, -sign, false);
                const seen = self.sees(axis, sign);
                end.* -= nearer;
                all.* -= nearer;
                if (level.stands) {
                    // Behind their back nobody sees it come: who looks round has all of it there, and again where they look back to.
                    const creeps = if (seen) (creep * seconds + sweeps * turns) * (end.* - all.*) else self.halfAsked(axis) * 2;
                    // Where the level lies too far off to this side it goes back to the middle, once nobody asks for what it gives up here.
                    const less = if (waits) 0 else @max(@ceil((lies * sign - self.mayLag(axis, sign, true)) / strides[axis]), 0) * strides[axis];
                    // ⚠ Not farther than who goes away from this side has it, or the level could only follow them again when it lay behind them.
                    const rests = @min(has - less, @max(end.*, keeps, self.halfAsked(axis) + sway[axis]));
                    end.* = @min(end.* + std.math.clamp(rests - end.*, -creeps, creeps), has);
                    // ⚠ All of it doesn't come in with the end: what somebody sees there would go away while they stand, and come again.
                    const grows = if (less > 0) 0 else creeps;
                    all.* = @min(@max(all.*, @min(all.* + grows, end.* - narrow_end)), end.* - steep_end);
                    continue;
                }
                if (!seen) {
                    end.* = @min(has, keeps);
                    all.* = end.* - narrow_end;
                    continue;
                }
                const by = haste * gone * @min((end.* - all.*) / over, 1);
                // It has to be as wide as it should be before both go in, so it begins early.
                const early = @max(over - (end.* - all.*), 0) * 1.7;
                // ⚠ Only on a side that they leave: where they go to it would take light away that is there, before their eyes.
                const leaves = (at - follows) * sign < 0;
                if (leaves and end.* > keeps - early) {
                    if (early < 0.01) end.* = @max(end.* - by, @min(end.*, keeps));
                    all.* = @max(all.* - by, @min(all.*, end.* - over));
                } else {
                    end.* += std.math.clamp(@min(keeps - early, gets) - end.*, 0, by);
                    all.* = @min(all.* + by, @max(all.*, end.* - over));
                }
                end.* = @min(end.*, has);
                all.* = @min(all.*, end.* - steep_end);
            }
            was.* = at;
        }
    }

    /// Go the `far` metres since the last picture in short stretches, the ends and the finest level by turns, and say where the level lies then.
    /// ⚠ Not at one go: an end stops at what the level has, and the level comes after it. Who went half a metre in every picture and stopped had
    /// all of it metres nearer for good, and it hung on the pictures a second what light somebody had.
    fn walkOn(self: *const LightProbes, level: *Level, far: f32) [3]i32 {
        const from = level.walked;
        const to = self.wantedLow(0);
        const times = @max(@ceil(far / stretch), 1);
        const seconds = @as(f32, @floatFromInt(self.passes * self.a_picture)) / 1000;
        level.still = if (far > 0) 0 else level.still + seconds;
        if (far == 0 and level.still < @as(f32, if (self.turnedBy() == 0) pause else turning_pause)) return level.low;
        var low = level.low;
        var time: f32 = 1;
        while (time <= times) : (time += 1) {
            var now = to;
            if (time < times) for (&now, from) |*at, was| {
                at.* = was + (at.* - was) * time / times;
            };
            self.moveEnds(level, low, now, far / times, seconds / times, self.turnedBy() / times);
            for (&low, now, 0..) |*number, at, axis| {
                const sign: f32 = if (@as(f32, @floatFromInt(number.*)) < at) -1 else 1;
                const by = self.finestSteps(level, number.*, at, axis);
                number.* += by;
                const arrived = axis != 1 and level.stands and !self.sees(axis, sign) and (level.follows[axis] - at) * sign <= nods / 3.0 / self.spacingOf(0);
                level.settled[axis] = level.stands and (level.settled[axis] or arrived);
                // Who has turned right round has come to where they are: the way there fetches it back no more.
                if (by != 0 and arrived) level.follows[axis] = at;
            }
        }
        return low;
    }

    /// Whether a level at one place has no probe it had at the other.
    fn apart(self: *const LightProbes, low: [3]i32, other: [3]i32) bool {
        for (low, other, self.shape.size) |here, there, count| if (@abs(here - there) >= count) return true;
        return false;
    }

    /// Whether `point` lies among the probes of a level.
    pub fn holds(self: *const LightProbes, level: usize, point: [3]f32) bool {
        const held = &self.levels[level];
        for (point, held.low, self.shape.size, 0..) |at, low, count, axis| {
            const number = self.stepsTo(level, axis, at) - @as(f32, @floatFromInt(low));
            if (!(number >= 0 and number <= @as(f32, @floatFromInt(count - 1)))) return false;
        }
        return held.placed;
    }

    /// Where the lowest probe of a level would be if it could stand anywhere.
    pub fn wantedLow(self: *const LightProbes, index: usize) [3]f32 {
        var low: [3]f32 = undefined;
        for (&low, self.middleOf(index), self.shape.size, 0..) |*wanted, at, count, axis| {
            wanted.* = self.stepsTo(index, axis, at) - @as(f32, @floatFromInt(count - 1)) / 2;
        }
        return low;
    }

    /// Where the middle of a level would be then.
    pub fn middleOf(self: *const LightProbes, index: usize) [3]f32 {
        const high_up = @as(f32, @floatFromInt(self.shape.size[1])) * self.spacingOf(index);
        return .{ self.middle[0], self.middle[1] - self.sinks * high_up, self.middle[2] };
    }

    fn high(self: *const LightProbes, low: [3]i32) [3]i32 {
        var end: [3]i32 = undefined;
        for (&end, low, self.shape.size) |*number, first, count| number.* = first + @as(i32, @intCast(count)) - 1;
        return end;
    }

    fn within(number: [3]i32, low: [3]i32, last: [3]i32) bool {
        for (number, low, last) |value, least, most| if (value < least or value > most) return false;
        return true;
    }

    /// The pair of the probe `number`.
    fn pairAt(self: *const LightProbes, level: usize, number: [3]i32) *Pair {
        const size = self.shape.size;
        const column: usize = @intCast(@divExact(@mod(number[0] - @mod(number[0], 2), @as(i32, @intCast(size[0]))), 2));
        const floor: usize = @intCast(@mod(number[1], @as(i32, @intCast(size[1]))));
        const row: usize = @intCast(@mod(number[2], @as(i32, @intCast(size[2]))));
        return &self.pairs[column + size[0] / 2 * (floor + size[1] * (row + size[2] * level))];
    }

    /// The rows of wave `number`, or of what is another shape.
    fn rowsOf(self: *LightProbes, number: usize) []Row {
        const count = self.shape.size[1] * self.shape.size[2];
        return self.rows[number * count ..][0..count];
    }

    /// Put the pairs from the probe `first` to the probe `last` of a level, both
    /// in it, among those of `rows`.
    fn cover(self: *const LightProbes, level: usize, rows: []Row, first: [3]i32, last: [3]i32) void {
        const low = self.levels[level].low;
        const from = @divFloor(first[0] - low[0], 2);
        const to = @divFloor(last[0] - low[0], 2);
        if (from > to or first[1] > last[1] or first[2] > last[2]) return;
        const all = ~@as(Row, 0);
        const word = (all << @intCast(from)) & (all >> @intCast(@bitSizeOf(Row) - 1 - to));
        const wide: usize = self.shape.size[1];
        const floor: usize = @intCast(first[1] - low[1]);
        const floors: usize = @intCast(last[1] - first[1] + 1);
        for (@intCast(first[2] - low[2])..@intCast(last[2] - low[2] + 1)) |row| {
            for (rows[row * wide + floor ..][0..floors]) |*held| held.* |= word;
        }
    }

    /// Goes through the pairs of a level by where they are in its rows.
    const Kept = struct {
        /// A level's pairs, as they are kept.
        pairs: []Pair,
        size: [3]usize,
        /// Where the lowest one is kept.
        lowest: [3]usize,

        fn at(self: *const Kept, floor: usize, row: usize, column: usize) *Pair {
            const wrapped = [3]usize{ (self.lowest[0] + column) % self.size[0], (self.lowest[1] + floor) % self.size[1], (self.lowest[2] + row) % self.size[2] };
            return &self.pairs[wrapped[0] + self.size[0] * (wrapped[1] + self.size[1] * wrapped[2])];
        }
    };

    fn keptOf(self: *const LightProbes, level: usize) Kept {
        const count = self.pairs.len / self.shape.levels;
        var kept = Kept{ .pairs = self.pairs[level * count ..][0..count], .size = .{ self.shape.size[0] / 2, self.shape.size[1], self.shape.size[2] }, .lowest = undefined };
        for (&kept.lowest, self.levels[level].low, self.shape.size) |*lowest, low, size| lowest.* = @intCast(@mod(low, @as(i32, @intCast(size))));
        kept.lowest[0] /= 2;
        return kept;
    }

    /// Whoever left the level is somebody else now, and who has come in from its rim learns again.
    fn forgetPairs(self: *LightProbes, index: usize, before: ?[3]i32) void {
        const low = self.levels[index].low;
        const last = self.high(low);
        var number = low;
        while (number[2] <= last[2]) : (number[2] += 1) {
            number[1] = low[1];
            while (number[1] <= last[1]) : (number[1] += 1) {
                number[0] = low[0];
                while (number[0] <= last[0]) : (number[0] += 2) {
                    if (before) |old| if (within(number, old, self.high(old))) {
                        if (self.comesIn(number, old, low)) {
                            const pair = self.pairAt(index, number);
                            pair.rounds = @min(pair.rounds, keeping_rounds);
                        }
                        continue;
                    };
                    self.pairAt(index, number).* = .{};
                }
            }
        }
    }

    /// Whether a pair lay in a level's rim along one side at least while the level began at `old`, and
    /// no longer does.
    fn comesIn(self: *const LightProbes, number: [3]i32, old: [3]i32, low: [3]i32) bool {
        for (number, old, low, self.shape.size, strides) |at, was, now, size, stride| {
            const edge: i32 = rim * @as(i32, @intFromFloat(stride));
            const wide: i32 = @as(i32, @intCast(size)) - 2 * edge;
            const lay = at - was - edge;
            const lies = at - now - edge;
            if ((lay < 0 or lay >= wide) and lies >= 0 and lies < wide) return true;
        }
        return false;
    }

    /// Slabs of probes that weren't there `before`, to be looked at.
    fn noteFresh(self: *LightProbes, index: u32, before: ?[3]i32) Allocator.Error!void {
        const low = self.levels[index].low;
        const last = self.high(low);
        const old = before orelse return self.fresh.append(self.allocator, .{ .level = index, .low = low, .high = last });
        const old_last = self.high(old);
        for (0..3) |axis| {
            if (low[axis] == old[axis]) continue;
            var slab: Fresh = .{ .level = index, .low = low, .high = last };
            if (low[axis] > old[axis]) slab.low[axis] = @max(low[axis], old_last[axis] + 1) else slab.high[axis] = @min(last[axis], old[axis] - 1);
            try self.fresh.append(self.allocator, slab);
        }
    }

    /// Tell the shaders where they are. For the uniforms of every frame.
    pub fn describe(self: *const LightProbes, uniforms: *EnvUniforms) void {
        const size = self.shape.size;
        for (uniforms.probe_levels[0..self.shape.levels], uniforms.probe_bands[0..self.shape.levels], self.levels[0..self.shape.levels], 0..) |*lanes, *band, *level, index| {
            lanes.* = .{ @floatFromInt(level.low[0]), @floatFromInt(level.low[1]), @floatFromInt(level.low[2]), self.spacingOf(index) };
            // The finest has ends of its own, and its middle is where the levels' is: what is asked on the way to who looks would jump along with its steps.
            const spread = if (index == 0) 0 else level.spread;
            band.* = .{ 0, 0, 0, 1 - spread };
            for (band[0..3], self.middleOf(index), level.low, self.wantedLow(index)) |*at, middle, low, wanted| {
                at.* = middle + (@as(f32, @floatFromInt(low)) - wanted) * self.spacingOf(index) * spread;
            }
        }
        const finest = &self.levels[0];
        for (self.middleOf(0), finest.ends, finest.full, 0..) |middle, ends, full, axis| {
            const spacing = self.spacingOf(0);
            uniforms.probe_ends_low[axis] = middle - ends[0] * spacing;
            uniforms.probe_ends_high[axis] = middle + ends[1] * spacing;
            uniforms.probe_rises_low[axis] = 1 / ((ends[0] - full[0]) * spacing);
            uniforms.probe_rises_high[axis] = 1 / ((ends[1] - full[1]) * spacing);
        }
        uniforms.probe_origin[0..3].* = self.origin;
        uniforms.probe_size = .{ @floatFromInt(size[0]), @floatFromInt(size[1]), @floatFromInt(size[2]), @floatFromInt(self.shape.levels) };
        uniforms.probe_flags[1] = 1 / @as(f32, @floatFromInt(self.sides[0]));
        uniforms.probe_flags[2] = 1 / @as(f32, @floatFromInt(self.sides[1]));
    }

    // ─── Which of them are needed ─────────────────────────────────────────────

    /// Finds the pairs around the surfaces it meets.
    const Marker = struct {
        probes: *const LightProbes,
        level: usize,
        rows: []Row,

        pub fn meet(self: *Marker, box: Box) void {
            const low = self.probes.levels[self.level].low;
            const last = self.probes.high(low);
            var first: [3]i32 = undefined;
            var end: [3]i32 = undefined;
            for (&first, &end, box.min, box.max, low, last, 0..) |*start, *stop, least, most, lowest, highest, axis| {
                const from = @floor(std.math.clamp(self.probes.stepsTo(self.level, axis, least) - reach_out, -1.0e7, 1.0e7));
                const to = @floor(std.math.clamp(self.probes.stepsTo(self.level, axis, most) + reach_out, -1.0e7, 1.0e7)) + 1;
                start.* = @max(@as(i32, @intFromFloat(from)), lowest);
                stop.* = @min(@as(i32, @intFromFloat(to)), highest);
            }
            self.probes.cover(self.level, self.rows, first, end);
        }

        /// Who is on their way asks for light farther off along it.
        fn meetMover(self: *Marker, mover: *const Movers.Mover) void {
            var box = mover.boxOf();
            const spacing = self.probes.spacingOf(self.level);
            for (&box.min, &box.max, mover.way[0..3]) |*least, *greatest, way| {
                least.* -= mover_reach * spacing * @abs(way);
                greatest.* += mover_reach * spacing * @abs(way);
            }
            self.meet(box);
        }
    };

    fn look(self: *LightProbes, scene: *const trace_scene.TraceScene, which: trace_visit.Which, level: usize, low: [3]i32, last: [3]i32, until: u32) void {
        var region: Box = undefined;
        for (&region.min, &region.max, low, last, 0..) |*least, *most, first, end, axis| {
            least.* = self.metresTo(level, axis, @as(f32, @floatFromInt(first)) - 1 - reach_out);
            most.* = self.metresTo(level, axis, @as(f32, @floatFromInt(end)) + 1 + reach_out);
        }
        const rows = self.rowsOf(0);
        @memset(rows, 0);
        var marker = Marker{ .probes = self, .level = level, .rows = rows };
        trace_visit.visit(scene, which, region, self.spacingOf(level) / 2, &marker);
        if (which == .loose) for (self.movers.all()) |*mover| marker.meetMover(mover);
        const kept = self.keptOf(level);
        for (rows, 0..) |row, index| {
            var left = row;
            while (left != 0) : (left &= left - 1) {
                const pair = kept.at(index % kept.size[1], index / kept.size[1], @ctz(left));
                pair.needed = @max(pair.needed, until);
            }
        }
    }

    /// Find out which probes have anything near to light. Of the levels that have
    /// to be looked at all over again, no more than `stale` are.
    fn mark(self: *LightProbes, scene: *const trace_scene.TraceScene, stale: u32) void {
        const levels = self.levels[0..self.shape.levels];
        if (scene.still_version != self.still_version) {
            for (levels) |*level| level.stale = true;
            self.still_version = scene.still_version;
        }
        var left = stale;
        for (levels, 0..) |*level, index| {
            if (!level.stale or left == 0) continue;
            left -= 1;
            level.stale = false;
            const count = self.pairs.len / self.shape.levels;
            for (self.pairs[index * count ..][0..count]) |*pair| if (pair.needed == Pair.always) {
                pair.needed = 0;
            };
            self.look(scene, .still, index, level.low, self.high(level.low), Pair.always);
        }
        for (self.fresh.items) |slab| {
            if (levels[slab.level].stale) continue;
            self.look(scene, .still, slab.level, slab.low, slab.high, Pair.always);
        }
        self.fresh.clearRetainingCapacity();
        for (levels, 0..) |*level, index| self.look(scene, .loose, index, level.low, self.high(level.low), self.updates + passing_updates);
    }

    // ─── What they learn ──────────────────────────────────────────────────────

    /// The light may have changed everywhere: no more than `rounds` of what the
    /// probes have learned still count.
    pub fn unsettle(self: *LightProbes, rounds: u16, news: bool) void {
        for (self.pairs, 0..) |*pair, index| {
            pair.stir(rounds, news);
            if (news) self.renew(pair, index * self.shape.levels / self.pairs.len, false, true);
        }
        if (news and self.held > 0) {
            self.all_new = true;
            self.credit = leapt_updates;
        }
    }

    /// What `pair` lights has changed all of a sudden. It begins anew, and until all who do
    /// know what is new nothing of it is shown. Light that only went out (`dims`) is soon
    /// known: there is less of it to be wrong about. `relit` where a light itself is another one.
    fn renew(self: *LightProbes, pair: *Pair, level: usize, dims: bool, relit: bool) void {
        if (self.still or pair.rounds == 0 or !self.learns(pair.*) or !self.lightWaits()) return;
        beginAnew(pair, if (dims) 1 else news_rounds[@min(level, 1)]);
        pair.relit = pair.relit or relit;
        self.calmly = false;
        self.dims = self.dims and dims;
    }

    /// `pair` learns anew, and decides after `wants` rounds what of it is another light.
    fn beginAnew(pair: *Pair, wants: u8) void {
        pair.again = pair.renewed and (pair.again or pair.heard > 0);
        pair.wants = if (pair.renewed) @max(pair.wants, wants) else wants;
        pair.renewed = true;
        pair.heard = 0;
        pair.jumpy = 0;
        // It learns before those that know what they knew, and after who knows nothing.
        pair.rounds = @min(pair.rounds, 1 + news_rounds[0] -| wants);
    }

    /// Whether the light waits for something that still moves.
    fn swings(self: *const LightProbes) bool {
        const swing = self.swing orelse return false;
        return swing.waits and swing.moved and self.held > 0;
    }

    /// Something large has begun to move with this update's news. Two doors are one, and what
    /// begins while the light waits already makes it wait no longer than the first would.
    fn expectSwing(self: *LightProbes, change: *const Disturbance) void {
        var swing = Swing{ .box = change.box, .size = change.size, .waits = self.updates - self.stalled < longest_swing };
        if (self.swing) |held| if (held.begins or self.swings()) {
            swing = held;
            swing.box = trace_bvh.joined(held.box, change.box);
            swing.size = @max(held.size, change.size);
            swing.begins = true;
        };
        self.swing = swing;
    }

    /// Hear once a picture what has changed, after `disturb`. While something large that began
    /// to move goes on, nobody decides and nothing new is shown. Once it stands, or has taken
    /// long enough, all it concerns most begin anew: from then on they learn one and the same
    /// light.
    pub fn followSwing(self: *LightProbes, changes: []const Disturbance) void {
        const swing = if (self.swing) |*held| held else return;
        if (swing.begins) {
            swing.begins = false;
            swing.rests = 0;
            return;
        }
        swing.rests += 1;
        var said = false;
        var moves: ?Box = null;
        // Where it was and where it is may be two of them.
        for (0..2) |_| for (changes) |*change| {
            if (change.size < large or !areNear(change.box, moves orelse swing.box, leap_part * change.size)) continue;
            said = said or change.shape;
            moves = if (moves) |box| trace_bvh.joined(box, change.box) else change.box;
            swing.size = @max(swing.size, change.size);
        };
        // The scene says some pictures later that it stands, and once.
        if (swing.stands and (said or swing.rests > most_said_later)) {
            self.swing = null;
            return;
        }
        if (moves) |box| {
            swing.box = box;
            swing.rests = 0;
            swing.moved = true;
            swing.stands = false;
        }
        const late = swing.waits and self.updates - self.stalled >= longest_swing;
        const stops = !swing.stands and swing.rests >= swing_stops;
        swing.stands = swing.stands or stops;
        if (!swing.moved or !(stops or late)) return;
        const waited = self.swings();
        swing.waits = false;
        if (!waited and !self.lightWaits()) return;
        if (waited) {
            // It counts as twice the news: that it began, and that it stands.
            self.busy += 1;
            self.held = most_held;
            self.waited = 0;
        }
        self.dims = false;
        self.calmly = true;
        for (0..@min(news_levels, self.shape.levels)) |level| {
            const rows = self.rowsOf(0);
            @memset(rows, 0);
            self.coverNear(level, rows, swing.box, first_wave * swing.size + self.spacingOf(level));
            const kept = self.keptOf(level);
            for (rows, 0..) |row, index| {
                var left = row;
                while (left != 0) : (left &= left - 1) {
                    const pair = kept.at(index % kept.size[1], index / kept.size[1], @ctz(left));
                    if (pair.rounds > 0 and self.learns(pair.*)) beginAnew(pair, news_rounds[@min(level, 1)]);
                }
            }
        }
    }

    /// Whether the light waits for the news of this update. More of it begins the wait again,
    /// but where there is always some, light would stand still.
    fn lightWaits(self: *LightProbes) bool {
        if (self.asked == self.updates + 1) return self.may_wait;
        self.asked = self.updates + 1;
        self.may_wait = self.busy < most_busy and self.waited < most_waited and self.catching == 0;
        self.busy += 1;
        if (!self.may_wait) return false;
        if (self.held == 0) {
            self.lost = self.since < settled_updates;
            self.dims = true;
            self.least = 0;
            self.all_new = false;
            self.stalled = self.updates;
        }
        self.held = @min(most_held, most_waited - self.waited);
        return true;
    }

    /// Whether the light waits for a change: it came all at once, or something large begins to
    /// let it in or has done so.
    fn isNews(self: *const LightProbes, change: *const Disturbance) bool {
        return (change.news or (swingsOpen(change) and !self.isSaid(change))) and self.isNear(change);
    }

    /// Whether something large begins to move there or has done so, as a door does.
    pub fn swingsOpen(change: *const Disturbance) bool {
        return !change.usual and lets(change);
    }

    /// Whether it is another shape, and large enough for light to come through where it was.
    fn lets(change: *const Disturbance) bool {
        if (change.body) return false;
        var sides: [3]f32 = undefined;
        for (&sides, change.box.min, change.box.max) |*side, least, most| side.* = most - least;
        std.mem.sort(f32, &sides, {}, std.sort.desc(f32));
        return change.shape and change.size >= large and sides[1] >= broad;
    }

    /// Whether it is what `swing` was, and says what the light has heard: that it stands.
    fn isSaid(self: *const LightProbes, change: *const Disturbance) bool {
        const swing = self.swing orelse return false;
        return swing.stands and areNear(change.box, swing.box, leap_part * change.size);
    }

    /// Whether there are at most `slack` metres between two boxes along each axis.
    fn areNear(one: Box, other: Box, slack: f32) bool {
        for (one.min, one.max, other.min, other.max) |least, most, other_least, other_most| {
            if (least > other_most + slack or other_least > most + slack) return false;
        }
        return true;
    }

    /// Whether what a change does to the light is seen well: it reaches into the finest level,
    /// and is no smaller than a step.
    fn isNear(self: *const LightProbes, change: *const Disturbance) bool {
        if (change.size < self.shape.spacing) return false;
        const far = change.size * if (change.shape) 0.5 else first_wave;
        const low = self.levels[0].low;
        for (change.box.min, change.box.max, low, self.high(low), 0..) |least, most, lowest, highest, axis| {
            if (!(self.stepsTo(0, axis, most + far) >= @as(f32, @floatFromInt(lowest)) and self.stepsTo(0, axis, least - far) <= @as(f32, @floatFromInt(highest)))) return false;
        }
        return true;
    }

    /// What stands still may be another shape everywhere.
    pub fn reshape(self: *LightProbes) void {
        for (self.pairs) |*pair| pair.reshape(everywhere, true, false, self.still);
    }

    /// Things changed, and with them the light around them. Whether one of them is so
    /// near to a probe that is needed that its light may be another one now: farther
    /// away it only drifts.
    pub fn disturb(self: *LightProbes, changes: []const Disturbance) bool {
        if (changes.len == 0) return false;
        const dims = for (changes) |*change| {
            if ((change.news or change.shape) and !change.dims) break false;
        } else true;
        const relit = for (changes) |*change| {
            if (change.news and !change.shape) break true;
        } else false;
        var matters = false;
        var shapes_changed: usize = 0;
        var changed: Box = nowhere;
        for (changes) |*change| if (change.shape) {
            shapes_changed += 1;
            changed = trace_bvh.joined(changed, change.box);
        };
        for (0..self.shape.levels) |level| {
            const spacing = self.spacingOf(level);
            @memset(self.rows, 0);
            for (changes) |*change| {
                for (waves, 0..) |wave, number| self.coverNear(level, self.rowsOf(number), change.box, wave.reach * change.size + spacing);
                if (change.shape) self.coverNear(level, self.rowsOf(waves.len), change.box, shape_reach * spacing);
                if (lets(change)) self.coverNear(level, self.rowsOf(if (change.stops) waves.len + 4 else waves.len + 3), change.box, shape_reach * spacing);
                if (change.news) self.coverNear(level, self.rowsOf(waves.len + 1), change.box, waves[waves.len - 1].reach * change.size + spacing);
                if (level < news_levels and self.isNews(change)) self.coverNear(level, self.rowsOf(waves.len + 2), change.box, first_wave * change.size + spacing);
            }
            const kept = self.keptOf(level);
            for (self.rowsOf(waves.len), 0..) |shapes, index| {
                const floor = index % kept.size[1];
                const row = index / kept.size[1];
                // The strongest wave there is counts, and they are in that order.
                var had: Row = 0;
                for (waves, 0..) |wave, number| {
                    var left = self.rowsOf(number)[index] & ~had;
                    had |= left;
                    while (left != 0) : (left &= left - 1) {
                        const pair = kept.at(floor, row, @ctz(left));
                        pair.stir(wave.rounds, false);
                        matters = matters or (number == 0 and self.learns(pair.*));
                    }
                }
                var left = shapes;
                while (left != 0) : (left &= left - 1) {
                    const pair = kept.at(floor, row, @ctz(left));
                    const lowest = left & (~left + 1);
                    const opens = self.rowsOf(waves.len + 3)[index] & lowest != 0;
                    const stops = !opens and self.rowsOf(waves.len + 4)[index] & lowest != 0;
                    pair.reshape(if (shapes_changed > few_shapes) self.inSteps(level, changed) else self.changedNear(level, changes, .{ @intCast(2 * @as(usize, @ctz(left))), @intCast(floor), @intCast(row) }), opens, stops, self.still);
                    pair.stir(waves[waves.len - 1].rounds, false);
                }
                left = self.rowsOf(waves.len + 1)[index];
                while (left != 0) : (left &= left - 1) kept.at(floor, row, @ctz(left)).jumpy = wary_rounds;
                left = self.rowsOf(waves.len + 2)[index];
                while (left != 0) : (left &= left - 1) self.renew(kept.at(floor, row, @ctz(left)), level, dims, relit);
            }
        }
        const waits = self.held > 0 and self.may_wait and self.asked == self.updates + 1;
        for (changes) |*change| {
            // A flash is over by then, and none of it is shown when it is.
            if (self.held > 0 and change.news and !change.shape and !change.dims) self.least = flash_updates;
            if (waits and swingsOpen(change) and self.isNews(change)) self.expectSwing(change);
        }
        return matters;
    }

    /// A box in steps of a level, as its probes are numbered.
    fn inSteps(self: *const LightProbes, level: usize, box: Box) Box {
        var steps: Box = undefined;
        for (&steps.min, &steps.max, box.min, box.max, 0..) |*start, *stop, least, most, axis| {
            start.* = self.stepsTo(level, axis, least);
            stop.* = self.stepsTo(level, axis, most);
        }
        return steps;
    }

    /// The box in steps around all that is another shape near a pair, `past` the lowest probe
    /// of its level.
    fn changedNear(self: *const LightProbes, level: usize, changes: []const Disturbance, past: [3]i32) Box {
        var all: Box = nowhere;
        for (changes) |*change| {
            if (!change.shape) continue;
            const box = self.inSteps(level, change.box);
            const near = for (box.min, box.max, self.levels[level].low, past, [3]f32{ 1, 0, 0 }) |least, most, low, beyond, second| {
                const first: f32 = @floatFromInt(low + beyond);
                if (least - (first + second) > shape_reach or first - most > shape_reach) break false;
            } else true;
            if (near) all = trace_bvh.joined(all, box);
        }
        return all;
    }

    /// Put the pairs of a level no farther than `far` metres from `box` among those of `rows`.
    fn coverNear(self: *const LightProbes, level: usize, rows: []Row, box: Box, far: f32) void {
        const low = self.levels[level].low;
        var first: [3]i32 = undefined;
        var last: [3]i32 = undefined;
        for (&first, &last, box.min, box.max, low, self.high(low), 0..) |*start, *stop, least, most, lowest, highest, axis| {
            const under: f32 = @floatFromInt(lowest - 1);
            const over: f32 = @floatFromInt(highest + 1);
            start.* = @intFromFloat(@ceil(std.math.clamp(self.stepsTo(level, axis, least - far), under, over)));
            stop.* = @intFromFloat(@floor(std.math.clamp(self.stepsTo(level, axis, most + far), under, over)));
            start.* = @max(start.*, lowest);
            stop.* = @min(stop.*, highest);
        }
        self.cover(level, rows, first, last);
    }

    /// Start over: nobody knows anything, and nothing that happened counts.
    pub fn forget(self: *LightProbes) void {
        self.movers.forget();
        @memset(self.pairs, .{});
        self.levels = @splat(.{});
        self.fresh.clearRetainingCapacity();
        self.updates = 0;
        self.batches = 0;
        self.cursor = 0;
        self.due = .{ 0, 0 };
        self.credit = burst_updates;
        self.catching = 0;
        self.opening = 0;
        self.showAgain();
        self.rising = 0;
        self.since = settled_updates;
        self.busy = 0;
        self.asked = 0;
        self.swing = null;
        self.aim = null;
        self.origin = .{ 0, 0, 0 };
    }

    /// Note which pairs light what the camera sees: those in a cone that begins a little
    /// behind it, for what is right beside it is seen as well.
    fn noteSeen(self: *LightProbes) void {
        const size = self.shape.size;
        for (0..self.shape.levels) |level| {
            const kept = self.keptOf(level);
            const from = along(self.eye, self.looks, -2 * self.spacingOf(level));
            // Along each axis, how much farther ahead of there a probe is, and how far off, squared.
            var parts: [3][2 * @bitSizeOf(Row)][2]f32 = undefined;
            for (&parts, self.levels[level].low, size, from, self.looks, 0..) |*steps, low, count, start, way, axis| {
                for (steps[0..count], 0..) |*part, step| {
                    const off = self.metresTo(level, axis, @floatFromInt(low + @as(i32, @intCast(step)))) - start;
                    part.* = .{ off * way, off * off };
                }
            }
            for (parts[2][0..size[2]], 0..) |back, row| for (parts[1][0..size[1]], 0..) |up, floor| for (0..size[0] / 2) |column| {
                const side = parts[0][2 * column];
                const ahead = side[0] + up[0] + back[0];
                const far = side[1] + up[1] + back[1];
                kept.at(floor, row, column).seen = ahead > 0 and ahead * ahead > seen_wide * seen_wide * far;
            };
        }
    }

    /// Whether a pair still has something to learn.
    pub fn learns(self: *const LightProbes, pair: Pair) bool {
        return pair.needed != 0 and pair.needed >= self.updates and pair.rounds < self.rounds;
    }

    /// Whether a pair that has had its rounds gets some more rays before it rests.
    fn refines(self: *const LightProbes, pair: Pair) bool {
        return pair.needed != 0 and pair.needed >= self.updates and pair.rounds >= self.rounds and pair.late < self.late;
    }

    /// Groups of rays the next round may have when `fresh` pairs wait for light
    /// that has just changed.
    fn allowance(self: *LightProbes, fresh: u32) u32 {
        if (self.still or self.hurried) return self.room;
        if (self.opening > 0) {
            self.opening -= 1;
            return self.room;
        }
        // What is learned while a door swings is soon learned anew.
        if (self.held > 0) return if (self.swings()) self.shape.groups else @max(self.shape.rush, self.shape.groups);
        // The better it is known before most of it is shown, the fewer patches there are.
        if (self.rising > 0) {
            self.credit -|= 1;
            return @max(self.shape.rush, self.shape.groups);
        }
        if (fresh == 0) {
            self.credit = @min(self.credit + 1, burst_updates);
            return self.shape.groups;
        }
        if (self.credit == 0) return self.shape.groups;
        self.credit -= 1;
        return self.shape.groups * burst;
    }

    /// Pick the pairs that learn next, those that know least first, and fill
    /// `batch` with them. How many groups of rays each probe gets, or null when
    /// nobody has anything to learn.
    fn choose(self: *LightProbes) ?u32 {
        self.batch.clearRetainingCapacity();
        self.batches += 1;
        const races = self.pace * slowest_pace > 1 and !self.still and !self.hurried;
        if (races) self.noteSeen();
        var waiting: [all_rounds]u32 = @splat(0);
        var total: u32 = 0;
        var seen: u32 = 0;
        for (self.pairs) |pair| {
            if (!self.learns(pair)) continue;
            waiting[pair.rounds] += 1;
            total += 1;
            seen += @intFromBool(races and pair.seen);
        }
        var fresh: u32 = 0;
        for (waiting[0..fresh_rounds]) |count| fresh += count;
        const groups = self.allowance(fresh);
        if (total == 0) return self.chooseLate(groups);
        const each = std.math.clamp(groups / (2 * total), 1, most_each);
        const places = @max(groups / (2 * each), 1);
        const levels = self.shape.levels;
        const count = self.pairs.len / levels;
        // From round number 17 on one counts 4 over the pair's age less 7 (`probe_share`), and
        // over that share the light is behind by what changes between two rounds.
        for (&self.oldest, [_]f32{ 1, seen_sooner }) |*oldest, turns| {
            const all_turns: f32 = @floatFromInt(total + seen * (seen_sooner - 1));
            const rounds = @min(@as(f32, @floatFromInt(places)) * turns / all_turns, 1);
            oldest.* = if (races) 7 + 4 * most_behind * rounds / self.pace else endless_rounds;
        }
        // Some go around among everybody, but for the moment in which the light waits.
        var left = places;
        if (total > places and self.held == 0) {
            var turns = places / shared_out;
            for (0..self.pairs.len) |step| {
                if (turns == 0) break;
                const index = (self.cursor + step) % self.pairs.len;
                const pair = &self.pairs[index];
                if (!self.learns(pair.*)) continue;
                waiting[pair.rounds] -= 1;
                self.teach(pair, index / count, index % count);
                left -= 1;
                turns -= 1;
                if (turns == 0) self.cursor = index + 1;
            }
        }
        var limit: u16 = 0;
        while (limit < all_rounds and waiting[limit] <= left) : (limit += 1) left -= waiting[limit];
        // Not everyone who knows `limit` rounds can have another. Every so-many-th does, and
        // the next time the one beside it: a room would brighten from one side, and where
        // light changes in every frame the same few would learn.
        const by_turns = limit > 0 and limit < all_rounds;
        var equals = [2]u32{ 0, 0 };
        if (by_turns) for (self.pairs) |pair| {
            if (pair.rounds == limit and pair.taught != self.batches and self.learns(pair)) equals[@intFromBool(races and pair.seen)] += 1;
        };
        // How many of them it is this time, and who is next.
        const all_turns = @max(equals[0] + equals[1] * seen_sooner, 1);
        const sooner = @min(equals[1], (left * seen_sooner * equals[1] + all_turns - 1) / all_turns);
        const has = [2]u32{ left - sooner, sooner };
        var due = [2]u32{ 0, 0 };
        for (&due, &self.due, equals, has) |*next, *held, of, gets| {
            next.* = if (of > 0) held.* % of else 0;
            held.* = next.* + gets;
        }
        // The wide levels' first light is soon there for everything.
        for (0..levels) |turn| {
            const level = if (limit == 0) levels - 1 - turn else turn;
            for (self.pairs[level * count ..][0..count], 0..) |*pair, index| {
                if (pair.taught == self.batches or pair.rounds > limit or !self.learns(pair.*)) continue;
                if (pair.rounds == limit) {
                    if (by_turns) {
                        const kind = @intFromBool(races and pair.seen);
                        due[kind] += has[kind];
                        if (due[kind] < equals[kind]) continue;
                        due[kind] -= equals[kind];
                    } else {
                        if (left == 0) continue;
                        left -= 1;
                    }
                }
                self.teach(pair, level, index);
            }
        }
        return each;
    }

    /// Nobody has a round left to learn: those that only refine what they know have the frame's rays,
    /// by turns. A picture that waits for its light doesn't wait for that.
    fn chooseLate(self: *LightProbes, groups: u32) ?u32 {
        if (self.still or self.hurried) return null;
        var total: u32 = 0;
        for (self.pairs) |pair| total += @intFromBool(self.refines(pair));
        if (total == 0) return null;
        const each = std.math.clamp(groups / (2 * total), 1, most_each);
        const places = @max(groups / (2 * each), 1);
        const count = self.pairs.len / self.shape.levels;
        const begins = self.late_cursor;
        for (0..self.pairs.len) |step| {
            if (self.batch.items.len == places) break;
            const index = (begins + step) % self.pairs.len;
            const pair = &self.pairs[index];
            if (!self.refines(pair.*)) continue;
            self.teach(pair, index / count, index % count);
            pair.late += @intCast(each);
            self.late_cursor = index + 1;
        }
        return each;
    }

    /// Put a pair in the batch: its next round is this one.
    fn teach(self: *LightProbes, pair: *Pair, level: usize, index: usize) void {
        self.was[self.batch.items.len] = pair.*;
        const quiet = pair.isQuiet();
        const late = pair.rounds >= self.rounds;
        const renews = pair.renewed and pair.heard == 0;
        const decides = pair.renewed and pair.heard >= pair.wants and self.waited + 2 >= self.least and !self.swings();
        const asks = pair.asks and pair.sights >= steady_sights and !renews and !decides;
        const calm = !self.still and pair.wary == 0;
        // One that is new has as many rounds since the last light it heard of as since the last shape.
        const gently = !self.still and pair.sights < @min(gentle_sights, pair.heard) and !pair.opens and !pair.stops and !pair.renewed and pair.jumpy == 0 and pair.heard >= opening_sights;
        if (asks) {
            pair.asks = false;
            pair.asked = pair.asked or pair.moves == 0;
            pair.moves = moving_rounds;
        }
        const number = self.numberOf(level, index);
        const opens = pair.opens and pair.sights < opening_sights;
        const shuts = pair.stops and pair.sights < shutting_sights;
        if (shuts or (opens and (pair.sights == 0 or asks or (pair.asked and pair.moves > 0)))) self.noteAnew(level, number);
        self.batch.appendAssumeCapacity(.{
            .number = number,
            .level = @intCast(level),
            .sights = @floatFromInt(pair.sights),
            .turn = pair.turn +% self.turned,
            .rounds = @min(self.oldest[@intFromBool(pair.seen)], if (decides and self.all_new) leapt_rounds else if (quiet and !self.still and !late) @as(f32, @floatFromInt(pair.rounds + known_rounds)) else endless_rounds),
            .flags = (if (pair.rounds == 0) flag_new else 0) | (if (pair.moves > 0) flag_moves else 0) | (if (asks) flag_asks else 0) | (if (pair.asked) flag_asked else 0) | (if (self.still) flag_still else 0) |
                (if (self.still or pair.jumpy == 0) flag_sure else 0) | (if (quiet and pair.wary > 0) flag_quiet else 0) |
                (if (renews) flag_renews else 0) | (if (decides) flag_decides else 0) | (if (decides and self.all_new) flag_leapt else 0) |
                (if (renews and pair.again) flag_again else 0) | (if (renews and self.lost) flag_lost else 0) |
                (if (opens) flag_opens else 0) |
                (if (calm and (late or pair.rounds >= self.keeping)) flag_keeps else 0) | (if (calm and late) flag_late else 0) |
                (if (gently) flag_gently else 0) | (if (renews and pair.relit) flag_relit else 0) |
                (if (pair.stops and pair.sights < gentle_sights) flag_stops else 0),
            .low = pair.changed.min,
            .sights_before = @floatFromInt(pair.sights_before),
            .high = pair.changed.max,
            .passed = @as(f32, @floatFromInt(self.clock -% pair.taught_at)) / 1000,
            .low_before = pair.changed_before.min,
            .high_before = pair.changed_before.max,
        });
        if (!late) {
            pair.rounds += 1;
            pair.late = 0;
        }
        pair.wary -|= 1;
        pair.jumpy -|= 1;
        pair.sights +|= 1;
        pair.sights_before +|= 1;
        pair.turn +%= 1;
        pair.taught = self.batches;
        pair.taught_at = self.clock;
        // The first pictures of a place show what they know at once, but for the last of them: a pair goes
        // on at its pace until its next turn.
        pair.creeps = calm and self.opening < last_turns and !self.hurried and pair.rounds > self.creeping;
        pair.unshown = if (pair.creeps) creeping_updates else shown_updates;
        pair.heard +|= 1;
        pair.moves -|= 1;
        if (decides) pair.renewed = false;
        if (renews) pair.relit = false;
    }

    /// Where something large has opened or closed (`flag_opens`), all that a pair says is another light at once, for whatever
    /// lies between it and the probes beside it: in the round in which it hears of it, for then what it knew of how far it
    /// sees counts for nothing, and in those in which it goes to another place. And where that has come to stand (`flag_stops`) in
    /// each of the first rounds, for one probe after the other loses what lies behind it.
    fn noteAnew(self: *LightProbes, level: usize, number: [3]i32) void {
        var box: Box = undefined;
        for (&box.min, &box.max, number, [3]f32{ 1, 0, 0 }, 0..) |*least, *most, first, second, axis| {
            const steps: f32 = @floatFromInt(first);
            least.* = self.metresTo(level, axis, steps - 1);
            most.* = self.metresTo(level, axis, steps + second + 1);
        }
        self.anew[0][level] = trace_bvh.joined(self.anew[0][level], box);
    }

    /// Where, for each level, what its probes light has just leapt or may do so in this picture (`noteAnew`): in this update or
    /// in the one before it. A box without an inside where nothing has.
    pub fn placedAnew(self: *const LightProbes) [most_levels]Box {
        var boxes = self.anew[0];
        for (&boxes, self.anew[1]) |*box, before| box.* = trace_bvh.joined(box.*, before);
        return boxes;
    }

    /// The round of `batch` never was: its pairs know what they knew before it, and what they had
    /// heard and not taken up yet is news still.
    fn unteach(self: *LightProbes) void {
        for (self.batch.items, self.was[0..self.batch.items.len]) |*work, was| self.pairAt(work.level, work.number).* = was;
    }

    /// The first probe of the pair kept at `index` in a level.
    fn numberOf(self: *const LightProbes, level: usize, index: usize) [3]i32 {
        const size = self.shape.size;
        const low = self.levels[level].low;
        const slot = [3]i32{
            @intCast(index % (size[0] / 2) * 2),
            @intCast(index / (size[0] / 2) % size[1]),
            @intCast(index / (size[0] / 2 * size[1])),
        };
        var number: [3]i32 = undefined;
        for (&number, slot, low, size) |*value, at, first, count| value.* = first + @mod(at - first, @as(i32, @intCast(count)));
        return number;
    }

    /// One frame's learning.
    pub fn update(self: *LightProbes, inputs: Inputs) !void {
        self.updates += 1;
        self.clock +%= self.passes;
        self.mark(inputs.scene, 1);
        self.busy *= busy_kept;
        self.anew = .{ @splat(nowhere), self.anew[0] };
        if (self.catching > 0) {
            return self.hurry(inputs, self.shape.cut, shown_share);
        }
        const each = self.choose();
        if (self.held > 0 and !self.swings()) {
            self.held -= 1;
            self.waited += 1;
            const decided = for (self.pairs) |pair| {
                if (pair.renewed and self.learns(pair)) break false;
            } else true;
            if ((decided and self.waited >= self.least) or self.held == 0) self.showAgain();
        }
        const share = self.shareShown();
        try self.round(inputs, each, if (each != null or self.unshown > 0) share else null);
    }

    /// How much of what is known and not yet shown this update shows: nothing while the light
    /// waits, then a little and more each time, and the usual from then on. Half as much where a door swung open or
    /// shut: that took its time as well, and a room that is another one within five pictures flashes.
    fn shareShown(self: *LightProbes) f32 {
        if (self.held > 0) return 0;
        self.since +|= 1;
        if (self.rising == 0) return shown_share;
        const pace: f32 = if (self.calmly) 0.5 else 1;
        const share = pace * @min(shown_rise * @as(f32, @floatFromInt(self.rising)), shown_most);
        self.rising = if (self.rising < rising_updates) self.rising + 1 else 0;
        return share;
    }

    /// What is new is shown from now on. Who hasn't decided keeps all of it.
    fn showAgain(self: *LightProbes) void {
        if (self.held > 0 or self.waited > 0) {
            self.since = 0;
            self.rising = if (self.dims) 3 else 1;
        }
        self.held = 0;
        self.waited = 0;
        for (self.pairs) |*pair| pair.renewed = false;
    }

    /// Learn `rounds` at once, and `near_rounds` near the camera: for the picture after a
    /// cut, which can't show how light gets around. Whoever was there before it and has
    /// heard of no change lately goes on from what it knows. Of a window's picture that is
    /// as much as a frame may take, and the next ones go on with it. One that `waits` has
    /// it all: with `all_rounds` the light it ends with.
    pub fn catchUp(self: *LightProbes, inputs: Inputs, rounds: u16, waits: bool) !void {
        self.updates += 1;
        for (self.pairs) |*pair| if (pair.wary > 0) {
            pair.* = .{ .turn = pair.turn, .unshown = pair.unshown };
        };
        for (&self.levels) |*level| level.stale = true;
        self.mark(inputs.scene, most_levels);
        self.showAgain();
        self.rising = 0;
        self.since = settled_updates;
        self.catching = rounds;
        self.patient = waits;
        self.opening = if (waits) 0 else opening_updates;
        self.oldest = @splat(endless_rounds);
        try self.hurry(inputs, if (waits) std.math.maxInt(u64) else self.shape.cut, 1);
    }

    /// Go on with what `catchUp` began for `groups` groups of rays, and show `share` of it.
    fn hurry(self: *LightProbes, inputs: Inputs, groups: u64, share: f32) !void {
        self.hurried = true;
        defer self.hurried = false;
        if (!self.patient) self.noteSeen();
        const traced = self.groups_traced;
        while (self.groups_traced - traced < groups) {
            self.left = groups - (self.groups_traced - traced);
            const each = self.chooseNew() orelse {
                self.catching = 0;
                break;
            };
            try self.round(inputs, each, null);
            // Not more than the graphics card takes in one go.
            if (self.catching >= all_rounds) _ = wgpu.wgpuDevicePoll(self.device, 1, null);
        }
        // Of a place with nothing in it the shaders still hear.
        try self.round(inputs, null, share);
    }

    /// Who is next after a cut. A picture that waits for all has them learn at one pace. For
    /// one that doesn't, those are first that light what it shows.
    fn chooseNew(self: *LightProbes) ?u32 {
        if (!self.patient) if (self.chooseSeen()) |each| return each;
        return if (self.hasLearned(self.catching)) self.chooseNear() else self.choose();
    }

    /// Fill `batch` with those the camera sees the light of that know least, until they have
    /// what `catchUp` gives everybody. Of the wide levels each one looks around once: that
    /// is the light the others' rays find. How many groups of rays each probe gets, or null
    /// when all have.
    fn chooseSeen(self: *LightProbes) ?u32 {
        self.batch.clearRetainingCapacity();
        self.batches += 1;
        const levels = self.shape.levels;
        const count = self.pairs.len / levels;
        var least: u16 = std.math.maxInt(u16);
        for (self.pairs, 0..) |pair, index| {
            if (self.learns(pair) and pair.rounds < self.firstRounds(pair, index / count)) least = @min(least, pair.rounds);
        }
        for (0..levels) |turn| {
            const level = levels - 1 - turn;
            for (self.pairs[level * count ..][0..count], 0..) |*pair, index| {
                if (self.batch.items.len == self.room / 2) break;
                if (pair.rounds == least and self.learns(pair.*) and pair.rounds < self.firstRounds(pair.*, level)) self.teach(pair, level, index);
            }
        }
        if (self.batch.items.len == 0) return null;
        // More rays a round where there are enough for all the rounds: light needs those to
        // get around.
        const pairs: u32 = @intCast(self.batch.items.len);
        const rounds = @max(self.catching -| least, 1);
        const each: u32 = @intCast(std.math.clamp(@min(self.room, self.left / rounds) / (2 * pairs), 1, most_each));
        return each;
    }

    /// Rounds a pair has before those have more that light nothing to be seen.
    fn firstRounds(self: *const LightProbes, pair: Pair, level: usize) u16 {
        if (!pair.seen) return @intFromBool(level > 0);
        return if (level == 0) near_rounds else self.catching;
    }

    /// Fill `batch` with those of the finest level that haven't had `near_rounds`. How many
    /// groups of rays each probe gets, or null when all have.
    fn chooseNear(self: *LightProbes) ?u32 {
        self.batch.clearRetainingCapacity();
        self.batches += 1;
        for (self.pairs[0 .. self.pairs.len / self.shape.levels], 0..) |*pair, index| {
            if (self.batch.items.len == self.room / 2) break;
            if (self.learns(pair.*) and pair.rounds < near_rounds) self.teach(pair, 0, index);
        }
        if (self.batch.items.len == 0) return null;
        const pairs: u32 = @intCast(self.batch.items.len);
        return std.math.clamp(self.room / (2 * pairs), 1, most_each);
    }

    /// Learn until there is nothing left to learn.
    pub fn settle(self: *LightProbes, inputs: Inputs) !void {
        self.updates += 1;
        self.mark(inputs.scene, most_levels);
        while (self.choose()) |each| {
            try self.round(inputs, each, null);
            // Not more than the graphics card takes in one go.
            _ = wgpu.wgpuDevicePoll(self.device, 1, null);
        }
        try self.round(inputs, null, 1);
    }

    /// The pairs that show more of what they know in this update, for `ProbeLight.show`.
    fn pairsDue(self: *LightProbes, share: f32) []const u32 {
        self.due_pairs[0] = @bitCast(share);
        self.due_pairs[1] = @truncate(self.updates);
        var count: usize = ProbeLight.due_begins;
        for (self.pairs, 0..) |pair, index| {
            if (pair.unshown == 0) continue;
            const all = pair.unshown == 1 and share > 0;
            self.due_pairs[count] = @as(u32, @intCast(2 * index + @intFromBool(all))) | (if (pair.creeps and !all) due_creeps | @as(u32, pair.unshown) << due_left else 0);
            count += 1;
        }
        return self.due_pairs[0..count];
    }

    /// After `share` of what wasn't shown is.
    fn countUnshown(self: *LightProbes, share: f32) void {
        self.unshown = 0;
        for (self.pairs) |*pair| {
            if (share > 0) pair.unshown = if (share >= 1) 0 else pair.unshown -| 1;
            self.unshown += @intFromBool(pair.unshown > 0);
        }
    }

    /// Whether every probe that is needed has learned for `rounds` since the
    /// light around it last changed.
    pub fn hasLearned(self: *const LightProbes, rounds: u16) bool {
        for (self.pairs) |pair| if (self.learns(pair) and pair.rounds < rounds) return false;
        return true;
    }

    /// Whether every probe that is needed has learned for `rounds` since what stands
    /// near it last changed, even if a lamp flickers there all the time.
    pub fn hasSeen(self: *const LightProbes, rounds: u16) bool {
        for (self.pairs) |pair| if (self.learns(pair) and pair.sights < rounds) return false;
        return true;
    }

    /// Whether every probe that is needed has learned all it can, and all of it is shown.
    pub fn atRest(self: *const LightProbes) bool {
        for (self.pairs) |pair| if (self.learns(pair) or self.refines(pair)) return false;
        return self.unshown == 0;
    }

    /// Trace and blend `batch`, `each` groups of rays a probe. In a game a round that
    /// a GPU error had dropped comes again; a picture that waits goes on without it.
    fn round(self: *LightProbes, inputs: Inputs, each: ?u32, shown: ?f32) !void {
        const levels = self.levels[0..self.shape.levels];
        var moved = false;
        var frame = Frame{ .groups_each = each orelse 0, .waits = @intFromBool(shown != null and shown.? == 0), .rises = @intFromBool(self.held > 0 or self.rising > 0), .before = @splat(@splat(0)) };
        for (levels, frame.before[0..levels.len]) |*level, *before| {
            moved = moved or !level.there_placed or !std.mem.eql(i32, &level.low, &level.there);
            before.* = .{ @floatFromInt(level.there[0]), @floatFromInt(level.there[1]), @floatFromInt(level.there[2]), if (level.there_placed) 0 else 1 };
        }
        if (each == null and !moved and shown == null) return;
        errdefer if (each != null) self.unteach();
        self.ensurePipelines(inputs.scene.layout);
        const scene_group = if (each != null) try inputs.scene.bindGroup() else null;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.frame, 0, &frame, @sizeOf(Frame));
        const pairs: u32 = @intCast(self.batch.items.len);
        self.groups_traced += pairs * 2 * frame.groups_each;
        if (each != null) wgpu.wgpuQueueWriteBuffer(self.queue, self.work, 0, self.batch.items.ptr, self.batch.items.len * @sizeOf(Work));

        const shared = [_]wgpu.WGPUBindGroupEntry{
            trace_pass.bufferEntry(8, inputs.sky.environment, 0, @sizeOf(EnvUniforms)),
            trace_pass.bufferEntry(20, self.frame, 0, @sizeOf(Frame)),
            wholeEntry(21, self.work),
            wholeEntry(22, self.rays),
            wholeEntry(23, self.memory),
            wholeEntry(24, self.places),
            wholeEntry(25, self.guides),
        };
        const reading = trace_pass.bindGroup(self.device, "light_probes_read", self.reading, &(shared ++ [_]wgpu.WGPUBindGroupEntry{
            trace_pass.bufferEntry(0, inputs.sky.scene, 0, @sizeOf(gpu_types.SceneUniforms)),
            trace_pass.viewEntry(9, inputs.sky.specular),
            trace_pass.viewEntry(11, self.view),
            trace_pass.samplerBinding(12, inputs.sky.sampler),
            trace_pass.viewEntry(17, self.known.view),
        }));
        defer wgpu.wgpuBindGroupRelease(reading);
        const writing = trace_pass.bindGroup(self.device, "light_probes_write", self.writing, &(shared ++ [_]wgpu.WGPUBindGroupEntry{
            trace_pass.viewEntry(26, self.view),
            trace_pass.viewEntry(27, self.known.view),
        }));
        defer wgpu.wgpuBindGroupRelease(writing);

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = text("light_probes") }) orelse return error.OutOfMemory;
        if (moved) {
            const pass = trace_pass.begin(encoder, "probe_blend");
            self.run(pass, .forget_probes, writing, std.math.divCeil(u32, self.shape.probes(), rays_in_group) catch unreachable);
            trace_pass.end(pass);
        }
        if (each) |groups| {
            const tracing = trace_pass.begin(encoder, "probe_rays");
            wgpu.wgpuComputePassEncoderSetBindGroup(tracing, 1, scene_group, 0, null);
            self.run(tracing, .trace_probes, reading, pairs * 2 * groups);
            trace_pass.end(tracing);
            const blending = trace_pass.begin(encoder, "probe_blend");
            self.run(blending, .remember_light, reading, pairs);
            self.run(blending, .remember_reach, reading, pairs);
            for ([_]Entry{ .judge_probes, .blend_light, .blend_reach, .blend_guides }) |entry| self.run(blending, entry, writing, pairs);
            trace_pass.end(blending);
        }
        if (shown) |share| self.known.show(encoder, self.view, inputs.sky.environment, self.pairsDue(share));
        if (!submit.submitEncoderChecked(self.queue, encoder, "light_probes")) {
            if (each != null and !self.still and !self.hurried) self.unteach();
            return;
        }
        self.countUnshown(shown orelse 0);
        for (levels) |*level| {
            level.there = level.low;
            level.there_placed = true;
        }
    }

    fn wholeEntry(binding: u32, buffer: wgpu.WGPUBuffer) wgpu.WGPUBindGroupEntry {
        return trace_pass.bufferEntry(binding, buffer, 0, wgpu.wgpuBufferGetSize(buffer));
    }

    fn run(self: *LightProbes, pass: wgpu.WGPUComputePassEncoder, entry: Entry, group: wgpu.WGPUBindGroup, count: u32) void {
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipelines.get(entry).?);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, count, 1, 1);
    }
};

test {
    _ = @import("light_probes_tests.zig");
    _ = @import("light_movers.zig");
    _ = @import("lamp_numbers.zig");
}

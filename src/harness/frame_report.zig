//! **Why is it slow?** One answer to it (docs/TESTING.md → "Why is it
//! slow?"): `zigame perf`, `get_perf` and the editor's performance panel all
//! say what this file makes.
//!
//! Others measure: the bench the systems, `gpu_timings` the GPU's passes, the
//! script runtime each script, the renderer what each light and each model had
//! drawn. This file takes what they found (`Facts`), picks what costs the most
//! (`judge`) and says it (`frame_report_words.zig`): the verdict, the culprit,
//! the next step, and only then the tables (`frame_report_write.zig`).
//!
//! Pure: no clock, no world and no GPU, so every sentence is tested on numbers
//! made up for it. What nobody measured is left out, never guessed: a share of
//! a bigger time says "about".
const std = @import("std");
const bench = @import("bench.zig");
const perf = @import("perf.zig");
const parts = @import("parts.zig");
const memory_report = @import("memory_report.zig");
const words = @import("frame_report_words.zig");
const pixels = @import("frame_report_pixels.zig");
const history_words = @import("frame_history_words.zig");
const writers = @import("frame_report_write.zig");
const opened_frame = @import("opened_frame.zig");

const Allocator = std.mem.Allocator;

pub const writeText = writers.writeText;
pub const writeJson = writers.writeJson;
pub const JsonOptions = writers.JsonOptions;
pub const Opened = opened_frame.Opened;
pub const ofFrame = opened_frame.ofFrame;

/// Findings a report keeps, the dearest first.
pub const max_findings = 8;

/// Rows a system or a pass keeps under it.
pub const max_rows = 6;

/// A finding under this much of the budget is not worth a sentence, unless it
/// is the only one there is.
const smallest_share = 0.01;

/// A cost of this much of the frame is a big one.
const big_share = 0.1;
/// Of a game that is fast enough: this much of the budget is worth a next
/// step, for a computer that is not as fast.
const dear_share = 0.25;

/// A frame this many budgets long is a stutter a person sees: the pictures
/// before and after it are two apart at least.
const seen_budgets = 2;

/// The scripts' time that no file of theirs has is told from this much of it
/// on, and from this many milliseconds.
const unfiled_share = 0.1;
const unfiled_ms = 0.1;

/// The game makes 60 steps a second, whatever pictures it is given time for.
const steps_a_second = 60;

/// Steps of the game that one picture owes at this budget: at 30 pictures a
/// second it is two of them, and both have to fit.
pub fn stepsOwed(budget_ms: f64) u32 {
    return @max(1, std.math.lossyCast(u32, @round(budget_ms * steps_a_second / 1000)));
}

/// How a cost was found.
pub const How = enum {
    /// Timed on its own.
    timed,
    /// The same picture drawn with and without it, in turns.
    without,
    /// Its share of a bigger time, by what it had drawn. Said as "about".
    share,
};

/// Who a cost belongs to: one entity, or several alike ("Lamp 1" to "Lamp 40").
pub const Named = struct {
    /// The dearest of them. Null when it is no entity.
    entity: ?u32 = null,
    name: []const u8 = "",
    copies: u32 = 1,
};

/// **Whose the greater part is**, of `all` that is worked on. Null: nobody's,
/// and then none of their names is the culprit's.
pub fn mostOf(named: []const Named, all: u32) ?*const Named {
    if (named.len == 0) return null;
    return if (@as(u64, named[0].copies) * 2 > all) &named[0] else null;
}

/// A system of the tick (`bench.System`) and what kept it busy.
pub const System = struct {
    system: bench.System,
    ms: f64,
    /// Of the game's screens alone: what the CPU paints them in, which is in
    /// `Facts.draw_ms` too.
    draw_ms: f64 = 0,
    /// How many of what it works on: bodies awake, particles alive.
    count: u32 = 0,
    /// Who they are, the most first; `copies` counts them.
    named: []const Named = &.{},

    /// Whose name says what takes long. Of the behaviours the kinds are
    /// counted, and which of them is dear is not known.
    pub fn most(self: *const System) ?*const Named {
        return if (self.system == .behaviours) null else mostOf(self.named, self.count);
    }
};

/// A part of a system's time that is measured for itself (`parts.zig`).
pub const Part = struct {
    kind: parts.Kind,
    /// Of a native system.
    name: []const u8 = "",
    ms: f64,
    /// Whose it is, the most first; `copies` counts them.
    named: []const Named = &.{},
    /// How the textures stand, for `loading`.
    textures: ?perf.TextureUse = null,

    pub fn most(self: *const Part) ?*const Named {
        return mostOf(self.named, words.copiesOf(self.named));
    }
};

/// The script files that are not in the report one by one.
pub const OtherScripts = struct {
    files: u32 = 0,
    ms: f64 = 0,
    /// The dearest of them.
    most_ms: f64 = 0,
};

/// The line a script's time goes to.
pub const ScriptLine = struct {
    /// The file: the script itself, or one it requires.
    path: []const u8,
    line: u32,
    /// How much of the script's time was in it, 0..1.
    share: f64,
};

/// One script file, all the entities that run it together.
pub const Script = struct {
    path: []const u8,
    ms: f64,
    /// The entity whose calls took longest; `copies` counts all that run it.
    who: Named = .{},
    /// What that one entity took.
    dearest_ms: f64 = 0,
    line: ?ScriptLine = null,
};

/// One pass name of the GPU's frame (`gpu_timings`).
pub const Pass = struct {
    name: []const u8,
    ms: f64,
    count: u32 = 1,
    /// Pixels shaded, overdraw included, and corners. 0: not counted.
    fragments: u64 = 0,
    vertices: u64 = 0,
};

pub const LightKind = enum { sun, point, spot };

/// Every light that shines and is alike: "Lamp 1" to "Lamp 40".
pub const Light = struct {
    who: Named,
    /// All of them, for a picture without them.
    members: []const u32 = &.{},
    kind: LightKind,
    /// 0: not timed.
    ms: f64,
    how: How = .timed,
    /// How much of `ms` drawing its shadow is; the rest is what it adds to
    /// every pixel it reaches.
    shadow_ms: f64 = 0,
    /// Pictures its shadow takes each frame (six for a point light), and the
    /// triangles in all of them. 0: it casts none.
    shadow_pictures: u32 = 0,
    shadow_triangles: u64 = 0,
    /// Its shadow stays from frame to frame, and only what changed in it is
    /// drawn: `shadow_pictures` are the ones it was drawn into again, often
    /// none, and how many triangles that took only the graphics card knows.
    shadow_kept: bool = false,
    /// It is drawn in one pass with other lamps' (`lamp_shadows`), and has no
    /// time and no pictures of its own.
    shadow_shared: bool = false,
    /// Metres a point or spot light reaches.
    range: f64 = 0,
    /// Who most of those triangles belong to.
    caster: ?Named = null,
};

/// What it is that is drawn.
pub const Sort = enum {
    model,
    /// The ground a `Planet` or a `TerrainVolume` makes, and a `Terrain`'s.
    planet,
    terrain,
    water,
    cloth,
    /// The units of the `Crowd`s.
    crowd,
    /// The copies of a `ModelScatter`, as the graphics card keeps them.
    copies,
    /// Things nobody placed: what grows on a ground, and whatever else has no
    /// entity of its own.
    scattered,
    /// The pieces effects throw (`"draw": "mesh"`, docs/EFFECTS.md).
    thrown,
};

/// Everything drawn alike: the copies of one mesh in one material, or what
/// belongs to no model.
/// What a triangle takes beside the pixels it covers, in pixels.
pub const triangle_in_pixels = 2;

pub const Drawn = struct {
    who: Named,
    sort: Sort = .model,
    /// All of them: of models for a picture without them, of a ground for one
    /// without the depth in it or what wears it. Empty: neither can be drawn.
    members: []const u32 = &.{},
    /// `assets/statue.glb`, `cube`, `the ground`.
    mesh: []const u8 = "",
    material: []const u8 = "",
    /// Of all the copies in one picture, at the detail levels they are drawn.
    triangles: u64 = 0,
    /// What the picture is quicker by without them, their shadows left out:
    /// those are the lights'. 0: not timed.
    ms: f64,
    how: How = .timed,
    /// How much of `ms` is gone with a plain material, and with the same
    /// material but no pictures on it. 0: not tried.
    material_ms: f64 = 0,
    texture_ms: f64 = 0,
    /// The same without the depth in it, and without what a `SurfaceWear`
    /// puts on it.
    depth_ms: f64 = 0,
    wear_ms: f64 = 0,
    /// It has depth, and wear.
    deep: bool = false,
    worn: bool = false,
    /// Its look is in the file `material` names, not in a Material of its own.
    of_file: bool = false,
    see_through: bool = false,
    /// It has no detail levels because someone turned them off.
    detail_off: bool = false,
    /// Its texture, as `Facts.textures` names it.
    texture: []const u8 = "",
    /// How much of the picture its copies may cover, in the pixels the scene is
    /// drawn with: what a share of the pass is worked out from, with the triangles.
    pixels: u64 = 0,

    /// Whether it takes what it takes for its pixels: two triangles can fill a
    /// picture.
    pub fn byPixels(self: *const Drawn) bool {
        return self.pixels > self.triangles *| triangle_in_pixels;
    }
};

pub const Texture = struct {
    path: []const u8,
    /// Who wears it.
    who: Named = .{},
    width: u32,
    height: u32,
    /// How much of a streamed one is there now. Null: all of it.
    here: ?[2]u32 = null,
    /// On the graphics card.
    bytes: u64,
    mipmaps: bool = true,
    /// The tallest anything wearing it is in the picture, in pixels. 0: not known.
    drawn_px: u32 = 0,
};

/// The `Decal`s of one name in a picture: "Puddle 1" to "Puddle 40".
pub const Decals = struct {
    who: Named,
    /// Those the light falls on, and those that lie on one thing alone.
    lit: u32 = 0,
    only_parent: u32 = 0,
    /// What their boxes cover, one over the other, in pixels.
    pixels: u64 = 0,
    ms: f64 = 0,
    how: How = .share,
};

/// How the scene itself is drawn, before it is as large as the picture
/// (docs/RENDERING.md → "Render scale").
pub const Scene = struct {
    /// Its pixels for each of the picture's, along each side: 0.5 at half the size.
    across: f64 = 1,
    down: f64 = 1,
    /// A flat game: sprites alone, whose pixels are its look.
    flat: bool = false,
    /// The project's windows hold a frame rate, and choose the size themselves
    /// (`rendering.resolution.frame_rate`).
    holds_rate: bool = false,
};

/// What a picture was made of, as the renderer tells it: who, how much of
/// it, and no times (`gpu/frame_costs.zig`).
pub const Picture = struct {
    scene: Scene = .{},
    lights: []Light = &.{},
    drawn: []Drawn = &.{},
    textures: []Texture = &.{},
    decals: []Decals = &.{},
    /// Triangles drawn a second time, for what the decals have to know of the
    /// surfaces they lie on.
    under_decals: u64 = 0,
    /// Triangles one picture of a shadow is drawn from.
    casting_triangles: u64 = 0,
    /// Who most of those belong to.
    caster: ?Named = null,
    /// The shadow maps stay from frame to frame (docs/RENDERING.md → "Kept
    /// shadow maps").
    shadows_kept: bool = false,
    /// The tiles each `Tilemap` has in it; `copies` counts them.
    tiles: []const Named = &.{},
    /// The one with the most copies first.
    apart: []const Apart = &.{},
};

/// A `ModelScatter` whose copies are drawn one by one (`who.copies` of them),
/// where a few draws are enough for all as a rule.
pub const Apart = struct {
    who: Named,
    /// After "because".
    why: []const u8,
    /// One sentence.
    next: []const u8,
};

/// An entity that makes particles.
pub const Emitter = struct {
    who: Named,
    alive: u32,
    /// Drawing them, on the GPU.
    ms: f64 = 0,
    how: How = .share,
};

/// An effect file that is in the picture (docs/EFFECTS.md), with all that play
/// it: who started one is not known, and its file is what to change.
pub const EffectFile = struct {
    /// `bonfire`, of `effects/bonfire.effect.json` or of the ready set.
    name: []const u8,
    copies: u32 = 1,
    /// Moving and drawing them, on the GPU: their share of the effects' passes.
    ms: f64 = 0,
    how: How = .share,
};

/// How effects are kept within what they may take (docs/EFFECTS.md →
/// "Budgets"): a picture without room for all of them has less of each.
pub const EffectsHeld = struct {
    /// Milliseconds of the GPU all of them may take; 0 is no limit.
    budget_ms: f64 = 0,
    /// How much of what they ask for is drawn, 0 to 1.
    share: f64 = 1,
    /// Those there was no room for at all.
    left_out: u32 = 0,
};

/// A frame, or a few right after each other, that took much longer than the
/// ones before (`frame_history.Hitch`), in words.
pub const Hitch = struct {
    /// The Session's number of the slowest of them.
    frame: u64,
    ms: f64,
    usual_ms: f64,
    side: Side = .cpu,
    /// Null in a run, which has frame numbers and no hours.
    seconds_ago: ?f64 = null,
    /// "scenes/level2.json was loaded and 14 shaders were made".
    cause: []const u8,
    /// What to do about it. One sentence.
    next: []const u8,
    /// The first frame after Play.
    at_start: bool = false,
    /// False: nothing the game did explains it.
    ours: bool = true,
    /// The computer may have been busy instead: it stood out alone while
    /// somebody played, and nothing happened in it.
    unsure: bool = false,
    /// How long of it other programs had the processor.
    others_ms: f64 = 0,
};

/// What stood out while a history of the frames was kept.
pub const Hitches = struct {
    /// Every one that is kept: the worst first, then the first frames after
    /// Play, and last those the game had no part in.
    list: []const Hitch = &.{},
    /// There may have been more: a number of them is the least it can be.
    more: bool = false,
    /// How long the history is.
    seconds: f64 = 0,
    /// What a frame of it takes as a rule by now.
    usual_ms: f64 = 0,
    /// The same in frames, when it is a run's.
    of_run: ?u64 = null,

    /// How many of them the game was behind: the first ones of the list.
    pub fn own(self: *const Hitches) usize {
        for (self.list, 0..) |*hitch, index| if (!hitch.ours) return index;
        return self.list.len;
    }
};

/// The part of a run that was measured: its slowest second. The run's first
/// frame is 0, as in a `.replay` and for a frame that stood out.
pub const Stretch = struct {
    first: u64,
    last: u64,
    /// Frames in the run.
    of: u64,
};

/// Everything the report is made from. An empty list was not measured.
pub const Facts = struct {
    /// The project's frame budget (`perf.budget_ms`).
    budget_ms: f64,
    /// Steps of the game in one frame (`stepsOwed`): `tick_ms`, and the time
    /// of every system and script, is for all of them.
    steps_a_frame: u32 = 1,
    /// Frames the averages are over.
    frames: u64 = 0,
    /// Which ones. Null: the last ones of a game that goes on.
    stretch: ?Stretch = null,
    /// One frame of the game itself, on the CPU.
    tick_ms: f64 = 0,
    /// Making one picture on the CPU, the wait for the GPU left out.
    draw_ms: f64 = 0,
    /// How many things it was made of.
    draw_calls: u32 = 0,
    /// Drawing one picture on the GPU. Null: not measured.
    gpu_ms: ?f64 = null,
    /// The slowest frame.
    worst_ms: f64 = 0,
    /// How long of a frame the game was ready to go on and other programs had
    /// the processor. A game that goes on has it in its times, for its player
    /// waits that long. A run (`stretch`) leaves it out of them.
    others_ms: f64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    scene: Scene = .{},
    /// What the game holds in memory, and the project's budget for it.
    memory_bytes: u64 = 0,
    memory_budget_bytes: ?u64 = null,
    /// By kind, and who holds the most of it once somebody looked
    /// (`memory_report.zig`).
    memory: ?perf.MemoryUsage = null,
    held: []const memory_report.Finding = &.{},

    systems: []const System = &.{},
    parts: []const Part = &.{},
    scripts: []const Script = &.{},
    other_scripts: OtherScripts = .{},
    passes: []const Pass = &.{},
    lights: []const Light = &.{},
    drawn: []const Drawn = &.{},
    /// What the GPU draws the scene in beside all of `drawn`.
    undrawn_ms: f64 = 0,
    textures: []const Texture = &.{},
    decals: []const Decals = &.{},
    under_decals: u64 = 0,
    apart: []const Apart = &.{},
    emitters: []const Emitter = &.{},
    effect_files: []const EffectFile = &.{},
    effects_held: EffectsHeld = .{},
    /// The entity whose PostProcess the picture has.
    post_process: Named = .{},
    /// Whose Environment the scene is drawn in.
    environment: Named = .{},
    /// Whose `Clouds` the sky shows; nobody's while the weather brings its own.
    clouds: Named = .{},
    weather: Named = .{},
    hitches: Hitches = .{},

    /// The pixels the scene is drawn with for each of the picture's: 0.25 at
    /// half its size.
    pub fn fineness(self: *const Facts) f64 {
        return self.scene.across * self.scene.down;
    }

    /// The size the scene is drawn at, for a picture of this one.
    pub fn sceneSize(self: *const Facts) [2]u32 {
        return .{ @round(@as(f64, @floatFromInt(self.width)) * self.scene.across), @round(@as(f64, @floatFromInt(self.height)) * self.scene.down) };
    }
};

/// What a finding is about.
pub const Kind = enum {
    script,
    physics,
    behaviours,
    animation,
    particles,
    audio,
    ui,
    crowd,
    /// A system of the project's own native code.
    native,
    fight,
    /// The ground of a planet or a terrain: made on the CPU, drawn on the GPU.
    ground,
    water,
    cloth,
    /// `Sprite`s and tiles.
    sprites,
    decals,
    /// The pictures a `ReflectionProbe` takes for itself.
    probe,
    /// Textures and models that come from the disk as the game goes on.
    loading,
    /// Writing a saved game.
    saving,
    draw_calls,
    light,
    mesh,
    material,
    texture,
    /// The depth in a surface (`Material.depth`).
    depth,
    /// What a `SurfaceWear` puts on one.
    wear,
    /// One over the whole picture, of a PostProcess: `bloom`.
    effect,
    /// One of the project's effect files or of the ready set: `bonfire`.
    effect_file,
    pass,
    /// How many pixels the scene is drawn with (`rendering.resolution`).
    resolution,
    /// Room: the entities and their components, and a kind of thing as a
    /// whole.
    entities,
    memory,
    /// A frame that took much longer than the ones before it.
    hitch,
    /// What else the computer was doing.
    other_programs,
};

/// Whose time (or room) it takes.
pub const Side = enum { cpu, gpu, memory };

pub const Finding = struct {
    kind: Kind,
    side: Side,
    /// What it costs a frame; of a hitch, what that one frame took. 0 for memory.
    ms: f64 = 0,
    /// What it holds. 0 for time.
    bytes: u64 = 0,
    how: How = .timed,
    entity: ?u32 = null,
    /// The script's path, the entity's name, the texture's path, the pass.
    name: []const u8,
    /// What it costs and what it does. One or two sentences.
    what: []const u8,
    /// What to do about it. One sentence.
    next: []const u8,
    /// A script's: where its time goes, once somebody has looked.
    line: ?ScriptLine = null,
};

/// One row of the tables, with the rows under it.
pub const Row = struct {
    name: []const u8,
    /// Null: it was counted, not timed.
    ms: ?f64 = null,
    how: How = .timed,
    note: []const u8 = "",
    rows: []const Row = &.{},
};

pub const Report = struct {
    /// Whether it is fast enough, one sentence.
    verdict: []const u8,
    /// Over the frame budget, and over the memory budget.
    over: bool,
    over_memory: bool,
    /// Fast enough, but for frames a person sees it stop at.
    stutters: bool = false,
    budget_ms: f64,
    /// The dearer of the two sides: a computer works on both at once.
    frame_ms: f64,
    cpu_ms: f64,
    gpu_ms: ?f64,
    worst_ms: f64,
    /// `Facts.others_ms`, where it is enough to be told.
    others_ms: f64 = 0,
    frames: u64,
    stretch: ?Stretch,
    width: u32,
    height: u32,
    /// The size the scene is drawn at. Null: the picture's.
    scene: ?[2]u32 = null,
    memory_bytes: u64,
    memory_budget_bytes: ?u64,
    /// The dearest first: the first one is the culprit.
    findings: []const Finding,
    systems: []const Row,
    passes: []const Row,
    hitches: Hitches = .{},
    /// What to do when it is fast enough: nothing here, and what a slower
    /// computer would need when one thing takes much of the time there is.
    spare: []const u8 = words.nothing_to_do,

    pub fn culprit(self: *const Report) ?*const Finding {
        return if (self.findings.len == 0) null else &self.findings[0];
    }

    /// Whether anything has to be done at all.
    pub fn slow(self: *const Report) bool {
        return self.over or self.over_memory or self.stutters;
    }

    /// The verdict and the culprit: the first thing anyone reads.
    pub fn why(self: *const Report, arena: Allocator) error{OutOfMemory}![]const u8 {
        const first = self.culprit() orelse return self.verdict;
        return std.fmt.allocPrint(arena, "{s} {s}", .{ self.verdict, first.what });
    }

    /// The next step, or why there is none.
    pub fn next(self: *const Report) []const u8 {
        const first = self.culprit() orelse return words.measure_first;
        return if (self.slow()) first.next else self.spare;
    }
};

/// Make the report. Everything in it is `arena`'s, or `facts`' own.
pub fn judge(arena: Allocator, facts: *const Facts) error{OutOfMemory}!Report {
    const cpu_ms = facts.tick_ms + facts.draw_ms;
    const frame_ms = @max(cpu_ms, facts.gpu_ms orelse 0);
    const over = frame_ms > facts.budget_ms;
    const over_memory = if (facts.memory_budget_bytes) |budget| facts.memory_bytes > budget else false;

    var findings: std.ArrayList(Finding) = .empty;
    try addCpu(arena, facts, &findings);
    try addGpu(arena, facts, &findings);
    // Room is a finding only when the game takes too much of it.
    if (over_memory) try addMemory(arena, facts, &findings);

    const order = Order{ .lead = if ((facts.gpu_ms orelse 0) > cpu_ms) .gpu else .cpu, .big_ms = frame_ms * big_share, .room_first = over_memory and !over };
    std.mem.sort(Finding, findings.items, order, Order.before);
    bringForward(findings.items, order.lead, if (order.room_first) 1 else 0);
    // Right after what the graphics card takes longest over: to draw less of
    // that comes before to draw all of it with fewer pixels.
    if (try pixels.finding(arena, facts)) |fewer| {
        const place = for (findings.items, 1..) |*finding, after| {
            if (finding.side == .gpu) break after;
        } else findings.items.len;
        try findings.insert(arena, place, fewer);
    }
    if (over and over_memory) bringForward(findings.items, .memory, 1);

    // Other programs lead when the game would be fast enough without them:
    // then nothing in it is why. A run's times have them left out already.
    const others_ms = if (words.othersMatter(facts.others_ms, cpu_ms)) facts.others_ms else 0;
    const counted = others_ms != 0 and facts.stretch == null;
    const held_up = counted and over and @max(cpu_ms - others_ms, facts.gpu_ms orelse 0) <= facts.budget_ms;
    if (counted) try findings.insert(arena, if (held_up) 0 else @min(1, findings.items.len), .{
        .kind = .other_programs,
        .side = .cpu,
        .ms = others_ms,
        .name = "other programs",
        .what = try words.othersWhat(arena, others_ms, cpu_ms),
        .next = words.others_next,
    });

    // What a game is slow with all the time comes before what it stops at.
    const seen = seenHitches(&facts.hitches, facts.budget_ms);
    const stutters = seen.times != 0 and !over and !over_memory;
    if (seen.worst) |worst| {
        const place = @as(usize, @intFromBool(over)) + @intFromBool(over_memory);
        try findings.insert(arena, @min(place, findings.items.len), .{
            .kind = .hitch,
            .side = worst.side,
            .ms = worst.ms,
            .name = try std.fmt.allocPrint(arena, "frame {d}", .{worst.frame}),
            .what = try history_words.hitchWhat(arena, worst),
            .next = worst.next,
        });
    }

    const worth = worthSaying(findings.items, facts.budget_ms);
    return .{
        .spare = if (worth.len != 0 and worth[0].kind != .other_programs and worth[0].ms >= facts.budget_ms * dear_share) try words.forSlower(arena, worth[0].next) else words.nothing_to_do,
        .verdict = if (frame_ms == 0 and facts.frames == 0)
            words.nothing_measured
        else if (stutters)
            try history_words.stutters(arena, &facts.hitches, seen.times, seen.worst.?)
        else if (held_up)
            try words.heldUp(arena, facts, cpu_ms)
        else
            try words.verdict(arena, facts, cpu_ms, over, over_memory),
        .over = over,
        .over_memory = over_memory,
        .stutters = stutters,
        .hitches = facts.hitches,
        .budget_ms = facts.budget_ms,
        .frame_ms = frame_ms,
        .cpu_ms = cpu_ms,
        .gpu_ms = facts.gpu_ms,
        .worst_ms = facts.worst_ms,
        .others_ms = others_ms,
        .frames = facts.frames,
        .stretch = facts.stretch,
        .width = facts.width,
        .height = facts.height,
        .scene = if (facts.width == 0 or (facts.scene.across == 1 and facts.scene.down == 1)) null else facts.sceneSize(),
        .memory_bytes = facts.memory_bytes,
        .memory_budget_bytes = facts.memory_budget_bytes,
        .findings = worth,
        .systems = try systemRows(arena, facts),
        .passes = try passRows(arena, facts),
    };
}

pub const Seen = struct {
    /// Those the game was behind.
    worst: ?*const Hitch = null,
    times: u64 = 0,
    /// Those of what else the computer did, and the longest.
    held_up: u64 = 0,
    held_up_ms: f64 = 0,
};

/// The hitches a person saw. The first frame after Play is not one: nobody is
/// playing yet. And one that nobody would have seen but for other programs is
/// theirs, whatever the game did in it.
pub fn seenHitches(hitches: *const Hitches, budget_ms: f64) Seen {
    const long_ms = budget_ms * seen_budgets;
    var seen: Seen = .{};
    for (hitches.list) |*hitch| {
        if (hitch.at_start or hitch.ms < long_ms) continue;
        if (!hitch.ours or hitch.ms - hitch.others_ms < long_ms) {
            seen.held_up += 1;
            seen.held_up_ms = @max(seen.held_up_ms, hitch.ms);
            continue;
        }
        seen.times += 1;
        if (seen.worst == null or hitch.ms > seen.worst.?.ms) seen.worst = hitch;
    }
    return seen;
}

/// What comes first. The slower side sets the pace: a script of 4 ms is not
/// why a GPU needs 24, so that side's big costs lead, the dearest first. What
/// is small on it is no more use than the other side's, and goes by cost.
const Order = struct {
    lead: Side,
    big_ms: f64,
    /// The game is fast enough and holds too much.
    room_first: bool,

    fn rank(self: Order, finding: *const Finding) u8 {
        if (finding.side == .memory) return if (self.room_first) 0 else 3;
        return if (finding.side == self.lead and finding.ms >= self.big_ms) 1 else 2;
    }

    fn before(self: Order, left: Finding, right: Finding) bool {
        const left_rank = self.rank(&left);
        const right_rank = self.rank(&right);
        if (left_rank != right_rank) return left_rank < right_rank;
        // Room has its own order already (`memory_report.zig`).
        return left.side != .memory and left.ms > right.ms;
    }
};

/// Put the dearest of `side` at `place`; the others keep their order.
fn bringForward(sorted: []Finding, side: Side, place: usize) void {
    if (place >= sorted.len) return;
    const found = for (sorted[place..], place..) |*finding, index| {
        if (finding.side == side) break index;
    } else return;
    const finding = sorted[found];
    std.mem.copyBackwards(Finding, sorted[place + 1 .. found + 1], sorted[place..found]);
    sorted[place] = finding;
}

/// The sorted findings without the ones too small to read about.
fn worthSaying(sorted: []Finding, budget_ms: f64) []const Finding {
    var kept: usize = 0;
    for (sorted) |finding| {
        if (kept == max_findings) break;
        if (kept > 0 and finding.side != .memory and finding.ms < budget_ms * smallest_share) continue;
        sorted[kept] = finding;
        kept += 1;
    }
    return sorted[0..kept];
}

/// What a finding about a whole system is about.
pub fn kindOf(system: bench.System) Kind {
    return switch (system) {
        .scripts => .script,
        .render => .draw_calls,
        .physics => .physics,
        .behaviours => .behaviours,
        .animation => .animation,
        .particles => .particles,
        .audio => .audio,
        .ui => .ui,
        .crowd => .crowd,
    };
}

fn addCpu(arena: Allocator, facts: *const Facts, findings: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    for (facts.scripts) |*script| try findings.append(arena, .{
        .kind = .script,
        .side = .cpu,
        .ms = script.ms,
        .entity = script.who.entity,
        .name = script.path,
        .what = try words.scriptWhat(arena, script),
        .next = try words.scriptNext(arena, script, facts.stretch != null),
        .line = script.line,
    });
    for (facts.parts) |*part| try findings.append(arena, .{
        .kind = switch (part.kind) {
            .native => .native,
            .fights => .fight,
            .ground => .ground,
            .ripples => .water,
            .cloth => .cloth,
            .texts => .ui,
            .saving => .saving,
            .movers, .navigation, .spinners => .behaviours,
            .effects, .drawn_effects => .effect_file,
            .drawn_particles => .particles,
            .waves => .water,
            .drawn_ground => .ground,
            .drawn_cloth => .cloth,
            .poses => .animation,
            .sprites => .sprites,
            .drawn_crowds => .crowd,
            .decals => .decals,
            .probes => .probe,
            .bounced_light, .air => .effect,
            .loading => .loading,
        },
        .side = .cpu,
        .ms = part.ms,
        .entity = if (part.most()) |who| who.entity else null,
        .name = if (part.name.len != 0) part.name else words.partTitle(part.kind),
        .what = try words.partWhat(arena, part),
        .next = try words.partNext(arena, part),
    });
    for (facts.systems) |*system| switch (system.system) {
        // Drawing has its own number, and scripts are told one by one.
        .render => {},
        .scripts => if (facts.scripts.len == 0) try addSystem(arena, findings, system, system.ms) else try addUnfiled(arena, facts, findings, system.ms),
        else => try addSystem(arena, findings, system, withoutParts(facts, system) + system.draw_ms),
    };
    const draw_ms = drawingAlone(facts);
    if (draw_ms > 0) {
        const apart = manyApart(facts);
        const many = if (apart == null) manyCopies(facts, draw_ms) else null;
        const who: ?*const Named = if (apart) |copies| &copies.who else if (many) |drawn| &drawn.who else null;
        try findings.append(arena, .{
            .kind = .draw_calls,
            .side = .cpu,
            .ms = draw_ms,
            .entity = if (who) |named| named.entity else null,
            .name = if (who) |named| named.name else "drawing",
            .what = try words.drawingWhat(arena, facts, draw_ms, many, apart),
            .next = if (apart) |copies| copies.next else try words.drawingNext(arena, draw_ms, many),
        });
    }
}

fn addSystem(arena: Allocator, findings: *std.ArrayList(Finding), system: *const System, own_ms: f64) error{OutOfMemory}!void {
    const most = system.most();
    try findings.append(arena, .{
        .kind = kindOf(system.system),
        .side = .cpu,
        .ms = own_ms,
        .entity = if (most) |who| who.entity else null,
        .name = if (most) |who| who.name else system.system.name(),
        .what = try words.systemWhat(arena, system, own_ms),
        .next = try words.systemNext(arena, system),
    });
}

/// What the scripts take beside the files that are told: the other files, and
/// what is in no file's own calls.
fn addUnfiled(arena: Allocator, facts: *const Facts, findings: *std.ArrayList(Finding), scripts_ms: f64) error{OutOfMemory}!void {
    const others = &facts.other_scripts;
    if (others.files != 0 and others.ms > 0) try findings.append(arena, .{
        .kind = .script,
        .side = .cpu,
        .ms = others.ms,
        .name = "the other scripts",
        .what = try words.otherScriptsWhat(arena, others),
        .next = words.other_scripts_next,
    });
    const unfiled = unfiledMs(facts, scripts_ms) orelse return;
    try findings.append(arena, .{
        .kind = .script,
        .side = .cpu,
        .ms = unfiled,
        .name = "the scripts",
        .what = try words.unfiledWhat(arena, unfiled, scripts_ms),
        .next = words.unfiled_next,
    });
}

/// Of the scripts' time, what is in no file. Null: too little to tell from
/// the clock's own reading.
fn unfiledMs(facts: *const Facts, scripts_ms: f64) ?f64 {
    var left = scripts_ms - facts.other_scripts.ms;
    for (facts.scripts) |*script| left -= script.ms;
    return if (left >= unfiled_ms and left >= scripts_ms * unfiled_share) left else null;
}

/// A system's time without the parts of it that are told for themselves.
fn withoutParts(facts: *const Facts, system: *const System) f64 {
    var left = system.ms;
    for (facts.parts) |*part| if (part.kind.system() == system.system) {
        left -= part.ms;
    };
    return @max(left, 0);
}

/// Making the picture, without the game's screens.
fn withoutScreens(facts: *const Facts) f64 {
    var left = facts.draw_ms;
    for (facts.systems) |*system| left -= system.draw_ms;
    return @max(left, 0);
}

/// The same without what is timed for itself either: the models, the lights
/// and all that is sent for them.
fn drawingAlone(facts: *const Facts) f64 {
    return @max(withoutScreens(facts) - drawnParts(facts), 0);
}

/// What of making the picture is timed for itself.
pub fn drawnParts(facts: *const Facts) f64 {
    var ms: f64 = 0;
    for (facts.parts) |*part| if (part.kind.system() == .render) {
        ms += part.ms;
    };
    return ms;
}

fn addGpu(arena: Allocator, facts: *const Facts, findings: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    for (facts.lights) |*light| if (light.ms > 0) try findings.append(arena, .{
        .kind = .light,
        .side = .gpu,
        .ms = light.ms,
        .how = light.how,
        .entity = light.who.entity,
        .name = light.who.name,
        .what = try words.lightWhat(arena, light),
        .next = try words.lightNext(arena, light),
    });
    for (facts.drawn) |*drawn| {
        if (drawn.ms <= 0) continue;
        const blamed = blameOf(drawn);
        if (drawn.sort != .model and blamed == .mesh) {
            try findings.append(arena, .{
                .kind = switch (drawn.sort) {
                    .model, .copies, .scattered, .thrown => .mesh,
                    .planet, .terrain => .ground,
                    .water => .water,
                    .cloth => .cloth,
                    .crowd => .crowd,
                },
                .side = .gpu,
                .ms = drawn.ms,
                .how = drawn.how,
                .entity = drawn.who.entity,
                .name = drawn.who.name,
                .what = try words.otherDrawnWhat(arena, drawn),
                .next = try words.otherDrawnNext(arena, drawn, facts.stretch != null),
            });
            continue;
        }
        try findings.append(arena, try drawnFinding(arena, facts, drawn, blamed));
        // Each of the two goes without the other, so each is a cost of its own.
        if (blamed == .depth and drawn.wear_ms * 4 > drawn.ms) try findings.append(arena, try drawnFinding(arena, facts, drawn, .wear));
        if (blamed == .wear and drawn.depth_ms * 4 > drawn.ms) try findings.append(arena, try drawnFinding(arena, facts, drawn, .depth));
    }
    for (facts.emitters) |*emitter| if (emitter.ms > 0) try findings.append(arena, .{
        .kind = .particles,
        .side = .gpu,
        .ms = emitter.ms,
        .how = emitter.how,
        .entity = emitter.who.entity,
        .name = emitter.who.name,
        .what = try words.emitterWhat(arena, emitter),
        .next = try words.emitterNext(arena, emitter),
    });
    for (facts.effect_files) |*file| if (file.ms > 0) try findings.append(arena, .{
        .kind = .effect_file,
        .side = .gpu,
        .ms = file.ms,
        .how = file.how,
        .name = file.name,
        .what = try words.effectFileWhat(arena, file, facts),
        .next = try words.effectFileNext(arena, file),
    });
    for (facts.decals) |*decals| if (decals.ms > 0) try findings.append(arena, .{
        .kind = .decals,
        .side = .gpu,
        .ms = decals.ms,
        .how = decals.how,
        .entity = decals.who.entity,
        .name = decals.who.name,
        .what = try words.decalsWhat(arena, decals, facts.width, facts.height),
        .next = try words.decalsNext(arena, decals),
    });
    if (facts.undrawn_ms > 0 and ownsScene(facts)) try findings.append(arena, .{
        .kind = .pass,
        .side = .gpu,
        .ms = facts.undrawn_ms,
        .how = .share,
        .name = "main",
        .what = try words.undrawnWhat(arena, facts.undrawn_ms),
        .next = words.undrawnNext(facts.stretch != null),
    });
    // The passes that are nobody's yet: an effect with all of its passes
    // together, and any other by its own name.
    for (&words.effects) |*effect| {
        var ms: f64 = 0;
        for (facts.passes) |*pass| if (effect.drew(pass.name, facts.passes)) {
            ms += pass.ms;
        };
        if (ms == 0) continue;
        const on = if (effect.of_clouds) &facts.clouds else if (effect.of_weather) &facts.weather else if (effect.of_post_process) &facts.post_process else &facts.environment;
        try findings.append(arena, .{
            .kind = .effect,
            .side = .gpu,
            .ms = ms,
            .entity = on.entity,
            .name = effect.name,
            .what = try words.effectWhat(arena, effect, ms, on),
            .next = try words.effectNext(arena, effect, on),
        });
    }
    // The effects' files have a pass for every step of their work.
    var effects: Pass = .{ .name = "effects", .ms = 0 };
    for (facts.passes) |*pass| {
        if (ownedByOthers(facts, pass.name)) continue;
        if (words.workOf(pass.name) == .effect_files) effects.ms += pass.ms else try addPass(arena, facts, findings, pass);
    }
    if (effects.ms > 0) try addPass(arena, facts, findings, &effects);
}

fn addPass(arena: Allocator, facts: *const Facts, findings: *std.ArrayList(Finding), pass: *const Pass) error{OutOfMemory}!void {
    const under = std.mem.eql(u8, pass.name, words.under_decals);
    try findings.append(arena, .{
        .kind = if (under) .decals else .pass,
        .side = .gpu,
        .ms = pass.ms,
        .name = pass.name,
        .what = try words.passWhat(arena, pass, facts),
        .next = if (under) try words.underDecalsNext(arena, facts.decals) else try words.passNext(arena, pass.name, facts.passes),
    });
}

/// Who holds the room, as the memory's own report has it; where nobody
/// looked, or nothing is large by itself, the kind that holds the most.
fn addMemory(arena: Allocator, facts: *const Facts, findings: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    for (facts.held) |*held| try findings.append(arena, .{
        .kind = switch (held.kind) {
            .textures => .texture,
            .models => .mesh,
            .sounds => .audio,
            .scripts => .script,
            .physics => .physics,
            .entities => .entities,
            .picture, .engine => .memory,
        },
        .side = .memory,
        .bytes = held.room.total(),
        .entity = held.entity,
        .name = held.name,
        .what = held.what,
        .next = held.next,
    });
    if (facts.held.len != 0) return;
    const usage = facts.memory orelse return;
    const most = usage.largest();
    try findings.append(arena, .{
        .kind = .memory,
        .side = .memory,
        .bytes = usage.of(most),
        .name = most.label(),
        .what = try words.mostRoomWhat(arena, most, usage.of(most)),
        .next = words.most_room_next,
    });
}

/// One thing that is drawn, and what of it is `blamed`.
fn drawnFinding(arena: Allocator, facts: *const Facts, drawn: *const Drawn, blamed: Kind) error{OutOfMemory}!Finding {
    const texture: ?*const Texture = if (blamed == .texture) textureNamed(facts.textures, drawn.texture) else null;
    return .{
        .kind = blamed,
        .side = .gpu,
        .ms = switch (blamed) {
            .depth => drawn.depth_ms,
            .wear => drawn.wear_ms,
            .texture => drawn.texture_ms,
            .material => drawn.material_ms,
            else => drawn.ms,
        },
        .how = if (blamed == .mesh) drawn.how else .without,
        .entity = drawn.who.entity,
        .name = if (blamed == .texture) drawn.texture else drawn.who.name,
        .what = try words.drawnWhat(arena, drawn, blamed, texture),
        .next = try words.drawnNext(arena, drawn, blamed, texture, facts.stretch != null),
    };
}

/// What a model's cost is down to: the depth in its surface and the wear on it,
/// then its texture, when most of the time goes away without that; its material
/// when most of it does with a plain one; else the model.
fn blameOf(drawn: *const Drawn) Kind {
    if ((drawn.depth_ms + drawn.wear_ms) * 2 > drawn.ms) return if (drawn.depth_ms >= drawn.wear_ms) .depth else .wear;
    if (drawn.texture.len != 0 and drawn.texture_ms * 2 > drawn.ms) return .texture;
    // A plain one has no depth either, so where that is most of it, say so.
    if (drawn.material_ms * 2 > drawn.ms) return if (drawn.depth_ms * 2 > drawn.material_ms) .depth else .material;
    return .mesh;
}

fn textureNamed(textures: []const Texture, path: []const u8) ?*const Texture {
    for (textures) |*texture| if (std.mem.eql(u8, texture.path, path)) return texture;
    return null;
}

/// Whether anything of the scene answers for the passes it is drawn in.
fn ownsScene(facts: *const Facts) bool {
    for (facts.drawn) |*drawn| if (drawn.ms > 0) return true;
    return false;
}

/// Whether a light, a model, an emitter, an effect file, a decal or an effect
/// over the whole picture already answers for a pass.
fn ownedByOthers(facts: *const Facts, name: []const u8) bool {
    for (&words.effects) |*effect| if (effect.drew(name, facts.passes)) return true;
    if (std.mem.eql(u8, name, words.lamp_shadows_pass)) return false;
    return switch (words.workOf(name)) {
        .shadows => for (facts.lights) |*light| {
            if (light.ms > 0 and light.shadow_pictures != 0) break true;
        } else false,
        .models => ownsScene(facts),
        .particles => for (facts.emitters) |*emitter| {
            if (emitter.ms > 0) break true;
        } else false,
        .effect_files => for (facts.effect_files) |*file| {
            if (file.ms > 0) break true;
        } else false,
        .decals => for (facts.decals) |*decals| {
            if (decals.ms > 0) break true;
        } else false,
        .other => false,
    };
}

/// The scatter with the most copies that are drawn one by one, when they are
/// many.
fn manyApart(facts: *const Facts) ?*const Apart {
    if (facts.apart.len == 0 or facts.apart[0].who.copies < 1000) return null;
    return &facts.apart[0];
}

/// The model whose copies the CPU is busy with. Null: they are too few, and
/// the draws are, to be what takes so long; then nobody is named for it.
fn manyCopies(facts: *const Facts, draw_ms: f64) ?*const Drawn {
    var most: ?*const Drawn = null;
    for (facts.drawn) |*group| {
        if (group.sort == .model and (most == null or group.who.copies > most.?.who.copies)) most = group;
    }
    const found = most orelse return null;
    if (found.who.copies < 2) return null;
    // Every picture of a shadow that is drawn draws the scene once more; a kept
    // one that nothing changed in is not among them. What a draw and a
    // copy take is an estimate, on the high side.
    var pictures: u32 = 1;
    for (facts.lights) |*light| pictures +|= light.shadow_pictures;
    const likely_ms = @as(f64, @floatFromInt(facts.draw_calls)) * @as(f64, @floatFromInt(pictures)) * 0.02 +
        @as(f64, @floatFromInt(found.who.copies)) * 0.001;
    return if (likely_ms >= draw_ms / 2) found else null;
}

fn systemRows(arena: Allocator, facts: *const Facts) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (facts.systems) |*system| {
        const ms = system.ms + system.draw_ms;
        if (system.system == .render or ms <= 0) continue;
        var under: std.ArrayList(Row) = .empty;
        if (system.system == .scripts) {
            const sorted = try arena.dupe(Script, facts.scripts);
            std.mem.sort(Script, sorted, {}, scriptDearer);
            var left = facts.other_scripts;
            for (sorted, 0..) |*script, index| {
                if (index >= max_rows) {
                    left.files += 1;
                    left.ms += script.ms;
                    continue;
                }
                try under.append(arena, .{
                    .name = script.path,
                    .ms = script.ms,
                    .note = try words.scriptNote(arena, script),
                });
            }
            if (left.files != 0) try under.append(arena, .{ .name = try words.moreFiles(arena, left.files), .ms = left.ms });
            if (sorted.len != 0) if (unfiledMs(facts, system.ms)) |unfiled| try under.append(arena, .{ .name = words.unfiled_row, .ms = unfiled });
        } else {
            try addPartRows(arena, facts, system.system, &under);
            for (system.named[0..@min(system.named.len, max_rows)]) |*named| try under.append(arena, .{
                .name = named.name,
                .note = try words.countNote(arena, system.system, named.copies),
            });
        }
        try rows.append(arena, .{
            .name = system.system.name(),
            .ms = ms,
            .note = try words.systemNote(arena, system),
            .rows = under.items,
        });
    }
    const draw_ms = withoutScreens(facts);
    if (draw_ms > 0) {
        var under: std.ArrayList(Row) = .empty;
        try addPartRows(arena, facts, .render, &under);
        try rows.append(arena, .{
            .name = "drawing",
            .ms = draw_ms,
            .note = if (facts.draw_calls == 0) "" else try words.drawsNote(arena, facts.draw_calls),
            .rows = under.items,
        });
    }
    std.mem.sort(Row, rows.items, {}, rowDearer);
    return rows.items;
}

/// The parts of `system` that are timed for themselves, the dearest first.
fn addPartRows(arena: Allocator, facts: *const Facts, system: bench.System, under: *std.ArrayList(Row)) error{OutOfMemory}!void {
    for (facts.parts) |*part| {
        if (part.kind.system() != system or part.ms <= 0) continue;
        try under.append(arena, .{ .name = try words.partRow(arena, part), .ms = part.ms, .note = try words.partNote(arena, part) });
    }
    std.mem.sort(Row, under.items, {}, rowDearer);
    under.shrinkRetainingCapacity(@min(under.items.len, max_rows));
}

fn passRows(arena: Allocator, facts: *const Facts) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    // The rows of a kind of work go under the dearest pass that does it.
    var told: std.EnumSet(words.Work) = .empty;
    const sorted = try arena.dupe(Pass, facts.passes);
    std.mem.sort(Pass, sorted, {}, passDearer);
    for (sorted) |*pass| {
        const work = words.workOf(pass.name);
        const under: []const Row = if (work == .other or told.contains(work)) &.{} else switch (work) {
            .shadows => try lightRows(arena, facts.lights),
            .models => try drawnRows(arena, facts),
            .particles => try emitterRows(arena, facts.emitters),
            .effect_files => try effectFileRows(arena, facts.effect_files),
            .decals => try decalRows(arena, facts.decals),
            .other => unreachable,
        };
        told.insert(work);
        try rows.append(arena, .{
            .name = pass.name,
            .ms = pass.ms,
            .note = try words.passNote(arena, pass, facts),
            .rows = under,
        });
    }
    return rows.items;
}

fn lightRows(arena: Allocator, lights: []const Light) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (lights) |*light| try rows.append(arena, .{
        .name = try words.whoShort(arena, &light.who),
        .ms = if (light.ms > 0) light.ms else null,
        .how = light.how,
        .note = try words.lightNote(arena, light),
    });
    return topRows(rows.items);
}

fn drawnRows(arena: Allocator, facts: *const Facts) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (facts.drawn) |*group| try rows.append(arena, .{
        .name = try words.whoShort(arena, &group.who),
        .ms = if (group.ms > 0) group.ms else null,
        .how = group.how,
        .note = try words.drawnNote(arena, group),
    });
    if (facts.undrawn_ms > 0 and ownsScene(facts)) try rows.append(arena, .{ .name = words.undrawn_row, .ms = facts.undrawn_ms, .how = .share });
    return topRows(rows.items);
}

fn emitterRows(arena: Allocator, emitters: []const Emitter) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (emitters) |*emitter| try rows.append(arena, .{
        .name = try words.whoShort(arena, &emitter.who),
        .ms = if (emitter.ms > 0) emitter.ms else null,
        .how = emitter.how,
        .note = try words.countNote(arena, .particles, emitter.alive),
    });
    return topRows(rows.items);
}

fn effectFileRows(arena: Allocator, files: []const EffectFile) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (files) |*file| try rows.append(arena, .{
        .name = try words.whoShort(arena, &.{ .name = file.name, .copies = file.copies }),
        .ms = if (file.ms > 0) file.ms else null,
        .how = file.how,
    });
    return topRows(rows.items);
}

fn decalRows(arena: Allocator, all: []const Decals) error{OutOfMemory}![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    for (all) |*decals| try rows.append(arena, .{
        .name = try words.whoShort(arena, &decals.who),
        .ms = if (decals.ms > 0) decals.ms else null,
        .how = decals.how,
        .note = try words.decalsNote(arena, decals),
    });
    return topRows(rows.items);
}

fn topRows(rows: []Row) []const Row {
    std.mem.sort(Row, rows, {}, rowDearer);
    return rows[0..@min(rows.len, max_rows)];
}

fn rowDearer(_: void, left: Row, right: Row) bool {
    return (left.ms orelse 0) > (right.ms orelse 0);
}

fn passDearer(_: void, left: Pass, right: Pass) bool {
    return left.ms > right.ms;
}

fn scriptDearer(_: void, left: Script, right: Script) bool {
    return left.ms > right.ms;
}

/// The part of a name that copies share: "Lamp" of "Lamp 12", "crate" of
/// "crate_03" and "Tree" of "Tree (4)". The whole name when nothing is left.
pub fn stemOf(name: []const u8) []const u8 {
    const stem = std.mem.trimEnd(u8, name, "0123456789 _-.#()");
    return if (stem.len == 0) name else stem;
}

test {
    _ = words;
    _ = pixels;
    _ = writers;
    _ = opened_frame;
    _ = history_words;
    _ = @import("frame_report_tests.zig");
    _ = @import("frame_report_surface_tests.zig");
    _ = @import("advice_names_tests.zig");
}

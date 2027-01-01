//! **The lit pipelines of a card whose driver compiles slowly**
//! (docs/RENDERING.md → "Spikes"). On Direct3D 12 one pipeline of `pbr.wgsl`
//! takes one to six seconds of a processor, so making all 48 of them before the
//! first frame (`ForwardPipeline.warmUp`) keeps a game's window empty for half a
//! minute. There (`ForwardPipeline.sparing`) a frame has made the ones that it
//! draws with, all of them together, and waits for them: nothing is drawn
//! without. All others are made behind the frames of a live window, what is most
//! likely asked for next before what nobody names.
//!
//! What a frame asks for while a worker makes it, it waits for; what no worker
//! has begun, it makes itself. A picture that is read back, a test and a
//! measurement have made what they draw with and nothing else.
const std = @import("std");
const wgpu = @import("wgpu");
const loading = @import("../assets/loader.zig");
const jobs = @import("../util/jobs.zig");
const named_looks = @import("../project/named_looks.zig");
const custom_ahead = @import("custom_ahead.zig");
const water_ahead = @import("water_ahead.zig");
const forward = @import("forward_pipeline.zig");
const meanwhile = @import("meanwhile.zig");
const pipeline_share = @import("pipeline_share.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const height_ground = @import("height_ground.zig");

const ForwardPipeline = forward.ForwardPipeline;
const LitVariant = forward.LitVariant;

/// A page compiles in the browser, which has compilers of its own and gives a
/// game no threads: nothing of this is in one.
pub const possible = loading.available;

/// Some of the lit pipelines, by the place of each in `LitPipelines.table`.
pub const Set = std.StaticBitSet(1 << @bitSizeOf(LitVariant));

/// All that one lit pipeline is made from, on whatever thread.
pub const Recipe = struct {
    base: forward.PipelineBase,
    /// Null: the thread that makes the pipeline parses one of its own.
    module: wgpu.WGPUShaderModule,
    variant: LitVariant,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        if (self.module != null) return self.base.createLit(self.module, self.variant);
        const module = forward.createLitModule(self.base.device, self.base.suns(self.variant), self.variant.skinned);
        defer pipeline_share.releaseShaderModule(module);
        return self.base.createLit(module, self.variant);
    }
};

/// What is to be made behind the frames.
pub const Plan = struct {
    /// What the scene may be drawn with next.
    expected: Set = .empty,
    /// What the 3D models on the game's screens are drawn with, whatever the scene.
    models: Set = .empty,
    /// What a worker has in hand.
    making: Set = .empty,
    /// In whose place a hard sun's drew under a soft one (`standIn`).
    stood_for: Set = .empty,
    /// A host has warmed up: the rest of what it may ask for is made too.
    all: bool = false,
    /// But not before the light that a window waits for (`light_behind.zig`), with which that is another.
    waits: bool = false,
    /// For how many frames the workers have had nothing else to do than a hard sun's lean pipelines (`quiet_frames`).
    quiet: u32 = 0,
    look: ?*Look = null,

    /// After the workers have ended.
    pub fn deinit(self: *Plan) void {
        if (self.look) |look| look.destroy();
        self.* = .{};
    }

    /// How much of what the workers have in hand is the look at the project's files. It is short, so it takes the
    /// place of nothing that is made ahead.
    fn looking(self: *const Plan) usize {
        const look = self.look orelse return 0;
        return @intFromBool(!look.job.isIdle());
    }

    /// Which of those that are not there is made next, or null: all are.
    pub fn next(self: *const Plan, lit: *const forward.LitPipelines, weathered: forward.Weathering, probes: bool, soft_sun: bool, hdr: bool) ?LitVariant {
        var search = Search{ .plan = self, .lit = lit, .hdr = hdr };
        var expected = self.expected.iterator(.{});
        while (expected.next()) |place| {
            const variant = variantAt(place);
            if (variant.suits(weathered, probes, soft_sun)) search.weigh(variant, 0);
        }
        // A screen has no weather, no light probes and a hard sun, whatever the scene behind it has.
        var models = self.models.iterator(.{});
        while (models.next()) |place| search.weigh(variantAt(place), 0);
        if (!self.all or self.waits or search.best != null) return search.best;
        var buffer: [forward.most_warmed]LitVariant = undefined;
        for (forward.warmedVariants(weathered, probes, soft_sun, &buffer)) |variant| {
            const named = if (self.look) |look| look.names(variant) else true;
            search.weigh(variant, if (named) 1 else 2);
        }
        return search.best;
    }
};

const Search = struct {
    plan: *const Plan,
    lit: *const forward.LitPipelines,
    hdr: bool,
    best: ?LitVariant = null,
    rank: u32 = std.math.maxInt(u32),

    /// A lower `group` goes first; in one, the kind of picture that is shown
    /// now, and what is asked of a surface the least.
    fn weigh(self: *Search, variant: LitVariant, group: u32) void {
        if (self.lit.get(variant) != null or self.plan.making.isSet(placeOf(variant))) return;
        var asks = variant;
        asks.hdr = false;
        asks.weather = .none;
        const rank = group * 1000 + @as(u32, if (variant.hdr == self.hdr) 0 else 100) + @popCount(placeOf(asks));
        if (rank >= self.rank) return;
        self.rank = rank;
        self.best = variant;
    }
};

/// A look at the project's files (`project/named_looks.zig`), by a worker.
pub const Look = struct {
    job: loading.Job = .{ .run = run },
    allocator: std.mem.Allocator,
    root: []u8,
    looks: named_looks.Looks = .{},

    pub fn create(allocator: std.mem.Allocator, root: []const u8) error{OutOfMemory}!*Look {
        const self = try allocator.create(Look);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .root = try allocator.dupe(u8, root) };
        return self;
    }

    fn destroy(self: *Look) void {
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    pub fn run(job: *loading.Job, io: std.Io) void {
        const self: *Look = @fieldParentPtr("job", job);
        self.looks = named_looks.read(self.allocator, io, self.root);
    }

    /// Whether something in the project can be drawn through `variant`. While
    /// nobody has looked, everything can.
    fn names(self: *const Look, variant: LitVariant) bool {
        // The frame's thread has it back (`Builder.begin`).
        if (!self.job.isIdle()) return true;
        const looks = &self.looks;
        return (!variant.toon or looks.toon) and
            (!variant.translucent or looks.translucent) and
            (!variant.double_sided or looks.double_sided) and
            (!variant.skinned or looks.skinned) and
            (if (variant.hdr) looks.graded else looks.plain);
    }
};

pub fn placeOf(variant: LitVariant) @typeInfo(LitVariant).@"struct".backing_integer.? {
    return @bitCast(variant);
}

/// `placeOf` the other way round.
pub fn variantAt(place: usize) LitVariant {
    return @bitCast(@as(@typeInfo(LitVariant).@"struct".backing_integer.?, @intCast(place)));
}

/// `variant` is what a draw asks for, and the one for the other kind of sun draws until it is there.
pub fn standIn(owner: *ForwardPipeline, variant: LitVariant) void {
    expect(owner, variant);
    if (variant.soft_sun) owner.ahead.stood_for.set(placeOf(variant));
}

/// Whether a hard sun's still draws in the place of one that this scene asks for.
pub fn standsFor(owner: *const ForwardPipeline) bool {
    var places = owner.ahead.stood_for.iterator(.{});
    while (places.next()) |place| {
        const variant = variantAt(place);
        if (owner.lit.get(variant) == null and variant.suits(owner.weathered, owner.probes, true)) return true;
    }
    return false;
}

/// Say that the scene may be drawn through `variant` soon.
pub fn expect(owner: *ForwardPipeline, variant: LitVariant) void {
    if (owner.lit.get(variant) == null) owner.ahead.expected.set(placeOf(variant));
}

/// The game's screens show 3D models: a second renderer on the same device draws
/// those (`gpu/model_views.zig`), one that never warms up, and finds here what it
/// asks for (`pipeline_share.zig`).
pub fn expectModels(owner: *ForwardPipeline) void {
    for ([_]bool{ false, true }) |skinned| for ([_]bool{ false, true }) |double_sided| {
        owner.ahead.models.set(placeOf(.{ .toon = true, .skinned = skinned, .double_sided = double_sided }));
    };
}

/// `ForwardPipeline.ensureVariantsFor` on such a card: only what `draws` go
/// through, and what each may need next is expected.
pub fn ensureFor(owner: *ForwardPipeline, draws: []const forward.DrawCommand, hdr: bool) void {
    layered_pipeline.LayeredPipelines.prepare(owner, draws, hdr);
    surface_pipeline.SurfacePipelines.prepare(owner, draws, hdr);
    height_ground.GroundPipelines.prepare(owner, draws, hdr);
    if (hdr) owner.ensureHdrSky();
    var asked: Set = .empty;
    for (draws) |draw| {
        if (draw.indirect != null) continue;
        if (draw.custom) |custom| {
            owner.ensureCustom(custom, hdr);
            if (custom.kinds[@intFromBool(hdr)] != null) continue;
        } else if (owner.ownPipelineFor(draw, hdr) != null) continue;
        const variant = owner.litVariant(draw, hdr);
        if (owner.standsIn(variant)) {
            standIn(owner, variant);
        } else if (owner.lit.get(variant) == null) {
            // Its own is being made and nothing is there that could stand in:
            // one wait, not two.
            if (draw.custom == null and surface_pipeline.SurfacePipelines.require(owner, draw, hdr)) continue;
            asked.set(placeOf(variant));
        }
        // A wall that starts to fade changes pipelines in that frame.
        var twin = variant;
        twin.holes = true;
        expect(owner, twin);
    }
    make(owner, &asked);
}

/// Have every one of `asked` there when this returns.
pub fn make(owner: *ForwardPipeline, asked: *const Set) void {
    makeWith(owner, asked, &.{}, &.{});
}

/// `make`, and with them some of a game's own shaders and the scene's water: all
/// together, on several threads, as one wait of the frame.
pub fn makeWith(owner: *ForwardPipeline, asked: *const Set, shaders: []custom_ahead.Making, waters: []water_ahead.Making) void {
    if (comptime !possible) return;
    var batch = Batch{ .owner = owner, .shaders = shaders, .waters = waters };
    var places = asked.iterator(.{});
    while (places.next()) |place| {
        const variant = variantAt(place);
        if (owner.lit.get(variant) != null or owner.ahead.making.isSet(place)) continue;
        // The threads only read it.
        batch.modules[batch.count] = owner.litModule(variant);
        batch.variants[batch.count] = variant;
        batch.count += 1;
    }
    batch.make();
    for (batch.variants[0..batch.count], batch.made[0..batch.count]) |variant, made| {
        owner.lit.put(variant, made);
        owner.ahead.expected.unset(placeOf(variant));
    }
    // What a worker has begun is as good as made; what none has, is made here.
    places = asked.iterator(.{});
    while (places.next()) |place| if (owner.ahead.making.isSet(place)) {
        owner.builder.waitAhead(variantAt(place));
        takeOver(owner);
    };
}

/// What one frame waits for, made by several threads.
const Batch = struct {
    owner: *ForwardPipeline,
    shaders: []custom_ahead.Making,
    waters: []water_ahead.Making,
    modules: [Set.bit_length]wgpu.WGPUShaderModule = undefined,
    variants: [Set.bit_length]LitVariant = undefined,
    made: [Set.bit_length]wgpu.WGPURenderPipeline = undefined,
    count: usize = 0,
    next: std.atomic.Value(usize) = .init(0),

    /// What takes the longest is begun first: water, then a game's own, each of
    /// which holds the whole lit shader and more.
    fn total(self: *const Batch) usize {
        return self.waters.len + self.shaders.len + self.count;
    }

    fn make(self: *Batch) void {
        const all = self.total();
        if (all == 0) return;
        const waited: pipeline_share.Wait = .begin();
        defer waited.end();
        self.owner.builder.waited_for += all;
        meanwhile.apart(self);
    }

    pub fn run(self: *Batch) void {
        const all = self.total();
        var helpers: [jobs.max_threads - 1]std.Thread = undefined;
        var helping: usize = 0;
        // This thread works too, so a machine that has none to spare is only
        // slower.
        while (helping + 1 < @min(all, jobs.defaultThreadCount())) : (helping += 1) {
            helpers[helping] = std.Thread.spawn(.{}, help, .{self}) catch break;
        }
        self.help();
        for (helpers[0..helping]) |helper| helper.join();
    }

    fn help(self: *Batch) void {
        // `make` counts them, and the wait for all of them once.
        const ordered = pipeline_share.ordered;
        pipeline_share.ordered = true;
        defer pipeline_share.ordered = ordered;
        while (true) {
            var index = self.next.fetchAdd(1, .monotonic);
            if (index < self.waters.len) {
                self.waters[index].make();
                continue;
            }
            index -= self.waters.len;
            if (index < self.shaders.len) {
                self.shaders[index].make();
                continue;
            }
            index -= self.shaders.len;
            if (index >= self.count) return;
            const variant = self.variants[index];
            self.made[index] = self.owner.base().createLit(self.modules[index], variant);
        }
    }
};

/// Take over what the workers have made.
fn takeOver(owner: *ForwardPipeline) void {
    while (owner.builder.takeAhead()) |made| {
        owner.lit.put(made.variant, made.pipeline);
        owner.ahead.making.unset(placeOf(made.variant));
        owner.ahead.expected.unset(placeOf(made.variant));
    }
}

/// A frame begins: it has what was made behind the frames before.
pub fn begin(owner: *ForwardPipeline) void {
    if (comptime !possible) return;
    takeOver(owner);
}

/// How many of `crew` workers make what no frame has asked for: never all of
/// them, so what one does ask for (a surface with depth, a lit decal) finds one
/// free.
pub fn mostAhead(crew: usize) usize {
    return @max(1, crew -| 1);
}

/// How many frames the workers have nothing else to do before a hard sun's lean pipelines are begun (`LitVariant.lean`): what a scene
/// brings in its first moments, its fog, its water, its light, has them to itself.
pub const quiet_frames = 30;

/// The fewest workers with which one is free.
pub const least_crew = 2;

/// A frame is drawn, and all that it needed is made. In a window that is `live`
/// the workers are given what is made behind the frames: all that is not there where
/// the driver compiles slowly, and elsewhere what another pipeline stands in for
/// (`ForwardPipeline.standsIn`) and a hard sun's lean ones. Not before: a frame that
/// has something to make has the processors to itself but for what is in hand.
pub fn end(owner: *ForwardPipeline, live: bool, root: []const u8) void {
    if (comptime !possible) return;
    const builder = &owner.builder;
    // What is kept back is there wherever another pipeline stands in, however fast the driver is.
    if (!owner.sparing and owner.ahead.expected.count() == 0 and !builder.keepsBack()) return;
    const plan = &owner.ahead;
    plan.quiet = if (plan.waits or builder.busy() or builder.inHand() > builder.ahead) 0 else plan.quiet +| 1;
    if (!live or !builder.beside or builder.busy()) return;
    // No threads for a renderer that expects nothing.
    if (!plan.all and plan.expected.count() == 0 and !builder.keepsBack()) return;
    const most = mostAhead(builder.crew());
    builder.handOut(most + plan.looking());
    if (plan.all and plan.look == null) if (Look.create(builder.allocator.?, root)) |look| {
        if (builder.lend(&look.job)) plan.look = look else look.destroy();
    } else |_| {};
    // The lean ones no picture lacks: one at a time, and not while anything else is made or on its way.
    const room: usize = if (owner.soft_sun or !owner.hasLean()) most + plan.looking() else if (plan.quiet < quiet_frames) 0 else 1;
    while (builder.inHand() < room) {
        const variant = plan.next(&owner.lit, owner.weathered, owner.probes, owner.soft_sun, owner.picture_hdr) orelse return;
        if (!builder.sendAhead(.{ .base = owner.base(), .module = owner.lit.modules.place(owner.base().suns(variant), variant.skinned).*, .variant = variant })) return;
        plan.making.set(placeOf(variant));
    }
}

/// Between two measured pictures: have all that the frames before expect. A run
/// that is measured does in no time what a game takes seconds for, in which it
/// would have been made.
pub fn catchUp(owner: *ForwardPipeline) void {
    if (comptime !possible) return;
    if (!owner.sparing and !owner.hasLean()) return;
    const waited_for = owner.builder.waited_for;
    defer owner.builder.waited_for = waited_for;
    var expected = owner.ahead.expected;
    var places = owner.ahead.expected.iterator(.{});
    while (places.next()) |place| if (!variantAt(place).suits(owner.weathered, owner.probes, owner.soft_sun)) expected.unset(place);
    if (expected.count() > 0) make(owner, &expected);
}

test {
    _ = @import("lit_ahead_tests.zig");
}

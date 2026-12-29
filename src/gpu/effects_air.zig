//! **Smoke and fire that flow in the world** (docs/EFFECTS.md -> "Smoke and
//! fire"): the few boxes of air that are live at once. The nearest effects
//! that ask for one have it, one box a `fluids` part; whoever comes too late,
//! is too small in the picture or was not seen for a while shows the emitter
//! its part names in `instead`, and hands over to the box once that has caught
//! up.
//!
//! A box stands upright where its effect is and turns with it. The air in it
//! stays where it is in the world: a torch that is carried leaves its smoke
//! behind. `effects_fluid.zig` moves the air, `effects_air_light.wgsl` finds
//! the world's light in it once a picture, `effects_air.wgsl` draws it.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const buffers = @import("effects_buffers.zig");
const effects_draw = @import("effects_draw.zig");
const effects_fluid = @import("effects_fluid.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const budget = @import("../effects/budget.zig");
const curve_mod = @import("../effects/curve.zig");
const definition_mod = @import("../effects/definition.zig");
const flow_mod = @import("../effects/flow.zig");
const Instance = @import("../effects/instance.zig").Instance;
const params = @import("../effects/params.zig");
const parts = @import("../effects/parts.zig");

const Growing = buffers.Growing;
const Flow = flow_mod.Flow;
const Moment = parts.Moment;
const Look = effects_draw.Look;

const box_source = @embedFile("../shaders/effects_air_box.wgsl");
pub const heat_source = @embedFile("../shaders/effects_air_heat.wgsl");
pub const light_source = effects_draw.world_light_source ++ box_source ++ @embedFile("../shaders/effects_air_light.wgsl");
pub const draw_source = effects_draw.veil_source ++ @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_depth.wgsl") ++ box_source ++ @embedFile("../shaders/effects_air.wgsl");

/// Boxes that are live at once, and the cells of all of them together.
pub const most_boxes = 4;
pub const most_live_cells = flow_mod.most_cells;

/// Boxes that were sent away lately and are remembered as such.
const most_sent = 8;

/// Pictures a box waits for whoever had it before another may take it.
const kept_pictures = 40;
/// How high a box has to be to be worth its cells, as a share of the picture,
/// and how small one that is live already may become.
const least_high = 0.06;
const least_live_high = 0.045;
/// A fire that comes into sight burned before: seconds it is run for first.
const run_in = 2.4;
/// Further behind than this, what goes on for good jumps ahead. Anything else
/// catches up: what a blast looks like depends on how it began.
const most_behind = 0.3;
/// What is younger than this is shown from its first smoke on.
const just_begun = 0.1;
/// Seconds the box takes to replace its stand-in.
const hand_over = 0.3;
/// Steps a second, and those of a box that waits for its turn or catches up.
const usual_rate = 60;
const slow_rate = 30;
/// Less time than this has not gone by.
const shortest_step = 1.0 / 240.0;
/// Air that is further behind than this once a picture is drawn is not where
/// it should be.
const in_step = 2.5 / 60.0;
/// Cells one picture steps before the boxes past the nearest take turns.
pub const usual_before_turns = 700_000;

/// Steps through a box a line of sight takes at most.
const most_strides = 64;

/// `AirBox` of effects_air_box.wgsl.
const BoxData = extern struct {
    place: [4]f32,
    turn: [4]f32,
    size: [4]f32,
    cells: [4]f32,
    color: [4]f32,
    look: [4]f32,
    rect: [4]f32,
    more: [4]f32,
    flame: [curve_mod.table_size][4]f32,
};

comptime {
    std.debug.assert(@sizeOf(BoxData) == (8 + 32) * 16);
}

/// `Heat` of effects_air_heat.wgsl, behind the most it was.
const HeatData = extern struct { stops: f32, unused: [2]u32 = .{ 0, 0 }, cells: [3]f32, keeps: f32 };
const heat_bytes = 4 + @sizeOf(HeatData);

/// `effect` is its `seen_as`.
const Key = struct { system: u64, effect: u64, part: u8 };

/// A box and whose it is.
const Kept = struct {
    key: Key,
    air: effects_fluid.Air,
    data: Growing = .{ .label = "effects air box", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(BoxData) },
    /// The most fire a look through it saw, then a `HeatData`.
    heat: Growing = .{ .label = "effects air heat", .least = heat_bytes },
    /// Where it stood after its last step.
    place: [3]f32 = .{ 0, 0, 0 },
    yaw: f32 = 0,
    /// The turn of the time line it plays; null before its first step.
    pass: ?u32 = null,
    /// How much of its stand-in it has replaced.
    share: f32 = 0,
    /// What the last picture showed of its clock, and how many seconds behind
    /// that its air stayed.
    now: f32 = 0,
    behind: f32 = 0,
    /// There is room for it. Without, it runs only to have what it takes
    /// measured once more, and nobody sees it (`Airs.trial`).
    seated: bool = false,
    /// The picture it was last asked for in.
    asked: u64,

    fn deinit(self: *Kept) void {
        self.air.deinit();
        self.data.deinit();
        self.heat.deinit();
    }

    pub fn cellCount(self: *const Kept) usize {
        return @as(usize, self.air.cells[0]) * self.air.cells[1] * self.air.cells[2];
    }

    /// Nobody sees it yet: its air is not where it should be, or there is no
    /// room for it.
    pub fn catchesUp(self: *const Kept) bool {
        return self.share <= 0 and (self.behind > in_step or !self.seated);
    }
};

/// The clock of a fluid part.
pub const Clock = struct {
    /// Seconds since its box appeared, on the turn of the time line `pass`.
    now: f32,
    pass: u32,
    /// How much of it is left, 0..1: it thins out before it goes.
    left: f32,
    /// It goes on for as long as the effect does.
    lasting: bool,
    /// When its pours were told to stop, on the same clock.
    stopped: f32,

    /// Of `part` at `moment`; null when it is not there.
    pub fn of(moment: *const Moment, part: *const definition_mod.Fluid) ?Clock {
        const definition = moment.instance.definition();
        const since = moment.time - part.at;
        if (since < 0) return null;
        const stopped = if (moment.instance.stopped) |step| @as(f32, @floatFromInt(step)) * params.step_seconds - part.at else std.math.inf(f32);
        var out: Clock = .{ .now = since, .pass = 0, .left = 1, .lasting = definition.loop and part.lasts <= 0, .stopped = stopped };
        if (out.lasting) {
            if (stopped < 0) return null;
        } else {
            var turns = moment.turns(part.at, part.lasts);
            const turn = turns.next() orelse return null;
            out.pass = turn.pass;
            out.now = turn.since;
            out.stopped = stopped - (since - turn.since);
            const span = if (part.lasts > 0) part.lasts else @max(definition.length - part.at, params.step_seconds);
            out.left = std.math.clamp((span - turn.since) / @min(0.25 * span, 1), 0, 1);
        }
        if (stopped < std.math.inf(f32)) {
            const clears = flow_mod.clears(part);
            const gone = std.math.clamp((since - stopped) / clears, 0, 1);
            out.left = @min(out.left, std.math.clamp((1 - gone) * 2.5, 0, 1));
        }
        out.left = out.left * out.left * (3 - 2 * out.left);
        return out;
    }
};

/// A box this picture wants.
const Wanted = struct {
    kept: *Kept,
    moment: Moment,
    part: u8,
    clock: Clock,
    place: [3]f32,
    yaw: f32,
    /// Nobody asked for it in the picture before this one.
    unseen: bool,
    /// Pixels a look through it is taken for, and whether its cells are so
    /// large there that half of them across and down show all there is.
    looks: f32,
    coarse: bool,
    /// Which layer of the picture it is in (`world_effects.placeAmong`).
    layer: u32 = 0,
    /// Its air is new, and seconds of its clock since the last picture.
    fresh: bool = false,
    gone: f32 = 0,
    /// The steps its air takes in this picture, each of a `rate`th of a second
    /// or half as much again.
    steps: u32 = 0,
    rate: f32 = usual_rate,

    /// Seconds its air is behind what is drawn.
    pub fn behind(self: *const Wanted) f32 {
        return self.clock.now - self.kept.air.time;
    }

    fn hasStandIn(self: *const Wanted) bool {
        return self.moment.instance.definition().fluids[self.part].instead.len > 0;
    }

    fn longerBehind(_: void, one: *Wanted, other: *Wanted) bool {
        return one.behind() > other.behind();
    }

    /// Give it the steps it is behind: of a `rate`th of a second, longer ones
    /// where there is no room for those in the `left` cells a picture may
    /// step, but `least` at least.
    fn give(self: *Wanted, rate: f32, least: usize, left: *usize) void {
        const cells = self.kept.cellCount();
        self.take(rate, effects_fluid.most_steps);
        if (self.steps * cells > left.*) self.take(slow_rate, @max(least, left.* / cells));
        left.* -|= self.steps * cells;
    }

    /// As many steps of a `rate`th of a second as it is behind, `most` of them
    /// at most.
    fn take(self: *Wanted, rate: f32, most: usize) void {
        const count: f32 = @floatFromInt(@min(most, effects_fluid.most_steps));
        self.rate = rate;
        self.steps = @intFromFloat(std.math.clamp(@ceil(self.behind() * rate - 0.25), @min(1, count), count));
    }

    /// Whether it went further than a cell since its last step.
    fn moves(self: *const Wanted) bool {
        const cell = self.moment.instance.variant.compiled.flows[self.part].cell * self.moment.size;
        return distance(self.kept.place, self.place) > cell;
    }
};

/// Which boxes a pass draws: those at half the resolution
/// (`effects_half.zig`), or the others; of one layer of the picture, or of all.
pub const Which = struct {
    sizes: enum { all, coarse, fine } = .all,
    layer: ?u32 = null,

    fn holds(self: Which, one: *const Wanted) bool {
        if (self.layer) |layer| if (one.layer != layer) return false;
        return self.sizes == .all or one.coarse == (self.sizes == .coarse);
    }
};

pub const Airs = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    solver: effects_fluid.Solver,
    kept: [most_boxes]?*Kept = @splat(null),
    allocator: std.mem.Allocator,
    heat_layout: wgpu.WGPUBindGroupLayout = null,
    heat_pipelines: [2]wgpu.WGPUComputePipeline = @splat(null),
    light_layouts: [2]wgpu.WGPUBindGroupLayout = .{ null, null },
    light_pass: effects_draw.LitPass = .{ .label = "effects air light", .source = light_source, .entry = "cs_light_box" },
    /// The scene, for what lies in the air; then its own.
    draw_layouts: [2]wgpu.WGPUBindGroupLayout = .{ null, null },
    draw_pipelines: effects_draw.TwoPipelines = .{},
    /// One picture waits until the air is where it should be: for a picture
    /// that is looked at by itself, not for a game that goes on.
    patient: bool = false,
    /// The room there is for boxes, and what those that have some take of it.
    seats: budget.Seats = .{ .before_turns = usual_before_turns },
    /// Those that were sent away lately have none, whatever there is.
    closed: bool = false,
    sent: [most_sent]?Key = @splat(null),
    sent_next: usize = 0,
    /// Boxes with large cells are drawn at half the resolution.
    halves: bool = false,
    /// The nearest box runs, unseen, even if there is no room for it.
    trial: bool = false,
    /// Cells that may take a step in this picture, each step counted, and what
    /// the last one left of its own.
    may_step: usize = std.math.maxInt(usize),
    saved: usize = 0,
    /// Steps of the usual length that go into one picture, lately: one, or
    /// more where the pictures are slow.
    stretch: f32 = 1,

    // This picture's.
    picture: u64 = 0,
    wanted: [most_boxes]Wanted = undefined,
    wanted_count: usize = 0,
    /// What became of those that were asked for.
    chosen: budget.Retry.Chosen = .{},
    /// Steps the air took, cells those moved in all, and cells light fell into.
    steps: u32 = 0,
    stepped: usize = 0,
    lit: usize = 0,

    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Airs {
        return .{ .allocator = allocator, .device = device, .queue = queue, .solver = .init(device, queue) };
    }

    /// Give back every box: its air starts from its record when it is asked
    /// for again.
    pub fn letGo(self: *Airs) void {
        for (&self.kept) |*slot| self.drop(slot);
        self.wanted_count = 0;
    }

    pub fn deinit(self: *Airs) void {
        self.letGo();
        self.solver.deinit();
        if (self.draw_layouts[0] != null) {
            for (self.heat_pipelines) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
            self.light_pass.deinit();
            for (self.light_layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
            pipeline_share.releaseBindGroupLayout(self.heat_layout);
            for (self.draw_layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        }
        self.draw_pipelines.deinit();
        self.* = undefined;
    }

    fn drop(self: *Airs, slot: *?*Kept) void {
        const kept = slot.* orelse return;
        kept.deinit();
        self.allocator.destroy(kept);
        slot.* = null;
    }

    /// Another picture begins. `seats`: the room it has for boxes. `retry`:
    /// whether those that were sent away may be back, and the nearest is tried.
    pub fn begin(self: *Airs, seats: budget.Seats, retry: *const budget.Retry) void {
        self.picture += 1;
        self.wanted_count = 0;
        self.chosen = .{};
        self.steps = 0;
        self.stepped = 0;
        self.lit = 0;
        self.seats = seats;
        self.trial = retry.going();
        self.closed = retry.closed and !self.patient;
        if (!self.closed) self.sent = @splat(null);
        // What nobody asked for in a long while gives its room back.
        for (&self.kept) |*slot| {
            const kept = slot.* orelse continue;
            if (self.picture - kept.asked > kept_pictures * 4) self.drop(slot);
        }
    }

    pub fn any(self: *const Airs) bool {
        return self.wanted_count > 0;
    }

    /// The boxes the effect at `moment` wants, if there is room: called for
    /// the nearest first.
    pub fn ask(self: *Airs, system: u64, moment: *const Moment, look: *const Look) void {
        const instance = moment.instance;
        const compiled = instance.variant.compiled;
        for (instance.definition().fluids, compiled.flows, 0..) |*part, *flow, index| {
            if (self.wanted_count == most_boxes) return;
            if (!flow.fits()) continue;
            const clock = Clock.of(moment, part) orelse continue;
            if (clock.left <= 0) continue;
            const key: Key = .{ .system = system, .effect = instance.seen_as, .part = @intCast(index) };
            const slot = self.find(key);
            const place = moment.at(part.offset);
            const away = if (look.eye[3] > 0.5) @max(look.depthOf(place), look.reach[2]) else 1;
            const high = flow.size()[1] * moment.size / (away * 2 * look.reach[1]);
            const least: f32 = if (slot != null) least_live_high else least_high;
            // Too small to see it flow: its stand-in does, if it has one.
            if (high < least and part.instead.len > 0) continue;
            const yaw = if (part.flat) towardsEye(place, look) else yawOf(moment.place.turned, if (slot) |kept| kept.yaw else 0);
            var near: f32 = 0;
            const rect = frame(place, yaw, flow.size(), moment.size, leaningOf(instance, part, yaw), look, &near);
            const looks = 0.25 * (rect[2] - rect[0]) * (rect[3] - rect[1]) * look.size[0] * look.size[1];
            const coarse = high * look.size[1] / @as(f32, @floatFromInt(flow.cells[1])) > 2;
            // No more air than the budget has room for once all of it is where
            // it should be: until then it has what is left of a picture. What
            // nothing stands in for is seen as long as it is the only one.
            const had = if (slot) |kept| kept.seated else false;
            const with = self.seats.with(flow.count(), if (self.halves and coarse) 0.25 * looks else looks);
            const alone = self.wanted_count == 0 and part.instead.len == 0;
            const seated = alone or (with.fit(!had) and (had or !self.isAway(&key)));
            if (!seated) {
                self.chosen.refused = true;
                if (had) self.sendAway(slot.?);
                if (self.wanted_count > 0 or !self.trial) continue;
            }
            const kept = slot orelse self.take(key, flow) orelse continue;
            if (seated) self.seats = with;
            self.chosen.runs = true;
            const unseen = self.picture - kept.asked > 1;
            kept.asked = self.picture;
            // (A picture somebody looks at by itself has room for all.)
            if (!self.patient) kept.seated = seated;
            self.wanted[self.wanted_count] = .{
                .kept = kept,
                .unseen = unseen,
                .moment = moment.*,
                .part = @intCast(index),
                .clock = clock,
                .place = place,
                .yaw = yaw,
                .looks = looks,
                .coarse = coarse,
            };
            self.wanted_count += 1;
        }
    }

    /// There is no room for `kept` any more: what stands in for it is drawn
    /// again, and it waits until the others may be back too.
    fn sendAway(self: *Airs, kept: *Kept) void {
        kept.seated = false;
        kept.share = 0;
        self.chosen.lost = true;
        self.sent[self.sent_next] = kept.key;
        self.sent_next = (self.sent_next + 1) % most_sent;
    }

    fn isAway(self: *const Airs, key: *const Key) bool {
        if (!self.closed) return false;
        for (self.sent) |sent| if (sent) |one| if (std.meta.eql(one, key.*)) return true;
        return false;
    }

    fn find(self: *const Airs, key: Key) ?*Kept {
        for (self.kept) |slot| if (slot) |kept| if (std.meta.eql(kept.key, key)) return kept;
        return null;
    }

    /// A box for `key`, if one is free or was not asked for lately.
    fn take(self: *Airs, key: Key, flow: *const Flow) ?*Kept {
        const wanted = flow.count();
        while (true) {
            var free: ?*?*Kept = null;
            var stalest: ?*?*Kept = null;
            var cells: usize = 0;
            for (&self.kept) |*slot| {
                const kept = slot.* orelse {
                    free = slot;
                    continue;
                };
                cells += kept.cellCount();
                const waited = self.picture - kept.asked;
                if (waited == 0 or (waited < kept_pictures and !self.patient)) continue;
                if (stalest == null or kept.asked < stalest.?.*.?.asked) stalest = slot;
            }
            if (free != null and cells + wanted <= most_live_cells) {
                const kept = self.allocator.create(Kept) catch return null;
                kept.* = .{ .key = key, .air = .init(&self.solver, flow.cells), .asked = self.picture };
                _ = kept.data.ensure(self.device, @sizeOf(BoxData), null);
                _ = kept.heat.ensure(self.device, heat_bytes, null);
                free.?.* = kept;
                return kept;
            }
            self.drop(stalest orelse return null);
        }
    }

    /// How much of the emitter a fluid part names in `instead` its box shows
    /// in its place, 0..1.
    pub fn shareOf(self: *const Airs, system: u64, instance: *const Instance, part: u8) f32 {
        const key: Key = .{ .system = system, .effect = instance.seen_as, .part = part };
        for (self.wanted[0..self.wanted_count]) |*one| if (std.meta.eql(one.kept.key, key)) return one.kept.share;
        return 0;
    }

    // ─── The air moves ───────────────────────────────────────────────────────

    /// Bring the air of every box up to the moment that is drawn.
    pub fn move(self: *Airs, encoder: wgpu.WGPUCommandEncoder) void {
        if (self.wanted_count == 0) return;
        self.prepare();
        const boxes = self.wanted[0..self.wanted_count];
        for (boxes) |*one| self.ready(one);
        if (self.patient) {
            for (boxes) |*one| self.runUp(encoder, one);
            return;
        }
        if (boxes[0].gone > 0) {
            const long = std.math.clamp(boxes[0].gone * usual_rate, 1, effects_fluid.most_steps);
            self.stretch += (long - self.stretch) * 0.05;
        }
        self.takeTurns();
        for (boxes) |*one| self.bring(encoder, one);
    }

    /// How many steps the air of every box takes in this picture. The nearest
    /// box's takes one, sixty times a second. When there are more cells than
    /// one picture should pay for, the others step half as often and twice as
    /// far, never all of them in the same picture. What moves does not wait:
    /// it would lag behind whatever carries it.
    ///
    /// A picture steps no more cells than it has room for beside everything
    /// else that is drawn. Who finds none waits, and what the picture saves
    /// that way is the next one's, where whoever waited longest comes first.
    /// (One that nothing stands in for does not wait.) With what is left, air
    /// that nobody sees yet catches up in long steps, the nearest first.
    fn takeTurns(self: *Airs) void {
        const boxes = self.wanted[0..self.wanted_count];
        var order: [most_boxes]*Wanted = undefined;
        for (boxes, order[0..boxes.len]) |*one, *slot| slot.* = one;
        std.mem.sort(*Wanted, order[1..boxes.len], {}, Wanted.longerBehind);
        const crowded = self.seats.crowded();
        var turns = if (crowded) boxes.len / 2 else boxes.len;
        var left = self.may_step +| self.saved;
        var largest: usize = 0;
        for (order[0..boxes.len], 0..) |one, number| {
            largest = @max(largest, one.kept.cellCount());
            if (one.kept.catchesUp()) continue;
            const spread = crowded and number > 0 and !one.moves();
            const due = if (spread) turns > 0 and one.behind() * slow_rate >= 0.875 else one.behind() * usual_rate > 0.75 or one.moves();
            if (!due) continue;
            one.give(if (spread) slow_rate else usual_rate, @intFromBool(one.moves() or !one.hasStandIn()), &left);
            if (spread) turns -= 1;
        }
        // (So many long steps are twice what goes by meanwhile.)
        const twice: usize = @intFromFloat(@ceil(self.stretch - 0.25));
        for (boxes) |*one| {
            if (one.kept.catchesUp()) one.give(slow_rate, if (one.kept.seated) 0 else twice, &left);
        }
        self.saved = @min(left, largest);
    }

    /// Where the air of `one` is before it takes a step: new, or as it was
    /// left.
    fn ready(self: *Airs, one: *Wanted) void {
        const kept = one.kept;
        const flow = &one.moment.instance.variant.compiled.flows[one.part];
        const now = one.clock.now;
        if (!std.meta.eql(kept.air.cells, flow.cells)) {
            // Another size of box: its setting was changed.
            kept.air.deinit();
            kept.air = .init(&self.solver, flow.cells);
            kept.pass = null;
        }
        one.fresh = kept.pass == null or kept.pass.? != one.clock.pass or one.behind() < -shortest_step;
        // (With two cameras each asks for its own boxes in every second
        // picture.)
        const passed = now - kept.now;
        one.gone = if (one.fresh or passed < 0 or passed > most_behind) 0 else @min(passed, most_steps_seconds);
        kept.now = now;
        if (one.fresh) {
            if (kept.pass != null) {
                const own = buffers.newEncoder(self.device, "effects air");
                kept.air.empty(&self.solver, own, flow);
                submit.submitEncoder(self.queue, own, "effects air");
            }
            const cold: [4]u32 = @splat(0);
            kept.heat.write(self.queue, 0, std.mem.asBytes(&cold));
            kept.pass = one.clock.pass;
            kept.air.time = if (one.clock.lasting) @max(0, now - run_in) else 0;
            kept.share = if (kept.seated and (now < just_begun or !one.hasStandIn())) 1 else 0;
            kept.behind = if (now < just_begun) 0 else one.behind();
            kept.place = one.place;
            kept.yaw = one.yaw;
        } else if (one.unseen and one.behind() > most_behind and !self.patient) {
            // Out of sight for a while: what goes on for good burned on,
            // anything else catches up before it is seen again.
            if (one.clock.lasting) {
                kept.air.time = now - 1.0 / 60.0;
            } else if (one.hasStandIn()) {
                kept.share = 0;
            }
            kept.behind = if (one.clock.lasting) 0 else one.behind();
            kept.place = one.place;
            kept.yaw = one.yaw;
        }
        // Thrown somewhere else, it takes its air along.
        const far = 0.5 * @max(flow.size()[0], flow.size()[1]) * one.moment.size;
        if (distance(kept.place, one.place) > far) {
            kept.place = one.place;
            kept.yaw = one.yaw;
        }
    }

    /// The steps of this picture, and how much of its stand-in the box takes
    /// the place of then.
    fn bring(self: *Airs, encoder: wgpu.WGPUCommandEncoder, one: *Wanted) void {
        const kept = one.kept;
        if (one.steps == 0 and one.fresh) {
            // It has not begun: its turn comes.
            kept.pass = null;
            return;
        }
        self.advance(encoder, one, one.clock.now, false);
        kept.behind = one.behind();
        if (!kept.seated) {
            kept.share = 0;
        } else if (!one.fresh and kept.behind <= in_step) {
            kept.share = @min(1, kept.share + one.gone / hand_over);
        }
    }

    /// All the steps up to the moment that is drawn, however many.
    fn runUp(self: *Airs, encoder: wgpu.WGPUCommandEncoder, one: *Wanted) void {
        const kept = one.kept;
        while (one.behind() > most_steps_seconds) {
            const own = buffers.newEncoder(self.device, "effects air");
            one.steps = effects_fluid.most_steps;
            self.advance(own, one, kept.air.time + most_steps_seconds, true);
            submit.submitEncoder(self.queue, own, "effects air");
            kept.air.submitted();
        }
        one.take(usual_rate, effects_fluid.most_steps);
        self.advance(encoder, one, one.clock.now, false);
        kept.behind = one.behind();
        kept.share = 1;
    }

    const most_steps_seconds: f32 = @as(f32, effects_fluid.most_steps) / @as(f32, usual_rate);

    /// Its steps, towards `until`. `standing`: its box stays where it is
    /// meanwhile, it moves with the last of them.
    fn advance(self: *Airs, encoder: wgpu.WGPUCommandEncoder, one: *Wanted, until: f32, standing: bool) void {
        const kept = one.kept;
        const part = &one.moment.instance.definition().fluids[one.part];
        const flow = &one.moment.instance.variant.compiled.flows[one.part];
        const behind = until - kept.air.time;
        const count = one.steps;
        if (count == 0 or behind < shortest_step) return;
        const seconds = @min(behind / @as(f32, @floatFromInt(count)), 1.5 / one.rate);
        const share = 1 / @as(f32, @floatFromInt(count));
        const size = one.moment.size;
        const way: [3]f32 = if (standing) .{ 0, 0, 0 } else .{ one.place[0] - kept.place[0], one.place[1] - kept.place[1], one.place[2] - kept.place[2] };
        const turned = if (standing) 0 else shorterWay(one.yaw - kept.yaw);
        var yaw = kept.yaw;
        for (0..count) |_| {
            const own = into(yaw, way);
            var live = flow.*;
            const facing = if (part.flat) one.yaw else yaw;
            self.pour(&live, one, kept.air.time, facing);
            const shift: effects_fluid.Shift = if (part.flat) flat: {
                const across = into(one.yaw, way);
                break :flat .{ .moved = .{ across[0] * share / size, across[1] * share / size, 0 } };
            } else .{ .moved = .{ own[0] * share / size, own[1] * share / size, own[2] * share / size }, .turned = turned * share };
            kept.air.step(&self.solver, encoder, &live, seconds, &shift);
            yaw += turned * share;
        }
        self.steps += count;
        self.stepped += count * kept.cellCount();
        if (!standing) {
            kept.place = one.place;
            kept.yaw = one.yaw;
        }
        self.measure(encoder, one, flow, seconds * @as(f32, @floatFromInt(count)));
    }

    /// How much fire a look through the box sees at most, after steps of
    /// `seconds`: what a flame's brightness is a share of.
    fn measure(self: *Airs, encoder: wgpu.WGPUCommandEncoder, one: *const Wanted, flow: *const Flow, seconds: f32) void {
        if (!burns(flow)) return;
        const kept = one.kept;
        // A fire that goes on is measured by what it was lately, a blast by
        // the hottest it ever was.
        const data: HeatData = .{
            .stops = one.moment.instance.definition().fluids[one.part].thick * flow.cell,
            .cells = .{ @floatFromInt(flow.cells[0]), @floatFromInt(flow.cells[1]), @floatFromInt(flow.cells[2]) },
            .keeps = if (one.clock.lasting) @exp(-0.9 * seconds) else 1,
        };
        kept.heat.write(self.queue, 4, std.mem.asBytes(&data));
        const group = buffers.groupOf(self.device, "effects air heat", self.heat_layout, &.{
            .{ .buffer = &kept.heat },
            .{ .sampler = self.solver.sampler },
            .{ .texture = kept.air.stuffView() },
        }, null);
        defer wgpu.wgpuBindGroupRelease(group);
        const pass = buffers.beginCompute(encoder, "effects air heat");
        defer buffers.endCompute(pass);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.heat_pipelines[0]);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 1, 1, 1);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.heat_pipelines[1]);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, blocks(flow.cells[0], 32), blocks(flow.cells[1], 32), 1);
    }

    /// The pours of `flow` as they are at `time` on the box's clock: turned as
    /// the effect is, once more on every turn of the time line, and closed
    /// when it was told to stop.
    fn pour(_: *const Airs, flow: *Flow, one: *const Wanted, time: f32, yaw: f32) void {
        const length = @max(one.moment.instance.definition().length, params.step_seconds);
        const turned = one.moment.place.turned;
        const turn: zm.Quat = .{ turned[0], turned[1], turned[2], turned[3] };
        for (flow.sources[0..flow.source_count]) |*source| {
            source.place = into(yaw, rotated(turn, source.place));
            source.speed = into(yaw, rotated(turn, source.speed));
            if (one.clock.lasting and source.lasts > 0 and time > source.at) {
                source.at += @floor((time - source.at) / length) * length;
            }
            if (source.at >= one.clock.stopped) {
                source.at = std.math.floatMax(f32);
            } else if (one.clock.stopped < std.math.inf(f32)) {
                const until = @max(one.clock.stopped - source.at, 1e-3);
                source.lasts = if (source.lasts > 0) @min(source.lasts, until) else until;
            }
        }
    }

    // ─── Light and picture ───────────────────────────────────────────────────

    /// Make what a box of air takes, if nobody has.
    pub fn prepare(self: *Airs) void {
        if (self.draw_layouts[0] != null) return;
        const stage = wgpu.WGPUShaderStage_Compute;
        const vertex = wgpu.WGPUShaderStage_Vertex;
        const fragment = wgpu.WGPUShaderStage_Fragment;
        self.heat_layout = buffers.layoutOf(self.device, "effects air heat", &.{
            buffers.binding(0, stage, .write),
            buffers.binding(1, stage, .linear),
            buffers.binding(2, stage, .volume),
        });
        self.heat_pipelines = buffers.computePipelines(self.device, "effects air heat", heat_source, &.{self.heat_layout}, &.{ "cs_cool", "cs_hottest" });
        self.light_layouts = .{ effects_draw.SceneLight.layout(self.device), buffers.layoutOf(self.device, "effects air light", &.{
            buffers.binding(0, stage, .uniform),
            buffers.binding(1, stage, .linear),
            buffers.binding(2, stage, .volume),
            buffers.binding(3, stage, .volume_out),
        }) };
        self.draw_layouts = .{ effects_draw.SceneLight.airLayout(self.device), buffers.layoutOf(self.device, "effects air", &.{
            buffers.binding(0, fragment, .uniform),
            buffers.binding(1, vertex | fragment, .uniform),
            buffers.binding(2, fragment, .linear),
            buffers.binding(3, fragment, .volume),
            buffers.binding(4, fragment, .volume),
            buffers.binding(5, fragment, .depth),
            buffers.binding(6, fragment, .read),
        }) };
    }

    /// Make what lights a box, for a scene where light bounces or any other.
    pub fn prepareLight(self: *Airs, bounces: bool) void {
        self.prepare();
        _ = self.light_pass.of(self.device, &self.light_layouts, bounces);
    }

    /// The world's light in every box, once its air is where it should be.
    pub fn light(self: *Airs, encoder: wgpu.WGPUCommandEncoder, look: *const Look, scene: *const effects_draw.SceneLight) void {
        if (self.wanted_count == 0) return;
        const scene_group = scene.group(self.device, self.light_layouts[0]);
        defer wgpu.wgpuBindGroupRelease(scene_group);
        for (self.wanted[0..self.wanted_count]) |*one| {
            const kept = one.kept;
            if (kept.share <= 0 and one.steps == 0) continue;
            const data = dataOf(one, look);
            kept.data.write(self.queue, 0, std.mem.asBytes(&data));
            const own_group = buffers.groupOf(self.device, "effects air light", self.light_layouts[1], &.{
                .{ .buffer = &kept.data },
                .{ .sampler = self.solver.sampler },
                .{ .texture = kept.air.stuffView() },
                .{ .texture = kept.air.spareView() },
            }, null);
            defer wgpu.wgpuBindGroupRelease(own_group);
            const pass = buffers.beginCompute(encoder, "effects air light");
            defer buffers.endCompute(pass);
            wgpu.wgpuComputePassEncoderSetPipeline(pass, self.light_pass.of(self.device, &self.light_layouts, scene.bounces));
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, scene_group, 0, null);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, own_group, 0, null);
            const cells = kept.air.cells;
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, blocks(cells[0], 4), blocks(cells[1], 4), blocks(cells[2], 4));
            self.lit += kept.cellCount();
        }
    }

    fn blocks(cells: u16, each: u32) u32 {
        return (@as(u32, cells) + each - 1) / each;
    }

    /// What was encoded has been handed to the queue.
    pub fn submitted(self: *Airs) void {
        for (self.wanted[0..self.wanted_count]) |*one| one.kept.air.submitted();
    }

    pub fn pipelineFor(self: *Airs, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        self.prepare();
        return self.draw_pipelines.of(self.device, &.{
            .label = "effects air",
            .source = draw_source,
            .vertex = "vs_air",
            .fragment = "fs_air",
            .format = format,
            .layouts = &self.draw_layouts,
        });
    }

    /// Whether there is a box to draw that is `which`.
    pub fn has(self: *const Airs, which: Which) bool {
        for (self.wanted[0..self.wanted_count]) |*one| if (one.kept.share > 0 and which.holds(one)) return true;
        return false;
    }

    /// Draw the boxes that are `which` in `pass`, which draws onto a picture
    /// of `format` of the world that `scene` lights: the farthest first.
    pub fn draw(self: *Airs, pass: wgpu.WGPURenderPassEncoder, format: wgpu.WGPUTextureFormat, scene: *const effects_draw.SceneLight, look: *const Growing, depth: wgpu.WGPUTextureView, which: Which) void {
        if (self.wanted_count == 0) return;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipelineFor(format));
        self.drawAll(pass, scene, look, depth, which);
    }

    /// The same once more, their pixels counted.
    pub fn countPixels(self: *const Airs, pass: wgpu.WGPURenderPassEncoder, counting: *effects_draw.Counting, scene: *const effects_draw.SceneLight, look: *const Growing, depth: wgpu.WGPUTextureView, which: Which) void {
        if (self.wanted_count == 0) return;
        counting.use(pass, self.device, &counting.air, draw_source, "vs_air", &self.draw_layouts);
        self.drawAll(pass, scene, look, depth, which);
    }

    fn drawAll(self: *const Airs, pass: wgpu.WGPURenderPassEncoder, scene: *const effects_draw.SceneLight, look: *const Growing, depth: wgpu.WGPUTextureView, which: Which) void {
        const air = scene.airGroup(self.device, self.draw_layouts[0]);
        defer wgpu.wgpuBindGroupRelease(air);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, air, 0, null);
        var number = self.wanted_count;
        while (number > 0) {
            number -= 1;
            const kept = self.wanted[number].kept;
            if (kept.share <= 0 or !which.holds(&self.wanted[number])) continue;
            const group = buffers.groupOf(self.device, "effects air", self.draw_layouts[1], &.{
                .{ .buffer = look },
                .{ .buffer = &kept.data },
                .{ .sampler = self.solver.sampler },
                .{ .texture = kept.air.stuffView() },
                .{ .texture = kept.air.spareView() },
                .{ .texture = depth },
                .{ .buffer = &kept.heat },
            }, null);
            defer wgpu.wgpuBindGroupRelease(group);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, group, 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 4, 1, 0, 0);
        }
    }
};

/// Whether there is fire in it, not only what is warm enough to rise.
fn burns(flow: *const Flow) bool {
    for (flow.sources[0..flow.source_count]) |*source| if (source.fuel > 0) return true;
    return false;
}

/// One box as the shaders read it.
fn dataOf(one: *const Wanted, look: *const Look) BoxData {
    const instance = one.moment.instance;
    const part = &instance.definition().fluids[one.part];
    const flow = &instance.variant.compiled.flows[one.part];
    const kept = one.kept;
    const size = flow.size();
    var widest: f32 = 0.02;
    for (flow.sources[0..flow.source_count]) |*source| widest = @max(widest, source.radius);
    // A card turns with the camera, whether time goes on or not.
    const yaw = if (part.flat) one.yaw else kept.yaw;
    const lean = leaningOf(instance, part, yaw);
    var data: BoxData = .{
        .place = .{ kept.place[0], kept.place[1], kept.place[2], one.moment.size },
        .turn = .{ @cos(yaw), @sin(yaw), @floatFromInt(@intFromBool(part.flat)), @floatFromInt(@intFromBool(part.lit)) },
        .size = .{ size[0], size[1], size[2], flow.cell },
        .cells = .{ @floatFromInt(flow.cells[0]), @floatFromInt(flow.cells[1]), @floatFromInt(flow.cells[2]), most_strides },
        .color = .{ part.color[0], part.color[1], part.color[2], part.thick },
        .look = .{ if (burns(flow)) part.glow else 0, part.soft, kept.share * one.clock.left, 0 },
        .rect = undefined,
        .more = .{ 0, 1.2 * widest, lean[0], lean[2] },
        .flame = undefined,
    };
    part.flame.bake(&data.flame);
    var near: f32 = std.math.floatMax(f32);
    data.rect = frame(kept.place, yaw, size, one.moment.size, lean, look, &near);
    const perspective = look.eye[3] > 0.5;
    const held = std.math.clamp(near, look.reach[2], look.reach[3]);
    data.more[0] = std.math.clamp(if (perspective) look.size[2] + look.size[3] / held else look.size[2] * held + look.size[3], 0, 1);
    return data;
}

/// How far the top of a box leans in the weather's wind, for each metre it is
/// high: one on a card along the card alone.
fn leaningOf(instance: *const Instance, part: *const definition_mod.Fluid, yaw: f32) [3]f32 {
    const lean = instance.leanIn(part.drift);
    if (!part.flat) return lean;
    const along = into(yaw, lean);
    return outOf(yaw, .{ along[0], 0, 0 });
}

/// The part of the picture the box's corners span: left, bottom, right, top
/// from -1 to 1, all of it when one of them is behind the camera. `lean`: how
/// far its top is to the side for each metre it is high. `near`: how far off
/// the nearest is.
fn frame(place: [3]f32, yaw: f32, size: [3]f32, scale: f32, lean: [3]f32, look: *const Look, near: *f32) [4]f32 {
    var out: [4]f32 = .{ 1, 1, -1, -1 };
    const perspective = look.eye[3] > 0.5;
    var whole = false;
    for (0..8) |corner| {
        const local: [3]f32 = .{
            (@as(f32, @floatFromInt(corner & 1)) - 0.5) * size[0] * scale,
            @as(f32, @floatFromInt((corner >> 1) & 1)) * size[1] * scale,
            (@as(f32, @floatFromInt(corner >> 2)) - 0.5) * size[2] * scale,
        };
        const around = outOf(yaw, local);
        const from: [3]f32 = .{ place[0] + around[0] + lean[0] * local[1] - look.eye[0], place[1] + around[1] - look.eye[1], place[2] + around[2] + lean[2] * local[1] - look.eye[2] };
        const deep = dot(from, look.forward[0..3].*);
        near.* = @min(near.*, deep);
        if (perspective and deep <= look.reach[2]) {
            whole = true;
            continue;
        }
        const spread = if (perspective) deep else 1;
        const across = dot(from, look.right[0..3].*) / (spread * look.reach[0]);
        const above = dot(from, look.up[0..3].*) / (spread * look.reach[1]);
        out = .{ @min(out[0], across), @min(out[1], above), @max(out[2], across), @max(out[3], above) };
    }
    if (whole) return .{ -1, -1, 1, 1 };
    for (&out) |*edge| edge.* = std.math.clamp(edge.*, -1, 1);
    return out;
}

// ─── Turns round the line up ─────────────────────────────────────────────────

/// How far something turned by `turned` is turned round the line up, by where
/// its front looks; `last` when that is up or down.
fn yawOf(turned: [4]f32, last: f32) f32 {
    const ahead = rotated(.{ turned[0], turned[1], turned[2], turned[3] }, .{ 0, 0, -1 });
    if (ahead[0] * ahead[0] + ahead[2] * ahead[2] < 0.03) return last;
    return std.math.atan2(-ahead[0], -ahead[2]);
}

/// So that a card at `place` faces the camera.
fn towardsEye(place: [3]f32, look: *const Look) f32 {
    if (look.eye[3] < 0.5) return std.math.atan2(-look.forward[0], -look.forward[2]);
    return std.math.atan2(look.eye[0] - place[0], look.eye[2] - place[2]);
}

/// `way` of the world in the directions of what is turned by `yaw`, and back.
fn into(yaw: f32, way: [3]f32) [3]f32 {
    const along = @cos(yaw);
    const aside = @sin(yaw);
    return .{ way[0] * along - way[2] * aside, way[1], way[2] * along + way[0] * aside };
}

fn outOf(yaw: f32, way: [3]f32) [3]f32 {
    return into(-yaw, way);
}

fn shorterWay(angle: f32) f32 {
    return angle - std.math.tau * @round(angle / std.math.tau);
}

fn rotated(turn: zm.Quat, way: [3]f32) [3]f32 {
    const out = zm.rotate(turn, zm.f32x4(way[0], way[1], way[2], 0));
    return .{ out[0], out[1], out[2] };
}

fn dot(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn distance(left: [3]f32, right: [3]f32) f32 {
    const way: [3]f32 = .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
    return @sqrt(dot(way, way));
}

test {
    _ = @import("effects_air_tests.zig");
}

//! **What effects take on this graphics card** (docs/EFFECTS.md -> "Budgets"):
//! their passes are timed in one picture out of a few, also in a finished
//! game, and how much of each effect the next pictures draw follows from it.
//! The rules are `effects/budget.zig`'s; here is what they need to know of a
//! picture.
const std = @import("std");
const budget = @import("../effects/budget.zig");

const effects_air = @import("effects_air.zig");
const effects_draw = @import("effects_draw.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");
const passes = @import("passes.zig");
const wgpu = @import("wgpu");

const Extent = @import("../effects/extent.zig").Extent;
const Load = budget.Load;
const Look = effects_draw.Look;

/// One picture in this many is timed: a number no small one goes into, for on
/// a fast screen the air takes a step in every second, third or fourth picture
/// and has to be met in one of those.
const every = 7;
/// Times that are taken one right after the other at first, of everything and
/// of air: one slow picture is soon found out.
const early = 3;
/// How far what a picture took is from what was thought, as a share of that,
/// when the next ones are timed as well.
const far_off = 0.25;
/// Pictures whose times may still be on their way: more than timers have
/// answers for at once.
const most_made = 8;
/// How much more of everything a picture may draw than the last one did.
const rise = 0.02;
/// How much one picture counts in what everything but air wants of them: a
/// blast that is soon over sends no fire away.
const need_weight = 0.02;

/// What one emitter's particles take of a picture.
pub const Area = struct {
    /// Pixels one of its places covers, on average: none where it is out of
    /// the picture.
    pixels: f32 = 0,
    /// How wide one is in their middle, in pixels.
    across: f32 = 0,
    /// How high all of them together are, as a share of the picture.
    high: f32 = 0,

    /// Slices they are cut in from near to far: the near ones are many times
    /// as large.
    const slices = 5;

    /// Of particles that lie as `extent` says about `middle`, `size` times as
    /// large.
    pub fn of(look: *const Look, middle: [3]f32, extent: *const Extent, size: f32) Area {
        const perspective = look.eye[3] > 0.5;
        const depth = look.depthOf(middle);
        const across = lengthAlong(look, middle, look.right);
        const above = lengthAlong(look, middle, look.up);
        const wide = extent.wide * size;
        const half = @max(wide + 0.5 * extent.across * size, 1e-4);
        const square = extent.covers * size * size;
        const whole = look.size[0] * look.size[1];
        // Pixels a metre is long one metre away.
        const metre = look.size[1] / (2 * look.reach[1]);
        var out: Area = .{};
        for (0..slices) |slice| {
            const off = (@as(f32, @floatFromInt(slice)) + 0.5) / slices * 2 - 1;
            const away = if (perspective) depth + off * wide else 1;
            if (away < look.reach[2]) continue;
            const long = metre / away;
            out.pixels += @min(square * long * long, whole) * inside(across, half, look.reach[0] * away) * inside(above, half, look.reach[1] * away) / slices;
        }
        const away = if (perspective) @max(depth, 0.5 * half, look.reach[2]) else 1;
        out.across = extent.across * size * metre / away;
        out.high = half / (look.reach[1] * away);
        return out;
    }

    fn lengthAlong(look: *const Look, place: [3]f32, way: [4]f32) f32 {
        return (place[0] - look.eye[0]) * way[0] + (place[1] - look.eye[1]) * way[1] + (place[2] - look.eye[2]) * way[2];
    }

    /// How much of what lies within `half` of `middle` is within `edge` of 0.
    fn inside(middle: f32, half: f32, edge: f32) f32 {
        const left = @max(middle - half, -edge);
        const right = @min(middle + half, edge);
        return std.math.clamp((right - left) / (2 * half), 0, 1);
    }
};

/// The work of one picture, and the number of its frame at the timers that
/// time its passes; 0 when nobody does.
pub const Made = struct { load: Load = .{}, number: u64 = 0 };

pub const Meter = struct {
    rates: budget.Rates = .{},
    /// How much of what effects ask for the last picture drew.
    level: f32 = 1,
    clock: passes.FrameClock = .{},
    open: bool = false,
    waited: u32 = every,
    /// This picture, and those before it whose times may still come back.
    now: Made = .{},
    made: [most_made]Made = @splat(.{}),
    made_next: usize = 0,
    /// Whose numbers those are: a host's or our own timers'; and how many
    /// pictures in a row that host has left out.
    hosted: bool = false,
    left_out: u32 = 0,
    /// How often the passes have been timed, and how many of the next pictures
    /// are timed one right after the other.
    times: u32 = 0,
    hurry: u32 = 0,
    /// Nanoseconds all of a picture may take; 0 is no limit.
    limit: f32 = 0,
    /// When a box of air there was no room for is tried again.
    retry: budget.Retry = .{},
    /// Nanoseconds of a picture that go whatever is drawn, and what everything
    /// but air wants of one lately; less than none: not known yet.
    fixed: f32 = 0,
    need: f32 = -1,

    pub fn deinit(self: *Meter) void {
        self.clock.deinit();
        self.* = undefined;
    }

    /// What this card is taken to be before anything is known of it. Where no
    /// pass can be timed, as in a browser, that is a small one and stays so.
    pub fn suppose(self: *Meter, untimed: bool) void {
        self.rates.suppose(if (untimed or self.clock.cannot) budget.small_card else budget.unknown_card);
    }

    /// The first pass of a picture that makes `load` comes next. `host`: what
    /// some host that times every picture has, if one does.
    pub fn start(self: *Meter, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, load: *const Load, host: ?passes.Timed) void {
        self.now = .{ .load = load.* };
        if (host) |one| {
            if (!self.hosted) self.made = @splat(.{});
            self.hosted = true;
            self.left_out = 0;
            self.hear(one.newest);
            self.now.number = one.number;
            return;
        }
        if (self.hosted) {
            // Timers leave out a picture while all their answers are on the
            // way. Those still count, until so many are missing that the host
            // is gone.
            self.left_out += 1;
            if (self.left_out < most_made) return;
            self.hosted = false;
            self.made = @splat(.{});
        }
        if (self.clock.latest()) |frame| self.hear(frame);
        self.waited +|= 1;
        if (self.waited < self.pause(load) or self.clock.cannot) return;
        self.waited = 0;
        self.hurry -|= 1;
        self.clock.begin(allocator, device, queue);
        self.open = true;
        if (passes.timedFrame()) |own| self.now.number = own.number;
    }

    /// The air of this picture took steps in so many `cells`, each step
    /// counted, and light fell into `lit`. Only now it is known: a box that
    /// catches up takes several steps, and on a fast screen there are pictures
    /// without any.
    pub fn stepped(self: *Meter, cells: usize, lit: usize) void {
        self.now.load.cells = @floatFromInt(cells);
        self.now.load.lit = @floatFromInt(lit);
    }

    /// The last pass was handed to the queue.
    pub fn stop(self: *Meter) void {
        if (self.open) self.clock.end();
        self.open = false;
        if (self.now.number == 0) return;
        self.made[self.made_next] = self.now;
        self.made_next = (self.made_next + 1) % most_made;
        self.now.number = 0;
    }

    /// `frame` is what the picture with its number took: it is learned once,
    /// from the work of that picture and no other.
    fn hear(self: *Meter, frame: *const gpu_timings.Frame) void {
        for (&self.made) |*one| {
            if (one.number == 0 or one.number != frame.number) continue;
            one.number = 0;
            return self.learn(&one.load, frame);
        }
    }

    /// Pictures from one that is timed to the next that is, where `load` is
    /// drawn.
    pub fn pause(self: *const Meter, load: *const Load) u32 {
        const new = self.times < early or (load.cells > 0 and self.rates.air.measured < early);
        return if (new or self.hurry > 0 or self.retry.going()) 1 else every;
    }

    /// `load` took what `frame` says.
    pub fn learn(self: *Meter, load: *const Load, frame: *const gpu_timings.Frame) void {
        var took: budget.Took = .{};
        for (frame.slice()) |*pass| {
            if (pass.untimed > 0) continue;
            _ = took.count(pass.name.slice(), @floatFromInt(pass.ns));
        }
        if (took.total() <= 0) return;
        const thought = self.rates.of(load);
        self.times +|= 1;
        self.rates.learn(load, &took);
        // Far from what was thought, and it matters: it took too long, or
        // something is left out for it. The next pictures tell which is right.
        const wrong = @abs(took.total() - thought) > far_off * thought;
        const matters = took.total() > self.limit or self.level < 1 or self.retry.closed;
        if (wrong and matters and self.limit > 0) self.hurry = budget.Pace.kept;
    }

    /// Say how much of each of `wishes` is drawn, and of all of them together.
    /// `base`: the work there is however many they are. `budget_ms`: what all
    /// of it may take; 0 is no limit.
    pub fn decide(self: *Meter, wishes: []budget.Wish, base: *const Load, budget_ms: f32) f32 {
        self.limit = @max(budget_ms, 0) * 1e6;
        if (!(budget_ms > 0)) return budget.plan(wishes, &self.rates, std.math.inf(f32), 1);
        self.fixed = self.rates.of(base);
        const need = self.fixed + budget.costAt(wishes, &self.rates, 1);
        self.need = if (self.need < 0) need else self.need + (need - self.need) * need_weight;
        var air: Load = .{};
        for (wishes) |*one| air.add(&one.air);
        const free = @max(budget_ms * 1e6 - self.fixed, 0);
        // (Air was given what the rest left of it. When that is wanted again
        // all at once, some of the air's steps wait.)
        const left = @max(free - self.rates.of(&air), (1 - budget.air_share) * free);
        return budget.plan(wishes, &self.rates, left, self.level + rise);
    }

    /// Cells of air that may take a step in this picture: what is left of its
    /// budget beside everything else that is drawn.
    pub fn cellsLeft(self: *const Meter, wishes: []const budget.Wish, base: *const Load, budget_ms: f32) usize {
        if (!(budget_ms > 0)) return std.math.maxInt(usize);
        var rest = base.*;
        for (wishes) |*one| rest.add(&one.drawn());
        rest.cells = 0;
        return cellsOf(self.rates.cellsIn(budget_ms * 1e6 - self.rates.of(&rest)));
    }

    fn cellsOf(count: f32) usize {
        return @intFromFloat(std.math.clamp(count, 0, 1e9));
    }

    /// The boxes of this picture are chosen. Where nothing can be timed what
    /// is known of them does not change, and there is nothing to try.
    pub fn choose(self: *Meter, chosen: budget.Retry.Chosen) void {
        if (self.clock.cannot and self.rates.air.measured == 0) return;
        self.retry.next(chosen, &self.rates.air);
    }

    /// The room for boxes of air in a picture, each of which takes `steps`
    /// steps in it: their own share, or all the rest leaves of the budget.
    pub fn airRoom(self: *const Meter, budget_ms: f32, steps: f32) budget.Seats {
        if (!(budget_ms > 0)) return .{ .before_turns = effects_air.usual_before_turns };
        const all = budget_ms * 1e6;
        const own = budget.air_share * @max(all - self.fixed, 0);
        var seats = self.rates.seats(if (self.need < 0) own else @max(own, all - self.need));
        seats.steps = steps;
        seats.before_turns = effects_air.usual_before_turns;
        seats.at_once = budget.Seats.new_until * own;
        return seats;
    }

    /// What the effects of this picture take, by name: `names` and `wishes` go
    /// together.
    pub fn costs(self: *const Meter, names: []const []const u8, wishes: []const budget.Wish, base: *const Load, budget_ms: f32, level: f32) budget.Costs {
        var out: budget.Costs = .{ .ms = self.rates.of(base) / 1e6, .budget_ms = budget_ms, .level = level, .measured = self.times > 0 };
        for (names, wishes) |name, *one| {
            if (!one.seen()) {
                out.left_out += 1;
                continue;
            }
            out.count(name, one.cost(&self.rates) / 1e6);
            out.work.add(&one.drawn());
        }
        out.settle();
        return out;
    }
};

test {
    _ = @import("effects_meter_tests.zig");
}

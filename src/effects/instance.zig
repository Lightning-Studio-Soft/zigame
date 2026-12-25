//! **One effect that plays** (docs/EFFECTS.md -> "How it runs"): its file with
//! the settings in it, its place, its dice and its clock — and the record a
//! picture is made from: for its last steps, where it was and how many
//! particles each emitter had made. `system.zig` runs it; a renderer reads it.
const std = @import("std");
const definition_mod = @import("definition.zig");
const compile_mod = @import("compile.zig");
const library_mod = @import("library.zig");
const params = @import("params.zig");
const sim = @import("sim.zig");

const Definition = definition_mod.Definition;
const Particle = params.Particle;
const Variant = library_mod.Variant;

/// What lights, beams and marks take to go after a stop, in seconds.
pub const fade_seconds: f32 = 0.4;

/// Names an effect that was started. 0 names none.
pub const Handle = u64;

/// Somewhere, turned some way.
pub const Place = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    /// A quaternion.
    turned: [4]f32 = .{ 0, 0, 0, 1 },

    /// `inner`, given in this place's own directions, in the world.
    pub fn of(self: Place, inner: Place) Place {
        const moved = sim.rotate(self.turned, .{ inner.position[0], inner.position[1], inner.position[2], 0 });
        return .{
            .position = .{ self.position[0] + moved[0], self.position[1] + moved[1], self.position[2] + moved[2] },
            .turned = product(self.turned, inner.turned),
        };
    }
};

/// What beams end at and pulls draw towards.
pub const Target = union(enum) { none, place: [3]f32, entity: u32 };

/// Where an instance was at the end of one step.
pub const Track = extern struct {
    /// The place, and how large it played.
    place: [4]f32,
    turned: [4]f32,
    /// Metres a second of its own time; 1 when it jumped here from elsewhere.
    velocity: [4]f32,
    /// Its target, and the height of its ground.
    target: [4]f32,
};

/// Where something is, roughly.
pub const Ball = struct {
    middle: [3]f32,
    radius: f32,

    /// The ball both are in.
    pub fn with(self: Ball, other: Ball) Ball {
        const apart = distance(self.middle, other.middle);
        if (apart + other.radius <= self.radius) return self;
        if (apart + self.radius <= other.radius) return other;
        const radius = 0.5 * (apart + self.radius + other.radius);
        var middle = self.middle;
        for (&middle, other.middle) |*lane, there| lane.* += (there - lane.*) * (radius - self.radius) / apart;
        return .{ .middle = middle, .radius = radius };
    }
};

/// A mark the effect left: which, when and where. It stays there when the
/// effect goes on.
pub const LeftMark = struct {
    /// The step it came with, counted from 1; 0 is no mark.
    step: u32 = 0,
    part: u8 = 0,
    place: Place = .{},
    size: f32 = 1,
};

/// What started an effect nobody asked for: a particle of another one
/// (`played.zig`).
pub const Cause = struct {
    /// That one's `seen_as`.
    effect: u64,
    /// Which of its emitters.
    emitter: u8,
    /// How many effects stand between this one and one that was asked for,
    /// that one counted.
    depth: u8,
};

/// The marks one effect keeps at once; past that the oldest goes.
pub const most_marks = 16;

/// Some places of an emitter's ring in a row; the last may lie past its end,
/// back at the start.
pub const Stretch = struct {
    first: u32,
    count: u32,

    /// The blocks of places it lies in, in a ring of `places`: a run of them,
    /// from one up to another, and a second from the start of the ring when it
    /// goes round the end. (The two may meet in one block.)
    pub fn blocks(self: *const Stretch, places: u32) [2][2]u32 {
        const size = params.block_size;
        const end = self.first + self.count;
        const first = self.first / size;
        const last = (@min(end, places) + size - 1) / size;
        return .{ .{ first, last }, .{ 0, @min((end -| places + size - 1) / size, first) } };
    }

    /// How many blocks that are.
    pub fn blockCount(self: *const Stretch, places: u32) u32 {
        const runs = self.blocks(places);
        return runs[0][1] - runs[0][0] + runs[1][1];
    }
};

/// What one emitter of one instance carries on.
pub const EmitterState = struct {
    birth: compile_mod.Birth.State = .{},
    seed: u32 = 0,
    /// Places in its ring. A setting that asks for more makes it larger; one
    /// that asks for fewer leaves it, so nothing alive is lost.
    places: u32 = 0,
    /// The particles, when the processor runs them.
    particles: []Particle = &.{},
    /// For `draw: trail`, where each of them has been: `trail_samples` in a
    /// row for each place, a ring, one every `trail_every` steps.
    trail: [][3]f32 = &.{},
    trail_every: u32 = 0,
};

/// One effect that plays.
///
/// A rollback puts back all that a game can ask about, and lets go on what
/// only its picture and its sounds are made of: `rewind.zig` says of each
/// field which it is.
pub const Instance = struct {
    handle: Handle = 0,
    /// A number no other start of this system has.
    serial: u64 = 0,
    /// Names what is seen of it: who draws keeps its particles under this, and
    /// what they play hangs on it. Its `serial`, or that of the one it goes on
    /// from after a rollback.
    seen_as: u64 = 0,
    variant: *Variant,
    seed: u32 = 1,
    size: f32 = 1,
    speed: f32 = 1,
    quiet: bool = false,
    /// How much of the weather's wind it is in, and that wind, in metres a
    /// second of the game.
    weather_wind: f32 = 1,
    wind: [3]f32 = .{ 0, 0, 0 },

    /// What it moves with, and where on it.
    entity: ?u32 = null,
    bone: definition_mod.Path = .{},
    on: Place = .{},
    /// Where it was when last looked at, and what it moved the time before.
    place: Place = .{},
    moved: f32 = 0,
    looked: bool = false,
    jumped: bool = false,
    /// Where it was when first looked at.
    began: [3]f32 = .{ 0, 0, 0 },
    target: Target = .none,
    /// The world's revision when it was given `target`: an entity born after
    /// it is another one.
    aimed: u64 = std.math.maxInt(u64),
    aim: [3]f32 = .{ 0, 0, 0 },

    /// The entity whose `Effect` component this is.
    owner: ?u32 = null,
    /// For `placed.zig`: which effect and dice the component asks for, which
    /// of its starts this is, the settings it asked for last, and whether it
    /// still asks.
    stamp: u64 = 0,
    start: u8 = 0,
    look: u64 = 0,
    wanted: bool = false,
    /// The world's revision when it began to follow its entity: an id handed
    /// out again since then is another entity.
    born: u64 = std.math.maxInt(u64),

    /// Steps it has made since it started, those it began with included.
    steps: u32 = 0,
    /// The part of the next step that has passed.
    owed: f32 = 0,
    /// The step it begins at, once somebody has looked at where it is.
    begins: u32 = 0,
    /// The step up to which it was put, not lived through: no sound of those.
    silent: u32 = 0,
    /// How often it was put somewhere else in its own time.
    jumps: u32 = 0,
    /// The step it was told to stop at.
    stopped: ?u32 = null,
    /// Told to stop and vanish.
    cut: bool = false,
    over: bool = false,
    /// Ticks since it is over.
    lingered: u32 = 0,

    /// What of another effect played it; null for one somebody asked for.
    cause: ?Cause = null,
    /// The step up to which what its particles play has been started.
    told: u32 = 0,
    /// How many steps back anything can have begun that is still to be seen,
    /// what its particles play counted in.
    recall: u32 = 0,

    /// The frame that started it.
    frame: u64 = 0,

    /// The last steps, a ring of a power of two.
    track: []Track = &.{},
    /// The weather's wind at the end of each of those steps, for what minds
    /// it: as long as `track`, or empty.
    winds: [][4]f32 = &.{},
    /// The oldest step it tells in full, where a rollback took back steps
    /// that had been written over older ones.
    told_from: u32 = 0,
    /// For each emitter in turn, how many particles it had made after each
    /// step of `track`.
    serials: []u32 = &.{},
    emitters: [definition_mod.max_parts]EmitterState = @splat(.{}),
    /// The step the processor's particles are at.
    simulated: u32 = 0,
    /// Moves when what was simulated from the record no longer goes on from
    /// where it was: another file, more places, a jump in time.
    layout: u32 = 0,
    /// Nothing of it has been seen or heard, nor told in the event trace.
    unseen: bool = true,
    /// How many of its `jumps` its picture and its sounds have made.
    jumps_shown: u32 = 0,
    /// The step up to which its sounds have been started, and those that go
    /// on.
    heard: u32 = 0,
    sounds: [definition_mod.max_parts]u32 = @splat(0),
    /// The marks it left, a ring; how many it has left in all.
    marks: [most_marks]LeftMark = @splat(.{}),
    marked: u32 = 0,

    /// Seconds of its own time since it started.
    pub fn time(self: *const Instance) f32 {
        return @as(f32, @floatFromInt(self.steps)) * params.step_seconds;
    }

    pub fn definition(self: *const Instance) *const Definition {
        return self.variant.definition;
    }

    /// Where a part of it that stands on `where` is, when the effect is at
    /// `place` and its target at `aim`.
    pub fn placeOf(_: *const Instance, where: definition_mod.Toward, place: Place, aim: [3]f32) Place {
        return if (where == .target) .{ .position = aim, .turned = place.turned } else place;
    }

    /// How large it is: what the game asked for, times the file's own `size`.
    pub fn scale(self: *const Instance) f32 {
        return self.size * self.variant.definition.size;
    }

    /// The weather's wind on it, in metres a second of its own time.
    pub fn windOn(self: *const Instance) [3]f32 {
        const share = 1 / @max(self.rate(), 1e-3);
        return .{ self.wind[0] * share, self.wind[1] * share, self.wind[2] * share };
    }

    /// How far what keeps its place leans in the weather's wind: to which side
    /// its top is, in metres for each metre it is high. `drift` is how much it
    /// gives way, 1 for a flame; none leans as far as it is high.
    pub fn leanIn(self: *const Instance, drift: f32) [3]f32 {
        const speed = @sqrt(self.wind[0] * self.wind[0] + self.wind[2] * self.wind[2]);
        if (!(drift > 0) or !(speed > 1e-3)) return .{ 0, 0, 0 };
        const share = (1 - @exp(-0.04 * drift * speed)) / speed;
        return .{ self.wind[0] * share, 0, self.wind[2] * share };
    }

    /// How far from its place anything of it is when it plays `size` times as
    /// large, in metres, what the wind has carried off counted in: a gust may
    /// have been stronger than the wind is now.
    pub fn reachAt(self: *const Instance, size: f32) f32 {
        const compiled = self.variant.compiled;
        const wind = self.windOn();
        const speed = @sqrt(wind[0] * wind[0] + wind[1] * wind[1] + wind[2] * wind[2]);
        return (compiled.reach + if (speed > 0) compiled.leans else 0) * size + 1.5 * compiled.blown * speed;
    }

    /// How fast its time runs, the file's own `speed` counted in.
    pub fn rate(self: *const Instance) f32 {
        return self.speed * self.variant.definition.speed;
    }

    /// The ball all is in that it has made round its place, when it is at
    /// `place` and plays `size` times as large: what it left behind on its way
    /// is there as long as it lives. What is at its target is not in it.
    pub fn ballAt(self: *const Instance, place: [3]f32, size: f32) Ball {
        const compiled = self.variant.compiled;
        const reach = self.reachAt(size);
        if (!compiled.leaves or self.steps == 0) return .{ .middle = place, .radius = reach };
        var low = place;
        var high = place;
        const last = self.steps - 1;
        var step = @min(@max(self.oldestStep(), self.steps -| compiled.hold), last);
        const stride = @max((last - step) / 32, 4);
        while (true) : (step = @min(step + stride, last)) {
            for (&low, &high, self.trackAt(step).place[0..3]) |*least, *most, lane| {
                least.* = @min(least.*, lane);
                most.* = @max(most.*, lane);
            }
            if (step == last) break;
        }
        var middle: [3]f32 = undefined;
        for (&middle, low, high) |*lane, least, most| lane.* = 0.5 * (least + most);
        return .{ .middle = middle, .radius = reach + 0.5 * distance(low, high) };
    }

    /// The oldest step the record can still tell in full.
    pub fn oldestStep(self: *const Instance) u32 {
        return @max(self.steps -| @as(u32, @intCast(self.track.len -| 1)), self.told_from);
    }

    pub fn trackAt(self: *const Instance, step: u32) *const Track {
        return &self.track[step & (self.track.len - 1)];
    }

    /// The weather's wind at the end of `step`, in metres a second of its own
    /// time, and 0.
    pub fn windAt(self: *const Instance, step: u32) [4]f32 {
        return if (self.winds.len > 0) self.winds[step & (self.winds.len - 1)] else @splat(0);
    }

    /// Particles emitter `index` had made after `step`.
    fn serialAfter(self: *const Instance, index: usize, step: u32) u32 {
        return self.serials[index * self.track.len + (step & (self.track.len - 1))];
    }

    /// Step `step` of emitter `index` as the simulation reads it. `step` is
    /// one of the record's: from `oldestStep` up to `steps`.
    pub fn stepOf(self: *const Instance, index: usize, step: u32) params.Step {
        const now = self.trackAt(step);
        const jumped = now.velocity[3] > 0;
        // A jump has no way it came by; nor has the first step of all.
        const last = if (jumped or step == 0) now else self.trackAt(step - 1);
        const at_target = self.variant.definition.emitters[index].where == .target;
        const here = if (at_target) now.target else now.place;
        const before = if (at_target) last.target else last.place;
        const earlier: u32 = if (step == 0) 0 else self.serialAfter(index, step - 1);
        // Noise and gusts run on the time; past a day it starts again, before
        // an f32 is too coarse for them.
        const moment = @as(f32, @floatFromInt((step + 1) % (steps_a_day))) * params.step_seconds;
        return .{
            .place = .{ here[0], here[1], here[2], now.place[3] },
            .before = .{ before[0], before[1], before[2], moment },
            .turned = now.turned,
            .velocity = .{ now.velocity[0], now.velocity[1], now.velocity[2], params.step_seconds },
            .target = now.target,
            .birth = .{ earlier, self.serialAfter(index, step) -% earlier, 0, 0 },
            .wind = self.windAt(step),
        };
    }

    /// The steps from `first` on, `count` of them, as one long step: how who
    /// comes late makes up for the steps before the last ones.
    pub fn stepsOf(self: *const Instance, index: usize, first: u32, count: u32) params.Step {
        var out = self.stepOf(index, first + count - 1);
        if (count == 1) return out;
        var jumped = false;
        for (first..first + count) |step| jumped = jumped or self.trackAt(@intCast(step)).velocity[3] > 0;
        const start = self.stepOf(index, first);
        if (!jumped) out.before[0..3].* = start.before[0..3].*;
        out.velocity[3] = @as(f32, @floatFromInt(count)) * params.step_seconds;
        const made = out.birth[0] +% out.birth[1];
        out.birth = .{ start.birth[0], made -% start.birth[0], 0, 0 };
        return out;
    }

    /// The places of emitter `index` where anything can be alive while the
    /// steps from `from` up to `until` run. All the others are empty, and
    /// nobody has to look at them.
    pub fn stretchOf(self: *const Instance, index: usize, from: u32, until: u32) Stretch {
        const compiled = &self.variant.compiled.emitters[index];
        const places = self.emitters[index].places;
        const ring = self.emitters[compiled.root].places;
        if (until == 0) return .{ .first = 0, .count = 0 };
        const newest = self.serialAfter(compiled.root, until - 1);
        const since = from -| compiled.lasts;
        // What the record no longer tells may have been any of them.
        const told = since == 0 or since >= self.oldestStep();
        const oldest = if (since == 0 or !told) 0 else self.serialAfter(compiled.root, since - 1);
        const made = newest -% oldest;
        if (made >= ring or ring *| compiled.shares != places) {
            return .{ .first = 0, .count = if (newest == oldest) 0 else places };
        }
        return .{ .first = (oldest % ring) * compiled.shares, .count = made * compiled.shares };
    }

    /// The numbers of emitter `index` for this instance: its seed, its places
    /// and its parent's. Where they lie in a buffer, and which picture and
    /// table are its, is for the one that keeps them.
    pub fn emitterOf(self: *const Instance, index: usize) params.Emitter {
        const compiled = &self.variant.compiled.emitters[index];
        const state = &self.emitters[index];
        var out = compiled.params;
        out.places[1] = state.places;
        out.places[2] = state.seed;
        if (compiled.parent) |above| out.parent[1] = self.emitters[above].places;
        return out;
    }

    /// How much is left of its lights, beams and marks: 1 until it is told to
    /// stop, then down to 0.
    pub fn fade(self: *const Instance) f32 {
        const at = self.stopped orelse return 1;
        if (self.cut) return 0;
        const since = @as(f32, @floatFromInt(self.steps -| at)) * params.step_seconds;
        return std.math.clamp(1 - since / fade_seconds, 0, 1);
    }

    /// About how many particles of emitter `index` are alive: those made in
    /// the last life. Known without looking at one, on every machine alike.
    pub fn expected(self: *const Instance, index: usize) u32 {
        if (self.steps == 0) return 0;
        const compiled = &self.variant.compiled.emitters[index];
        const low, const high = compiled.params.speed_life[2..4].*;
        const last = self.steps - 1;
        if (compiled.parent == null) {
            const back = @min(compile_mod.stepsOf(0.5 * (low + high)), last - self.oldestStep());
            const made = self.serialAfter(index, last) -% (if (back == last) 0 else self.serialAfter(index, last - back));
            return @min(made, self.emitters[index].places);
        }
        // Those of the root's particles that can still have one here, by how
        // long ago they were born.
        const births = self.birthsOf(index);
        const window = compile_mod.stepsOf(births.last + high);
        const slices = 24;
        var alive: f32 = 0;
        var newer = self.madeUntil(compiled.root, 0);
        for (0..slices) |slice| {
            const near: u32 = @intCast(@as(u64, window) * slice / slices);
            const far: u32 = @intCast(@as(u64, window) * (slice + 1) / slices);
            const older = self.madeUntil(compiled.root, far);
            const made: f32 = @floatFromInt(newer -% older);
            newer = older;
            if (made == 0) continue;
            const since = 0.5 * (@as(f32, @floatFromInt(near)) + @as(f32, @floatFromInt(far))) * params.step_seconds;
            alive += made * births.alive(since, low, high);
        }
        return @min(@as(u32, @intFromFloat(@round(@min(alive, 1e9)))), self.emitters[index].places);
    }

    /// Particles emitter `index` had made `back` steps before the last one;
    /// before the record begins, as many as where it begins.
    fn madeUntil(self: *const Instance, index: usize, back: u32) u32 {
        const last = self.steps - 1;
        if (back > last) return 0;
        return self.serialAfter(index, @max(last - back, self.oldestStep()));
    }

    /// When those particles of emitter `index` are born that come from one of
    /// its root's.
    fn birthsOf(self: *const Instance, index: usize) Births {
        const compiled = &self.variant.compiled.emitters[index];
        const above = compiled.parent orelse return .{};
        var out = self.birthsOf(above);
        const low, const high = self.variant.compiled.emitters[above].params.speed_life[2..4].*;
        const parent = &self.variant.definition.emitters[index].parent.?;
        const count: f32 = @floatFromInt(parent.count);
        switch (parent.on) {
            .birth => out.each *= count,
            .death => {
                out.first += low;
                out.last += high;
                out.each *= count;
            },
            .alive => {
                out.last += high;
                out.each *= parent.rate * 0.5 * (low + high);
            },
            // Nobody knows where it runs into something; once, and rather
            // late than early, is a drop of rain.
            .hit => {
                out.first += 0.5 * low;
                out.last += high;
                out.each *= count;
            },
        }
        return out;
    }
};

/// `each` particles born between `first` and `last` seconds after the one
/// they come from.
const Births = struct {
    first: f32 = 0,
    last: f32 = 0,
    each: f32 = 1,

    /// How many of them are alive `since` seconds after that one's birth, when
    /// they live for `low` to `high` seconds.
    fn alive(self: *const Births, since: f32, low: f32, high: f32) f32 {
        const looks = 4;
        var share: f32 = 0;
        for (0..looks) |look| {
            const age = since - (self.first + (self.last - self.first) * (@as(f32, @floatFromInt(look)) + 0.5) / looks);
            if (age < 0 or age >= high) continue;
            share += if (age <= low) 1 else (high - age) / (high - low);
        }
        return self.each * share / looks;
    }
};

const steps_a_day = 24 * 60 * 60 * params.steps_per_second;

pub fn product(left: [4]f32, right: [4]f32) [4]f32 {
    return .{
        left[3] * right[0] + left[0] * right[3] + left[1] * right[2] - left[2] * right[1],
        left[3] * right[1] - left[0] * right[2] + left[1] * right[3] + left[2] * right[0],
        left[3] * right[2] + left[0] * right[1] - left[1] * right[0] + left[2] * right[3],
        left[3] * right[3] - left[0] * right[0] - left[1] * right[1] - left[2] * right[2],
    };
}

pub fn distance(left: [3]f32, right: [3]f32) f32 {
    const x = left[0] - right[0];
    const y = left[1] - right[1];
    const z = left[2] - right[2];
    return @sqrt(x * x + y * y + z * z);
}

pub fn mix(left: anytype, right: @TypeOf(left), share: f32) @TypeOf(left) {
    var out = left;
    for (&out, right) |*lane, end| lane.* += (end - lane.*) * share;
    return out;
}

/// Between two quaternions, the shorter way round.
pub fn turnBetween(left: [4]f32, right: [4]f32, share: f32) [4]f32 {
    var near = right;
    if (left[0] * right[0] + left[1] * right[1] + left[2] * right[2] + left[3] * right[3] < 0) {
        for (&near) |*lane| lane.* = -lane.*;
    }
    return unitTurn(mix(left, near, share));
}

/// The turn that brings `from` to `towards`, the shortest way.
pub fn turnTo(from: [3]f32, towards: [3]f32) [4]f32 {
    const long = distance(towards, .{ 0, 0, 0 });
    if (!(long > 1e-6)) return .{ 0, 0, 0, 1 };
    const to = [3]f32{ towards[0] / long, towards[1] / long, towards[2] / long };
    const along = from[0] * to[0] + from[1] * to[1] + from[2] * to[2];
    // Straight back: half a turn round something across, for what looks along
    // the ground the upright.
    if (along < -0.99999) return unitTurn(if (@abs(from[2]) < 0.9) .{ from[1], -from[0], 0, 0 } else .{ 0, from[2], -from[1], 0 });
    return unitTurn(.{
        from[1] * to[2] - from[2] * to[1],
        from[2] * to[0] - from[0] * to[2],
        from[0] * to[1] - from[1] * to[0],
        1 + along,
    });
}

/// A quaternion one long; no turn at all when it is none.
pub fn unitTurn(turned: [4]f32) [4]f32 {
    const length = @sqrt(turned[0] * turned[0] + turned[1] * turned[1] + turned[2] * turned[2] + turned[3] * turned[3]);
    if (!(length > 1e-6) or !std.math.isFinite(length)) return .{ 0, 0, 0, 1 };
    return .{ turned[0] / length, turned[1] / length, turned[2] / length, turned[3] / length };
}

pub fn finite(place: [3]f32) bool {
    return std.math.isFinite(place[0]) and std.math.isFinite(place[1]) and std.math.isFinite(place[2]);
}

test {
    _ = @import("instance_tests.zig");
}

//! **Everything of an effect that is not a particle** (docs/EFFECTS.md ->
//! "How it runs"): its lights, marks, beams, trails, shakes and what the whole
//! picture does, at the moment that is drawn.
//!
//! All of it is worked out from the effect's record alone and nothing is kept,
//! so the same moment looks the same on every machine, and a time line that
//! jumps about shows what playing through would have shown.
const std = @import("std");
const definition_mod = @import("definition.zig");
const flashing = @import("flashing.zig");
const instance_mod = @import("instance.zig");
const params = @import("params.zig");
const random = @import("random.zig");
const sim = @import("sim.zig");

const Instance = instance_mod.Instance;
const Place = instance_mod.Place;
const Toward = definition_mod.Toward;
const mix = instance_mod.mix;

/// The dice's channels of each kind of part, a few for each.
const channel = struct {
    const light: u32 = 96;
    const shake: u32 = 128;
    const mark: u32 = 160;
    const beam: u32 = 192;
    const piece: u32 = 24;
};

/// The most times one part of a loop is on at once.
const most_turns = 8;

/// **When and where an effect is drawn**: between two of its steps, most of
/// the time.
pub const Moment = struct {
    instance: *const Instance,
    /// Seconds of its own time since it started.
    time: f32,
    /// How much of its own time the last step's end is ahead of this; below 0
    /// when that step is behind.
    back: f32,
    place: Place,
    /// How large it plays.
    size: f32,
    /// What it points at.
    aim: [3]f32,
    /// How much is left of its lights, beams and marks after a stop.
    fade: f32,

    /// `lag` seconds of the game before the end of its last tick.
    pub fn of(instance: *const Instance, lag: f32) Moment {
        const back = lag * instance.rate() - instance.owed * params.step_seconds;
        const made = @as(f32, @floatFromInt(instance.steps)) * params.step_seconds;
        const whole = placeAt(instance, back);
        return .{
            .instance = instance,
            .time = @max(made - back, 0),
            .back = back,
            .place = whole.place,
            .size = whole.size,
            .aim = whole.aim,
            .fade = instance.fade(),
        };
    }

    /// `offset`, in metres of the effect at its own size, in the world.
    pub fn at(self: *const Moment, offset: [3]f32) [3]f32 {
        return self.offsetFrom(.place, offset);
    }

    /// The same, from where the effect is or from where its target is.
    fn offsetFrom(self: *const Moment, where: Toward, offset: [3]f32) [3]f32 {
        return self.placeOf(where).of(.{ .position = .{ offset[0] * self.size, offset[1] * self.size, offset[2] * self.size } }).position;
    }

    /// How fast `particle` would go were the effect played at its own size.
    fn ownSpeed(self: *const Moment, particle: *const params.Particle) f32 {
        return particle.speed() / @max(self.size, 1e-6);
    }

    /// Where a part of it stands, turned as the effect is.
    pub fn placeOf(self: *const Moment, where: Toward) Place {
        return self.instance.placeOf(where, self.place, self.aim);
    }

    /// The times a part that comes on at `from` for `lasts` seconds (0: to the
    /// end of the time line) is on now.
    pub fn turns(self: *const Moment, from: f32, lasts: f32) Turns {
        const definition = self.instance.definition();
        const length = @max(definition.length, params.step_seconds);
        const span = if (lasts > 0) lasts else @max(length - from, params.step_seconds);
        const since = self.time - from;
        const stopped = if (self.instance.stopped) |step| @as(f32, @floatFromInt(step)) * params.step_seconds else std.math.inf(f32);
        var out: Turns = .{ .since = since, .span = span, .length = length, .stopped = stopped - from };
        if (since < 0) {
            out.left = 0;
        } else if (definition.loop) {
            const latest: u32 = @intFromFloat(@min(@floor(since / length), 1e9));
            out.pass = latest;
            out.left = @min(latest + 1, most_turns);
        }
        return out;
    }
};

/// One time a part is on.
pub const Turn = struct {
    /// Which pass of the time line it came with.
    pass: u32,
    /// Seconds since it came on, and the share of its time that is.
    since: f32,
    along: f32,
};

/// `Moment.turns`, the newest first.
pub const Turns = struct {
    since: f32,
    span: f32,
    length: f32,
    /// When the effect was told to stop, on the part's own clock.
    stopped: f32,
    pass: u32 = 0,
    left: u32 = 1,

    pub fn next(self: *Turns) ?Turn {
        while (self.left > 0) {
            const pass = self.pass;
            self.left -= 1;
            self.pass -|= 1;
            const began = @as(f32, @floatFromInt(pass)) * self.length;
            const since = self.since - began;
            if (since >= self.span) return null;
            // What had not come on when it was told to stop never does.
            if (since < 0 or began > self.stopped) continue;
            return .{ .pass = pass, .since = since, .along = since / self.span };
        }
        return null;
    }
};

const Whole = struct { place: Place, size: f32, aim: [3]f32 };

fn between(first: Whole, second: Whole, share: f32) Whole {
    return .{
        .place = .{ .position = mix(first.place.position, second.place.position, share), .turned = instance_mod.turnBetween(first.place.turned, second.place.turned, share) },
        .size = first.size + (second.size - first.size) * share,
        .aim = mix(first.aim, second.aim, share),
    };
}

fn wholeAt(instance: *const Instance, step: u32) Whole {
    const track = instance.trackAt(step);
    return .{ .place = .{ .position = track.place[0..3].*, .turned = track.turned }, .size = track.place[3], .aim = track.target[0..3].* };
}

/// Where the effect was `back` seconds of its own time before the end of its
/// last step.
fn placeAt(instance: *const Instance, back: f32) Whole {
    const now: Whole = .{ .place = instance.place, .size = instance.scale(), .aim = instance.aim };
    if (instance.steps == 0) return now;
    const last = instance.steps - 1;
    if (back <= 0) {
        // Past its last step, on the way to where it is now.
        const owed = instance.owed * params.step_seconds;
        return between(wholeAt(instance, last), now, if (owed > 1e-6) std.math.clamp(-back / owed, 0, 1) else 0);
    }
    const behind = back / params.step_seconds;
    const whole: u32 = @intFromFloat(@min(@floor(behind), 1e6));
    const oldest = instance.oldestStep();
    if (last < oldest + whole + 1) return wholeAt(instance, @min(oldest, last));
    const newer = last - whole;
    // It jumped to the newer one: there was no way between the two.
    if (instance.trackAt(newer).velocity[3] > 0) return wholeAt(instance, newer);
    return between(wholeAt(instance, newer), wholeAt(instance, newer - 1), behind - @floor(behind));
}

/// A number from 0 to 1 that wanders: another at every whole `place`, smooth
/// between.
fn wander(seed: u32, which: u32, place: f32) f32 {
    const from = @max(place, 0);
    const cell = @floor(from);
    const share = from - cell;
    const low: u32 = @intFromFloat(@min(cell, 4e9));
    const first = random.number(seed, low, which);
    const second = random.number(seed, low +% 1, which);
    return first + (second - first) * share * share * (3 - 2 * share);
}

// ─── Lights ──────────────────────────────────────────────────────────────────

/// A light as the world is lit by it.
pub const LitPlace = struct {
    position: [3]f32,
    color: [3]f32,
    intensity: f32,
    range: f32,
    shadows: bool = false,
};

/// Light number `index` of the effect at one of its turns, for eyes that take
/// `flash` of what flashes; null when it is out.
pub fn light(moment: *const Moment, index: usize, turn: Turn, flash: f32) ?LitPlace {
    const definition = moment.instance.definition();
    const part = &definition.lights[index];
    const color = part.color.sample(turn.along);
    var intensity = part.strength * part.strength_over_time.sample(turn.along) * color[3] * moment.fade;
    if (part.flicker > 0) {
        // Two of them, one quicker: a flame is not a wave.
        const which = channel.light + @as(u32, @intCast(index));
        const slow = wander(moment.instance.seed, which, moment.time * part.flicker_speed);
        const quick = wander(moment.instance.seed, which + 16, moment.time * part.flicker_speed * 2.3);
        intensity *= 1 - part.flicker * flashing.calmed(0.65 * slow + 0.35 * quick, flash);
    }
    if (part.lasts > 0 or !definition.loop) {
        const lasts = if (part.lasts > 0) part.lasts else definition.length - part.at;
        intensity *= flashing.lightShare(lasts / @max(moment.instance.rate(), 1e-3), turn.along, flash);
    }
    if (!(intensity > 1e-4)) return null;
    return .{ .position = moment.offsetFrom(part.where, part.offset), .color = color[0..3].*, .intensity = intensity, .range = part.range * moment.size, .shadows = part.shadows };
}

/// The most lights the particles of one emitter carry.
pub const most_particle_lights = 8;

/// The lights that particles of emitter `index` carry, the brightest ones, for
/// eyes that take `flash` of what flashes. The processor runs an emitter that
/// has any.
pub fn particleLights(moment: *const Moment, index: usize, out: *[most_particle_lights]LitPlace, flash: f32) usize {
    const from = &moment.instance.definition().emitters[index];
    if (from.light.strength <= 0) return 0;
    const compiled = &moment.instance.variant.compiled.emitters[index];
    const rate = @max(moment.instance.rate(), 1e-3);
    // The eight brightest, and how bright the ninth is: what goes out of the
    // list is then dark already, and nothing pops.
    var count: usize = 0;
    var next_best: f32 = 0;
    for (moment.instance.emitters[index].particles) |*particle| {
        if (!particle.isAlive() or particle.serial % from.light.one_in != 0) continue;
        const age = particle.age - moment.back;
        if (age < 0) continue;
        const along = std.math.clamp(age / particle.life, 0, 1);
        const look = params.lookAt(&compiled.params, &compiled.table, along, moment.ownSpeed(particle));
        const color = look.color;
        const bright = from.light.strength * color[3] * look.scale[1] * flashing.lightShare(particle.life / rate, along, flash);
        if (bright <= next_best) continue;
        var slot = count;
        if (count == out.len) {
            slot = 0;
            for (out[1..], 1..) |*kept, number| {
                if (kept.intensity < out[slot].intensity) slot = number;
            }
            if (bright <= out[slot].intensity) {
                next_best = bright;
                continue;
            }
            next_best = @max(next_best, out[slot].intensity);
        } else count += 1;
        var place = particle.position;
        for (&place, particle.velocity) |*lane, speed| lane.* -= speed * moment.back;
        if (from.space == .effect) place = moment.placeOf(from.where).of(.{ .position = place }).position;
        out[slot] = .{ .position = place, .color = color[0..3].*, .intensity = bright, .range = from.light.range * moment.size };
    }
    for (out[0..count]) |*one| one.intensity = (one.intensity - next_best) * moment.fade;
    return count;
}

// ─── Debris and trails ───────────────────────────────────────────────────────

/// One particle of an emitter the processor runs, as it looks at the moment.
const Shown = struct {
    particle: *const params.Particle,
    age: f32,
    /// Where it is, in the space its emitter counts in.
    position: [3]f32,
    size: f32,
    color: [4]f32,
    glow: f32,
};

/// Particle `number` of emitter `index`; null when there is nothing of it to
/// see. The same look `effects_gather.wgsl` works out for a picture's.
fn shownOf(moment: *const Moment, index: usize, number: usize) ?Shown {
    const particle = &moment.instance.emitters[index].particles[number];
    if (!particle.isAlive()) return null;
    const age = particle.age - moment.back;
    if (age < 0) return null;
    const compiled = &moment.instance.variant.compiled.emitters[index];
    const along = std.math.clamp(age / particle.life, 0, 1);
    const look = params.lookAt(&compiled.params, &compiled.table, along, moment.ownSpeed(particle));
    const scale = look.scale;
    const color = look.color;
    const from = &moment.instance.definition().emitters[index];
    const size = particle.size * scale[0];
    if (!(size > 1e-5) or !(color[3] > 0.002)) return null;
    var position = particle.position;
    for (&position, particle.velocity) |*lane, speed| lane.* -= speed * moment.back;
    const bright = 1 - from.vary * particle.own;
    return .{
        .particle = particle,
        .age = age,
        .position = position,
        .size = size,
        .color = .{ color[0] * bright, color[1] * bright, color[2] * bright, color[3] },
        .glow = from.glow * scale[1],
    };
}

/// A particle that is a thing of its own in the world (`draw: mesh`).
pub const Piece = struct {
    place: Place,
    size: f32,
    /// What its own colour is multiplied by, and how solid it is.
    color: [4]f32,
    /// The light it gives by itself.
    light: [3]f32,
};

pub fn piece(moment: *const Moment, index: usize, number: usize) ?Piece {
    const one = shownOf(moment, index, number) orelse return null;
    const serial = one.particle.serial;
    const seed = moment.instance.emitters[index].seed;
    // Each tumbles about an axis of its own.
    const height = 1 - 2 * random.number(seed, serial, channel.piece);
    const flat = @sqrt(@max(1 - height * height, 0));
    const around = std.math.tau * random.number(seed, serial, channel.piece + 1);
    const half = 0.5 * (one.particle.turn - one.particle.spin * moment.back);
    const turned: [4]f32 = .{ flat * @cos(around) * @sin(half), height * @sin(half), flat * @sin(around) * @sin(half), @cos(half) };
    const own: Place = .{ .position = one.position, .turned = turned };
    const shine = @max(one.glow - 1, 0);
    const from = &moment.instance.definition().emitters[index];
    return .{
        .place = if (from.space == .effect) moment.placeOf(from.where).of(own) else own,
        .size = one.size,
        .color = one.color,
        .light = .{ one.color[0] * shine, one.color[1] * shine, one.color[2] * shine },
    };
}

/// The points one trail has at most.
pub const most_trail_points = params.trail_samples + 2;

/// The line particle `number` of emitter `index` has drawn, its newest end
/// first and thinner towards its oldest; how many points of `out` it has.
/// `LinePoint.along` runs from 0 to 1. Where the particle stood still, one
/// point stands for all of them there; one that has stood as long as its trail
/// is has two, and both are where it is.
pub fn trail(moment: *const Moment, index: usize, number: usize, out: *[most_trail_points]LinePoint) usize {
    const one = shownOf(moment, index, number) orelse return 0;
    const instance = moment.instance;
    const from = &instance.definition().emitters[index];
    const state = &instance.emitters[index];
    const every = instance.variant.compiled.emitters[index].trail_every;
    if (every == 0 or state.trail.len == 0 or instance.steps == 0) return 0;
    const samples = state.trail[number * params.trail_samples ..][0..params.trail_samples];
    const color: [4]f32 = .{ one.color[0] * one.glow, one.color[1] * one.glow, one.color[2] * one.glow, one.color[3] };
    const in_effect = from.space == .effect;
    // What it has not lived yet it has not drawn.
    const longest = @min(from.trail, one.age);
    out[0] = .{ .place = one.position, .half = 0.5 * one.size, .color = color, .along = 0 };
    var count: usize = 1;
    // What was left out last, for it lies where the point before it does.
    var stood: ?LinePoint = null;
    var seconds: f32 = 0;
    var sample = (instance.steps - 1) / every;
    for (0..params.trail_samples) |_| {
        const step = sample * every;
        // Step `n` ended at (n + 1) steps of time.
        const since = moment.time - @as(f32, @floatFromInt(step + 1)) * params.step_seconds;
        if (since > 1e-4) {
            // What is written there from before its birth is another's.
            if (since > one.age + 1e-4) break;
            const place = samples[sample % params.trail_samples];
            // The last piece ends where the trail does, not at the next place.
            const share = if (since > longest) (longest - seconds) / @max(since - seconds, 1e-6) else 1;
            const point: LinePoint = .{ .place = mix(out[count - 1].place, place, share), .half = 0, .color = color, .along = @min(since, longest) / from.trail };
            if (distance(point.place, out[count - 1].place) > 1e-3 * one.size) {
                out[count] = point;
                count += 1;
            } else stood = point;
            seconds = since;
            if (since >= longest) break;
        }
        if (sample == 0) break;
        sample -= 1;
    }
    if (count < 2) {
        out[1] = stood orelse return 0;
        count = 2;
    }
    const whole = out[count - 1].along;
    for (out[0..count]) |*point| {
        const left = 1 - point.along / @max(whole, 1e-6);
        point.half = 0.5 * one.size * (0.15 + 0.85 * left);
        point.color[3] *= left;
        if (in_effect) point.place = moment.placeOf(from.where).of(.{ .position = point.place }).position;
    }
    return count;
}

// ─── Marks ───────────────────────────────────────────────────────────────────

/// A mark on what is there: a box whose picture falls down its own -Y.
pub const Mark = struct {
    place: Place,
    size: [3]f32,
    color: [4]f32,
    sprite: []const u8,
    /// It shines by itself.
    glows: bool,
};

/// Mark number `number` of those the effect has left; null when it is gone.
pub fn mark(moment: *const Moment, number: usize) ?Mark {
    const instance = moment.instance;
    const left = &instance.marks[number];
    const definition = instance.definition();
    if (left.step == 0 or left.part >= definition.decals.len) return null;
    const part = &definition.decals[left.part];
    const since = moment.time - @as(f32, @floatFromInt(left.step - 1)) * params.step_seconds;
    const stays = if (part.stays > 0) part.stays else @max(definition.length - part.at, params.step_seconds);
    if (since < 0 or since >= stays) return null;
    var solid = moment.fade;
    if (part.fade_in > 0) solid *= std.math.clamp(since / part.fade_in, 0, 1);
    if (part.fade_out > 0) solid *= std.math.clamp((stays - since) / part.fade_out, 0, 1);
    var color = part.color.sample(since / stays);
    color[3] *= solid;
    if (!(color[3] > 0.002)) return null;
    if (part.glow > 0) for (color[0..3]) |*lane| {
        lane.* *= part.glow;
    };
    const which = channel.mark + 2 * @as(u32, left.part);
    const across = part.size.at(random.number(instance.seed, left.step, which)) * left.size;
    const angle = std.math.degreesToRadians(part.turn.at(random.number(instance.seed, left.step, which + 1)) + part.spin * since);
    const offset: [3]f32 = .{ part.offset[0] * left.size, part.offset[1] * left.size, part.offset[2] * left.size };
    return .{
        .place = left.place.of(.{ .position = offset, .turned = .{ 0, @sin(angle / 2), 0, @cos(angle / 2) } }),
        // It reaches as far up as down: the ground is rarely where a file
        // thinks it is.
        .size = .{ across, 2 * part.depth * left.size, across },
        .color = color,
        .sprite = part.sprite.slice(),
        .glows = part.glow > 0,
    };
}

// ─── Shakes and the whole picture ────────────────────────────────────────────

/// How a camera is thrown about: metres to its right and up, and how far it is
/// turned about where it looks, in radians.
pub const Shaken = struct {
    right: f32 = 0,
    up: f32 = 0,
    turn: f32 = 0,

    pub fn still(self: *const Shaken) bool {
        return self.right == 0 and self.up == 0 and self.turn == 0;
    }
};

/// Swings a second.
const shake_speed = 17;

/// Add what the effect does to a camera at `eye`.
pub fn shake(moment: *const Moment, eye: [3]f32, out: *Shaken) void {
    const away = distance(moment.place.position, eye);
    for (moment.instance.definition().shakes, 0..) |*part, index| {
        if (away >= part.reach * moment.size) continue;
        var turns = moment.turns(part.at, part.lasts);
        while (turns.next()) |turn| {
            const near = 1 - away / (part.reach * moment.size);
            const left = 1 - turn.along;
            const throw = part.strength * near * near * left * left * moment.fade;
            const which = channel.shake + 3 * @as(u32, @intCast(index));
            const seed = moment.instance.seed +% turn.pass;
            const swing = turn.since * shake_speed;
            out.right += throw * (2 * wander(seed, which, swing) - 1);
            out.up += throw * (2 * wander(seed, which + 1, swing) - 1);
            out.turn += throw * 0.12 * (2 * wander(seed, which + 2, swing) - 1);
        }
    }
}

/// What the whole picture does.
pub const Veil = struct {
    color: [3]f32,
    flash: f32,
    edge: f32,
    tint: f32,
    grey: f32,
    blur: f32,
    split: f32,
    /// Where the effect is: what a blur runs away from.
    middle: [3]f32,
    /// How much of the flash is shown, in what is seen: whoever looks may have
    /// asked for less.
    share: f32 = 1,
};

/// Screen effect number `index` for a camera at `eye`; null when it does not
/// show.
pub fn veil(moment: *const Moment, index: usize, turn: Turn, eye: [3]f32) ?Veil {
    const part = &moment.instance.definition().screens[index];
    const reach = part.reach * moment.size;
    const away = distance(moment.place.position, eye);
    if (away >= reach) return null;
    const far = away / reach;
    const strength = part.over_time.sample(turn.along) * (1 - far * far) * moment.fade * part.color[3];
    if (!(strength > 0.002)) return null;
    return .{
        .color = part.color[0..3].*,
        .flash = @min(part.flash * strength, 1),
        .edge = @min(part.edge * strength, 1),
        .tint = @min(part.tint * strength, 1),
        .grey = @min(part.grey * strength, 1),
        .blur = @min(part.blur * strength, 1),
        .split = @min(part.split * strength, 1),
        .middle = moment.place.position,
    };
}

pub fn distance(left: [3]f32, right: [3]f32) f32 {
    const x = left[0] - right[0];
    const y = left[1] - right[1];
    const z = left[2] - right[2];
    return @sqrt(x * x + y * y + z * z);
}

// ─── Beams ───────────────────────────────────────────────────────────────────

/// One point of a line that faces the camera.
pub const LinePoint = struct {
    place: [3]f32,
    /// Half its width there.
    half: f32,
    /// Its light there, `glow` in it, and how solid it is.
    color: [4]f32,
    /// How far from its start: metres for a beam, a share for a trail.
    along: f32,
};

pub const most_line_points = 65;

/// Strand `strand` of beam `index`, and with `branch` (from 1) one of its side
/// branches; how many points of `out` it has.
pub fn beam(moment: *const Moment, index: usize, turn: Turn, strand: u32, branch: u32, out: *[most_line_points]LinePoint) usize {
    const part = &moment.instance.definition().beams[index];
    const from = moment.at(part.from);
    const to = if (part.toward == .target) moment.aim else moment.at(part.to);
    const reach = distance(from, to);
    const shown = part.fade_over_time.sample(turn.along) * moment.fade;
    if (reach < 1e-4 or shown <= 0.002) return 0;
    // Each strike takes a new path, bright at first.
    const strike = if (part.jagged > 0 and part.strikes > 0) turn.since * part.strikes else 0;
    const seed = random.hash(moment.instance.seed +% turn.pass *% 7919 +% @as(u32, @intFromFloat(@min(@floor(strike), 4e9))) *% 104729 +% strand *% 1299709 +% @as(u32, @intCast(index)) *% 15485863);
    const bright = part.glow * (if (part.jagged > 0 and part.strikes > 0) 1 - 0.5 * (strike - @floor(strike)) else 1);
    const width = part.width * part.width_over_time.sample(turn.along) * moment.size;
    const path: Path = .{ .from = from, .to = to, .reach = reach, .jagged = part.jagged, .sag = part.sag * moment.size, .kinks = part.kinks, .seed = seed };
    const pieces = @min(part.kinks, most_line_points - 1);
    if (branch == 0) {
        for (out[0 .. pieces + 1], 0..) |*point, number| {
            const share = @as(f32, @floatFromInt(number)) / @as(f32, @floatFromInt(pieces));
            const color = part.color.sample(share);
            point.* = .{
                .place = path.at(share),
                .half = 0.5 * width * part.width_along.sample(share),
                .color = .{ color[0] * bright, color[1] * bright, color[2] * bright, color[3] * shown },
                .along = share * reach,
            };
        }
        return pieces + 1;
    }
    // A branch leaves the path part of the way along it and wanders off.
    const which = channel.beam + 8 * branch;
    const start = 0.12 + 0.68 * random.number(seed, branch, which);
    const root = path.at(start);
    const ahead = path.at(@min(start + 0.12, 1));
    var way: [3]f32 = undefined;
    for (&way, ahead, root) |*lane, end, begin| lane.* = end - begin;
    const long = reach * (1 - start) * (0.3 + 0.4 * random.number(seed, branch, which + 1));
    const forward = unit(way);
    const side = acrossOf(forward);
    const around = std.math.tau * random.number(seed, branch, which + 2);
    const lean = 0.45 + 0.6 * random.number(seed, branch, which + 3);
    var tip: [3]f32 = undefined;
    for (&tip, 0..) |*lane, axis| {
        lane.* = root[axis] + long * (forward[axis] + lean * (side[0][axis] * @cos(around) + side[1][axis] * @sin(around)));
    }
    const off: Path = .{ .from = root, .to = tip, .reach = distance(root, tip), .jagged = part.jagged, .kinks = part.kinks, .seed = random.hash(seed +% branch) };
    const small = @max(pieces / 2, 2);
    for (out[0 .. small + 1], 0..) |*point, number| {
        const share = @as(f32, @floatFromInt(number)) / @as(f32, @floatFromInt(small));
        const color = part.color.sample(start + (1 - start) * share);
        const left = 1 - share;
        point.* = .{
            .place = off.at(share),
            .half = 0.5 * width * part.width_along.sample(start) * 0.6 * (0.25 + 0.75 * left),
            .color = .{ color[0] * bright * 0.7, color[1] * bright * 0.7, color[2] * bright * 0.7, color[3] * shown * left },
            .along = share * off.reach,
        };
    }
    return small + 1;
}

/// The way a beam takes.
const Path = struct {
    from: [3]f32,
    to: [3]f32,
    reach: f32,
    jagged: f32,
    sag: f32 = 0,
    kinks: u32,
    seed: u32,

    fn at(self: *const Path, share: f32) [3]f32 {
        var out = mix(self.from, self.to, share);
        if (self.sag != 0) out[1] -= self.sag * 4 * share * (1 - share);
        if (self.jagged <= 0) return out;
        var way: [3]f32 = undefined;
        for (&way, self.to, self.from) |*lane, end, begin| lane.* = end - begin;
        const side = acrossOf(unit(way));
        const off = zigzag(self.seed, share, std.math.log2_int_ceil(u32, @max(self.kinks, 2)));
        for (&out, 0..) |*lane, axis| lane.* += self.jagged * self.reach * (side[0][axis] * off[0] + side[1][axis] * off[1]);
        return out;
    }
};

/// How far off its line lightning is `share` of the way along it: the middle
/// moves aside, then the middle of each half by about half as much, and so on.
/// Nothing at the ends.
fn zigzag(seed: u32, share: f32, levels: u32) [2]f32 {
    var out: [2]f32 = .{ 0, 0 };
    var reach: f32 = 0.8;
    for (0..@min(levels, 7)) |level| {
        const pieces = @as(u32, 2) << @intCast(level);
        const place = std.math.clamp(share, 0, 1) * @as(f32, @floatFromInt(pieces));
        const low = @min(@as(u32, @intFromFloat(place)), pieces - 1);
        const part = place - @as(f32, @floatFromInt(low));
        // The corners with an odd number are this level's own.
        const own = if (low % 2 == 1) low else low + 1;
        const weight = if (low % 2 == 1) 1 - part else part;
        for (&out, 0..) |*lane, axis| {
            lane.* += reach * weight * (2 * random.number(seed, (@as(u32, 1) << @intCast(level + 1)) + own, @intCast(axis)) - 1);
        }
        reach *= 0.54;
    }
    return out;
}

/// Two directions that stand square on `forward`, which is one long.
fn acrossOf(forward: [3]f32) [2][3]f32 {
    const first: [4]f32, const second: [4]f32 = sim.frameOf(.{ forward[0], forward[1], forward[2], 0 });
    return .{ first[0..3].*, second[0..3].* };
}

fn unit(vector: [3]f32) [3]f32 {
    const long = @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
    if (!(long > 1e-9)) return .{ 0, 1, 0 };
    return .{ vector[0] / long, vector[1] / long, vector[2] / long };
}

// ─── Ribbons ─────────────────────────────────────────────────────────────────

/// One line across a band: what a blade was at one moment.
pub const BandPoint = struct {
    from: [3]f32,
    to: [3]f32,
    color: [4]f32,
    /// 0 at the newest end, 1 at the oldest.
    age: f32,
};

pub const most_band_points = 256;

/// The times ribbon `index` shows: while it is on, and for as long after as
/// its path stays.
pub fn ribbonTurns(moment: *const Moment, index: usize) Turns {
    const definition = moment.instance.definition();
    const part = &definition.ribbons[index];
    const lasts = if (part.lasts > 0) part.lasts else @max(definition.length - part.at, params.step_seconds);
    return moment.turns(part.at, lasts + part.seconds);
}

/// The band ribbon `index` has left; how many points of `out` it has.
pub fn ribbon(moment: *const Moment, index: usize, turn: Turn, out: *[most_band_points]BandPoint) usize {
    const instance = moment.instance;
    const part = &instance.definition().ribbons[index];
    if (instance.steps < 2 or moment.fade <= 0) return 0;
    const length = instance.definition().length;
    const lasts = if (part.lasts > 0) part.lasts else @max(length - part.at, params.step_seconds);
    // What it leaves after its end, or after a stop, is what is oldest.
    var newest = @max(turn.since - lasts, 0);
    if (instance.stopped) |step| newest = @max(newest, moment.time - @as(f32, @floatFromInt(step)) * params.step_seconds);
    const oldest = @min(turn.since, part.seconds);
    if (oldest <= newest) return 0;
    const between_steps = params.step_seconds / @as(f32, @floatFromInt(@max(part.smooth, 1)));
    const wanted = @ceil((oldest - newest) / between_steps);
    const pieces: usize = @intFromFloat(std.math.clamp(wanted, 1, most_band_points - 1));
    for (out[0 .. pieces + 1], 0..) |*point, number| {
        const share = @as(f32, @floatFromInt(number)) / @as(f32, @floatFromInt(pieces));
        const seconds = newest + (oldest - newest) * share;
        const age = seconds / part.seconds;
        const edges = edgesAt(moment, part, seconds) orelse return if (number < 2) 0 else number;
        const color = part.color.sample(age);
        const left = std.math.clamp(part.width_over_age.sample(age), 0, 4);
        point.* = .{
            .from = mix(edges[1], edges[0], left),
            .to = edges[1],
            .color = .{ color[0] * part.glow, color[1] * part.glow, color[2] * part.glow, color[3] * moment.fade },
            .age = age,
        };
    }
    return pieces + 1;
}

/// Both edges of a ribbon `seconds` before the moment, on a smooth line
/// through where they were at the steps around it; null past a jump.
fn edgesAt(moment: *const Moment, part: *const definition_mod.Ribbon, seconds: f32) ?[2][3]f32 {
    const instance = moment.instance;
    // Step `n` ended at (n + 1) steps of time.
    const place = (moment.time - seconds) * params.steps_per_second - 1;
    const last: f32 = @floatFromInt(instance.steps - 1);
    if (place >= last) {
        const share = std.math.clamp((place - last) / @max(instance.owed, 1e-4), 0, 1);
        const edge = edgesOf(part, wholeAt(instance, instance.steps - 1));
        if (instance.owed < 1e-4) return edge;
        const now = edgesOf(part, .{ .place = instance.place, .size = instance.scale(), .aim = instance.aim });
        return .{ mix(edge[0], now[0], share), mix(edge[1], now[1], share) };
    }
    const oldest = instance.oldestStep();
    const low_place = @max(@floor(place), @as(f32, @floatFromInt(oldest)));
    const low: u32 = @intFromFloat(low_place);
    if (instance.trackAt(low + 1).velocity[3] > 0) return null;
    const share = std.math.clamp(place - low_place, 0, 1);
    const second = edgesOf(part, wholeAt(instance, low));
    const third = edgesOf(part, wholeAt(instance, low + 1));
    const first = if (low > oldest and !(instance.trackAt(low).velocity[3] > 0)) edgesOf(part, wholeAt(instance, low - 1)) else null;
    const fourth = if (low + 2 < instance.steps and !(instance.trackAt(low + 2).velocity[3] > 0)) edgesOf(part, wholeAt(instance, low + 2)) else null;
    var out: [2][3]f32 = undefined;
    for (&out, 0..) |*edge, which| for (edge, 0..) |*lane, axis| {
        const start = second[which][axis];
        const end = third[which][axis];
        // Past an end the bend goes on as it was: without that, the newest
        // piece of a fast swing would be flat.
        const early = if (first) |known| known[which][axis] else if (fourth) |known| 3 * start - 3 * end + known[which][axis] else 2 * start - end;
        const late = if (fourth) |known| known[which][axis] else if (first) |known| 3 * end - 3 * start + known[which][axis] else 2 * end - start;
        lane.* = through(early, start, end, late, share);
    };
    return out;
}

fn edgesOf(part: *const definition_mod.Ribbon, whole: Whole) [2][3]f32 {
    const size = whole.size;
    return .{
        whole.place.of(.{ .position = .{ part.from[0] * size, part.from[1] * size, part.from[2] * size } }).position,
        whole.place.of(.{ .position = .{ part.to[0] * size, part.to[1] * size, part.to[2] * size } }).position,
    };
}

/// A smooth line through four numbers, between the second and the third
/// (Catmull and Rom, 1974).
fn through(first: f32, second: f32, third: f32, fourth: f32, share: f32) f32 {
    const square = share * share;
    return 0.5 * (2 * second + (third - first) * share + (2 * first - 5 * second + 4 * third - fourth) * square + (3 * second - first - 3 * third + fourth) * square * share);
}

test {
    _ = @import("parts_tests.zig");
}

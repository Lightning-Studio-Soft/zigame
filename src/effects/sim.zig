//! **One emitter, one step** (docs/EFFECTS.md -> "How it runs"): particles
//! are born, pushed about, stopped by what they hit and gone at the end of
//! their life. `shaders/effects_sim.wgsl` does the same on the graphics card,
//! line for line; what only the processor can ask (the game's colliders, a
//! skeleton) is a hook here.
//!
//! No particle depends on another of its own emitter, on the order they are
//! stepped in or on what was rolled before: a particle is its emitter's seed,
//! its number and the steps since its birth.
const std = @import("std");
const math = @import("../math/vec.zig");
const params_mod = @import("params.zig");
const definition_mod = @import("definition.zig");
const random = @import("random.zig");
const noise = @import("noise.zig");

const Vec = math.Vec;
const Particle = params_mod.Particle;
const Emitter = params_mod.Emitter;
const Step = params_mod.Step;
const Table = params_mod.Table;
const SurfacePoint = params_mod.SurfacePoint;
const channel = random.channel;

/// What a ray met.
pub const Hit = struct {
    /// How far along the asked path, 0..1.
    share: f32,
    normal: [3]f32,
};

/// Asked for `collide: physics`: the first solid thing between two places.
pub const Raycast = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, from: [3]f32, to: [3]f32) ?Hit,
};

/// Something that happened to a particle.
pub const Event = struct {
    serial: u32,
    /// Where, in the space its emitter counts in.
    position: [3]f32,
    /// For a hit, the way out of what it ran into, and which of its hits it is.
    normal: [3]f32 = .{ 0, 1, 0 },
    hits: u32 = 0,
};

/// What happened to the particles of one emitter in one step, for who plays
/// another effect there; what does not fit is left out.
pub const Events = struct {
    on: definition_mod.PlayOn,
    list: []Event,
    count: usize = 0,

    fn note(self: *Events, event: Event) void {
        if (self.count == self.list.len) return;
        self.list[self.count] = event;
        self.count += 1;
    }
};

/// Everything one step of one emitter reads.
pub const Context = struct {
    emitter: *const Emitter,
    table: *const Table,
    step: *const Step,
    /// The parent's particles, stepped already; empty without a parent.
    parent: []const Particle = &.{},
    /// Where a `mesh` or `skeleton` shape starts particles, in the effect's
    /// own space.
    points: []const SurfacePoint = &.{},
    raycast: ?Raycast = null,
    /// Where what happens to them is written down, when somebody asks.
    events: ?*Events = null,

    fn asked(self: *const Context, on: definition_mod.PlayOn) ?*Events {
        const events = self.events orelse return null;
        return if (events.on == on) events else null;
    }
};

/// How fast a hit has to be to count as one, in metres per second: a pebble
/// lying still is not hitting the floor sixty times a second.
pub const least_impact: f32 = 0.6;

inline fn vec(from: [3]f32) Vec {
    return .{ from[0], from[1], from[2], 0 };
}

inline fn vecOf(from: [4]f32) Vec {
    return .{ from[0], from[1], from[2], 0 };
}

inline fn lanes(from: Vec) [3]f32 {
    return .{ from[0], from[1], from[2] };
}

inline fn dot(left: Vec, right: Vec) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

inline fn cross(left: Vec, right: Vec) Vec {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
        0,
    };
}

inline fn length(value: Vec) f32 {
    return @sqrt(dot(value, value));
}

/// `value` turned by the quaternion `turned`.
pub fn rotate(turned: [4]f32, value: Vec) Vec {
    const axis = vecOf(turned);
    const twice = cross(axis, value) * math.splat(2);
    return value + twice * math.splat(turned[3]) + cross(axis, twice);
}

/// `value` turned back.
pub fn unrotate(turned: [4]f32, value: Vec) Vec {
    return rotate(.{ -turned[0], -turned[1], -turned[2], turned[3] }, value);
}

/// Two directions across `forward` (one long), so the three stand square.
pub fn frameOf(forward: Vec) struct { Vec, Vec } {
    // J. Duff et al., "Building an Orthonormal Basis, Revisited", 2017.
    const sign: f32 = if (forward[2] >= 0) 1 else -1;
    const first = -1 / (sign + forward[2]);
    const second = forward[0] * forward[1] * first;
    return .{
        .{ 1 + sign * forward[0] * forward[0] * first, sign * second, -sign * forward[0], 0 },
        .{ second, sign + forward[1] * forward[1] * first, -forward[1], 0 },
    };
}

const Start = struct { place: Vec, away: Vec, tilt: f32, around: f32 };

/// Where in its shape particle `serial` starts, which way is out there, and
/// for a cone how far it leans.
fn startOf(context: *const Context, seed: u32, serial: u32) Start {
    const emitter = context.emitter;
    const kind = std.enums.fromInt(definition_mod.ShapeKind, emitter.kinds[0]) orelse .point;
    const first = random.number(seed, serial, channel.place_a);
    const second = random.number(seed, serial, channel.place_b);
    const third = random.number(seed, serial, channel.place_c);
    const radius = emitter.shape[0];
    const inner = emitter.shape[1];
    const forward = vecOf(emitter.direction);
    const cone = random.number(seed, serial, channel.cone);
    const around = random.number(seed, serial, channel.around) * std.math.tau;
    // Even over the cap of a ball `spread` wide.
    const spread_cos = 1 - cone * (1 - @cos(emitter.shape[3]));
    const tilt = std.math.acos(std.math.clamp(spread_cos, -1, 1));
    // Every way evenly: a direction for shapes that have none of their own.
    const height = 1 - 2 * first;
    const flat = @sqrt(@max(1 - height * height, 0));
    const every: Vec = .{ flat * @cos(second * std.math.tau), height, flat * @sin(second * std.math.tau), 0 };
    switch (kind) {
        .point => return .{ .place = math.splat(0), .away = every, .tilt = tilt, .around = around },
        .line => return .{ .place = vecOf(emitter.extent) * math.splat(first), .away = every, .tilt = tilt, .around = around },
        .disc, .ring, .cone => {
            const side, const up = frameOf(forward);
            const angle = first * emitter.shape[2];
            const out = side * math.splat(@cos(angle)) + up * math.splat(@sin(angle));
            const share = if (kind == .ring) 1 - inner * second else @sqrt(inner * inner + (1 - inner * inner) * second);
            return .{
                .place = out * math.splat(radius * share),
                .away = out,
                .tilt = if (kind == .cone) emitter.shape[3] * share else tilt,
                .around = if (kind == .cone) angle else around,
            };
        },
        .sphere => {
            const hole = inner * inner * inner;
            const share = std.math.cbrt(hole + (1 - hole) * third);
            return .{ .place = every * math.splat(radius * share), .away = every, .tilt = tilt, .around = around };
        },
        .shell => return .{ .place = every * math.splat(radius), .away = every, .tilt = tilt, .around = around },
        .box => {
            const place: Vec = .{ (first - 0.5) * emitter.extent[0], (second - 0.5) * emitter.extent[1], (third - 0.5) * emitter.extent[2], 0 };
            const reach = length(place);
            return .{ .place = place, .away = if (reach > 1e-5) place * math.splat(1 / reach) else every, .tilt = tilt, .around = around };
        },
        .mesh, .skeleton => {
            if (context.points.len == 0) return .{ .place = math.splat(0), .away = every, .tilt = tilt, .around = around };
            const count: f32 = @floatFromInt(context.points.len);
            const point = &context.points[@min(@as(usize, @intFromFloat(first * count)), context.points.len - 1)];
            if (kind == .skeleton) {
                const off = every * math.splat(radius * std.math.cbrt(third));
                return .{ .place = vec(point.position) + off, .away = every, .tilt = tilt, .around = around };
            }
            // Anywhere on the skin between this place and the next.
            const normal = vec(point.normal);
            const side, const up = frameOf(normal);
            const angle = second * std.math.tau;
            const off = (side * math.splat(@cos(angle)) + up * math.splat(@sin(angle))) * math.splat(0.5 * point.apart * @sqrt(third));
            const grown: Vec = .{ emitter.extent[0], emitter.extent[1], emitter.extent[2], 0 };
            // A skin that is stretched one way leans the other way.
            const thin: Vec = .{ grownBack(grown[0]), grownBack(grown[1]), grownBack(grown[2]), 0 };
            const away = normal * thin;
            const reach = length(away);
            return .{ .place = (vec(point.position) + off) * grown, .away = if (reach > 1e-9) away * math.splat(1 / reach) else normal, .tilt = tilt, .around = around };
        },
    }
}

inline fn grownBack(scale: f32) f32 {
    return 1 / (if (@abs(scale) > 1e-6) scale else 1e-6);
}

/// Particle `serial`, just born: `share` of the way through this step, on the
/// effect's own path; or, with `at`, where a parent's particle is.
fn birth(context: *const Context, serial: u32, share: f32, at: ?*const Particle) Particle {
    const emitter = context.emitter;
    const step = context.step;
    const seed = emitter.places[2];
    const scale = step.place[3];
    const start = startOf(context, seed, serial);
    // The way it goes: off the emitter's direction by its tilt, then as far
    // outwards as the file asks.
    const forward = vecOf(emitter.direction);
    const side, const up = frameOf(forward);
    const lean = side * math.splat(@cos(start.around)) + up * math.splat(@sin(start.around));
    const aimed = forward * math.splat(@cos(start.tilt)) + lean * math.splat(@sin(start.tilt));
    const outward = emitter.offset[3];
    var way = aimed * math.splat(1 - outward) + start.away * math.splat(outward);
    const reach = length(way);
    way = if (reach > 1e-5) way * math.splat(1 / reach) else forward;
    const speed = lerp(emitter.speed_life[0], emitter.speed_life[1], random.number(seed, serial, channel.speed)) * scale;
    const effect_space = emitter.places[3] & params_mod.flag_effect_space != 0;
    var place = (vecOf(emitter.offset) + start.place) * math.splat(scale);
    var velocity = way * math.splat(speed);
    if (!effect_space) {
        velocity = rotate(step.turned, velocity);
        if (at) |parent| {
            place = vec(parent.position) + rotate(step.turned, place);
            velocity += vec(parent.velocity) * math.splat(emitter.direction[3]);
        } else {
            const now = vecOf(step.place);
            const before = vecOf(step.before);
            place = before + (now - before) * math.splat(share) + rotate(step.turned, place);
            velocity += vecOf(step.velocity) * math.splat(emitter.direction[3]);
        }
    } else if (at) |parent| {
        place += vec(parent.position);
        velocity += vec(parent.velocity) * math.splat(emitter.direction[3]);
    }
    const since = step.velocity[3] * (1 - share);
    return .{
        .position = lanes(place + velocity * math.splat(since)),
        .age = since,
        .velocity = lanes(velocity),
        .life = @max(lerp(emitter.speed_life[2], emitter.speed_life[3], random.number(seed, serial, channel.life)), 0.001),
        .size = lerp(emitter.size_turn[0], emitter.size_turn[1], random.number(seed, serial, channel.size)) * scale,
        .turn = lerp(emitter.size_turn[2], emitter.size_turn[3], random.number(seed, serial, channel.turn)),
        .spin = lerp(emitter.motion[0], emitter.motion[1], random.number(seed, serial, channel.spin)),
        .own = random.number(seed, serial, channel.own),
        .serial = serial,
        .flags = params_mod.born,
        .travelled = length(velocity) * since,
    };
}

inline fn lerp(low: f32, high: f32, share: f32) f32 {
    return low + (high - low) * share;
}

/// What the forces make of a particle's way in one step.
const Pushed = struct {
    velocity: Vec,
    /// Radians a second its way bends by: about each vortex's axis, in all.
    turning: Vec,
    /// A pull has taken it in.
    taken: bool,
};

/// The push of every force on a particle at `place` that moves at `start`,
/// for `seconds`.
fn push(context: *const Context, place: Vec, start: Vec, along: f32, seconds: f32) Pushed {
    const emitter = context.emitter;
    const step = context.step;
    const scale = step.place[3];
    const effect_space = emitter.places[3] & params_mod.flag_effect_space != 0;
    // The world's down, in the space the particle's numbers are in.
    var down: Vec = .{ 0, -emitter.motion[2] * scale, 0, 0 };
    if (effect_space) down = unrotate(step.turned, down);
    var velocity = start + down * math.splat(seconds);
    // How it turns, for each metre a second along x, y and z: known for good
    // only when every force has had its say about how fast it goes.
    var turns: [3]Vec = @splat(math.splat(0));
    var taken = false;
    const count = @min(emitter.refer[1], definition_mod.max_forces);
    if (count > 0) {
        const near = params_mod.readTable(context.table, params_mod.row_forces, along);
        const far = params_mod.readTable(context.table, params_mod.row_forces_more, along);
        for (emitter.forces[0..count], 0..) |*force, index| {
            const over_life = if (index < 4) near[index] else far[index - 4];
            const kind = std.enums.fromInt(definition_mod.ForceKind, force.kind[0]) orelse continue;
            const strength = force.amount[0] * over_life;
            const grip = 1 - @exp(-force.amount[1] * seconds);
            var middle = vecOf(force.at) * math.splat(scale);
            var axis = vecOf(force.axis);
            if (!effect_space) {
                middle = vecOf(step.place) + rotate(step.turned, middle);
                axis = rotate(step.turned, axis);
            }
            if (force.kind[2] == @backingInt(definition_mod.Toward.target)) {
                middle = vecOf(step.target);
                if (effect_space) middle = unrotate(step.turned, middle - vecOf(step.place));
            }
            const from_middle = place - middle;
            const reach = force.amount[2] * scale;
            const distance = length(from_middle);
            const fade = if (reach > 0) std.math.clamp(1 - distance / reach, 0, 1) else 1;
            switch (kind) {
                .push => velocity += axis * math.splat(strength * scale * seconds * fade),
                .wind => {
                    // Gusts: two slow waves across the place and the time.
                    const wave = @sin(step.before[3] * 1.7 + place[0] * 0.35 + place[2] * 0.2) * @sin(step.before[3] * 0.63 + place[2] * 0.27);
                    const blow = 1 - force.more[2] * (0.5 - 0.5 * wave);
                    velocity += (axis * math.splat(strength * blow * scale) - velocity) * math.splat(grip * fade);
                },
                .vortex => {
                    const along_axis = axis * math.splat(dot(from_middle, axis));
                    const out = from_middle - along_axis;
                    const off = length(out);
                    if (off > 1e-4) {
                        const outward = out * math.splat(1 / off);
                        const round = cross(axis, outward);
                        const air = round * math.splat(strength * scale) -
                            outward * math.splat(force.more[0] * over_life * scale) +
                            axis * math.splat(force.more[1] * over_life * scale);
                        const turned_fade = if (reach > 0) std.math.clamp(1 - off / reach, 0, 1) else 1;
                        velocity += (air - velocity) * math.splat(grip * turned_fade);
                        // Air that turns holds what it carries on its circle:
                        // as many radians as it goes round in metres, over
                        // the circle's radius.
                        const share = lanes(round * math.splat(turned_fade / off));
                        for (&turns, share) |*turn, radians| turn.* += axis * math.splat(radians);
                    }
                },
                .noise => {
                    const width = @max(force.at[3] * scale, 1e-4);
                    const air = noise.curl(lanes(place / math.splat(width)), step.before[3] * force.axis[3], emitter.places[2] +% @as(u32, @intCast(index)), force.kind[1]);
                    velocity += vec(air) * math.splat(strength * scale * seconds);
                },
                .pull => {
                    if (distance > 1e-4) velocity -= from_middle * math.splat(strength * scale * seconds * fade / distance);
                    if (force.amount[3] > 0 and distance < force.amount[3] * scale) taken = true;
                },
            }
        }
    }
    // The weather's wind takes it along till it is as fast that way; how it
    // rises and turns is its own. (What keeps its place has no drift here: it
    // leans, `Instance.leanIn`.)
    const drift = emitter.contact[3];
    const windy = length(vecOf(step.wind));
    if (drift > 0 and windy > 0) {
        const air = vecOf(step.wind) * math.splat(1 / windy);
        velocity += air * math.splat(@max(windy - dot(velocity, air), 0) * (1 - @exp(-drift * seconds)));
    }
    velocity *= math.splat(@exp(-emitter.motion[3] * seconds));
    return .{
        .velocity = velocity,
        .turning = turns[0] * math.splat(velocity[0]) + turns[1] * math.splat(velocity[1]) + turns[2] * math.splat(velocity[2]),
        .taken = taken,
    };
}

/// The way a particle goes in `seconds` while its velocity turns by `turning`
/// radians a second: an arc, exact for a step of any length, so what goes
/// round comes out on its own circle. `velocity` is the turned one after it.
fn goRound(velocity: *Vec, turning: Vec, seconds: f32) Vec {
    const rate = length(turning);
    const angle = rate * seconds;
    if (angle < 1e-5) return velocity.* * math.splat(seconds);
    const about = turning * math.splat(1 / rate);
    const across = cross(about, velocity.*);
    const twice = cross(about, across);
    // Whole turns taken off: a card's sine of a large angle is worth little.
    const half = 0.5 * (angle - std.math.tau * @round(angle / std.math.tau));
    const sine = 2 * @sin(half) * @cos(half);
    const versine = 2 * @sin(half) * @sin(half);
    const way = (velocity.* + across * math.splat(versine / angle) + twice * math.splat(1 - sine / angle)) * math.splat(seconds);
    velocity.* += across * math.splat(sine) + twice * math.splat(versine);
    return way;
}

/// Stop a particle at what it ran into on the way from `before` to `place`.
fn collide(context: *const Context, particle: *Particle, before: Vec, place: *Vec, velocity: *Vec) void {
    const emitter = context.emitter;
    const kind = std.enums.fromInt(definition_mod.Collide, emitter.kinds[1]) orelse .none;
    if (kind == .none or emitter.places[3] & params_mod.flag_effect_space != 0) return;
    const met: Hit = switch (kind) {
        .none => return,
        .physics => if (context.raycast) |ray| ray.call(ray.ctx, lanes(before), lanes(place.*)) orelse return else return,
        // The processor sees no screen: its ground stands in for it.
        .ground, .screen => ground: {
            const height = context.step.target[3];
            if (place[1] > height or velocity[1] >= 0) return;
            const fall = before[1] - place[1];
            const share = if (fall > 1e-6) std.math.clamp((before[1] - height) / fall, 0, 1) else 0;
            break :ground .{ .share = share, .normal = .{ 0, 1, 0 } };
        },
    };
    strike(context, particle, before, place, velocity, met);
}

/// What a hit does: bounce, stick or die, and the event the children see.
fn strike(context: *const Context, particle: *Particle, before: Vec, place: *Vec, velocity: *Vec, met: Hit) void {
    const emitter = context.emitter;
    const normal = vec(met.normal);
    const into = -dot(velocity.*, normal);
    place.* = before + (place.* - before) * math.splat(met.share) + normal * math.splat(0.002);
    if (into > least_impact) {
        const hits = (particle.flags >> params_mod.hits_shift) & 255;
        particle.flags = (particle.flags & ~(@as(u32, 255) << params_mod.hits_shift)) | (@as(u32, @min(hits + 1, 255)) << params_mod.hits_shift) | params_mod.hit;
        if (context.asked(.hit)) |events| events.note(.{ .serial = particle.serial, .position = lanes(place.*), .normal = met.normal, .hits = hits + 1 });
    }
    switch (std.enums.fromInt(definition_mod.OnHit, emitter.kinds[2]) orelse .bounce) {
        .bounce => {
            const along = velocity.* + normal * math.splat(into);
            const back = if (into > least_impact) emitter.contact[0] * into else 0;
            velocity.* = along * math.splat(emitter.contact[1]) + normal * math.splat(@max(back, 0));
        },
        .stick => {
            velocity.* = math.splat(0);
            particle.flags |= params_mod.stuck;
        },
        .die => particle.age = particle.life,
    }
}

/// One step of a particle that is alive.
fn live(context: *const Context, particle: *Particle) void {
    const seconds = context.step.velocity[3];
    particle.age += seconds;
    if (particle.flags & params_mod.stuck == 0) {
        const before = vec(particle.position);
        const along = std.math.clamp(particle.age / particle.life, 0, 1);
        const pushed = push(context, before, vec(particle.velocity), along, seconds);
        if (pushed.taken) particle.age = particle.life;
        var velocity = pushed.velocity;
        var place = before + goRound(&velocity, pushed.turning, seconds);
        particle.turn += particle.spin * seconds;
        collide(context, particle, before, &place, &velocity);
        particle.travelled += length(place - before);
        particle.position = lanes(place);
        particle.velocity = lanes(velocity);
    }
    if (particle.age >= particle.life) {
        particle.life = 0;
        particle.flags |= params_mod.died;
        if (context.asked(.death)) |events| events.note(.{ .serial = particle.serial, .position = particle.position });
    }
}

/// Which particle of a child is born in place `index` this step, from the
/// parent's particle it belongs to: its number, how far through the step, or
/// null when none is.
fn childBirth(context: *const Context, index: u32) ?struct { serial: u32, share: f32, parent: *const Particle } {
    const emitter = context.emitter;
    const each = emitter.parent[2];
    if (each == 0) return null;
    const above = index / each;
    const own = index % each;
    if (above >= context.parent.len) return null;
    const parent = &context.parent[above];
    const event = std.enums.fromInt(definition_mod.EventKind, emitter.parent[3]) orelse return null;
    switch (event) {
        .birth => if (parent.flags & params_mod.born == 0) return null,
        .death => if (parent.flags & params_mod.died == 0) return null,
        .hit => {
            if (parent.flags & params_mod.hit == 0) return null;
            // Each hit in a row has places of its own.
            const hits = (parent.flags >> params_mod.hits_shift) & 255;
            const share = each / params_mod.hit_places;
            if (share == 0 or own / share != hits % params_mod.hit_places) return null;
            return .{ .serial = parent.serial *% 65599 +% hits *% 1021 +% own, .share = 1, .parent = parent };
        },
        .alive => {
            // The parent leaves one every `1 / rate` seconds of its life: is
            // the one this place takes due between its last age and this one?
            const dead = parent.flags & params_mod.died != 0;
            if (!parent.isAlive() and !dead) return null;
            const rate = emitter.extent[3];
            const seconds = context.step.velocity[3];
            const now = @floor(parent.age * rate);
            const last = @floor(@max(parent.age - seconds, 0) * rate);
            const first: u32 = @intFromFloat(if (parent.flags & params_mod.born != 0) 0 else last);
            const until: u32 = @intFromFloat(now);
            // The newest number up to `until` that this place takes.
            if (until < own) return null;
            const number = until - (until - own) % each;
            if (number <= first and !(first == 0 and number == 0 and parent.flags & params_mod.born != 0)) return null;
            const due = if (rate > 0) @as(f32, @floatFromInt(number)) / rate else 0;
            const share = std.math.clamp(1 - (parent.age - due) / seconds, 0, 1);
            return .{ .serial = parent.serial *% 65599 +% number, .share = share, .parent = parent };
        },
    }
    return .{ .serial = parent.serial *% 65599 +% own, .share = 1, .parent = parent };
}

/// Whether the ring's place `index` is one of the `births` particles born this
/// step, and which.
fn ringBirth(emitter: *const Emitter, step: *const Step, index: u32) ?struct { serial: u32, share: f32 } {
    const count = @min(step.birth[1], emitter.places[1]);
    if (count == 0) return null;
    // Of a step that makes more than fit, the last ones are kept.
    const first = step.birth[0] +% (step.birth[1] - count);
    const offset = (index + emitter.places[1] - first % emitter.places[1]) % emitter.places[1];
    if (offset >= count) return null;
    return .{
        .serial = first +% offset,
        .share = (@as(f32, @floatFromInt(offset)) + 0.5) / @as(f32, @floatFromInt(count)),
    };
}

/// One step of every particle of one emitter. `particles` are its places.
pub fn run(context: *const Context, particles: []Particle) void {
    const emitter = context.emitter;
    const step = context.step;
    const is_child = emitter.parent[2] > 0;
    for (particles, 0..) |*particle, index| {
        const place: u32 = @intCast(index);
        particle.flags &= ~params_mod.events_mask;
        if (is_child) {
            if (childBirth(context, place)) |new| {
                particle.* = birth(context, new.serial, new.share, new.parent);
                noteBirth(context, particle);
                continue;
            }
        } else if (ringBirth(emitter, step, place)) |new| {
            particle.* = birth(context, new.serial, new.share, null);
            noteBirth(context, particle);
            continue;
        }
        if (particle.life > 0) live(context, particle);
    }
}

fn noteBirth(context: *const Context, particle: *const Particle) void {
    if (context.asked(.birth)) |events| events.note(.{ .serial = particle.serial, .position = particle.position });
}

/// How many are alive.
pub fn countAlive(particles: []const Particle) u32 {
    var count: u32 = 0;
    for (particles) |*particle| count += @intFromBool(particle.life > 0);
    return count;
}

test {
    _ = @import("sim_tests.zig");
}

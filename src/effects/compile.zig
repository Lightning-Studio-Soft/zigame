//! **From a file to numbers**: a `Definition` made ready to run — its curves
//! as samples, its times as steps, how many places each emitter needs, who
//! starts whom. Made once for each file and set of settings, shared by every
//! copy that plays.
const std = @import("std");
const definition_mod = @import("definition.zig");
const curve_mod = @import("curve.zig");
const params = @import("params.zig");
const Extent = @import("extent.zig").Extent;
const random = @import("random.zig");
const settings_mod = @import("settings.zig");
const sprites = @import("sprites.zig");
const flow_mod = @import("flow.zig");
const Flow = flow_mod.Flow;

const Allocator = std.mem.Allocator;
const Definition = definition_mod.Definition;

/// Metres per second squared a `gravity` of 1 pulls with.
pub const gravity_pull: f32 = 9.81;
/// How fast something that leaves particles by the metre is taken to move
/// when the file does not say how many (`most`).
const assumed_speed: f32 = 12;
/// A part that waits for the end of the effect ends here when it loops.
pub const forever: u32 = std.math.maxInt(u32);

/// When an emitter makes particles, in steps.
pub const Birth = struct {
    /// The first step it makes any, and the one it no longer does.
    first: u32 = 0,
    end: u32 = 0,
    /// The time line's length, and whether it starts again.
    length: u32 = 1,
    loop: bool = false,
    rate: f32 = 0,
    rate_over_time: curve_mod.Curve = .flat(1),
    burst: curve_mod.Range = .{},
    burst_every: u32 = 0,
    per_metre: f32 = 0,

    /// What one playing emitter carries from step to step.
    pub const State = struct {
        /// The part of a particle it owes.
        owed: f32 = 0,
        /// The next particle's number.
        serial: u32 = 0,
    };

    /// How many particles step `step` makes, and `state` moved on. Only the
    /// step's number, the seed and `moved` (metres) decide, so a renderer
    /// that comes late counts the same.
    pub fn take(self: *const Birth, state: *State, step: u32, seed: u32, moved: f32) u32 {
        const within = if (self.loop) step % self.length else step;
        if (within < self.first or within >= self.end) return 0;
        var whole: u32 = 0;
        if (self.burst.high > 0) {
            const since = within - self.first;
            const fires = if (self.burst_every == 0) since == 0 else since % self.burst_every == 0;
            if (fires) whole += @intFromFloat(@round(self.burst.at(random.number(seed, step, burst_channel))));
        }
        const span: f32 = @floatFromInt(self.end - self.first);
        const along = (@as(f32, @floatFromInt(within - self.first)) + 0.5) / span;
        state.owed += self.rate * self.rate_over_time.sample(along) * params.step_seconds + self.per_metre * moved;
        const due = @floor(@min(state.owed, 1e6));
        state.owed = @max(state.owed - due, 0);
        whole += @intFromFloat(@max(due, 0));
        return whole;
    }
};

/// The dice's channel a burst's size is rolled on.
const burst_channel: u32 = 40;

/// One emitter, ready to run.
pub const Emitter = struct {
    /// What every copy shares; places, seed and layers are each copy's own.
    params: params.Emitter,
    table: params.Table,
    birth: Birth,
    /// How many particles it has room for.
    places: u32,
    /// The emitter whose particles start these.
    parent: ?u8,
    /// How many emitters come before it in that chain.
    generation: u8,
    /// The first of that chain, and how many of its places here belong to one
    /// place of that one.
    root: u8 = 0,
    shares: u32 = 1,
    /// Steps after a particle of `root` appears until nothing here comes from
    /// it any more, its last flags read and taken back.
    lasts: u32 = 0,
    /// It needs the processor: something only it can answer (the game's
    /// colliders, a skeleton) or that it draws another way.
    on_processor: bool,
    /// Steps between two places of the trail a particle draws; 0 draws none.
    trail_every: u32 = 0,
    /// Where its particles are and how much they cover, on average.
    extent: Extent = .{},
};

/// A definition ready to run.
pub const Compiled = struct {
    emitters: []Emitter,
    /// The emitters, parents before their children.
    order: []u8,
    /// The boxes of smoke and fire, at the effect's own size.
    flows: []Flow,
    /// For each emitter the fluid it is drawn in place of.
    instead: []?u8,
    /// Steps of the time line.
    length: u32,
    /// Steps after the end of the time line until nothing of it is left, and
    /// until all that is left are the marks it made.
    tail: u32,
    moves: u32,
    /// Steps the longest thing it starts goes on: what is left to see after a
    /// stop, and how far back a renderer that comes late has to begin.
    hold: u32,
    /// How far from its place anything of it gets, in metres at its own size:
    /// a guess on the large side, for what is out of sight.
    reach: f32,
    /// Seconds of the weather's wind that anything of it is carried at most.
    blown: f32,
    /// How high the highest thing is that keeps its place and leans in it, in
    /// metres at its own size (`Instance.leanIn`).
    leans: f32,
    /// Something of it stays where it was made when the effect moves on.
    leaves: bool = false,
    /// Something of it is at its target, or on the way there.
    aims: bool = false,
    /// Nothing of it minds the weather's wind.
    still_in_wind: bool = true,
    /// Particles of it play other effects (`played.zig`).
    plays: bool = false,

    /// The particles of `definition`, whose this is, that the graphics card
    /// keeps room for, in the whole blocks it hands out.
    pub fn roomFor(self: *const Compiled, definition: *const Definition) u32 {
        var out: u32 = 0;
        for (self.emitters, definition.emitters) |*emitter, *from| {
            // What the processor runs and the world draws is not kept there.
            if (emitter.on_processor and from.draw != .sprite) continue;
            out += std.mem.alignForward(u32, emitter.places, params.block_size);
        }
        return out;
    }

    /// Steps one play of it takes, everything gone; `forever` when it loops.
    pub fn duration(self: *const Compiled, loops: bool) u32 {
        return if (loops) forever else self.length +| self.tail;
    }
};

/// A time in seconds as whole steps.
pub fn stepsOf(seconds: f32) u32 {
    const steps = @round(seconds * params.steps_per_second);
    if (!(steps > 0)) return 0;
    return @intFromFloat(@min(steps, 1e9));
}

/// Where a part that starts `at` and `lasts` begins and ends, in steps of a
/// time line `length` long.
pub fn window(at: f32, lasts: f32, length: u32) struct { u32, u32 } {
    const first = stepsOf(at);
    if (lasts <= 0) return .{ first, @max(length, first + 1) };
    return .{ first, first + @max(stepsOf(lasts), 1) };
}

/// Make `definition` ready; everything it holds comes from `arena`.
pub fn compile(arena: Allocator, definition: *const Definition) error{OutOfMemory}!*Compiled {
    const out = try arena.create(Compiled);
    const count = definition.emitters.len;
    out.* = .{
        .emitters = try arena.alloc(Emitter, count),
        .order = try arena.alloc(u8, count),
        .flows = try arena.alloc(Flow, definition.fluids.len),
        .instead = try arena.alloc(?u8, count),
        .length = @max(stepsOf(definition.length), 1),
        .tail = 0,
        .moves = 0,
        .hold = 1,
        .reach = 0,
        .blown = 0,
        .leans = 0,
    };
    // Parents first: a child's places are a multiple of its parent's.
    var placed: usize = 0;
    for (0..settings_mod.max_generations) |generation| {
        for (definition.emitters, 0..) |_, index| {
            if ((settings_mod.generationOf(definition, index) orelse 0) != generation) continue;
            out.order[placed] = @intCast(index);
            placed += 1;
        }
    }
    std.debug.assert(placed == count);
    const processor = runsOnProcessor(definition);
    for (out.order) |index| out.emitters[index] = compileEmitter(definition, out, index, processor[index]);
    for (out.flows, definition.fluids) |*slot, *part| slot.* = .of(part);
    @memset(out.instead, null);
    for (definition.fluids, 0..) |*part, number| {
        if (settings_mod.emitterNamed(definition, part.instead.slice())) |index| out.instead[index] = @intCast(number);
    }
    out.moves = movesOf(definition, out);
    out.tail = out.moves;
    for (definition.decals) |*part| out.tail = @max(out.tail, window(part.at, part.stays, out.length)[1] -| out.length);
    out.hold = longestOf(definition);
    out.reach = reachOf(definition, .flown);
    out.blown = blownOf(definition);
    out.leans = leaningOf(definition);
    out.leaves = definition.ribbons.len > 0;
    for (definition.emitters) |*from| out.leaves = out.leaves or from.space == .world or from.draw == .trail;
    out.aims = aimsAt(definition);
    for (definition.emitters) |*from| out.still_in_wind = out.still_in_wind and !(from.drift > 0) and from.plays == null;
    for (definition.fluids) |*part| out.still_in_wind = out.still_in_wind and !(part.drift > 0);
    for (definition.emitters) |*from| out.plays = out.plays or from.plays != null;
    return out;
}

fn compileEmitter(definition: *const Definition, compiled: *const Compiled, index: usize, processor: bool) Emitter {
    const from = &definition.emitters[index];
    const first, const end = window(from.at, from.lasts, compiled.length);
    const birth: Birth = .{
        .first = first,
        .end = if (definition.loop) @min(end, compiled.length) else end,
        .length = compiled.length,
        .loop = definition.loop,
        .rate = from.rate,
        .rate_over_time = from.rate_over_time,
        .burst = from.burst,
        .burst_every = if (from.burst_every > 0) @max(stepsOf(from.burst_every), 1) else 0,
        .per_metre = from.per_metre,
    };
    const most: u32 = if (processor) definition_mod.max_cpu_particles else definition_mod.max_gpu_particles;
    var out: Emitter = .{
        .params = .{},
        .table = undefined,
        .birth = birth,
        .places = 1,
        .parent = null,
        .generation = @intCast(settings_mod.generationOf(definition, index) orelse 0),
        .on_processor = processor,
    };
    if (from.parent) |*parent| {
        const above = settings_mod.emitterNamed(definition, parent.emitter.slice()).?;
        const above_places = compiled.emitters[above].places;
        const wanted: u32 = switch (parent.on) {
            .birth, .death => parent.count,
            .hit => parent.count * params.hit_places,
            .alive => @as(u32, @intFromFloat(@ceil(parent.rate * from.life.high))) + 1,
        };
        const each = std.math.clamp(wanted, 1, @max(most / above_places, 1));
        out.parent = @intCast(above);
        out.places = @min(above_places *| each, most);
        out.params.parent = .{ 0, above_places, each, @backingInt(parent.on) };
        out.params.extent[3] = parent.rate;
    } else out.places = @min(placesOf(definition, from, &birth), most);
    if (from.most > 0) out.places = @min(out.places, from.most);
    // Its flags say what happened to it for one step after its last.
    const own = stepsOf(from.life.high + params.step_seconds) + 3;
    if (out.parent) |above| {
        out.root = compiled.emitters[above].root;
        out.shares = compiled.emitters[above].shares *| out.params.parent[2];
        out.lasts = compiled.emitters[above].lasts +| own;
    } else {
        out.root = @intCast(index);
        out.lasts = own;
    }
    if (from.draw == .trail) {
        // Its whole length, one more to end it at, and one that is being written.
        const pieces: f32 = @floatFromInt(params.trail_samples - 2);
        out.trail_every = @intFromFloat(@max(@ceil(from.trail * params.steps_per_second / pieces), 1));
    }
    fill(&out.params, from);
    fillTable(&out.table, from);
    out.extent = .of(&out.params, &out.table);
    if (from.parent) |*parent| if (out.parent) |above| {
        out.extent = out.extent.below(&compiled.emitters[above].extent, parent.on);
    };
    return out;
}

/// Whether only the processor can run it.
fn needsProcessor(from: *const definition_mod.Emitter) bool {
    return from.collide == .physics or from.draw != .sprite or from.light.strength > 0 or from.shape.kind == .skeleton or from.plays != null;
}

/// Which emitters the processor runs. A chain runs in one place: one that
/// needs the processor takes its parents and its children with it.
fn runsOnProcessor(definition: *const Definition) [definition_mod.max_parts]bool {
    var out: [definition_mod.max_parts]bool = @splat(false);
    for (definition.emitters, out[0..definition.emitters.len]) |*emitter, *slot| slot.* = needsProcessor(emitter);
    for (0..settings_mod.max_generations) |_| {
        for (definition.emitters, 0..) |*emitter, index| {
            const parent = if (emitter.parent) |*parent| parent else continue;
            const above = settings_mod.emitterNamed(definition, parent.emitter.slice()) orelse continue;
            const either = out[index] or out[above];
            out[index] = either;
            out[above] = either;
        }
    }
    return out;
}

/// How long a place is needed for one particle: its life, and the lives of
/// those it starts, which hold on to its place.
fn holdOf(definition: *const Definition, from: *const definition_mod.Emitter, depth: u32) f32 {
    var longest: f32 = 0;
    if (depth < settings_mod.max_generations) for (definition.emitters) |*other| {
        const parent = if (other.parent) |*parent| parent else continue;
        if (!parent.emitter.eql(from.name.slice())) continue;
        longest = @max(longest, holdOf(definition, other, depth + 1));
    };
    return from.life.high + longest;
}

/// The most particles that can be alive at once.
fn placesOf(definition: *const Definition, from: *const definition_mod.Emitter, birth: *const Birth) u32 {
    const hold = holdOf(definition, from, 0) + 2 * params.step_seconds;
    const span = @as(f32, @floatFromInt(birth.end -| birth.first)) * params.step_seconds;
    // What flows, for as long as one is held or the emitter runs.
    const flowing = if (birth.loop) hold else @min(hold, span);
    var most = from.rate * from.rate_over_time.highest() * flowing + from.per_metre * assumed_speed * hold;
    if (from.burst.high > 0) {
        const apart = if (birth.burst_every > 0)
            @as(f32, @floatFromInt(birth.burst_every)) * params.step_seconds
        else if (birth.loop) @as(f32, @floatFromInt(birth.length)) * params.step_seconds else 0;
        var bursts: f32 = if (apart > 0) @ceil(hold / apart) + 1 else 1;
        if (!birth.loop and apart > 0) bursts = @min(bursts, @floor(span / apart) + 1);
        most += @round(from.burst.high) * bursts;
    }
    const whole = @ceil(most) + @as(f32, if (from.rate > 0 or from.per_metre > 0) 1 else 0);
    return @intFromFloat(std.math.clamp(whole, 1, definition_mod.max_gpu_particles));
}

/// `vector` one long; `otherwise` when it has no direction.
pub fn unit(vector: [3]f32, otherwise: [3]f32) [3]f32 {
    const length = @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
    if (!(length > 1e-6)) return otherwise;
    return .{ vector[0] / length, vector[1] / length, vector[2] / length };
}

fn fill(out: *params.Emitter, from: *const definition_mod.Emitter) void {
    const radians = std.math.rad_per_deg;
    var sheet = from.sheet;
    sheet.columns, sheet.rows = sprites.cutOf(from.sprite.slice(), sheet.columns, sheet.rows);
    const up: [3]f32 = .{ 0, 1, 0 };
    var flags: u32 = 0;
    if (from.space == .effect) flags |= params.flag_effect_space;
    if (from.blend == .additive) flags |= params.flag_additive;
    if (from.heat != null) flags |= params.flag_heat;
    if (sheet.play == .loop) flags |= params.flag_sheet_loop;
    if (sheet.play == .random) flags |= params.flag_sheet_random;
    if (sheet.blend) flags |= params.flag_sheet_blend;
    if (from.facing == .up) flags |= params.flag_face_up;
    if (from.facing == .out) flags |= params.flag_face_out;
    if (from.facing == .front) flags |= params.flag_face_front;
    if (from.distort > 0) flags |= params.flag_distort;
    if (from.by_speed) |*by_speed| {
        flags |= params.flag_by_speed;
        // One speed for both ends is a step from the one look to the other.
        out.by_speed = .{ by_speed.speed.low, 1 / @max(by_speed.speed.high - by_speed.speed.low, 1e-4), 0, 0 };
    }
    out.places[3] = flags;
    out.refer[1] = @intCast(from.forces.len);
    out.kinds = .{ @backingInt(from.shape.kind), @backingInt(from.collide), @backingInt(from.on_hit), 0 };
    out.shape = .{ from.shape.radius, from.shape.inner, from.shape.arc * radians, from.spread * radians };
    const extent = if (from.shape.kind == .line) from.shape.to else from.shape.size;
    out.extent = .{ extent[0], extent[1], extent[2], out.extent[3] };
    out.offset = .{ from.offset[0], from.offset[1], from.offset[2], from.outward };
    const direction = unit(from.direction, up);
    out.direction = .{ direction[0], direction[1], direction[2], from.inherit };
    out.speed_life = .{ from.speed.low, from.speed.high, from.life.low, from.life.high };
    out.size_turn = .{ from.size.low, from.size.high, from.turn.low * radians, from.turn.high * radians };
    out.motion = .{ from.spin.low * radians, from.spin.high * radians, from.gravity * gravity_pull, from.drag };
    out.contact = .{ from.bounce, from.slide, 0, if (from.space == .effect) 0 else from.drift };
    out.look = .{ from.glow, from.aspect, from.stretch, from.vary };
    // What lies flat on the ground would be gone wherever the ground rises a
    // little: it is cut there.
    const soft = from.soft orelse if (from.facing == .up) 0 else -definition_mod.own_soft;
    out.surface = .{ from.lit, soft, from.nearer, from.distort };
    out.sheet = .{ @floatFromInt(sheet.columns), @floatFromInt(sheet.rows), sheet.fps, @floatFromInt(sheet.columns * sheet.rows) };
    for (from.forces, out.forces[0..from.forces.len]) |*force, *slot| {
        const axis = switch (force.kind) {
            .vortex => unit(force.axis, up),
            .push => unit(force.to, up),
            else => force.to,
        };
        slot.* = .{
            .kind = .{ @backingInt(force.kind), force.octaves, @backingInt(force.toward), 0 },
            .amount = .{ force.strength, force.grip, force.radius, force.arrive },
            .at = .{ force.at[0], force.at[1], force.at[2], force.scale },
            .axis = .{ axis[0], axis[1], axis[2], force.speed },
            .more = .{ force.inward, force.lift, force.gust, 0 },
        };
    }
}

fn fillTable(table: *params.Table, from: *const definition_mod.Emitter) void {
    from.color.bake(&table[params.row_color]);
    if (from.heat) |*heat| heat.bake(&table[params.row_heat]) else table[params.row_heat] = @splat(@splat(0));
    table[params.row_speed_color] = @splat(@splat(1));
    table[params.row_speed_scale] = @splat(@splat(1));
    if (from.by_speed) |*by_speed| {
        by_speed.color.bake(&table[params.row_speed_color]);
        for (&table[params.row_speed_scale], 0..) |*slot, index| {
            const share = @as(f32, @floatFromInt(index)) / (curve_mod.table_size - 1);
            slot.* = .{ by_speed.size.sample(share), by_speed.glow.sample(share), by_speed.heat.sample(share), 1 };
        }
    }
    for (0..curve_mod.table_size) |index| {
        const along = @as(f32, @floatFromInt(index)) / (curve_mod.table_size - 1);
        table[params.row_scale][index] = .{
            from.size_over_life.sample(along),
            from.glow_over_life.sample(along),
            from.heat_over_life.sample(along),
            0,
        };
        var strengths: [8]f32 = @splat(0);
        for (from.forces, strengths[0..from.forces.len]) |*force, *slot| slot.* = force.over_life.sample(along);
        table[params.row_forces][index] = strengths[0..4].*;
        table[params.row_forces_more][index] = strengths[4..8].*;
    }
}

/// Steps after the time line's end until every part is over.
fn movesOf(definition: *const Definition, compiled: *const Compiled) u32 {
    var tail: u32 = 0;
    for (definition.emitters) |*emitter| {
        if (emitter.parent != null) continue;
        const end = window(emitter.at, emitter.lasts, compiled.length)[1];
        tail = @max(tail, (end +| stepsOf(holdOf(definition, emitter, 0)) +| 2) -| compiled.length);
    }
    for (definition.beams) |*part| tail = @max(tail, window(part.at, part.lasts, compiled.length)[1] -| compiled.length);
    for (definition.fluids) |*part| tail = @max(tail, window(part.at, part.lasts, compiled.length)[1] -| compiled.length);
    for (definition.lights) |*part| tail = @max(tail, window(part.at, part.lasts, compiled.length)[1] -| compiled.length);
    for (definition.screens) |*part| tail = @max(tail, window(part.at, part.lasts, compiled.length)[1] -| compiled.length);
    for (definition.shakes) |*part| tail = @max(tail, window(part.at, part.lasts, compiled.length)[1] -| compiled.length);
    for (definition.ribbons) |*part| {
        const end = window(part.at, part.lasts, compiled.length)[1] +| stepsOf(part.seconds);
        tail = @max(tail, end -| compiled.length);
    }
    return tail;
}

/// Whether anything of it is at its target, or on the way there.
pub fn aimsAt(definition: *const Definition) bool {
    for (definition.beams) |*beam| if (beam.toward == .target) return true;
    for (definition.emitters) |*emitter| {
        if (emitter.where == .target) return true;
        for (emitter.forces) |*force| if (force.toward == .target) return true;
    }
    return false;
}

/// Steps the longest thing the effect starts goes on from its start.
fn longestOf(definition: *const Definition) u32 {
    var longest: u32 = 1;
    for (definition.emitters) |*emitter| {
        if (emitter.parent == null) longest = @max(longest, stepsOf(holdOf(definition, emitter, 0)) +| 2);
    }
    for (definition.ribbons) |*part| longest = @max(longest, stepsOf(part.seconds) +| 2);
    for (definition.fluids) |*part| longest = @max(longest, stepsOf(flow_mod.clears(part)) +| 2);
    return longest;
}

/// How far a particle of `from` gets from where it started, in metres: its
/// speed and what pushes it, for its whole life, the air's drag counted.
fn travelOf(from: *const definition_mod.Emitter) f32 {
    const life = from.life.high;
    // Drag turns "for its whole life" into about a second and a half of it.
    const flown = if (from.drag > 0) @min(life, 1.5 / from.drag) else life;
    const falling = 0.5 * flown * @max(life, flown);
    var out = @max(@abs(from.speed.low), @abs(from.speed.high)) * flown + @abs(from.gravity) * gravity_pull * falling;
    for (from.forces) |*force| {
        const strength = @abs(force.strength) * force.over_life.highest();
        out += switch (force.kind) {
            .push => strength * falling,
            // It curls: most of the way is taken back.
            .noise => strength * falling * 0.35,
            .wind => strength * length3(force.to) * life,
            .vortex => @abs(force.lift) * life + @min(strength * life, 2 * (from.shape.radius + 1)),
            .pull => if (force.toward == .target) 0 else @min(strength * falling, length3(force.at) + 1),
        };
    }
    return out;
}

/// Seconds of the weather's wind that a particle which it takes as firmly as
/// `drift` has been carried after `life`: it needs a while to be as fast.
pub fn carriedFor(drift: f32, life: f32) f32 {
    if (!(drift > 0)) return 0;
    return @max(life - (1 - @exp(-drift * life)) / drift, 0);
}

fn blownOf(definition: *const Definition) f32 {
    var out: f32 = 0;
    for (0..definition.emitters.len) |index| {
        var carried: f32 = 0;
        var at: ?usize = index;
        for (0..settings_mod.max_generations) |_| {
            const link = &definition.emitters[at orelse break];
            if (link.space == .world) carried += carriedFor(link.drift, link.life.high);
            at = if (link.parent) |*parent| settings_mod.emitterNamed(definition, parent.emitter.slice()) else null;
        }
        out = @max(out, carried);
    }
    return out;
}

fn leaningOf(definition: *const Definition) f32 {
    var out: f32 = 0;
    for (definition.emitters) |*from| {
        if (from.space == .effect and from.drift > 0) out = @max(out, from.size.high * from.size_over_life.highest());
    }
    for (definition.fluids) |*part| if (part.drift > 0) {
        out = @max(out, part.size[1]);
    };
    return out;
}

fn length3(vector: [3]f32) f32 {
    return @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
}

/// Half of the largest extent of an emitter's shape.
fn shapeReach(from: *const definition_mod.Emitter) f32 {
    return switch (from.shape.kind) {
        .point => 0,
        .line => length3(from.shape.to),
        .box => 0.5 * length3(from.shape.size),
        .disc, .ring, .sphere, .shell, .cone => from.shape.radius,
        // A body is about two metres; a larger one is seen by its size.
        .mesh, .skeleton => 2 + from.shape.radius,
    };
}

/// How far from its place an effect reaches, in metres: the farthest any
/// particle gets (`flown`), or only where they begin (`born`), which says how
/// large it looks.
pub fn reachOf(definition: *const Definition, measured: enum { flown, born }) f32 {
    var out: f32 = 0.5;
    for (definition.emitters, 0..) |*emitter, index| {
        var reach: f32 = 0;
        var at: ?usize = index;
        // A child starts where its parent's particles are.
        for (0..settings_mod.max_generations) |_| {
            const link = &definition.emitters[at orelse break];
            reach += length3(link.offset) + shapeReach(link);
            if (measured == .flown) reach += travelOf(link);
            at = if (link.parent) |*parent| settings_mod.emitterNamed(definition, parent.emitter.slice()) else null;
        }
        const grown = if (emitter.by_speed) |*by_speed| by_speed.size.highest() else 1;
        out = @max(out, reach + 0.5 * emitter.size.high * emitter.size_over_life.highest() * grown * (1 + emitter.stretch));
    }
    for (definition.beams) |*beam| out = @max(out, @max(length3(beam.from), length3(beam.to)) + beam.width);
    for (definition.ribbons) |*ribbon| out = @max(out, @max(length3(ribbon.from), length3(ribbon.to)));
    for (definition.fluids) |*fluid| out = @max(out, length3(fluid.offset) + length3(.{ 0.5 * fluid.size[0], fluid.size[1], 0.5 * fluid.size[2] }));
    for (definition.decals) |*decal| out = @max(out, length3(decal.offset) + decal.size.high);
    return @min(out, 5000);
}

test {
    _ = @import("compile_tests.zig");
}

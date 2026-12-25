//! **What a particle plays** (docs/EFFECTS.md -> "An effect that plays
//! another"): where a particle of an emitter with `plays` lands, dies or
//! appears, another effect begins: the blast of a rock that falls out of the
//! sky, the bang of each rocket at the moment it bursts.
//!
//! What begins is an instance as any other, so it is drawn, heard, budgeted
//! and thinned as any other. But it hangs on a particle, and nothing a script
//! can ask may (`system.zig`): so it is in no count, takes nobody's room, has
//! a limit of its own and is told to nobody.
const std = @import("std");
const definition_mod = @import("definition.zig");
const settings_mod = @import("settings.zig");
const compile_mod = @import("compile.zig");
const instance_mod = @import("instance.zig");
const library_mod = @import("library.zig");
const system_mod = @import("system.zig");
const params = @import("params.zig");
const random = @import("random.zig");
const sim = @import("sim.zig");
const log = @import("../util/log.zig").scoped(.effects);

const System = system_mod.System;
const Instance = instance_mod.Instance;
const Handle = instance_mod.Handle;
const Place = instance_mod.Place;
const Definition = definition_mod.Definition;
const Named = settings_mod.Named;

/// The most of them in all, those that ended a moment ago counted. One more
/// takes the place of the oldest mark on the ground.
pub const most_played = 256;
/// How many may follow from one another: a rock's blast, the stones it throws,
/// the dust those raise. An effect that plays itself ends there.
pub const most_deep = 3;
/// The most things one step of one emitter is asked for.
pub const most_a_step = 32;
/// Its dice are thrown with this and the number of the hit.
const dice = 128;

/// Something that happened to a particle whose emitter plays an effect then.
pub const Happened = struct {
    /// The effect the particle is of (its `seen_as`), and which of its
    /// emitters.
    effect: u64,
    emitter: u8,
    /// How many steps that effect had made by then.
    step: u32,
    place: Place,
    seed: u32,
};

/// The effects `definition` plays, by name.
pub const Names = struct {
    emitters: []const definition_mod.Emitter,

    pub fn of(definition: *const Definition) Names {
        return .{ .emitters = definition.emitters };
    }

    pub fn next(self: *Names) ?[]const u8 {
        while (self.emitters.len > 0) {
            const emitter = &self.emitters[0];
            self.emitters = self.emitters[1..];
            if (emitter.plays) |*plays| return plays.effect.slice();
        }
        return null;
    }
};

/// An effect together with all that its particles play.
pub const Whole = struct {
    /// Seconds of its own time from its start until nothing is left of any of
    /// it. What loops goes once through.
    gone: f32 = 0,
    /// Seconds until nothing of it moves any more: a mark may lie there for
    /// longer. Of what loops, one round.
    moves: f32 = 0,
    /// Metres from its place to the farthest that anything of it gets, at its
    /// own size: a guess on the large side.
    reach: f32 = 0,
};

/// `entry` with all that its particles play: worked out once, and again when
/// another effect has been read since.
pub fn wholeOf(library: *library_mod.Library, entry: *library_mod.Entry) Whole {
    if (entry.whole_at != library.read_count) {
        entry.whole = together(library, entry, 0);
        entry.whole_at = library.read_count;
    }
    return entry.whole;
}

/// The same for one that `depth` others led to.
fn together(library: *library_mod.Library, entry: *const library_mod.Entry, depth: u32) Whole {
    var out: Whole = .{ .gone = entry.once, .moves = entry.moves, .reach = entry.reach };
    if (depth >= most_deep) return out;
    for (entry.definition.emitters) |*emitter| {
        const plays = if (emitter.plays) |*plays| plays else continue;
        const other = library.get(plays.effect.slice()) orelse continue;
        const then = together(library, other, depth + 1);
        out.gone = @max(out.gone, entry.once + then.gone / other.definition.speed);
        out.moves = @max(out.moves, entry.moves + then.moves / other.definition.speed);
        out.reach = @max(out.reach, entry.reach + then.reach * plays.size.high * entry.definition.size);
    }
    return out;
}

/// How many steps back one that plays `variant` is followed when it begins
/// anew, so that all that is still to be seen of it is found.
pub fn recallOf(system: *System, variant: *const library_mod.Variant) u32 {
    const compiled = variant.compiled;
    if (!compiled.plays) return compiled.hold;
    const entry = variant.entry;
    return compiled.hold +| compile_mod.stepsOf(wholeOf(&system.library, entry).gone - entry.once);
}

/// Whether a particle of `parent` played `instance`.
fn isOf(instance: *const Instance, parent: *const Instance) bool {
    const cause = instance.cause orelse return false;
    return cause.effect == parent.seen_as;
}

/// Bring the particles of `instance` up to date, whether anybody draws them or
/// not, and start what they play. `standing`: no time passes now.
pub fn follow(system: *System, instance: *Instance, standing: bool) void {
    if (!instance.variant.compiled.plays or instance.cut) return;
    for (system.instances.items) |other| {
        if (isOf(other, instance)) other.speed = System.keptSpeed(instance.rate());
    }
    if (canFollow(system, instance)) system.catchUp(instance, &system.sim_hooks);
    start(system, standing);
}

/// Where a model's skin is only whoever draws knows: what starts there is
/// followed when it is drawn.
fn canFollow(system: *const System, instance: *const Instance) bool {
    if (system.sim_hooks.surface != null) return true;
    for (instance.variant.compiled.emitters, instance.definition().emitters) |*emitter, *from| {
        if (emitter.on_processor and from.shape.kind == .mesh) return false;
    }
    return true;
}

/// Write down what happened in step `step` to particles of emitter `index`.
/// They are started later (`start`): somebody may be walking the list of what
/// plays.
pub fn note(system: *System, instance: *const Instance, index: usize, step: u32, now: *const params.Step, events: []const sim.Event) void {
    if (depthOf(instance) >= most_deep) return;
    const from = &instance.definition().emitters[index];
    const plays = if (from.plays) |*plays| plays else return;
    const entry = system.library.get(plays.effect.slice()) orelse return;
    // What is all over by now is not begun.
    const since = @as(f32, @floatFromInt(instance.steps -| (step + 1))) * params.step_seconds * entry.definition.speed;
    if (since > 0 and since >= wholeOf(&system.library, entry).gone) return;
    for (events) |*event| {
        if (system.happened.items.len >= most_played) return;
        system.happened.append(system.allocator, .{
            .effect = instance.seen_as,
            .emitter = @intCast(index),
            .step = step + 1,
            .place = placeOf(now, from.space == .effect, plays.on, event),
            .seed = @max(random.bits(instance.emitters[index].seed, event.serial, dice +% event.hits), 1),
        }) catch return;
    }
}

fn depthOf(instance: *const Instance) u8 {
    return if (instance.cause) |*cause| cause.depth else 0;
}

/// Where what begins stands: on what the particle ran into, or turned as the
/// effect was.
fn placeOf(now: *const params.Step, inside: bool, on: definition_mod.PlayOn, event: *const sim.Event) Place {
    const here: Place = .{ .position = now.place[0..3].*, .turned = now.turned };
    const position = if (inside) here.of(.{ .position = event.position }).position else event.position;
    if (on != .hit) return .{ .position = position, .turned = now.turned };
    const up = sim.rotate(now.turned, .{ 0, 1, 0, 0 });
    return .{ .position = position, .turned = instance_mod.product(instance_mod.turnTo(.{ up[0], up[1], up[2] }, event.normal), now.turned) };
}

/// Start what was written down.
fn start(system: *System, standing: bool) void {
    for (system.happened.items) |*one| begin(system, one, standing) catch {
        log.warn("an effect that another one plays: out of memory", .{});
        break;
    };
    system.happened.clearRetainingCapacity();
}

fn begin(system: *System, one: *const Happened, standing: bool) error{OutOfMemory}!void {
    const parent = system.findSeen(one.effect) orelse return;
    const emitters = parent.definition().emitters;
    if (parent.cut or one.emitter >= emitters.len) return;
    const plays = if (emitters[one.emitter].plays) |*plays| plays else return;
    var all: u32 = 0;
    var own: u32 = 0;
    // Of those that only lie there, the one that has for longest.
    var mark: ?*Instance = null;
    for (system.instances.items) |other| {
        if (other.cause == null or other.cut) continue;
        all += 1;
        if (moves(other)) {
            own += @intFromBool(isOf(other, parent) and other.cause.?.emitter == one.emitter);
        } else if (mark == null and !other.over) mark = other;
    }
    if (own >= plays.most) return;
    const entry = system.library.get(plays.effect.slice()) orelse return;
    if (all >= most_played) {
        const old = mark orelse return;
        system.stopInstance(old, .now);
        old.lingered = system_mod.linger_ticks;
    }
    var named: [definition_mod.max_settings]Named = undefined;
    const instance = try system.makeUnasked(entry, &.{
        .name = plays.effect.slice(),
        .place = one.place,
        .target = parent.target,
        .size = parent.scale() * plays.size.at(random.number(one.seed, 0, dice)),
        .speed = parent.rate(),
        .seed = one.seed,
        .set = handOn(parent, entry.definition, &named),
        .quiet = parent.quiet,
        .weather_wind = parent.weather_wind,
    });
    instance.cause = .{ .effect = one.effect, .emitter = one.emitter, .depth = depthOf(parent) + 1 };
    // A tick is made up for as it goes on, its sounds heard; where no time
    // passes it is put where it would be.
    const since = @as(f32, @floatFromInt(parent.steps -| one.step)) * entry.definition.speed;
    if (standing) instance.begins +|= @max(@as(u32, @intFromFloat(@round(since))), 1) else instance.owed += since;
}

/// Whether more is left of `instance` than the marks it made.
fn moves(instance: *const Instance) bool {
    const entry = instance.variant.entry;
    const until = if (entry.definition.loop) entry.once else entry.moves;
    return !instance.over and @as(f32, @floatFromInt(instance.steps)) * params.step_seconds < until;
}

/// The settings `parent` has in common with what it plays, by name: a colour
/// as it is, a number turned up or down by as much.
fn handOn(parent: *const Instance, to: *const Definition, out: *[definition_mod.max_settings]Named) []const Named {
    var count: usize = 0;
    for (parent.definition().settings, 0..) |*setting, index| {
        const other = &to.settings[settings_mod.indexOf(to, setting.name.slice()) orelse continue];
        const given = parent.variant.values.list[index];
        const value: settings_mod.Value = if (setting.color) |own| color: {
            if (other.color == null) continue;
            break :color .{ .color = if (given) |value| value.color else own };
        } else number: {
            const own = setting.number orelse continue;
            const value = given orelse continue;
            break :number .{ .number = (other.number orelse continue) * value.number / own };
        };
        out[count] = .{ .name = setting.name.slice(), .value = value };
        count += 1;
    }
    return out[0..count];
}

/// `instance` vanishes, and what its particles played with it.
pub fn cut(system: *System, instance: *const Instance) void {
    for (system.instances.items) |other| {
        if (!other.over and isOf(other, instance)) system.stopInstance(other, .now);
    }
}

/// `instance` begins anew somewhere else in its time: what its particles
/// played never was, and is played again.
pub fn forget(system: *System, instance: *Instance) void {
    instance.told = 0;
    var kept: usize = 0;
    for (system.happened.items) |one| {
        if (one.effect == instance.seen_as) continue;
        system.happened.items[kept] = one;
        kept += 1;
    }
    system.happened.shrinkRetainingCapacity(kept);
    for (system.instances.items) |other| {
        if (!isOf(other, instance)) continue;
        forget(system, other);
        other.cut = true;
        other.over = true;
        // Nobody asks for it: it goes with the next tick.
        other.lingered = system_mod.linger_ticks;
    }
}

test {
    _ = @import("played_tests.zig");
}

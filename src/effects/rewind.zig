//! **What a rollback does to effects** (docs/EFFECTS.md -> "Online"). A match
//! that takes frames back puts what plays back to where those frames begin,
//! together with the world (`net/state_snapshot.zig`), and runs them again:
//! they start, stop and ask what they did the first time. So a script is told
//! in such a frame what it was told then (`playing`, `count`, whether there is
//! room), and nothing is left of what only a wrong guess had started.
//!
//! What has been seen and heard is not put back, for nobody can unsee it. When
//! the frames that ran again start the blast that has been burning on the
//! screen for a moment, the new one goes on from the old: with its particles,
//! its sounds and what those play (`agree`). Only what is really new begins,
//! and only what really never was goes away.
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const instance_mod = @import("instance.zig");
const params = @import("params.zig");
const played = @import("played.zig");
const settings_mod = @import("settings.zig");
const system_mod = @import("system.zig");
const log = @import("../util/log.zig").scoped(.effects);

const Allocator = std.mem.Allocator;
const System = system_mod.System;
const Instance = instance_mod.Instance;
const Values = settings_mod.Values;

/// When two are the same to whoever sees them, the surest first: whether they
/// must have the same name in the game (the handle of one a script started,
/// the entity of a component's), and how many metres apart they may have
/// begun.
const likeness = [_]struct { named: bool, within: f32 }{
    .{ .named = true, .within = 1 },
    // A frame starts one more or one less than was guessed.
    .{ .named = false, .within = 1 },
    // Whoever started it stood elsewhere.
    .{ .named = true, .within = 5 },
};
/// How far apart they can have begun, as a share of their size, so that the
/// particles of the one can go on as those of the other.
const same_place: f32 = 0.05;

/// The fields of an instance that are put back: all that a question of a
/// script, or a later frame, can depend on.
const put_back = [_][]const u8{
    "handle", "seed",   "size",  "speed",        "quiet",  "entity", "bone", "on",     "place",  "moved", "looked",  "jumped", "began", "target",   "aim",
    "owner",  "stamp",  "start", "look",         "wanted", "steps",  "owed", "begins", "silent", "jumps", "stopped", "cut",    "over",  "lingered", "frame",
    "marks",  "marked", "wind",  "weather_wind",
};
/// Of these a part is put back, or in a way of their own (`putBack`).
const by_hand = [_][]const u8{ "variant", "born", "aimed", "emitters", "told_from" };
/// These go on: what it is seen and heard as, and the memory it has.
const goes_on = [_][]const u8{
    "serial", "seen_as", "cause", "told", "recall", "track", "winds", "serials", "simulated", "layout", "unseen", "jumps_shown", "heard", "sounds",
};
/// Of an effect that a particle plays, which nobody can ask about, only
/// whether it was told to stop: with the one it hangs on.
const put_back_of_played = [_][]const u8{ "stopped", "cut", "over", "lingered" };

comptime {
    @setEvalBranchQuota(200_000);
    for (@typeInfo(Instance).@"struct".field_names) |field| {
        var said: usize = 0;
        for (put_back ++ by_hand ++ goes_on) |name| said += @intFromBool(std.mem.eql(u8, name, field));
        if (said != 1) @compileError("rewind.zig says once of every field of Instance what a rollback does to it; not of " ++ field);
    }
}

/// What played at the end of a frame.
pub const Saved = struct {
    frame: u64 = 0,
    starts: u32 = 0,
    origin: [3]f64 = @splat(0),
    list: []const One = &.{},

    const One = struct {
        /// As it was. Its memory is not in here, and its variant may be gone.
        instance: Instance,
        entry: u64,
        values: Values,
        /// Its entity, and what it points at, were still the ones it was
        /// given, and no others with the same id.
        follows: bool,
        aims: bool,
    };

    pub fn deinit(self: *Saved, allocator: Allocator) void {
        allocator.free(self.list);
        self.* = .{};
    }

    /// Bytes it holds.
    pub fn len(self: *const Saved) usize {
        return std.mem.sliceAsBytes(self.list).len;
    }
};

/// What plays now, for `restore`. `world` is the one its entities are in; null
/// where there is none.
pub fn save(system: *const System, world: ?*const World, allocator: Allocator) error{OutOfMemory}!Saved {
    const list = try allocator.alloc(Saved.One, system.instances.items.len);
    for (system.instances.items, list) |instance, *one| one.* = .{
        .instance = instance.*,
        .entry = instance.variant.entry.id,
        .values = instance.variant.values,
        .follows = if (instance.entity) |entity| isStill(world, entity, instance.born) else true,
        .aims = if (instance.target == .entity) isStill(world, instance.target.entity, instance.aimed) else true,
    };
    return .{ .frame = system.frame, .starts = system.starts, .origin = system.origin, .list = list };
}

fn isStill(world: ?*const World, entity: u32, since: u64) bool {
    return !(world orelse return true).bornAfter(entity, since);
}

/// Put what plays back to `saved`, after the world. What began since is set
/// aside: it never was, and the frames that run now say what goes on from it.
pub fn restore(system: *System, saved: *const Saved, world: ?*const World) error{OutOfMemory}!void {
    var list: std.ArrayList(*Instance) = try .initCapacity(system.allocator, saved.list.len + system.instances.items.len);
    errdefer list.deinit(system.allocator);
    try system.aside.ensureUnusedCapacity(system.allocator, system.instances.items.len);
    try system.keepSpare(saved.list.len);
    // Nothing fails from here on.
    var by: [3]f32 = undefined;
    for (&by, saved.origin, system.origin) |*lane, then, now| lane.* = @floatCast(then - now);
    if (!std.meta.eql(by, .{ 0, 0, 0 })) system.shiftOrigin(by);
    system.origin = saved.origin;
    system.frame = saved.frame;
    system.starts = saved.starts;
    for (saved.list) |*one| {
        const there = pull(&system.instances, one.instance.serial);
        const instance = there orelse makeAgain(system, one) orelse continue;
        putBack(system, instance, one, world, there == null);
        list.appendAssumeCapacity(instance);
    }
    for (system.instances.items) |instance| {
        // What its particles have played since goes on with it, unless it
        // never was itself.
        if (instance.cause != null) list.appendAssumeCapacity(instance) else system.aside.appendAssumeCapacity(instance);
    }
    system.instances.deinit(system.allocator);
    system.instances = list;
}

/// The instance `serial`, taken out of `list`.
fn pull(list: *std.ArrayList(*Instance), serial: u64) ?*Instance {
    for (list.items, 0..) |instance, index| if (instance.serial == serial) return list.orderedRemove(index);
    return null;
}

/// One that is there no more: another world had come, and with it nothing of
/// this one was left. Null when it cannot be had again.
fn makeAgain(system: *System, one: *const Saved.One) ?*Instance {
    if (one.instance.cause != null) return null;
    const entry = system.library.byId(one.entry) orelse return null;
    const instance = system.build(entry, &one.values, &one.instance) catch {
        log.warn("effect {s}: out of memory", .{entry.name});
        return null;
    };
    // It has been seen and heard as far as it had come.
    instance.unseen = false;
    instance.heard = instance.steps;
    instance.told = instance.steps;
    instance.jumps_shown = instance.jumps;
    // (What hums starts again with the next frame.)
    instance.sounds = @splat(system_mod.ended_sound);
    System.startAfresh(instance);
    return instance;
}

fn putBack(system: *System, instance: *Instance, one: *const Saved.One, world: ?*const World, made_again: bool) void {
    const then = &one.instance;
    if (instance.cause != null) {
        inline for (put_back_of_played) |name| @field(instance, name) = @field(then, name);
    } else {
        // Steps that are taken back have been written over older ones.
        const oldest = instance.oldestStep();
        const torn = made_again or instance.jumps != then.jumps or (oldest > 0 and then.steps <= oldest);
        // (The file may have changed since. It keeps the look it has now.)
        if (instance.variant.entry.id == one.entry) system.give(instance, &one.values) catch log.warn("effect {s}: out of memory", .{instance.variant.name()});
        inline for (put_back) |name| @field(instance, name) = @field(then, name);
        for (&instance.emitters, &then.emitters) |*state, *was| {
            state.birth = was.birth;
            state.seed = was.seed;
        }
        instance.told_from = oldest;
        // The world knows its entities by when they were made, and a rollback
        // has just made them all; its own is the one that is there now.
        if (world) |of| {
            if (then.born != std.math.maxInt(u64)) instance.born = if (one.follows) of.write_revision else 0;
            if (then.aimed != std.math.maxInt(u64)) instance.aimed = if (one.aims) of.write_revision else 0;
        }
        if (torn) relive(system, instance);
    }
    // The places it gave back when it was over.
    if (!instance.over) _ = system.fitPlaces(instance) catch false;
}

/// Write the record of `instance` anew, up to the step it is at: it stood
/// where it is now, and made what it makes in that time.
fn relive(system: *System, instance: *Instance) void {
    const now = instance.*;
    const emitters = instance.variant.compiled.emitters.len;
    const kept: u32 = @intCast(instance.track.len);
    for (&instance.emitters) |*state| state.birth = .{};
    instance.told_from = 0;
    instance.over = false;
    instance.steps = now.steps -| kept;
    const first = instance.steps;
    while (instance.steps < now.steps) system.record(instance, instance.place, instance.steps == first);
    // What it made before that is not known one by one, only how many.
    for (instance.emitters[0..emitters], now.emitters[0..emitters], 0..) |*state, *was, index| {
        const more = was.birth.serial -% state.birth.serial;
        for (instance.serials[index * kept ..][0..kept]) |*made| made.* +%= more;
    }
    instance.* = now;
    instance.told_from = 0;
}

/// A new frame has begun: what frames that ran again started goes on from what
/// was seen of the same thing before, and what is left of that never was.
pub fn agree(system: *System, hooks: *const system_mod.Hooks) void {
    if (system.aside.items.len == 0) return;
    for (likeness) |alike| for (system.instances.items) |instance| {
        if (!instance.unseen or instance.cause != null or !instance.looked) continue;
        const index = likest(system, instance, alike.named, alike.within) orelse continue;
        const old = system.aside.orderedRemove(index);
        goOn(instance, old);
        system.free(old);
        // This time it was called off.
        if (instance.cut) played.cut(system, instance);
    };
    for (system.aside.items) |old| {
        System.hush(old, hooks);
        played.cut(system, old);
        system.free(old);
    }
    system.aside.clearRetainingCapacity();
}

/// Which of those set aside `instance` is, as far as anybody can see: of those
/// that are like it the one that began at about the same time.
fn likest(system: *const System, instance: *const Instance, by_name: bool, within: f32) ?usize {
    var best: ?usize = null;
    var least: u64 = std.math.maxInt(u64);
    for (system.aside.items, 0..) |old, index| {
        if (old.unseen or !std.mem.eql(u8, old.variant.name(), instance.variant.name())) continue;
        if ((old.owner == null) != (instance.owner == null)) continue;
        const named = if (instance.owner) |owner| old.owner == owner else old.handle == instance.handle;
        if (by_name and !named) continue;
        if (!(instance_mod.distance(old.began, instance.began) <= within)) continue;
        const apart = @max(old.frame, instance.frame) - @min(old.frame, instance.frame);
        if (apart >= least) continue;
        least = apart;
        best = index;
    }
    return best;
}

/// `instance` is `old` for whoever sees and hears it.
fn goOn(instance: *Instance, old: *Instance) void {
    instance.unseen = false;
    instance.seen_as = old.seen_as;
    instance.told = old.told;
    instance.heard = old.heard;
    instance.jumps_shown = old.jumps_shown;
    std.mem.swap(@TypeOf(instance.sounds), &instance.sounds, &old.sounds);
    instance.layout = old.layout;
    const moved = instance_mod.distance(old.began, instance.began);
    const same = old.variant == instance.variant and old.seed == instance.seed and samePlaces(instance, old);
    // (Its particles are made from its own record then: a little elsewhere, a
    // little older or younger, with other dice.)
    if (!same or moved > same_place * instance.scale()) return System.startAfresh(instance);
    instance.simulated = old.simulated;
    for (&instance.emitters, &old.emitters) |*state, *was| {
        std.mem.swap([]params.Particle, &state.particles, &was.particles);
        std.mem.swap([][3]f32, &state.trail, &was.trail);
        std.mem.swap(u32, &state.trail_every, &was.trail_every);
    }
}

fn samePlaces(instance: *const Instance, old: *const Instance) bool {
    for (&instance.emitters, &old.emitters) |*state, *was| {
        if (state.places != was.places or state.particles.len != was.particles.len or state.trail.len != was.trail.len) return false;
    }
    return true;
}

test {
    _ = @import("rewind_tests.zig");
}

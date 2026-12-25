//! **Effects placed in the world** (docs/EFFECTS.md -> "On an entity"): what
//! each `Effect` component says, made to play by the system.
//!
//! Two halves that must not mix. `begin` and `advance` are the game's: the one
//! counts a component's starts, the other moves its `age` and ends an effect
//! that is over by turning `playing` off. Both go by the file and the
//! component alone, so every machine of a match and every replay writes the
//! same. `sync` is the picture's: it starts, changes and stops instances to
//! match the components as they are, whatever happened to them since the last
//! look: an edit, a script, a rollback, a level that was loaded.
//!
//! Where a host decides (docs/NETWORKING.md -> "State sync"), the game's half
//! runs on the host. Everybody else is told (`tell`) whether it plays and which
//! start this is, and shows each start once.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const effect_mod = @import("../components/effect.zig");
const settings_mod = @import("settings.zig");
const library_mod = @import("library.zig");
const params = @import("params.zig");
const system_mod = @import("system.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Effect = effect_mod.Effect;
const System = system_mod.System;
const Instance = system_mod.Instance;

/// How far an instance may be from its component's `age` before it is put
/// there: a slow frame stays under it, a script that writes `age` does not.
const most_apart: f32 = 0.12;
/// One that began no longer ago than this begins at its beginning and makes up
/// for the time, its sounds heard. What is older is found half over.
const just_now: f32 = system_mod.late_sound_seconds;
/// With no more than this left of it, one that the host says is over plays to
/// its own end here.
const nearly_over: f32 = 0.25;
/// Where a level that is being built shows a looping effect: far enough in
/// that a fire burns.
const still_seconds: f32 = 1.5;

/// The game's half of a tick, before `sync`: a component that was turned on
/// since the last one, put back to an earlier `age` or given another effect
/// starts once more.
pub fn begin(world: *World) void {
    for (world.entitiesWith(Effect)) |entity| {
        const now = world.getComponent(entity, Effect) orelse continue;
        if (now.told.by_host) continue;
        if (!now.playing) {
            if (now.was < 0 and now.age == 0) continue;
            // Turned on again it plays from its beginning.
            const effect = world.getComponentMut(entity, Effect) orelse continue;
            effect.age = 0;
            effect.was = -1;
            continue;
        }
        const stamp = stampOf(now);
        const another = now.was >= 0 and now.was_stamp != stamp;
        if (now.was >= 0 and now.age >= now.was and !another) continue;
        const effect = world.getComponentMut(entity, Effect) orelse continue;
        // The age is the last effect's as long as nobody wrote another.
        // (Written by a script it may be no number at all.)
        if ((another and effect.age == effect.was) or !(effect.age >= 0) or !std.math.isFinite(effect.age)) effect.age = 0;
        effect.starts +%= 1;
        effect.begun = effect.starts;
        effect.was = effect.age;
        effect.was_stamp = stamp;
    }
}

/// The game's half of a tick `seconds` long. After `sync` and the system's
/// tick, so an effect is as old as its component when both have run, and one
/// that starts makes the sound of its first moment.
pub fn advance(system: *System, world: *World, seconds: f32) void {
    for (world.entitiesWith(Effect)) |entity| {
        const now = world.getComponent(entity, Effect) orelse continue;
        if (now.told.by_host or !now.playing or now.effect_len == 0) continue;
        const entry = system.library.get(now.getEffect()) orelse continue;
        const lasts = entry.lasts orelse continue;
        const passed = seconds * System.keptSpeed(now.speed) * entry.definition.speed;
        if (!(passed > 0)) continue;
        const effect = world.getComponentMut(entity, Effect) orelse continue;
        effect.age += passed;
        effect.was = effect.age;
        // Half a step: a sum of sixtieths in an f32 is a hair short of its end.
        if (effect.age + entry.definition.warm < lasts - 0.5 * params.step_seconds) continue;
        effect.playing = false;
        effect.age = 0;
        effect.was = -1;
    }
}

/// The host's word on the effect of `entity`, just written into its component
/// (`net/replication.zig`): from now on it is the host that starts it here.
/// `with_age`: its `age` is the host's, too.
pub fn tell(world: *World, entity: Entity, with_age: bool) void {
    const now = world.getComponent(entity, Effect) orelse return;
    const last = now.told;
    if (last.by_host and last.playing == now.playing and last.starts == now.starts) return;
    const effect = world.getComponentMut(entity, Effect) orelse return;
    effect.told = .{
        .by_host = true,
        .with_age = with_age,
        .playing = effect.playing,
        .starts = effect.starts,
        .shown = if (last.by_host) last.shown else seenOf(effect),
    };
}

/// The last start this machine's player has seen, when the host speaks of an
/// effect for the first time. Who comes in sees what plays then, and nothing
/// that is over. What an action made here before the host did has begun here
/// too, and a short one is over by now: it is not seen again.
fn seenOf(effect: *const Effect) u8 {
    if (!effect.playing or effect.begun == effect.starts) return effect.starts;
    return effect.starts -% 1;
}

/// The match with that host is over: from here on the game on this machine
/// starts and ends them, from where they are.
pub fn forgetHost(system: *const System, world: *World) void {
    for (world.entitiesWith(Effect)) |entity| {
        const now = world.getComponent(entity, Effect) orelse continue;
        if (!now.told.by_host) continue;
        const effect = world.getComponentMut(entity, Effect) orelse continue;
        effect.told = .{};
        effect.was_stamp = stampOf(effect);
        effect.age = if (effect.playing) ageOf(system, world, entity, effect.was_stamp) else 0;
        effect.was = if (effect.playing) effect.age else -1;
    }
}

/// How long the instance of `entity`'s component has played, when it is one
/// that ends by itself.
fn ageOf(system: *const System, world: *const World, entity: Entity, stamp: u64) f32 {
    const instance = ownOf(system, world, entity, stamp) orelse return 0;
    if (instance.variant.entry.lasts == null) return 0;
    return @max(instance.time() - instance.definition().warm, 0);
}

/// Make what plays match the components. `still` is a game that is stopped:
/// what loops stands at one moment, what would play once is not there.
pub fn sync(system: *System, world: *World, still: bool) void {
    const entities = world.entitiesWith(Effect);
    if (system.still != still) {
        // The game begins or ends: what stood still starts to play, and the
        // other way round.
        for (system.instances.items) |instance| if (instance.owner != null) system.stopInstance(instance, .now);
        system.still = still;
    }
    if (system.looked_ahead != still) {
        // Those that wait to be turned on: whoever draws gets ready for them.
        system.looked_ahead = still;
        for (entities) |entity| if (world.getComponent(entity, Effect)) |effect| system.library.expect(effect.getEffect());
    }
    for (system.instances.items) |instance| instance.wanted = false;
    for (entities) |entity| {
        const effect = world.getComponent(entity, Effect) orelse continue;
        follow(system, world, entity, effect, still);
    }
    // Whose component is gone, or turned off.
    for (system.instances.items) |instance| {
        const owner = instance.owner orelse continue;
        if (instance.wanted or instance.stopped != null) continue;
        if (endsAsTold(world, owner, instance)) {
            instance.owner = null;
        } else system.stopInstance(instance, if (still) .now else .let_go);
    }
}

/// Whether the host's has ended and this one, a little behind it, is as good
/// as over too: the last of it is left to it. (One the host stopped halfway is
/// let go.)
fn endsAsTold(world: *const World, owner: Entity, instance: *const Instance) bool {
    const effect = world.getComponent(owner, Effect) orelse return false;
    const lasts = instance.variant.entry.lasts orelse return false;
    return effect.told.by_host and !effect.told.playing and lasts - instance.time() <= nearly_over;
}

fn follow(system: *System, world: *World, entity: Entity, effect: *const Effect, still: bool) void {
    if (effect.effect_len == 0) return;
    const told = effect.told.by_host and !still;
    const playing = if (told) effect.told.playing else effect.playing;
    const starts = if (told) effect.told.starts else effect.starts;
    // Started by the host, and not shown here yet. A short one can be over by
    // now: it came and went between two messages.
    const missed = told and starts != effect.told.shown;
    if (!playing and !missed) return;
    const entry = system.library.get(effect.getEffect()) orelse return;
    const once = entry.lasts != null;
    if (still and once) return;
    // What nobody told us the age of has only just begun.
    const age: f32 = if (told and !effect.told.with_age) 0 else effect.age;
    const moment = age + entry.definition.warm;
    const stamp = stampOf(effect);
    var own = ownOf(system, world, entity, stamp);
    if (own) |instance| if (instance.start != starts) {
        if (!once and told and effect.was >= 0) {
            // It burned here before the host first spoke of it.
            instance.start = starts;
        } else if (once and age > just_now) {
            // Put somewhere else in its time.
            instance.start = starts;
            system.seekIn(instance, moment);
        } else {
            // What lives of the last one finishes while the next one begins.
            system.stopInstance(instance, .let_go);
            own = null;
        }
    };
    // Told of nothing new, and none plays: it was seen to its end here. (One
    // that goes on may have been turned away for want of room.)
    if (own == null and told and !(if (once) missed else playing)) return noteShown(world, entity, starts);
    const instance = own orelse start(system, world, entity, effect, entry, stamp, starts, age, still) orelse {
        // While it plays there may be room for it yet.
        return if (told and !playing) noteShown(world, entity, starts);
    };
    if (told) noteShown(world, entity, starts);
    instance.wanted = true;
    if (instance.over) {
        // At its end a moment before its component is: it waits for that.
        instance.lingered = 0;
        return;
    }
    instance.size = System.keptSize(effect.size);
    instance.speed = System.keptSpeed(effect.speed);
    instance.weather_wind = System.keptShare(effect.weather_wind);
    instance.on.position = .{ effect.offset[0], effect.offset[1], effect.offset[2] };
    instance.target = if (effect.target == sparse_set.null_entity) .none else .{ .entity = effect.target };
    setValues(system, instance, effect);
    if (own != null and once and !told and @abs(instance.time() - moment) > most_apart) system.seekIn(instance, moment);
    // The host's is over already: this one ends by itself.
    if (!playing) instance.owner = null;
}

/// The instance `entity`'s component has started and not stopped, over or not.
fn ownOf(system: *const System, world: *const World, entity: Entity, stamp: u64) ?*Instance {
    for (system.instances.items) |instance| {
        if (instance.owner != entity or instance.stopped != null or instance.stamp != stamp) continue;
        if (!world.bornAfter(entity, instance.born)) return instance;
    }
    return null;
}

/// Remember that this start of the host's has been shown.
fn noteShown(world: *World, entity: Entity, starts: u8) void {
    const now = world.getComponent(entity, Effect) orelse return;
    if (now.told.shown == starts and now.was < 0) return;
    const effect = world.getComponentMut(entity, Effect) orelse return;
    effect.told.shown = starts;
    // From here on it is all the host's.
    effect.was = -1;
}

/// What the component plays: another effect, or other dice, is another start.
fn stampOf(effect: *const Effect) u64 {
    return std.hash.Wyhash.hash(@as(u32, @bitCast(effect.seed)), effect.getEffect());
}

fn start(system: *System, world: *World, entity: Entity, effect: *const Effect, entry: *library_mod.Entry, stamp: u64, starts: u8, age: f32, still: bool) ?*Instance {
    // The same dice on every machine, and other ones for the torch beside it
    // and for the next hit.
    const seed: u32 = if (effect.seed > 0) @intCast(effect.seed) else @truncate(std.hash.Wyhash.hash(@as(u64, starts) << 32 | entity, effect.getEffect()) | 1);
    const once = entry.lasts != null;
    const recent = once and age <= just_now;
    const instance = system.playFor(entity, &.{
        .name = effect.getEffect(),
        .entity = entity,
        .since = world.write_revision,
        .seed = seed,
        .size = effect.size,
        .speed = effect.speed,
        .weather_wind = effect.weather_wind,
        .from = if (recent) 0 else if (once) age else if (still) still_seconds else 0,
        .quiet = still,
    }) orelse return null;
    instance.stamp = stamp;
    instance.start = starts;
    // The component names its target anew each tick.
    instance.aimed = std.math.maxInt(u64);
    if (recent) instance.owed = @max(age, 0) * params.steps_per_second;
    return instance;
}

/// The component's colour, strength and rows as the file's settings. Looked
/// at anew only when one of them changed.
fn setValues(system: *System, instance: *Instance, effect: *const Effect) void {
    var hasher = std.hash.Wyhash.init(instance.variant.entry.id);
    hasher.update(std.mem.asBytes(&effect.strength));
    hasher.update(std.mem.asBytes(&[4]f32{ effect.color[0], effect.color[1], effect.color[2], effect.color[3] }));
    for (effect.settingList()) |*row| {
        hasher.update(row.getName());
        hasher.update(std.mem.asBytes(&row.value));
        hasher.update(std.mem.asBytes(&[4]f32{ row.color[0], row.color[1], row.color[2], row.color[3] }));
    }
    const look = hasher.final();
    if (look == instance.look) return;
    instance.look = look;
    const definition = instance.definition();
    var values: settings_mod.Values = .{};
    if (settings_mod.indexOf(definition, "strength")) |index| if (definition.settings[index].number) |own| {
        settings_mod.set(&values, definition, "strength", .{ .number = own * effect.strength }) catch {};
    };
    if (effect.color[3] > 0) settings_mod.set(&values, definition, "color", .{ .color = colorOf(effect.color) }) catch {};
    // A row the file has no setting for is `zigame check`'s to tell.
    for (effect.settingList()) |*row| {
        const index = settings_mod.indexOf(definition, row.getName()) orelse continue;
        const value: settings_mod.Value = if (definition.settings[index].color != null) .{ .color = colorOf(row.color) } else .{ .number = row.value };
        settings_mod.set(&values, definition, row.getName(), value) catch {};
    }
    system.give(instance, &values) catch {};
}

fn colorOf(color: math.Vec) [4]f32 {
    return .{ color[0], color[1], color[2], color[3] };
}

test {
    _ = @import("placed_tests.zig");
}

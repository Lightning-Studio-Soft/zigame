//! **Playing a cue** (docs/NETWORKING.md → "Cues"): what a moment looks and
//! sounds like, by name — a hit, a heal, a door that slams. The file says what
//! it is made of (`cues/cue_file.zig`); `play` starts it, for a script
//! (`zigame.cue`), a reaction row (`"do":"cue"`), a skill and the `play_cue`
//! tool alike.
//!
//! A cue changes nothing a rule reads, and that is what makes it cheap to
//! share: a state-sync match sends its name, its place and its seed
//! (`net/cues.zig`) and every machine makes the rest itself.
//!
//! - **The effect** is an entity that plays an effect by its name
//!   (docs/EFFECTS.md), or one made from a prefab with only what is seen and
//!   heard kept. It is in the world like anything else, so a rollback and a
//!   refused action (`action_undo.zig`) take it back with no code of their own.
//! - **The sound** is a one-shot of the mixer, its pitch rolled from the seed.
//! - **The animation** plays once on a layer of the entity the cue is about.
//!
//! In lockstep and rollback every machine plays every cue; with none played a
//! tick pays nothing.
const std = @import("std");
const zm = @import("zmath");
const ops_mod = @import("ops.zig");
const action_ops = @import("action_ops.zig");
const art_style_ops = @import("art_style_ops.zig");
const audio_ops = @import("audio_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const scene_ops = @import("scene_ops.zig");
const core = @import("../core.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const actions = @import("../net/actions.zig");
const cue_file = @import("../cues/cue_file.zig");
const effect_component = @import("../components/effect.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const prefab_mod = @import("../scene/prefab.zig");
const reactions = @import("../components/reactions.zig");
const serialization = @import("../scene/serialization.zig");
const cue_calls = @import("../scripting/cue_calls.zig");
const api = @import("api.zig");
const log = @import("../util/log.zig").scoped(.cues);

const Entity = core.ecs.Entity;
const Session = ops_mod.Session;
const World = core.ecs.World;
const Vec = math.Vec;
const Cue = cue_file.Cue;

comptime {
    // Every name a cue may give fits into the component.
    std.debug.assert(cue_file.max_name_len < effect_component.name_capacity);
}

/// The most entities of effects alive at once: the oldest effects go to make
/// room, so a fight that never stops costs the same after an hour.
pub const max_effects: usize = 256;
/// The most entities one effect may be made of: a cue with a bigger one is not
/// played.
pub const max_parts: usize = cue_file.max_effect_parts;
/// Cues remembered: enough to count the ones of a tick.
pub const recent_len: usize = 128;

/// What to play.
pub const Request = struct {
    /// A cue's name, or the path of a sound, a prefab or an effect file.
    name: []const u8,
    /// Whom it is about: it is played where that is, and its animation is theirs.
    entity: ?Entity = null,
    /// A place in the world, in the entity's stead.
    at: ?Vec = null,
    /// Which way the effect's top points: a surface's normal, a blow's direction.
    normal: ?Vec = null,
    /// What its dice start from; null rolls one every machine agrees on.
    seed: ?u32 = null,
    /// The size of the effect.
    scale: f32 = 1,
    /// The one player whose machine plays it, in a state-sync match; 0 is all.
    to: u8 = 0,
};

/// The action a cue is part of: what a machine that started the action itself
/// knows its own by.
pub const Part = struct {
    slot: u8,
    number: u32,
    /// 0 for the action's own, else the place, from 1, of the thing it made
    /// that the cue is about (a bullet's hit).
    made: u8 = 0,
    /// Its place among that one's cues.
    nth: u8 = 0,
};

/// One cue as it was played: all another machine needs to play it too.
pub const Played = struct {
    name: Name = .{},
    hash: u32 = 0,
    /// This machine's count of them, from 1.
    number: u32 = 0,
    tick: u64 = 0,
    seed: u32 = 0,
    /// The seed is its own, and no other machine can work it out.
    seeded: bool = false,
    scale: f32 = 1,
    entity: ?Entity = null,
    /// `at` was given; else it is where the entity was.
    placed: bool = false,
    at: Vec = math.vec3_zero,
    normal: ?Vec = null,
    to: u8 = 0,
    /// Its place among the cues of its name about its entity in its tick.
    nth: u8 = 0,
    part: ?Part = null,

    /// About nobody and at no place, as a screen's button is: this machine
    /// hears it, and there is nowhere to see it.
    fn isNowhere(self: *const Played) bool {
        return self.entity == null and !self.placed;
    }
};

pub const Name = actions.Text(cue_file.max_name_len);

/// The mark on every entity of an effect: a hidden store, never in a file.
pub const Effect = struct {
    number: u32,
    /// Where one that rides on its entity was last (`keepPlaces`).
    was: ?math.Mat = null,
};

/// Who passes cues on to other machines.
pub const Sink = struct {
    ctx: *anyopaque,
    played: *const fn (ctx: *anyopaque, session: *Session, cue: *const Cue, played: *const Played) void,
    /// The action that made `entity`, when it is one this machine knows.
    maker: *const fn (ctx: *anyopaque, session: *Session, entity: Entity) ?Part,
    /// What `entity` is called on the host: seeds are rolled with it.
    host_id: *const fn (ctx: *anyopaque, entity: Entity) Entity,
    /// Forget every cue after the first `count` of this machine.
    take_back: *const fn (ctx: *anyopaque, count: u64) void,
};

pub const State = struct {
    cache: cue_file.Cache = .{},
    sink: ?Sink = null,
    /// The player at this machine while a state-sync match steps: 0 is a server
    /// nobody sits at, which shows nothing. Null (alone, lockstep, rollback:
    /// every machine holds the whole game): everything is shown.
    local: ?u8 = null,
    /// Cues played since the run began.
    played: u64 = 0,
    /// Refused since: no such cue, an entity gone.
    refused: u64 = 0,
    recent: [recent_len]Played = @splat(.{}),
    /// What of the last cue could not be shown: a sound that is not there, a
    /// layer its animation has nowhere to play on. Logged once a run.
    trouble: actions.Text(200) = .{},
    warned: bool = false,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.cache.deinit(allocator);
    }

    /// Back to the start of a run. (`sink` and `local` are the match's.)
    pub fn reset(self: *State) void {
        self.played = 0;
        self.refused = 0;
        self.warned = false;
    }

    /// The cue played `back` ago, 0 the last; null past what is remembered.
    /// The list still holds what a rollback took back, where older ones were:
    /// an entry counts while its number is the one that was played then.
    pub fn last(self: *const State, back: u64) ?*const Played {
        if (back >= @min(self.played, recent_len)) return null;
        const then = self.played - back;
        const one = &self.recent[@intCast((then - 1) % recent_len)];
        return if (one.number == @as(u32, @truncate(then))) one else null;
    }

    /// A rollback went back to when `count` had been played: what came after is
    /// played again when it happens.
    pub fn wentBackTo(self: *State, count: u64) void {
        self.played = count;
    }

    /// Forget every cue after the first `count`: an action that was refused.
    pub fn takeBackTo(self: *State, count: u64) void {
        if (self.played <= count) return;
        self.played = count;
        if (self.sink) |sink| sink.take_back(sink.ctx, count);
    }

    /// Whether a cue `to` that player (0: everyone) is played at this machine.
    fn shows(self: *const State, to: u8) bool {
        const here = self.local orelse return true;
        return here != 0 and (to == 0 or to == here);
    }

    fn note(self: *State, played: *const Played) void {
        self.recent[@intCast(self.played % recent_len)] = played.*;
        self.played += 1;
    }
};

pub const Result = union(enum) {
    /// Its number, from 1.
    number: u32,
    refused: []const u8,
};

/// **Play a cue**, on this machine and, in a state-sync match, on every other
/// that should see it. Refused, nothing was played and the reason says why.
pub fn play(self: *Session, request: Request) Result {
    const state = &self.cues;
    const cue = judge(self, &request) catch |err| {
        state.refused += 1;
        return .{ .refused = reasonOf(err) };
    };
    var played = Played{
        .name = Name.of(request.name),
        .hash = actions.nameHash(request.name),
        .number = @truncate(state.played + 1),
        .tick = action_ops.tickOf(self),
        .scale = request.scale,
        .entity = request.entity,
        .placed = request.at != null,
        .at = request.at orelse if (request.entity) |entity| placeOf(self, entity) else math.vec3_zero,
        .normal = if (request.normal) |normal| unit(normal) else null,
        .to = request.to,
    };
    number(self, &played);
    if (request.seed) |seed| {
        played.seed = seed;
        played.seeded = true;
    }
    state.note(&played);
    if (state.shows(request.to)) show(self, cue, &played);
    if (state.sink) |sink| {
        if (!played.isNowhere()) sink.played(sink.ctx, self, cue, &played);
    }
    return .{ .number = played.number };
}

/// The `play_cue` tool: play one for someone to look at and listen to, and say
/// in words what was started. The caller frees them.
pub fn opPlayCue(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.PlayCueRequest) api.Error![]u8 {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (self.play_state == .stopped) return fail("the game is not playing: start it first (play)", error.NotSupported);
    self.cues.trouble = .{};
    switch (play(self, .{
        .name = request.name,
        .entity = request.entity,
        .at = if (request.at) |at| math.vec3(at[0], at[1], at[2]) else if (request.entity == null) math.vec3_zero else null,
        .normal = if (request.normal) |normal| math.vec3(normal[0], normal[1], normal[2]) else null,
        .seed = request.seed,
        .scale = request.scale,
    })) {
        .refused => |reason| return fail(reason, if (request.entity != null and !self.world.isAlive(request.entity.?)) error.NotFound else error.InvalidField),
        .number => {},
    }
    const played = self.cues.last(0).?;
    const cue = self.cues.cache.get(self.allocator, self.project.root, request.name).?;
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    sayPlayed(self, cue, played, &text.writer) catch return error.OutOfMemory;
    return text.toOwnedSlice();
}

fn fail(detail: []const u8, mapped: api.Error) api.Error {
    log.err("play_cue: {s}", .{detail});
    return mapped;
}

fn sayPlayed(self: *Session, cue: *const Cue, played: *const Played, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var parts: usize = 0;
    for (self.world.componentsWith(Effect)) |effect| parts += @intFromBool(effect.number == played.number);
    try writer.print("{s}:", .{played.name.slice()});
    if (parts > 0) try writer.print(" {s} ({d} {s} for {d} s),", .{ cue.getEffect(), parts, if (parts == 1) "entity" else "entities", @round(lifeOf(self, cue) * 100) / 100 });
    if (cue.sound_len > 0) try writer.print(" {s} on {s},", .{ cue.getSound(), if (cue.bus_len > 0) cue.getBus() else "sfx" });
    if (cue.animation_len > 0) try writer.print(" the clip {s},", .{cue.getAnimation()});
    if (cue.trigger_len > 0) try writer.print(" the trigger {s},", .{cue.getTrigger()});
    try writer.print(" at {d:.2} {d:.2} {d:.2}, seed {d}.", .{ played.at[0], played.at[1], played.at[2], played.seed });
    if (self.audio == null and cue.sound_len > 0) try writer.writeAll(" Nothing is heard here: this session has no mixer.");
    if (self.cues.trouble.len > 0) try writer.print(" Not all of it: {s}.", .{self.cues.trouble.slice()});
}

/// `zigame.cue`: `ScriptRuntime.cue_hook`.
pub fn scriptPlay(ctx: *anyopaque, asked: cue_calls.Asked) cue_calls.Answer {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return switch (play(self, .{
        .name = asked.name,
        .entity = asked.entity,
        .at = asked.at,
        .normal = asked.normal,
        .seed = asked.seed,
        .scale = asked.scale,
        .to = asked.to,
    })) {
        .number => |one| .{ .number = one },
        .refused => |reason| .{ .refused = reason },
    };
}

/// A reaction row's `"do":"cue"`: `reactions.Context.cue`.
pub fn playRow(ctx: *anyopaque, name: []const u8, entity: ?Entity) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    switch (play(self, .{ .name = name, .entity = entity })) {
        .number => {},
        .refused => |reason| warnOnce(self, "a reaction row's cue \"{s}\": {s}", .{ name, reason }),
    }
}

/// Play what another machine sent.
pub fn playSent(self: *Session, played: *const Played) void {
    const cue = self.cues.cache.get(self.allocator, self.project.root, played.name.slice()) orelse return;
    var own = played.*;
    if (own.entity) |entity| {
        if (!self.world.isAlive(entity)) own.entity = null;
        if (!own.placed and own.entity != null) own.at = placeOf(self, entity);
    }
    own.number = @truncate(self.cues.played + 1);
    self.cues.note(&own);
    show(self, cue, &own);
}

const Refusal = error{ BadName, NoSuchPlayer, EntityGone, NotFinite, NoSuchCue, TooManyParts };

fn judge(self: *Session, request: *const Request) Refusal!*const Cue {
    if (request.name.len == 0 or request.name.len > cue_file.max_name_len) return error.BadName;
    if (request.to >= action_ops.max_slots) return error.NoSuchPlayer;
    if (request.entity) |entity| {
        if (!self.world.isAlive(entity)) return error.EntityGone;
    }
    if (!std.math.isFinite(request.scale) or request.scale <= 0) return error.NotFinite;
    for ([_]?Vec{ request.at, request.normal }) |given| {
        const lanes: [4]f32 = given orelse continue;
        for (lanes[0..3]) |lane| {
            if (!std.math.isFinite(lane)) return error.NotFinite;
        }
    }
    const cue = self.cues.cache.get(self.allocator, self.project.root, request.name) orelse return error.NoSuchCue;
    return if (partsOf(self, cue) > max_parts) error.TooManyParts else cue;
}

/// How many entities the effect of `cue` is made of. 0: it has none, or one
/// that cannot be read, which `startEffect` says.
fn partsOf(self: *Session, cue: *const Cue) usize {
    switch (cue_file.lookOf(cue.getEffect())) {
        .neither => return 0,
        .effect => return @intFromBool(self.effects.library.get(cue.getEffect()) != null),
        .prefab => {},
    }
    var diag = serialization.Diag{};
    const effect = self.prefabs.base(cue.getEffect(), &diag) catch return 0;
    return effect.world.entityCount();
}

/// Seconds the effect of `cue` stays: an effect that ends by itself plays to
/// its end.
fn lifeOf(self: *Session, cue: *const Cue) f32 {
    if (cue_file.lookOf(cue.getEffect()) != .effect) return cue.life;
    const entry = self.effects.library.get(cue.getEffect()) orelse return cue.life;
    const whole = (entry.lasts orelse return cue.life) - entry.definition.warm;
    const speed = entry.definition.speed;
    return if (speed > 0) @max(cue.life, whole / speed) else cue.life;
}

fn reasonOf(refusal: Refusal) []const u8 {
    return switch (refusal) {
        error.BadName => "a cue's name is 1 to 95 bytes",
        error.NoSuchPlayer => "no such player",
        error.EntityGone => "its entity is gone",
        error.NotFinite => "a place, a direction and a scale are finite numbers, the scale above 0",
        error.NoSuchCue => "no cue of that name can be read (cues/<name>.cue.json, a sound, a prefab or an effect file)",
        error.TooManyParts => std.fmt.comptimePrint("its effect has more than {d} entities", .{max_parts}),
    };
}

/// Where an entity stands in the world.
fn placeOf(self: *const Session, entity: Entity) Vec {
    const position = hierarchy.worldTransform(&self.world, entity).position;
    return math.vec3(position[0], position[1], position[2]);
}

fn unit(vector: Vec) ?Vec {
    const length = math.length3(vector)[0];
    if (!(length > 1e-6)) return null;
    return math.vec3(vector[0] / length, vector[1] / length, vector[2] / length);
}

// ─── The dice ───────────────────────────────────────────────────────────────

/// Its place among its like, and the seed that follows from it. A cue of an
/// action rolls with the action's own seed; any other with its tick, its name
/// and whom it is about, which every machine of a match knows alike.
fn number(self: *Session, played: *Played) void {
    const state = &self.cues;
    if (self.actions.running) |*action| {
        played.part = .{ .slot = action.slot, .number = action.number };
    } else if (state.sink) |sink| {
        if (played.entity) |entity| played.part = sink.maker(sink.ctx, self, entity);
    }
    var back: u64 = 0;
    while (state.last(back)) |one| : (back += 1) {
        if (one.tick == played.tick and one.hash == played.hash and one.entity == played.entity) played.nth +|= 1;
        const part = if (played.part) |*part| part else continue;
        const other = one.part orelse continue;
        if (other.slot != part.slot or other.number != part.number or other.made != part.made) continue;
        part.nth = @max(part.nth, other.nth +| 1);
    }
    if (self.actions.running) |*action| {
        played.seed = fold(action.seed(), played.part.?.nth, 0);
        played.seeded = true;
        return;
    }
    const about: Entity = if (played.entity) |entity| (if (state.sink) |sink| sink.host_id(sink.ctx, entity) else entity) else core.ecs.null_entity;
    played.seed = seedOf(played.tick, played.hash, about, played.nth);
}

/// The seed of a cue no action started, as every machine works it out.
pub fn seedOf(tick: u64, hash: u32, about: Entity, nth: u8) u32 {
    return fold(@as(u32, @truncate(tick)) ^ hash, @intCast(about), nth);
}

/// Seeds are 14 bits: two bytes on the wire, and nobody tells 16,000 pictures
/// of a hit apart.
fn fold(first: u32, second: u32, third: u32) u32 {
    var key: [12]u8 = undefined;
    std.mem.writeInt(u32, key[0..4], first, .little);
    std.mem.writeInt(u32, key[4..8], second, .little);
    std.mem.writeInt(u32, key[8..12], third, .little);
    return @as(u32, @intCast(std.hash.Wyhash.hash(0x6375_6573, &key) >> 50)) + 1;
}

/// The `index`-th number in [0, 1) of a seed.
pub fn roll(seed: u32, index: u32) f32 {
    var key: [8]u8 = undefined;
    std.mem.writeInt(u32, key[0..4], seed, .little);
    std.mem.writeInt(u32, key[4..8], index, .little);
    const bits: u24 = @truncate(std.hash.Wyhash.hash(0x726f_6c6c, &key));
    return @as(f32, @floatFromInt(bits)) / 16_777_216.0;
}

// ─── What is seen and heard ─────────────────────────────────────────────────

fn show(self: *Session, cue: *const Cue, played: *const Played) void {
    if (cue.effect_len > 0) {
        if (played.isNowhere()) {
            warnOnce(self, "cue \"{s}\": its effect has nowhere to be: play it about an entity or at a place", .{played.name.slice()});
        } else startEffect(self, cue, played);
    }
    if (cue.sound_len > 0) startSound(self, cue, played);
    if (cue.animation_len > 0 or cue.trigger_len > 0) startAnimation(self, cue, played);
    const name = if (played.entity) |entity| self.world.getName(entity) orelse "" else "";
    self.event_log.recordFmt(.script_event, played.entity, name, "{{\"event\":\"cue\",\"cue\":{f}}}", .{std.json.fmt(played.name.slice(), .{})});
    if (self.scripts) |scripts| cue_calls.queueShown(scripts, &.{
        .name = played.name.slice(),
        .entity = played.entity,
        .at = played.at,
        .normal = played.normal,
        .seed = played.seed,
        .scale = played.scale,
    });
}

/// **The one place a cue's effect starts.**
fn startEffect(self: *Session, cue: *const Cue, played: *const Played) void {
    const path = cue.getEffect();
    const look = cue_file.lookOf(path);
    if (look == .neither) {
        return warnOnce(self, "cue \"{s}\": its effect is a prefab (prefabs/<name>.json) or an effect's name (explosion), not \"{s}\"", .{ played.name.slice(), path });
    }
    const parts = partsOf(self, cue);
    if (parts > max_parts) return warnOnce(self, "cue \"{s}\": {s} has {d} entities, and an effect {d} at most", .{ played.name.slice(), path, parts, max_parts });
    if (look == .effect and parts == 0) return warnOnce(self, "cue \"{s}\": {s}: {s}", .{ played.name.slice(), path, self.effects.library.whyNot(path) });
    const world = &self.world;
    makeRoom(self, parts);
    var diag = serialization.Diag{};
    var name_buffer: [48]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buffer, "cue {s}", .{played.name.slice()[0..@min(played.name.slice().len, 40)]}) catch "cue";
    const made: anyerror!Entity = if (look == .effect) makePlaying(world, path, name) else prefab_mod.instantiate(self.allocator, &self.prefabs, world, path, null, name, &diag);
    const root = made catch |err| {
        return warnOnce(self, "cue \"{s}\": {s}: {s}", .{ played.name.slice(), path, if (diag.message().len > 0) diag.message() else @errorName(err) });
    };
    art_style_ops.styleNew(self, root, null);
    const count = dress(self, root, lifeOf(self, cue), played);
    place(self, root, cue, played);
    if (played.entity) |entity| scene_ops.claimLikeTree(self, root, entity);
    if (count == 0) world.destroyEntity(root);
}

/// An entity that plays the effect called `effect_name`.
fn makePlaying(world: *World, effect_name: []const u8, name: []const u8) !Entity {
    const entity = try world.createEntity();
    errdefer world.destroyEntity(entity);
    try world.setName(entity, name);
    var effect: components.Effect = .{};
    effect.setEffect(effect_name);
    try world.setComponent(entity, components.Transform, .{});
    try world.setComponent(entity, components.Effect, effect);
    return entity;
}

/// Keep what is seen and heard of an instance, for `life` seconds, its dice
/// thrown with the cue's seed. Answers how many entities it has, which are no
/// more than `max_parts`.
fn dress(self: *Session, root: Entity, life: f32, played: *const Played) u32 {
    const world = &self.world;
    var parts: [max_parts]Entity = undefined;
    var count: usize = 1;
    parts[0] = root;
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const entity = parts[index];
        for (world.getChildren(entity) orelse &.{}) |child| {
            if (count == parts.len) break;
            parts[count] = child;
            count += 1;
        }
        // A part that goes sooner still does; none stays longer.
        const own = if (world.getComponent(entity, components.Lifetime)) |lifetime| lifetime.seconds else life;
        for (self.registry.allMetas()) |*meta| {
            const bytes = world.getComponentByMetaMut(entity, meta) orelse continue;
            if (!isForShow(meta)) {
                world.removeComponentByMeta(entity, meta);
                continue;
            }
            // What moves goes on moving, and starts nothing when it arrives.
            if (meta.rowTable(reactions.table_name)) |rows| bytes[rows.count_offset] = 0;
        }
        if (world.getComponentMut(entity, components.ParticleEmitter)) |emitter| {
            emitter.seed = fold(played.seed, emitter.seed, @intCast(index)) | 1;
        }
        if (world.getComponentMut(entity, components.Effect)) |effect| {
            effect.seed = @intCast(fold(played.seed, @bitCast(effect.seed), @intCast(index)) | 1);
            // An effect goes by its own size, not by its entity's.
            effect.size *= played.scale;
            effect.offset *= @splat(played.scale);
        }
        world.setComponent(entity, components.Lifetime, .{ .seconds = @min(own, life) }) catch {};
        world.setComponent(entity, Effect, .{ .number = played.number }) catch {};
    }
    return @intCast(count);
}

/// Put the effect where the cue is, facing where it faces.
fn place(self: *Session, root: Entity, cue: *const Cue, played: *const Played) void {
    const world = &self.world;
    var shape: components.Transform = if (world.getComponent(root, components.Transform)) |own| own.* else .{};
    shape.position = math.vec3_zero;
    shape.scale *= math.vec3(played.scale, played.scale, played.scale);
    const facing = if (played.normal) |normal|
        turnUpTo(normal)
    else if (played.entity) |entity|
        hierarchy.worldTransform(world, entity).rotation
    else
        math.qidentity;
    var matrix = math.mul(shape.toMat4(), math.quatToMat(facing));
    matrix[3] = math.vec4(played.at[0], played.at[1], played.at[2], 1);
    if (cue.follow) follow: {
        const above = played.entity orelse break :follow;
        world.setParent(root, above) catch break :follow;
        if (world.getComponentMut(root, Effect)) |effect| effect.was = matrix;
        matrix = math.mul(matrix, zm.inverse(hierarchy.worldMatrix(world, above)));
    }
    world.setComponent(root, components.Transform, hierarchy.decompose(matrix)) catch {};
}

/// **An effect that rides on a thing stays where it was when that goes.** What
/// is under a destroyed entity is left to itself, and its place, measured from
/// the thing until then, would be measured from the middle of the world. Every
/// tick, after what moves and destroys and before the particles.
pub fn keepPlaces(self: *Session) void {
    const world = &self.world;
    for (world.entitiesWith(Effect), 0..) |entity, index| {
        const was = world.componentsWith(Effect)[index].was orelse continue;
        const rides = world.getParent(entity) != null;
        const effect = world.getComponentMut(entity, Effect) orelse continue;
        effect.was = if (rides) hierarchy.worldMatrix(world, entity) else null;
        if (!rides) world.setComponent(entity, components.Transform, hierarchy.decompose(was)) catch {};
    }
}

/// The floating origin moved the world by so many `cells` of `cell` metres.
pub fn shiftOrigin(self: *Session, cells: [3]i32, cell: f32) void {
    for (self.world.entitiesWith(Effect)) |entity| {
        const effect = self.world.getComponentMut(entity, Effect) orelse continue;
        const was = if (effect.was) |*matrix| matrix else continue;
        var at: [4]f32 = was[3];
        for (0..3) |axis| at[axis] = floating_origin.shifted(at[axis], cells[axis], cell);
        was[3] = at;
    }
}

/// The shortest turn that takes up to `direction`, a unit vector.
fn turnUpTo(direction: Vec) math.Quat {
    if (direction[1] < -0.99999) return math.vec4(1, 0, 0, 0);
    return zm.normalize4(math.vec4(direction[2], 0, -direction[0], 1 + direction[1]));
}

/// The oldest effects go until `parts` more entities find room.
fn makeRoom(self: *Session, parts: usize) void {
    const world = &self.world;
    while (world.entitiesWith(Effect).len + parts > max_effects) {
        var index = world.entitiesWith(Effect).len;
        if (index == 0) return;
        var oldest: u32 = std.math.maxInt(u32);
        for (world.componentsWith(Effect)) |effect| oldest = @min(oldest, effect.number);
        while (index > 0) {
            index -= 1;
            const entity = world.entitiesWith(Effect)[index];
            if (world.getComponent(entity, Effect).?.number == oldest) world.destroyEntity(entity);
        }
    }
}

/// Whether an effect keeps a component of its prefab: what it looks like, what
/// it sounds like and how that moves. A body, a script or a rule would change
/// the game, and a camera or a sky the whole picture.
pub fn isForShow(meta: *const component_meta.ComponentMeta) bool {
    for (never_shown) |name| {
        if (std.mem.eql(u8, name, meta.name)) return false;
    }
    for (shown_parts) |name| {
        if (std.mem.eql(u8, name, meta.name)) return true;
    }
    for (shown_categories) |name| {
        if (std.mem.eql(u8, name, meta.category)) return true;
    }
    return false;
}

const shown_categories = [_][]const u8{ "Transform", "Rendering", "Effects", "Audio", "Animation" };
const shown_parts = [_][]const u8{ "Mover", "SpriteAnimator", "Label", "Text", "Bar", "Image", "Panel" };
const never_shown = [_][]const u8{
    "Camera",  "Environment", "PostProcess", "FloatingOrigin", "ReflectionProbe", "Planet",     "Terrain",
    "Water",   "Tilemap",     "Crowd",       "CrowdWaves",     "Music",           "ReverbZone", "AudioListener",
    "Weather", "Clouds",
};

/// Its row in the trace and its words come without a mixer too, as those of
/// everything else that is heard.
fn startSound(self: *Session, cue: *const Cue, played: *const Played) void {
    const bus = if (cue.bus_len > 0) cue.getBus() else "sfx";
    const at: ?Vec = if (cue.flat or played.isNowhere()) null else played.at;
    audio_ops.scriptSound(self, played.entity, cue.getSound(), bus);
    subtitle_ops.heard(self, cue.getSound(), if (at) |point| .{ .at = .{ point[0], point[1], point[2] } } else .nowhere, null);
    const mixer = self.audio orelse return;
    const spread = std.math.clamp(cue.pitch_spread, 0, 1) * (2 * roll(played.seed, 0) - 1);
    const handle = mixer.playOneShot(cue.getSound(), .{
        .volume = @max(cue.volume, 0),
        .pitch = @max(cue.pitch * (1 + spread), 0.01),
        .bus = bus,
        .position = at,
    });
    if (handle == 0) warnOnce(self, "cue \"{s}\": its sound {s} cannot be played", .{ played.name.slice(), cue.getSound() });
}

fn startAnimation(self: *Session, cue: *const Cue, played: *const Played) void {
    const entity = played.entity orelse return;
    const world = &self.world;
    if (cue.animation_len > 0) {
        const layer = found: {
            const holder = holderOf(world, entity, components.AnimationLayers, 0) orelse break :found null;
            const layers = world.getComponentMut(holder, components.AnimationLayers) orelse break :found null;
            if (cue.layer_len > 0) break :found layers.find(cue.getLayer());
            break :found if (layers.layer_count > 0) &layers.layers[0] else null;
        };
        if (layer) |row| row.playOnce(cue.getAnimation()) else {
            warnOnce(self, "cue \"{s}\": \"{s}\" has no animation layer \"{s}\" to play {s} on", .{ played.name.slice(), world.getName(entity) orelse "?", cue.getLayer(), cue.getAnimation() });
        }
    }
    if (cue.trigger_len > 0) {
        const holder = holderOf(world, entity, components.AnimationStates, 0) orelse entity;
        const fired = if (world.getComponentMut(holder, components.AnimationStates)) |states| states.setParameter(cue.getTrigger(), 1) else false;
        if (!fired) warnOnce(self, "cue \"{s}\": \"{s}\" has no state machine to fire {s} in", .{ played.name.slice(), world.getName(entity) orelse "?", cue.getTrigger() });
    }
}

/// `entity`, or the first of what hangs under it that has a `T`: a player's
/// model is often a child of the player.
pub fn holderOf(world: *const World, entity: Entity, comptime T: type, depth: u32) ?Entity {
    if (world.getComponent(entity, T) != null) return entity;
    if (depth >= 8) return null;
    for (world.getChildren(entity) orelse &.{}) |child| {
        if (holderOf(world, child, T, depth + 1)) |found| return found;
    }
    return null;
}

fn warnOnce(self: *Session, comptime fmt: []const u8, args: anytype) void {
    var buffer: [200]u8 = undefined;
    self.cues.trouble = .of(std.fmt.bufPrint(&buffer, fmt, args) catch buffer[0..]);
    if (self.cues.warned) return;
    self.cues.warned = true;
    log.warn(fmt, args);
}

test {
    _ = @import("cue_ops_tests.zig");
}

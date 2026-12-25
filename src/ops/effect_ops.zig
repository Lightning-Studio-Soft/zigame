//! **Effects in a session's frame** (docs/EFFECTS.md -> "How it runs"): the
//! system that plays them (`effects/system.zig`) stepped with the world, and
//! what it asks of the game: where an entity's bone is, what a ray hits, a
//! sound. Everything that plays an effect by name goes through `effects.play`;
//! the ones a session hands out itself, a reaction row and an animation's
//! event, are here.
const std = @import("std");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const effects = @import("../effects/effects.zig");
const animation = @import("../animation/animation.zig");
const asset_path = @import("../assets/asset_path.zig");
const weather_rules = @import("../environment/weather.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const sound_design = @import("../sound_design/sound_design.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const field_access = @import("../ecs/field_access.zig");
const reactions = @import("../components/reactions.zig");
const World = @import("../ecs/world.zig").World;
const log = @import("../util/log.zig").scoped(.ops);

const Entity = api.Entity;
const Session = ops_mod.Session;
const Instance = effects.instance.Instance;
const Place = effects.instance.Place;

/// What a sound the engine makes is written with: `made:explosion`.
const made_prefix = "made:";

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── The frame ──────────────────────────────────────────────────────────────

/// The frame begins: what it plays is named after it, so what a script plays in
/// a frame that runs again has the name it had the first time
/// (`effects/rewind.zig`). Before anything can play one.
pub fn enter(session: *Session) void {
    adopt(session);
    session.effects.enter(session.frame, session.resimulating);
}

/// The world, wherever it came from, plays through this session.
fn adopt(session: *Session) void {
    session.world.effects = &session.effects;
    session.effects.sim_hooks = .{
        .raycast = if (session.physics != null) .{ .ctx = session, .call = castRay } else null,
        .ctx = session,
        .bones = placesOnBones,
    };
}

/// One step of everything that plays, after all that moves has moved. A frame
/// that runs again is no different: the system knows that nobody sees or hears
/// it (`enter`).
pub fn tick(session: *Session, seconds: f32) void {
    const system = &session.effects;
    expectRows(session, false);
    effects.placed.begin(&session.world);
    effects.placed.sync(system, &session.world, false);
    system.tick(&hooksOf(session), seconds);
    effects.placed.advance(system, &session.world, seconds);
}

/// The effects of a world that stands still: `still` is one that is being
/// built (what burns is seen burning), not a game that is paused.
pub fn syncStopped(session: *Session, still: bool) void {
    adopt(session);
    expectRows(session, still);
    effects.placed.sync(&session.effects, &session.world, still);
    session.effects.settle(&hooksOf(session));
}

/// The effects that this world can play, read before one does
/// (`effects.ahead`): those its reactions play or cue, and those of the
/// prefabs, the scripts, the machines and the models that a component names.
/// When a world is there and when it begins to play, with what `placed.sync`
/// reads for the `Effect` components.
fn expectRows(session: *Session, still: bool) void {
    if (session.effects.looked_ahead == still) return;
    var files: effects.ahead.files.Files = .init(&session.effects.library);

    for (session.registry.allMetas()) |*meta| {
        const store = session.world.getStore(meta.type_id) orelse continue;
        for (meta.fields) |*field| {
            if (field.field_type != .string) continue;
            for (store.entities()) |entity| files.expectText(field_access.readString(store.getPtr(entity) orelse continue, field));
        }
        const table = meta.rowTable(reactions.table_name) orelse continue;
        if (table.stride != @sizeOf(reactions.Row)) continue;
        for (store.entities()) |entity| {
            const bytes = store.getPtr(entity) orelse continue;
            for (0..field_access.rowCount(bytes, table)) |index| {
                var row: reactions.Row = .{};
                @memcpy(std.mem.asBytes(&row), field_access.rowPtr(bytes, table, index)[0..@sizeOf(reactions.Row)]);
                switch (row.do) {
                    .play_effect => files.expectEffect(row.getTarget()),
                    .cue => files.expectCue(row.getTarget()),
                    // A gun's prefab, set to another.
                    else => files.expectText(row.getValue()),
                }
            }
        }
    }
}

fn hooksOf(session: *Session) effects.system.Hooks {
    return .{
        .ctx = session,
        .place = placeOf,
        .wind = windAt,
        .sound = startSound,
        .sound_at = moveSound,
        .sound_stop = stopSound,
        .started = noteStart,
    };
}

fn windAt(ctx: *anyopaque, place: [3]f32) [3]f32 {
    return weather_rules.windOn(&from(ctx).world, place, 1);
}

fn placeOf(ctx: *anyopaque, entity: Entity, bone: []const u8, since: u64) ?Place {
    const session = from(ctx);
    const world = &session.world;
    if (!world.isAlive(entity) or world.bornAfter(entity, since)) return null;
    if (bone.len > 0) {
        if (animation.boneWorldTransform(world, &session.animation_library, entity, bone)) |pose| {
            return .{ .position = lanes3(pose.position), .turned = pose.rotation };
        }
        tellBone(session, entity, bone);
    }
    const transform = world_matrices.transformOf(world, entity);
    return .{ .position = lanes3(transform.position), .turned = transform.rotation };
}

/// An effect that should move with a bone the model has not: said once for a
/// model and a bone, for it plays at the entity's own place and nobody sees why.
fn tellBone(session: *Session, entity: Entity, bone: []const u8) void {
    const renderer = session.world.getComponent(entity, components.MeshRenderer);
    const mesh = if (renderer) |one| one.getMesh() else "";
    const entry = if (asset_path.isAssetRef(mesh)) session.animation_library.get(mesh) else null;
    if (entry) |one| {
        if (animation.layer_names.hasBone(&one.model, bone)) return;
    } else if (asset_path.isAssetRef(mesh)) {
        // The model itself cannot be had, which has been said.
        return;
    }
    if (!session.effects.told.first(&.{ "bone", mesh, bone })) return;
    if (entry == null) return log.warn("an effect plays on the bone \"{s}\" of an entity without a model; it plays at the entity's own place", .{bone});
    if (animation.layer_names.nearestBone(&entry.?.model, bone)) |near| {
        log.warn("an effect plays on the bone \"{s}\", which {s} does not have (did you mean \"{s}\"?); it plays at the entity's own place", .{ bone, mesh, near });
    } else log.warn("an effect plays on the bone \"{s}\", which {s} does not have; it plays at the entity's own place", .{ bone, mesh });
}

fn lanes3(value: math.Vec) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

fn castRay(ctx: *anyopaque, start: [3]f32, end: [3]f32) ?effects.sim.Hit {
    const simulation = from(ctx).physics orelse return null;
    const far = effects.instance.distance(start, end);
    if (!(far > 1e-5) or !std.math.isFinite(far)) return null;
    const origin: math.Vec = .{ start[0], start[1], start[2], 0 };
    const direction = (math.Vec{ end[0], end[1], end[2], 0 } - origin) * math.splat(1 / far);
    const hit = simulation.raycast(origin, direction, far) orelse return null;
    return .{ .share = std.math.clamp(effects.instance.distance(start, lanes3(hit.point)) / far, 0, 1), .normal = lanes3(hit.normal) };
}

fn placesOnBones(ctx: *anyopaque, entity: u32, filter: []const u8, out: []effects.params.SurfacePoint) usize {
    const session = from(ctx);
    if (!session.world.isAlive(entity)) return 0;
    return effects.bone_places.along(&session.world, &session.animation_library, entity, filter, out);
}

/// The start of an effect in the event trace (docs/TESTING.md -> "Event
/// trace"): "did the explosion play" is a question a play test asks. A fire a
/// level placed goes on for ever and says nothing.
fn noteStart(ctx: *anyopaque, instance: *const Instance) void {
    if (instance.owner != null and instance.definition().loop) return;
    const session = from(ctx);
    const entity: ?Entity = instance.entity;
    const name = if (entity) |id| session.world.getName(id) orelse "" else "";
    session.event_log.recordFmt(.effect, entity, name, "{{\"effect\":{f},\"at\":[{d:.2},{d:.2},{d:.2}]}}", .{
        std.json.fmt(instance.variant.name(), .{}), instance.place.position[0], instance.place.position[1], instance.place.position[2],
    });
}

// ─── Sounds ─────────────────────────────────────────────────────────────────

/// Farther than this from its reach, a sound that goes on is let go.
const let_go_share: f32 = 1.1;

fn startSound(ctx: *anyopaque, call: *const effects.system.SoundCall) ?u32 {
    const session = from(ctx);
    const engine = session.audio orelse return null;
    if (heardFrom(engine, call.position) > call.reach) return null;
    // What goes on asks again when a skipped film is over (`story_ops.hurryFor`).
    if (engine.hushed and call.loop) return null;
    subtitle_ops.heard(session, call.clip, .{ .at = call.position }, null);
    if (std.mem.startsWith(u8, call.clip, made_prefix)) giveMade(session, call.clip);
    const id = engine.playOneShot(call.clip, .{
        .volume = call.volume,
        .pitch = call.pitch,
        .bus = call.bus,
        .position = .{ call.position[0], call.position[1], call.position[2], 0 },
        .min_distance = @max(call.reach * 0.04, 0.5),
        .max_distance = call.reach,
        .attenuation = .linear,
        .looping = call.loop,
        .by_itself = true,
    });
    session.event_log.recordFmt(.audio_play, null, "", "{{\"clip\":{f},\"bus\":{f}{s}}}", .{
        std.json.fmt(call.clip, .{}), std.json.fmt(call.bus, .{}), if (id == 0 and !engine.hushed) ",\"missing\":true" else "",
    });
    return id;
}

fn moveSound(ctx: *anyopaque, id: u32, position: [3]f32, reach: f32) bool {
    const engine = from(ctx).audio orelse return false;
    if (heardFrom(engine, position) > reach * let_go_share) {
        _ = engine.stopSound(id);
        return false;
    }
    return engine.setSoundPosition(id, .{ position[0], position[1], position[2], 0 });
}

fn stopSound(ctx: *anyopaque, id: u32) void {
    if (from(ctx).audio) |engine| _ = engine.stopSound(id);
}

fn heardFrom(engine: *const @import("../audio/audio.zig").AudioEngine, position: [3]f32) f32 {
    return effects.instance.distance(lanes3(engine.listener_position), position);
}

/// Make the sound `clip` names (`made:explosion`), once for each mixer.
fn giveMade(session: *Session, clip: []const u8) void {
    const engine = session.audio orelse return;
    if (engine.hasMade(clip)) return;
    const samples = effects.made_sounds.render(session.allocator, clip[made_prefix.len..]) catch |err| {
        log.warn("effect sound {s}: {s}", .{ clip, @errorName(err) });
        return;
    };
    defer session.allocator.free(samples);
    if (!engine.addMade(clip, samples, sound_design.synth.sample_rate)) log.warn("effect sound {s} could not be made", .{clip});
}

// ─── By name ────────────────────────────────────────────────────────────────

/// A `play_effect` row: `name` on `entity` with `settings` written as text, or
/// the entity's own `Effect` from its start when `name` is empty.
pub fn playReaction(ctx: *anyopaque, world: *World, entity: Entity, name: []const u8, settings: []const u8) void {
    _ = ctx;
    if (name.len == 0) {
        if (world.getComponentMut(entity, components.Effect)) |own| own.restart();
        return;
    }
    playWritten(world, entity, "", name, settings);
}

/// An event of an animation (`effect:<name>` or `effect:<name>@<bone>`) on
/// `entity`. Any other event is none of ours.
pub fn playEvent(world: *World, entity: Entity, event: []const u8) void {
    const named = effects.event_name.read(event) orelse return;
    if (effects.of(world)) |system| if (!system.events_play) return;
    playWritten(world, entity, named.bone, named.effect, "");
}

fn playWritten(world: *World, entity: Entity, bone: []const u8, name: []const u8, settings: []const u8) void {
    var named: [effects.definition.max_settings + 4]effects.settings.Named = undefined;
    var why: effects.format.Diag = .{};
    const set = effects.settings.parseText(settings, &named, &why) catch {
        log.warn("effect {s}: {s}", .{ name, why.message() });
        return;
    };
    var start: effects.Start = .{ .name = name, .entity = entity, .bone = bone };
    start.set = start.take(set);
    _ = effects.play(world, &start);
}

test {
    _ = @import("effect_ops_tests.zig");
}

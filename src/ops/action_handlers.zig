//! **The engine's own actions** (docs/NETWORKING.md → "Predicted actions"):
//! what a player's `Shooter`, a `Switch` and a `Collectible` do, written once
//! and run on both sides — on the client as a prediction, on the host as the
//! word that counts.
//!
//! A handler asks for no more than the client could have seen. The host looks
//! at its own world, in which that player stands where their keys put them, so
//! a player who is `reach_slack` past a coin on the host still gets the one
//! they touched on their screen, and no message picks up a coin across the
//! level.
//!
//! The host's own rules do the same for that player from the frames their
//! machine sends, so a shot, a pull and a coin may be done already when the
//! action comes for it (`claim`, `net/done_once.zig`).
//!
//! **Their machine may have the thing otherwise than the host has it**: a rule
//! of the host's made the gun faster, or locked the lever. Every one of these
//! actions says what it knew of the thing (`settingsKey`), and one that knew
//! something else is refused: the host's rule decides, and that machine shows
//! no more of it before the two are the same again.
const std = @import("std");
const ops_mod = @import("ops.zig");
const action_ops = @import("action_ops.zig");
const actions = @import("../net/actions.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const host_actions = @import("../net/host_actions.zig");
const reactions = @import("../components/reactions.zig");
const replication = @import("../net/replication.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const sync = @import("../net/state_sync.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;

const ComponentMeta = component_meta.ComponentMeta;
const Entity = sparse_set.Entity;
const HostActions = host_actions.HostActions;
const Session = ops_mod.Session;
const Shooter = components.Shooter;
const Action = actions.Action;
const Verdict = actions.Verdict;
const How = action_ops.How;

/// How much farther than the rule says the host lets a client's player reach,
/// metres: about what a running player covers in the ticks an action is late.
pub const reach_slack: f32 = 1;
/// Entities of one player an action looks at.
const max_own: usize = 64;
/// Why the host refuses what was started on settings it does not have.
pub const has_it_otherwise = "the host has it otherwise";

pub const handlers = [_]action_ops.Handler{
    .{ .name = "@shoot", .run = shoot },
    .{ .name = "@use", .run = use },
    .{ .name = "@collect", .run = collect },
};

/// The host whose word an action's outcome is; null where it is only shown.
fn hostOf(session: *Session) ?*HostActions {
    return switch (session.actions.side) {
        .host => |host| host,
        .alone, .client => null,
    };
}

// ─── What the host's own rules did ──────────────────────────────────────────

/// The component one of the engine's actions is about; null for a script's.
pub fn componentOf(name: []const u8) ?*const ComponentMeta {
    if (std.mem.eql(u8, name, "@shoot")) return &components.shooter_meta;
    if (std.mem.eql(u8, name, "@use")) return &components.switch_meta;
    if (std.mem.eql(u8, name, "@collect")) return &components.collectible_meta;
    return null;
}

/// **Whether a rule of this host's has done it already** for that player at
/// that moment: a shot, a pull, a step or a coin, which is this action's now.
pub fn claim(session: *Session, host: *HostActions, action: *const Action, thing: EntityRef) bool {
    const world = &session.world;
    const meta = componentOf(action.name.slice()) orelse return false;
    // The coin is gone by then.
    if (meta.type_id == components.collectible_meta.type_id) return host.once.claim(.take, action.slot, thing, action.tick, 0) != null;
    if (!thing.isAlive(world) or isOtherwise(session, action, meta)) return false;
    if (meta.type_id == components.switch_meta.type_id) {
        const settings = world.getComponent(thing.entity, components.Switch) orelse return false;
        return host.once.claim(whatOf(settings), action.slot, thing, action.tick, 0) != null;
    }
    const shooter = world.getComponentMut(thing.entity, Shooter) orelse return false;
    const shot = host.once.claim(.shot, action.slot, thing, action.tick, periodOf(shooter)) orelse return false;
    keepTime(shooter, action);
    if (shot.made) |bullet| host.madeByRule(world, bullet, shot.at, action);
    return true;
}

fn whatOf(settings: *const components.Switch) reactions.Context.Actions.What {
    return if (settings.trigger == .interact) .pull else .step;
}

/// Whether `slot`'s player has the key of `lever` down, and with `inside`
/// stands in its box (`done_once.Pulling`).
pub fn isPulling(ctx: *anyopaque, slot: u8, lever: EntityRef, inside: bool) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const context = session.actions.context orelse return false;
    const world = &session.world;
    const settings = world.getComponent(lever.get(world) orelse return false, components.Switch) orelse return false;
    if (!context.actionDownOf(slot, settings.getAction())) return false;
    var own: [max_own]Entity = undefined;
    const bodies = components.player_slot_mod.entitiesOf(world, slot, &own);
    return !inside or components.switch_mod.visitorOf(world, lever.entity, settings, bodies, 0) != null;
}

/// Ticks from one shot of a gun to the next, as its own countdown has it.
pub fn periodOf(shooter: *const Shooter) u64 {
    // A hair less: the countdown is a float.
    return @intFromFloat(std.math.clamp(@ceil(60 / shooter.rate - 0.01), 1, 1.0e9));
}

/// The gun is ready again when it is on its player's machine: one shot that
/// came late does not make the next one late. (This tick's countdown is still
/// to come.)
fn keepTime(shooter: *Shooter, action: *const Action) void {
    const ticks = 1 - @as(f32, @floatFromInt(action.late));
    shooter.cooldown = @max(0, 1 / shooter.rate + ticks * sync.tick_seconds);
}

// ─── What the player's machine knew ─────────────────────────────────────────

/// The host's id of an entity.
pub const Ids = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (ctx: *anyopaque, entity: Entity) ?Entity = null,

    fn of(self: Ids, entity: Entity) u64 {
        const map = self.call orelse return entity;
        return map(self.ctx.?, entity) orelse std.math.maxInt(u64);
    }
};

/// **A component's settings in 32 bits**: the same on both machines while they
/// have it alike. Its state is not one of them (a lever that is on), and a
/// number counts to the hundredth.
pub fn settingsKey(meta: *const ComponentMeta, bytes: [*]const u8, ids: Ids) u32 {
    var hash = std.hash.Wyhash.init(0x7365_7474);
    for (meta.fields) |*field| {
        if (std.mem.eql(u8, field.name, "state")) continue;
        hash.update(field.name);
        switch (field.field_type) {
            .float => hash.update(std.mem.asBytes(&hundredths(field_access.readFloat(bytes, field)))),
            .int => hash.update(std.mem.asBytes(&field_access.readInt(bytes, field))),
            .bool => hash.update(&.{@intFromBool(field_access.readBool(bytes, field))}),
            .enum_field => hash.update(std.mem.asBytes(&@as(u64, field_access.readEnumIndex(bytes, field) orelse 0))),
            .entity => hash.update(std.mem.asBytes(&ids.of(field_access.readEntity(bytes, field)))),
            .string => hash.update(field_access.readString(bytes, field)),
            else => for (field_access.readLanes(bytes, field)[0..3]) |lane| hash.update(std.mem.asBytes(&hundredths(lane))),
        }
    }
    return @truncate(hash.final());
}

fn hundredths(value: f64) i64 {
    return std.math.lossyCast(i64, @round(value * 100));
}

/// `settingsKey` as it travels, in place of an action's data.
pub fn keyData(key: u32) actions.Data {
    var data = actions.Data{ .len = 4 };
    std.mem.writeInt(u32, data.bytes[0..4], key, .little);
    return data;
}

fn isOtherwise(session: *const Session, action: *const Action, meta: *const ComponentMeta) bool {
    if (action.data.len != 4) return false;
    const thing = action.target.?;
    const bytes = session.world.getComponentByMeta(thing, meta) orelse return false;
    const theirs = std.mem.readInt(u32, action.data.bytes[0..4], .little);
    if (settingsKey(meta, bytes, .{}) == theirs) return false;
    // What is sent of it their machine has as the snapshots round it, which can be another hundredth.
    const sent = (replication.asSent(session.allocator, &session.registry, &session.world, thing, meta) catch return true) orelse return true;
    defer session.allocator.free(sent);
    return settingsKey(meta, sent.ptr, .{}) != theirs;
}

/// **Whether what is said of `thing` now is this machine's guess about
/// something of the host's** (`Event.predicted`). A client's scripts never
/// heard of those from the engine: a game answers them on the host, and an
/// answer here as well would be a second one. What is the player's own runs
/// on their machine and has always been told there.
fn isGuess(session: *const Session, action: *const Action, how: How, thing: Entity) bool {
    return how.predicted and components.player_slot_mod.ownerOf(&session.world, thing) != action.slot;
}

// ─── The actions ────────────────────────────────────────────────────────────

/// One shot of the target's `Shooter`.
fn shoot(session: *Session, action: *const Action, how: How) Verdict {
    const ctx = session.actions.context orelse return Verdict.refuse("no tick is running");
    const world = &session.world;
    const entity = action.target orelse return Verdict.refuse("it names no shooter");
    const shooter = world.getComponentMut(entity, Shooter) orelse return Verdict.refuse("it names no shooter");
    if (components.player_slot_mod.ownerOf(world, entity) != action.slot) return Verdict.refuse("another player's");
    if (!how.predicted and isOtherwise(session, action, &components.shooter_meta)) return Verdict.refuse(has_it_otherwise);
    if (!shooter.enabled or !(shooter.rate > 0)) return Verdict.refuse("it does not fire");
    const gun = EntityRef.of(world, entity);
    const period = periodOf(shooter);
    const host = hostOf(session);
    if (host) |deciding| {
        if (!deciding.once.isReady(action.slot, gun, action.tick, period)) return Verdict.refuse("not ready");
    }
    const from = ctx.bus.queue.items.len;
    const bullet = components.shooter_mod.fireOne(ctx, entity) orelse return Verdict.refuse("it has nothing to fire");
    if (host) |deciding| {
        deciding.once.byAction(.shot, action.slot, gun, action.tick, period);
        if (world.getComponentMut(entity, Shooter)) |fired| keepTime(fired, action);
    }
    ctx.bus.emitAbout(.fire, entity, bullet, 0);
    reactions.runSince(ctx, from);
    return .done;
}

/// A `Switch` stood on or pulled.
fn use(session: *Session, action: *const Action, how: How) Verdict {
    const ctx = session.actions.context orelse return Verdict.refuse("no tick is running");
    const world = &session.world;
    const entity = action.target orelse return Verdict.refuse("it names no switch");
    const settings = (world.getComponent(entity, components.Switch) orelse return Verdict.refuse("it names no switch")).*;
    if (!how.predicted and isOtherwise(session, action, &components.switch_meta)) return Verdict.refuse(has_it_otherwise);
    if (!settings.enabled or settings.trigger == .hit) return Verdict.refuse("it is off");
    var own: [max_own]Entity = undefined;
    const candidates = components.player_slot_mod.entitiesOf(world, action.slot, &own);
    const slack: f32 = if (how.predicted) 0 else reach_slack;
    const visitor = components.switch_mod.visitorOf(world, entity, &settings, candidates, slack) orelse return Verdict.refuse("too far");
    if (hostOf(session)) |host| {
        // Its rule saw them arrive, and counted it then.
        if (settings.trigger == .enter and components.volume.contains(settings.inside[0..settings.inside_count], visitor)) return .done;
        host.once.byAction(whatOf(&settings), action.slot, EntityRef.of(world, entity), action.tick, 0);
    }
    ctx.bus.predicting = isGuess(session, action, how, entity);
    defer ctx.bus.predicting = false;
    const from = ctx.bus.queue.items.len;
    components.switch_mod.work(ctx, entity, visitor, if (settings.toggle) !settings.state else true);
    reactions.runSince(ctx, from);
    return .done;
}

/// A `Collectible` picked up.
fn collect(session: *Session, action: *const Action, how: How) Verdict {
    const ctx = session.actions.context orelse return Verdict.refuse("no tick is running");
    const world = &session.world;
    const entity = action.target orelse return Verdict.refuse("it names nothing");
    const pickup = world.getComponent(entity, components.Collectible) orelse return Verdict.refuse("it can't be picked up");
    if (pickup.taken) return Verdict.refuse("taken");
    if (!how.predicted and isOtherwise(session, action, &components.collectible_meta)) return Verdict.refuse(has_it_otherwise);
    if (!pickup.enabled) return Verdict.refuse("it can't be picked up");
    var own: [max_own]Entity = undefined;
    const candidates = components.player_slot_mod.entitiesOf(world, action.slot, &own);
    const slack: f32 = if (how.predicted) 0 else reach_slack;
    const collector = components.collectible_mod.inReach(world, entity, pickup, candidates, slack) orelse return Verdict.refuse("too far");
    ctx.bus.predicting = isGuess(session, action, how, entity);
    defer ctx.bus.predicting = false;
    const from = ctx.bus.queue.items.len;
    components.collectible_mod.take(ctx, entity, collector);
    reactions.runSince(ctx, from);
    const left = world.getComponent(entity, components.Collectible) orelse return .done;
    if (left.taken and left.destroy_on_collect) world.destroyEntity(entity);
    return .done;
}

test {
    _ = @import("action_handlers_tests.zig");
}

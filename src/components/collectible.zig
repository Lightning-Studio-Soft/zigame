//! **Collectible** — a coin, a key, a heart.
//!
//! Whatever carries the collector's `Tag` and comes within `radius` picks it
//! up: the component adds `amount` to a game variable, plays a sound if it has
//! one, emits `collect` about itself (with the collector as the other party)
//! and then removes itself. Ten of these on a scene, one variable and one bound
//! `Label` are the whole of the Phase 10 gate's counting half — no script.
//!
//! Distance is measured centre to centre in three dimensions against the
//! collector's `Transform.position`; there is no physics here for the same
//! reason `Trigger` has none.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const variables = @import("variables.zig");
const tag_mod = @import("tag.zig");
const volume = @import("volume.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest collector tag.
pub const max_tag_len: usize = 31;
/// Longest variable name a pickup feeds.
pub const max_variable_len: usize = variables.max_name_len;
/// Longest clip path a pickup plays.
pub const max_clip_len: usize = 127;

pub const Collectible = struct {
    /// Only an entity with this `Tag` can pick it up.
    collector_tag: [max_tag_len + 1]u8 = component_meta.fixedString(max_tag_len + 1, "player"),
    collector_tag_len: u8 = 6,
    /// How close the collector has to get, in metres.
    radius: f32 = 1,
    /// The variable `amount` is added to; empty adds to nothing.
    variable: [max_variable_len + 1]u8 = component_meta.fixedString(max_variable_len + 1, "coins"),
    variable_len: u8 = 5,
    /// How much one of these is worth.
    amount: f64 = 1,
    /// A sound to play once, when it is taken; empty plays nothing.
    sound: [max_clip_len + 1]u8 = @splat(0),
    sound_len: u8 = 0,
    /// Off leaves the entity in the world after it is taken (for something that
    /// should animate away instead), and its `collect` reactions still run.
    destroy_on_collect: bool = true,
    /// Off makes it uncollectable without removing it.
    enabled: bool = true,
    /// What happens when it is taken.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): taken, waiting for `reap`.
    taken: bool = false,

    pub fn getCollectorTag(self: *const Collectible) []const u8 {
        return self.collector_tag[0..self.collector_tag_len];
    }

    pub fn getVariable(self: *const Collectible) []const u8 {
        return self.variable[0..self.variable_len];
    }

    pub fn getSound(self: *const Collectible) []const u8 {
        return self.sound[0..self.sound_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "collector_tag", .display_name = "Collector", .field_type = .string, .len_field = "collector_tag_len", .tooltip = "Only an entity with this Tag can pick it up." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.01, .max = 100, .speed = 0.1, .tooltip = "How close the collector has to get, in metres." },
    .{ .name = "variable", .display_name = "Variable", .field_type = .string, .len_field = "variable_len", .tooltip = "The game variable the amount is added to; empty adds to nothing." },
    .{ .name = "amount", .display_name = "Amount", .field_type = .float, .min = -1000000, .max = 1000000, .speed = 1, .tooltip = "How much one of these is worth." },
    .{ .name = "sound", .display_name = "Sound", .field_type = .string, .len_field = "sound_len", .tooltip = "A sound file to play once when it is taken, e.g. assets/coin.wav." },
    .{ .name = "destroy_on_collect", .display_name = "Destroy", .field_type = .bool, .tooltip = "On removes the entity once it is taken; off leaves it there." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes it uncollectable without removing it." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Collectible, .{
    .name = "Collectible",
    .category = "Behaviour",
    .description = "A pickup: whoever carries the collector tag and comes close adds to a variable and takes it.",
    .also = "coin pick up item loot score",
}, &fields, &rows);

/// Collect whatever is within reach of a matching collector.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    const world = ctx.world;
    for (world.entitiesWith(Collectible)) |entity| {
        const collectible = world.getComponent(entity, Collectible) orelse continue;
        if (!collectible.enabled or collectible.taken) continue;
        if (ctx.showsOnly(entity, meta.name)) continue;
        const here = (world.getComponent(entity, Transform) orelse continue).position;
        const wanted_tag = collectible.getCollectorTag();
        const radius = collectible.radius;

        const collector = nearestCollector(world, entity, here, radius, wanted_tag) orelse continue;
        take(ctx, entity, collector);
        ctx.did(.take, collector, entity, null);
    }
}

/// **`collector` takes it**: marked, counted, heard and told. `reap` (or the
/// action that took it) removes it after its reactions.
pub fn take(ctx: *reactions.Context, entity: Entity, collector: Entity) void {
    const world = ctx.world;
    // Mark it taken before anything else runs: a reaction may destroy the
    // collector, load a scene, or take another pass through this list.
    const collectible = blk: {
        const taken = world.getComponentMut(entity, Collectible) orelse return;
        taken.taken = true;
        break :blk taken.*;
    };
    const variable_name = collectible.getVariable();
    if (variable_name.len != 0) {
        if (variables.addNumber(world, variable_name, collectible.amount)) |change| {
            ctx.bus.emitNamed(.variable, variable_name, change.entity, change.number);
        }
    }
    const clip = collectible.getSound();
    if (clip.len != 0) {
        if (ctx.sound) |sound| sound.call(sound.ctx, clip, 1);
    }
    ctx.bus.emitAbout(.collect, entity, collector, collectible.amount);
}

/// The nearest of `candidates` (a player's own entities) that may take
/// `collectible`, on `entity`, and is within its radius and `slack` metres
/// more, or null.
pub fn inReach(world: *const World, entity: Entity, collectible: *const Collectible, candidates: []const Entity, slack: f32) ?Entity {
    const here = (world.getComponent(entity, Transform) orelse return null).position;
    const reach = collectible.radius + slack;
    var best: ?Entity = null;
    var best_distance = reach * reach;
    for (candidates) |candidate| {
        if (candidate == entity or !volume.matchesTag(world, candidate, collectible.getCollectorTag())) continue;
        const transform = world.getComponent(candidate, Transform) orelse continue;
        const delta = transform.position - here;
        const distance = delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2];
        if (distance > best_distance) continue;
        best_distance = distance;
        best = candidate;
    }
    return best;
}

fn nearestCollector(world: *const World, self: Entity, here: math.Vec, radius: f32, wanted_tag: []const u8) ?Entity {
    var best: ?Entity = null;
    var best_distance: f32 = radius * radius;
    var iter = world.entityIterator();
    while (iter.next()) |candidate| {
        if (candidate == self) continue;
        if (wanted_tag.len != 0) {
            const tag = world.getComponent(candidate, tag_mod.Tag) orelse continue;
            if (!std.mem.eql(u8, tag.slice(), wanted_tag)) continue;
        }
        const transform = world.getComponent(candidate, Transform) orelse continue;
        const delta = transform.position - here;
        const distance = delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2];
        if (distance > best_distance) continue;
        best_distance = distance;
        best = candidate;
    }
    return best;
}

/// Remove what was taken, **after** the reactions have run.
pub fn reap(world: *World) void {
    var doomed: [64]Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Collectible)) |entity| {
        const collectible = world.getComponent(entity, Collectible) orelse continue;
        if (!collectible.taken or !collectible.destroy_on_collect) continue;
        if (count == doomed.len) break;
        doomed[count] = entity;
        count += 1;
    }
    for (doomed[0..count]) |entity| world.destroyEntity(entity);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("collectible_tests.zig");
}

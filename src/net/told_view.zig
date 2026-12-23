//! **Who is told of what, for who asks** (docs/NETWORKING.md → "Who is told"):
//! the host's own rules (`relevance.zig`) over the world as it is now, for the
//! `who_is_told` op and the debug draw. It needs no match: a scene answers the
//! same before anyone plays it. Nothing here reaches the world.
const std = @import("std");
const components = @import("../components/mod.zig");
const net_settings = @import("../project/net_settings.zig");
const math = @import("../math/vec.zig");
const physics_mod = @import("../physics/physics.zig");
const player_slot = @import("../components/player_slot.zig");
const relevance = @import("relevance.zig");
const rooms_mod = @import("rooms.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const Kept = relevance.Kept;
const PhysicsWorld = physics_mod.PhysicsWorld;

/// Rays for one question, for each player: more than five hundred things that
/// something hides.
const rays_a_player: u32 = 8 * 1024;
const kinds = std.enums.values(Kept).len;

/// The rules over one world, for as long as the question lasts.
pub const Rules = struct {
    /// Everything below lives here.
    arena: Allocator,
    world: *const World,
    /// Null while the game is stopped: no wall stands anywhere then.
    physics: ?*PhysicsWorld,
    settings: net_settings.Settings,
    rooms: rooms_mod.Rooms,
    rays: [player_slot.max_players + 1]u32 = @splat(rays_a_player),

    pub fn of(arena: Allocator, world: *const World, physics: ?*PhysicsWorld, settings: net_settings.Settings) error{OutOfMemory}!Rules {
        return .{ .arena = arena, .world = world, .physics = physics, .settings = settings, .rooms = try .gather(arena, world) };
    }

    fn scene(self: *Rules) relevance.Scene {
        return .{
            .allocator = self.arena,
            .world = self.world,
            .physics = self.physics,
            .rooms = &self.rooms,
            .radius = self.settings.relevance,
            .sight = self.settings.sight,
        };
    }

    /// The client playing `slot`, looked at now.
    pub fn viewer(self: *Rules, slot: u8) relevance.Viewer {
        var one = relevance.Viewer{ .slot = slot };
        one.look(&self.scene());
        return one;
    }

    /// What keeps `entity` from them; null: they are told of it. With no
    /// physics nobody can look.
    pub fn kept(self: *Rules, one: *relevance.Viewer, entity: Entity) error{OutOfMemory}!?Kept {
        const at = self.scene();
        if (self.physics == null and relevance.question(&at, one, entity, false) == .sees) return .unasked;
        return relevance.decideNow(&at, one, entity, false, &self.rays[@min(one.slot, self.rays.len - 1)]);
    }

    /// The room a thing stands in, by name, "" for none.
    pub fn roomOf(self: *const Rules, entity: Entity) []const u8 {
        if (self.world.getComponent(entity, components.Transform) == null) return "";
        const at = relevance.whereIs(self.world, entity);
        return self.rooms.nameAt(self.world, math.vec3(at[0], at[1], at[2])) orelse "";
    }
};

pub const Question = struct {
    /// One player; 0: all of them.
    slot: u8 = 0,
    /// One thing; null: those that are kept from someone.
    entity: ?Entity = null,
    /// Things listed at most.
    limit: usize = 20,
    /// How long the answer gets before no more of them are listed, characters.
    chars: usize = std.math.maxInt(usize),
};

const Player = struct { slot: u8, viewer: relevance.Viewer, told: usize = 0, kept: [kinds]usize = @splat(0) };
const Slots = std.StaticBitSet(player_slot.max_players + 1);

/// Answer `question` in words, into `writer`: a line for each player and one for
/// each thing.
pub fn write(rules: *Rules, question: Question, writer: *std.Io.Writer) (std.Io.Writer.Error || error{OutOfMemory})!void {
    const world = rules.world;
    var taken = Slots.empty;
    for (world.entitiesWith(components.PlayerSlot)) |entity| {
        const slot = world.getComponent(entity, components.PlayerSlot).?.slot;
        if (slot >= 1 and slot <= player_slot.max_players) taken.set(slot);
    }
    var players: std.ArrayList(Player) = .empty;
    for (1..player_slot.max_players + 1) |slot| {
        if (!taken.isSet(slot) or (question.slot != 0 and question.slot != slot)) continue;
        try players.append(rules.arena, .{ .slot = @intCast(slot), .viewer = rules.viewer(@intCast(slot)) });
    }
    const things = try rules.arena.dupe(Entity, world.entitiesWith(components.Replicated));
    std.mem.sort(Entity, things, {}, std.sort.asc(Entity));

    const Listed = struct { entity: Entity, apart: [kinds]Slots };
    var list: std.ArrayList(Listed) = .empty;
    var more: usize = 0;
    for (things) |entity| {
        var apart: [kinds]Slots = @splat(.empty);
        var from_someone = false;
        for (players.items) |*player| {
            const kept = try rules.kept(&player.viewer, entity) orelse {
                player.told += 1;
                continue;
            };
            player.kept[@backingInt(kept)] += 1;
            apart[@backingInt(kept)].set(player.slot);
            from_someone = true;
        }
        if (if (question.entity) |one| one != entity else !from_someone) continue;
        if (list.items.len < question.limit) try list.append(rules.arena, .{ .entity = entity, .apart = apart }) else more += 1;
    }

    var answer: std.Io.Writer.Allocating = .init(rules.arena);
    writePlayers(rules, things.len, players.items, &answer.writer) catch return error.OutOfMemory;
    for (list.items, 0..) |one, index| {
        if (answer.written().len >= question.chars) {
            more += list.items.len - index;
            break;
        }
        writeThing(rules, one.entity, &one.apart, &answer.writer) catch return error.OutOfMemory;
    }
    try writer.writeAll(answer.written());
    if (more > 0) try writer.print("{d} more are kept from someone: ask for one of them, for one player, or for a longer list.\n", .{more});
    var unasked: usize = 0;
    for (players.items) |*player| unasked += player.kept[@backingInt(Kept.unasked)];
    if (unasked > 0 and rules.physics != null) try writer.writeAll("It was too much to look for all of it: ask for one player or for one thing.\n");
}

/// A line for a thing: who is not told, those of one reason together.
fn writeThing(rules: *const Rules, entity: Entity, apart: *const [kinds]Slots, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const room = rules.roomOf(entity);
    try writer.print("{s} ({d}){s}{s}: ", .{ rules.world.getName(entity) orelse "a thing", entity, if (room.len > 0) ", in " else "", room });
    var first = true;
    for (std.enums.values(Kept)) |kept| {
        const slots = &apart[@backingInt(kept)];
        if (slots.count() == 0) continue;
        try writer.print("{s}not player{s} ", .{ if (first) "" else ", ", if (slots.count() == 1) "" else "s" });
        var one = slots.iterator(.{});
        var before: []const u8 = "";
        while (one.next()) |slot| {
            try writer.print("{s}{d}", .{ before, slot });
            before = ", ";
        }
        try writer.print(" ({s})", .{kept.words()});
        first = false;
    }
    if (first) try writer.writeAll("everyone");
    try writer.writeByte('\n');
}

/// What holds for all of them, and a line for each player.
fn writePlayers(rules: *const Rules, things: usize, players: []const Player, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const world = rules.world;
    try writer.print("{d} Replicated things, by the rules as the world is now.", .{things});
    if (rules.settings.relevance > 0) try writer.print(" The project tells of a thing {d} m off at most.", .{rules.settings.relevance});
    if (rules.settings.sight) try writer.writeAll(" The project tells only of what a player could see.");
    if (rules.physics == null and asksSight(rules)) try writer.writeAll(" The game is not playing, so nobody looks what something solid hides: let it play first.");
    if (rules.rooms.rest.len > 0) try writer.print(" What stands in the {d} rooms past the first {d} is told to everyone.", .{ rules.rooms.rest.len, rooms_mod.max_rooms });
    try writer.writeByte('\n');
    if (players.len == 0) try writer.writeAll("No PlayerSlot in the scene: a client with no player is told of all that is not for others.\n");
    for (players) |*player| {
        const body = player.viewer.player;
        const room = if (body) |entity| rules.roomOf(entity) else "";
        try writer.print("player {d}{s}{s}{s}{s}: told of {d}", .{
            player.slot,
            if (body != null) ", " else "",
            if (body) |entity| world.getName(entity) orelse "a body" else "",
            if (room.len > 0) ", in " else "",
            room,
            player.told,
        });
        var first = true;
        for (std.enums.values(Kept)) |kept| {
            const count = player.kept[@backingInt(kept)];
            if (count == 0) continue;
            try writer.print("{s}{d} ({s})", .{ if (first) "; kept from them: " else ", ", count, kept.words() });
            first = false;
        }
        try writer.writeByte('\n');
    }
}

/// Whether a line of sight could keep anything back here.
fn asksSight(rules: *const Rules) bool {
    if (rules.settings.sight) return true;
    for (rules.world.componentsWith(components.Replicated)) |replicated| {
        if (replicated.sight) return true;
    }
    return false;
}

test {
    _ = @import("told_view_tests.zig");
}

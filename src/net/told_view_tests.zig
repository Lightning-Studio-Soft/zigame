//! Who is told of what, in words: a level with a room, two teams and a crate a
//! long way off, asked whole, for one player and for one thing.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const net_settings = @import("../project/net_settings.zig");
const told_view = @import("told_view.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expectEqualStrings = std.testing.expectEqualStrings;

const Level = struct {
    world: World,
    score: u32 = 0,
    arena: std.heap.ArenaAllocator,

    fn start() !Level {
        var self = Level{ .world = World.init(allocator), .arena = .init(allocator) };
        errdefer self.deinit();
        const hall = try self.world.createNamedEntity("Hall");
        try self.world.setComponent(hall, components.Transform, .{ .position = math.vec3(0, 0, 0) });
        try self.world.setComponent(hall, components.Room, .{});
        for ([_][]const u8{ "red", "blue" }, [_][]const u8{ "One", "Two" }, 1..) |team, name, slot| {
            const player = try self.thing(name, @as(f32, @floatFromInt(slot - 1)) * 20, .{});
            try self.world.setComponent(player, components.PlayerSlot, .{ .slot = @intCast(slot) });
            var side = components.Team{};
            side.setTeam(team);
            try self.world.setComponent(player, components.Team, side);
        }
        _ = try self.thing("Chair", 1, .{});
        const plan = try self.thing("Plan", 20, .{ .audience = .team });
        var red = components.Team{};
        red.setTeam("red");
        try self.world.setComponent(plan, components.Team, red);
        _ = try self.thing("Crate", 500, .{});
        self.score = try self.thing("Score", 500, .{ .always = true });
        return self;
    }

    fn thing(self: *Level, name: []const u8, x: f32, replicated: components.Replicated) !u32 {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, components.Transform, .{ .position = math.vec3(x, 0, 0) });
        try self.world.setComponent(entity, components.Replicated, replicated);
        return entity;
    }

    fn deinit(self: *Level) void {
        self.world.deinit();
        self.arena.deinit();
    }

    fn ask(self: *Level, question: told_view.Question, settings: net_settings.Settings) ![]const u8 {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        var rules = try told_view.Rules.of(arena, &self.world, null, settings);
        var out: std.Io.Writer.Allocating = .init(arena);
        try told_view.write(&rules, question, &out.writer);
        return out.written();
    }
};

test "who is told of what is said for every player, and why not of the rest" {
    var level = try Level.start();
    defer level.deinit();
    try expectEqualStrings(
        \\6 Replicated things, by the rules as the world is now.
        \\player 1, One, in Hall: told of 6
        \\player 2, Two: told of 3; kept from them: 1 (for others), 2 (in a room they do not see)
        \\One (1), in Hall: not player 2 (in a room they do not see)
        \\Chair (3), in Hall: not player 2 (in a room they do not see)
        \\Plan (4): not player 2 (for others)
        \\
    , try level.ask(.{}, .{}));
    try expectEqualStrings(
        \\6 Replicated things, by the rules as the world is now. The project tells of a thing 60 m off at most.
        \\player 1, One, in Hall: told of 5; kept from them: 1 (too far away)
        \\Crate (5): not player 1 (too far away)
        \\
    , try level.ask(.{ .slot = 1 }, .{ .relevance = 60 }));
}

test "one thing is answered for although all have it, and a long list says how much is left" {
    var level = try Level.start();
    defer level.deinit();
    const about_score = try level.ask(.{ .entity = level.score }, .{});
    try std.testing.expect(std.mem.endsWith(u8, about_score, "Score (6): everyone\n"));
    const short = try level.ask(.{ .limit = 1 }, .{});
    try std.testing.expect(std.mem.endsWith(u8, short,
        \\One (1), in Hall: not player 2 (in a room they do not see)
        \\2 more are kept from someone: ask for one of them, for one player, or for a longer list.
        \\
    ));
}

test "what is there for its parts is said to be where they are" {
    var level = try Level.start();
    defer level.deinit();
    const root = try level.thing("Doll", 300, .{ .audience = .parts });
    const chest = try level.thing("Chest", -299, .{});
    try level.world.setParent(chest, root);
    const said = try level.ask(.{ .entity = root }, .{});
    try std.testing.expect(std.mem.endsWith(u8, said, "Doll (7), in Hall: not player 2 (in a room they do not see)\n"));
}

test "those who are not told for one reason stand together, and a long answer stops where it was asked to" {
    var level = try Level.start();
    defer level.deinit();
    for ([_][]const u8{ "Three", "Four", "Five" }, 3..) |name, slot| {
        const player = try level.thing(name, 100 + 10 * @as(f32, @floatFromInt(slot)), .{});
        try level.world.setComponent(player, components.PlayerSlot, .{ .slot = @intCast(slot) });
    }
    const all = try level.ask(.{}, .{});
    try std.testing.expect(std.mem.indexOf(u8, all, "Chair (3), in Hall: not players 2, 3, 4, 5 (in a room they do not see)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "Plan (4): not players 2, 3, 4, 5 (for others)\n") != null);
    // The players' lines are past ten characters already: no thing is listed.
    const cut = try level.ask(.{ .chars = 10 }, .{});
    try std.testing.expect(std.mem.indexOf(u8, cut, "Chair") == null);
    try std.testing.expect(std.mem.endsWith(u8, cut, "\n3 more are kept from someone: ask for one of them, for one player, or for a longer list.\n"));
}

test "a line of sight is only looked for while the game plays, and the answer says so" {
    var level = try Level.start();
    defer level.deinit();
    const words = "The game is not playing, so nobody looks what something solid hides: let it play first.";
    try std.testing.expect(std.mem.indexOf(u8, try level.ask(.{}, .{}), words) == null);
    // What is theirs, their team's, for others or in another room is known.
    try expectEqualStrings(
        \\6 Replicated things, by the rules as the world is now. The project tells only of what a player could see. The game is not playing, so nobody looks what something solid hides: let it play first.
        \\player 1, One, in Hall: told of 3; kept from them: 3 (nobody looked)
        \\player 2, Two: told of 2; kept from them: 1 (for others), 2 (in a room they do not see), 1 (nobody looked)
        \\One (1), in Hall: not player 2 (in a room they do not see)
        \\Two (2): not player 1 (nobody looked)
        \\Chair (3), in Hall: not player 2 (in a room they do not see), not player 1 (nobody looked)
        \\Plan (4): not player 2 (for others)
        \\Crate (5): not players 1, 2 (nobody looked)
        \\
    , try level.ask(.{}, .{ .sight = true }));
    level.world.getComponentMut(level.score, components.Replicated).?.sight = true;
    try std.testing.expect(std.mem.indexOf(u8, try level.ask(.{}, .{}), words) != null);
}

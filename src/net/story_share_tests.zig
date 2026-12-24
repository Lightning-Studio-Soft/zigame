//! Who is shared with which stories, what they send, and a guest's clocks
//! between two snapshots (`story_share.zig`). Whole matches are in
//! `story_match_tests.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const replication = @import("replication.zig");
const story_share = @import("story_share.zig");
const sync = @import("state_sync.zig");
const timeline_cast = @import("../story/timeline_cast.zig");
const timeline_eval = @import("../story/timeline_eval.zig");
const world_mod = @import("../ecs/world.zig");

const Entity = world_mod.Entity;
const Kinds = story_share.Kinds;
const Quests = components.Quests;
const Replicated = components.Replicated;
const Talk = components.Talk;
const Timeline = components.Timeline;
const Transform = components.Transform;
const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a story is sent beside what its entity asks for, and by itself where that asks for nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    const film: Kinds = .{ .Timeline = true, .Talk = true };

    const plain = try world.createEntity();
    try expect(story_share.specFor(&world, plain, .{}) == null);
    const alone = story_share.specFor(&world, plain, film).?;
    try expectEqualStrings("Timeline,Talk", alone.getFields());
    try expect(!alone.velocity);
    // For everybody, and what is under it is judged by itself.
    try expect(alone.always and alone.audience == .parts);

    // An empty list is its place, and stays that.
    const hero = try world.createEntity();
    try world.setComponent(hero, Replicated, .{ .relevance = 40 });
    try expectEqualStrings("", story_share.specFor(&world, hero, .{}).?.getFields());
    const beside = story_share.specFor(&world, hero, film).?;
    try expectEqualStrings("Transform,Timeline,Talk", beside.getFields());
    try expect(beside.velocity);
    try expectEqual(@as(f32, 40), beside.relevance);

    // What it names itself is not said twice, and a field of one is not all of it.
    var named: Replicated = .{};
    named.setFields("Transform, Talk ,Timeline.state");
    try world.setComponent(hero, Replicated, named);
    try expectEqualStrings("Transform, Talk ,Timeline.state,Timeline", story_share.specFor(&world, hero, film).?.getFields());

    // No room: what the game asked for goes first.
    var full: Replicated = .{};
    full.setFields("Transform,MeshRenderer,Material,Light,Animator,AnimationLayers,AnimationStates,Health,Hitbox");
    try world.setComponent(hero, Replicated, full);
    const most = story_share.specFor(&world, hero, film).?;
    try expect(std.mem.startsWith(u8, most.getFields(), full.getFields()));
    try expect(most.getFields().len <= components.replicated_mod.max_fields_len);
}

/// Everybody the guests are told of, in the order of their ids, as "Name=what is sent".
fn everybody(world: *const World, buffer: []u8) ![]const u8 {
    var list: std.ArrayList(Entity) = .empty;
    defer list.deinit(allocator);
    try list.appendSlice(allocator, world.entitiesWith(Replicated));
    std.mem.sort(Entity, list.items, {}, std.sort.asc(Entity));
    var writer: std.Io.Writer = .fixed(buffer);
    for (list.items) |entity| {
        if (writer.end > 0) try writer.writeAll(" | ");
        try writer.print("{s}={s}", .{ world.getName(entity).?, world.getComponent(entity, Replicated).?.getFields() });
    }
    return writer.buffered();
}

test "the host shares the scene's stories and those that come with an entity of their own; one given to somebody the guests have stays its own" {
    var world = World.init(allocator);
    defer world.deinit();
    var buffer: [512]u8 = undefined;
    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Replicated, .{});
    const film = try world.createNamedEntity("Film");
    try world.setComponent(film, Timeline, .{});
    const wall = try world.createNamedEntity("Wall");

    var marks: story_share.Marks = .{};
    defer marks.deinit(allocator);
    try story_share.tend(&marks, allocator, &world);
    try expectEqualStrings("Hero= | Film=Timeline,Talk", try everybody(&world, &buffer));

    // One started by its name, and a crate with a story made in the same step.
    const talk = try world.createNamedEntity("gate");
    try world.setComponent(talk, Talk, .{});
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Replicated, .{});
    try world.setComponent(crate, Quests, .{});
    try story_share.tend(&marks, allocator, &world);
    try expectEqualStrings("Hero= | Film=Timeline,Talk | gate=Talk | Crate=Transform,Quests", try everybody(&world, &buffer));

    // Somebody the guests know without one, and somebody of the scene they have
    // of their own: the host's alone, however often it looks. What a film's talk
    // gets is no news.
    try world.setComponent(hero, Quests, .{});
    try world.setComponent(wall, Timeline, .{});
    try world.setComponent(film, Talk, .{});
    for (0..3) |_| try story_share.tend(&marks, allocator, &world);
    try expectEqualStrings("Hero= | Film=Timeline,Talk | gate=Talk | Crate=Transform,Quests", try everybody(&world, &buffer));
    try expectEqual(@as(u32, 2), marks.alone.count());

    // Somebody new under an id that was another's, in the very step it went.
    world.destroyEntity(film);
    const reborn = try world.createNamedEntity("Reborn");
    try expectEqual(film, reborn);
    try world.setComponent(reborn, Quests, .{});
    world.destroyEntity(talk);
    try story_share.tend(&marks, allocator, &world);
    try expectEqualStrings("Hero= | Reborn=Quests | Crate=Transform,Quests", try everybody(&world, &buffer));

    // The next match begins with this very world: all it has is told of.
    marks.reset();
    try story_share.tend(&marks, allocator, &world);
    try expectEqualStrings("Hero=Transform,Quests | Reborn=Quests | Wall=Timeline,Talk | Crate=Transform,Quests", try everybody(&world, &buffer));
}

test "another scene's stories are the host's to share as the first one's were" {
    var marks: story_share.Marks = .{};
    defer marks.deinit(allocator);
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "Morning", "Evening" }) |name| {
        var world = World.init(allocator);
        defer world.deinit();
        const film = try world.createNamedEntity(name);
        try world.setComponent(film, Timeline, .{});
        var expected: [64]u8 = undefined;
        try story_share.tend(&marks, allocator, &world);
        try expectEqualStrings(try std.fmt.bufPrint(&expected, "{s}=Timeline,Talk", .{name}), try everybody(&world, &buffer));
    }
}

test "what a guest's scene came with is not swept away in the step that loads it" {
    var before = World.init(allocator);
    defer before.deinit();
    const revision = before.write_revision;
    var world = World.init(allocator);
    defer world.deinit();
    const film = try world.createNamedEntity("Evening");
    try world.setComponent(film, Timeline, .{});
    story_share.sweep(&world, revision);
    try expect(world.isAlive(film));
}

/// A guest's film, and two snapshots of it.
const Clocks = struct {
    registry: component_registry.ComponentRegistry,
    world: World,
    layout: replication.Layout,
    film: Entity,

    fn init(self: *Clocks) !void {
        self.registry = .init(allocator);
        errdefer self.registry.deinit();
        try components.registerBuiltins(&self.registry);
        self.world = .init(allocator);
        errdefer self.world.deinit();
        self.film = try self.world.createNamedEntity("Film");
        try self.world.setComponent(self.film, Timeline, .{ .state = .playing });
        try self.world.setComponent(self.film, Talk, .{ .state = .on });
        const spec = story_share.specFor(&self.world, self.film, .{ .Timeline = true, .Talk = true }).?;
        self.layout = try replication.buildLayout(allocator, &self.registry, &spec, null);
    }

    fn deinit(self: *Clocks) void {
        self.layout.deinit(allocator);
        self.world.deinit();
        self.registry.deinit();
    }

    fn line(self: *Clocks) *Timeline {
        return self.world.getComponentMut(self.film, Timeline).?;
    }

    fn talk(self: *Clocks) *Talk {
        return self.world.getComponentMut(self.film, Talk).?;
    }

    /// What the host says when both clocks are at `time`.
    fn record(self: *Clocks, time: f64) !replication.Record {
        self.line().time = time;
        self.talk().time = time;
        return replication.capture(allocator, &self.layout, &self.world, self.film, null, .{});
    }

    /// Where a guest's clocks are `ticks` after a snapshot at `older`, with one at
    /// `newer` come too when there is one: the film's, and the talk's.
    fn after(self: *Clocks, older: f64, newer: ?f64, ticks: f64) ![2]f64 {
        var next: ?replication.Record = if (newer) |time| try self.record(time) else null;
        defer if (next) |*found| found.deinit(allocator);
        var last = try self.record(older);
        defer last.deinit(allocator);
        story_share.runClocks(&self.world, &self.layout, self.film, &last, if (next) |*found| found else null, ticks);
        return .{ self.line().time, self.talk().time };
    }
};

test "a guest's clocks run on between two snapshots, and past the last one when the next is late" {
    var clocks: Clocks = undefined;
    try clocks.init();
    defer clocks.deinit();
    // A talk's seconds are sent in 24 bits over an hour: a fifth of a millisecond.
    const near = 0.0003;
    for ([_][4]f64{
        // The next one says how far: a step of 1/60 s for each tick up to it.
        .{ 2.0, 2.0 + 2.0 / 60.0, 1, 2.0 + 1.0 / 60.0 },
        .{ 2.0, 2.0 + 2.0 / 60.0, 2, 2.0 + 2.0 / 60.0 },
        // It had stood still for one of the two: no further than it came.
        .{ 2.0, 2.0 + 1.0 / 60.0, 2, 2.0 + 1.0 / 60.0 },
    }) |row| {
        const found = try clocks.after(row[0], row[1], row[2]);
        try expectApprox(row[3], found[0], 1e-9);
        try expectApprox(row[3], found[1], near);
    }
    // None has come: on by itself.
    var found = try clocks.after(2, null, 12);
    try expectApprox(@as(f64, 2.2), found[0], 1e-9);
    try expectApprox(@as(f64, 2.2), found[1], near);

    // A loop that went round, a talk on its next line: never through the middle.
    found = try clocks.after(7.99, 0.01, 1);
    try expectApprox(7.99 + 1.0 / 60.0, found[0], 1e-9);
    try expectApprox(7.99 + 1.0 / 60.0, found[1], near);

    // Backwards, at its own speed.
    clocks.line().speed = -2;
    found = try clocks.after(3, 3 - 4.0 / 60.0, 1);
    try expectApprox(3 - 2.0 / 60.0, found[0], 1e-9);
    found = try clocks.after(3, 3 - 1.0 / 60.0, 1);
    try expectApprox(3 - 1.0 / 60.0, found[0], 1e-9);
    clocks.line().speed = 1;

    // The next one waits for a conversation, a tick into it: the clock comes
    // near, and the moment it begins at comes with it.
    const talks_at = 2.007;
    clocks.line().waiting = true;
    var waits = try clocks.record(talks_at + 1 / timeline_eval.ticks_per_second);
    defer waits.deinit(allocator);
    clocks.line().waiting = false;
    var before = try clocks.record(2);
    defer before.deinit(allocator);
    story_share.runClocks(&clocks.world, &clocks.layout, clocks.film, &before, &waits, 1);
    try expect(clocks.line().time < talks_at);
    try expectApprox(@as(f64, talks_at), clocks.line().time, 0.0001);

    // Waiting for its talk, paused, over: it stands. So does a talk nobody holds.
    clocks.line().waiting = true;
    try expectEqual(@as(f64, 2), (try clocks.after(2, null, 12))[0]);
    clocks.line().waiting = false;
    for ([_]components.timeline_mod.State{ .paused, .stopped, .done }) |state| {
        clocks.line().state = state;
        try expectEqual(@as(f64, 2), (try clocks.after(2, null, 12))[0]);
    }
    clocks.talk().state = .off;
    try expectApprox(@as(f64, 2), (try clocks.after(2, null, 12))[1], near);
}

test "a guest sees everybody from the side the host sees them from, and as tall" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(allocator);
    defer world.deinit();
    var cube: components.MeshRenderer = .{};
    cube.setMesh("cube");
    // Of cubes, all of them: a model has a face of its own.
    var people: [5]Entity = undefined;
    for (&people) |*entity| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Transform, .{ .position = .{ 1, 3, 2, 0 } });
        try world.setComponent(entity.*, components.MeshRenderer, cube);
    }
    try world.setComponent(people[0], components.CharacterBody, .{ .height = 2.4 });
    try world.setComponent(people[1], components.NavAgent, .{});
    try world.setComponent(people[2], components.Mover, .{ .mode = .look_at });
    try world.setComponent(people[3], components.Vehicle, .{});
    for (people, 0..) |entity, index| {
        errdefer std.debug.print("person {d}\n", .{index});
        const before = timeline_cast.bodyOf(&world, entity, null);
        // Twice is as good as once.
        for (0..2) |_| sync.stripForClient(&world, &registry, entity, true, null);
        try expect(!world.hasComponent(entity, components.CharacterBody) and !world.hasComponent(entity, components.NavAgent));
        const after = timeline_cast.bodyOf(&world, entity, null);
        try expectEqual(before.front, after.front);
        try expectEqual(before.height, after.height);
        try expectEqual(before.feet, after.feet);
        try expectEqual(before.character, after.character);
    }
}

test "an entity that sends the state of a film without its clock is left as it is" {
    var clocks: Clocks = undefined;
    try clocks.init();
    defer clocks.deinit();
    clocks.layout.deinit(allocator);
    var spec: Replicated = .{};
    spec.setFields("Timeline.state");
    clocks.layout = try replication.buildLayout(allocator, &clocks.registry, &spec, null);
    try expectEqual(@as(f64, 5), (try clocks.after(5, null, 12))[0]);
}

test "the stories in a guest's scene are the host's, and what the guest's own player starts by a name goes again" {
    var world = World.init(allocator);
    defer world.deinit();
    const film = try world.createNamedEntity("Film");
    try world.setComponent(film, Timeline, .{});
    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, Transform, .{});
    try world.setComponent(hero, Quests, .{});
    try world.setComponent(hero, Replicated, .{});
    const wall = try world.createNamedEntity("Wall");
    try story_share.markScene(&world);
    try expectEqualStrings("Timeline,Talk", world.getComponent(film, Replicated).?.getFields());
    try expectEqualStrings("Transform,Quests", world.getComponent(hero, Replicated).?.getFields());
    try expect(!world.hasComponent(wall, Replicated));

    // A step in which its script starts two stories by their names, gives one to
    // itself, and makes an arrow.
    const revision = world.write_revision;
    const intro = try world.createNamedEntity("intro");
    try world.setComponent(intro, Timeline, .{});
    const gate = try world.createNamedEntity("gate");
    try world.setComponent(gate, Talk, .{});
    try world.setComponent(hero, Talk, .{});
    const arrow = try world.createNamedEntity("Arrow");
    try world.setComponent(arrow, Transform, .{});
    try world.setComponent(arrow, Timeline, .{});
    story_share.sweep(&world, revision);
    try expect(!world.isAlive(intro));
    try expect(!world.isAlive(gate));
    for ([_]Entity{ film, hero, wall, arrow }) |entity| try expect(world.isAlive(entity));
}

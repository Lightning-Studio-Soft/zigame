//! Which client hears of which cue (`host_cues.zig`), without a network: what
//! the host would put beside each snapshot.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const core = @import("../core.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const cues = @import("cues.zig");
const host_cues = @import("host_cues.zig");
const HostRoster = @import("host_roster.zig").HostRoster;
const math = @import("../math/vec.zig");
const relevance = @import("relevance.zig");
const test_project = @import("state_sync_test_project.zig");

const Entity = core.ecs.Entity;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Players One, Two and Three at x = -3, 0 and 3, and what plays cues. Two and
/// Three are clients.
const Host = struct {
    made: test_project.Created,
    session: *Session,
    cues: *host_cues.HostCues,
    has: [4]HostRoster,
    viewers: [4]relevance.Viewer,
    known: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// What the clients have loaded too.
    began: u64,
    chosen: [cues.max_count]cues.Sent = undefined,

    fn start() !Host {
        var made = try test_project.createWith(.{
            .players = 3,
            .crates = 1,
            .dropper = false,
            .files = &.{
                .{ "prefabs/dust.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Dust\", \"parent\": null, \"components\": { \"Transform\": {} } } ] }" },
                .{ "cues/hit.cue.json", "{ \"effect\": \"prefabs/dust.json\" }" },
                .{ "cues/step.cue.json", "{ \"effect\": \"prefabs/dust.json\", \"range\": 4 }" },
                .{ "cues/wave.cue.json", "{ \"animation\": \"Wave\" }" },
                .{ "cues/horn.cue.json", "{ \"effect\": \"prefabs/dust.json\", \"range\": 500 }" },
            },
        });
        errdefer made.deinit();
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        const host = try allocator.create(host_cues.HostCues);
        host.* = host_cues.HostCues.init(allocator);
        session.cues.sink = host.sink();
        session.cues.local = 1;
        var self: Host = .{ .made = made, .session = session, .cues = host, .has = @splat(.init(allocator)), .viewers = undefined, .began = session.world.write_revision };
        for (&self.viewers, 0..) |*viewer, slot| viewer.* = .{ .slot = @intCast(slot) };
        try self.snapshot();
        return self;
    }

    /// The host knows what there is now, as after a snapshot.
    fn snapshot(self: *Host) !void {
        const world = &self.session.world;
        self.known.clearRetainingCapacity();
        for (world.entitiesWith(components.Replicated)) |entity| try self.known.put(allocator, entity, world.entity_table.birth(entity));
        const scene = self.sceneNow();
        for (&self.viewers) |*viewer| viewer.look(&scene);
    }

    fn sceneNow(self: *Host) relevance.Scene {
        return .{ .allocator = allocator, .world = &self.session.world, .radius = self.cues.radius };
    }

    fn client(self: *Host, slot: u8) host_cues.Client {
        return .{ .peer = slot, .slot = slot, .has = &self.has[slot], .viewer = &self.viewers[slot], .began = self.began };
    }

    fn deinit(self: *Host) void {
        self.session.cues.sink = null;
        self.session.cues.local = null;
        for (&self.has) |*has| has.deinit();
        for (&self.viewers) |*viewer| viewer.deinit(allocator);
        self.known.deinit(allocator);
        self.cues.deinit();
        allocator.destroy(self.cues);
        self.session.deinit();
        self.made.deinit();
    }

    fn play(self: *Host, request: cue_ops.Request) !void {
        self.cues.audience = .{ .scene = self.sceneNow(), .clients = &.{ self.client(2), self.client(3) }, .known = &self.known };
        defer self.cues.audience = null;
        try expect(cue_ops.play(self.session, request) == .number);
    }

    fn knows(self: *Host, slot: u8, entity: Entity) !void {
        try self.has[slot].fromScene(.of(&self.session.world, entity), &.{});
    }

    fn keptFrom(self: *Host, slot: u8, entity: Entity) !void {
        try self.has[slot].keepOut(entity);
    }

    fn find(self: *Host, name: []const u8) Entity {
        return self.session.findEntityByName(name).?;
    }

    /// What the client of `slot` would be sent beside the snapshot of `tick`.
    fn sent(self: *Host, slot: u8, tick: u64) []const cues.Sent {
        return self.cues.choose(&self.session.world, self.client(slot), tick, &self.chosen);
    }

    /// The snapshot of `tick` goes out, with its cues, to the client of `slot`.
    fn send(self: *Host, slot: u8, tick: u64) ![]const cues.Sent {
        const list = self.sent(slot, tick);
        var bytes: [host_cues.budget + 8]u8 = undefined;
        if (list.len > 0) try expect(cues.encode(&bytes, list, tick).?.len <= host_cues.budget);
        self.cues.rode(slot, list);
        return list;
    }
};

test "a cue goes to who has the thing, one with a range to who is near, one for a player to that player" {
    var match = try Host.start();
    defer match.deinit();
    const crate = match.find("CrateA");
    try match.knows(2, crate);
    try match.keptFrom(3, crate);
    // About a thing that is sent: the client that has it, and nobody else.
    try match.play(.{ .name = "hit", .entity = crate });
    try expectEqual(@as(?Entity, crate), match.sent(2, 1)[0].entity);
    try expectEqual(@as(usize, 0), match.sent(3, 1).len);
    // With a range it carries to whoever stands near, who may not have the
    // thing: they hear it from where it was.
    try match.session.world.setComponent(crate, components.Transform, .{ .position = math.vec3(5, 1, 0) });
    try match.play(.{ .name = "step", .entity = crate });
    const near = match.sent(3, 1);
    try expectEqual(@as(usize, 1), near.len);
    try expectEqual(@as(?Entity, null), near[0].entity);
    try expectEqual([3]f32{ 5, 1, 0 }, near[0].at.?);
    try expectEqual(@as(usize, 1), match.sent(2, 1).len);
    // At a place: everyone. To one player: that one.
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 9) });
    try expectEqual(@as(usize, 2), match.sent(2, 1).len);
    try expectEqual(@as(usize, 2), match.sent(3, 1).len);
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 9), .to = 2 });
    try expectEqual(@as(usize, 3), match.sent(2, 1).len);
    try expectEqual(@as(usize, 2), match.sent(3, 1).len);
}

test "a cue carries to where a player's parts are, not to where what holds them began" {
    var match = try Host.start();
    defer match.deinit();
    const world = &match.session.world;
    // The third player is a body 40 m from the root its script is on.
    const three = match.find("Three");
    world.removeComponent(three, components.PlayerSlot);
    const root = try world.createNamedEntity("Doll");
    try world.setComponent(root, components.Transform, .{ .position = math.vec3(3, 0, 0) });
    try world.setComponent(root, components.PlayerSlot, .{ .slot = 3 });
    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, components.Transform, .{ .position = math.vec3(37, 0, 0) });
    try world.setComponent(body, components.Replicated, .{});
    try world.setParent(body, root);
    // As a person hosts it, and as a server tells of it.
    for (1..3) |round| {
        try match.snapshot();
        try match.play(.{ .name = "step", .at = math.vec3(41, 0, 0) });
        try match.play(.{ .name = "step", .at = math.vec3(3, 0, 0) });
        try expectEqual(round, match.sent(3, 1).len);
        for (match.sent(3, 1)) |*heard| try expectEqual(@as(f32, 41), heard.at.?[0]);
        try world.setComponent(root, components.Replicated, .{ .audience = .parts });
    }
}

test "under the project's distance a cue at a place goes to who is near, and one that says how far it carries by that" {
    var match = try Host.start();
    defer match.deinit();
    match.cues.radius = 30;
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 100) });
    try expectEqual(@as(usize, 0), match.sent(2, 1).len);
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 20) });
    try expectEqual(@as(usize, 1), match.sent(2, 1).len);
    // A horn is heard all over the level.
    try match.play(.{ .name = "horn", .at = math.vec3(0, 0, 100) });
    try expectEqual(@as(usize, 2), match.sent(2, 1).len);
    // To one player: wherever it is.
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 100), .to = 2 });
    try expectEqual(@as(usize, 3), match.sent(2, 1).len);
    try expectEqual(@as(usize, 2), match.sent(3, 1).len);
}

test "a part of the scene that is never sent is one every client has; one made since is a place to them" {
    var match = try Host.start();
    defer match.deinit();
    const world = &match.session.world;
    // The floor came with the scene and is not replicated.
    const ground = match.find("Floor");
    try match.play(.{ .name = "hit", .entity = ground });
    try expectEqual(@as(?Entity, ground), match.sent(2, 1)[0].entity);
    const made = try world.createNamedEntity("Puff");
    try world.setComponent(made, components.Transform, .{ .position = math.vec3(1, 2, 3) });
    try match.play(.{ .name = "hit", .entity = made });
    const list = match.sent(2, 1);
    try expectEqual(@as(?Entity, null), list[1].entity);
    try expectEqual([3]f32{ 1, 2, 3 }, list[1].at.?);
    // A clip is no use without the one it moves.
    try match.play(.{ .name = "wave", .entity = made });
    try expectEqual(@as(usize, 2), match.sent(2, 1).len);
}

test "what is gone by the time a client hears of it is heard from where it was" {
    var match = try Host.start();
    defer match.deinit();
    const crate = match.find("CrateA");
    try match.knows(2, crate);
    try match.session.world.setComponent(crate, components.Transform, .{ .position = math.vec3(-2, 1, 4) });
    try match.play(.{ .name = "hit", .entity = crate });
    match.session.world.destroyEntity(crate);
    const list = match.sent(2, 1);
    try expectEqual(@as(?Entity, null), list[0].entity);
    try expectEqual([3]f32{ -2, 1, 4 }, list[0].at.?);
}

test "a refused action's cues go to nobody" {
    var match = try Host.start();
    defer match.deinit();
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 1) });
    const before = match.session.cues.played;
    for (0..4) |_| try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 2) });
    match.session.cues.takeBackTo(before);
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 3) });
    const list = match.sent(2, 1);
    try expectEqual(@as(usize, 2), list.len);
    try expectEqual(@as(f32, 1), list[0].at.?[2]);
    try expectEqual(@as(f32, 3), list[1].at.?[2]);
    // Their numbers leave no gap: a client that knows the first knows the next.
    try expectEqual(list[0].number + 1, list[1].number);
}

test "every cue of a burst in one tick gets there within its half second, however many they are" {
    for ([_]usize{ 20, 40, 60, 90, 120, 400 }) |count| {
        var match = try Host.start();
        defer match.deinit();
        for (0..count) |index| try match.play(.{ .name = "hit", .at = math.vec3(@floatFromInt(index), 1, 1) });
        var heard: [400]u8 = @splat(0);
        var tick: u64 = 0;
        while (tick <= cues.max_age) : (tick += 2) {
            for (try match.send(2, tick)) |*one| heard[@intFromFloat(one.at.?[0])] += 1;
            _ = try match.send(3, tick);
            match.cues.sweep(tick);
        }
        for (heard[0..count]) |times| try expect(times >= 1 and times <= cues.repeats);
        try expectEqual(@as(u64, 0), match.cues.stats.dropped);
    }
}

test "a few cues each tick ride with three snapshots, and a burst among them holds none of them up" {
    var match = try Host.start();
    defer match.deinit();
    var heard: [90]u8 = @splat(0);
    for (0..45) |tick| {
        for (0..2) |index| try match.play(.{ .name = "hit", .at = math.vec3(@floatFromInt(tick * 2 + index), 1, 1) });
        if (tick == 20) for (0..150) |_| try match.play(.{ .name = "hit", .at = math.vec3(0, 1, 7) });
        const list = try match.send(2, tick);
        for (list) |*one| {
            if (one.at.?[2] == 1) heard[@intFromFloat(one.at.?[0])] += 1;
        }
        // What this tick played is on its way with it.
        if (tick != 20) try expect(heard[tick * 2] > 0 and heard[tick * 2 + 1] > 0);
        _ = try match.send(3, tick);
        match.cues.sweep(tick);
    }
    for (heard[0..80]) |times| try expect(times >= 1 and times <= cues.repeats);
    for (heard[0..34]) |times| try expectEqual(cues.repeats, times);
}

test "a cue that found no room before it was over is counted, once for each client it was for" {
    var match = try Host.start();
    defer match.deinit();
    for (0..10) |index| try match.play(.{ .name = "hit", .at = math.vec3(@floatFromInt(index), 1, 1) });
    try match.play(.{ .name = "hit", .at = math.vec3(0, 1, 1), .to = 2 });
    // The third player's messages find no way out.
    _ = try match.send(2, 0);
    match.cues.sweep(cues.max_age);
    try expectEqual(@as(u64, 0), match.cues.stats.dropped);
    match.cues.sweep(cues.max_age + 1);
    try expectEqual(@as(u64, 10), match.cues.stats.dropped);
    try expectEqual(@as(usize, 0), match.cues.waiting.items.len);
    // More at once than are kept: the oldest go.
    for (0..host_cues.max_waiting + 8) |_| try match.play(.{ .name = "hit", .at = math.vec3(0, 1, 1) });
    try expectEqual(@as(u64, 10 + 2 * 8), match.cues.stats.dropped);
}

test "one who comes in hears nothing of what was played before, and one who has gone is owed nothing" {
    var match = try Host.start();
    defer match.deinit();
    for (0..4) |_| try match.play(.{ .name = "hit", .at = math.vec3(0, 1, 1) });
    match.cues.changeOver(3);
    try expectEqual(@as(usize, 0), match.sent(3, 1).len);
    try match.play(.{ .name = "hit", .at = math.vec3(0, 1, 2) });
    try expectEqual(@as(usize, 1), match.sent(3, 1).len);
    try expectEqual(@as(usize, 5), match.sent(2, 1).len);
    match.cues.changeOver(3);
    for (0..cues.repeats) |ride| _ = try match.send(2, ride);
    match.cues.sweep(3);
    try expectEqual(@as(usize, 0), match.cues.waiting.items.len);
    try expectEqual(@as(u64, 0), match.cues.stats.dropped);
}

test "a name is told by its number, and one that was never told is empty" {
    var match = try Host.start();
    defer match.deinit();
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 1) });
    try match.play(.{ .name = "prefabs/dust.json", .at = math.vec3(0, 0, 1) });
    try match.play(.{ .name = "hit", .at = math.vec3(0, 0, 1) });
    const list = match.sent(2, 1);
    try expectEqualStrings("hit", match.cues.nameOf(list[0].name));
    try expectEqualStrings("prefabs/dust.json", match.cues.nameOf(list[1].name));
    try expectEqual(list[0].name, list[2].name);
    try expectEqualStrings("", match.cues.nameOf(9));
}

test "what happens to a part of a kept thing is told to nobody it is kept from, whenever the part was made" {
    var match = try Host.start();
    defer match.deinit();
    const world = &match.session.world;
    const crate = match.find("CrateA");
    try match.knows(2, crate);
    try match.keptFrom(3, crate);
    try world.setComponent(crate, components.Transform, .{ .position = math.vec3(40, 1, 7) });
    // A gun in a guard's hand: made in the match, and one of the scene.
    const gun = try world.createNamedEntity("Gun");
    try world.setComponent(gun, components.Transform, .{});
    try world.setParent(gun, crate);
    for ([_]bool{ false, true }) |of_the_scene| {
        if (of_the_scene) match.began = world.write_revision;
        const before = match.sent(2, 1).len;
        try match.play(.{ .name = "hit", .entity = gun });
        try match.play(.{ .name = "hit", .entity = gun, .at = math.vec3(41, 2, 8) });
        const list = match.sent(2, 1);
        try expectEqual(before + 2, list.len);
        // The one who has the guard: on the gun where they have that too.
        try expectEqual(if (of_the_scene) @as(?Entity, gun) else null, list[before].entity);
        try expectEqual(@as(usize, 0), match.sent(3, 1).len);
    }
    // One that says how far it carries is heard by who is near, as before.
    try world.setComponent(crate, components.Transform, .{ .position = math.vec3(4, 1, 0) });
    try match.play(.{ .name = "step", .entity = gun });
    const near = match.sent(3, 1);
    try expectEqual(@as(usize, 1), near.len);
    try expectEqual(@as(?Entity, null), near[0].entity);
}

test "what is made and gone within a tick is told of by the rule of what stays: a thing for its owner to nobody else" {
    var match = try Host.start();
    defer match.deinit();
    const world = &match.session.world;
    const Audience = @FieldType(components.Replicated, "audience");
    for ([_]Audience{ .owner, .everyone }, 0..) |audience, told| {
        const made = try world.createNamedEntity("Purse");
        try world.setComponent(made, components.Transform, .{ .position = math.vec3(40, 1, 7) });
        try world.setComponent(made, components.Replicated, .{ .audience = audience });
        try match.play(.{ .name = "hit", .entity = made });
        try expectEqual(told, match.sent(2, 1).len);
        world.destroyEntity(made);
        const list = match.sent(2, 1);
        try expectEqual(told, list.len);
        if (told > 0) try expectEqual([3]f32{ 40, 1, 7 }, list[0].at.?);
    }
}

test "who hears of a cue is settled as it plays: what is kept later was heard, what is shown later was not" {
    var match = try Host.start();
    defer match.deinit();
    const crate = match.find("CrateA");
    try match.knows(2, crate);
    try match.keptFrom(3, crate);
    try match.play(.{ .name = "hit", .entity = crate });
    // The two change places before the next snapshot.
    try match.has[2].left(crate, 1);
    _ = match.has[3].out.remove(crate);
    try match.knows(3, crate);
    const list = match.sent(2, 1);
    try expectEqual(@as(usize, 1), list.len);
    try expectEqual(@as(?Entity, null), list[0].entity);
    try expectEqual(@as(usize, 0), match.sent(3, 1).len);
}

//! Characters whose clip walks them (`root_motion`) in a match, on the host and
//! on a client's screen: the picture stands over the entity on both, round after
//! round of the clip, and on the client the snapshots alone put them where they
//! are (docs/NETWORKING.md → "State sync").
const std = @import("std");
const animation = @import("../animation/animation.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const client_mod = @import("state_sync_client.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");
const ragdoll_eye = @import("ragdoll_eye.zig");
const refused_tests = @import("refused_tests.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_match = @import("test_match.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const Entity = @import("../ecs/world.zig").Entity;
const Match = test_match.Match;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Its `Walk` goes 2 m in 1 s, the hips over the entity at its start.
const mesh = "\"MeshRenderer\":{\"mesh\":\"assets/walker.glb\"},";
const metres_a_round: f32 = 2;
const round = 60;

const walks = mesh ++ "\"Animator\":{\"clip\":\"Walk\",\"root_motion\":true},";
/// Its legs walk on a layer, over a clip that stands.
const layered = mesh ++ "\"Animator\":{\"clip\":\"Idle\"},\"AnimationLayers\":{\"layers\":[{\"name\":\"Legs\",\"clip\":\"Walk\",\"root_motion\":true}]},";
const sent = "\"Replicated\":{\"fields\":\"Transform, Animator, AnimationLayers\"}}";

fn player(comptime slot: []const u8, comptime x: []const u8) []const u8 {
    return "{\"Transform\":{\"position\":[" ++ x ++ ",0.4,0]},\"CharacterBody\":{\"height\":0.8,\"layer\":\"players\"},\"PlayerSlot\":{\"slot\":" ++ slot ++ "}," ++ walks ++ sent;
}

const cast = [_]sync_project.Extra{
    // The person at the host, and the one at the client.
    .{ .name = "Host", .json = player("1", "-4") },
    .{ .name = "Guest", .json = player("2", "4") },
    .{ .name = "Strider", .json = "{\"Transform\":{\"position\":[-2,0,0]}," ++ walks ++ sent },
    // Its clip runs on each machine by itself.
    .{ .name = "Unsent", .json = "{\"Transform\":{\"position\":[0,0,0]}," ++ walks ++ "\"Replicated\":{}}" },
    .{ .name = "Layered", .json = "{\"Transform\":{\"position\":[2,0,0]}," ++ layered ++ sent },
};

fn begin() !Match {
    const glb = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(glb);
    return Match.begin(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &cast,
        .files = &.{.{ "assets/walker.glb", glb }},
    }, .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 2 });
}

/// What one machine had of one character, frame by frame.
const Seen = struct {
    /// How far from over the entity its root was drawn, at most.
    strays: f32 = 0,
    /// How far from where the snapshots put it, at most.
    shoved: f32 = 0,
    from: ?f32 = null,
    to: f32 = 0,
    longest_step: f32 = 0,

    fn look(self: *Seen, session: *Session, entity: Entity) !void {
        const root = animation.boneWorldTransform(&session.world, &session.animation_library, entity, "Hips") orelse return error.NoRoot;
        const at = world_matrices.positionOf(&session.world, entity);
        self.strays = @max(self.strays, std.math.hypot(root.position[0] - at[0], root.position[2] - at[2]));
        if (self.from == null) self.from = at[2] else self.longest_step = @max(self.longest_step, @abs(at[2] - self.to));
        self.to = at[2];
    }

    fn compare(self: *Seen, session: *Session, remote: *const client_mod.Remote) !void {
        const put = remote.drawn orelse return error.NotDrawn;
        const at: [4]f32 = session.world.getComponent(remote.local, components.Transform).?.position;
        self.shoved = @max(self.shoved, client_mod.distance(put, at[0..3].*));
    }

    fn went(self: *const Seen) f32 {
        return self.to - (self.from orelse self.to);
    }
};

test "a character its clip walks stands under its picture on every machine, round after round" {
    var match = try begin();
    defer match.deinit();
    const client = try match.join();
    const rounds = 3;
    const machines = [_]*Session{ match.host, client };
    var seen: [machines.len][cast.len]Seen = @splat(@splat(.{}));
    for (0..rounds * round) |_| {
        match.run(1);
        for (machines, &seen) |session, *all| {
            for (cast, all) |who, *one| try one.look(session, session.findEntityByName(who.name) orelse return error.NotThere);
        }
        for (cast, &seen[1]) |who, *one| {
            const remote = test_match.clientSync(client).remoteOf(client.findEntityByName(who.name).?) orelse return error.NotTheHosts;
            try expectEqual(if (std.mem.eql(u8, who.name, "Guest")) client_mod.Mode.owned else .proxy, remote.mode);
            if (remote.mode == .proxy) try one.compare(client, remote);
        }
    }
    for ([_][]const u8{ "host", "client" }, &seen) |machine, *all| {
        for (cast, all) |who, *one| std.debug.print("[walked] {s}, {s}: goes {d:.3} m, {d:.3} at most in a tick; drawn {d:.3} m from its place, put {d:.4} m from the snapshots'\n", .{ machine, who.name, one.went(), one.longest_step, one.strays, one.shoved });
    }
    for (&seen) |*all| for (all) |*one| {
        try expect(one.strays < 0.001);
        try expect(one.shoved < 0.0001);
        try std.testing.expectApproxEqAbs(rounds * metres_a_round, one.went(), 0.25);
        // Twice what the clip goes in a tick, for a frame that catches up.
        try expect(one.longest_step < 0.08);
    };
    // The game asks its own component the same on both.
    for (machines) |session| {
        try expect(session.world.getComponent(session.findEntityByName("Strider").?, components.Animator).?.root_motion);
        try expect(session.world.getComponent(session.findEntityByName("Layered").?, components.AnimationLayers).?.list()[0].root_motion);
    }
}

test "a character that went on the host is walked by nothing but the snapshots while it is still in the picture" {
    var match = try begin();
    defer match.deinit();
    const client = try match.join();
    const world = &match.host.world;
    const was = match.host.findEntityByName("Strider").?;
    const local = client.findEntityByName("Strider").?;
    const last = world_matrices.positionOf(world, was)[2];
    world.destroyEntity(was);
    // The next thing on its id: the one before it is kept beside it.
    try expectEqual(was, try match.make("Next", .{ -8, 0, 0 }, .{}));
    const sync = test_match.clientSync(client);
    var seen = Seen{};
    var frames: usize = 0;
    for (0..round) |_| {
        match.run(1);
        for (sync.roster.replaced.items) |*old| {
            if (old.remote.local != local) continue;
            try seen.look(client, local);
            try seen.compare(client, &old.remote);
            frames += 1;
        }
    }
    std.debug.print("[walked] replaced: {d} frames, {d:.3} m from its place, {d:.4} m from the snapshots', {d:.3} m past the host's last\n", .{ frames, seen.strays, seen.shoved, seen.to - last });
    try expect(frames > 3);
    try expect(seen.strays < 0.001);
    try expect(seen.shoved < 0.0001);
    try expect(client.findEntityByName("Strider") == null and client.findEntityByName("Next") != null);
}

/// The player's action puts two of them 3 m aside.
const nudge = refused_tests.playerScript(
    \\  handle("nudge", function()
    \\    for _, name in ipairs({ "Strider", "Unsent" }) do
    \\      local one = zigame.world.find(name)
    \\      local at = one:get("Transform").position
    \\      one:set("Transform", { position = { x = at.x + 3, y = at.y, z = at.z } })
    \\    end
    \\  end)
);

test "a character the own player's action moved goes on by its clip here, until the snapshots have it again" {
    const glb = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(glb);
    var stage = try refused_tests.Stage.begin(cast[2..4], &.{ .{ "scripts/player.lua", nudge }, .{ "assets/walker.glb", glb } });
    defer stage.deinit();
    const client = stage.client;
    try stage.act("nudge");
    for ([_][]const u8{ "Strider", "Unsent" }) |name| {
        const entity = client.findEntityByName(name) orelse return error.NotThere;
        const remote = test_match.clientSync(client).remoteOf(entity) orelse return error.NotTheHosts;
        try expectEqual(client_mod.Mode.held, remote.mode);
    }
    var held: [2]Seen = @splat(.{});
    var after: [2]Seen = @splat(.{});
    var frames: [2]u32 = @splat(0);
    for (0..3 * round) |_| {
        for ([_][]const u8{ "Strider", "Unsent" }, 0..) |name, index| {
            const entity = client.findEntityByName(name) orelse return error.NotThere;
            const remote = test_match.clientSync(client).remoteOf(entity) orelse return error.NotTheHosts;
            switch (remote.mode) {
                .held => {
                    try held[index].look(client, entity);
                    frames[index] += 1;
                },
                else => |mode| {
                    try expectEqual(client_mod.Mode.proxy, mode);
                    try after[index].look(client, entity);
                },
            }
        }
        stage.match.run(1);
    }
    for (&held, &after, frames) |*here, *then, count| {
        std.debug.print("[walked] held {d} frames: goes {d:.3} m, {d:.3} m from its place; {d:.3} m once the snapshots have it\n", .{ count, here.went(), here.strays, then.strays });
    }
    for (&held, &after, frames) |*here, *then, count| {
        // It went on in every tick, the one of the action too, so it is where the
        // snapshots have it by the time the host has moved it.
        try expect(count > 10 and count < round);
        try expect(here.strays < 0.001 and then.strays < 0.001);
        try std.testing.expectApproxEqAbs(metres_a_round / round * @as(f32, @floatFromInt(count - 1)), here.went(), 0.01);
    }
}

test "a character that falls in the middle of a round falls from where it stood, on every machine" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const glb = try bones_fixture.glb(arena.allocator(), &bones_fixture.person, &.{
        .{ .name = "Idle", .tracks = &.{.{ .bone = 0, .path = .translation, .values = &.{ 0, 1, 0, 0, 1, 0 } }} },
        .{ .name = "Walk", .tracks = &.{.{ .bone = 0, .path = .translation, .values = &.{ 0, 1, 0, 0, 1, metres_a_round } }} },
    });
    const person = "\"MeshRenderer\":{\"mesh\":\"assets/person.glb\"},\"Animator\":{\"clip\":\"Walk\",\"root_motion\":true},\"Ragdoll\":{\"get_up_after\":1.5},";
    // The clip of the second runs on each machine by itself.
    const people = [_]sync_project.Extra{
        .{ .name = "Sent", .json = "{\"Transform\":{\"position\":[0,0,0]}," ++ person ++ "\"Replicated\":{\"fields\":\"Transform, Animator, Ragdoll\"}}" },
        .{ .name = "Unsent", .json = "{\"Transform\":{\"position\":[-4,0,0]}," ++ person ++ "\"Replicated\":{\"fields\":\"Transform, Ragdoll\"}}" },
    };
    var match = try Match.begin(.{
        .players = 0,
        .crates = 0,
        .dropper = false,
        .extra = &(people ++ [_]sync_project.Extra{cast[1]}),
        .files = &.{ .{ "assets/person.glb", glb }, .{ "assets/walker.glb", try anim_fixtures.walkerGlb(arena.allocator()) } },
    }, .{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 2 });
    defer match.deinit();
    const client = try match.join();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const machines = [_]*Session{ match.host, client };
    var looks: [machines.len][people.len]ragdoll_eye.Look = @splat(@splat(.{}));
    for (0..10 * round) |frame| {
        // Where the clip has the root about a metre on.
        if (frame == 105) for (people) |who| match.host.world.getComponentMut(match.host.findEntityByName(who.name).?, components.Ragdoll).?.fall();
        match.run(1);
        _ = scratch.reset(.retain_capacity);
        for (machines, &looks) |session, *all| for (people, all) |who, *look| try look.at(scratch.allocator(), frame, session, who.name);
    }
    for ([_][]const u8{ "host", "client" }, &looks) |machine, *all| for (people, all) |who, *look| {
        std.debug.print("[walked] {s}, {s} falls at {d}, stands at {d}: a joint jumps {d:.3} m at most\n", .{ machine, who.name, look.fell_at, look.stood_at, look.going.jump });
    };
    for (&looks) |*all| for (all) |*look| {
        try expectEqual(@as(u32, 1), look.falls);
        try expect(look.stood_at > look.fell_at);
        try expect(look.going.jump < 0.05);
    };
}

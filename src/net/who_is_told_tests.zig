//! **Who is told of what, in a match** (docs/NETWORKING.md → "Who is told"): a
//! host and two clients over a network that delays and loses. Each test changes
//! the host's world and looks at what the clients have.
const std = @import("std");
const fixtures = @import("../assets/fixtures.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const sim_harness = @import("sim_harness.zig");
const sim_network = @import("sim_network.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_match = @import("test_match.zig");

const Match = test_match.Match;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const has = test_match.has;
const placeOf = test_match.placeOf;

const link = sim_network.Conditions{ .latency_ms = 75, .jitter_ms = 15, .loss_percent = 5 };

fn stillPlayers() []const [2][]const u8 {
    return &.{test_match.still_players};
}

test "a team's and a party's thing is told to them alone, to one who changes sides, and not to who comes late" {
    var match = try Match.begin(.{
        .players = 3,
        .crates = 0,
        .dropper = false,
        .files = stillPlayers(),
        // In the scene file, so every client has it until it is told otherwise.
        .extra = &.{.{ .name = "Map", .json = "{\"Transform\":{\"position\":[0,1,30]},\"Team\":{\"team\":\"red\"},\"Replicated\":{\"audience\":\"team\"}}" }},
    }, link);
    defer match.deinit();
    try match.setTeam("Two", "red", "first");
    try match.setTeam("Three", "blue", "second");
    const two = try match.join();
    const plan = try match.make("Plan", .{ 0, 1, 40 }, .{ .audience = .team });
    var red = components.Team{};
    red.setTeam("red");
    try match.host.world.setComponent(plan, components.Team, red);
    const loot = try match.make("Loot", .{ 0, 1, 20 }, .{ .audience = .party });
    var second = components.Team{};
    second.setParty("second");
    try match.host.world.setComponent(loot, components.Team, second);
    match.run(60);
    const three = try match.join();
    // [red's map, red's plan, the second party's loot] at slot 2 and at slot 3.
    const before = [2][3]bool{ .{ has(two, "Map"), has(two, "Plan"), has(two, "Loot") }, .{ has(three, "Map"), has(three, "Plan"), has(three, "Loot") } };
    try match.setTeam("Three", "red", "first");
    try match.setTeam("Two", "blue", "second");
    match.run(60);
    const after = [2][3]bool{ .{ has(two, "Map"), has(two, "Plan"), has(two, "Loot") }, .{ has(three, "Map"), has(three, "Plan"), has(three, "Loot") } };
    std.debug.print("red's map and plan and the second party's loot: slot 2 {any}, slot 3 {any}; sides changed: {any}, {any}\n", .{ before[0], before[1], after[0], after[1] });
    try expectEqual([2][3]bool{ .{ true, true, false }, .{ false, false, true } }, before);
    try expectEqual([2][3]bool{ .{ false, false, true }, .{ true, true, false } }, after);
    // Both still have both players.
    try expect(has(two, "Three") and has(three, "Two"));
}

test "a purse under a player everyone sees is told to that player alone" {
    var match = try Match.begin(.{ .players = 3, .crates = 0, .dropper = false, .files = stillPlayers() }, link);
    defer match.deinit();
    const two = try match.join();
    const three = try match.join();
    const world = &match.host.world;
    var purses: [2]u32 = undefined;
    for ([_][]const u8{ "Two", "Three" }, [_][]const u8{ "PurseTwo", "PurseThree" }, &purses) |player, name, *purse| {
        purse.* = try match.make(name, .{ 0, 0, 0 }, .{ .audience = .owner });
        try world.setParent(purse.*, match.host.findEntityByName(player).?);
    }
    match.run(60);
    std.debug.print("two purses: slot 2 has its own {} and the other's {}, slot 3 {} and {}\n", .{ has(two, "PurseTwo"), has(two, "PurseThree"), has(three, "PurseThree"), has(three, "PurseTwo") });
    try expect(has(two, "PurseTwo") and !has(two, "PurseThree"));
    try expect(has(three, "PurseThree") and !has(three, "PurseTwo"));
    // Handed over, it goes to the other.
    try world.setParent(purses[0], match.host.findEntityByName("Three").?);
    match.run(60);
    try expect(!has(two, "PurseTwo") and has(three, "PurseTwo"));
}

test "what stands in a room is told to who is in it, or in one that opens to it" {
    var match = try Match.begin(.{
        .players = 3,
        .crates = 0,
        .dropper = false,
        .files = stillPlayers(),
        .extra = &.{
            .{ .name = "Hall", .json = "{\"Transform\":{\"position\":[0,1,30]},\"Room\":{\"size\":[5,3,5],\"opens_to\":\"Vault\"}}" },
            .{ .name = "Vault", .json = "{\"Transform\":{\"position\":[0,1,45]},\"Room\":{\"size\":[5,3,5]}}" },
            .{ .name = "Cellar", .json = "{\"Transform\":{\"position\":[0,1,60]},\"Room\":{\"size\":[5,3,5]}}" },
        },
    }, link);
    defer match.deinit();
    const two = try match.join();
    const three = try match.join();
    _ = try match.make("Chair", .{ 1, 0.5, 31 }, .{});
    _ = try match.make("Gold", .{ 1, 0.5, 45 }, .{});
    _ = try match.make("Barrel", .{ 1, 0.5, 60 }, .{});
    _ = try match.make("Tree", .{ 20, 0.5, 20 }, .{});
    _ = try match.make("Score", .{ 1, 0.5, 60 }, .{ .always = true });
    match.run(60);
    const Seen = [2][5]bool;
    const look = struct {
        fn of(one: *Session, other: *Session) Seen {
            var seen: Seen = undefined;
            for ([_]*Session{ one, other }, &seen) |session, *row| {
                for ([_][]const u8{ "Chair", "Gold", "Barrel", "Tree", "Score" }, row) |name, *there| there.* = has(session, name);
            }
            return seen;
        }
    }.of;
    const outside = look(two, three);
    match.put("Three", .{ 0, 0.5, 29 });
    match.run(60);
    const in_hall = look(two, three);
    match.put("Three", .{ 3, 0.5, 61 });
    match.run(60);
    const in_cellar = look(two, three);
    std.debug.print("chair, gold, barrel, tree, score. Both outside: {any} {any}; slot 3 in the hall: {any} {any}; in the cellar: {any} {any}\n", .{ outside[0], outside[1], in_hall[0], in_hall[1], in_cellar[0], in_cellar[1] });
    const neither = [5]bool{ false, false, false, true, true };
    try expectEqual(Seen{ neither, neither }, outside);
    try expectEqual(Seen{ neither, .{ true, true, false, true, true } }, in_hall);
    try expectEqual(Seen{ neither, .{ false, false, true, true, true } }, in_cellar);
}

test "a room goes by where the player stands, wherever a chest of theirs is" {
    var match = try Match.begin(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = stillPlayers(),
        .extra = &.{.{ .name = "Hall", .json = "{\"Transform\":{\"position\":[0,1,0]},\"Room\":{\"size\":[6,4,6]}}" }},
    }, link);
    defer match.deinit();
    const two = try match.join();
    _ = try match.make("Guard", .{ 2, 1, 2 }, .{});
    match.run(60);
    try expect(has(two, "Guard"));
    // Between the two of them is a place outside the hall.
    const chest = try match.make("Chest", .{ 60, 1, 0 }, .{ .audience = .owner });
    try match.host.world.setComponent(chest, components.PlayerSlot, .{ .slot = 2 });
    match.run(60);
    try expect(has(two, "Guard") and has(two, "Chest"));
    // They go where the chest is: now the hall is another room.
    match.put("Two", .{ 60, 0.5, 2 });
    match.run(60);
    try expect(!has(two, "Guard") and has(two, "Chest"));
}

/// Left and right by the player's own keys, 4 m/s.
const walkers = [2][]const u8{
    "scripts/player.lua",
    \\function on_start(self) self.state.slot = self:get("PlayerSlot").slot end
    \\function on_update(self)
    \\  local input, x = zigame.input.player(self.state.slot), 0
    \\  if input.action("right") then x = 4 elseif input.action("left") then x = -4 end
    \\  local v = zigame.physics.get_velocity(self.id)
    \\  if v then zigame.physics.set_velocity(self.id, { x = x, y = v.y, z = 0 }) end
    \\end
};

test "a guard behind a wall is not told, and is there before the player who runs round the corner looks at them" {
    // The wall's end is at x = 0, half way to the guard, whose near side is at
    // x = -2.5: from x = 2.5 on the player sees them.
    const corner: f32 = 2.5;
    var match = try Match.begin(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{walkers},
        .extra = &.{
            .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[-6,1.5,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[6,1.5,0.2]}}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[-3,0.5,-10]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[0.5,0.5,0.5]},\"Replicated\":{\"sight\":true}}" },
        },
    }, .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 });
    defer match.deinit();
    const client = try match.join();
    // Out of the way of the wall's end and back: a run takes about a second.
    match.put("Two", .{ -2, 0.4, 0 });
    match.run(120);
    const hidden = !has(client, "Guard");
    var in_sight: u32 = 0;
    var missing: u32 = 0;
    var known_early: u32 = 0;
    for ([_][]const u8{ "right", "left", "right" }, [_]usize{ 100, 180, 100 }) |way, frames| {
        try client.ops().injectInput(.{ .kind = .action, .name = way, .phase = .hold });
        for (0..frames) |_| {
            match.run(1);
            const at = placeOf(client, "Two").?;
            if (at[0] > corner) {
                in_sight += 1;
                missing += @intFromBool(!has(client, "Guard"));
            } else known_early += @intFromBool(has(client, "Guard"));
        }
        try client.ops().injectInput(.{ .kind = .action, .name = way, .phase = .release });
    }
    match.run(60);
    std.debug.print("a guard behind a wall, 150 ms away: hidden at first {}, in sight for {d} frames, missing in {d} of them; known in {d} frames out of sight\n", .{ hidden, in_sight, missing, known_early });
    try expect(hidden and in_sight > 60);
    try expectEqual(@as(u32, 0), missing);
}

test "a giant from a file is as big as its body, so it is told of over a low fence; one without a body is told of always" {
    // Six metres tall, its place at its feet.
    const model = try fixtures.boxGlbAt(std.testing.allocator, .{ 1, 3, 1 }, .{ 0, 3, 0 });
    defer std.testing.allocator.free(model);
    const drawn = "\"MeshRenderer\":{\"mesh\":\"assets/giant.glb\"},\"Replicated\":{\"sight\":true}}";
    const stands = "\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"convex\"},";
    var match = try Match.begin(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{ test_match.still_players, .{ "assets/giant.glb", model } },
        .extra = &.{
            .{ .name = "Fence", .json = "{\"Transform\":{\"position\":[0,0.75,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[30,0.75,0.2]}}" },
            .{ .name = "Giant", .json = "{\"Transform\":{\"position\":[0,0,-10]}," ++ stands ++ drawn },
            .{ .name = "Statue", .json = "{\"Transform\":{\"position\":[8,0,-10]}," ++ drawn },
            .{ .name = "Crate", .json = "{\"Transform\":{\"position\":[-8,0.5,-10]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{\"sight\":true}}" },
        },
    }, .{ .latency_ms = 50 });
    defer match.deinit();
    const client = try match.join();
    match.run(60);
    try expectEqual([3]bool{ true, true, false }, [3]bool{ has(client, "Giant"), has(client, "Statue"), has(client, "Crate") });
}

test "the shots of a guard behind a wall are not heard by the player they are hidden from, until the two can see each other" {
    // The gun is made in the match, and says nothing of the network itself.
    const guard =
        \\function on_start(self)
        \\  self.gun = zigame.world.spawn("Gun")
        \\  self.gun:add("Transform", { position = { x = 0, y = 0.2, z = 0.4 } })
        \\  self.gun:set_parent(self)
        \\end
        \\function on_update(self)
        \\  self.t = (self.t or 0) + 1
        \\  if self.t % 10 == 0 then zigame.cue("bang", self.gun) end
        \\end
    ;
    var match = try Match.begin(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{
            test_match.still_players,
            .{ "scripts/guard.lua", guard },
            .{ "prefabs/dust.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Dust\", \"parent\": null, \"components\": { \"Transform\": {} } } ] }" },
            .{ "cues/bang.cue.json", "{ \"effect\": \"prefabs/dust.json\", \"life\": 0.1 }" },
        },
        .extra = &.{
            .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[-6,1.5,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[6,1.5,0.2]}}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[-3,0.5,-10]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[0.5,0.5,0.5]},\"Script\":{\"path\":\"scripts/guard.lua\"},\"Replicated\":{\"sight\":true}}" },
        },
    }, .{ .latency_ms = 50 });
    defer match.deinit();
    const client = try match.join();
    match.put("Two", .{ -2, 0.4, 0 });
    match.run(60);
    const heard = &test_match.clientSync(client).cues.stats;
    const before = heard.*;
    match.run(120);
    try expect(!has(client, "Guard"));
    try expectEqual(before, heard.*);
    match.put("Two", .{ 6, 0.4, 0 });
    match.run(120);
    try expect(has(client, "Guard"));
    // One every ten ticks, a tenth of a second behind.
    try expect(heard.shown >= before.shown + 9);
    try expectEqual(before.late, heard.late);
}

test "teams, rooms, sight and distance at once: the host's own world runs as if nobody asked, and every snapshot read is its own" {
    // Slot 2 is red, the others blue; they walk about among all of it.
    const player = sync_project.player_script ++
        \\
        \\local begin = on_start
        \\function on_start(self)
        \\  begin(self)
        \\  self:add("Team", { team = self.state.slot == 2 and "red" or "blue" })
        \\end
    ;
    var made = try sync_project.createWith(.{
        .players = 3,
        .crates = 3,
        .net = "{\"relevance\":14,\"sight\":true}",
        .files = &.{.{ "scripts/player.lua", player }},
        .extra = &.{
            .{ .name = "Hall", .json = "{\"Transform\":{\"position\":[5,1,0]},\"Room\":{\"size\":[3,3,4]}}" },
            .{ .name = "Chair", .json = "{\"Transform\":{\"position\":[6,0.5,1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{}}" },
            .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[-1,1.5,-3]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[3,1.5,0.2]}}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[-1,0.5,-7]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[0.5,0.5,0.5]},\"Replicated\":{}}" },
            .{ .name = "Map", .json = "{\"Transform\":{\"position\":[0,1,3]},\"Team\":{\"team\":\"red\"},\"Replicated\":{\"audience\":\"team\"}}" },
        },
    });
    defer made.deinit();
    var report = try sim_harness.run(std.testing.allocator, std.testing.io, made.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = 1200,
        .conditions = link,
        .input_rate = 0.05,
        .seed = 11,
        .verify_replay = true,
    });
    defer report.deinit(std.testing.allocator);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    std.debug.print("{s}", .{out.written()});
    try expect(report.refusal == null and report.in_sync);
    try expectEqual(@as(u64, 1200), report.replay_ticks_compared);
    try expect(report.replay_first_mismatch == null);
    var left: u64 = 0;
    for (report.peers[1..]) |client| {
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        try expect(client.snapshots_checked > 400);
        left += client.relevance_leaves;
    }
    try expect(left > 3);
}

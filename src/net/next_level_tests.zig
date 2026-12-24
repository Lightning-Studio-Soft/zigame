//! **The next level of a state-sync match** (docs/NETWORKING.md → "The next
//! level"): the host's game goes to another scene and each client's loads it
//! too, sooner or later. From then on a client has the host's world of it, each
//! thing once and in its place, as after a late join.
const std = @import("std");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");
const relevance = @import("relevance.zig");
const scene_record = @import("scene_record.zig");
const sim_network = @import("sim_network.zig");
const state_sync = @import("state_sync.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_match = @import("test_match.zig");
const world_mod = @import("../ecs/world.zig");

const LoadedMessage = state_sync.LoadedMessage;
const Extra = sync_project.Extra;
const Match = test_match.Match;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const bad_wire = sim_network.Conditions{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 5 };

const mesh = "\"MeshRenderer\":{\"mesh\":\"cube\"}";
const player = mesh ++ ",\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":2,\"friction\":0.4,\"lock_rotation\":true},\"Collider\":{\"shape\":\"box\",\"size\":[0.4,0.4,0.4],\"layer\":\"players\"},\"Script\":{\"path\":\"scripts/player.lua\"},\"Replicated\":{}";

/// Its ids are other things' in the first level: what is a player or a crate
/// there is a wall and the ground here.
const second = "{\"zigame_scene\":1,\"entities\":[" ++
    "{\"id\":0,\"name\":\"View\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[0,5,8]},\"Camera\":{}}}," ++
    "{\"id\":1,\"name\":\"CrateA\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[2,0.4,5]}," ++ mesh ++ ",\"Replicated\":{}}}," ++
    "{\"id\":2,\"name\":\"CrateB\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[3,0.4,5]}," ++ mesh ++ ",\"Replicated\":{}}}," ++
    "{\"id\":3,\"name\":\"Wall\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[0,1,-9]}," ++ mesh ++ "}}," ++
    "{\"id\":4,\"name\":\"Ground\",\"parent\":null,\"components\":{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}}," ++
    "{\"id\":5,\"name\":\"Lift\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[4,0.4,-4]}," ++ mesh ++ ",\"Script\":{\"path\":\"scripts/lift.lua\"},\"Replicated\":{}}}," ++
    "{\"id\":6,\"name\":\"Two\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[1,0.4,2]},\"PlayerSlot\":{\"slot\":2}," ++ player ++ "}}," ++
    "{\"id\":7,\"name\":\"One\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[-1,0.4,0]},\"PlayerSlot\":{\"slot\":1}," ++ player ++ "}}," ++
    "{\"id\":8,\"name\":\"Coin\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[6,0.4,6]}," ++ mesh ++ ",\"Replicated\":{}}}," ++
    "{\"id\":9,\"name\":\"Far\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[200,0.4,0]}," ++ mesh ++ ",\"Replicated\":{\"relevance\":10}}}," ++
    "{\"id\":10,\"name\":\"Handle\",\"parent\":2,\"components\":{\"Transform\":{\"position\":[0,1,0]}," ++ mesh ++ "}}" ++
    "]}";

/// The host's alone to run: it goes up and stops.
const lift_script =
    \\function on_start(self) self.up = 0 end
    \\function on_update(self)
    \\  if self.up == 60 then return end
    \\  self.up = self.up + 1
    \\  local p = self:get("Transform").position
    \\  self:set("Transform", { position = { x = p.x, y = p.y + 0.02, z = p.z } })
    \\end
;

const level_path = "scenes/two.json";
const files = [_][2][]const u8{ test_match.still_players, .{ "scripts/lift.lua", lift_script }, .{ level_path, second } };

fn begin(players: u8) !Match {
    return Match.begin(.{ .players = players, .crates = 3, .dropper = false, .files = &files }, bad_wire);
}

fn countOf(session: *Session, name: []const u8) usize {
    var count: usize = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        if (std.mem.eql(u8, session.world.getName(entity) orelse "", name)) count += 1;
    }
    return count;
}

/// What of the two worlds is compared: all there is, or what the host tells of
/// (a client in another scene has that one's walls).
const Compared = enum { all, told };

fn isTold(world: *const world_mod.World, entity: world_mod.Entity) bool {
    return world.getComponent(entity, components.Replicated) != null or relevance.holderOf(world, entity) != null;
}

/// Whether the client has what the host has, each once and where the host has
/// it, and nothing else; of `kept` the client is told nothing. Says what is not.
fn isSame(host: *Session, client: *Session, compared: Compared, kept: []const []const u8) bool {
    var same = true;
    for ([_]*Session{ host, client }) |machine| {
        var entities = machine.world.entityIterator();
        while (entities.next()) |entity| {
            if (compared == .told and !isTold(&machine.world, entity)) continue;
            const name = machine.world.getName(entity) orelse continue;
            const hidden = for (kept) |each| {
                if (std.mem.eql(u8, each, name)) break true;
            } else false;
            const counts = [2]usize{ countOf(host, name), countOf(client, name) };
            if (counts[0] != 1 or counts[1] != @intFromBool(!hidden)) {
                std.debug.print("  {s}: {d} on the host, {d} on the client\n", .{ name, counts[0], counts[1] });
                same = false;
                continue;
            }
            if (hidden or machine == client) continue;
            const there, const here = .{ test_match.placeOf(host, name).?, test_match.placeOf(client, name).? };
            for (there, here) |a, b| {
                if (@abs(a - b) < 0.05) continue;
                std.debug.print("  {s}: {any} on the host, {any} on the client\n", .{ name, there, here });
                same = false;
                break;
            }
        }
    }
    return same;
}

/// The frame each side loads the next level at; null: it never does.
const Turn = struct { host: usize, client: ?usize };

/// Go to the next level, and let things happen there before the client is in it.
fn turnTo(match: *Match, client: *Session, path: []const u8, turn: Turn) !void {
    const last = @max(turn.host + 4, turn.client orelse 0);
    for (0..last + 1) |frame| {
        if (frame == turn.host) try match.host.ops().loadScene(path);
        if (frame == turn.client) try client.ops().loadScene(path);
        match.run(1);
        if (frame != turn.host + 3) continue;
        if (match.host.findEntityByName("Coin")) |coin| match.host.world.destroyEntity(coin);
        _ = try match.make("Drone", .{ -4, 2, -4 }, .{});
        match.put("CrateA", .{ 2, 0.4, 1 });
    }
    match.run(150);
}

/// The host's thing of that name is the one the client's own game loaded.
fn isLoaded(match: *Match, client: *Session, name: []const u8) bool {
    const remote = test_match.clientSync(client).remotes.getPtr(match.host.findEntityByName(name).?) orelse return false;
    return remote.number == 0;
}

test "a client that loads the next level has the host's world of it, each thing once, whoever was there first" {
    var wrong: usize = 0;
    for ([_]Turn{
        .{ .host = 0, .client = 12 },
        .{ .host = 0, .client = 0 },
        .{ .host = 10, .client = 0 },
        .{ .host = 40, .client = 0 },
        .{ .host = 0, .client = 90 },
    }) |turn| {
        var match = try begin(2);
        defer match.deinit();
        const client = try match.join();
        // The ids of the first level are not the scene file's any more.
        match.host.world.destroyEntity(match.host.findEntityByName("CrateC").?);
        _ = try match.make("Bird", .{ 0, 3, 0 }, .{});
        match.run(30);
        try expect(isSame(match.host, client, .all, &.{}));

        try turnTo(&match, client, level_path, turn);
        if (!isSame(match.host, client, .all, &.{"Far"})) {
            std.debug.print("the host at frame {d}, the client at {?d}\n", .{ turn.host, turn.client });
            wrong += 1;
            continue;
        }
        // The match goes on there: things move, come and go.
        match.put("CrateB", .{ 3, 0.4, 0 });
        match.put("Two", .{ 1, 0.4, 4 });
        match.host.world.destroyEntity(match.host.findEntityByName("CrateA").?);
        _ = try match.make("Bomb", .{ 1, 2, 1 }, .{});
        match.run(90);
        if (!isSame(match.host, client, .all, &.{"Far"})) wrong += 1;
        // What is not the client's own is the host's to run, as in the first.
        const lift = client.findEntityByName("Lift").?;
        try expect(!client.world.getComponent(lift, components.ScriptComponent).?.enabled);
        try expectEqual(.owned, test_match.clientSync(client).modeOf(match.host.findEntityByName("Two").?).?);
        try expect(isLoaded(&match, client, "Two") and isLoaded(&match, client, "CrateB"));
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "a client that stays where it was has the host's things of the next level all the same, and loads it when it likes" {
    var match = try begin(2);
    defer match.deinit();
    const client = try match.join();
    _ = try match.make("Bird", .{ 0, 3, 0 }, .{});
    match.run(30);
    try turnTo(&match, client, level_path, .{ .host = 0, .client = null });
    try expect(isSame(match.host, client, .told, &.{"Far"}));
    try expect(!test_match.has(client, "Wall"));
    try client.ops().loadScene(level_path);
    match.run(120);
    try expect(isSame(match.host, client, .all, &.{"Far"}));
}

test "a level begun again is there once, and a player's machine shows what its own game loaded" {
    for ([_]Turn{ .{ .host = 0, .client = 12 }, .{ .host = 0, .client = 0 }, .{ .host = 12, .client = 0 } }) |turn| {
        var match = try begin(2);
        defer match.deinit();
        const client = try match.join();
        match.host.world.destroyEntity(match.host.findEntityByName("CrateC").?);
        match.run(30);
        try turnTo(&match, client, match.host.project.defaultScenePath(), turn);
        try expect(isSame(match.host, client, .all, &.{}));
        // One whose game was there before the host's began again has the things
        // of that one, as it is told of them.
        try expectEqual(turn.client.? >= turn.host, isLoaded(&match, client, "Two"));
    }
}

test "who joins in the next level is told of it in the first, and has each thing once when they load it" {
    var match = try begin(2);
    defer match.deinit();
    match.host.world.destroyEntity(match.host.findEntityByName("CrateC").?);
    try match.host.ops().loadScene(level_path);
    match.run(30);
    _ = try match.make("Drone", .{ -4, 2, -4 }, .{});
    match.host.world.destroyEntity(match.host.findEntityByName("Coin").?);
    const client = try match.join();
    match.run(60);
    try expect(isSame(match.host, client, .told, &.{"Far"}));
    try client.ops().loadScene(level_path);
    match.run(120);
    try expect(isSame(match.host, client, .all, &.{"Far"}));
}

test "a client that says in every tick that it loaded a scene is taken into it once a second" {
    var match = try begin(2);
    defer match.deinit();
    const client = try match.join();
    const net = test_match.clientSync(client).net;
    const link = match.hostSync().linkFor(2).?;
    var taken: usize = 0;
    var before = link.next_scene;
    for (1..241) |load| {
        const message = LoadedMessage{ .load = @intCast(load), .key = scene_record.keyOf(match.host) };
        net.send(net.hostPeer().?.id, .loaded, &message.encode(), true) catch {};
        match.run(1);
        taken += @intFromBool(link.next_scene != before);
        before = link.next_scene;
    }
    std.debug.print("240 ticks of saying so: taken in {d} times\n", .{taken});
    try expect(taken >= 3 and taken <= 5);
}

test "which scene was loaded reads as it was written, and nothing else is read as one" {
    const said = LoadedMessage{ .load = 70_000, .key = 0x1234_5678_9ABC_DEF1 };
    const bytes = said.encode();
    try expectEqual(said, LoadedMessage.decode(&bytes).?);
    for (0..bytes.len) |len| try expectEqual(@as(?LoadedMessage, null), LoadedMessage.decode(bytes[0..len]));
    try expectEqual(@as(?LoadedMessage, null), LoadedMessage.decode(&(bytes ++ [1]u8{0})));
}

test "two machines call a scene the same, whichever way its slashes lean" {
    const key = scene_record.keyOfPath("scenes/two.json");
    try expectEqual(key, scene_record.keyOfPath("scenes\\two.json"));
    try expect(key != 0 and key != scene_record.keyOfPath("scenes/one.json"));
}

/// Slot 2's player taps the CrateA of its own machine's world, every third tick
/// that the key is down. Whoever is tapped is marked.
const tapping =
    \\function on_start(self)
    \\  self.slot, self.age = self:get("PlayerSlot").slot, 0
    \\  zigame.net.on_action("tap", function(action) action.target:add("Tag", { value = "tapped" }) end)
    \\end
    \\function on_update(self)
    \\  self.age = self.age + 1
    \\  if self.age % 3 == 0 and zigame.input.player(self.slot).action("jump") then
    \\    zigame.net.act("tap", zigame.world.find("CrateA"))
    \\  end
    \\end
;

test "what a player does in the next level is never done to a thing of the one before" {
    for ([_]Turn{ .{ .host = 20, .client = 0 }, .{ .host = 0, .client = 20 } }) |turn| {
        var match = try Match.begin(.{ .players = 2, .crates = 3, .dropper = false, .files = &.{ .{ "scripts/player.lua", tapping }, files[1], files[2] } }, bad_wire);
        defer match.deinit();
        const client = try match.join();
        try client.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .hold });
        match.run(20);
        try expectEqualStrings("tapped", tagOf(match.host, "CrateA"));
        for (0..220) |frame| {
            if (frame == turn.host) try match.host.ops().loadScene(level_path);
            if (frame == turn.client) try client.ops().loadScene(level_path);
            // Another scene lets go of every key.
            if (frame == turn.client.? + 1) try client.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .hold });
            if (frame == 120) try client.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .release });
            match.run(1);
            for (match.host.world.entitiesWith(components.Tag)) |entity| try expectEqualStrings("CrateA", match.host.world.getName(entity).?);
        }
        // Those that were meant for it counted, and no answer is waited for.
        try expectEqualStrings("tapped", tagOf(match.host, "CrateA"));
        try expectEqual(@as(usize, 0), test_match.clientSync(client).actions.under_way.items.len);
        try expect(isSame(match.host, client, .all, &.{"Far"}));
    }
}

fn tagOf(session: *Session, name: []const u8) []const u8 {
    const tag = session.world.getComponent(session.findEntityByName(name).?, components.Tag) orelse return "";
    return tag.slice();
}

/// Each level's own bell rings in every tick, the first level's and the
/// second's.
const ringing = [_][2][]const u8{
    test_match.still_players,
    .{ level_path, second },
    .{ "scripts/bell.lua", "function on_update(self) zigame.cue('first', self) end" },
    .{ "scripts/lift.lua", "function on_update(self) zigame.cue('second', self) end" },
    .{ "cues/first.cue.json", "{ \"effect\": \"prefabs/puff.json\", \"life\": 0.1 }" },
    .{ "cues/second.cue.json", "{ \"effect\": \"prefabs/puff.json\", \"life\": 0.1 }" },
    .{ "prefabs/puff.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Puff\",\"parent\":null,\"components\":{\"Transform\":{}," ++ mesh ++ "}}]}" },
};

test "what happened in the level before is not seen in the next" {
    for ([_]Turn{ .{ .host = 0, .client = 0 }, .{ .host = 0, .client = 20 }, .{ .host = 20, .client = 0 } }) |turn| {
        var match = try Match.begin(.{ .players = 2, .crates = 3, .dropper = false, .files = &ringing, .extra = &.{
            .{ .name = "Bell", .json = "{\"Transform\":{\"position\":[0,2,-4]}," ++ mesh ++ ",\"Script\":{\"path\":\"scripts/bell.lua\"},\"Replicated\":{}}" },
        } }, bad_wire);
        defer match.deinit();
        const client = try match.join();
        try expect(client.cues.played > 30);
        var seen: u64 = 0;
        for (0..150) |frame| {
            if (frame == turn.host) try match.host.ops().loadScene(level_path);
            if (frame == turn.client) try client.ops().loadScene(level_path);
            match.run(1);
            if (frame < turn.client.?) continue;
            while (seen < client.cues.played) : (seen += 1) {
                const one = client.cues.last(client.cues.played - 1 - seen).?;
                try expectEqualStrings("second", one.name.slice());
                try expectEqualStrings("Lift", client.world.getName(one.entity.?).?);
            }
        }
        try expect(seen > 80);
    }
}

/// The two scripts of docs/NETWORKING.md → "The next level", in a game of three
/// whose first level ends after a second.
const followed = [_][2][]const u8{
    .{
        "scripts/rules.lua",
        \\function on_start(self)
        \\  if not zigame.net.is_host() then return end
        \\  local function tell() zigame.net.broadcast("level", zigame.scene.loaded()[1]) end
        \\  tell()
        \\  zigame.every(1, tell)
        \\end
        \\function on_update(self)
        \\  self.age = (self.age or 0) + 1
        \\  if self.age == 60 and zigame.world.find("CrateC") then zigame.scene.load("scenes/two.json") end
        \\end
    },
    .{
        "scripts/player.lua",
        \\function on_start(self)
        \\  if self:get("PlayerSlot").slot ~= zigame.net.local_slot() then return end
        \\  zigame.on("net_message", function(message)
        \\    if message.topic ~= "level" or message.from_slot ~= 1 then return end
        \\    if message.data ~= zigame.scene.loaded()[1] then zigame.scene.load(message.data) end
        \\  end)
        \\end
    },
    .{ "scripts/lift.lua", lift_script },
    .{
        level_path,
        second[0 .. second.len - 2] ++
            ",{\"id\":11,\"name\":\"Rules\",\"parent\":null,\"components\":{\"Script\":{\"path\":\"scripts/rules.lua\"}}}" ++
            ",{\"id\":12,\"name\":\"Three\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[-2,0.4,3]},\"PlayerSlot\":{\"slot\":3}," ++ player ++ "}}]}",
    },
};

test "a game whose host says which level it is in has every player there, those who join later too" {
    var match = try Match.begin(.{ .players = 3, .crates = 3, .dropper = false, .files = &followed, .extra = &.{
        .{ .name = "Rules", .json = "{\"Script\":{\"path\":\"scripts/rules.lua\"}}" },
    } }, bad_wire);
    defer match.deinit();
    const first = try match.join();
    match.run(180);
    try expectEqualStrings(level_path, match.host.scene_path.?);
    try expectEqualStrings(level_path, first.scene_path.?);
    try expect(isSame(match.host, first, .all, &.{"Far"}));
    const later = try match.join();
    match.run(180);
    for ([_]*Session{ first, later }) |client| {
        try expectEqualStrings(level_path, client.scene_path.?);
        try expect(isSame(match.host, client, .all, &.{"Far"}));
        // Told of it every second, and gone there once.
        try expectEqual(@as(u32, 1), test_match.clientSync(client).loads);
    }
}

/// What nobody is told of: a hen whose script lays an egg as it begins, and a
/// nest that hatches three chicks.
const coop = [2]Extra{
    .{ .name = "Hen", .json = "{\"Transform\":{\"position\":[0,1,-4]},\"Script\":{\"path\":\"scripts/hen.lua\"}}" },
    .{ .name = "Nest", .json = "{\"Transform\":{\"position\":[0,1,-5]},\"Spawner\":{\"prefab_path\":\"prefabs/chick.json\",\"burst\":3,\"count\":3}}" },
};

/// A scene file of `things`.
fn sceneOf(comptime things: []const Extra) []const u8 {
    @setEvalBranchQuota(20_000);
    comptime var text: []const u8 = "";
    inline for (things, 0..) |thing, id| {
        const head = std.fmt.comptimePrint("{s}{{\"id\":{d},\"name\":\"", .{ if (id > 0) "," else "", id });
        text = text ++ head ++ thing.name ++ "\",\"parent\":null,\"components\":" ++ thing.json ++ "}";
    }
    return "{\"zigame_scene\":1,\"entities\":[" ++ text ++ "]}";
}

const two_players = [2]Extra{
    .{ .name = "One", .json = "{\"Transform\":{\"position\":[-1,0.4,0]},\"PlayerSlot\":{\"slot\":1}," ++ player ++ "}" },
    .{ .name = "Two", .json = "{\"Transform\":{\"position\":[1,0.4,0]},\"PlayerSlot\":{\"slot\":2},\"Tag\":{\"value\":\"player\"}," ++ player ++ "}" },
};

/// What the second player stands on and what lies there, told of to nobody.
/// Worked once, the plate stays on: there is no ground, and they fall off it.
const found = [2]Extra{
    .{ .name = "Plate", .json = "{\"Transform\":{\"position\":[1,0.4,0]},\"Switch\":{\"size\":[1,1,1],\"toggle\":false}}" },
    .{ .name = "Coin", .json = "{\"Transform\":{\"position\":[1,0.4,0]},\"Collectible\":{\"radius\":1}}" },
};

/// Each player's own script puts up a flag, on that player's machine.
const farm = [_][2][]const u8{
    .{ "scripts/hen.lua", "function on_start() zigame.world.spawn('Egg') end" },
    .{
        "scripts/player.lua",
        \\function on_start(self)
        \\  if self:get("PlayerSlot").slot == zigame.net.local_slot() then zigame.world.spawn("Flag") end
        \\end
        \\function on_update()
        \\  if zigame.world.find("Way out") then zigame.net.leave() end
        \\  if zigame.world.find("Menu") or zigame.world.find("Way out") then zigame.scene.load("scenes/barn.json") end
        \\end
    },
    .{ "prefabs/chick.json", sceneOf(&.{.{ .name = "Chick", .json = "{\"Transform\":{}}" }}) },
    .{ level_path, sceneOf(&(coop ++ found ++ two_players)) },
    .{ "scenes/barn.json", sceneOf(&coop) },
    .{ "scenes/shed.json", sceneOf(&coop) },
    .{ "scenes/field.json", sceneOf(&.{.{ .name = "Straw man", .json = "{\"Transform\":{},\"Health\":{}}" }}) },
};

fn beginFarm(manifest: []const [2][]const u8) !Match {
    return Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .files = &farm, .extra = &coop, .manifest = manifest }, bad_wire);
}

/// How many coops ran on that machine, each once.
fn expectCoops(session: *Session, ran: usize) !void {
    var chicks: usize = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        // Chick, Chick_2, Chick_3 …
        if (std.mem.startsWith(u8, session.world.getName(entity) orelse "", "Chick")) chicks += 1;
    }
    try expectEqual(ran, countOf(session, "Egg"));
    try expectEqual(ran * 3, chicks);
}

test "behaviour host_runs_every_scene: in a scene loaded later a game of 1.0.0 runs what has no Replicated on every machine, as it did, and at the host alone once that is on" {
    for ([_]struct { manifest: []const [2][]const u8, everywhere: bool }{
        .{ .manifest = &.{}, .everywhere = false },
        .{ .manifest = &.{.{ "engine", "\"1.0.0\"" }}, .everywhere = true },
        .{ .manifest = &.{ .{ "engine", "\"1.0.0\"" }, .{ "behaviour", "{\"host_runs_every_scene\":true}" } }, .everywhere = false },
    }) |case| {
        var match = try beginFarm(case.manifest);
        defer match.deinit();
        const client = try match.join();
        // The first scene is the host's to run in every game.
        try expectCoops(match.host, 1);
        try expectCoops(client, 0);

        for ([_]*Session{ match.host, client }) |session| try session.ops().loadScene(level_path);
        match.run(60);
        try expectCoops(match.host, 1);
        try expectCoops(client, if (case.everywhere) 1 else 0);
        // A player's own script runs on that player's machine all the same.
        for ([_]*Session{ match.host, client }) |session| try expectEqual(1, countOf(session, "Flag"));
        // The host's rules saw them both, and in an old game each machine's.
        for ([_]*Session{ match.host, client }, [_]bool{ true, case.everywhere }) |session, sees| {
            if (!sees) continue;
            try expect(session.world.getComponent(session.findEntityByName("Plate").?, components.Switch).?.state);
            try expectEqual(0, countOf(session, "Coin"));
        }

        // Scenes on top of it, two in one go.
        for ([_]*Session{ match.host, client }) |session| {
            for ([_][]const u8{ "scenes/barn.json", "scenes/shed.json" }) |path| try session.ops().loadSceneWith(.{ .path = path, .mode = .additive });
        }
        match.run(60);
        try expectCoops(match.host, 3);
        try expectCoops(client, if (case.everywhere) 3 else 0);
    }
}

test "a player's game runs its own menu's scripts when it leaves the match first, and not while it is in it" {
    for ([_][]const u8{ "Way out", "Menu" }, [_]usize{ 1, 0 }) |wish, ran| {
        var match = try beginFarm(&.{});
        defer match.deinit();
        const client = try match.join();
        _ = try client.world.createNamedEntity(wish);
        match.run(30);
        try expectEqualStrings("scenes/barn.json", client.scene_path.?);
        try expectEqual(ran == 1, client.net_live == null);
        try expectCoops(client, ran);
    }
}

test "what a client put away of a scene that is taken away again is not given to who gets its id" {
    var match = try beginFarm(&.{});
    defer match.deinit();
    const client = try match.join();
    const put_away = &test_match.clientSync(client).actions;
    const before = put_away.shelf.entities.count();
    try client.ops().loadSceneWith(.{ .path = "scenes/field.json", .mode = .additive });
    match.run(2);
    const straw = client.findEntityByName("Straw man").?;
    try expect(put_away.landsOn(client, straw));
    try client.ops().loadSceneWith(.{ .path = "scenes/field.json", .mode = .unload });
    match.run(2);
    try expectEqual(straw, try client.world.createNamedEntity("Smoke"));
    try expect(!put_away.landsOn(client, straw));
    try expectEqual(before, put_away.shelf.entities.count());

    // In one frame, when somebody gets the id at once.
    try client.ops().loadSceneWith(.{ .path = "scenes/field.json", .mode = .additive });
    match.run(2);
    const again = client.findEntityByName("Straw man").?;
    try expect(put_away.landsOn(client, again));
    try client.ops().loadSceneWith(.{ .path = "scenes/field.json", .mode = .unload });
    try expectEqual(again, try client.world.createNamedEntity("Mist"));
    try expect(!put_away.landsOn(client, again));
    match.run(2);
    try expect(!put_away.landsOn(client, again));
    try expectEqual(before, put_away.shelf.entities.count());
}

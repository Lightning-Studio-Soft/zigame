//! **A refused action leaves nothing on its player's screen**
//! (docs/NETWORKING.md → "Predicted actions"), whatever has happened since the
//! key went down: ids that are somebody else's by then, things it broke, a
//! second action that built on it. A round trip of 200 ms, and a host that says
//! no to every action whose name ends in `_no`.
const std = @import("std");
const action_ops = @import("../ops/action_ops.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const InputFrame = @import("input_frame.zig").InputFrame;
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const sim_harness = @import("sim_harness.zig");
const test_match = @import("test_match.zig");
const test_project = @import("state_sync_test_project.zig");

const Extra = test_project.Extra;
const Session = ops_mod.Session;
const has = test_match.has;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const script_head =
    \\function on_start(self)
    \\  self.slot, self.on = self:get("PlayerSlot").slot, false
    \\  local function handle(name, work)
    \\    zigame.net.on_action(name, work)
    \\    zigame.net.on_action(name .. "_no", function(action)
    \\      if not action.predicted then return false, "the host says no" end
    \\      return work(action)
    \\    end)
    \\  end
    \\
;
const script_tail =
    \\
    \\end
    \\-- What the test asks for ("mark Old"), started as a key would.
    \\function on_update(self)
    \\  if self.slot ~= 2 then return end
    \\  zigame.vars.set("on", self.on and 1 or 0)
    \\  local name, target = zigame.vars.get("wanted"):match("^(%S+) ?(.*)$")
    \\  if not name then return end
    \\  zigame.vars.set("wanted", "")
    \\  local number, why = zigame.net.act(name, zigame.world.find(target))
    \\  zigame.vars.set("answer", number and "started" or why)
    \\end
;

/// A player's script whose `actions` say, with `handle(name, work)`, what each
/// of them does. Every one is there twice: one the host does too, and one it
/// says no to after the player's machine has shown it.
pub fn playerScript(comptime actions: []const u8) []const u8 {
    return script_head ++ actions ++ script_tail;
}

const script = playerScript(
    \\  handle("spark", function() zigame.world.spawn_prefab("prefabs/Spark.json", { x = 1, y = 5, z = 0 }) end)
    \\  handle("flag", function() zigame.world.spawn_prefab("prefabs/Flag.json", { x = 2, y = 5, z = 0 }) end)
    \\  handle("banner", function() zigame.world.spawn_prefab("prefabs/Banner.json", { x = 2, y = 5, z = 0 }) end)
    \\  handle("mark", function(action)
    \\    action.target:add("Tag", { value = "marked" })
    \\    action.target:set("Health", { current = 10 })
    \\  end)
    \\  handle("smash", function()
    \\    zigame.world.destroy(zigame.world.find("Crate"))
    \\    local debris = zigame.world.spawn("Debris")
    \\    debris:add("Transform", { position = { x = 4, y = 1, z = 0 } })
    \\    debris:add("Replicated", {})
    \\  end)
    \\  handle("rob", function()
    \\    local vase = zigame.world.find("Vase")
    \\    vase:set("Health", { current = 1 })
    \\    vase:set("Collectible", { amount = 777 })
    \\    vase:set("MeshRenderer", { material = "gold" })
    \\    zigame.world.destroy(vase)
    \\  end)
    \\  handle("switch", function()
    \\    self.on = not self.on
    \\    local lamp = zigame.world.find("Lamp")
    \\    lamp:set("Tag", { value = lamp:get("Tag").value == "off" and "on" or "off" })
    \\  end)
    \\  handle("ram", function(action)
    \\    if not zigame.physics.break_now(action.target) then return false, "it does not break" end
    \\  end)
    \\  local function fell(count)
    \\    local walls = zigame.world.find_with("Breakable")
    \\    table.sort(walls, function(a, b) return a:get("Transform").position.z < b:get("Transform").position.z end)
    \\    local last
    \\    for _, wall in ipairs(walls) do
    \\      -- Nil for a broken one: the blow falls on the next.
    \\      if count > 0 and zigame.physics.break_now(wall) then count, last = count - 1, wall end
    \\    end
    \\    return last
    \\  end
    \\  handle("blow", function() fell(1) end)
    \\  handle("blast", function() fell(2) end)
    \\  handle("loot", function() zigame.world.spawn_prefab("prefabs/Loot.json", fell(1):get("Transform").position) end)
    \\  handle("shout", function() zigame.emit("shouted") end)
    \\  handle("pay", function() zigame.vars.add("mana", -10) end)
    \\  handle("flash", function() zigame.world.spawn_prefab("prefabs/Flash.json", { x = 2, y = 5, z = 0 }) end)
    \\  handle("cast", function()
    \\    zigame.effects.play("smoke", { 2, 1, 0 })
    \\    zigame.world.spawn_prefab("prefabs/Torch.json", { x = 2, y = 5, z = 0 })
    \\  end)
);

/// Each machine's own: nobody is told of it. The last five are counted in
/// `made_here_tests.zig`.
const board = Extra{ .name = "Board", .json =
    \\{"Variables":{"vars":[{"name":"on","number":0},{"name":"wanted","kind":"text","text":""},{"name":"answer","kind":"text","text":""},
    \\  {"name":"mana","number":100},{"name":"paid","number":0},{"name":"shouts","number":0},{"name":"echoes","number":0},
    \\  {"name":"hums","number":0},{"name":"rubble","number":0},{"name":"waves","number":0},{"name":"steps","number":0},{"name":"coins","number":0}]},
    \\ "Timer":{"running":false,"reactions":[{"on":"variable","event":"mana","do":"add_to_variable","target":"paid","value":"1"}]}}
};

pub fn prefab(comptime name: []const u8, comptime parts: []const u8) [2][]const u8 {
    return .{ "prefabs/" ++ name ++ ".json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"" ++ name ++ "\",\"parent\":null,\"components\":{\"Transform\":{}," ++ parts ++ "}}]}" };
}

const files = [_][2][]const u8{
    .{ "scripts/player.lua", script },
    prefab("Spark", "\"Lifetime\":{\"seconds\":0.05}"),
    prefab("Flag", "\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{}"),
    prefab("Banner", "\"MeshRenderer\":{\"mesh\":\"cube\"}"),
    prefab("Flash", "\"Effect\":{\"effect\":\"flash\"},\"Replicated\":{\"fields\":\"Effect.playing\"}"),
    prefab("Torch", "\"Effect\":{\"effect\":\"fire\"}"),
    // Over before the host's word of it can be here.
    .{ "effects/flash.effect.json", "{\"length\": 0.05, \"emitters\": [{\"name\": \"bits\", \"burst\": 6, \"life\": 0.05}]}" },
    prefab("Loot", "\"MeshRenderer\":{\"mesh\":\"cube\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.1,0.1,0.1]},\"Replicated\":{}"),
};

/// A host and one client, whose player starts what a test asks for. `more`
/// files take the place of those of the same name.
pub const Stage = struct {
    match: test_match.Match,
    client: *Session,

    pub fn begin(extras: []const Extra, more: []const [2][]const u8) !Stage {
        const all = try std.mem.concat(allocator, [2][]const u8, &.{ &files, more });
        defer allocator.free(all);
        const things = try std.mem.concat(allocator, Extra, &.{ &.{board}, extras });
        defer allocator.free(things);
        var match = try test_match.Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .extra = things, .files = all }, .{ .latency_ms = 100, .jitter_ms = 0, .loss_percent = 0 });
        errdefer match.deinit();
        const client = try match.join();
        return .{ .match = match, .client = client };
    }

    pub fn deinit(self: *Stage) void {
        self.match.deinit();
    }

    /// The client's player starts it, in the frame that follows.
    pub fn act(self: *Stage, wanted: []const u8) !void {
        const world = &self.client.world;
        _ = components.variables_mod.setText(world, "wanted", wanted) orelse return error.TestUnexpectedResult;
        self.match.run(1);
        const own = self.client.findEntityByName("Board") orelse return error.AnotherScene;
        try expectEqualStrings("started", world.getComponent(own, components.Variables).?.get("answer").?.getText());
        _ = components.variables_mod.setText(world, "answer", "");
    }

    /// Frames until the host has answered every action so far.
    pub fn settle(self: *Stage) !void {
        const stats = &self.client.actions.stats;
        for (0..60) |_| {
            if (stats.confirmed + stats.refused == stats.started) break;
            self.match.run(1);
        } else return error.NoAnswer;
        self.match.run(45);
    }

    pub fn refused(self: *const Stage) u64 {
        return self.client.actions.stats.refused;
    }
};

pub fn count(session: *Session, name: []const u8) usize {
    var found: usize = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        found += @intFromBool(std.mem.eql(u8, session.world.getName(entity) orelse "", name));
    }
    return found;
}

fn tagOf(session: *Session, name: []const u8) []const u8 {
    const tag = session.world.getComponent(session.findEntityByName(name) orelse return "", components.Tag) orelse return "none";
    return tag.slice();
}

/// A component of a client's, in its world or on the shelf with the host's half.
pub fn hostHalf(client: *Session, name: []const u8, comptime Component: type, meta_name: []const u8) !Component {
    const entity = client.findEntityByName(name) orelse return error.NotThere;
    if (client.world.getComponent(entity, Component)) |found| return found.*;
    const shelved = test_match.clientSync(client).actions.shelf.get(&client.world, entity, client.registry.getMetaByName(meta_name).?) orelse return error.NotThere;
    return std.mem.bytesToValue(Component, shelved[0..@sizeOf(Component)]);
}

test "what a refused action made goes, and whoever has its id by then stays" {
    var stage = try Stage.begin(&.{}, &.{});
    defer stage.deinit();
    // One the host sends, and one each machine has for itself.
    for ([_][2][]const u8{ .{ "flag", "Flag" }, .{ "banner", "Banner" } }, 1..) |next, answers| {
        try stage.act("spark_no");
        const spark = stage.client.findEntityByName("Spark").?;
        stage.match.run(6);
        try expect(!has(stage.client, "Spark"));
        try stage.act(next[0]);
        try expectEqual(spark, stage.client.findEntityByName(next[1]).?);
        try expectEqual(@as(u64, answers - 1), stage.refused());
        try stage.settle();
        try expectEqual(@as(u64, answers), stage.refused());
        try expectEqual(@as(usize, 1), count(stage.client, next[1]));
        try expectEqual(@as(usize, 1), count(stage.match.host, next[1]));
    }
}

test "a flash an action makes is seen once by its player, however soon it is over, and once by the host" {
    var stage = try Stage.begin(&.{}, &.{});
    defer stage.deinit();
    for (1..4) |shots| {
        try stage.act("flash");
        try stage.settle();
        try expectEqual(@as(u64, shots), stage.client.effects.unscripted_starts);
        try expectEqual(@as(u64, shots), stage.match.host.effects.unscripted_starts);
    }
    try expectEqual(@as(u64, 0), stage.refused());
}

test "what burns for a refused action, played by its script or on what it made, is gone in the next picture" {
    var stage = try Stage.begin(&.{}, &.{});
    defer stage.deinit();
    try stage.act("cast_no");
    stage.match.run(3);
    try expectEqual(@as(u32, 2), stage.client.effects.count());
    for (0..60) |_| {
        if (stage.refused() == 1) break;
        stage.match.run(1);
    } else return error.NoAnswer;
    try expectEqual(@as(u32, 0), stage.client.effects.count());
    try expectEqual(@as(u32, 0), stage.match.host.effects.count());
    // The host does it too: it burns on.
    try stage.act("cast");
    try stage.settle();
    try expectEqual(@as(u32, 2), stage.client.effects.count());
    try expectEqual(@as(u32, 2), stage.match.host.effects.count());
}

test "an action is about the one its player saw, here and on the host, and never about the next on its id" {
    var stage = try Stage.begin(&.{.{ .name = "Old", .json = "{\"Transform\":{\"position\":[0,5,0]},\"Health\":{\"current\":50,\"max\":100},\"Replicated\":{}}" }}, &.{});
    defer stage.deinit();
    const host = stage.match.host;
    const gone = host.findEntityByName("Old").?;
    host.world.destroyEntity(gone);
    const fresh = try stage.match.make("Fresh", .{ 0, 5, 3 }, .{});
    try expectEqual(gone, fresh);
    var tag = components.Tag{};
    tag.set("fresh");
    try host.world.setComponent(fresh, components.Tag, tag);
    try host.world.setComponent(fresh, components.Health, .{ .current = 100, .max = 100 });
    stage.match.run(8);

    // Its player still sees the old one.
    const old = stage.client.findEntityByName("Old").?;
    try stage.act("mark Old");
    for (0..30) |_| {
        if (has(stage.client, "Fresh")) break;
        stage.match.run(1);
    }
    try expectEqual(old, stage.client.findEntityByName("Fresh").?);
    try expectEqual(@as(u64, 0), stage.refused());
    try stage.settle();
    try expectEqual(@as(u64, 1), stage.refused());
    const told = &stage.client.actions.recent[@intCast((stage.client.actions.logged - 1) % action_ops.log_len)];
    try expectEqualStrings("its target is gone", told.reason.slice());
    try expectEqualStrings("fresh", tagOf(host, "Fresh"));
    try expectEqual(@as(f32, 100), host.world.getComponent(fresh, components.Health).?.current);
    try expectEqualStrings("fresh", tagOf(stage.client, "Fresh"));
    try expectEqual(@as(f32, 100), (try hostHalf(stage.client, "Fresh", components.Health, "Health")).current);
}

const orange_crate = Extra{ .name = "Crate", .json = "{\"Transform\":{\"position\":[4,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Replicated\":{}}" };

test "what an action broke and what it made in its place are two things: refused, the first is back; done, the second stays" {
    var stage = try Stage.begin(&.{orange_crate}, &.{});
    defer stage.deinit();
    const crate = stage.client.findEntityByName("Crate").?;
    try stage.act("smash_no");
    try expect(!has(stage.client, "Crate") and has(stage.client, "Debris"));
    try expect(stage.client.findEntityByName("Debris").? != crate);
    try stage.settle();
    try expectEqual(@as(u64, 1), stage.refused());
    try expect(has(stage.client, "Crate") and !has(stage.client, "Debris"));
    try expectEqualStrings("cube", stage.client.world.getComponent(stage.client.findEntityByName("Crate").?, components.MeshRenderer).?.getMesh());

    try stage.act("smash");
    try stage.settle();
    for ([_]*Session{ stage.match.host, stage.client }) |session| {
        try expect(!has(session, "Crate"));
        try expectEqual(@as(usize, 1), count(session, "Debris"));
    }
}

test "what an action broke and what it made stay so though the host's word of them is lost on the way" {
    var stage = try Stage.begin(&.{orange_crate}, &.{});
    defer stage.deinit();
    const wire = &stage.match.network.conditions;
    wire.latency_ms = 300;
    // Until each end knows how far away the other is.
    stage.match.run(150);
    try stage.act("smash");
    stage.match.run(15);
    // The host hears of it in these frames, and what it says of the two goes
    // again only after one and a half round trips. Its snapshots go on.
    wire.loss_percent = 100;
    stage.match.run(10);
    wire.loss_percent = 0;
    try expect(!has(stage.match.host, "Crate"));
    for (0..150) |_| {
        stage.match.run(1);
        try expect(!has(stage.client, "Crate") and has(stage.client, "Debris"));
    }
    for ([_]*Session{ stage.match.host, stage.client }) |session| try expectEqual(@as(usize, 1), count(session, "Debris"));
}

test "what an action wrote on a thing that is sent once a second stays until the host's word on it is drawn" {
    var stage = try Stage.begin(&.{.{ .name = "Statue", .json = "{\"Transform\":{\"position\":[0,1,-6]},\"Health\":{\"current\":50,\"max\":50},\"Replicated\":{\"fields\":\"Transform.position, Health.current\",\"rate\":1}}" }}, &.{});
    defer stage.deinit();
    try stage.act("mark Statue");
    for (0..240) |_| {
        try expectEqual(@as(f32, 10), (try hostHalf(stage.client, "Statue", components.Health, "Health")).current);
        stage.match.run(1);
    }
    try expectEqual(@as(f32, 10), stage.match.host.world.getComponent(stage.match.host.findEntityByName("Statue").?, components.Health).?.current);
}

test "what an action changed and then destroyed comes back as it was before the action" {
    var stage = try Stage.begin(&.{.{ .name = "Vase", .json = "{\"Transform\":{\"position\":[0,0.4,-6]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Health\":{\"current\":50,\"max\":50},\"Collectible\":{\"radius\":0.1,\"amount\":5},\"Replicated\":{}}" }}, &.{});
    defer stage.deinit();
    try stage.act("rob_no");
    try expect(!has(stage.client, "Vase"));
    try stage.settle();
    try expectEqual(@as(f32, 50), (try hostHalf(stage.client, "Vase", components.Health, "Health")).current);
    try expectEqual(@as(f32, 5), (try hostHalf(stage.client, "Vase", components.Collectible, "Collectible")).amount);
    const look = try hostHalf(stage.client, "Vase", components.MeshRenderer, "MeshRenderer");
    try expectEqualStrings("orange", std.mem.sliceTo(&look.material, 0));
}

test "two refused, one built on the other: a lamp and a script's own flag are as they were before both" {
    var stage = try Stage.begin(&.{
        .{ .name = "Lamp", .json = "{\"Transform\":{},\"Tag\":{\"value\":\"off\"},\"Replicated\":{}}" },
    }, &.{});
    defer stage.deinit();
    for (1..4) |presses| {
        for (0..presses) |_| {
            try stage.act("switch_no");
            stage.match.run(3);
        }
        try expectEqualStrings(if (presses % 2 == 1) "on" else "off", tagOf(stage.client, "Lamp"));
        try stage.settle();
        try expectEqualStrings("off", tagOf(stage.client, "Lamp"));
        try expectEqual(@as(f64, 0), components.variables_mod.getNumber(&stage.client.world, "on").?);
    }
    try expectEqual(@as(u64, 6), stage.refused());
}

test "what the rows make of an event an action emitted is the action's too, and what follows from that" {
    var stage = try Stage.begin(&.{}, &.{});
    defer stage.deinit();
    for ([_]*Session{ stage.client, stage.match.host }) |machine| {
        var voice = components.Timer{ .running = false, .reaction_count = 3 };
        voice.reactions[0..3].* = .{ answer("shouted", .add_to_variable, "shouts"), answer("shouted", .emit_event, "echo"), answer("echo", .add_to_variable, "echoes") };
        try machine.world.setComponent(machine.findEntityByName("Two").?, components.Timer, voice);
    }
    try expectAnswered(&stage, "shout", &.{ "shouts", "echoes" });
}

test "what a row makes of a number an action wrote is the action's too" {
    var stage = try Stage.begin(&.{}, &.{});
    defer stage.deinit();
    try expectAnswered(&stage, "pay", &.{"paid"});
}

/// `counts` are one more on the player's screen when it has started `action`,
/// as before once the host has refused it, and one more on both machines
/// once it was done.
fn expectAnswered(stage: *Stage, comptime action: []const u8, counts: []const []const u8) !void {
    for ([_][]const u8{ action ++ "_no", action }, [_]f64{ 0, 1 }) |wanted, stays| {
        try stage.act(wanted);
        stage.match.run(3);
        for (counts) |name| try expectEqual(@as(f64, 1), components.variables_mod.getNumber(&stage.client.world, name).?);
        try stage.settle();
        for ([_]*Session{ stage.client, stage.match.host }) |machine| {
            for (counts) |name| try expectEqual(stays, components.variables_mod.getNumber(&machine.world, name).?);
        }
    }
    try expectEqual(@as(u64, 1), stage.refused());
}

/// A row that answers a script's `event`: `do` it to `target`, by 1.
fn answer(event: []const u8, do: components.ReactionAction, target: []const u8) components.Reaction {
    var row = components.Reaction{ .on = .custom, .do = do, .value_len = 1 };
    @memcpy(row.event[0..event.len], event);
    row.event_len = @intCast(event.len);
    @memcpy(row.target[0..target.len], target);
    row.target_len = @intCast(target.len);
    row.value[0] = '1';
    return row;
}

test "another scene and the end of the game are the host's to ask for: a prediction's rows ask for neither" {
    var stage = try Stage.begin(&.{}, &.{.{ "scenes/next.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Elsewhere\",\"parent\":null,\"components\":{\"Transform\":{}}}]}" }});
    defer stage.deinit();
    const client, const host = .{ stage.client, stage.match.host };
    // The scene last: nobody in the next one shouts.
    for ([_]components.ReactionAction{ .quit_game, .load_scene }, [_][]const u8{ "", "scenes/next.json" }) |ask, target| {
        for ([_]*Session{ client, host }) |machine| {
            var voice = components.Timer{ .running = false, .reaction_count = 1 };
            voice.reactions[0] = answer("shouted", ask, target);
            voice.reactions[0].value_len = 0;
            try machine.world.setComponent(machine.findEntityByName("Two").?, components.Timer, voice);
        }
        for ([_][]const u8{ "shout_no", "shout" }, [_]bool{ false, true }) |wanted, allowed| {
            try stage.act(wanted);
            stage.match.run(3); // The host has not heard of it yet.
            try expect(has(client, "Board") and !client.quit_requested);
            try stage.settle();
            try expect(!client.quit_requested);
            try expectEqual(allowed, if (ask == .quit_game) host.quit_requested else has(host, "Elsewhere"));
        }
    }
}

fn wallAt(comptime z: []const u8) Extra {
    return wallOf("assets/wall.glb", z);
}

fn wallOf(comptime pieces: []const u8, comptime z: []const u8) Extra {
    return .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[0,1," ++ z ++ "]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.15,1,1]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"},\"Breakable\":{\"pieces\":\"" ++ pieces ++ "\",\"threshold\":20,\"despawn_after\":0},\"Replicated\":{\"fields\":\"Transform.position, MeshRenderer.mesh\",\"velocity\":false}}" };
}

const whole_wall = "look gold, body true, collider true, broken false, 0 pieces";
const broken_wall = "look none, body false, collider false, broken true, 6 pieces";

/// What a machine has of the wall at `z`, and how many pieces lie by it.
fn expectWall(session: *Session, z: f32, expected: []const u8) !void {
    const world = &session.world;
    var pieces: usize = 0;
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        const look = world.getComponent(entity, components.MeshRenderer).?;
        const transform = world.getComponent(entity, components.Transform) orelse continue;
        pieces += @intFromBool(std.mem.startsWith(u8, look.getMesh(), "assets/wall.glb#") and @abs(transform.position[2] - z) < 1.5);
    }
    for (world.entitiesWith(components.Breakable)) |wall| {
        if (@abs(world.getComponent(wall, components.Transform).?.position[2] - z) > 0.01) continue;
        var buffer: [96]u8 = undefined;
        return expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "look {s}, body {}, collider {}, broken {}, {d} pieces", .{
            if (world.getComponent(wall, components.MeshRenderer)) |renderer| renderer.getMaterial() else "none",
            world.getComponent(wall, components.RigidBody) != null,
            world.getComponent(wall, components.Collider) != null,
            world.getComponent(wall, components.Breakable).?.broken,
            pieces,
        }));
    }
    return error.NoWall;
}

test "a wall a refused action had broken stands again, and breaks when the host breaks it" {
    const glb = try fixtures.fracturedBoxGlb(allocator, .{ 0.15, 1, 1 }, 6, 7);
    defer allocator.free(glb);
    var stage = try Stage.begin(&.{wallAt("6")}, &.{.{ "assets/wall.glb", glb }});
    defer stage.deinit();
    try expectWall(stage.client, 6, whole_wall);
    try stage.act("ram_no Wall");
    try expectWall(stage.client, 6, broken_wall);
    try stage.settle();
    try expectWall(stage.client, 6, whole_wall);

    try stage.act("ram Wall");
    try stage.settle();
    try expectWall(stage.match.host, 6, broken_wall);
    try expectWall(stage.client, 6, broken_wall);
}

test "a wall that broke on its player's machine alone stands again: at the host the blow fell on the one before" {
    const glb = try fixtures.fracturedBoxGlb(allocator, .{ 0.15, 1, 1 }, 6, 7);
    defer allocator.free(glb);
    var stage = try Stage.begin(&.{ wallAt("6"), wallAt("9"), wallAt("12") }, &.{.{ "assets/wall.glb", glb }});
    defer stage.deinit();
    // The second goes before this machine knows of the host's no to the first.
    try stage.act("blow_no");
    stage.match.run(5);
    try stage.act("blast");
    for ([_]f32{ 6, 9, 12 }) |z| try expectWall(stage.client, z, broken_wall);
    try stage.settle();
    stage.match.run(30);
    try expectEqual(@as(u64, 1), stage.refused());
    for ([_]*Session{ stage.match.host, stage.client }) |session| {
        for ([_]f32{ 6, 9 }) |z| try expectWall(session, z, broken_wall);
        try expectWall(session, 12, whole_wall);
    }
    // And it breaks like any other.
    try stage.act("blow");
    try stage.settle();
    for ([_]*Session{ stage.match.host, stage.client }) |session| try expectWall(session, 12, broken_wall);
}

test "what lies where a wall without pieces broke is no piece of it, and stays when the wall stands again" {
    var stage = try Stage.begin(&.{ wallOf("", "6"), wallOf("", "9") }, &.{});
    defer stage.deinit();
    // The second goes here, and at the host the first.
    try stage.act("loot_no");
    stage.match.run(5);
    try stage.act("loot");
    try stage.settle();
    stage.match.run(30);
    try expectEqual(@as(u64, 1), stage.refused());
    for ([_]*Session{ stage.match.host, stage.client }) |session| {
        try expectWall(session, 6, "look none, body false, collider false, broken true, 0 pieces");
        try expectWall(session, 9, whole_wall);
        var there: usize = 0;
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| {
            // Loot, or Loot_2: here one more lay there when it was made.
            if (!std.mem.startsWith(u8, session.world.getName(entity) orelse "", "Loot")) continue;
            there += 1;
            try std.testing.expectApproxEqAbs(@as(f32, 6), session.world.getComponent(entity, components.Transform).?.position[2], 0.01);
        }
        try expectEqual(@as(usize, 1), there);
    }
}

/// A lamp to put out, with its light and what it says of itself.
const lamplighter = playerScript(
    \\  handle("snuff", function(action)
    \\    action.target:remove("Light")
    \\    action.target:set("MeshRenderer", { material = "gray" })
    \\    action.target:set("Health", { current = action.target:get("Health").current - 10 })
    \\  end)
    \\  handle("kindle", function(action) action.target:add("Light", { kind = "point", intensity = 3 }) end)
);
const lantern = Extra{ .name = "Lantern", .json = "{\"Transform\":{\"position\":[0,1,-4]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"},\"Light\":{\"kind\":\"point\",\"intensity\":2},\"Health\":{\"current\":50,\"max\":50},\"Replicated\":{\"fields\":\"Transform,Light\"}}" };

test "what a confirmed action did stays, though the next one puts back what it had taken off" {
    var stage = try Stage.begin(&.{lantern}, &.{.{ "scripts/player.lua", lamplighter }});
    defer stage.deinit();
    try stage.act("snuff Lantern");
    stage.match.run(10);
    try stage.act("kindle Lantern");
    try stage.settle();
    stage.match.run(60);
    try expectEqual(@as(u64, 0), stage.refused());
    for ([_]*Session{ stage.match.host, stage.client }) |session| {
        const lamp = session.findEntityByName("Lantern").?;
        try expect(session.world.hasComponent(lamp, components.LightComponent));
        // Neither is sent: only the action itself did it here.
        try expectEqualStrings("gray", session.world.getComponent(lamp, components.MeshRenderer).?.getMaterial());
        const health = if (session == stage.client) try hostHalf(session, "Lantern", components.Health, "Health") else session.world.getComponent(lamp, components.Health).?.*;
        try expectEqual(@as(f32, 40), health.current);
    }
}

// ─── Made here, and moved by itself ─────────────────────────────────────────

fn moverOf(comptime name: []const u8, comptime mover: []const u8) [2][]const u8 {
    return prefab(name, "\"MeshRenderer\":{\"mesh\":\"cube\"},\"Mover\":{" ++ mover ++ "},\"Replicated\":{}");
}

test "what an action makes and a Mover moves goes on when the host's word of it comes, however quick it is" {
    const names = [_][]const u8{ "Raft", "Disc", "Gem" };
    var stage = try Stage.begin(&.{}, &.{
        .{
            "scripts/player.lua",
            playerScript(
                \\  handle("launch", function()
                \\    zigame.world.spawn_prefab("prefabs/Raft.json", { x = 0, y = 2, z = 5 })
                \\    zigame.world.spawn_prefab("prefabs/Disc.json", { x = 0, y = 3, z = 5 })
                \\    zigame.world.spawn_prefab("prefabs/Gem.json", { x = 2, y = 2, z = 5 })
                \\  end)
            ),
        },
        moverOf("Raft", "\"mode\":\"waypoints\",\"speed\":3,\"loop\":\"once\",\"points\":[{\"position\":[900,2,5]}]"),
        moverOf("Disc", "\"mode\":\"waypoints\",\"speed\":20,\"loop\":\"once\",\"points\":[{\"position\":[900,3,5]}]"),
        moverOf("Gem", "\"mode\":\"rotate\",\"axis\":[0,1,0],\"degrees_per_second\":90"),
    });
    defer stage.deinit();
    try stage.act("launch");
    // The host's word comes after some 16 frames.
    var before: [names.len]?components.Transform = @splat(null);
    var still: [names.len]usize = @splat(0);
    var wrong: usize = 0;
    for (0..90) |frame| {
        stage.match.run(1);
        for (names, &before, &still) |name, *last, *count_here| {
            const now = stage.client.world.getComponent(stage.client.findEntityByName(name) orelse continue, components.Transform).?.*;
            defer last.* = now;
            const was = last.* orelse continue;
            const goes = math.length3(now.position - was.position)[0] > 0.001 or @abs(@reduce(.Add, now.rotation * was.rotation)) < 0.99999;
            count_here.* = if (goes) 0 else count_here.* + 1;
            if (count_here.* != 3) continue;
            std.debug.print("  {s} stands still on its player's screen, {d} frames after it was made\n", .{ name, frame });
            wrong += 1;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
    try expectEqual(@as(u64, 0), stage.refused());
    for (before) |last| try expect(last != null);
}

// ─── By their own keys ──────────────────────────────────────────────────────

/// What the second player holds down, and when.
const Keys = struct {
    presses: []const struct { key: []const u8, from: u64, until: u64 },
    /// Times the coin went from their screen, and how often nobody had answered
    /// their machine yet when it did.
    went: u32 = 0,
    before_the_answer: u32 = 0,
    there: bool = false,

    fn drive(ctx: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const self: *Keys = @ptrCast(@alignCast(ctx));
        var frame = InputFrame{};
        if (slot != 2) return frame;
        for (self.presses) |press| {
            if (tick < press.from or tick >= press.until) continue;
            frame.buttons |= @as(u64, 1) << (InputFrame.buttonIndex(&session.input_map, press.key) orelse continue);
        }
        return frame;
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *@import("driver.zig").Driver) void {
        const self: *Keys = @ptrCast(@alignCast(ctx));
        if (slot != 2) return;
        const there = has(session, "Coin");
        defer self.there = there;
        if (there or !self.there) return;
        const stats = &session.actions.stats;
        self.went += 1;
        self.before_the_answer += @intFromBool(stats.started > stats.confirmed + stats.refused);
    }

    fn play(self: *Keys, ticks: u64, extra: []const Extra, more: []const [2][]const u8) !sim_harness.Report {
        var project = try test_project.createWith(.{ .players = 2, .crates = 0, .dropper = false, .extra = extra, .files = more });
        defer project.deinit();
        return sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .state_sync,
            .peers = 2,
            .ticks = ticks,
            .conditions = .{ .latency_ms = 150, .jitter_ms = 0, .loss_percent = 0 },
            .seed = 5,
            .drive = .{ .ctx = self, .call = drive },
            .watch = .{ .ctx = self, .call = watch },
        });
    }
};

test "fur the client's own machine cut is whole again once the host has refused, but for a cut that it allowed" {
    const cutter = playerScript(
        \\  local function cut(action, side)
        \\    local x, y, z = action.target:position()
        \\    local hit = assert(zigame.fur.raycast(action.target, {x, y, z + 3 * side}, {0, 0, -side}))
        \\    assert(zigame.fur.cut(action.target, hit, {radius = 0.2, guard = 0.01}).changed > 0)
        \\  end
        \\  handle("front", function(action) cut(action, 1) end)
        \\  handle("back", function(action) cut(action, -1) end)
    );
    const mat = Extra{ .name = "Mat", .json = "{\"Transform\":{\"position\":[0,5,0]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Fur\":{}}" };
    var stage = try Stage.begin(&.{mat}, &.{.{ "scripts/player.lua", cutter }});
    defer stage.deinit();
    const furOf = struct {
        fn furOf(session: *Session) u64 {
            const patch = session.world.fur_edits.by_entity.getPtr(session.findEntityByName("Mat").?) orelse return 0;
            return patch.digest();
        }
    }.furOf;
    try stage.act("front_no Mat");
    try expect(furOf(stage.client) != 0);
    try stage.settle();
    try expectEqual(1, stage.refused());
    try expectEqual(0, furOf(stage.client));

    try stage.act("front_no Mat");
    try stage.act("back Mat");
    try stage.settle();
    try expectEqual(2, stage.refused());
    try expect(furOf(stage.match.host) != 0);
    try expectEqual(furOf(stage.match.host), furOf(stage.client));
}

test "a coin the host refused once is taken at once the next time" {
    // The host lifts it out of reach as they come, which their screen shows
    // half a second later, and puts it back.
    const lifted =
        \\function on_start(self)
        \\  zigame.after(1.1, function() self:set_position(1.8, 4, 0) end)
        \\  zigame.after(5, function() self:set_position(1.8, 0.4, 0) end)
        \\end
    ;
    const walker =
        \\function on_start(self)
        \\  self.slot = self:get("PlayerSlot").slot
        \\  self:add("Tag", { value = "player" })
        \\end
        \\function on_update(self)
        \\  local keys = zigame.input.player(self.slot)
        \\  local way = (keys.action("right") and 1 or 0) - (keys.action("left") and 1 or 0)
        \\  local now = zigame.physics.get_velocity(self.id)
        \\  if now then zigame.physics.set_velocity(self.id, { x = way * 3, y = now.y, z = 0 }) end
        \\end
    ;
    // Over it, back, and over it again once it is there.
    var keys = Keys{ .presses = &.{ .{ .key = "right", .from = 60, .until = 120 }, .{ .key = "left", .from = 150, .until = 210 }, .{ .key = "right", .from = 400, .until = 470 } } };
    var report = try keys.play(600, &.{
        .{ .name = "Coin", .json = "{\"Transform\":{\"position\":[1.8,0.4,0]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Collectible\":{\"radius\":0.6},\"Script\":{\"path\":\"scripts/lifted.lua\"},\"Replicated\":{}}" },
    }, &.{ .{ "scripts/player.lua", walker }, .{ "scripts/lifted.lua", lifted } });
    defer report.deinit(allocator);
    const client = &report.peers[1];
    try expectEqual([3]u64{ 2, 1, 1 }, [3]u64{ client.actions_started, client.actions_refused, client.actions_confirmed });
    try expectEqual([2]u32{ 2, 2 }, [2]u32{ keys.went, keys.before_the_answer });
}

test "a scene that changes while an action waits for its answer leaves none open, and the match is reported" {
    const traveller =
        \\function on_start(self)
        \\  self.slot = self:get("PlayerSlot").slot
        \\  zigame.net.on_action("wave", function(action)
        \\    if not action.predicted then return false, "the host says no" end
        \\  end)
        \\end
        \\function on_update(self)
        \\  local keys = zigame.input.player(self.slot)
        \\  if keys.pressed("left") then zigame.net.act("wave") end
        \\  if keys.pressed("right") then zigame.scene.load("scenes/two.json") end
        \\end
    ;
    var keys = Keys{ .presses = &.{ .{ .key = "left", .from = 132, .until = 133 }, .{ .key = "right", .from = 135, .until = 136 } } };
    var report = try keys.play(240, &.{}, &.{
        .{ "scripts/player.lua", traveller },
        .{ "scenes/two.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Ground\",\"parent\":null,\"components\":{\"Transform\":{},\"Replicated\":{}}}]}" },
    });
    defer report.deinit(allocator);
    const client = &report.peers[1];
    // The answer is about the scene before: this one started nothing, and has none.
    try expectEqual([4]u64{ 0, 0, 0, 0 }, [4]u64{ client.actions_started, client.actions_confirmed, client.actions_refused, client.actions_open });
}

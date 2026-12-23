//! **Who runs what an action made, changed and took away**, on its player's own
//! machine (docs/NETWORKING.md → "Predicted actions"): the host's things stay
//! the host's, the player's stay theirs, and what nobody is told of is each
//! machine's own. The stage is `refused_tests.zig`'s: a round trip of 200 ms,
//! and a host that says no to every action whose name ends in `_no`.
const std = @import("std");
const client_mod = @import("state_sync_client.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");
const refused_tests = @import("refused_tests.zig");
const test_match = @import("test_match.zig");
const test_project = @import("state_sync_test_project.zig");

const Extra = test_project.Extra;
const Session = ops_mod.Session;
const Stage = refused_tests.Stage;
const count = refused_tests.count;
const has = test_match.has;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const step_row = "\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"steps\",\"value\":\"1\"}]";

const files = [_][2][]const u8{
    .{
        "scripts/player.lua",
        refused_tests.playerScript(
            \\  self:add("Tag", { value = "player" })
            \\  for _, name in ipairs({ "Camp", "Dust", "Totem", "Omen", "Flag" }) do
            \\    handle(name, function() zigame.world.spawn_prefab("prefabs/" .. name .. ".json") end)
            \\  end
            \\  handle("idol", function(action)
            \\    zigame.world.spawn_prefab("prefabs/Flag.json", { x = 3, y = action.predicted and 1 or 4, z = 0 }, "Idol")
            \\  end)
            \\  handle("mirage", function(action)
            \\    if action.predicted then zigame.world.spawn_prefab("prefabs/Totem.json") end
            \\  end)
            \\  handle("arm", function() zigame.world.spawn_prefab("prefabs/Gun.json"):set_parent(self) end)
            \\  handle("rouse", function()
            \\    for _, name in ipairs({ "Director", "Guard" }) do
            \\      zigame.world.find(name):set("Script", { enabled = true })
            \\      zigame.world.find(name):add("Lifetime", { seconds = 600 })
            \\    end
            \\  end)
            \\  handle("tip", function()
            \\    local cart = zigame.world.find("Cart")
            \\    cart:set("Transform", { position = { x = 2, y = 3, z = -6 } })
            \\    cart:set("Health", { current = 10 })
            \\  end)
            \\  handle("fell", function() zigame.world.destroy(zigame.world.find("Flag")) end)
            \\  handle("raze", function()
            \\    for _, name in ipairs({ "Sail", "Mill", "Hut" }) do
            \\      local one = zigame.world.find(name)
            \\      if one then zigame.world.destroy(one) end
            \\    end
            \\  end)
            \\  handle("ease", function()
            \\    for _, name in ipairs({ "Sail", "Mill", "Hut" }) do
            \\      local one = zigame.world.find(name)
            \\      if one then one:remove("Lifetime") end
            \\    end
            \\  end)
        ),
    },
    .{
        "scripts/hum.lua",
        \\function on_update() zigame.vars.add("hums", 1) end
        \\function on_destroy() zigame.vars.add("rubble", 1) end
    },
    .{ "scripts/wave.lua", "function on_update() zigame.vars.add('waves', 1) end" },
    refused_tests.prefab("Shell", "\"Projectile\":{\"speed\":1,\"lifetime\":600},\"Replicated\":{}"),
    refused_tests.prefab("Chick", "\"Replicated\":{}"),
    refused_tests.prefab("Mote", "\"Tag\":{\"value\":\"mote\"}"),
    refused_tests.prefab("Dust", "\"Spawner\":{\"prefab_path\":\"prefabs/Mote.json\",\"burst\":3,\"count\":3}"),
    refused_tests.prefab("Gun", "\"Shooter\":{\"prefab_path\":\"prefabs/Shell.json\",\"rate\":5,\"auto\":true},\"Replicated\":{}"),
    .{
        "prefabs/Camp.json",
        \\{"zigame_scene":1,"entities":[
        \\  {"id":0,"name":"Camp","parent":null,"components":{"Transform":{"position":[0,0.4,0]},"Shooter":{"prefab_path":"prefabs/Shell.json","rate":10,"auto":true},"Replicated":{}}},
        \\  {"id":1,"name":"Coop","parent":0,"components":{"Transform":{"position":[0,0,3]},"Spawner":{"prefab_path":"prefabs/Chick.json","burst":3,"count":3}}},
        \\  {"id":2,"name":"Plate","parent":0,"components":{"Transform":{},"Switch":{"size":[1,1,1],
        ++ step_row ++ "}}}]}",
    },
    .{
        "prefabs/Totem.json",
        \\{"zigame_scene":1,"entities":[
        \\  {"id":0,"name":"Totem","parent":null,"components":{"Transform":{"position":[2,1,0]},"Script":{"path":"scripts/hum.lua"},"Replicated":{}}},
        \\  {"id":1,"name":"Eye","parent":0,"components":{"Transform":{"position":[0,1,0]},"Script":{"path":"scripts/hum.lua"}}}]}
    },
    .{
        "prefabs/Omen.json",
        \\{"zigame_scene":1,"entities":[
        \\  {"id":0,"name":"Omen","parent":null,"components":{"Script":{"path":"scripts/hum.lua"},"Replicated":{}}}]}
    },
};

fn begin(extras: []const Extra) !Stage {
    return Stage.begin(extras, &files);
}

/// A counter on the host and on the player's machine: each has its own.
fn numbers(stage: *Stage, name: []const u8) [2]f64 {
    return .{ number(stage.match.host, name), number(stage.client, name) };
}

fn number(session: *Session, name: []const u8) f64 {
    return components.variables_mod.getNumber(&session.world, name) orelse -1;
}

/// How many copies of a prefab each has: Shell, Shell_2, Shell_3 …
fn copies(stage: *Stage, prefab: []const u8) [2]usize {
    var found: [2]usize = @splat(0);
    for ([_]*Session{ stage.match.host, stage.client }, &found) |session, *total| {
        var entities = session.world.entityIterator();
        while (entities.next()) |entity| total.* += @intFromBool(std.mem.startsWith(u8, session.world.getName(entity) orelse "", prefab));
    }
    return found;
}

fn population(session: *Session) usize {
    var total: usize = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |_| total += 1;
    return total;
}

/// Whether the client's world has a `Lifetime` of `name`'s that runs, and
/// whether one is put away.
fn lifetimeOf(client: *Session, name: []const u8) ![2]bool {
    const entity = client.findEntityByName(name) orelse return error.NotThere;
    const shelf = &test_match.clientSync(client).actions.shelf;
    return .{
        client.world.getComponent(entity, components.Lifetime) != null,
        shelf.get(&client.world, entity, client.registry.getMetaByName("Lifetime").?) != null,
    };
}

fn modeOf(client: *Session, name: []const u8) !client_mod.Mode {
    const remote = test_match.clientSync(client).remoteOf(client.findEntityByName(name) orelse return error.NotThere) orelse return error.NotTheHosts;
    return remote.mode;
}

test "a camp an action pitched shoots, hatches and is stepped on at the host alone, and both have the same of it" {
    var stage = try begin(&.{});
    defer stage.deinit();
    const host = stage.match.host;
    try stage.act("Camp");
    stage.match.run(3);
    // Its player has it at once, and what comes of it from the host.
    try expect(has(stage.client, "Camp") and has(stage.client, "Coop") and has(stage.client, "Plate"));
    try expectEqual([2]usize{ 0, 0 }, copies(&stage, "Shell"));
    try expectEqual([2]usize{ 0, 0 }, copies(&stage, "Chick"));
    try stage.settle();
    stage.match.run(60);
    host.world.getComponentMut(host.findEntityByName("Camp").?, components.Shooter).?.enabled = false;
    stage.match.run(60);
    const shells = copies(&stage, "Shell");
    try expect(shells[0] > 8);
    try expectEqual(shells[0], shells[1]);
    try expectEqual([2]usize{ 3, 3 }, copies(&stage, "Chick"));
    try expectEqual([2]f64{ 1, 0 }, numbers(&stage, "steps"));
    try expectEqual([2]usize{ 1, 1 }, .{ count(host, "Camp"), count(stage.client, "Camp") });
}

test "what nobody is told of works on each machine: dust an action raised, and a nest the player's machine made for show" {
    var stage = try begin(&.{});
    defer stage.deinit();
    const client = stage.client;
    try stage.act("Dust");
    stage.match.run(2);
    try expectEqual([2]usize{ 0, 3 }, copies(&stage, "Mote"));
    try stage.settle();
    stage.match.run(60);
    try expectEqual([2]usize{ 3, 3 }, copies(&stage, "Mote"));

    const nest = try client.world.createNamedEntity("Nest");
    try client.world.setComponent(nest, components.Transform, .{});
    var spawner = components.Spawner{ .burst = 2, .count = 2 };
    spawner.setPrefabPath("prefabs/Mote.json");
    try client.world.setComponent(nest, components.Spawner, spawner);
    stage.match.run(2);
    try expectEqual([2]usize{ 3, 5 }, copies(&stage, "Mote"));
}

test "the script of a thing an action made runs on its player's machine until the host's is there, then at the host alone" {
    // The eye is a part of the totem; an omen stands nowhere.
    for ([_][]const u8{ "Totem", "Omen" }, [_][]const []const u8{ &.{ "Totem", "Eye" }, &.{"Omen"} }) |made, scripted| {
        var stage = try begin(&.{});
        defer stage.deinit();
        const client = stage.client;
        try stage.act(made);
        stage.match.run(3);
        const at_once = numbers(&stage, "hums");
        try expect(at_once[0] == 0 and at_once[1] > 0);
        try stage.settle();
        stage.match.run(60);
        try expectEqual(client_mod.Mode.proxy, try modeOf(client, made));
        for (scripted) |name| {
            const entity = client.findEntityByName(name) orelse return error.NotThere;
            try expect(client.scripts.?.find(entity) == null);
            try expect(!client.world.getComponent(entity, components.ScriptComponent).?.enabled);
        }
        const then = numbers(&stage, "hums");
        stage.match.run(20);
        const now = numbers(&stage, "hums");
        try expect(now[0] > then[0]);
        try expectEqual(then[1], now[1]);
        // It goes on at the host, so nothing said farewell.
        try expectEqual([2]f64{ 0, 0 }, numbers(&stage, "rubble"));
        try expectEqual([2]usize{ 1, 1 }, copies(&stage, made));
    }
}

test "a thing an action put where the host did not goes to the host's place, though it stands still on both" {
    var stage = try begin(&.{});
    defer stage.deinit();
    try stage.act("idol");
    try std.testing.expectApproxEqAbs(@as(f32, 1), test_match.placeOf(stage.client, "Idol").?[1], 0.001);
    try stage.settle();
    stage.match.run(150);
    try std.testing.expectApproxEqAbs(@as(f32, 4), test_match.placeOf(stage.match.host, "Idol").?[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 4), test_match.placeOf(stage.client, "Idol").?[1], 0.02);
}

test "a thing the host never made goes with its parts, and its script says no farewell" {
    // One the host refused, and one its handler did not make.
    for ([_][]const u8{ "Totem_no", "mirage" }, [_]u64{ 1, 0 }) |action, refused| {
        var stage = try begin(&.{});
        defer stage.deinit();
        try stage.act(action);
        stage.match.run(3);
        try expect(has(stage.client, "Totem") and has(stage.client, "Eye"));
        try expect(number(stage.client, "hums") > 0);
        try stage.settle();
        stage.match.run(60);
        try expectEqual(refused, stage.refused());
        try expect(!has(stage.client, "Totem") and !has(stage.client, "Eye"));
        try expectEqual([2]f64{ 0, 0 }, numbers(&stage, "rubble"));
    }
}

test "a gun an action put in its player's hands stays theirs, and every shot of it is on both screens once" {
    var stage = try begin(&.{});
    defer stage.deinit();
    const client = stage.client;
    try stage.act("arm");
    try stage.settle();
    stage.match.run(60);
    try expectEqual(client_mod.Mode.owned, try modeOf(client, "Gun"));
    try expect(client.world.getComponent(client.findEntityByName("Gun").?, components.Shooter) != null);
    const before = client.actions.stats.started;
    stage.match.run(60);
    // Its shots are their own actions.
    try expect(client.actions.stats.started >= before + 3);
    for ([_]*Session{ stage.match.host, client }) |session| {
        session.world.getComponentMut(session.findEntityByName("Gun").?, components.Shooter).?.enabled = false;
    }
    stage.match.run(120);
    const shells = copies(&stage, "Shell");
    try expect(shells[0] > 8);
    try expectEqual(shells[0], shells[1]);
}

test "what an action changed of a thing it moved is as it left it in every frame, until the host's own word is drawn or it is refused" {
    var stage = try begin(&.{.{ .name = "Cart", .json = "{\"Transform\":{\"position\":[2,1,-6]},\"Health\":{\"current\":50,\"max\":50},\"Replicated\":{\"fields\":\"Transform,Health.current\"}}" }});
    defer stage.deinit();
    const client = stage.client;
    const cart = client.findEntityByName("Cart").?;
    // The refusal takes a round trip, twelve ticks.
    for ([_][]const u8{ "tip_no", "tip" }, [_]usize{ 10, 120 }, [_]f32{ 50, 10 }, [_]f32{ 1, 3 }) |action, frames, health, height| {
        try stage.act(action);
        try expectEqual(client_mod.Mode.held, try modeOf(client, "Cart"));
        for (0..frames) |_| {
            try expectEqual(@as(f32, 10), client.world.getComponent(cart, components.Health).?.current);
            stage.match.run(1);
        }
        try stage.settle();
        try expectEqual(client_mod.Mode.proxy, try modeOf(client, "Cart"));
        try expectEqual(health, client.world.getComponent(cart, components.Health).?.current);
        try std.testing.expectApproxEqAbs(height, test_match.placeOf(client, "Cart").?[1], 0.02);
    }
}

test "a script an action woke in a thing of the host's runs at the host alone, and what it gave that thing works there" {
    var stage = try begin(&.{
        .{ .name = "Director", .json = "{\"Script\":{\"path\":\"scripts/wave.lua\",\"enabled\":false}}" },
        .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[3,1,-6]},\"Script\":{\"path\":\"scripts/wave.lua\",\"enabled\":false},\"Replicated\":{}}" },
    });
    defer stage.deinit();
    const client = stage.client;
    for ([_][]const u8{ "rouse_no", "rouse" }, [_]bool{ false, true }) |action, stays| {
        try stage.act(action);
        stage.match.run(3);
        for (0..2) |round| {
            for ([_][]const u8{ "Director", "Guard" }) |name| {
                const entity = client.findEntityByName(name).?;
                try expect(client.scripts.?.find(entity) == null);
                try expect(!client.world.getComponent(entity, components.ScriptComponent).?.enabled);
                // Put away with the rest of it, and gone again when it was refused.
                try expectEqual([2]bool{ false, stays or round == 0 }, try lifetimeOf(client, name));
            }
            if (round == 0) try stage.settle();
        }
        const waves = numbers(&stage, "waves");
        try expectEqual(stays, waves[0] > 0);
        try expectEqual(@as(f64, 0), waves[1]);
    }
    try expectEqual(@as(u64, 1), stage.refused());
}

test "what a refused action took away comes back as whose it was: the player's, the host's, and this machine's own" {
    var stage = try begin(&.{
        .{ .name = "Sail", .json = "{\"Transform\":{\"position\":[0,2,0]},\"PlayerSlot\":{\"slot\":2},\"Lifetime\":{\"seconds\":600},\"Replicated\":{}}" },
        .{ .name = "Mill", .json = "{\"Transform\":{\"position\":[0,2,-6]},\"Lifetime\":{\"seconds\":600},\"Replicated\":{}}" },
    });
    defer stage.deinit();
    const client = stage.client;
    const hut = try client.world.createNamedEntity("Hut");
    try client.world.setComponent(hut, components.Transform, .{});
    try client.world.setComponent(hut, components.Lifetime, .{ .seconds = 600 });
    // The whole of each thing, then one component of it.
    for ([_][]const u8{ "raze_no", "ease_no" }, 1..) |action, refusals| {
        try stage.act(action);
        for ([_][]const u8{ "Sail", "Mill", "Hut" }) |name| {
            if (refusals == 1) try expect(!has(client, name)) else try expectEqual([2]bool{ false, false }, try lifetimeOf(client, name));
        }
        try stage.settle();
        try expectEqual(@as(u64, refusals), stage.refused());
        try expectEqual([2]bool{ true, false }, try lifetimeOf(client, "Sail"));
        try expectEqual([2]bool{ false, true }, try lifetimeOf(client, "Mill"));
        try expectEqual([2]bool{ true, false }, try lifetimeOf(client, "Hut"));
        try expectEqual(client_mod.Mode.owned, try modeOf(client, "Sail"));
        try expectEqual(client_mod.Mode.proxy, try modeOf(client, "Mill"));
    }
}

test "what one action made and the next took away is there once when the host refuses the second, and leaves nothing when it does not" {
    // Not told of yet, just told of, and the host's again by then.
    for ([_]usize{ 2, 18, 90 }) |gap| {
        for ([_][]const u8{ "fell_no", "fell" }, [_]usize{ 1, 0 }) |second, left| {
            var stage = try begin(&.{});
            defer stage.deinit();
            const before = population(stage.client);
            try stage.act("Flag");
            stage.match.run(gap);
            try stage.act(second);
            try expect(!has(stage.client, "Flag"));
            try stage.settle();
            stage.match.run(150);
            try expectEqual([2]usize{ left, left }, copies(&stage, "Flag"));
            try expectEqual(before + left, population(stage.client));
        }
    }
}

test "a player's own plate and coin work on that player's machine, as on the host" {
    var stage = try begin(&.{
        .{ .name = "Mat", .json = "{\"Transform\":{\"position\":[0,0.4,0]},\"PlayerSlot\":{\"slot\":2},\"Switch\":{\"filter_tag\":\"guest\",\"size\":[1,1,1]," ++ step_row ++ "},\"Replicated\":{}}" },
        .{ .name = "Purse", .json = "{\"Transform\":{\"position\":[0,0.4,0]},\"PlayerSlot\":{\"slot\":2},\"Collectible\":{\"collector_tag\":\"guest\",\"radius\":1},\"Replicated\":{}}" },
    });
    defer stage.deinit();
    try expectEqual([2]f64{ 0, 0 }, numbers(&stage, "steps"));
    try expectEqual([2]f64{ 0, 0 }, numbers(&stage, "coins"));
    for ([_]*Session{ stage.match.host, stage.client }) |session| {
        session.world.getComponentMut(session.findEntityByName("Two").?, components.Tag).?.set("guest");
    }
    stage.match.run(2);
    // Each does it by itself: nobody waited for anybody's word.
    try expectEqual([2]f64{ 1, 1 }, numbers(&stage, "steps"));
    try expectEqual([2]f64{ 1, 1 }, numbers(&stage, "coins"));
    stage.match.run(60);
    try expectEqual([2]f64{ 1, 1 }, numbers(&stage, "steps"));
    try expectEqual([2]f64{ 1, 1 }, numbers(&stage, "coins"));
    try expect(!has(stage.match.host, "Purse") and !has(stage.client, "Purse"));
}

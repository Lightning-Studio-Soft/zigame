//! **The holes of a scene's procedural worlds in a state-sync match**
//! (docs/PROCGEN.md → "Edits over the network") while worlds come and go, are
//! made again, or are each side's own, and while a late player is still being
//! sent long logs: every hole is in the same world on every side. Every wire is
//! the simulated one.
const std = @import("std");
const live_mod = @import("live.zig");
const sim_network = @import("sim_network.zig");
const state_snapshot = @import("state_snapshot.zig");
const test_project = @import("test_project.zig");
const ops_mod = @import("../ops/ops.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const edits_mod = @import("../procgen/edits.zig");
const behaviour = @import("../project/behaviour.zig");
const components = @import("../components/mod.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const Live = live_mod.Live;
const Session = ops_mod.Session;
const Edit = edits_mod.Edit;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const idle_lua = "function on_update(self, dt) end\n";

/// The scene of every match: three terrain volumes, at 0, 100 and 300 m along x, a
/// thing called "Ghost", all four sent to the clients, and a script, which a client
/// does not run. The second player walks 500 m away. Each volume is one coarse chunk:
/// it is the holes that count here, not how they look.
fn writeScene(root: []const u8) !void {
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    inline for (.{ "First", "Second", "Third" }, .{ "0", "100", "300" }) |name, x| {
        _ = try session.ops().spawn(.{ .name = name, .components_json = "{\"Transform\":{\"position\":[" ++ x ++ ",0,0]},\"TerrainVolume\":{\"size\":[32,16,32],\"resolution\":8,\"detail\":0,\"max_height\":4},\"Replicated\":{}}" });
    }
    _ = try session.ops().spawn(.{ .name = "Ghost", .components_json = "{\"Transform\":{\"position\":[0,40,0]},\"Replicated\":{}}" });
    _ = try session.ops().spawn(.{ .name = "Breaker", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/breaker.lua\"}}" });
    _ = try session.ops().spawn(.{ .name = "Walker", .components_json = "{\"Transform\":{\"position\":[500,10,0]},\"PlayerSlot\":{\"slot\":2},\"Replicated\":{},\"Script\":{\"path\":\"scripts/walker.lua\"}}" });
    try session.ops().saveScene(session.project.defaultScenePath());
}

/// One side of a match.
const Side = struct {
    session: *Session,

    fn open(root: []const u8) !Side {
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        return .{ .session = session };
    }

    /// What a `load_scene` row that names the open scene does, and the game's host after it.
    fn startAgain(self: Side) !void {
        try self.session.ops().loadScene(self.session.project.defaultScenePath());
        try self.session.ops().setPlayState(.playing);
    }

    /// The holes of the world called `name`, or null when it is not here.
    fn holes(self: Side, name: []const u8) ?[]const Edit {
        const entity = self.session.findEntityByName(name) orelse return null;
        const instance = self.session.procgen.registry.get(entity) orelse return null;
        return instance.world.edits.slice();
    }

    /// How many holes the world called `name` has; -1 when it is not here.
    fn count(self: Side, name: []const u8) i64 {
        return if (self.holes(name)) |there| @intCast(there.len) else -1;
    }

    /// As if `many` holes had been dug, all where there is no ground.
    fn fill(self: Side, name: []const u8, many: usize) !void {
        const entity = self.session.findEntityByName(name) orelse return error.NoSuchWorld;
        const instance = self.session.procgen.registry.get(entity) orelse return error.NoSuchWorld;
        for (0..many) |index| {
            const x: f32 = @floatFromInt(500 + index);
            try instance.world.edits.append(.{ .op = .dig, .shape = .sphere, .center = .{ x, 0, 0 }, .radius = 1 });
        }
    }

    /// What a script's `zigame.planet.dig` does.
    fn dig(self: Side, x: f32) ?u32 {
        return procgen_ops.scriptEdit(self.session, .dig, .{ x, 0, 0 }, 2);
    }

    fn destroy(self: Side, name: []const u8) !void {
        self.session.world.destroyEntity(self.session.findEntityByName(name) orelse return error.NoSuchEntity);
    }

    fn isIn(self: Side) bool {
        return self.session.net_live.?.isRunning();
    }

    /// Ground that this side makes for itself, as a player's script does; no one sends it.
    fn makeOwn(self: Side, name: []const u8, x: f32, max_height: f32) !Entity {
        const world = &self.session.world;
        const ground = try world.createNamedEntity(name);
        try world.setComponent(ground, Transform, .{ .position = math.vec3(x, 0, 0) });
        try world.setComponent(ground, components.TerrainVolume, .{ .size = .{ 32, 16, 32, 0 }, .resolution = 8, .detail = 0, .max_height = max_height });
        return ground;
    }

    fn change(self: Side, name: []const u8, fields_json: []const u8) !void {
        const entity = self.session.findEntityByName(name) orelse return error.NoSuchWorld;
        try self.session.ops().setComponent(.{ .entity = entity, .component = "TerrainVolume", .fields_json = fields_json });
    }

    /// Put this side's camera over `x`: ground is solid only within two of its smallest
    /// chunks from there.
    fn look(self: Side, x: f32) !void {
        const camera = self.session.findEntityByName("Camera") orelse return error.NoCamera;
        try self.session.world.setComponent(camera, Transform, .{ .position = math.vec3(x, 4, 0) });
    }

    /// How high the ground of a volume at `x` holds something up, at four places no test digs at.
    fn heights(self: Side, x: f32) ![4]f32 {
        const simulation = self.session.physics orelse return error.SkipZigTest;
        var found: [4]f32 = undefined;
        for (&found, [_][2]f32{ .{ 9, 9 }, .{ 9, -9 }, .{ -9, 9 }, .{ -9, -9 } }) |*height, at| {
            const hit = simulation.raycast(math.vec3(x + at[0], 40, at[1]), math.vec3(0, -1, 0), 80) orelse return error.NothingSolid;
            height.* = hit.point[1];
        }
        return found;
    }

    fn live(self: Side) *Live {
        return self.session.net_live.?;
    }
};

fn expectHoles(side: Side, name: []const u8, count: usize) !void {
    const there = side.holes(name) orelse {
        std.debug.print("[worlds] {s} is not here\n", .{name});
        return error.NoSuchWorld;
    };
    if (there.len == count) return;
    std.debug.print("[worlds] {s}: {d} holes, and it should have {d}\n", .{ name, there.len, count });
    return error.OtherHoles;
}

/// Every one of `sides` has the same `count` holes in the world called `name`.
fn expectAlike(sides: []const Side, name: []const u8, count: usize) !void {
    for (sides) |side| try expectHoles(side, name, count);
    for (sides[1..]) |side| try std.testing.expectEqualSlices(Edit, sides[0].holes(name).?, side.holes(name).?);
}

const Match = struct {
    project: test_project.Created,
    network: *sim_network.SimNetwork,
    options: live_mod.Options,
    sides: [4]?Side = @splat(null),

    /// A host that starts once `players` are in and takes more later.
    fn open(script: []const u8, conditions: sim_network.Conditions, players: u8) !Match {
        return openWith(script, idle_lua, conditions, players);
    }

    /// The same, with a script for the second player.
    fn openWith(script: []const u8, walker: []const u8, conditions: sim_network.Conditions, players: u8) !Match {
        return openAs(null, script, walker, conditions, players);
    }

    /// The same, with `said` about its behaviour in its `project.json`, which has to be the
    /// same on every side from the start.
    fn openAs(said: ?[]const u8, script: []const u8, walker: []const u8, conditions: sim_network.Conditions, players: u8) !Match {
        var project = try test_project.create();
        errdefer project.deinit();
        if (said) |block| {
            const opened = try Session.open(allocator, std.testing.io, project.root);
            defer opened.deinit();
            try opened.project.setManifestKey(allocator, behaviour.key, block);
        }
        try test_project.writeFile(project.root, "scripts/breaker.lua", script);
        try test_project.writeFile(project.root, "scripts/walker.lua", walker);
        try writeScene(project.root);
        const network = try sim_network.SimNetwork.create(allocator, 4, conditions, 17);
        errdefer network.destroy();
        const options: live_mod.Options = .{ .model = .state_sync, .expected_players = players, .max_players = 4 };
        const side = try Side.open(project.root);
        errdefer side.session.deinit();
        side.session.net_live = try Live.host(allocator, std.testing.io, side.session, network.transport(0), null, options);
        return .{ .project = project, .network = network, .options = options, .sides = .{ side, null, null, null } };
    }

    fn deinit(self: *Match) void {
        for (self.sides) |side| {
            if (side) |there| there.session.deinit();
        }
        self.network.destroy();
        self.project.deinit();
    }

    fn host(self: *const Match) Side {
        return self.sides[0].?;
    }

    fn join(self: *Match) !Side {
        var place: u8 = 1;
        while (self.sides[place] != null) place += 1;
        const side = try Side.open(self.project.root);
        self.sides[place] = side;
        side.session.net_live = try Live.join(allocator, std.testing.io, side.session, self.network.transport(place), null, .{ .hub = 0 }, self.options);
        return side;
    }

    fn run(self: *Match, frames: usize) void {
        for (0..frames) |_| {
            for (self.sides) |side| {
                if (side) |there| _ = there.session.advance(1.0 / 60.0);
            }
            self.network.advanceMicros(16_667);
        }
    }

    /// Until `side` has `many` holes in each of `worlds`, for five seconds at most.
    fn runUntilDug(self: *Match, side: Side, worlds: []const []const u8, many: usize) void {
        for (0..300) |_| {
            for (worlds) |name| {
                if (side.count(name) != many) break;
            } else return;
            self.run(1);
        }
    }

    /// Until the host has `count` players, and not a frame longer.
    fn runUntilIn(self: *Match, count: u8) !void {
        for (0..120) |_| {
            if (self.host().session.net_live.?.net.playerCount() >= count) return;
            self.run(1);
        }
        return error.NobodyCame;
    }
};

// ─── One world of several goes ─────────────────────────────────────────────

test "a hole dug in the tick another world goes is in the right world on every side, and so are the later ones" {
    var match = try Match.open(
        \\local ticks = 0
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 then
        \\    zigame.world.destroy(zigame.world.find("First"))
        \\    zigame.planet.dig(101, 0, 0, 2)
        \\  elseif ticks == 120 then
        \\    zigame.planet.dig(103, 0, 0, 2)
        \\  end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(300);
    try expect(match.host().isIn() and client.isIn());
    try expect(match.host().holes("First") == null and client.holes("First") == null);
    try expectHoles(match.host(), "Second", 2);
    try expectHoles(client, "Second", 2);
}

test "whoever joins once the first world is gone gets the holes of the others" {
    var match = try Match.open(
        \\local ticks = 0
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 30 then zigame.planet.dig(101, 0, 0, 2) end
        \\  if ticks == 60 then zigame.world.destroy(zigame.world.find("First")) end
        \\  if ticks == 90 then zigame.planet.dig(103, 0, 0, 2) end
        \\  if ticks == 400 then zigame.planet.dig(105, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(200);
    try expect(match.host().isIn() and client.isIn());
    try expectHoles(match.host(), "Second", 2);
    try expectHoles(client, "Second", 2);
    const late = try match.join();
    match.run(100);
    try expect(late.isIn());
    try expect(late.holes("First") == null);
    try expectHoles(late, "Second", 2);
    match.run(240);
    try expectHoles(match.host(), "Second", 3);
    try expectHoles(client, "Second", 3);
    try expectHoles(late, "Second", 3);
}

// ─── A world made while the match runs ─────────────────────────────────────

const crater_lua =
    \\local ticks = 0
    \\local function crater()
    \\  local made = zigame.world.spawn("Crater")
    \\  made:add("Transform", { position = { x = 200, y = 0, z = 0 } })
    \\  made:add("TerrainVolume", { size = { 32, 16, 32 }, resolution = 8, detail = 0, max_height = 4 })
    \\  made:add("Replicated", {})
    \\end
    \\
;

test "a world made while the match runs shares the holes that are dug later" {
    var match = try Match.open(crater_lua ++
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 then crater() end
        \\  if ticks == 120 then zigame.planet.dig(201, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(240);
    try expect(match.host().isIn() and client.isIn());
    try expectHoles(match.host(), "Crater", 1);
    try expectHoles(client, "Crater", 1);
    _ = client.dig(203) orelse return error.NoSuchWorld;
    match.run(60);
    try expectHoles(match.host(), "Crater", 2);
    try expectHoles(client, "Crater", 2);
}

fn digAtOnce(conditions: sim_network.Conditions) !void {
    var match = try Match.open(crater_lua ++
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 then
        \\    crater()
        \\    zigame.planet.dig(201, 0, 0, 2)
        \\  end
        \\end
    , conditions, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(240);
    try expect(match.host().isIn() and client.isIn());
    try expectHoles(match.host(), "Crater", 1);
    try expectHoles(client, "Crater", 1);
    // The client's own hole there, a second later.
    _ = client.dig(203) orelse return error.NoSuchWorld;
    match.run(60);
    try expectHoles(match.host(), "Crater", 2);
    try expectHoles(client, "Crater", 2);
}

test "a world made while the match runs shares a hole dug in the tick it is made" {
    try digAtOnce(.{ .latency_ms = 20 });
}

test "a hole dug in the tick its world is made is shared between two windows of one machine too" {
    try digAtOnce(.{});
}

test "whoever joins later gets the holes of a world made while the match ran" {
    var match = try Match.open(crater_lua ++
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 then crater() end
        \\  if ticks == 120 then zigame.planet.dig(201, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(200);
    try expectHoles(client, "Crater", 1);
    const late = try match.join();
    match.run(120);
    try expect(late.isIn());
    try expectHoles(late, "Crater", 1);
    _ = match.host().dig(203) orelse return error.NoSuchWorld;
    match.run(60);
    try expectHoles(client, "Crater", 2);
    try expectHoles(late, "Crater", 2);
}

test "a world made while the match runs shares its holes with a client that has it under another number" {
    var match = try Match.open(crater_lua ++
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 then crater() end
        \\  if ticks == 120 then zigame.planet.dig(201, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(30);
    // Things of the client's own, as its player's script makes them.
    for (0..8) |_| _ = try client.session.world.createNamedEntity("Spark");
    match.run(210);
    try expect(match.host().isIn() and client.isIn());
    const named = match.host().session.findEntityByName("Crater") orelse return error.NoSuchWorld;
    const here = client.session.findEntityByName("Crater") orelse return error.NoSuchWorld;
    try expect(named != here);
    const answer = client.dig(203);
    match.run(60);
    // Asked of the host: nothing is dug yet.
    try expectEqual(@as(?u32, 0), answer);
    try expectHoles(match.host(), "Crater", 2);
    try expectHoles(client, "Crater", 2);
}

// ─── A world that is too far away for a while ──────────────────────────────

/// The world called `name`, at `x`, is sent only to who is within 60 m from tick 100 on. The
/// second player, 500 m away until then, comes to it at tick 200.
fn comesBack(comptime name: []const u8, comptime x: []const u8) !void {
    var match = try Match.open("local ticks, name, x = 0, '" ++ name ++ "', " ++ x ++ "\n" ++
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 then zigame.planet.dig(x + 1, 0, 0, 2) end
        \\  if ticks == 100 then zigame.world.find(name):set("Replicated", { relevance = 60 }) end
        \\  if ticks == 200 then zigame.world.find("Walker"):set("Transform", { position = { x = x, y = 10, z = 0 } }) end
        \\  if ticks == 300 then zigame.planet.dig(x + 3, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(95);
    try expect(match.host().isIn() and client.isIn());
    const before = client.count(name);
    match.run(75);
    const meanwhile = client.count(name);
    match.run(110);
    const back = client.count(name);
    match.run(80);
    try expectEqual([2]i64{ 1, 1 }, [2]i64{ before, back });
    try expectEqual(@as(i64, -1), meanwhile);
    try expectHoles(match.host(), name, 2);
    try expectHoles(client, name, 2);
}

test "a scene's first world that was too far from a player for a while has its holes when it is back" {
    try comesBack("First", "0");
}

test "another world that was too far from a player for a while has its holes when it is back" {
    try comesBack("Second", "100");
}

// ─── A new round ───────────────────────────────────────────────────────────

/// The world called `name`, at `x`, goes twice and is made again a tick later: after an even
/// tick and after an odd one. The client draws every other frame, so once it hears both at once.
fn newRounds(comptime name: []const u8, comptime x: []const u8) !void {
    var match = try Match.open("local ticks, name, x = 0, '" ++ name ++ "', " ++ x ++ "\n" ++
        \\local function again()
        \\  local made = zigame.world.spawn(name)
        \\  made:add("Transform", { position = { x = x, y = 0, z = 0 } })
        \\  made:add("TerrainVolume", { size = { 32, 16, 32 }, resolution = 8, detail = 0, max_height = 4 })
        \\  made:add("Replicated", {})
        \\end
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 or ticks == 150 then
        \\    for _, side in ipairs({ -6, -2, 2 }) do zigame.planet.dig(x + side, 0, 0, 2) end
        \\  end
        \\  if ticks == 100 or ticks == 201 then zigame.world.destroy(zigame.world.find(name)) end
        \\  if ticks == 101 or ticks == 202 then again() end
        \\  if ticks == 250 then zigame.planet.dig(x + 6, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    var between: [2]i64 = undefined;
    for (0..160) |index| {
        _ = match.host().session.advance(1.0 / 60.0);
        match.network.advanceMicros(16_667);
        _ = match.host().session.advance(1.0 / 60.0);
        _ = client.session.advance(2.0 / 60.0);
        match.network.advanceMicros(16_667);
        // Some 20 ticks after the 150th.
        if (index == 88) between = .{ match.host().count(name), client.count(name) };
    }
    try expect(match.host().isIn() and client.isIn());
    const last = [2]i64{ match.host().count(name), client.count(name) };
    try expectEqual([2]i64{ 3, 3 }, between);
    try expectEqual([2]i64{ 1, 1 }, last);
}

test "a scene's first world that goes and is made again a tick later is as new on every side" {
    try newRounds("First", "0");
}

test "another world that goes and is made again a tick later is as new on every side" {
    try newRounds("Second", "100");
}

test "ground that is replaced within one tick is alike on every side, of the same seed or of another" {
    // And as a game of 1.0.0 has it, where the ground before goes on being seen.
    for ([_][]const u8{ "1", "9", "1", "9" }, [_]bool{ true, true, false, false }) |seed, is_anew| {
        errdefer std.debug.print("seed {s}, ground made anew: {}\n", .{ seed, is_anew });
        var source: [2048]u8 = undefined;
        const script = try std.fmt.bufPrint(&source,
            \\local ticks = 0
            \\local function crater(seed)
            \\  local made = zigame.world.spawn("Crater")
            \\  made:add("Transform", {{ position = {{ x = 200, y = 0, z = 0 }} }})
            \\  made:add("TerrainVolume", {{ size = {{ 32, 16, 32 }}, resolution = 8, detail = 2, max_height = 4, seed = seed }})
            \\  made:add("Replicated", {{}})
            \\end
            \\function on_update(self, dt)
            \\  ticks = ticks + 1
            \\  if ticks == 60 then crater(1) end
            \\  if ticks == 80 then zigame.planet.dig(201, 0, 0, 2) zigame.planet.dig(203, 0, 0, 2) end
            \\  if ticks == 120 then zigame.world.destroy(zigame.world.find("Crater")) crater({s}) end
            \\  if ticks == 160 then zigame.planet.dig(195, 0, 0, 2) end
            \\end
        , .{seed});
        var match = try Match.openAs(if (is_anew) null else "{\"ground_made_anew\":false}", script, idle_lua, .{ .latency_ms = 20 }, 2);
        defer match.deinit();
        const client = try match.join();
        for ([_]Side{ match.host(), client }) |side| try expectEqual(is_anew, behaviour.of(side.session.project.manifest()).ground_made_anew);
        for ([_]Side{ match.host(), client }) |side| try side.look(200);
        match.run(110);
        try expectAlike(&.{ match.host(), client }, "Crater", 2);
        const before = try client.heights(200);
        match.run(115);
        try expectAlike(&.{ match.host(), client }, "Crater", match.host().holes("Crater").?.len);
        for ([_]Side{ match.host(), client }) |side| {
            const instance = side.session.procgen.registry.get(side.session.findEntityByName("Crater").?).?;
            try expectEqual(try std.fmt.parseInt(i32, seed, 10), instance.world.currentSpec().seed);
        }
        // What holds somebody up there is that ground, as for one who never had the one before.
        // In a game of 1.0.0 it is the one before wherever a chunk had ground of its own; one
        // that had none has the new ground.
        const late = try match.join();
        try late.look(200);
        match.run(90);
        var most: f32 = 0;
        var is_kept = false;
        for (before, try match.host().heights(200), try client.heights(200), try late.heights(200)) |old, hosts, now, new| {
            try std.testing.expectApproxEqAbs(hosts, now, 0.01);
            if (is_anew) try std.testing.expectApproxEqAbs(new, hosts, 0.01);
            most = @max(most, @abs(new - old));
            if (@abs(new - old) > 0.5 and @abs(hosts - old) < 0.01) is_kept = true;
        }
        try expectEqual(seed[0] == '9', most > 0.5);
        try expectEqual(seed[0] == '9' and !is_anew, is_kept);
    }
}

test "ground that gets another seed while a game is played alone is solid where it is" {
    var project = try test_project.create();
    defer project.deinit();
    for ([_][]const u8{ "scripts/breaker.lua", "scripts/walker.lua" }) |path| try test_project.writeFile(project.root, path, idle_lua);
    try writeScene(project.root);
    // The second has that seed from the start.
    var sides: [2]Side = undefined;
    var opened: usize = 0;
    defer for (sides[0..opened]) |side| side.session.deinit();
    for (&sides, [_][]const u8{ "{\"detail\":2}", "{\"detail\":2,\"seed\":9}" }) |*side, fields| {
        side.* = try Side.open(project.root);
        opened += 1;
        try side.change("Second", fields);
        try side.look(100);
    }
    var before: [4]f32 = undefined;
    for ([_]bool{ false, true }) |is_new| {
        if (is_new) {
            before = try sides[0].heights(100);
            try sides[0].change("Second", "{\"seed\":9}");
        }
        // The frame's own part between two ticks builds ground too.
        for (0..20) |_| for (sides) |side| {
            _ = side.session.pump();
            _ = side.session.advance(1.0 / 60.0);
        };
    }
    var most: f32 = 0;
    for (before, try sides[0].heights(100), try sides[1].heights(100)) |old, now, new| {
        try std.testing.expectApproxEqAbs(new, now, 0.01);
        most = @max(most, @abs(new - old));
    }
    try expect(most > 0.5);
}

// ─── A log that begins anew ────────────────────────────────────────────────

test "a level that the host starts again has the same holes on every side, and for who joins later" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    const host = match.host();
    match.run(60);
    for ([_]f32{ 1, 3, 5, 101, 103, 105 }) |x| _ = host.dig(x) orelse return error.NoSuchWorld;
    match.run(40);
    for ([_][]const u8{ "First", "Second" }) |name| try expectAlike(&.{ host, client }, name, 3);
    try host.startAgain();
    // As many holes as before in one of them, at other places, and fewer in the other.
    for ([_]f32{ -5, -3, -1, 95 }) |x| _ = host.dig(x) orelse return error.NoSuchWorld;
    match.run(60);
    try expect(host.isIn() and client.isIn());
    try expectAlike(&.{ host, client }, "First", 3);
    try expectAlike(&.{ host, client }, "Second", 1);
    _ = client.dig(97) orelse return error.NoSuchWorld;
    const late = try match.join();
    match.run(100);
    try expectAlike(&.{ host, client, late }, "First", 3);
    try expectAlike(&.{ host, client, late }, "Second", 2);
}

test "a player who starts the level again on their own machine has the host's holes again" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    const host = match.host();
    match.run(60);
    for ([_]f32{ 1, 101, 103 }) |x| _ = host.dig(x) orelse return error.NoSuchWorld;
    match.run(40);
    try client.startAgain();
    match.run(60);
    try expect(host.isIn() and client.isIn());
    try expectAlike(&.{ host, client }, "First", 1);
    _ = host.dig(95) orelse return error.NoSuchWorld;
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 3);
}

test "a save that the host loads has the same holes on every side" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    const host = match.host();
    match.run(60);
    _ = host.dig(101) orelse return error.NoSuchWorld;
    match.run(20);
    try host.session.ops().saveGame(.{ .slot = "one_hole" });
    for ([_]f32{ 103, 105 }) |x| _ = host.dig(x) orelse return error.NoSuchWorld;
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 3);
    try host.session.ops().loadGame("one_hole");
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 1);
    _ = host.dig(95) orelse return error.NoSuchWorld;
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 2);
}

test "ground that the host makes finer has the same holes on every side" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    const host = match.host();
    match.run(60);
    for ([_]f32{ 101, 103 }) |x| _ = host.dig(x) orelse return error.NoSuchWorld;
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 2);
    // It is made again, and its log is its file's.
    try host.change("Second", "{\"resolution\":12}");
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 0);
    _ = host.dig(95) orelse return error.NoSuchWorld;
    match.run(40);
    try expectAlike(&.{ host, client }, "Second", 1);
}

// ─── Long logs ─────────────────────────────────────────────────────────────

test "a thousand holes in each of two worlds reach a late player in order, those dug meanwhile too" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 40, .jitter_ms = 20, .loss_percent = 5 }, 1);
    defer match.deinit();
    match.run(10);
    const host = match.host();
    try expect(host.isIn());
    for ([_][]const u8{ "First", "Second" }) |name| try host.fill(name, 1000);
    const late = try match.join();
    for (0..40) |index| {
        const along: f32 = @floatFromInt(index);
        _ = host.dig(-8 + along * 0.4) orelse return error.NoSuchWorld;
        _ = host.dig(92 + along * 0.4) orelse return error.NoSuchWorld;
        match.run(1);
    }
    match.runUntilDug(late, &.{ "First", "Second" }, 1040);
    try expect(late.isIn());
    for ([_][]const u8{ "First", "Second" }) |name| {
        try expectHoles(host, name, 1040);
        try expectHoles(late, name, 1040);
        try std.testing.expectEqualSlices(Edit, host.holes(name).?, late.holes(name).?);
    }
}

test "a world that goes, or one that the late player never hears of, while they are sent another's holes costs none of them" {
    for ([_]bool{ true, false }) |goes| {
        var match = try Match.open(idle_lua, .{ .latency_ms = 40 }, 1);
        defer match.deinit();
        match.run(10);
        try match.host().fill("Second", 3000);
        const late = try match.join();
        try match.runUntilIn(2);
        if (goes) try match.host().destroy("Third") else _ = try match.host().makeOwn("Own", 600, 4);
        match.runUntilDug(late, &.{"Second"}, 3000);
        try expect(late.isIn());
        try expectHoles(late, "Second", 3000);
    }
}

/// Two players join one after the other, the second while the first is sent the holes.
fn joinTwo(worlds: []const []const u8, many: usize) !void {
    var match = try Match.open(idle_lua, .{ .latency_ms = 40 }, 1);
    defer match.deinit();
    match.run(10);
    for (worlds) |name| try match.host().fill(name, many);
    const one = try match.join();
    try match.runUntilIn(2);
    const other = try match.join();
    for ([_]Side{ one, other }) |side| match.runUntilDug(side, worlds, many);
    try expect(one.isIn());
    try expect(other.isIn());
    for (worlds) |name| {
        try expectHoles(one, name, many);
        try expectHoles(other, name, many);
    }
}

test "a second player gets in while another is sent a thousand holes of one world" {
    try joinTwo(&.{"First"}, 1000);
}

test "a second player gets in while another is sent three thousand holes of one world" {
    try joinTwo(&.{"First"}, 3000);
}

test "a second player gets in while another is sent a thousand holes of each of three worlds" {
    try joinTwo(&.{ "First", "Second", "Third" }, 1000);
}

/// Something goes on the host while a late player is sent the holes.
fn loseGhost(worlds: []const []const u8) !void {
    var match = try Match.open(idle_lua, .{ .latency_ms = 40 }, 1);
    defer match.deinit();
    match.run(10);
    for (worlds) |name| try match.host().fill(name, 1000);
    const late = try match.join();
    try match.runUntilIn(2);
    try match.host().destroy("Ghost");
    match.runUntilDug(late, worlds, 1000);
    match.run(20);
    try expect(late.isIn());
    try expect(late.session.findEntityByName("Ghost") == null);
}

test "what goes while a late player is sent a thousand holes of one world goes for it too" {
    try loseGhost(&.{"First"});
}

test "what goes while a late player is sent a thousand holes of each of three worlds goes for it too" {
    try loseGhost(&.{ "First", "Second", "Third" });
}

// ─── Rollback ──────────────────────────────────────────────────────────────

test "a frame that is taken back takes the holes of every world with it" {
    var project = try test_project.create();
    defer project.deinit();
    for ([_][]const u8{ "scripts/breaker.lua", "scripts/walker.lua" }) |path| try test_project.writeFile(project.root, path, idle_lua);
    try writeScene(project.root);
    const side = try Side.open(project.root);
    defer side.session.deinit();
    const session = side.session;
    try session.ops().step(5);
    _ = side.dig(1) orelse return error.NoSuchWorld;
    _ = side.dig(101) orelse return error.NoSuchWorld;
    const snapshot = try state_snapshot.StateSnapshot.capture(allocator, session);
    defer snapshot.destroy(session);
    for (0..2) |_| {
        for ([_]f32{ 3, 103, 105, 301 }) |x| _ = side.dig(x) orelse return error.NoSuchWorld;
        try session.ops().step(3);
        try expectHoles(side, "First", 2);
        try expectHoles(side, "Second", 3);
        try expectHoles(side, "Third", 1);
        try snapshot.restore(session);
        try expectHoles(side, "First", 1);
        try expectHoles(side, "Second", 1);
        try expectHoles(side, "Third", 0);
        try expectEqual(snapshot.digest, session.stateDigest());
    }
}

// ─── Which ground is which ─────────────────────────────────────────────────

test "ground that is freed and made again within one frame is new ground, though it stands at the address of the old" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(60);
    _ = match.host().dig(101) orelse return error.NoSuchWorld;
    match.run(30);
    try expectHoles(client, "Second", 1);
    const ground = client.session.findEntityByName("Second") orelse return error.NoSuchWorld;
    const registry = &client.session.procgen.registry;
    registry.remove(ground);
    procgen_ops.syncInstancesForNet(client.session);
    try expectHoles(client, "Second", 0);
    // As when the memory of the old one is what the new one is given.
    const edits = client.live().editsOf(ground) orelse return error.NoSuchWorld;
    edits.sink.ctx = &registry.get(ground).?.world;
    match.run(30);
    try expectHoles(client, "Second", 1);
    _ = client.dig(103) orelse return error.NoSuchWorld;
    match.run(30);
    try expectHoles(match.host(), "Second", 2);
    try expectHoles(client, "Second", 2);
}

test "ground that each side made for itself shares its holes when it is the only one like it, whatever its number" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(60);
    const theirs = try match.host().makeOwn("Own", 600, 5);
    _ = match.host().dig(601) orelse return error.NoSuchWorld;
    match.run(20);
    // The client comes to it later, with things of its own by then.
    for (0..4) |_| _ = try client.session.world.createNamedEntity("Spark");
    const mine = try client.makeOwn("Own", 600, 5);
    try expect(mine != theirs);
    match.run(30);
    try expectHoles(client, "Own", 1);
    _ = client.dig(603) orelse return error.NoSuchWorld;
    match.run(30);
    for ([_]Side{ match.host(), client }) |side| try expectHoles(side, "Own", 2);

    // With another like it on one side, nothing tells which one is meant: only the number does.
    _ = try client.makeOwn("Other", 800, 5);
    match.run(5);
    _ = match.host().dig(605) orelse return error.NoSuchWorld;
    _ = client.dig(801) orelse return error.NoSuchWorld;
    match.run(30);
    try expectHoles(match.host(), "Own", 3);
    try expectHoles(client, "Own", 2);
    try expectHoles(client, "Other", 0);
}

test "ground of each side's own has the holes it missed while there was another like it" {
    for ([_]bool{ true, false }) |on_client| {
        var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
        defer match.deinit();
        const client = try match.join();
        const host = match.host();
        match.run(60);
        _ = try host.makeOwn("Own", 600, 5);
        for (0..4) |_| _ = try client.session.world.createNamedEntity("Spark");
        _ = try client.makeOwn("Own", 600, 5);
        match.run(20);
        const twice = if (on_client) client else host;
        _ = try twice.makeOwn("Twin", 800, 5);
        match.run(5);
        _ = host.dig(603) orelse return error.NoSuchWorld;
        match.run(20);
        try expectHoles(client, "Own", 0);
        try twice.destroy("Twin");
        match.run(40);
        try expectAlike(&.{ host, client }, "Own", 1);
    }
}

test "ground that a player's action makes has the same holes on every side, though each gave it a number of its own" {
    var match = try Match.openWith(idle_lua,
        \\local ticks = 0
        \\function on_start(self)
        \\  zigame.net.on_action("crater", function()
        \\    local made = zigame.world.spawn("Crater")
        \\    made:add("Transform", { position = { x = 200, y = 0, z = 0 } })
        \\    made:add("TerrainVolume", { size = { 32, 16, 32 }, resolution = 8, detail = 0, max_height = 4 })
        \\    made:add("Replicated", {})
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 60 and self:get("PlayerSlot").slot == zigame.net.local_slot() then zigame.net.act("crater") end
        \\end
    , .{ .latency_ms = 60 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(30);
    for (0..8) |_| _ = try client.session.world.createNamedEntity("Spark");
    match.run(90);
    const host = match.host();
    const theirs = host.session.findEntityByName("Crater") orelse return error.NoSuchWorld;
    const ours = client.session.findEntityByName("Crater") orelse return error.NoSuchWorld;
    try expect(theirs != ours);
    _ = host.dig(201) orelse return error.NoSuchWorld;
    _ = client.dig(203) orelse return error.NoSuchWorld;
    match.run(40);
    try expectAlike(&.{ host, client }, "Crater", 2);
}

test "a client's own ground under the number of other ground on the host takes none of its holes, and gives none" {
    var match = try Match.open(crater_lua ++
        \\function on_update(self, dt)
        \\  ticks = ticks + 1
        \\  if ticks == 90 then crater() end
        \\  if ticks == 120 then zigame.planet.dig(201, 0, 0, 2) end
        \\end
    , .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(60);
    const own = try client.makeOwn("Own", 600, 4);
    match.run(150);
    const crater = match.host().session.findEntityByName("Crater") orelse return error.NoSuchWorld;
    try expectEqual(own, crater);
    try expectHoles(client, "Crater", 1);
    try expectHoles(client, "Own", 0);
    // The host has no such ground, so it digs nowhere.
    _ = client.dig(601) orelse return error.NoSuchWorld;
    match.run(30);
    try expectHoles(match.host(), "Crater", 1);
    try expectHoles(client, "Crater", 1);
    try expectHoles(client, "Own", 0);
}

test "ground that gets another seed on one side first has the holes of that ground, and none of the old, once both have it" {
    for ([_]bool{ false, true }) |client_first| {
        var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
        defer match.deinit();
        const client = try match.join();
        const host = match.host();
        match.run(60);
        _ = host.dig(101) orelse return error.NoSuchWorld;
        match.run(20);
        try expectHoles(client, "Second", 1);
        const order = if (client_first) [_]Side{ client, host } else [_]Side{ host, client };
        try order[0].change("Second", "{\"seed\":9}");
        match.run(20);
        // In the ground that the host has by now.
        _ = host.dig(103) orelse return error.NoSuchWorld;
        match.run(20);
        try order[1].change("Second", "{\"seed\":9}");
        match.run(20);
        _ = host.dig(105) orelse return error.NoSuchWorld;
        match.run(40);
        try expectHoles(host, "Second", if (client_first) 1 else 2);
        try std.testing.expectEqualSlices(Edit, host.holes("Second").?, client.holes("Second").?);
    }
}

test "a player who has set how finely their machine shows the ground has the same holes in it" {
    var match = try Match.open(idle_lua, .{ .latency_ms = 20 }, 2);
    defer match.deinit();
    const client = try match.join();
    match.run(60);
    _ = match.host().dig(1) orelse return error.NoSuchWorld;
    match.run(20);
    try client.change("First", "{\"resolution\":12,\"detail\":3,\"lod_distance\":2.5}");
    match.run(30);
    try expectHoles(client, "First", 1);
    _ = match.host().dig(3) orelse return error.NoSuchWorld;
    _ = client.dig(5) orelse return error.NoSuchWorld;
    match.run(30);
    try expectHoles(match.host(), "First", 3);
    try std.testing.expectEqualSlices(Edit, match.host().holes("First").?, client.holes("First").?);
}

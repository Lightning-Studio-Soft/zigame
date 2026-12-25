//! Characters that fall, through the Session's doors (docs/PHYSICS.md → "A
//! character that falls"): a script's shot names the bone it hit, makes the
//! character fall with a push there and hears it fall, lie still and stand
//! again; `ragdoll_stats` says the same, and what can't fall and why; Stop
//! puts the scene back.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const ragdoll_ops = @import("ragdoll_ops.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");
const take_back_stage = @import("lua_take_back_stage.zig");
const Joints = @import("../net/ragdoll_eye.zig").Joints;
const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    hero: api.Entity,
    model: api.Entity,

    /// A character on a floor, and a judge whose script is `source`.
    fn init(source: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        {
            defer project.deinit();
            const glb = try climb.climberGlb(allocator);
            defer allocator.free(glb);
            try project.writeFile("assets/climber.glb", glb);
            try project.writeFile("scripts/judge.lua", source);
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        _ = try ops.spawn(.{ .name = "Ground", .components_json = "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}" });
        const hero = try ops.spawn(.{ .name = "Hero", .components_json = "{\"Transform\":{\"position\":[0,0.9,0]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3}}" });
        const model = try ops.spawn(.{ .name = "Model", .parent = hero, .components_json =
            \\{"Transform":{"position":[0,-0.9,0]},"MeshRenderer":{"mesh":"assets/climber.glb"},"Animator":{"clip":"Idle"},
            \\ "Ragdoll":{"from_back":"Idle","from_front":"Idle","get_up_after":1.5}}
        });
        _ = try ops.spawn(.{ .name = "Judge", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/judge.lua\"}}" });
        return .{ .tmp = tmp, .root = root, .session = session, .hero = hero, .model = model };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ticks(self: *Fixture, count: usize) void {
        for (0..count) |_| self.session.tick(1.0 / 60.0);
    }

    fn quiet(self: *Fixture) !void {
        for (self.session.script_errors.items) |script_error| std.debug.print("\n{s}\n", .{script_error.message});
        try expectEqual(@as(usize, 0), self.session.script_errors.items.len);
    }
};

test "one with no room to get up lies on, a script and ragdoll_stats see why, and it is told to have come to rest once" {
    var fixture = try Fixture.init(
        \\local frames, told = 0, {}
        \\function on_start(self)
        \\  for _, name in ipairs({ "ragdoll_fell", "ragdoll_settled", "ragdoll_up" }) do
        \\    zigame.on(name, function() told[#told + 1] = name end)
        \\  end
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  if frames == 3 then zigame.ragdoll.fall(zigame.world.find("Hero")) end
        \\  local how = zigame.ragdoll.state(zigame.world.find("Hero"))
        \\  if frames < 100 then assert(how.no_room == false, "it has room") end
        \\  if frames > 420 then
        \\    assert(how.no_room == true, "it has no room")
        \\    assert(table.concat(told, " ") == "ragdoll_fell ragdoll_settled", table.concat(told, " "))
        \\  end
        \\end
    );
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    fixture.ticks(100);
    _ = try ops.spawn(.{ .name = "Table", .components_json = "{\"Transform\":{\"position\":[0,1.3,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[4,0.1,4]}}" });
    fixture.ticks(350);
    try fixture.quiet();
    var stats = try ops.ragdollStats(allocator);
    defer stats.deinit();
    const row = stats.ragdolls[0];
    try expectEqualStrings("limp", row.state);
    try expect(row.settled and row.no_room and row.time > 1 and row.position.?[1] < 0.3);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ragdoll_ops.writeText(&out.writer, &stats);
    for ([_][]const u8{ "limp for ", " s, then still, on its ", ", no room to get up, " }) |words| try expect(std.mem.indexOf(u8, out.written(), words) != null);
}

test "a script shoots a character: it learns the bone, the character falls pushed there, lies still and stands again" {
    var fixture = try Fixture.init(
        \\local frames, told, side = 0, {}, "none"
        \\function on_start(self)
        \\  local hero, model = zigame.world.find("Hero"), zigame.world.find("Model")
        \\  for _, name in ipairs({ "ragdoll_fell", "ragdoll_settled", "ragdoll_up" }) do
        \\    zigame.on(name, function(event)
        \\      assert(event.source == hero and event.other == model, name)
        \\      told[#told + 1] = name
        \\    end)
        \\  end
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local hero = zigame.world.find("Hero")
        \\  local how = zigame.ragdoll.state(hero)
        \\  if frames == 3 then
        \\    assert(how.standing and how.state == "animated" and not how.limp)
        \\    assert(not zigame.ragdoll.get_up(hero))
        \\    local hit = zigame.physics.raycast({ x = 0.02, y = 1.65, z = 3 }, { x = 0, y = 0, z = -1 }, 10)
        \\    assert(hit and hit.entity == hero, "the hero is hit")
        \\    assert(hit.ragdoll == zigame.world.find("Model") and hit.region == "head", tostring(hit.region))
        \\    assert(hit.bone == "Neck" and hit.part == 3, hit.bone .. " " .. tostring(hit.part))
        \\    assert(zigame.ragdoll.fall(hit.entity, { x = 0, y = 0, z = -60 }, hit.part, hit.point))
        \\  end
        \\  if frames == 4 then
        \\    assert(how.limp and how.state == "limp" and not how.settled, how.state)
        \\    local ok, why = pcall(zigame.ragdoll.fall, hero, { x = 1, y = 0, z = 0 }, "Tail")
        \\    assert(not ok and string.find(why, "no part of its body is or holds \"Tail\"", 1, true), why)
        \\    ok, why = pcall(zigame.ragdoll.fall, self)
        \\    assert(not ok and string.find(why, "has no Ragdoll", 1, true), why)
        \\    assert(zigame.ragdoll.state(self) == nil)
        \\  end
        \\  if how.settled then side = how.side end
        \\  if frames == 430 then
        \\    assert(table.concat(told, " ") == "ragdoll_fell ragdoll_settled ragdoll_up", table.concat(told, " "))
        \\    assert(side == "back", side)
        \\  end
        \\end
    );
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    fixture.ticks(30);
    try fixture.quiet();
    {
        var falling = try ops.ragdollStats(allocator);
        defer falling.deinit();
        try expect(falling.playing and falling.bodies == 16 and falling.awake == 16);
        try expectEqual(@as(usize, 1), falling.ragdolls.len);
        const row = falling.ragdolls[0];
        try expectEqual(fixture.model, row.entity);
        try expectEqual(fixture.hero, row.carrier);
        try expectEqualStrings("limp", row.state);
        try expectEqualStrings("Hero", row.carrier_name);
        try expectEqualStrings("back Idle, front Idle", row.clips);
        try expectEqualStrings("", row.problem);
        try expect(row.parts == 16 and row.mass > 50 and row.mass < 60);
        try expect(row.position.?[1] < 0.95 and row.position.?[2] < 0);
    }
    fixture.ticks(405);
    try fixture.quiet();
    {
        var stands = try ops.ragdollStats(allocator);
        defer stands.deinit();
        try expectEqual(@as(u32, 0), stands.bodies);
        try expectEqualStrings("animated", stands.ragdolls[0].state);
        try expect(stands.ragdolls[0].position == null);
    }
    // Stop puts it back where the scene has it, with nothing left of the fall.
    try ops.setPlayState(.stopped);
    const ragdoll = fixture.session.world.getComponent(fixture.model, components.Ragdoll) orelse return error.TestUnexpectedResult;
    try expect(ragdoll.state == .animated and ragdoll.joint_count == 0);
    try expectEqual(@as(f32, 0), fixture.session.world.getComponent(fixture.hero, components.Transform).?.position[2]);
}

test "a script pushes a character: a light one rocks it and is told, a hard one fells it, and its strength is the script's to set" {
    var fixture = try Fixture.init(
        \\local frames, hits, falls = 0, 0, 0
        \\function on_start(self)
        \\  zigame.on("ragdoll_hit", function(event)
        \\    assert(event.source == zigame.world.find("Hero") and event.other == zigame.world.find("Model"), "who was hit")
        \\    assert(math.abs(event.value - 30) < 0.01, "how hard: " .. tostring(event.value))
        \\    hits = hits + 1
        \\  end)
        \\  zigame.on("ragdoll_fell", function() falls = falls + 1 end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local hero, model = zigame.world.find("Hero"), zigame.world.find("Model")
        \\  if frames == 3 then
        \\    assert(not zigame.ragdoll.push(hero, { x = 0, y = 0, z = -30 }, "left arm"), "a light push fells nobody")
        \\  elseif frames == 8 then
        \\    assert(hits == 1 and falls == 0, hits .. " hits, " .. falls .. " falls")
        \\    model:set("Ragdoll", { loose = "RightUpperArm" })
        \\    local ok, why = pcall(zigame.ragdoll.strength, hero, 1)
        \\    assert(not ok and string.find(why, "has no ActiveRagdoll", 1, true), why)
        \\  elseif frames == 40 then
        \\    assert(zigame.ragdoll.push(hero, { x = 0, y = 0, z = -170 }, "chest"), "a push of 3 m/s fells it")
        \\  elseif frames == 44 then
        \\    assert(hits == 1 and falls == 1, hits .. " hits, " .. falls .. " falls")
        \\    assert(zigame.ragdoll.state(hero).limp)
        \\  elseif frames == 400 then
        \\    -- Named by either of its entities, it says how it is and how strong.
        \\    for _, named in ipairs({ hero, model }) do
        \\      local how = zigame.ragdoll.state(named)
        \\      assert(how.standing and how.state == "animated" and not how.limp, "it is up again: " .. tostring(how.state))
        \\      assert(math.abs((how.strength or 0) - 1.2) < 0.01 and how.balance == 1, "its strength: " .. tostring(how.strength))
        \\    end
        \\    zigame.ragdoll.balance(hero, 0.5)
        \\  elseif frames == 401 then
        \\    assert(zigame.ragdoll.push(hero, { x = 0, y = 0, z = -80 }, "chest"), "a push of 1.5 m/s is too much for half its balance")
        \\  end
        \\end
    );
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    fixture.ticks(30);
    try fixture.quiet();
    {
        // An arm hangs from it, and that is all there is of it in the simulation.
        var stats = try ops.ragdollStats(allocator);
        defer stats.deinit();
        try expectEqual(@as(u32, 16), stats.bodies);
        try expectEqualStrings("animated", stats.ragdolls[0].state);
    }
    fixture.ticks(330);
    try fixture.quiet();
    // The dials go on the character, whichever of its entities is named.
    try ops.ragdollPose(.{ .entity = fixture.hero, .strength = 1.2 });
    try expectEqual(@as(f32, 1.2), fixture.session.world.getComponent(fixture.model, components.ActiveRagdoll).?.strength);
    try expect(fixture.session.world.getComponent(fixture.hero, components.ActiveRagdoll) == null);
    try std.testing.expectError(error.InvalidField, ops.ragdollPose(.{ .entity = fixture.hero, .pose_json = "{\"LeftForearm\": 90}" }));
    fixture.ticks(50);
    try fixture.quiet();
    try expect(fixture.session.world.getComponent(fixture.model, components.Ragdoll).?.state == .limp);
}

test "ragdoll_stats says what can't fall and why, and zigame ragdolls prints it" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Ragdoll\":{}}" });
    _ = try ops.spawn(.{ .name = "Ghost", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/none.glb\"},\"Ragdoll\":{\"from_back\":\"Rise\"}}" });
    _ = try ops.spawn(.{ .name = "Twin", .components_json = "{\"Transform\":{\"scale\":[-1,1,1]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Ragdoll\":{}}" });
    var stats = try ops.ragdollStats(allocator);
    defer stats.deinit();
    try expectEqual(@as(usize, 4), stats.ragdolls.len);
    try expect(!stats.playing and stats.bodies == 0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ragdoll_ops.writeText(&out.writer, &stats);
    var wanted: std.ArrayList(u8) = .empty;
    defer wanted.deinit(allocator);
    try wanted.print(allocator,
        \\4 character(s) that can fall
        \\  {d} "Model" on {d} "Hero": animated; assets/climber.glb, a fitted body (zigame body make saves it), 16 parts, 54.5 kg; gets up by back Idle, front Idle
        \\  {d} "Crate": CAN'T FALL, it draws no model: a Ragdoll goes on the entity with the skinned MeshRenderer
        \\  {d} "Ghost": CAN'T FALL, its model does not load
        \\  {d} "Twin": CAN'T FALL, its negative scale mirrors it, and no body is mirrored; turn it round instead
        \\
    , .{ fixture.model, fixture.hero, stats.ragdolls[1].entity, stats.ragdolls[2].entity, stats.ragdolls[3].entity });
    try expectEqualStrings(wanted.items, out.written());
}

test "a model made in centimetres weighs in ragdoll_stats what its parts weigh in the simulation" {
    var fixture = try Fixture.init("");
    defer fixture.deinit();
    const session = fixture.session;
    try session.project.writeFile("assets/fox.glb", fox_glb);
    const ops = session.ops();
    const fox = try ops.spawn(.{ .name = "Fox", .components_json =
        \\{"Transform":{"position":[3,0,0],"scale":[0.01,0.01,0.01]},"MeshRenderer":{"mesh":"assets/fox.glb"},
        \\ "Animator":{"clip":"Survey"},"Ragdoll":{}}
    });
    try ops.setPlayState(.playing);
    fixture.ticks(3);
    session.world.getComponentMut(fox, components.Ragdoll).?.state = .limp;
    fixture.ticks(3);
    const record = session.physics.?.backend.three_d.skeletons.records.get(fox).?;
    var weighs: f32 = 0;
    for (record.parts[0..record.entry.plan.count]) |part| weighs += 1 / part.body.getMotionProperties().getInverseMass();
    var stats = try ops.ragdollStats(allocator);
    defer stats.deinit();
    const said = for (stats.ragdolls) |*row| {
        if (row.entity == fox) break row.mass;
    } else return error.NotSaid;
    std.debug.print("[ragdoll_stats] a fox of {d:.1} kg is said to weigh {d:.1}\n", .{ weighs, said });
    try expect(weighs > 20 and weighs < 120);
    try std.testing.expectApproxEqAbs(weighs, said, 0.01 * weighs);
}

test "a shot at one whose capsule an earlier shot destroyed in the same tick answers false, and the script goes on" {
    var fixture = try Fixture.init(
        \\local frames = 0
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local hero = zigame.world.find("Hero")
        \\  if frames == 3 then
        \\    zigame.world.find("Model"):set("Ragdoll", { get_up_after = 0 })
        \\    zigame.ragdoll.fall(hero)
        \\  elseif frames == 200 then
        \\    local at = zigame.ragdoll.state(hero).position
        \\    zigame.world.destroy(hero)
        \\    local hit = zigame.physics.raycast({ x = at.x, y = 3, z = at.z }, { x = 0, y = -1, z = 0 }, 10)
        \\    assert(hit and hit.ragdoll and hit.entity == hero, "a ray still meets it where it lies")
        \\    assert(zigame.ragdoll.push(hit.entity, { x = 0, y = -30, z = 0 }, hit.part, hit.point) == false, "push")
        \\    assert(zigame.ragdoll.fall(hit.entity) == false, "fall")
        \\    assert(zigame.ragdoll.get_up(hit.entity) == false, "get_up")
        \\  elseif frames == 220 then
        \\    zigame.world.spawn("The script goes on")
        \\  end
        \\end
    );
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    fixture.ticks(230);
    try fixture.quiet();
    try expect(fixture.session.findEntityByName("The script goes on") != null);
}

/// Calls on a character that can fall, each in a chunk of its own that fails.
const failing = [_][]const u8{
    "zigame.ragdoll.fall(hero, { x = 0, y = 0, z = -60 }, 'Head')",
    "zigame.ragdoll.push(hero, { x = 20, y = 0, z = 10 }, 'Head')",
    "zigame.ragdoll.get_up(hero)",
    "zigame.physics.apply_impulse(hero, { x = 90, y = 0, z = 0 })",
    "zigame.physics.apply_impulse_at_point(hero, { x = 0, y = 0, z = 60 }, { x = 0, y = 1.6, z = 0 })",
    "zigame.physics.teleport(hero, { x = 4, y = 0.9, z = 0 })",
    "model:set('Ragdoll', { state = 'limp', loose = 'LeftUpperArm' })",
    "model:remove('Ragdoll') model:add('Ragdoll', { mass = 200 })",
    "world.destroy(hero) world.spawn('Another')",
};

test "a chunk that shoots, pushes or lifts a character and then fails leaves it as it was, standing, rocked and lying" {
    const quiet_script = "function on_update(self, dt) end";
    var game = try Fixture.init(quiet_script);
    defer game.deinit();
    var twin = try Fixture.init(quiet_script);
    defer twin.deinit();
    const names = "local world = zigame.world local hero, model = world.find('Hero'), world.find('Model') ";
    const lasting = names ++ "zigame.ragdoll.push(hero, { x = 6, y = 0, z = -9 }, 'Head')";
    for ([_]*Fixture{ &game, &twin }) |fixture| {
        try fixture.session.ops().setPlayState(.playing);
        fixture.ticks(10);
    }
    for (0..3) |moment| {
        for (failing) |call| {
            // The push that ended well waits for the next step, and stays.
            if (moment == 1) for ([_]*Fixture{ &game, &twin }) |fixture| allocator.free(try take_back_stage.answer(fixture.session, lasting));
            const source = try std.mem.concat(allocator, u8, &.{ names, call, " error('stop')" });
            defer allocator.free(source);
            errdefer std.debug.print("moment {d}: {s}\n", .{ moment, call });
            try take_back_stage.fails(game.session, source, "stop");
            for (0..12) |_| {
                for ([_]*Fixture{ &game, &twin }) |fixture| fixture.ticks(1);
                try expectEqual(try digestOf(twin.session), try digestOf(game.session));
            }
        }
        if (moment == 1) for ([_]*Fixture{ &game, &twin }) |fixture| {
            fixture.session.world.getComponentMut(fixture.model, components.Ragdoll).?.get_up_after = 0;
            fixture.session.world.getComponentMut(fixture.model, components.Ragdoll).?.fall();
            fixture.ticks(40);
        };
    }
    try expectEqual(components.ragdoll_mod.State.limp, game.session.world.getComponent(game.model, components.Ragdoll).?.state);
}

/// A player's action that does each of `calls` in turn to a character, one a
/// frame, and is refused: while it stands, while it is rocked, as it falls and
/// where it lies. The rays that look at it after each try are in the judge's
/// `Transform`.
fn refusing(comptime tries: []const u8) []const u8 {
    return "local tries = " ++ tries ++
        \\
        \\local world, frames, turn, heir = zigame.world, 0, 0, false
        \\local function look()
        \\  local sum = 0
        \\  for step = -4, 4 do
        \\    local hit = zigame.physics.raycast({ x = step * 0.1, y = 1.2, z = 3 }, { x = 0, y = 0, z = -1 }, 10)
        \\    sum = sum + (hit and hit.distance or 10)
        \\  end
        \\  return sum
        \\end
        \\local function another(name)
        \\  local other = world.spawn(name)
        \\  other:add("Transform", { position = { x = 5, y = 0, z = 0 } })
        \\  other:add("MeshRenderer", { mesh = "assets/climber.glb" })
        \\  other:add("Ragdoll", {})
        \\  return other
        \\end
        \\local calls = {
        \\  function(hero) zigame.ragdoll.fall(hero, { x = 0, y = 0, z = -60 }, "Head") end,
        \\  function(hero) zigame.ragdoll.push(hero, { x = 20, y = 0, z = 10 }, "Head") end,
        \\  function(hero) zigame.ragdoll.push(hero, { x = 2, y = 0, z = 1 }, "Head") end,
        \\  function(hero) zigame.ragdoll.get_up(hero) end,
        \\  function(hero) zigame.physics.apply_impulse(hero, { x = 90, y = 0, z = 0 }) end,
        \\  function(hero) zigame.physics.apply_impulse_at_point(hero, { x = 0, y = 0, z = 60 }, { x = 0, y = 1.6, z = 0 }) end,
        \\  function(hero) zigame.physics.apply_force(hero, { x = 0, y = 4000, z = 0 }) end,
        \\  function(hero) zigame.physics.set_velocity(hero, { x = 0, y = 6, z = 0 }) end,
        \\  function(hero) zigame.physics.teleport(hero, { x = 4, y = 0.9, z = 0 }) end,
        \\  function(hero, model) model:set("Ragdoll", { state = "limp", loose = "LeftUpperArm" }) end,
        \\  function(hero, model) model:remove("Ragdoll") model:add("Ragdoll", { mass = 200 }) end,
        \\  function(hero, model) zigame.animation.turn_bone(model, "LeftUpperArm", { x = 0, y = 0, z = 90 }, { ease = 0 }) look() end,
        \\  function(hero) world.destroy(hero) world.spawn("Another") end,
        \\  function() zigame.ragdoll.push(another("Another"), { x = 0, y = 0, z = -60 }, "Head") end,
        \\}
        \\function on_start(self)
        \\  zigame.net.on_action("shoot", function(action)
        \\    calls[action.data.x](world.find("Hero"), world.find("Model"))
        \\    return false, "missed"
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local hero, model = world.find("Hero"), world.find("Model")
        \\  -- What was done before the try stays: a push that waits, a fall.
        \\  if frames > 80 and frames < 150 and frames % 5 == 0 then zigame.ragdoll.push(hero, { x = 6, y = 0, z = -9 }, "Head") end
        \\  if frames == 150 then
        \\    model:set("Ragdoll", { get_up_after = 0 })
        \\    zigame.ragdoll.fall(hero, { x = 0, y = 0, z = -20 }, "Head")
        \\  end
        \\  if frames < 10 then return end
        \\  turn = turn % #calls + 1
        \\  if tries then
        \\    local number, why = zigame.net.act("shoot", self, { x = turn })
        \\    assert(number == nil and why == "missed", why)
        \\  end
        \\  -- It has the number of the one that was never made, and none of its pushes.
        \\  if turn == #calls and not heir then heir = another("Heir") end
        \\  self:set("Transform", { position = { x = look() } })
        \\end
    ;
}

test "a player's action that shoots, pushes or lifts a character and is refused leaves it as it was, standing, rocked, falling and at rest" {
    var tried = try Fixture.init(comptime refusing("true"));
    defer tried.deinit();
    var quiet = try Fixture.init(comptime refusing("false"));
    defer quiet.deinit();
    for ([_]*Fixture{ &tried, &quiet }) |fixture| try fixture.session.ops().setPlayState(.playing);
    var slept: u32 = 0;
    for (0..480) |frame| {
        for ([_]*Fixture{ &tried, &quiet }) |fixture| fixture.ticks(1);
        errdefer std.debug.print("the two games differ after frame {d}\n", .{frame + 1});
        try expectSame(quiet.session, tried.session);
        const parts, const moving = quiet.session.physics.?.partCounts();
        if (parts > 0 and moving == 0) slept += 1;
    }
    for ([_]*Fixture{ &tried, &quiet }) |fixture| try fixture.quiet();
    try expectEqual(components.ragdoll_mod.State.limp, tried.session.world.getComponent(tried.model, components.Ragdoll).?.state);
    // Each call was tried on one that had come to rest as well.
    std.debug.print("[refused] {d} actions, {d} of them on one that slept\n", .{ tried.session.actions.stats.turned_down, slept });
    try expect(slept > 14);
}

test "a force on one that lies does the same in a player's action as out of one" {
    const lifts =
        \\local frames = 0
        \\local function lift(hero)
        \\  assert(zigame.physics.apply_force(hero, { x = 0, y = 6000, z = 0 }), "a force")
        \\  assert(zigame.physics.apply_force_at_point(hero, { x = 900, y = 0, z = 0 }, { x = 0, y = 0.2, z = 0 }), "a force at a point")
        \\  assert(zigame.physics.apply_torque(hero, { x = 0, y = 50, z = 0 }) == false, "a torque")
        \\end
        \\function on_start(self)
        \\  zigame.net.on_action("lift", function() lift(zigame.world.find("Hero")) end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  local hero = zigame.world.find("Hero")
        \\  if frames == 3 then
        \\    zigame.world.find("Model"):set("Ragdoll", { get_up_after = 0 })
        \\    zigame.ragdoll.fall(hero)
        \\  elseif frames > 60 and frames < 80 then
        \\    if acts then assert(zigame.net.act("lift")) else lift(hero) end
        \\  end
        \\end
    ;
    var acting = try Fixture.init("local acts = true\n" ++ lifts);
    defer acting.deinit();
    var plain = try Fixture.init("local acts = false\n" ++ lifts);
    defer plain.deinit();
    for ([_]*Fixture{ &acting, &plain }) |fixture| try fixture.session.ops().setPlayState(.playing);
    var highest: f32 = 0;
    for (0..100) |_| {
        var states: [2][]u8 = undefined;
        for ([_]*Fixture{ &acting, &plain }, &states) |fixture, *state| {
            fixture.ticks(1);
            state.* = try fixture.session.physics.?.saveState(allocator);
        }
        defer for (states) |state| allocator.free(state);
        try std.testing.expectEqualSlices(u8, states[1], states[0]);
        const box = acting.session.physics.?.bodyBox(acting.model) orelse continue;
        highest = @max(highest, box.max[1]);
    }
    for ([_]*Fixture{ &acting, &plain }) |fixture| try fixture.quiet();
    try expect(highest > 1);
}

/// The two games are in one state, to the bit; or it says where they are not.
fn expectSame(quiet: *Session, tried: *Session) !void {
    const wanted = try quiet.physics.?.saveState(allocator);
    defer allocator.free(wanted);
    const found = try tried.physics.?.saveState(allocator);
    defer allocator.free(found);
    const alike = quiet.stateDigest() == tried.stateDigest();
    if (alike and std.mem.eql(u8, wanted, found)) return;
    std.debug.print("their worlds are {s}; their simulations take {d} and {d} bytes and differ from {?d} on\n", .{
        if (alike) "alike" else "different", wanted.len, found.len, std.mem.findDiff(u8, wanted, found),
    });
    return error.NotTheSame;
}

/// The world and the whole of the simulation, in one number.
fn digestOf(session: *Session) !u64 {
    const bytes = try session.physics.?.saveState(allocator);
    defer allocator.free(bytes);
    return std.hash.Wyhash.hash(session.stateDigest(), bytes);
}

test "one who is put elsewhere and falls in the same frame falls there, and one on its way up is drawn there whole" {
    for ([_][]const u8{
        "zigame.physics.teleport(hero, at) zigame.ragdoll.fall(hero)",
        "zigame.ragdoll.fall(hero) zigame.physics.teleport(hero, at)",
        "hero:set(\"Transform\", { position = at }) zigame.ragdoll.fall(hero)",
    }) |way| {
        const script = try std.fmt.allocPrint(allocator,
            \\local frames = 0
            \\function on_update(self, dt)
            \\  frames = frames + 1
            \\  local hero, at = zigame.world.find("Hero"), {{ x = 6, y = 0.9, z = 0 }}
            \\  if frames == 20 then {s} end
            \\  if frames == 200 then zigame.ragdoll.get_up(hero) end
            \\  if frames == 212 then zigame.physics.teleport(hero, {{ x = -20, y = 0.9, z = 0 }}) end
            \\end
        , .{way});
        defer allocator.free(script);
        errdefer std.debug.print("\n[{s}]\n", .{way});
        var fixture = try Fixture.init(script);
        defer fixture.deinit();
        const session = fixture.session;
        session.world.getComponentMut(fixture.model, components.Ragdoll).?.get_up_after = 0;
        try session.ops().setPlayState(.playing);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for (1..280) |tick| {
            fixture.ticks(1);
            const wanted: f32 = if (tick < 20) 0 else if (tick < 212) 6 else -20;
            errdefer std.debug.print("\nin tick {d}\n", .{tick});
            const state = session.world.getComponent(fixture.model, components.Ragdoll).?.state;
            if (tick > 21 and tick < 200) try expectEqual(.limp, state);
            if (tick > 201 and tick < 220) try expectEqual(.getting_up, state);
            _ = arena.reset(.retain_capacity);
            const drawn = try Joints.of(arena.allocator(), session, fixture.model);
            for (drawn.at[0..drawn.count]) |joint| try expect(@abs(joint[0] - wanted) < 2 and @abs(joint[2]) < 2);
        }
        try expectEqual(.animated, session.world.getComponent(fixture.model, components.Ragdoll).?.state);
        try fixture.quiet();
    }
}

test "one who is put at the start and gets up in the same frame stands there, whatever it was doing" {
    const moments = [_]struct { what: []const u8, at: usize, state: components.RagdollState, settled: bool }{
        .{ .what = "it falls", .at = 30, .state = .limp, .settled = false },
        .{ .what = "it lies still", .at = 300, .state = .limp, .settled = true },
        .{ .what = "it is on its way up", .at = 330, .state = .getting_up, .settled = false },
    };
    const ways = [_][]const u8{
        "zigame.physics.teleport(hero, at) zigame.ragdoll.get_up(hero)",
        "zigame.ragdoll.get_up(hero) zigame.physics.teleport(hero, at)",
        "hero:set(\"Transform\", { position = at }) zigame.ragdoll.get_up(hero)",
        "zigame.ragdoll.get_up(hero) hero:set(\"Transform\", { position = at })",
        "zigame.physics.teleport(hero, at) later = true",
        "zigame.physics.teleport(hero, at) model:set(\"Ragdoll\", { state = \"animated\" })",
        "zigame.physics.teleport(hero, at) model:set(\"Ragdoll\", { get_up_after = 0.2 })",
    };
    for (moments) |moment| for (ways) |way| {
        const script = try std.fmt.allocPrint(allocator,
            \\local frames, later = 0, false
            \\function on_start(self) zigame.world.find("Model"):set("Ragdoll", {{ get_up_after = 0 }}) end
            \\function on_update(self, dt)
            \\  frames = frames + 1
            \\  local hero, model, at = zigame.world.find("Hero"), zigame.world.find("Model"), {{ x = 6, y = 0.9, z = 0 }}
            \\  if frames == 3 then zigame.ragdoll.fall(hero, {{ x = 0, y = 0, z = 40 }}, "Head") end
            \\  if frames == 310 and {d} > 310 then zigame.ragdoll.get_up(hero) end
            \\  if later then later = false zigame.ragdoll.get_up(hero) end
            \\  if frames == {d} then {s} end
            \\end
        , .{ moment.at, moment.at, way });
        defer allocator.free(script);
        errdefer std.debug.print("\n[{s}: {s}]\n", .{ moment.what, way });
        var fixture = try Fixture.init(script);
        defer fixture.deinit();
        const world = &fixture.session.world;
        try fixture.session.ops().setPlayState(.playing);
        fixture.ticks(moment.at - 1);
        const before = world.getComponent(fixture.model, components.Ragdoll).?;
        try expectEqual(moment.state, before.state);
        try expectEqual(moment.settled, before.settled);
        for ([_]usize{ 4, 300 }) |ticks| {
            fixture.ticks(ticks);
            const at: [4]f32 = world.getComponent(fixture.hero, components.Transform).?.position;
            errdefer std.debug.print("\nit is at {any} after {d} ticks\n", .{ at, ticks });
            try expect(@abs(at[0] - 6) < 0.6 and @abs(at[2]) < 1.5);
        }
        try expectEqual(.animated, world.getComponent(fixture.model, components.Ragdoll).?.state);
        try fixture.quiet();
    };
}

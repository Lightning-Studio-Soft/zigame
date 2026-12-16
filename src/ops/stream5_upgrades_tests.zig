//! Stream 5 regression tests: Save/Load (hierarchy, Persist.key matching,
//! cross-scene + elapsed + Lua self.state + deferred save.read + procgen/crowds),
//! Scripting/World/Hierarchy/Prefabs/require/time/app.quit/Spawner subtrees,
//! AI grid A* nav (`zigame.nav.find_path`), standard `Terrain` physics + Lua
//! height/normal, `Planet` box edits + biome/normal, and `Crowd` procgen ground,
//! `set_target`, `flow_at`, `damage_unit`, `clear`, 3D sphere Y filter, and
//! `crowd_death` Lua events.
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const ecs_world = @import("../ecs/world.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

fn findNamed(world: *const ecs_world.World, target: []const u8) ?Entity {
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (world.getName(entity)) |name| {
            if (std.mem.eql(u8, name, target)) return entity;
        }
    }
    return null;
}

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "stream5" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Stream5", .{ .git = false });
        errdefer project.deinit();

        try project.writeFile("prefabs/crate_tower.json",
            \\{
            \\  "zigame_scene": 1,
            \\  "entities": [
            \\    {"id":1,"name":"TowerRoot","components":{"Transform":{"position":[0,0,0]},"Tag":{"value":"tower"}}},
            \\    {"id":2,"name":"TowerCap","parent":1,"components":{"Transform":{"position":[0,2,0]},"Tag":{"value":"cap"}}}
            \\  ]
            \\}
        );
        try project.writeFile("scenes/room_b.json",
            \\{
            \\  "zigame_scene": 1,
            \\  "entities": [
            \\    {"id":1,"name":"RoomBMarker","components":{"Transform":{"position":[5,0,0]},"Tag":{"value":"room_b"}}}
            \\  ]
            \\}
        );
        try project.writeFile("scenes/extra.json",
            \\{
            \\  "zigame_scene": 1,
            \\  "entities": [
            \\    {"id":1,"name":"TempProp","components":{"Transform":{"position":[1,0,0]}}},
            \\    {"id":2,"name":"KeepProp","components":{"Transform":{"position":[2,0,0]}}}
            \\  ]
            \\}
        );
        project.deinit();

        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Sandbox) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn writeFile(self: *Sandbox, rel: []const u8, body: []const u8) !void {
        if (std.fs.path.dirname(rel)) |dir_rel| {
            const dir_full = try std.fs.path.join(allocator, &.{ self.root, dir_rel });
            defer allocator.free(dir_full);
            try std.Io.Dir.cwd().createDirPath(std.testing.io, dir_full);
        }
        const full = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(full);
        const file = try std.Io.Dir.cwd().createFile(std.testing.io, full, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, body);
    }

    fn evalText(self: *Sandbox, source: []const u8, allow_writes: bool) ![]u8 {
        const result = try self.session.ops().eval(allocator, .{ .source = source, .allow_writes = allow_writes });
        defer Session.freeEvalResult(allocator, result);
        if (result.err.len > 0) {
            std.debug.print("Lua eval failed ({s}): {s}\n", .{ source, result.err });
            return error.LuaEvalFailed;
        }
        return allocator.dupe(u8, result.value);
    }
};

test "stream5_upgrades: save/load preserves hierarchy, unique Persist.key, cross-scene, elapsed, Lua self.state, deferred save.read" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    const ops = session.ops();

    try box.writeFile("scripts/stateful.lua",
        \\function on_start(self)
        \\  self.state.score = 10
        \\  self.state.tag = "alpha"
        \\  self.state.nested = { ok = true, n = 3 }
        \\end
        \\function on_update(self, dt)
        \\  if zigame.vars.get("trigger_load") then
        \\    zigame.vars.set("trigger_load", false)
        \\    zigame.save.read("slot_a")
        \\  end
        \\end
    );

    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"trigger_load\",\"kind\":\"flag\",\"flag\":false}]}}",
    });
    const hero = try ops.spawn(.{
        .name = "Hero",
        .components_json = "{\"Transform\":{\"position\":[3,1,4]},\"Persist\":{\"key\":\"hero_unique\"},\"Script\":{\"path\":\"scripts/stateful.lua\"}}",
    });
    _ = try ops.spawn(.{
        .name = "Backpack",
        .parent = hero,
        .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"Persist\":{\"key\":\"hero_pack\"}}",
    });
    _ = try ops.spawn(.{
        .name = "Bystander",
        .components_json = "{\"Transform\":{\"position\":[9,0,9]}}",
    });
    try ops.saveScene("scenes/main.json");

    try ops.setPlayState(.playing);
    try ops.step(30); // elapsed = 0.5s
    const saved_elapsed = session.elapsed;
    try expect(saved_elapsed > 0.45);

    // Move Hero and mutate Lua self.state before saving
    const move_res = try box.evalText("zigame.world.find('Hero'):set('Transform', {position={x=7,y=2,z=8}}); return true", true);
    allocator.free(move_res);
    const inst = session.scripts.?.find(hero).?;
    session.scripts.?.pushRef(inst.self_ref);
    _ = session.scripts.?.lua.getField(-1, "state");
    session.scripts.?.lua.pushInteger(777);
    session.scripts.?.lua.setField(-2, "score");
    session.scripts.?.lua.pop(2);

    try ops.saveGame(.{ .slot = "slot_a" });

    // Switch to another scene and advance further; then load slot_a and verify scene switch + elapsed + hierarchy + self.state
    try ops.loadScene("scenes/room_b.json");
    try expect(findNamed(&session.world, "RoomBMarker") != null);
    try ops.setPlayState(.playing);
    try ops.step(10);

    try ops.loadGame("slot_a");
    try expect(session.play_state == .playing);
    try expect(findNamed(&session.world, "RoomBMarker") == null);
    try expectApproxEqAbs(saved_elapsed, session.elapsed, 0.01);

    const restored_hero = findNamed(&session.world, "Hero") orelse return error.MissingHero;
    const restored_pack = findNamed(&session.world, "Backpack") orelse return error.MissingBackpack;
    try expectEqual(restored_hero, session.world.getParent(restored_pack).?);

    const hero_t = session.world.getComponent(restored_hero, components.Transform).?;
    try expectApproxEqAbs(@as(f32, 7.0), hero_t.position[0], 0.01);

    // Check Lua self.state survived save/load
    const restored_inst = session.scripts.?.find(restored_hero) orelse return error.MissingScriptInstance;
    session.scripts.?.pushRef(restored_inst.self_ref);
    _ = session.scripts.?.lua.getField(-1, "state");
    _ = session.scripts.?.lua.getField(-1, "score");
    const score = session.scripts.?.lua.toInteger(-1) catch 0;
    session.scripts.?.lua.pop(3);
    try expectEqual(@as(i64, 777), score);

    // Verify Bystander (non-Persist) was NOT stomped by Persist restoration
    const restored_bystander = findNamed(&session.world, "Bystander") orelse return error.MissingBystander;
    const by_t = session.world.getComponent(restored_bystander, components.Transform).?;
    try expectApproxEqAbs(@as(f32, 9.0), by_t.position[0], 0.01);

    // Verify deferred zigame.save.read called inside Lua on_update works cleanly
    const move_away = try box.evalText("zigame.world.find('Hero'):set('Transform', {position={x=42,y=2,z=8}}); zigame.vars.set('trigger_load', true)", true);
    allocator.free(move_away);
    try ops.step(2);
    const reloaded_hero = findNamed(&session.world, "Hero") orelse return error.MissingHeroAfterDeferred;
    const reloaded_t = session.world.getComponent(reloaded_hero, components.Transform).?;
    try expectApproxEqAbs(@as(f32, 7.0), reloaded_t.position[0], 0.01);
}

test "stream5_upgrades: save/load preserves procgen voxel edits and crowd units" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();

    _ = try ops.spawn(.{
        .name = "WorldVol",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"TerrainVolume\":{\"size\":[32,16,32],\"resolution\":8,\"max_height\":4},\"Persist\":{\"key\":\"world_vol\"}}",
    });
    _ = try ops.spawn(.{
        .name = "Swarm",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"Crowd\":{\"capacity\":64,\"region_size\":32,\"cell_size\":2},\"Persist\":{\"key\":\"swarm_main\"}}",
    });
    try ops.saveScene("scenes/main.json");

    try ops.setPlayState(.playing);
    try ops.step(2);

    const setup_out = try box.evalText(
        \\local chunks = zigame.planet.dig(0, 0, 0, 3)
        \\local spawned = zigame.crowd.spawn(zigame.world.find("Swarm"), 5, {x=0, y=0, z=0}, 2)
        \\return chunks .. "," .. spawned
    , true);
    defer allocator.free(setup_out);

    const density_before = try box.evalText("return planet.density(0, 0, 0)", false);
    defer allocator.free(density_before);
    const d_before = try std.fmt.parseFloat(f32, density_before);
    try expect(d_before > 0); // dug sphere is air (> 0)

    try ops.saveGame(.{ .slot = "world_state" });

    // Mutate both crowd and volume before reloading
    const mutate = try box.evalText(
        \\zigame.planet.fill(0, 0, 0, 3)
        \\zigame.crowd.clear(zigame.world.find("Swarm"))
        \\return zigame.crowd.count(zigame.world.find("Swarm"))
    , true);
    defer allocator.free(mutate);
    try expect(std.mem.eql(u8, mutate, "0"));

    try ops.loadGame("world_state");
    try ops.step(1);

    const after_count = try box.evalText("return crowd.count(world.find('Swarm'))", false);
    defer allocator.free(after_count);
    try expect(std.mem.eql(u8, after_count, "5"));

    const density_after = try box.evalText("return planet.density(0, 0, 0)", false);
    defer allocator.free(density_after);
    const d_after = try std.fmt.parseFloat(f32, density_after);
    try expect(d_after > 0); // dug crater restored, not filled!
}

test "stream5_upgrades: world queries, hierarchy methods, require cache/cycles, persistent entities, time/quit, Spawner subtrees" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    const ops = session.ops();

    try box.writeFile("scripts/math_lib.lua",
        \\local M = { loads = 1 }
        \\function M.triple(x) return x * 3 end
        \\return M
    );
    try box.writeFile("scripts/cyc_a.lua",
        \\return zigame.require("scripts/cyc_b.lua")
    );
    try box.writeFile("scripts/cyc_b.lua",
        \\return zigame.require("scripts/cyc_a.lua")
    );

    const parent = try ops.spawn(.{
        .name = "ParentNode",
        .components_json = "{\"Transform\":{\"position\":[10,0,0]},\"Tag\":{\"value\":\"squad\"}}",
    });
    _ = try ops.spawn(.{
        .name = "ChildNode",
        .parent = parent,
        .components_json = "{\"Transform\":{\"position\":[0,5,0]},\"Tag\":{\"value\":\"squad\"}}",
    });

    const template_root = try ops.spawn(.{
        .name = "BulletTemplate",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"Tag\":{\"value\":\"tpl_root\"}}",
    });
    _ = try ops.spawn(.{
        .name = "BulletTip",
        .parent = template_root,
        .components_json = "{\"Transform\":{\"position\":[0,0,1]},\"Tag\":{\"value\":\"tpl_tip\"}}",
    });

    var buf: [256]u8 = undefined;
    const spawner_json = try std.fmt.bufPrint(&buf, "{{\"Transform\":{{\"position\":[20,0,0]}},\"Spawner\":{{\"prefab\":{d},\"interval\":0.05,\"count\":1}}}}", .{template_root});
    _ = try ops.spawn(.{ .name = "TreeSpawner", .components_json = spawner_json });

    _ = try ops.spawn(.{
        .name = "PrefabSpawner",
        .components_json = "{\"Transform\":{\"position\":[30,0,0]},\"Spawner\":{\"prefab_path\":\"prefabs/crate_tower.json\",\"interval\":0.05,\"count\":1}}",
    });
    try ops.saveScene("scenes/main.json");

    try ops.setPlayState(.playing);
    try ops.step(6);

    // Verify Spawner cloned the child subtree AND spawned the prefab subtree
    try expectEqual(@as(usize, 2), blk: {
        var tips: usize = 0;
        for (session.world.entitiesWith(components.Tag)) |e| {
            if (std.mem.eql(u8, session.world.getComponent(e, components.Tag).?.slice(), "tpl_tip")) tips += 1;
        }
        break :blk tips;
    });
    try expect(findNamed(&session.world, "TowerCap") != null);

    const lua_out = try box.evalText(
        \\local p = zigame.world.find("ParentNode")
        \\local c = p:find_child("ChildNode")
        \\assert(c ~= nil and c:parent() == p)
        \\assert(#p:children() == 1)
        \\local wp = c:world_position()
        \\assert(math.abs(wp.x - 10) < 0.01 and math.abs(wp.y - 5) < 0.01)
        \\local wr = c:world_rotation()
        \\assert(wr.w ~= nil)
        \\assert(zigame.world.get(p.id) == p)
        \\assert(#zigame.world.find_by_tag("squad") == 2)
        \\assert(#zigame.world.find_with("Spawner") == 2)
        \\local near = zigame.world.find_in_radius({x=10, y=0, z=0}, 6)
        \\assert(#near >= 2)
        \\local tower = zigame.world.spawn_prefab("prefabs/crate_tower.json", {x=-5, y=0, z=0}, "SpawnedTower")
        \\assert(tower ~= nil and tower:find_child("TowerCap") ~= nil)
        \\tower:destroy_tree()
        \\assert(zigame.world.get(tower.id) == nil)
        \\local lib1 = zigame.require("scripts/math_lib.lua")
        \\lib1.loads = 42
        \\local lib2 = zigame.require("scripts/math_lib.lua")
        \\assert(lib1 == lib2 and lib2.loads == 42 and lib2.triple(4) == 12)
        \\local ok_cyc = pcall(function() zigame.require("scripts/cyc_a.lua") end)
        \\assert(not ok_cyc)
        \\assert(zigame.time.elapsed() > 0 and zigame.time.tick() >= 6)
        \\zigame.time.set_scale(0.5)
        \\assert(math.abs(zigame.time.scale() - 0.5) < 0.01)
        \\zigame.time.set_scale(1.0)
        \\zigame.app.quit()
        \\return "ok"
    , true);
    defer allocator.free(lua_out);
    try expect(std.mem.eql(u8, lua_out, "\"ok\""));
    try expect(session.quit_requested);
    session.quit_requested = false;

    // Additive scene load + zigame.scene.set_persistent survives unload
    const load_add = try box.evalText("zigame.scene.load('scenes/extra.json', 'additive'); return true", true);
    allocator.free(load_add);
    try ops.step(2);
    try expect(findNamed(&session.world, "TempProp") != null);
    try expect(findNamed(&session.world, "KeepProp") != null);

    const persist_cmd = try box.evalText(
        \\local keep = zigame.world.find("KeepProp")
        \\assert(zigame.scene.set_persistent(keep, true))
        \\zigame.scene.unload("scenes/extra.json")
        \\return true
    , true);
    allocator.free(persist_cmd);
    try ops.step(2);
    try expect(findNamed(&session.world, "TempProp") == null);
    try expect(findNamed(&session.world, "KeepProp") != null);

    // Read-only console check for world and time
    const ro_out = try box.evalText("return #world.find_by_tag('squad') .. ':' .. (time.tick() > 0 and 't' or 'f')", false);
    defer allocator.free(ro_out);
    try expect(std.mem.eql(u8, ro_out, "\"2:t\""));
}

test "stream5_upgrades: zigame.nav.find_path routes around static wall in Lua and read-only console" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();

    _ = try ops.spawn(.{
        .name = "Wall",
        .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"Collider\":{\"shape\":\"box\",\"size\":[0.5,2,3]},\"RigidBody\":{\"motion\":\"static\"}}",
    });

    const lua_out = try box.evalText(
        \\local path = nav.find_path({x=-4, y=0, z=0}, {x=4, y=0, z=0}, {cell_size=1.0, radius=0.3})
        \\assert(path ~= nil and #path >= 3)
        \\local went_around = false
        \\for _, pt in ipairs(path) do
        \\  if math.abs(pt.z) > 2.5 then went_around = true end
        \\end
        \\assert(went_around)
        \\return #path
    , false);
    defer allocator.free(lua_out);
    const count = try std.fmt.parseInt(usize, lua_out, 10);
    try expect(count >= 3);
}

test "stream5_upgrades: standard Terrain static mesh physics + Lua terrain.height/normal + Planet box/biome/normal + Crowd procgen/targets/flow/3D sphere/crowd_death" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    const ops = session.ops();

    // 1) Standard Terrain entity: physics static mesh catches falling sphere & raycast hits it
    const terrain_e = try ops.spawn(.{
        .name = "Hills",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"Terrain\":{\"size\":32,\"resolution\":16,\"height\":4,\"frequency\":0.08,\"octaves\":3,\"seed\":7}}",
    });
    const ball = try ops.spawn(.{
        .name = "Ball",
        .components_json = "{\"Transform\":{\"position\":[0,4,0]},\"Collider\":{\"shape\":\"sphere\",\"size\":[0.5,0.5,0.5]},\"RigidBody\":{\"motion\":\"dynamic\",\"mass\":1}}",
    });
    try ops.saveScene("scenes/main.json");

    try ops.setPlayState(.playing);
    try ops.step(90);

    const h_text = try box.evalText("return terrain.height(0, 0)", false);
    defer allocator.free(h_text);
    const terrain_h = try std.fmt.parseFloat(f32, h_text);

    const n_text = try box.evalText("local n = terrain.normal(0, 0); return n.y", false);
    defer allocator.free(n_text);
    const normal_y = try std.fmt.parseFloat(f32, n_text);
    try expect(normal_y > 0.5 and normal_y <= 1.001);

    const ball_y = session.world.getComponent(ball, components.Transform).?.position[1];
    try expect(ball_y > terrain_h - 0.5 and ball_y < terrain_h + 2.0);

    const ray_hit = try box.evalText("local r = physics.raycast({x=0,y=10,z=0}, {x=0,y=-1,z=0}, 20); return r ~= nil", false);
    defer allocator.free(ray_hit);
    try expect(std.mem.eql(u8, ray_hit, "true"));

    // 2) Planet / TerrainVolume box edits, biome, normal + Crowd ground hook, set_target, flow_at, damage_unit, clear, 3D sphere Y filter, crowd_death event
    try ops.setPlayState(.stopped);
    try ops.destroy(terrain_e);
    try ops.destroy(ball);

    try box.writeFile("scripts/death_listener.lua",
        \\function on_start(self)
        \\  zigame.on("crowd_death", function(ev)
        \\    zigame.vars.add("deaths", 1 + (ev.more or 0))
        \\  end)
        \\end
    );

    _ = try ops.spawn(.{
        .name = "ScoreVars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"deaths\",\"kind\":\"number\",\"number\":0}]}}",
    });
    _ = try ops.spawn(.{
        .name = "Listener",
        .components_json = "{\"Script\":{\"path\":\"scripts/death_listener.lua\"}}",
    });
    _ = try ops.spawn(.{
        .name = "GroundVol",
        .components_json = "{\"Transform\":{\"position\":[0,5,0]},\"TerrainVolume\":{\"size\":[32,16,32],\"resolution\":8,\"max_height\":0.5}}",
    });
    _ = try ops.spawn(.{
        .name = "Swarm",
        .components_json = "{\"Transform\":{\"position\":[0,5,0]},\"Crowd\":{\"capacity\":64,\"region_size\":24,\"cell_size\":2,\"health\":10,\"speed\":4,\"max_slope\":2.0}}",
    });
    try ops.saveScene("scenes/main.json");

    try ops.setPlayState(.playing);
    try ops.step(3);

    const planet_check = try box.evalText(
        \\local g = zigame.planet.ground(0, 8, 0)
        \\assert(g ~= nil)
        \\local b = zigame.planet.biome(g.x, g.y, g.z)
        \\assert(b ~= nil and b >= 0 and b <= 7)
        \\local n = zigame.planet.normal(g.x, g.y, g.z)
        \\assert(n ~= nil and n.y > 0.2)
        \\zigame.planet.dig_box({x=8, y=g.y, z=8}, {x=2, y=2, z=2})
        \\assert(zigame.planet.density(8, g.y, 8) > 0)
        \\zigame.planet.fill_box({x=8, y=g.y, z=8}, {x=2, y=2, z=2})
        \\assert(zigame.planet.density(8, g.y, 8) < 0)
        \\return g.y
    , true);
    defer allocator.free(planet_check);
    const ground_y = try std.fmt.parseFloat(f32, planet_check);
    try expect(ground_y > 2.0 and ground_y < 9.0);

    const ro_biome = try box.evalText("return planet.biome(0, 5, 0) ~= nil", false);
    defer allocator.free(ro_biome);
    try expect(std.mem.eql(u8, ro_biome, "true"));

    const crowd_setup = try box.evalText(
        \\local s = zigame.world.find("Swarm")
        \\assert(zigame.crowd.spawn(s, 3, {x=4, y=5, z=0}, 0.5) == 3)
        \\assert(zigame.crowd.set_target(s, {x=7, z=0}))
        \\local f_east = zigame.crowd.flow_at(s, {x=4, z=0})
        \\assert(f_east ~= nil and f_east.x > 0.8)
        \\assert(zigame.crowd.set_target(s, {x=-7, z=0}))
        \\local f_west = zigame.crowd.flow_at(s, {x=4, z=0})
        \\assert(f_west ~= nil and f_west.x < -0.5)
        \\return true
    , true);
    allocator.free(crowd_setup);

    try ops.step(4);

    const crowd_check = try box.evalText(
        \\local s = zigame.world.find("Swarm")
        \\local high_hits = zigame.crowd.in_radius(s, {x=4, y=25, z=0}, 3)
        \\assert(#high_hits == 0)
        \\local near = zigame.crowd.nearest(s, {x=4, y=5, z=0}, 10)
        \\assert(near ~= nil)
        \\assert(zigame.crowd.damage_unit(s, near.id, 4))
        \\local damaged = zigame.crowd.unit(s, near.id)
        \\assert(damaged ~= nil and math.abs(damaged.health - 6) < 0.01)
        \\assert(zigame.crowd.damage_unit(s, near.id, 10))
        \\return near.y
    , true);
    defer allocator.free(crowd_check);
    const unit_y = try std.fmt.parseFloat(f32, crowd_check);
    try expectApproxEqAbs(ground_y, unit_y, 2.5);

    try ops.step(5);
    const deaths_text = try box.evalText("return vars.deaths", false);
    defer allocator.free(deaths_text);
    try expect(std.mem.eql(u8, deaths_text, "1"));

    const cleared_text = try box.evalText("local s = zigame.world.find('Swarm'); return zigame.crowd.clear(s)", true);
    defer allocator.free(cleared_text);
    try expect(std.mem.eql(u8, cleared_text, "2"));
    try ops.step(3);
    const deaths_after_clear = try box.evalText("return vars.deaths", false);
    defer allocator.free(deaths_after_clear);
    try expect(std.mem.eql(u8, deaths_after_clear, "1"));
}

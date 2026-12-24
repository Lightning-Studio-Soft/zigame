//! **A chunk that fails changes nothing** (docs/SCRIPTING.md → "The agent's
//! Lua", `lua_take_back.zig`): whatever the agent's chunk did before its error
//! (spawned, destroyed, reparented, changed, pushed a body, showed a screen) is
//! taken back, stopped and while the game plays, so the chunk sent again makes
//! each thing once and a running game goes on as if it had never run.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const lua_take_back = @import("lua_take_back.zig");
const ops_mod = @import("ops.zig");
const serialization = @import("../scene/serialization.zig");
const steady_memory = @import("../util/steady_memory.zig");

const Game = @import("action_play_tests.zig").Game;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A ground, a ball three metres up, a lamp on a table, and a Game whose coins
/// go up by one at every `bell`; one screen, `menu`.
const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Stage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Lua", .{ .git = false });
        project.deinit();
        const menu = try std.fs.path.join(allocator, &.{ root, "ui", "menu.json" });
        defer allocator.free(menu);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(menu).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = menu, .data =
            \\{"zigame_scene":1,"entities":[
            \\ {"id":0,"name":"Root","parent":null,"components":{"Screen":{"name":"menu"},"Panel":{}}},
            \\ {"id":1,"name":"Title","parent":0,"components":{"Text":{"text":"Start"}}}]}
        });
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        _ = try ops.spawn(.{ .name = "Ground", .components_json =
            \\{"Transform":{"position":[0,0,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"plane"}}
        });
        _ = try ops.spawn(.{ .name = "Ball", .components_json =
            \\{"Transform":{"position":[0,3,0]},"MeshRenderer":{"mesh":"sphere","material":"red"},"RigidBody":{"motion":"dynamic","restitution":0.8},"Collider":{"shape":"sphere","radius":0.5}}
        });
        const table = try ops.spawn(.{ .name = "Table", .components_json =
            \\{"Transform":{"position":[4,1,0]}}
        });
        _ = try ops.spawn(.{ .name = "Lamp", .parent = table, .components_json =
            \\{"Transform":{"position":[0,1,0]}}
        });
        _ = try ops.spawn(.{ .name = "Game", .components_json =
            \\{"Transform":{"position":[0,-50,0]},"Variables":{"vars":[{"name":"coins","number":0}]},
            \\ "Trigger":{"size":[1,1,1],"reactions":[{"on":"custom","event":"bell","do":"add_to_variable","target":"coins","value":"1"}]},
            \\ "Screens":{"screens":[{"name":"menu"}]}}
        });
        try ops.saveScene("scenes/main.json");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Stage) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The whole world as a scene file says it: names, parents, order, every
    /// component. Caller frees.
    fn scene(self: *Stage) ![]u8 {
        return serialization.worldToJson(allocator, &self.session.world, &self.session.registry);
    }

    /// Play for `frames` steps.
    fn play(self: *Stage, frames: u32) !void {
        try self.session.ops().setPlayState(.playing);
        try self.session.ops().step(frames);
    }

    fn agentRuns(self: *Stage, source: []const u8) !api.RunLuaResult {
        return self.session.agentOps().runLua(allocator, .{ .source = source });
    }
};

/// The chunk stopped where the test meant it to: `where` is `run_lua:13:`.
fn expectStopped(result: *const api.RunLuaResult, where: []const u8) !void {
    if (std.mem.startsWith(u8, result.err, where)) return;
    std.debug.print("expected the chunk to stop at {s}, got \"{s}\"\n", .{ where, result.err });
    return error.TestUnexpectedResult;
}

/// Spawns, dresses, reparents both ways, changes, adds, removes, destroys.
const changes_everything =
    \\local world = zigame.world
    \\local ball, lamp, stand = world.find("Ball"), world.find("Lamp"), world.find("Table")
    \\local coin = world.spawn("Coin")
    \\coin:add("Transform", { position = { x = 1, y = 2, z = 3 } })
    \\lamp:set_parent(nil)
    \\stand:set_parent(ball)
    \\ball:set("MeshRenderer", { material = "gold" })
    \\ball:add("Spinner", { degrees_per_second = 90 })
    \\ball:remove("Collider")
    \\zigame.vars.set("coins", 7)
    \\world.destroy(world.find("Ground"))
    \\world.spawn("Stand")
    \\
;
const stops = "world.find('Nobody'):set('Transform', {})\n";

test "a chunk that fails leaves the stopped scene as it was, and the same chunk sent again makes each thing once" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const scene = try stage.scene();
    defer allocator.free(scene);
    const digest = session.stateDigest();

    var failed = try stage.agentRuns(changes_everything ++ stops);
    defer failed.deinit();
    try expectStopped(&failed, "run_lua:13:");
    const after = try stage.scene();
    defer allocator.free(after);
    try expectEqualStrings(scene, after);
    try expectEqual(digest, session.stateDigest());

    // Corrected and sent again: one coin, not two.
    const before = session.world.entityCount();
    var again = try stage.agentRuns(changes_everything);
    defer again.deinit();
    try expectEqualStrings("", again.err);
    try expectEqual(before + 1, session.world.entityCount());
}

test "a chunk that fails while the game plays leaves it running as if the chunk had never been sent" {
    var stage = try Stage.init();
    defer stage.deinit();
    var untouched = try Stage.init();
    defer untouched.deinit();
    const scene = try stage.scene();
    defer allocator.free(scene);
    try stage.play(45);
    try untouched.play(45);
    try expectEqual(untouched.session.stateDigest(), stage.session.stateDigest());

    var failed = try stage.agentRuns(changes_everything ++
        \\zigame.physics.apply_impulse(ball, 0, 40, 0)
        \\zigame.physics.set_velocity(ball, { x = 5, y = 9, z = 0 })
        \\zigame.physics.set_gravity({ x = 0, y = 30, z = 0 })
        \\zigame.time.set_scale(4)
        \\zigame.emit("bell")
        \\math.random()
        \\
    ++ stops);
    defer failed.deinit();
    try expectStopped(&failed, "run_lua:19:");
    try expectEqual(untouched.session.stateDigest(), stage.session.stateDigest());
    try expectEqual(@as(f32, 1), stage.session.time_scale);

    // Every step after it is the step it would have been.
    for (0..60) |step| {
        try stage.session.ops().step(1);
        try untouched.session.ops().step(1);
        if (untouched.session.stateDigest() == stage.session.stateDigest()) continue;
        std.debug.print("the game went another way {d} step(s) after the chunk that failed\n", .{step + 1});
        return error.TestUnexpectedResult;
    }
    try stage.session.ops().setPlayState(.stopped);
    const stopped = try stage.scene();
    defer allocator.free(stopped);
    try expectEqualStrings(scene, stopped);
}

test "keep_changes keeps what a chunk did before it failed, as a person's own door always does" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    var kept = try session.agentOps().runLua(allocator, .{ .source = "zigame.world.spawn('Half')\nerror('stop')", .keep_changes = true });
    defer kept.deinit();
    try expect(kept.err.len > 0);
    try expectEqual(@as(?u32, null), kept.taken_back);
    try expectEqual(@as(usize, 1), kept.changes.len);
    try expect(session.findEntityByName("Half") != null);

    var typed = try session.ops().runLua(allocator, .{ .source = "zigame.world.spawn('Typed')\nerror('stop')" });
    defer typed.deinit();
    try expectEqual(@as(?u32, null), typed.taken_back);
    try expectEqual(@as(usize, 1), typed.changes.len);
    try expect(session.findEntityByName("Typed") != null);
}

test "the answer counts what was taken back and names the calls whose effect left the game" {
    var stage = try Stage.init();
    defer stage.deinit();
    var failed = try stage.agentRuns(
        \\zigame.world.find("Ball"):set("MeshRenderer", { material = "gold" })
        \\zigame.world.spawn("Half")
        \\zigame.save.write("slot")
        \\zigame.audio.stop_all()
        \\zigame.save.write("slot")
        \\error("stop")
    );
    defer failed.deinit();
    try expectEqual(@as(?u32, 2), failed.taken_back);
    try expectEqual(@as(usize, 0), failed.changes.len);
    try expectEqual(@as(usize, 2), failed.not_taken_back.len);
    try expectEqualStrings("zigame.save.write", failed.not_taken_back[0]);
    try expectEqualStrings("zigame.audio.stop_all", failed.not_taken_back[1]);

    // One that finishes has nothing to say about it, and one that never ran
    // (a typing error) had nothing to take back.
    var fine = try stage.agentRuns("zigame.save.write('slot') zigame.world.spawn('Whole')");
    defer fine.deinit();
    try expectEqual(@as(?u32, null), fine.taken_back);
    try expectEqual(@as(usize, 0), fine.not_taken_back.len);
    var unread = try stage.agentRuns("zigame.world.spawn('Never'");
    defer unread.deinit();
    try expectEqual(@as(?u32, 0), unread.taken_back);
}

test "what the session itself holds comes back and is not named; a call the take-back does not know is" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.play(2);
    const session = stage.session;
    var failed = try stage.agentRuns(
        \\local ball = zigame.world.find("Ball")
        \\zigame.time.set_scale(0.5)
        \\zigame.input.set_cursor_locked(true)
        \\zigame.input.set_cursor_visible(false)
        \\zigame.input.local_players(2)
        \\zigame.input.leave(2)
        \\zigame.input.join()
        \\zigame.input.move_controller(1, 2)
        \\zigame.scene.set_persistent(ball, true)
        \\zigame.scene.load("scenes/main.json")
        \\zigame.scene.unload("scenes/main.json")
        \\zigame.levels.start(1)
        \\zigame.levels.complete()
        \\zigame.levels.leave()
        \\zigame.save.read("slot")
        \\zigame.ui.show("menu")
        \\zigame.ui.set_text("menu", "Title", "Go")
        \\zigame.ui.set_image("menu", "Title", "assets/none.png")
        \\zigame.ui.set_bar("menu", "Title", 1)
        \\zigame.ui.set_visible("menu", "Title", false)
        \\zigame.ui.set_focus("menu", "Title")
        \\zigame.ui.toggle("menu")
        \\zigame.ui.hide("menu")
        \\zigame.ui.set_items("things", { { name = "Lamp" } })
        \\zigame.ui.add_item("things", { name = "Rope" })
        \\zigame.ui.update_item("things", 1, { name = "Oil" })
        \\zigame.ui.remove_item("things", 2)
        \\zigame.ui.clear_items("things")
        \\zigame.ui.fade(0.5)
        \\zigame.emit("bell")
        \\zigame.app.quit()
        \\error("stop")
    );
    defer failed.deinit();
    try expectStopped(&failed, "run_lua:32:");
    for (failed.not_taken_back) |name| std.debug.print("named: {s}\n", .{name});
    try expectEqual(@as(usize, 0), failed.not_taken_back.len);
    try expectEqual(@as(f32, 1), session.time_scale);
    try expect(!session.quit_requested and !session.cursor_locked and session.cursor_visible);
    try expectEqual(@as(u8, 0), session.pending_scene_count);
    try expectEqual(@as(u8, 0), session.pending_save_load_len);
    try expectEqual(@as(usize, 0), session.screens.shown().len);
    try expect(session.screen_state.tables.find("things") == null);

    // One added later is named until someone has made sure that it comes back.
    try expectEqual(true, lua_take_back.isLasting(session, "zigame.weather.set"));
    try expectEqual(true, lua_take_back.isLasting(session, "zigame.ui.shake"));
    try expectEqual(false, lua_take_back.isLasting(session, "zigame.physics.set_gravity"));
}

test "a context a failed chunk turned on is off again, and one it turned off is on" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try Game.writeInput(&session.project,
        \\{ "contexts": [{ "name": "on_foot", "on": true }, { "name": "driving" }],
        \\  "gas": { "keys": ["W"], "contexts": ["driving"] }, "walk": { "keys": ["W"], "contexts": ["on_foot"] } }
    );
    session.reloadInputMap();
    _ = try session.ops().spawn(.{ .name = "Driver", .components_json = "{\"PlayerSlot\":{\"slot\":1}}" });
    try stage.play(2);
    var failed = try stage.agentRuns(
        \\zigame.input.enter_context("driving")
        \\zigame.input.leave_context("on_foot")
        \\assert(zigame.input.in_context("driving") and not zigame.input.in_context("on_foot"))
        \\error("stop")
    );
    defer failed.deinit();
    try expectStopped(&failed, "run_lua:4:");
    try expectEqual(@as(usize, 0), failed.not_taken_back.len);
    var after = try stage.agentRuns("return tostring(zigame.input.in_context('driving')) .. tostring(zigame.input.in_context('on_foot'))");
    defer after.deinit();
    try expectEqualStrings("\"falsetrue\"", after.value_json);
}

test "a screen a failed chunk hid, wrote on or showed is as it was" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try stage.play(2);
    var ready = try stage.agentRuns("zigame.ui.show('menu') zigame.ui.set_text('menu', 'Title', 'Ready')");
    defer ready.deinit();
    try expectEqualStrings("", ready.err);
    try session.ops().step(1);
    const before = try serialization.worldToJson(allocator, &session.screens.find("menu").?.world, &session.registry);
    defer allocator.free(before);

    var hidden = try stage.agentRuns("zigame.ui.set_text('menu', 'Title', 'Broken') zigame.ui.hide('menu') error('stop')");
    defer hidden.deinit();
    const menu = session.screens.find("menu") orelse return error.TheScreenStayedHidden;
    const after = try serialization.worldToJson(allocator, &menu.world, &session.registry);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expectEqual(@as(usize, 1), session.screens.shown().len);
    // It goes on as a screen: hidden and shown again by the next chunk.
    try session.ops().step(2);
    var off = try stage.agentRuns("zigame.ui.hide('menu')");
    defer off.deinit();
    try expectEqual(@as(usize, 0), session.screens.shown().len);
    var shown = try stage.agentRuns("zigame.ui.show('menu') error('stop')");
    defer shown.deinit();
    try expectEqual(@as(usize, 0), session.screens.shown().len);
}

test "a crowd's units, its target and a crowd made anew in a failed chunk are as they were, and march on alike" {
    var stage = try Stage.init();
    defer stage.deinit();
    var untouched = try Stage.init();
    defer untouched.deinit();
    for ([_]*Stage{ &stage, &untouched }) |each| {
        each.session.crowds.threads = 2;
        for ([_][]const u8{ "Horde", "Flock" }) |name| {
            _ = try each.session.ops().spawn(.{ .name = name, .components_json =
                \\{"Transform":{},"Crowd":{"capacity":60,"region_size":40,"spawn_at_start":12,"spawn_radius":4,"speed":3}}
            });
        }
        try each.play(10);
        var sent = try each.agentRuns("zigame.crowd.set_target(zigame.world.find('Horde'), { x = 8, y = 0, z = 8 })");
        defer sent.deinit();
        try expectEqualStrings("", sent.err);
        try each.session.ops().step(10);
    }
    const session = stage.session;
    try expectEqual(untouched.session.stateDigest(), session.stateDigest());

    var failed = try stage.agentRuns(
        \\local horde, flock = zigame.world.find("Horde"), zigame.world.find("Flock")
        \\zigame.crowd.spawn(horde, 20)
        \\zigame.crowd.damage(horde, { x = 0, y = 0, z = 0 }, 3, 1000)
        \\zigame.crowd.set_target(horde, { x = -8, y = 0, z = -8 })
        \\flock:remove("Crowd")
        \\local third = zigame.world.spawn("Third")
        \\third:add("Transform")
        \\third:add("Crowd", { capacity = 8 })
        \\zigame.crowd.spawn(third, 4)
        \\flock:add("Crowd", { capacity = 60, region_size = 40, spawn_at_start = 12, spawn_radius = 4, speed = 3 })
        \\zigame.crowd.spawn(flock, 5)
        \\error("stop")
    );
    defer failed.deinit();
    try expectStopped(&failed, "run_lua:12:");
    try expectEqual(@as(usize, 2), session.crowds.count());
    try expectEqual(untouched.session.stateDigest(), session.stateDigest());
    for (0..90) |step| {
        try session.ops().step(1);
        try untouched.session.ops().step(1);
        if (untouched.session.stateDigest() == session.stateDigest()) continue;
        std.debug.print("the crowds went another way {d} step(s) after the chunk that failed\n", .{step + 1});
        return error.TestUnexpectedResult;
    }
}

test "where there is no memory to take a chunk back, the scene is what the chunk left, and the answer says so" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    // The ids of twenty things gone one after another are twenty single ids to
    // the world and one run to the way back, which asks for a run's room.
    var gone: [20]api.Entity = undefined;
    for (&gone) |*entity| entity.* = try session.world.createEntity();
    for (gone) |entity| session.world.destroyEntity(entity);
    var none = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    const real = session.world.entities.allocator;
    session.world.entities.allocator = none.allocator();
    defer session.world.entities.allocator = real;

    var failed = try stage.agentRuns(changes_everything ++ "error('stop')");
    defer failed.deinit();
    try expect(none.has_induced_failure);
    try expect(std.mem.indexOf(u8, failed.err, "stop") != null and std.mem.indexOf(u8, failed.err, "it stays") != null);
    try expectEqual(@as(?u32, null), failed.taken_back);
    try expect(failed.changes.len > 0);
    try expect(session.findEntityByName("Coin") != null and session.findEntityByName("Lamp") != null);
    try expect(session.findEntityByName("Ground") == null);

    // With memory again the next one goes back to there.
    session.world.entities.allocator = real;
    const left = try stage.scene();
    defer allocator.free(left);
    var second = try stage.agentRuns("zigame.world.destroy(zigame.world.find('Coin')) error('stop')");
    defer second.deinit();
    try expectEqual(@as(?u32, 1), second.taken_back);
    const again = try stage.scene();
    defer allocator.free(again);
    try expectEqualStrings(left, again);
}

test "a save a chunk reads while the game plays changes the running game, never the scene" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const ops = session.ops();
    var marked = try stage.agentRuns("zigame.world.find('Ball'):add('Persist', {})");
    marked.deinit();
    const scene = try stage.scene();
    defer allocator.free(scene);
    for ([_][]const u8{ "", "zigame.world.find('Lamp'):set('Transform', { position = { x = 0, y = 2, z = 0 } }) " }) |own| {
        try stage.play(30);
        const ball = session.findEntityByName("Ball").?;
        const saved_at = session.world.getComponent(ball, components.Transform).?.position[1];
        try expect(saved_at < 2.9);
        var wrote = try stage.agentRuns("return zigame.save.write('slot')");
        defer wrote.deinit();
        try expectEqualStrings("true", wrote.value_json);
        try ops.step(30);
        const source = try std.mem.concat(allocator, u8, &.{ own, "return zigame.save.read('slot')" });
        defer allocator.free(source);
        var read = try stage.agentRuns(source);
        defer read.deinit();
        try expectEqualStrings("true", read.value_json);
        try std.testing.expectApproxEqAbs(saved_at, session.world.getComponent(ball, components.Transform).?.position[1], 0.001);
        // The answer has the ball, and counts it to the running game.
        const kept: u32 = if (own.len > 0) 1 else 0;
        try expectEqual(kept, read.kept);
        try expect(read.running_only > 0);
        try expectEqual(read.changes.len, read.kept + read.running_only);
        try ops.setPlayState(.stopped);
        const after = try stage.scene();
        defer allocator.free(after);
        if (own.len == 0) {
            try expectEqualStrings(scene, after);
        } else {
            const now = session.findEntityByName("Ball").?;
            try expectEqual(@as(f32, 3), session.world.getComponent(now, components.Transform).?.position[1]);
            const lamp = session.findEntityByName("Lamp").?;
            try expectEqual(@as(f32, 2), session.world.getComponent(lamp, components.Transform).?.position[1]);
        }
    }
}

test "a save a chunk asks for is loaded once it has finished, and never by one that fails" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    var saved = try stage.agentRuns("zigame.vars.set('coins', 5) zigame.save.write('slot') zigame.vars.set('coins', 9)");
    defer saved.deinit();
    try expectEqualStrings("", saved.err);

    var failed = try stage.agentRuns("zigame.save.read('slot') error('stop')");
    defer failed.deinit();
    try expectEqual(@as(f64, 9), components.variables_mod.getNumber(&session.world, "coins").?);
    try expectEqual(@as(u8, 0), session.pending_save_load_len);

    var loaded = try stage.agentRuns("return zigame.save.read('slot')");
    defer loaded.deinit();
    try expectEqualStrings("true", loaded.value_json);
    try expectEqual(@as(f64, 5), components.variables_mod.getNumber(&session.world, "coins").?);
    try expect(loaded.changes.len > 0);
}

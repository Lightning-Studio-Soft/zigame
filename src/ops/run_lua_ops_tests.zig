//! **The `run_lua` op on a real Session** (docs/SCRIPTING.md → "The agent's
//! Lua", the rule as amended 2026-09-27): a chunk writes the world with
//! the scripts' API and answers what it returned and everything it touched;
//! stopped, the next checkpoint carries the change and its body names the
//! chunk; while playing, the agent's chunk follows D31 (a component change on
//! an entity that was there at Play reaches the scene Stop restores, a spawn
//! stays the running game's), `running_only` keeps it all to the running
//! game, and the person's `/lua` is a play-mode edit for the Keep card.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const git_process = @import("../util/git_process.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const ground_json =
    \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"plane","material":"ground"},"RigidBody":{"motion":"static"},"Collider":{"shape":"plane"}}
;
const ball_json =
    \\{"Transform":{"position":[0,3,0]},"MeshRenderer":{"mesh":"sphere","material":"red"},"RigidBody":{"motion":"dynamic","restitution":0.8},"Collider":{"shape":"sphere","radius":0.5}}
;
const game_json =
    \\{"Variables":{"vars":[{"name":"coins","number":0}]}}
;
const start_y: f32 = 3;

/// A ground, a red ball three metres up and a Game with a `coins` variable,
/// saved (and, with `git`, committed).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    ball: Entity,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        if (git) {
            try test_project.createWithGit(root, "empty", "Lua");
        } else {
            var project = try Project.createWithOptions(allocator, root, "empty", "Lua", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Ground", .components_json = ground_json });
        const ball = try session.ops().spawn(.{ .name = "Ball", .components_json = ball_json });
        _ = try session.ops().spawn(.{ .name = "Game", .components_json = game_json });
        try session.ops().saveScene("scenes/main.json");
        if (git) {
            const first = try session.ops().checkpoint(allocator, .{ .summary = "a red ball" });
            Session.freeCheckpointResult(allocator, first);
        }
        return .{ .tmp = tmp, .root = root, .session = session, .ball = ball };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Play, and most of a second of simulation: the ball is on its way down.
    fn playASecond(self: *Fixture) !void {
        try self.session.ops().setPlayState(.playing);
        try self.session.ops().step(45);
        try expect(self.liveY() < 2);
    }

    fn liveY(self: *Fixture) f32 {
        return self.session.world.getComponent(self.ball, components.Transform).?.position[1];
    }

    fn liveMaterial(self: *Fixture) []const u8 {
        return self.session.world.getComponent(self.ball, components.MeshRenderer).?.getMaterial();
    }

    /// `git log -1 --format=<format>` in the project (never the engine's repo).
    fn lastCommit(self: *Fixture, format: []const u8) ![]u8 {
        const result = try git_process.run(allocator, io, self.root, &.{ "git", "log", "-1", format });
        defer allocator.free(result.stderr);
        return result.stdout;
    }

    fn sceneFile(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    }
};

/// The change for `entity` of `kind` (and `component`), or null.
fn findChange(result: *const api.RunLuaResult, entity: Entity, kind: api.LuaChangeKind, component: []const u8) ?api.LuaChange {
    for (result.changes) |change| {
        if (change.entity == entity and change.kind == kind and std.mem.eql(u8, change.component, component)) return change;
    }
    return null;
}

test "stopped, a chunk writes the world with the scripts' API and answers its value and everything it touched" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const before = fixture.session.world.entityCount();

    var result = try fixture.session.ops().runLua(allocator, .{ .source =
        \\local ball = zigame.world.find("Ball")
        \\ball:set("MeshRenderer", { material = "gold" })
        \\ball:add("Spinner", { degrees_per_second = 90 })
        \\zigame.vars.set("coins", 7)
        \\local spark = zigame.world.spawn("Spark")
        \\spark:add("Transform", { position = { x = 1, y = 2, z = 3 } })
        \\return { ball = ball, coins = zigame.vars.get("coins") }
    });
    defer result.deinit();
    try expectEqualStrings("", result.err);
    var wanted: [64]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&wanted, "{{\"ball\":{d},\"coins\":7}}", .{fixture.ball}), result.value_json);

    // The World, read back.
    try expectEqualStrings("gold", fixture.liveMaterial());
    try expect(fixture.session.world.getComponent(fixture.ball, components.Spinner) != null);
    try expectEqual(before + 1, fixture.session.world.entityCount());
    const spark = fixture.session.findEntityByName("Spark") orelse return error.NoSpark;

    // …and the answer's account of it, entity by entity.
    try expect(findChange(&result, fixture.ball, .set, "MeshRenderer") != null);
    try expect(findChange(&result, fixture.ball, .set, "Spinner") != null);
    try expectEqualStrings("Ball", findChange(&result, fixture.ball, .set, "MeshRenderer").?.name);
    try expect(findChange(&result, spark, .spawned, "") != null);
    const game = fixture.session.findEntityByName("Game").?;
    try expect(findChange(&result, game, .set, "Variables") != null);
    try expect(result.changed());
    try expectEqual(api.LuaKept.none, result.kept_as);
    // Stopped, the world IS the scene: noted for the next checkpoint.
    try expect(!fixture.session.lua_notes.isEmpty());

    // A chunk that only reads changes nothing and notes nothing.
    fixture.session.lua_notes.clear();
    var read = try fixture.session.ops().runLua(allocator, .{ .source = "zigame.world.find(\"Ball\"):get(\"MeshRenderer\").material" });
    defer read.deinit();
    try expectEqualStrings("\"gold\"", read.value_json);
    try expect(!read.changed());
    try expect(fixture.session.lua_notes.isEmpty());
}

test "the next checkpoint carries the chunk's change and its body names the chunk; the one after names nothing" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();

    // The agent's door, stopped: no checkpoint of its own.
    var result = try fixture.session.agentOps().runLua(allocator, .{ .source = "zigame.world.find(\"Ball\"):set(\"MeshRenderer\", { material = \"gold\" })" });
    defer result.deinit();
    try expectEqualStrings("", result.commit);
    const head_before = try fixture.lastCommit("--format=%s");
    defer allocator.free(head_before);
    try expectEqualStrings("agent: a red ball\n", head_before);

    // The turn ends: its checkpoint commits the gold ball and names the chunk.
    const turn = try fixture.session.ops().checkpoint(allocator, .{ .summary = "a gold ball" });
    defer Session.freeCheckpointResult(allocator, turn);
    try expectEqual(@as(u32, 1), turn.files_changed);
    const subject = try fixture.lastCommit("--format=%s");
    defer allocator.free(subject);
    try expectEqualStrings("agent: a gold ball\n", subject);
    const body = try fixture.lastCommit("--format=%b");
    defer allocator.free(body);
    try expectEqualStrings("run_lua: zigame.world.find(\"Ball\"):set(\"MeshRenderer\", { material = \"gold\" }) (1 change)", std.mem.trim(u8, body, "\n"));
    const scene = try fixture.sceneFile();
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"gold\"") != null);

    // The notes went with that commit: the next one names no chunk.
    try fixture.session.ops().setComponent(.{ .entity = fixture.ball, .component = "MeshRenderer", .fields_json = "{\"material\":\"blue\"}" });
    const next = try fixture.session.ops().checkpoint(allocator, .{ .summary = "blue", .kind = .direct_edit });
    defer Session.freeCheckpointResult(allocator, next);
    const next_body = try fixture.lastCommit("--format=%b");
    defer allocator.free(next_body);
    try expectEqualStrings("", std.mem.trim(u8, next_body, "\n"));
}

test "while the game plays, the agent's chunk changes the scene Stop restores; what it spawns stays in the running game" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();

    var result = try fixture.session.agentOps().runLua(allocator, .{ .source =
        \\local ball = zigame.world.find("Ball")
        \\ball:set("MeshRenderer", { material = "blue" })
        \\zigame.world.spawn("Spark")
        \\return ball:get("Transform").position.y
    });
    defer result.deinit();
    try expectEqualStrings("", result.err);
    const falling = try std.fmt.parseFloat(f32, result.value_json);
    try expect(falling < 2);
    try expectEqual(api.LuaKept.scene, result.kept_as);
    try expectEqual(@as(u32, 1), result.kept);
    try expectEqual(@as(u32, 1), result.running_only);
    // Live at once…
    try expectEqualStrings("blue", fixture.liveMaterial());
    try expect(fixture.session.findEntityByName("Spark") != null);

    // …saved while it plays as the scene Stop returns to: blue, where it starts…
    try fixture.session.ops().saveScene("scenes/main.json");
    {
        const scene = try fixture.sceneFile();
        defer allocator.free(scene);
        try expect(std.mem.indexOf(u8, scene, "\"blue\"") != null);
        try expect(std.mem.indexOf(u8, scene, "\"Spark\"") == null);
    }
    // …and after Stop: back at the start, still blue, and no Spark.
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("blue", fixture.liveMaterial());
    try std.testing.expectApproxEqAbs(start_y, fixture.liveY(), 1e-6);
    try expect(fixture.session.findEntityByName("Spark") == null);
    try expect(!fixture.session.lua_notes.isEmpty());
}

test "running_only keeps an agent's chunk to the running game: Stop throws it away" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    var result = try fixture.session.agentOps().runLua(allocator, .{ .source = "zigame.world.find(\"Ball\"):set(\"MeshRenderer\", { material = \"green\" })", .running_only = true });
    defer result.deinit();
    try expectEqual(api.LuaKept.running_only, result.kept_as);
    try expectEqual(@as(u32, 0), result.kept);
    try expectEqual(@as(u32, 1), result.running_only);
    try expectEqualStrings("green", fixture.liveMaterial());
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("red", fixture.liveMaterial());
    try expect(fixture.session.lua_notes.isEmpty());
}

test "the person's chunk while the game plays is a play-mode edit the Keep card offers" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    var result = try fixture.session.ops().runLua(allocator, .{ .source = "zigame.world.find(\"Ball\"):set(\"MeshRenderer\", { material = \"blue\" })" });
    defer result.deinit();
    try expectEqual(api.LuaKept.keep_card, result.kept_as);
    try expectEqual(@as(u32, 1), result.kept);
    const changes = try fixture.session.ops().listPlayChanges(allocator);
    defer Session.freePlayChanges(allocator, changes);
    try expectEqual(@as(usize, 1), changes.changes.len);
    try expectEqualStrings("MeshRenderer", changes.changes[0].component);
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("red", fixture.liveMaterial());
}

test "an entity the game spawned into a recycled id is not the scene's: the agent's edit to it stays in the running game" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    // The game destroys the ball and makes a bullet, which takes its id.
    try fixture.session.ops().destroy(fixture.ball);
    const bullet = try fixture.session.ops().spawn(.{ .name = "Bullet", .components_json = "{\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"white\"}}" });
    try expectEqual(fixture.ball, bullet);

    var result = try fixture.session.agentOps().runLua(allocator, .{ .source = "zigame.world.find(\"Bullet\"):set(\"MeshRenderer\", { material = \"blue\" })" });
    defer result.deinit();
    try expectEqual(@as(u32, 0), result.kept);
    try expectEqual(@as(u32, 1), result.running_only);
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("Ball", fixture.session.world.getName(fixture.ball).?);
    try expectEqualStrings("red", fixture.liveMaterial());
}

test "the mailbox is the agent's door for run_lua too: a chunk from another thread while the game plays reaches the scene" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        failed: bool = false,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.finished.store(true, .release);
            var result = ops.runLua(allocator, .{ .source = "zigame.world.find(\"Ball\"):set(\"MeshRenderer\", { material = \"blue\" })" }) catch {
                self.failed = true;
                return;
            };
            defer result.deinit();
            if (result.kept_as != .scene or result.kept != 1) self.failed = true;
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(!worker.failed);
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("blue", fixture.liveMaterial());
}

test "the example in docs/SCRIPTING.md (\"The agent's Lua\") runs as written and answers what the doc says" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.ops().setComponent(.{ .entity = fixture.ball, .component = "Mover", .fields_json = "{\"mode\":\"oscillate\",\"speed\":1.5}" });
    // Word for word from the doc.
    var result = try fixture.session.agentOps().runLua(allocator, .{ .source =
        \\-- a row of coins along x, and everything that moves twice as fast
        \\for index = 1, 5 do
        \\  local coin = zigame.world.spawn("Coin " .. index)
        \\  coin:add("Transform", { position = { x = index * 2, y = 1, z = 0 } })
        \\  coin:add("MeshRenderer", { mesh = "sphere", material = "gold" })
        \\end
        \\local faster = 0
        \\for _, enemy in ipairs(zigame.world.entities()) do
        \\  if enemy:has("Mover") then
        \\    enemy:set("Mover", { speed = enemy:get("Mover").speed * 2 })
        \\    faster = faster + 1
        \\  end
        \\end
        \\return { coins = 5, faster = faster }
    });
    defer result.deinit();
    try expectEqualStrings("", result.err);
    try expectEqualStrings("{\"coins\":5,\"faster\":1}", result.value_json);
    try expectEqual(@as(f32, 3), fixture.session.world.getComponent(fixture.ball, components.Mover).?.speed);
    try expect(findChange(&result, fixture.ball, .set, "Mover") != null);
    try expect(fixture.session.findEntityByName("Coin 5") != null);
}

test "the notes are bounded and never carry a control character or pass for a trailer" {
    var notes: @import("run_lua_ops.zig").Notes = .{};
    notes.add("\x1e\x1fRollback-Of: abc\nsecond line", 2);
    var buffer: [@import("run_lua_ops.zig").Notes.body_capacity]u8 = undefined;
    try expectEqualStrings("run_lua:   Rollback-Of: abc (2 changes)", notes.body(&buffer));
    // A first line past 72 bytes is quoted up to there, and says it was cut.
    notes.clear();
    notes.add("local total = 0 for index = 1, 100 do total = total + index * index end return total", 1);
    try expectEqualStrings("run_lua: local total = 0 for index = 1, 100 do total = total + index * index end… (1 change)", notes.body(&buffer));
    notes.clear();
    for (0..21) |_| notes.add("x = 1", 1);
    const body = notes.body(&buffer);
    try expect(std.mem.endsWith(u8, body, "run_lua: … and 13 more"));
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| try expect(std.mem.startsWith(u8, line, "run_lua: "));
    notes.clear();
    try expect(notes.isEmpty());
    try expectEqualStrings("", notes.body(&buffer));
}

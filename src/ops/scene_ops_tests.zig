//! **Several scenes in one session** (docs/PROJECT_FORMAT.md ->
//! "Several scenes at once"), driven through the ops the editor, the CLI and
//! the agent share.
//!
//! The project every test opens is the shape the roadmap's gate describes: a
//! persistent start scene (`scenes/game.json`: the camera, the player, a HUD)
//! whose `SubScenes` list loads level one under it, a door in level one that
//! swaps it for level two behind a fade, and ids that collide on purpose —
//! every file numbers its entities from 0.
//!
//! Two hosts drive it the way they really do: the GAME host (`zigame run`,
//! a packaged game) ticks and, when a load stopped play, calls
//! `resumeGameAfterLoad`; the EDITOR host only ticks.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const scene_ops = @import("scene_ops.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const scene_set = @import("../scene/scene_set.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const game_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,8]},"Camera":{}}},
    \\{"id":1,"name":"Player","parent":null,"components":{"Transform":{"position":[0,0,0]},"Tag":{"value":"player"}WALKER}},
    \\{"id":2,"name":"Game","parent":null,"components":{"Screens":{"screens":[{"name":"hud","path":"ui/hud.json","show_on_start":true}]},"SubScenes":{"scenes":[{"path":"scenes/level1.json"}]}}}
    \\]}
;

/// A player that walks east through the door at 3 m/s once the game plays.
const walker =
    \\,"Mover":{"mode":"waypoints","speed":3,"loop":"once","points":[{"position":[0,0,0]},{"position":[8,0,0]}]}
;

const level1_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
    \\{"id":1,"name":"Door","parent":null,"components":{"Transform":{"position":[5,0,0]},"SceneLoader":{"scene":"scenes/level2.json","mode":"swap","fade":0.5,"fade_in":0.5,"fade_color":[0,0,0,1],"size":[1,1,1],"filter_tag":"player"}}},
    \\{"id":2,"name":"Crate","parent":0,"components":{"Transform":{"position":[0,1,0]}}}
    \\]}
;

const level2_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Floor","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
    \\{"id":1,"name":"Goal","parent":null,"components":{"Transform":{"position":[20,0,0]}}}
    \\]}
;

const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// Times the game host found play stopped after a frame and resumed it.
    resumes: usize = 0,

    const Options = struct {
        /// The player walks through the door once the game plays.
        walking: bool = false,
        /// Replace level one's door with a Trigger whose row loads level two
        /// additively (the reaction-row door).
        trigger_door: bool = false,
    };

    fn open(options: Options) !*Game {
        const self = try allocator.create(Game);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        {
            var project = try Project.createWithOptions(allocator, root, "empty", "Levels", .{ .git = false });
            defer project.deinit();
            const game = try std.mem.replaceOwned(u8, allocator, game_json, "WALKER", if (options.walking) walker else "");
            defer allocator.free(game);
            try writeCanonical(&project, "scenes/game.json", game);
            const trigger_door =
                \\{"zigame_scene":1,"entities":[
                \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
                \\{"id":1,"name":"Door","parent":null,"components":{"Transform":{"position":[5,0,0]},"Trigger":{"size":[1,1,1],"filter_tag":"player","once":true,"reactions":[{"on":"enter","do":"load_scene","target":"scenes/level2.json","value":"additive"}]}}},
                \\{"id":2,"name":"Crate","parent":0,"components":{"Transform":{"position":[0,1,0]}}}
                \\]}
            ;
            try writeCanonical(&project, "scenes/level1.json", if (options.trigger_door) trigger_door else level1_json);
            try writeCanonical(&project, "scenes/level2.json", level2_json);
            try project.setManifestKey(allocator, "default_scene", "\"scenes/game.json\"");
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        self.* = .{ .tmp = tmp, .root = root, .session = session };
        return self;
    }

    fn close(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn ops(self: *Game) api.Ops {
        return self.session.ops();
    }

    /// One `zigame run` frame: tick, then the host's "a load stopped play" branch.
    fn gameFrame(self: *Game) void {
        self.session.tick(Session.fixed_dt);
        if (self.session.play_state != .playing) {
            self.resumes += 1;
            self.session.resumeGameAfterLoad();
        }
    }

    /// One editor frame: the fixed step and nothing else.
    fn editorFrame(self: *Game) void {
        self.session.tick(Session.fixed_dt);
    }

    fn named(self: *Game, name: []const u8) ?Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            if (std.mem.eql(u8, self.session.world.getName(entity) orelse "", name)) return entity;
        }
        return null;
    }

    fn loaded(self: *Game, path: []const u8) bool {
        return self.session.scene_set.indexOf(path) != null;
    }

    fn read(self: *Game, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    fn put(self: *Game, rel: []const u8, text: []const u8) !void {
        try writeCanonical(&self.session.project, rel, text);
    }
};

/// Write `text` to `rel` in the canonical saved form, as the engine would.
fn writeCanonical(project: *const Project, rel: []const u8, text: []const u8) !void {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, text);
    const json = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(json);
    try saveWhole(project, rel, json);
}

/// Write `data` to `rel` as an editor saves a file: whole, through a file at the
/// root (which the watcher does not watch) renamed over it. The session's
/// watcher thread polls while a test writes, and a plain write is a truncate
/// then a write: a scan that landed between the two, on a loaded machine, saw
/// a broken half-file and counted one reload failure too many (2026-11-11).
fn saveWhole(project: *const Project, rel: []const u8, data: []const u8) !void {
    const io = std.testing.io;
    const path = try std.fs.path.join(allocator, &.{ project.root, rel });
    defer allocator.free(path);
    const staged = try std.fs.path.join(allocator, &.{ project.root, ".zigame-test-save" });
    defer allocator.free(staged);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = staged, .data = data });
    try std.Io.Dir.cwd().rename(staged, std.Io.Dir.cwd(), path, io);
}

// ─── Loading: the persistent scene and its levels ──────────────────────────

test "the start scene brings its SubScenes: the base keeps its ids, the level gets fresh ones" {
    const game = try Game.open(.{});
    defer game.close();
    try expect(game.loaded("scenes/game.json"));
    try expect(game.loaded("scenes/level1.json"));
    // The base's file ids are its live ids…
    try expectEqual(@as(?Entity, 1), game.named("Player"));
    // …and level one's 0, 1 and 2 are above them, in file order.
    try expectEqual(@as(?Entity, 3), game.named("Ground"));
    try expectEqual(@as(?Entity, 4), game.named("Door"));
    try expectEqual(@as(?Entity, 5), game.named("Crate"));
    // Its hierarchy came with it.
    try expectEqual(@as(?Entity, 3), game.session.world.getParent(5));
    // `get_entity` says which file each one is saved in, and its id there.
    const crate = try game.ops().getEntity(allocator, 5);
    defer Session.freeEntityDetail(allocator, crate);
    try expectEqualStrings("scenes/level1.json", crate.scene);
    try expectEqual(@as(?Entity, 2), crate.file_id);
    const player = try game.ops().getEntity(allocator, 1);
    defer Session.freeEntityDetail(allocator, player);
    try expectEqualStrings("scenes/game.json", player.scene);
    try expectEqual(@as(?Entity, 1), player.file_id);

    const list = try game.ops().listScenes(allocator);
    defer Session.freeSceneList(allocator, list);
    var saw_game = false;
    var saw_level = false;
    for (list) |row| {
        if (std.mem.eql(u8, row.path, "scenes/game.json")) {
            saw_game = true;
            try expect(row.loaded and row.base and row.active and row.start);
            try expectEqual(@as(u32, 3), row.entities);
        }
        if (std.mem.eql(u8, row.path, "scenes/level1.json")) {
            saw_level = true;
            try expect(row.loaded and !row.base and !row.active and !row.start);
            try expectEqual(@as(u32, 3), row.entities);
        }
        if (std.mem.eql(u8, row.path, "scenes/level2.json")) try expect(!row.loaded);
    }
    try expect(saw_game and saw_level);
}

test "every loaded scene saves back to its own file, byte-identical when untouched" {
    const game = try Game.open(.{});
    defer game.close();
    const before_game = try game.read("scenes/game.json");
    defer allocator.free(before_game);
    const before_level = try game.read("scenes/level1.json");
    defer allocator.free(before_level);
    // `save_scene` of each path, and the checkpoint's save-everything.
    try game.ops().saveScene("scenes/level1.json");
    try game.ops().saveScene("scenes/game.json");
    try scene_ops.saveAll(game.session);
    const after_game = try game.read("scenes/game.json");
    defer allocator.free(after_game);
    const after_level = try game.read("scenes/level1.json");
    defer allocator.free(after_level);
    try expectEqualStrings(before_game, after_game);
    try expectEqualStrings(before_level, after_level);
}

test "an edit to a level entity is written into the level's file under its file id" {
    const game = try Game.open(.{});
    defer game.close();
    const crate = game.named("Crate").?;
    try game.ops().setComponent(.{ .entity = crate, .component = "Transform", .fields_json = "{\"position\":[7,1,0]}" });
    try game.ops().saveScene("scenes/level1.json");
    const level = try game.read("scenes/level1.json");
    defer allocator.free(level);
    // Live id 5, file id 2.
    try expect(std.mem.indexOf(u8, level, "\"id\": 2,\n      \"name\": \"Crate\",\n      \"parent\": 0") != null);
    try expect(std.mem.indexOf(u8, level, "[7, 1, 0]") != null);
    const base = try game.read("scenes/game.json");
    defer allocator.free(base);
    try expect(std.mem.indexOf(u8, base, "Crate") == null);
}

test "set_active_scene sends a spawn into the level, saved with the level's next free id" {
    const game = try Game.open(.{});
    defer game.close();
    try game.ops().setActiveScene("scenes/level1.json");
    const barrel = try game.ops().spawn(.{ .name = "Barrel", .components_json = "{\"Transform\":{\"position\":[1,0,0]}}" });
    try expectEqual(@as(Entity, 6), barrel);
    try scene_ops.saveAll(game.session);
    const level = try game.read("scenes/level1.json");
    defer allocator.free(level);
    try expect(std.mem.indexOf(u8, level, "\"id\": 3,\n      \"name\": \"Barrel\"") != null);
    const base = try game.read("scenes/game.json");
    defer allocator.free(base);
    try expect(std.mem.indexOf(u8, base, "Barrel") == null);
    // Not loaded: refused, and the target is unchanged.
    try expectError(error.NotFound, game.ops().setActiveScene("scenes/level2.json"));
    const list = try game.ops().listScenes(allocator);
    defer Session.freeSceneList(allocator, list);
    for (list) |row| try expectEqual(std.mem.eql(u8, row.path, "scenes/level1.json"), row.active);
}

test "a duplicated level entity stays in the level, whatever the edit target" {
    const game = try Game.open(.{});
    defer game.close();
    const made = try game.ops().duplicate(allocator, &.{game.named("Door").?});
    defer allocator.free(made);
    try scene_ops.saveAll(game.session);
    const level = try game.read("scenes/level1.json");
    defer allocator.free(level);
    try expect(std.mem.indexOf(u8, level, "Door_2") != null);
    const base = try game.read("scenes/game.json");
    defer allocator.free(base);
    try expect(std.mem.indexOf(u8, base, "Door_2") == null);
}

test "additive, unload and the last scene: unload refuses to leave nothing, and the base hands on" {
    const game = try Game.open(.{});
    defer game.close();
    try game.ops().loadSceneWith(.{ .path = "scenes/level2.json", .mode = .additive });
    try expect(game.loaded("scenes/level2.json"));
    try expectEqual(@as(?Entity, 6), game.named("Floor"));
    // Loading it again adds nothing.
    try game.ops().loadSceneWith(.{ .path = "scenes/level2.json", .mode = .additive });
    try expectEqual(@as(usize, 8), game.session.world.entityCount());

    try game.ops().loadSceneWith(.{ .path = "scenes/level1.json", .mode = .unload });
    try expect(!game.loaded("scenes/level1.json"));
    try expect(game.named("Crate") == null);
    try expectError(error.NotFound, game.ops().loadSceneWith(.{ .path = "scenes/level1.json", .mode = .unload }));

    // The base goes: level two is the base now, and names the session's scene.
    try game.ops().loadSceneWith(.{ .path = "scenes/game.json", .mode = .unload });
    try expectEqualStrings("scenes/level2.json", game.session.scene_path.?);
    try expectError(error.InvalidField, game.ops().loadSceneWith(.{ .path = "scenes/level2.json", .mode = .unload }));
    // The promoted base still saves under ITS OWN ids (its live ids are 6, 7).
    const before = try game.read("scenes/level2.json");
    defer allocator.free(before);
    try game.ops().saveScene("scenes/level2.json");
    const after = try game.read("scenes/level2.json");
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

// ─── The door: a SceneLoader swap behind a fade, in both hosts ─────────────

test "the game host walks through the door: fade out frame by frame, level two in, level one out, fade in, play never stops" {
    const game = try Game.open(.{ .walking = true });
    defer game.close();
    try game.session.startGame();
    try expect(game.session.screens.isShown("hud"));
    const player = game.named("Player").?;

    // Walk until the fade starts.
    var frames: usize = 0;
    while (game.session.sceneFade().alpha == 0) : (frames += 1) {
        if (frames > 600) return error.DoorNeverOpened;
        game.gameFrame();
    }
    // The fade out is stepped by the frame: +1/30 each frame of a 0.5 s fade.
    var previous = game.session.sceneFade().alpha;
    var fading_frames: usize = 1;
    while (game.loaded("scenes/level1.json")) : (fading_frames += 1) {
        if (fading_frames > 60) return error.SwapNeverHappened;
        game.gameFrame();
        const now = game.session.sceneFade().alpha;
        if (game.loaded("scenes/level1.json")) {
            try std.testing.expectApproxEqAbs(previous + 1.0 / 30.0, now, 1e-4);
            previous = now;
        }
    }
    // The swap: level two in, level one out, the picture black, play going on.
    try expect(game.loaded("scenes/level2.json"));
    try expect(game.named("Door") == null);
    try expect(game.named("Goal") != null);
    try expectEqual(@as(f32, 1), game.session.sceneFade().alpha);
    try expectEqual(api.PlayState.playing, game.session.play_state);
    try expectEqual(@as(usize, 0), game.resumes);
    // The persistent scene kept its player, and its HUD stayed up.
    try expect(game.session.world.isAlive(player));
    try expect(game.session.screens.isShown("hud"));
    // The frame count was never reset (a replay keeps counting).
    try expect(game.session.frame > frames);
    // …and the picture comes back over the next 30 frames.
    for (0..15) |_| game.gameFrame();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), game.session.sceneFade().alpha, 1e-4);
    for (0..15) |_| game.gameFrame();
    try expectEqual(@as(f32, 0), game.session.sceneFade().alpha);
}

test "the editor host walks through the same door and Stop puts level one back" {
    const game = try Game.open(.{ .walking = true });
    defer game.close();
    const level_before = try game.read("scenes/level1.json");
    defer allocator.free(level_before);
    const digest_before = game.session.stateDigest();
    try game.ops().setPlayState(.playing);
    for (0..300) |_| game.editorFrame();
    try expect(game.loaded("scenes/level2.json"));
    try expect(!game.loaded("scenes/level1.json"));
    try expectEqual(api.PlayState.playing, game.session.play_state);

    try game.ops().setPlayState(.stopped);
    try expect(game.loaded("scenes/level1.json"));
    try expect(!game.loaded("scenes/level2.json"));
    try expectEqual(@as(?Entity, 5), game.named("Crate"));
    try expectEqual(digest_before, game.session.stateDigest());
    try expectEqual(@as(f32, 0), game.session.sceneFade().alpha);
    // …and a save writes level one exactly as it was.
    try scene_ops.saveAll(game.session);
    const level_after = try game.read("scenes/level1.json");
    defer allocator.free(level_after);
    try expectEqualStrings(level_before, level_after);
}

test "a Trigger's load_scene additive row loads level two in both hosts and play goes on" {
    for ([_]bool{ true, false }) |game_host| {
        const game = try Game.open(.{ .walking = true, .trigger_door = true });
        defer game.close();
        if (game_host) try game.session.startGame() else try game.ops().setPlayState(.playing);
        for (0..300) |_| {
            if (game_host) game.gameFrame() else game.editorFrame();
        }
        try expect(game.loaded("scenes/level2.json"));
        // Additive: level one stays.
        try expect(game.loaded("scenes/level1.json"));
        try expectEqual(api.PlayState.playing, game.session.play_state);
        try expectEqual(@as(usize, 0), game.resumes);
        // One additive load in the trace, with its mode.
        const found = try game.ops().events(allocator, .{ .kind = "scene_load" });
        defer Session.freeEventRecords(allocator, found);
        var additive: usize = 0;
        for (found) |record| {
            if (std.mem.indexOf(u8, record.detail_json, "\"mode\":\"additive\"") != null and
                std.mem.indexOf(u8, record.detail_json, "level2") != null) additive += 1;
        }
        try expectEqual(@as(usize, 1), additive);
    }
}

test "a replay across the door is digest-identical in a second session" {
    const game = try Game.open(.{ .walking = true });
    defer game.close();
    // Record: the same header a host writes, and a digest every 30 frames.
    var recording = try harness.Replay.init(allocator, .{ .project = "Levels", .scene = "scenes/game.json" });
    defer recording.deinit();
    try game.ops().setPlayState(.playing);
    for (0..240) |frame| {
        if (frame % 30 == 0) try recording.addDigest(frame, game.session.stateDigest());
        game.editorFrame();
    }
    try expect(game.loaded("scenes/level2.json"));
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try game.session.project.writeFile("replays/door.replay", text);

    const result = try game.ops().replay(allocator, .{ .path = "replays/door.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expect(result.reproduced());
    try expectEqual(@as(?u64, null), result.diverged_frame);
}

// ─── Hot reload of one of several ──────────────────────────────────────────

test "a level edited on disk reloads alone, keeping its live ids; a broken one keeps the world" {
    const game = try Game.open(.{});
    defer game.close();
    const watcher = game.session.watcher.?;
    const crate = game.named("Crate").?;
    const player_before = game.session.world.getComponent(1, components.Transform).?.position;

    try game.put("scenes/level1.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
        \\{"id":2,"name":"Crate","parent":0,"components":{"Transform":{"position":[0,3,0]}}},
        \\{"id":7,"name":"Lamp","parent":null,"components":{}}
        \\]}
    );
    watcher.scanOnce();
    watcher.scanOnce();
    _ = game.session.pump();
    // The crate kept its live id and moved; the door is gone; the lamp is new.
    try expectEqualStrings("Crate", game.session.world.getName(crate).?);
    const lanes: [4]f32 = game.session.world.getComponent(crate, components.Transform).?.position;
    try expectEqual(@as(f32, 3), lanes[1]);
    try expect(game.named("Door") == null);
    try expect(game.named("Lamp") != null);
    // The base was not touched.
    const player_after = game.session.world.getComponent(1, components.Transform).?.position;
    try expect(@reduce(.And, player_before == player_after));
    try expect(game.session.reloads >= 1);

    const failures = game.session.reload_failures;
    try saveWhole(&game.session.project, "scenes/level1.json", "{ not json");
    watcher.scanOnce();
    watcher.scanOnce();
    _ = game.session.pump();
    try expectEqual(failures + 1, game.session.reload_failures);
    try expect(game.named("Lamp") != null);
}

// ─── The scene files ───────────────────────────────────────────────────────

test "create, duplicate and set start: new files load, and the refusals change nothing" {
    const game = try Game.open(.{});
    defer game.close();
    try game.ops().createScene("scenes/level3.json");
    try expectError(error.InvalidField, game.ops().createScene("scenes/level3.json"));
    try expectError(error.InvalidField, game.ops().createScene("levels/level3.json"));
    try expectError(error.InvalidField, game.ops().createScene("scenes/../escape.json"));
    try game.ops().loadSceneWith(.{ .path = "scenes/level3.json", .mode = .additive });
    try expect(game.loaded("scenes/level3.json"));

    try game.ops().duplicateScene(.{ .from = "scenes/level1.json", .to = "scenes/level4.json" });
    const copy = try game.read("scenes/level4.json");
    defer allocator.free(copy);
    const original = try game.read("scenes/level1.json");
    defer allocator.free(original);
    try expectEqualStrings(original, copy);
    try expectError(error.NotFound, game.ops().duplicateScene(.{ .from = "scenes/nope.json", .to = "scenes/level5.json" }));

    try game.ops().setStartScene("scenes/level4.json");
    try expectEqualStrings("scenes/level4.json", game.session.project.defaultScenePath());
    const manifest = try game.read("project.json");
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "\"default_scene\": \"scenes/level4.json\"") != null);
    try expectError(error.NotFound, game.ops().setStartScene("scenes/nope.json"));
}

test "delete refuses a loaded scene, the start scene and one another file names" {
    const game = try Game.open(.{});
    defer game.close();
    try expectError(error.InvalidField, game.ops().deleteScene(.{ .path = "scenes/level1.json" }));
    try expectError(error.InvalidField, game.ops().deleteScene(.{ .path = "scenes/game.json" }));
    // Level two is named by level one's door.
    try expectError(error.InvalidField, game.ops().deleteScene(.{ .path = "scenes/level2.json" }));
    try expect(game.session.project.exists("scenes/level2.json"));
    try game.ops().deleteScene(.{ .path = "scenes/level2.json", .force = true });
    try expect(!game.session.project.exists("scenes/level2.json"));
    try expectError(error.NotFound, game.ops().deleteScene(.{ .path = "scenes/level2.json" }));
}

test "rename rewrites every reference: manifest, SubScenes, SceneLoader, reaction rows, saves, replays, and lists scripts" {
    const game = try Game.open(.{});
    defer game.close();
    // Every kind of reference to level one, in files of every kind.
    try game.put("scenes/hub.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Portal","parent":null,"components":{"Trigger":{"reactions":[{"on":"enter","do":"load_scene","target":"scenes/level1.json","value":"swap"}]}}},
        \\{"id":1,"name":"Back","parent":null,"components":{"SceneLoader":{"scene":"scenes/level1.json"}}}
        \\]}
    );
    try game.session.project.writeFile("saves/quick.json", "{\"zigame_save\":1,\"scene\":\"scenes/level1.json\",\"entities\":[]}\n");
    try game.session.project.writeFile("replays/bug.replay", "{\"zigame_replay\":1,\"scene\":\"scenes/level1.json\"}\n");
    try game.session.project.writeFile("scripts/goto.lua", "zigame.scene.load(\"scenes/level1.json\", \"swap\")\n");
    try game.session.project.setManifestKey(allocator, "default_scene", "\"scenes/level1.json\"");

    const result = try game.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes/forest.json" });
    defer Session.freeRenameResult(allocator, result);
    try expect(!game.session.project.exists("scenes/level1.json"));
    try expect(game.session.project.exists("scenes/forest.json"));
    // game.json (SubScenes), hub.json (a SceneLoader and a reaction row), the
    // save, the replay, the manifest. (A row whose text only LOOKS like a scene
    // path is left alone: `scene_files_tests.zig`.)
    try expectEqual(@as(u32, 6), result.references);
    try expectEqual(@as(usize, 5), result.files.len);
    try expectEqual(@as(usize, 1), result.mentions.len);
    try expectEqualStrings("scripts/goto.lua", result.mentions[0]);

    const hub = try game.read("scenes/hub.json");
    defer allocator.free(hub);
    try expectEqual(@as(usize, 2), std.mem.count(u8, hub, "scenes/forest.json"));
    try expectEqual(@as(usize, 0), std.mem.count(u8, hub, "scenes/level1.json"));
    const base = try game.read("scenes/game.json");
    defer allocator.free(base);
    try expect(std.mem.indexOf(u8, base, "scenes/forest.json") != null);
    const save = try game.read("saves/quick.json");
    defer allocator.free(save);
    try expect(std.mem.indexOf(u8, save, "scenes/forest.json") != null);
    const script = try game.read("scripts/goto.lua");
    defer allocator.free(script);
    try expect(std.mem.indexOf(u8, script, "scenes/level1.json") != null);
    try expectEqualStrings("scenes/forest.json", game.session.project.defaultScenePath());
    // The loaded level answers to its new name.
    try expect(game.loaded("scenes/forest.json"));
    try expect(!game.loaded("scenes/level1.json"));
    // And `check` reads every one of those files back clean.
    const report = try game.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) {
            std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
            return error.CheckFailed;
        }
    }
}

test "rename is refused while playing and when the name is taken or too long" {
    const game = try Game.open(.{});
    defer game.close();
    try expectError(error.InvalidField, game.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes/level2.json" }));
    try expectError(error.InvalidField, game.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes/a_name_far_too_long_for_a_reaction_row_target.json" }));
    try expectError(error.NotFound, game.ops().renameScene(allocator, .{ .from = "scenes/nope.json", .to = "scenes/x.json" }));
    try game.ops().setPlayState(.playing);
    try expectError(error.PlayInProgress, game.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes/x.json" }));
    try expect(game.session.project.exists("scenes/level1.json"));
}

test "rename takes a scene or a screen to a plain scene path, and nothing else" {
    // `to` allowed a backslash or a quote, and the plain-text rewrite wrote it
    // unescaped into every save: `scenes\level.json` made each save invalid
    // JSON. `from` allowed any .json — a prefab (whose instances were never
    // rewritten, so every scene placing it stopped loading) or project.json.
    const game = try Game.open(.{});
    defer game.close();
    try game.session.project.writeFile("saves/quick.json", "{\"zigame_save\":1,\"scene\":\"scenes/level1.json\",\"entities\":[]}\n");
    try game.session.project.writeFile("prefabs/crate.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Crate\",\"parent\":null,\"components\":{}}]}\n");
    try expectError(error.InvalidField, game.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes\\level.json" }));
    try expectError(error.InvalidField, game.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes/le\"vel.json" }));
    try expectError(error.InvalidField, game.ops().renameScene(allocator, .{ .from = "prefabs/crate.json", .to = "prefabs/box.json" }));
    try expectError(error.InvalidField, game.ops().renameScene(allocator, .{ .from = "project.json", .to = "scenes/p.json" }));
    try expect(game.session.project.exists("scenes/level1.json"));
    try expect(game.session.project.exists("prefabs/crate.json"));
    try expect(game.session.project.exists("project.json"));
    const save = try game.read("saves/quick.json");
    defer allocator.free(save);
    try expectEqualStrings("{\"zigame_save\":1,\"scene\":\"scenes/level1.json\",\"entities\":[]}\n", save);
}

test "a save path longer than a scene path may be is refused, never cut short" {
    // With several scenes loaded, the path went through a 127-byte buffer: the
    // base was saved under the cut name (no `.json`) and the session pointed
    // at it from then on.
    const game = try Game.open(.{});
    defer game.close();
    const name: [120]u8 = @splat('a');
    const long = try std.fmt.allocPrint(allocator, "scenes/{s}.json", .{&name});
    defer allocator.free(long);
    try expectError(error.InvalidField, game.ops().saveScene(long));
    const cut = long[0..127];
    try expect(!game.session.project.exists(cut));
    try expectEqualStrings("scenes/game.json", game.session.scene_path.?);
}

// ─── Lua, and check ────────────────────────────────────────────────────────

test "a script loads a level additively, unloads it, and reads the loaded list" {
    const game = try Game.open(.{});
    defer game.close();
    try game.session.project.writeFile("scripts/levels.lua",
        \\local frame = 0
        \\function on_update(self, dt)
        \\  frame = frame + 1
        \\  if frame == 1 then zigame.scene.load("scenes/level2.json", "additive") end
        \\  if frame == 3 then
        \\    local list = zigame.scene.loaded()
        \\    zigame.vars.set("count", #list)
        \\    zigame.scene.unload("scenes/level1.json")
        \\  end
        \\end
        \\
    );
    const holder = try game.ops().spawn(.{ .name = "Levels", .components_json = "{\"Script\":{\"path\":\"scripts/levels.lua\"},\"Variables\":{\"vars\":[{\"name\":\"count\",\"kind\":\"number\"}]}}" });
    _ = holder;
    try game.ops().setPlayState(.playing);
    game.editorFrame();
    try expect(game.loaded("scenes/level2.json"));
    game.editorFrame();
    game.editorFrame();
    game.editorFrame();
    try expect(!game.loaded("scenes/level1.json"));
    const vars = try game.ops().getVariables(allocator);
    defer Session.freeVariables(allocator, vars);
    var count: f64 = -1;
    for (vars) |variable| {
        if (std.mem.eql(u8, variable.name, "count")) count = variable.number;
    }
    try expectEqual(@as(f64, 3), count);
    try expect(game.session.scriptErrors().len == 0);
}

test "check reads a persistent scene and its levels clean, and names a bad door, row or list" {
    const game = try Game.open(.{});
    defer game.close();
    {
        const report = try game.ops().check(allocator);
        defer Session.freeCheckResult(allocator, report);
        for (report.diagnostics) |diagnostic| {
            // A level uses the persistent scene's camera: no camera warning.
            if (diagnostic.path) |path| {
                if (std.mem.indexOf(u8, diagnostic.message, "no Camera") != null and std.mem.startsWith(u8, path, "scenes/level")) return error.LevelWarnedForCamera;
            }
            if (diagnostic.severity == .err) {
                std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
                return error.CheckFailed;
            }
        }
    }
    try game.put("scenes/broken.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Exit","parent":null,"components":{"SceneLoader":{"scene":"scenes/missing.json"}}},
        \\{"id":1,"name":"Switch","parent":null,"components":{"Trigger":{"reactions":[{"on":"enter","do":"load_scene","target":"scenes/level2.json","value":"sideways"}]}}},
        \\{"id":2,"name":"Game","parent":null,"components":{"SubScenes":{"scenes":[{"path":"scenes/nowhere.json"},{"path":"scenes/broken.json"}]}}}
        \\]}
    );
    const report = try game.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    var wanted = [_]struct { text: []const u8, seen: bool = false }{
        .{ .text = "SceneLoader opens \"scenes/missing.json\", which does not exist" },
        .{ .text = "loads with \"sideways\", which is not replace, additive, unload or swap" },
        .{ .text = "SubScenes row 1 loads \"scenes/nowhere.json\", which does not exist" },
        .{ .text = "SubScenes row 2 lists this scene itself" },
    };
    for (report.diagnostics) |diagnostic| {
        for (&wanted) |*item| {
            if (std.mem.indexOf(u8, diagnostic.message, item.text) != null) item.seen = true;
        }
    }
    for (wanted) |item| {
        if (!item.seen) {
            std.debug.print("check did not say: {s}\n", .{item.text});
            return error.MissingDiagnostic;
        }
    }
}

// ─── The fade as the overlay draws it ──────────────────────────────────────

test "the fade is one full-window node in the fade colour, and none while stopped" {
    const game = try Game.open(.{});
    defer game.close();
    try expect(scene_ops.fadeNode(game.session, 800, 600) == null);
    try game.ops().setPlayState(.playing);
    game.session.scene_fade = ops_mod.SceneFade.start(0.5, .{ 1, 0.5, 0, 1 });
    const node = scene_ops.fadeNode(game.session, 800, 600).?;
    try expectEqual(@as(f32, 800), node.rect.w);
    try expectEqual(@as(f32, 1), node.color[3]);
    try expectEqual(@as(f32, 0.5), node.color[1]);
    game.editorFrame();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 - 1.0 / 30.0), scene_ops.fadeNode(game.session, 800, 600).?.color[3], 1e-5);
    try game.ops().setPlayState(.stopped);
    try expect(scene_ops.fadeNode(game.session, 800, 600) == null);
    _ = scene_set;
}

// ─── The Phase 12 gate's scenes clause, through the ops alone ──────────────

test "gate 12, scenes clause: an agent builds a persistent scene and two levels, a door loads level two additively behind a fade, and check reads every file back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "gate" });
    defer allocator.free(root);
    {
        var project = try Project.createWithOptions(allocator, root, "empty", "Gate", .{ .git = false });
        project.deinit();
    }
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();

    // The persistent scene: the player (who walks east once the game plays)
    // and the list of the level it opens with.
    try ops.createScene("scenes/level1.json");
    try ops.createScene("scenes/level2.json");
    _ = try ops.spawn(.{ .name = "Player", .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"Tag\":{\"value\":\"player\"},\"Mover\":{\"mode\":\"waypoints\",\"speed\":4,\"loop\":\"once\",\"points\":[{\"position\":[0,0,0]},{\"position\":[8,0,0]}]}}" });
    _ = try ops.spawn(.{ .name = "Game", .components_json = "{\"SubScenes\":{\"scenes\":[{\"path\":\"scenes/level1.json\"}]}}" });

    // Level one, authored in place: loaded under, made the edit target.
    try ops.loadSceneWith(.{ .path = "scenes/level1.json", .mode = .additive });
    try ops.setActiveScene("scenes/level1.json");
    _ = try ops.spawn(.{ .name = "Ground", .components_json = "{\"Transform\":{\"position\":[0,-1,0]},\"MeshRenderer\":{\"mesh\":\"plane\"}}" });
    _ = try ops.spawn(.{ .name = "Door", .components_json = "{\"Transform\":{\"position\":[5,0,0]},\"SceneLoader\":{\"scene\":\"scenes/level2.json\",\"mode\":\"additive\",\"fade\":0.5,\"fade_in\":0.5,\"size\":[1,1,1]}}" });

    // Level two, the same way, then out again once it is on disk.
    try ops.loadSceneWith(.{ .path = "scenes/level2.json", .mode = .additive });
    try ops.setActiveScene("scenes/level2.json");
    _ = try ops.spawn(.{ .name = "Goal", .components_json = "{\"Transform\":{\"position\":[20,0,0]}}" });
    try ops.saveScene("scenes/level2.json");
    try ops.loadSceneWith(.{ .path = "scenes/level2.json", .mode = .unload });
    try ops.saveScene("scenes/main.json");
    try ops.saveScene("scenes/level1.json");

    // Every change is a plain file `check` reads back clean.
    {
        const report = try ops.check(allocator);
        defer Session.freeCheckResult(allocator, report);
        for (report.diagnostics) |diagnostic| {
            if (diagnostic.severity != .err) continue;
            std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
            return error.CheckFailed;
        }
        try expect(report.ok);
    }
    const main_file = try session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(main_file);
    try expect(std.mem.indexOf(u8, main_file, "\"path\": \"scenes/level1.json\"") != null);
    try expect(std.mem.indexOf(u8, main_file, "Ground") == null);
    const level1_file = try session.project.readFile(allocator, "scenes/level1.json", 1 << 20);
    defer allocator.free(level1_file);
    try expect(std.mem.indexOf(u8, level1_file, "\"mode\": \"additive\"") != null);
    try expect(std.mem.indexOf(u8, level1_file, "Player") == null);

    // The game, from the files: the start scene brings level one.
    try ops.loadScene("scenes/main.json");
    try expectEqual(@as(usize, 2), session.scene_set.count);
    try session.startGame();
    var saw_fade = false;
    var frames: usize = 0;
    while (session.scene_set.indexOf("scenes/level2.json") == null) : (frames += 1) {
        if (frames > 600) return error.DoorNeverOpened;
        session.tick(Session.fixed_dt);
        if (session.play_state != .playing) return error.PlayStopped;
        const fade = session.sceneFade().alpha;
        if (fade > 0 and fade < 1) saw_fade = true;
    }
    try expect(saw_fade);
    try expectEqual(@as(f32, 1), session.sceneFade().alpha);
    try expectEqual(@as(usize, 3), session.scene_set.count);
    try expectEqual(api.PlayState.playing, session.play_state);

    // Stop puts the files' world back, and check still reads them clean.
    try ops.setPlayState(.stopped);
    try expectEqual(@as(usize, 2), session.scene_set.count);
    const report = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, report);
    try expect(report.ok);
}

// ─── Prefab instances in a level (D18 x D19) ───────────────────────────────
//
// Run first on the branch rebased over the prefabs stream, before the scene
// paths went through the prefab passes: both tests failed where the start
// scene brought level one — "load_scene: invalid scene JSON: entity 1:
// unknown key "prefab"" — because a level was read with the plain
// serializer. With `saveLoaded` writing the plain serializer again, the first
// fails on the byte-identical re-save; with scenes rewritten before prefabs,
// the second finds a `SceneLoader` override in level one; with `check`'s level
// list read plainly, the second finds a camera warning on the cave.

const crate_prefab =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Crate","parent":null,"components":{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"cube","material":"blue"}}},
    \\{"id":1,"name":"Lid","parent":0,"components":{"Transform":{"position":[0,0.6,0]},"MeshRenderer":{"mesh":"plane","material":"blue"}}}
    \\]}
;

/// Level one holding a crate INSTANCE: one entry naming the prefab, the id
/// the lid has here, and one override (the lid is gold).
const level1_with_crate =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
    \\{"id":1,"name":"Crate","parent":null,"prefab":{"source":"prefabs/crate.json","ids":{"1":2},"overrides":{"1":{"components":{"MeshRenderer":{"material":"gold"}}}}},"components":{"Transform":{"position":[3,0,0]}}}
    \\]}
;

fn materialOf(game: *Game, name: []const u8) ![]const u8 {
    const entity = game.named(name) orelse return error.NoSuchEntity;
    const renderer = game.session.world.getComponent(entity, components.MeshRenderer) orelse return error.NoRenderer;
    return renderer.getMaterial();
}

test "a prefab instance in a level loaded additively expands, collapses back to its overrides on save, and re-saves byte-identical" {
    const game = try Game.open(.{});
    defer game.close();
    try game.session.project.writeFile("prefabs/crate.json", crate_prefab);
    try game.session.project.writeFile("scenes/level1.json", level1_with_crate);
    // The level's canonical bytes: opened ALONE (the base path, D18's own) and saved.
    try game.ops().loadScene("scenes/level1.json");
    try game.ops().saveScene("scenes/level1.json");
    const alone = try game.read("scenes/level1.json");
    defer allocator.free(alone);
    try expect(std.mem.indexOf(u8, alone, "\"prefab\"") != null);

    // The start scene brings it UNDER itself: the instance is expanded there
    // too — the lid is a real entity, gold by its override, under the crate,
    // which is blue by the prefab.
    try game.ops().loadScene("scenes/game.json");
    try expect(game.loaded("scenes/level1.json"));
    const crate = game.named("Crate") orelse return error.CrateNotExpanded;
    const lid = game.named("Lid") orelse return error.LidNotExpanded;
    try expectEqual(@as(?Entity, crate), game.session.world.getParent(lid));
    try expectEqualStrings("gold", try materialOf(game, "Lid"));
    try expectEqualStrings("blue", try materialOf(game, "Crate"));
    try expect(game.session.world.getComponent(crate, components.Prefab) != null);

    // Untouched, it saves back byte-identical: collapsed to the one entry.
    try game.ops().saveScene("scenes/level1.json");
    const resaved = try game.read("scenes/level1.json");
    defer allocator.free(resaved);
    try expectEqualStrings(alone, resaved);

    // An edit to the lid is an override in the level's file, not a copy of
    // the prefab and not a `Prefab` component.
    try game.ops().setComponent(.{ .entity = lid, .component = "MeshRenderer", .fields_json = "{\"material\":\"red\"}" });
    try scene_ops.saveAll(game.session);
    const edited = try game.read("scenes/level1.json");
    defer allocator.free(edited);
    try expect(std.mem.indexOf(u8, edited, "\"red\"") != null);
    try expect(std.mem.indexOf(u8, edited, "\"prefab\"") != null);
    try expect(std.mem.indexOf(u8, edited, "\"Prefab\"") == null);
    try expect(std.mem.indexOf(u8, edited, "\"plane\"") == null);

    // An instance made in the BASE while a level is loaded (the base is
    // saved through the same per-scene path then) collapses too.
    _ = try game.ops().instantiate(.{ .path = "prefabs/crate.json", .position = .{ -3, 0, 0 }, .name = "Spare" });
    try scene_ops.saveAll(game.session);
    const base = try game.read("scenes/game.json");
    defer allocator.free(base);
    try expect(std.mem.indexOf(u8, base, "\"prefabs/crate.json\"") != null);
    try expect(std.mem.indexOf(u8, base, "\"Prefab\"") == null);
    try expect(std.mem.indexOf(u8, base, "\"Lid\"") == null);

    // The level edited on disk reloads alone, its instance expanded.
    const greener = try std.mem.replaceOwned(u8, allocator, edited, "\"red\"", "\"green\"");
    defer allocator.free(greener);
    try game.session.project.writeFile("scenes/level1.json", greener);
    scene_ops.reloadAdditive(game.session, "scenes/level1.json");
    try expectEqualStrings("green", try materialOf(game, "Lid"));
    try expect(game.session.world.getComponent(game.named("Crate").?, components.Prefab) != null);
}

test "rename and duplicate read a scene through its prefab instances: nothing unpacked, a door inside a prefab rewritten in the prefab" {
    const game = try Game.open(.{});
    defer game.close();
    // Level one's door is now a PREFAB whose SceneLoader names level two,
    // placed as an instance with no override; the crate instance stays.
    try game.session.project.writeFile("prefabs/crate.json", crate_prefab);
    try game.session.project.writeFile("prefabs/door.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Door","parent":null,"components":{"Transform":{"position":[0,0,0]},"SceneLoader":{"scene":"scenes/level2.json","mode":"additive","fade":0.5,"size":[1,1,1],"filter_tag":"player"}}}
        \\]}
    );
    try game.session.project.writeFile("scenes/level1.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
        \\{"id":1,"name":"Crate","parent":null,"prefab":{"source":"prefabs/crate.json","ids":{"1":2},"overrides":{"1":{"components":{"MeshRenderer":{"material":"gold"}}}}},"components":{"Transform":{"position":[3,0,0]}}},
        \\{"id":3,"name":"Door","parent":null,"prefab":"prefabs/door.json","components":{"Transform":{"position":[5,0,0]}}}
        \\]}
    );
    try game.ops().loadScene("scenes/game.json");
    try expect(game.named("Door") != null);

    // Duplicate: a scene of instances is a scene like any other.
    try game.ops().duplicateScene(.{ .from = "scenes/level1.json", .to = "scenes/level1_copy.json" });
    try expect(game.session.project.exists("scenes/level1_copy.json"));

    // Level two is named only through the door prefab: still a user.
    try expectError(error.InvalidField, game.ops().deleteScene(.{ .path = "scenes/level2.json" }));

    const result = try game.ops().renameScene(allocator, .{ .from = "scenes/level2.json", .to = "scenes/cave.json" });
    defer Session.freeRenameResult(allocator, result);
    try expectEqual(@as(usize, 0), result.mentions.len);
    // The prefab file carries the new name…
    const door = try game.read("prefabs/door.json");
    defer allocator.free(door);
    try expect(std.mem.indexOf(u8, door, "\"scenes/cave.json\"") != null);
    try expect(std.mem.indexOf(u8, door, "scenes/level2.json") == null);
    // …and each level keeps both instances as instances, with no override
    // copying the door's new scene into it.
    for ([_][]const u8{ "scenes/level1.json", "scenes/level1_copy.json" }) |rel| {
        const level = try game.read(rel);
        defer allocator.free(level);
        try expectEqual(@as(usize, 2), std.mem.count(u8, level, "\"prefab\""));
        try expect(std.mem.indexOf(u8, level, "\"Prefab\"") == null);
        try expect(std.mem.indexOf(u8, level, "SceneLoader") == null);
        try expect(std.mem.indexOf(u8, level, "\"gold\"") != null);
    }
    // The live door reads the new name, and `check` reads everything clean.
    const live = game.named("Door").?;
    try expectEqualStrings("scenes/cave.json", game.session.world.getComponent(live, components.SceneLoader).?.getScene());
    const report = try game.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) {
            std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
            return error.CheckFailed;
        }
        // The cave is a level (the door prefab loads it under level one), so
        // it borrows the start scene's camera: no camera warning for it.
        if (std.mem.eql(u8, diagnostic.path orelse "", "scenes/cave.json")) {
            std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
            return error.LevelWarned;
        }
    }
}

// ─── One Environment per scene, several scenes loaded (D19 x D20) ──────────

test "an Environment in a level loaded under the start scene: the base's is the one drawn and edited, a level's when the base has none, and check never counts two files as two" {
    const game = try Game.open(.{});
    defer game.close();
    // The start scene's sky (noon blue) and level one's own (black), each
    // spawned into its own scene and saved to its own file.
    const noon = try game.ops().spawn(.{ .name = "Noon", .components_json = "{\"Environment\":{\"sky\":\"color\",\"sky_color\":[0.3,0.45,0.7,1]}}" });
    try game.ops().setActiveScene("scenes/level1.json");
    const night = try game.ops().spawn(.{ .name = "Night", .components_json = "{\"Environment\":{\"sky\":\"color\",\"sky_color\":[0,0,0,1]}}" });
    try scene_ops.saveAll(game.session);
    const level_file = try game.read("scenes/level1.json");
    defer allocator.free(level_file);
    try expect(std.mem.indexOf(u8, level_file, "\"Night\"") != null);

    // Two in the world, one drawn: the base's (the lowest id, as every
    // singleton a level brings — Screens, Variables, SubScenes).
    try expectEqual(@as(usize, 2), components.environment_mod.count(&game.session.world));
    try expectEqual(@as(?Entity, noon), components.environment_mod.owner(&game.session.world));
    try expectEqual(@as(f32, 0.3), components.environment_mod.active(&game.session.world).?.sky_color[0]);
    // `get_environment` answers the one drawn, and says two are loaded.
    {
        const described = try game.ops().getEnvironment(allocator);
        defer allocator.free(described);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, described, .{});
        defer parsed.deinit();
        try expectEqual(@as(i64, @intCast(noon)), parsed.value.object.get("entity").?.integer);
        try expectEqual(@as(i64, 2), parsed.value.object.get("count").?.integer);
    }
    // `set_environment` edits the one drawn, so the change lands in the
    // start scene's file, whatever the edit target is.
    try game.ops().setEnvironment("{\"environment\":{\"fog\":\"linear\",\"fog_end\":61}}");
    try scene_ops.saveAll(game.session);
    {
        const base_file = try game.read("scenes/game.json");
        defer allocator.free(base_file);
        try expect(std.mem.indexOf(u8, base_file, "61") != null);
        const level_again = try game.read("scenes/level1.json");
        defer allocator.free(level_again);
        try expect(std.mem.indexOf(u8, level_again, "61") == null);
    }
    // One per FILE: each scene holds one, so `check` warns about neither.
    {
        const report = try game.ops().check(allocator);
        defer Session.freeCheckResult(allocator, report);
        for (report.diagnostics) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "Environment components") != null) {
                std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
                return error.CountedAcrossFiles;
            }
        }
    }
    // With none in the base, the level's is drawn.
    try game.ops().destroy(noon);
    try expectEqual(@as(?Entity, night), components.environment_mod.owner(&game.session.world));
    // …and two in ONE file is still the warning it always was.
    _ = try game.ops().spawn(.{ .name = "Dusk", .components_json = "{\"Environment\":{}}" });
    try scene_ops.saveAll(game.session);
    const report = try game.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    var warned = false;
    for (report.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "2 Environment components") == null) continue;
        try expectEqualStrings("scenes/level1.json", diagnostic.path.?);
        warned = true;
    }
    try expect(warned);
}

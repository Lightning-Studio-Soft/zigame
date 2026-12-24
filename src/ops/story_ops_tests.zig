//! **Time lines in a running game**: what `story/timeline_runner.zig` does with
//! a world of its own is proved beside it; these are the things only a session
//! has: physics and scripts moving on under a film, the players' buttons, the
//! pause key, sounds, screens, the colour over the picture, a file saved again.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const input_ops = @import("input_ops.zig");
const tick_ops = @import("tick_ops.zig");
const bench_mod = @import("../harness/bench.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const wav = @import("../audio/wav.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = world_mod.Entity;
const Transform = components.Transform;
const Timeline = components.Timeline;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const path = "timelines/intro.timeline.json";

/// Three seconds: the camera on a gate that opens, then back to the player's.
const intro =
    \\{ "length": 3, "bars": 2.39,
    \\  "shots": [ { "at": 0, "name": "gate", "position": [0, 2, 9], "look_at": "Gate" },
    \\             { "at": 2, "camera": "game", "blend": 0.5 } ],
    \\  "keys": [ { "at": 0.5, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
    \\            { "at": 1.5, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] } ],
    \\  "sounds": [ { "at": 1, "sound": "assets/sfx/gate.wav", "entity": "Gate" } ],
    \\  "events": [ { "at": 1.5, "event": "gate_open", "number": 7 } ],
    \\  "fades": [ { "at": 0, "for": 0.5, "from": 1, "to": 0 } ] }
;

/// A clock that goes on by the same bit every time it is read, whatever else
/// this machine is busy with.
const Ticking = struct {
    now: i96 = 0,
    bit: i96 = 0,

    fn clock(self: *Ticking) bench_mod.Clock {
        return .{ .virtual = .{ .ctx = self, .read = read } };
    }

    fn read(ctx: *anyopaque) i96 {
        const self: *Ticking = @ptrCast(@alignCast(ctx));
        self.now += self.bit;
        return self.now;
    }
};

/// What every host does before its next frame: the watcher's two looks (a file
/// has changed, and it is still the same) and `pump`.
pub fn takeChanges(session: *Session) void {
    const watcher = session.watcher.?;
    watcher.scanOnce();
    watcher.scanOnce();
    _ = session.pump();
}

/// A small world of our own: a gate, a crate falling from high up, a script
/// that counts its frames, and an entity that plays the time line.
pub const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    gate: Entity,
    crate: Entity,
    film: Entity,

    pub fn init(text: []const u8) !Stage {
        return build(text, true);
    }

    /// `solid` gives the gate and the crate bodies, which a rollback can't carry.
    pub fn build(text: []const u8, solid: bool) !Stage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Film", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const clip = try wav.blip(allocator, .{}, 0.05, 880, 0.5);
        defer allocator.free(clip);
        try session.project.writeFile("assets/sfx/gate.wav", clip);
        try session.project.writeFile(path, text);
        try session.project.writeFile("scripts/count.lua",
            \\function on_update(self, dt)
            \\  zigame.vars.add("frames", 1)
            \\  if zigame.vars.get("frames") == 150 then
            \\    zigame.audio.play("assets/sfx/gate.wav")
            \\    zigame.input.rumble(1, 1, 0.5)
            \\  end
            \\end
            \\
        );
        const world = &session.world;
        const gate = try put(world, "Gate", .{ 0, 1, 0 });
        const crate = try put(world, "Crate", .{ 5, 40, 0 });
        if (solid) {
            try world.setComponent(gate, components.RigidBody, .{ .motion = .kinematic });
            try world.setComponent(gate, components.Collider, .{});
            try world.setComponent(crate, components.RigidBody, .{ .motion = .dynamic });
            try world.setComponent(crate, components.Collider, .{});
        }
        const game = try world.createNamedEntity("Game");
        var variables: components.Variables = .{};
        _ = variables.declare("frames").?;
        try world.setComponent(game, components.Variables, variables);
        var script: components.ScriptComponent = .{};
        script.setPath("scripts/count.lua");
        try world.setComponent(game, components.ScriptComponent, script);
        const film = try world.createNamedEntity("Film");
        var line: Timeline = .{ .state = .playing };
        line.setFile(path);
        try world.setComponent(film, Timeline, line);
        return .{ .tmp = tmp, .root = root, .session = session, .gate = gate, .crate = crate, .film = film };
    }

    pub fn put(world: *World, name: []const u8, at: [3]f32) !Entity {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, .{ .position = math.vec3(at[0], at[1], at[2]) });
        return entity;
    }

    pub fn deinit(self: *Stage) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn play(self: *Stage) !void {
        try self.session.ops().setPlayState(.playing);
    }

    pub fn step(self: *Stage, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    /// A file saved from outside, as a text editor or an agent does it.
    pub fn save(self: *Stage, rel: []const u8, text: []const u8) !void {
        try self.session.project.writeFile(rel, text);
        takeChanges(self.session);
    }

    pub fn hold(self: *Stage, action: []const u8, frames: u32) !void {
        try self.session.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = frames });
    }

    pub fn timeline(self: *Stage) *Timeline {
        return self.session.world.getComponentMut(self.film, Timeline).?;
    }

    pub fn placeOf(self: *Stage, entity: Entity) math.Vec {
        return self.session.world.getComponent(entity, Transform).?.position;
    }

    pub fn counted(self: *Stage) f64 {
        return components.variables_mod.getNumber(&self.session.world, "frames").?;
    }

    /// How many sounds the trace has.
    pub fn heard(self: *Stage) !usize {
        const rows = try self.session.ops().events(allocator, .{ .kind = "audio_play", .max = 200 });
        defer Session.freeEventRecords(allocator, rows);
        return rows.len;
    }
};

test "a time line in a scene plays with the game: the gate opens, the camera films it and goes back to the player" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    const world = &stage.session.world;
    const player = components.camera_mod.activeEntity(world).?;
    try stage.play();
    try stage.step(60);
    try expectEqual(stage.film, components.camera_mod.activeEntity(world).?);
    try expect(stage.placeOf(stage.gate)[1] > 1.5 and stage.placeOf(stage.gate)[1] < 3.5);
    try expectEqual(@as(usize, 0), try stage.heard());
    try stage.step(1);
    try expectEqual(@as(usize, 1), try stage.heard());
    try stage.step(119);
    try expectEqual(player, components.camera_mod.activeEntity(world).?);
    try expectApprox(@as(f32, 4), stage.placeOf(stage.gate)[1], 1e-4);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
}

test "skipped by running, the world is the one it would have been, falling crates and scripts included; by a jump, what the file does is done" {
    var played = try Stage.init(intro);
    defer played.deinit();
    try played.play();
    try played.step(180);
    try expectEqual(@as(usize, 2), played.session.audio.?.oneShotCount());

    for ([_]components.timeline_mod.Skip{ .run, .jump }) |how| {
        var skipped = try Stage.init(intro);
        defer skipped.deinit();
        var still: Ticking = .{};
        skipped.session.perf_clock = still.clock();
        skipped.timeline().skip = how;
        try skipped.play();
        try skipped.step(20);
        try skipped.hold("ui_back", 60);
        try skipped.step(35);
        try expect(!skipped.timeline().skipping and skipped.timeline().skipProgress() > 0.9);
        // The next step is the one that has it skipped; the host's frame then
        // plays the rest at once.
        const ran = tick_ops.advance(skipped.session, 1.0 / 60.0);
        try expectEqual(components.timeline_mod.State.done, skipped.timeline().state);
        // Nothing of the rest is heard, not even what a script plays; that it
        // asked is in the trace, as it would have been.
        try expectEqual(@as(usize, 0), skipped.session.audio.?.oneShotCount());
        try expect(!skipped.session.audio.?.hushed);
        try expectEqual(@as(usize, if (how == .run) 1 else 0), try skipped.heard());
        try expectApprox(@as(f32, 4), skipped.placeOf(skipped.gate)[1], 1e-4);
        if (how == .run) {
            try expectEqual(@as(u32, 125), ran);
            try expectEqual(played.counted(), skipped.counted());
            try expectEqual(played.placeOf(played.crate), skipped.placeOf(skipped.crate));
            try expectEqual(played.session.stateDigest(), skipped.session.stateDigest());
        } else {
            try expectEqual(@as(u32, 1), ran);
            try expect(skipped.placeOf(skipped.crate)[1] > played.placeOf(played.crate)[1]);
        }
    }
}

test "the rest of a long skipped film is shared out over the host's frames, ten milliseconds of each" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    // The clock is read more than once a step: at least a third of one passes.
    var slow: Ticking = .{ .bit = 4 * std.time.ns_per_ms };
    stage.session.perf_clock = slow.clock();
    try stage.play();
    try stage.step(20);
    stage.timeline().skipping = true;
    var host_frames: usize = 0;
    while (stage.timeline().state == .playing) : (host_frames += 1) {
        const ran = tick_ops.advance(stage.session, 1.0 / 60.0);
        try expect(ran >= 2 and ran <= 4);
    }
    try expect(host_frames >= 40);
    try expectEqual(@as(f64, 180), stage.counted());
}

test "a play test that skips a film is past it when the press is over, and the world is the one it would have been" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    const ops = stage.session.ops();
    try ops.saveScene("scenes/main.json");
    try stage.session.project.writeFile("tests/film.lua",
        \\test("skipped", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(20)
        \\  t.press("ui_back", 1)
        \\  t.expect(t.entity("Gate").y == 4, "the gate is at " .. t.entity("Gate").y)
        \\  t.expect(t.var("frames") >= 180, "the scripts ran for " .. t.var("frames") .. " frames")
        \\  t.expect(#t.events{ kind = "script_event" } == 3, "started, opened, over")
        \\end)
    );
    const result = try ops.runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, result);
    for (result.cases) |case| if (case.outcome == .failed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    try expectEqual(@as(u32, 1), result.passed);
}

test "a drive in one call that skips a film is past it when the button is let go, and tells what the rest of it did" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    const drive = try stage.session.ops().playLook(allocator, .{ .out = "shots/skipped", .moments = &.{
        .{ .frames = 20, .look = &.{} },
        .{
            .input = &.{.{ .kind = .action, .name = "ui_back", .phase = .press, .frames = 60 }},
            .frames = 60,
            .look = &.{},
            .read = &.{ "Gate.Transform.position", "Film.Timeline.state" },
        },
    } });
    defer drive.deinit();
    try std.testing.expectEqualStrings("", drive.problem);
    const skipped = drive.rows[1];
    try std.testing.expectEqualStrings("[0, 4, 0]", skipped.reads[0].value);
    try std.testing.expectEqualStrings("\"done\"", skipped.reads[1].value);
    // The sixty that were asked for, and the hundred the film still had.
    try expectEqual(@as(u32, 60), skipped.stepped);
    try expect(skipped.frame >= 180);
    var ended = false;
    for (skipped.events) |event| ended = ended or std.mem.startsWith(u8, event.what, "timeline_end");
    try expect(ended);
}

test "a film takes the players' actions, and gives them back; its skip button is held, and one tap of it is nothing" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    try stage.play();
    try stage.hold("fire", 200);
    try stage.step(10);
    try expect(!input_ops.actionIsDown(stage.session, "fire"));
    try stage.hold("ui_back", 6);
    try stage.step(30);
    try expect(stage.timeline().state == .playing and !stage.timeline().skipping and stage.timeline().skipProgress() == 0);
    // Back at two seconds. What was down all along is let go first, as after a menu.
    try stage.step(85);
    try expect(!input_ops.actionIsDown(stage.session, "fire"));
    try stage.step(100);
    try stage.hold("fire", 5);
    try stage.step(1);
    try expect(input_ops.actionIsDown(stage.session, "fire"));
    // One that leaves the game its input.
    stage.timeline().takes_input = false;
    stage.timeline().restart(3);
    try stage.step(1);
    try stage.hold("fire", 5);
    try stage.step(2);
    try expect(input_ops.actionIsDown(stage.session, "fire"));
}

test "a script hears what a film tells the game, once whether it was played or skipped, and asks about its file" {
    for ([_]bool{ false, true }) |skipped| {
        var stage = try Stage.init(intro);
        defer stage.deinit();
        const session = stage.session;
        try session.project.writeFile("scripts/listen.lua",
            \\function on_start(self)
            \\  local function count(name) zigame.vars.add(name, 1) end
            \\  zigame.on("timeline_start", function() count("started") end)
            \\  zigame.on("gate_open", function(event) count("opened"); zigame.vars.set("number", event.value) end)
            \\  zigame.on("timeline_end", function(event)
            \\    count("ended")
            \\    zigame.vars.set("skipped", event.value)
            \\    zigame.vars.set("length", zigame.timeline.length("intro"))
            \\  end)
            \\  zigame.timeline.play("Film")
            \\end
            \\
        );
        stage.timeline().state = .stopped;
        const listener = try session.world.createNamedEntity("Listener");
        var script: components.ScriptComponent = .{};
        script.setPath("scripts/listen.lua");
        try session.world.setComponent(listener, components.ScriptComponent, script);
        const table = components.variables_mod.table(&session.world).?;
        for ([_][]const u8{ "started", "opened", "number", "ended", "skipped", "length" }) |name| _ = table.declare(name).?;
        try stage.play();
        try stage.step(30);
        if (skipped) @import("../story/timeline_control.zig").skip(&session.world, stage.film);
        try stage.step(170);
        const number = struct {
            fn of(name: []const u8, world: *const World) f64 {
                return components.variables_mod.getNumber(world, name).?;
            }
        }.of;
        try expectEqual(@as(f64, 1), number("started", &session.world));
        try expectEqual(@as(f64, 1), number("opened", &session.world));
        try expectEqual(@as(f64, 7), number("number", &session.world));
        try expectEqual(@as(f64, 1), number("ended", &session.world));
        try expectEqual(@as(f64, if (skipped) 1 else 0), number("skipped", &session.world));
        try expectEqual(@as(f64, 3), number("length", &session.world));
    }
}

test "one key pauses and skips: a tap of it pauses the film, held it skips and nothing pauses" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    var screens: components.Screens = .{ .screen_count = 1 };
    screens.screens[0].setName("pause");
    const pause = "pause";
    @memcpy(screens.pause_screen[0..pause.len], pause);
    screens.pause_screen_len = pause.len;
    const lists = try stage.session.world.createNamedEntity("Screens");
    try stage.session.world.setComponent(lists, components.Screens, screens);
    try stage.play();
    try stage.step(10);
    try stage.session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 5 });
    try stage.step(5);
    try expect(!stage.session.screens.isShown("pause"));
    try stage.step(1);
    try expect(stage.session.screens.isShown("pause"));
    const stood = stage.timeline().time;
    try stage.step(30);
    try expectEqual(stood, stage.timeline().time);
    try stage.session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 5 });
    try stage.step(10);
    try expect(!stage.session.screens.isShown("pause") and stage.timeline().time > stood);
    try stage.session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 50 });
    try stage.step(40);
    try expect(stage.timeline().skipping);
    while (stage.timeline().state == .playing) _ = tick_ops.advance(stage.session, 1.0 / 60.0);
    try stage.step(60);
    try expect(!stage.session.screens.isShown("pause"));
}

test "a time line's fade is over the picture, and a skipped one's rest is played behind black" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    try stage.play();
    try stage.step(1);
    try expect(tick_ops.sceneFade(stage.session).alpha > 0.9);
    try stage.step(40);
    try expectEqual(@as(f32, 0), tick_ops.sceneFade(stage.session).alpha);
    stage.timeline().skipping = true;
    try expectEqual(@as(f32, 1), tick_ops.sceneFade(stage.session).alpha);
    while (stage.timeline().state == .playing) _ = tick_ops.advance(stage.session, 1.0 / 60.0);
    try expectEqual(@as(f32, 0), tick_ops.sceneFade(stage.session).alpha);
}

test "a time line puts the game's screens up and takes them down, but none the game put up itself" {
    var stage = try Stage.init(
        \\{ "length": 3, "screens": [ { "at": 0.5, "for": 1, "screen": "hud" }, { "at": 1, "for": 1, "screen": "title" } ] }
    );
    defer stage.deinit();
    const session = stage.session;
    var screens: components.Screens = .{ .screen_count = 2 };
    screens.screens[0].setName("hud");
    screens.screens[1].setName("title");
    const lists = try session.world.createNamedEntity("Screens");
    try session.world.setComponent(lists, components.Screens, screens);
    try stage.play();
    try session.ops().showScreen(.{ .name = "hud" });
    try stage.step(59);
    try expect(session.screens.isShown("hud") and !session.screens.isShown("title"));
    // The title freezes the world it is put over, the clock with it.
    try stage.step(2);
    try expect(session.screens.isShown("title"));
    _ = session.ops().hideScreen(.{ .name = "title" }) catch {};
    try stage.step(20);
    // The player closed it: it stays closed.
    try expect(!session.screens.isShown("title"));
    try stage.step(20);
    try expect(session.screens.isShown("hud"));
    // Stopped in the middle, what it put up goes with what the game did.
    _ = try session.ops().hideScreen(.{ .name = "hud" });
    stage.timeline().restart(0);
    try stage.step(1);
    try session.ops().showScreen(.{ .name = "hud" });
    try stage.step(61);
    try expect(session.screens.isShown("title") and session.screens.isShown("hud"));
    try session.ops().setPlayState(.stopped);
    try expect(!session.screens.isShown("title") and !session.screens.isShown("hud"));
}

test "a file saved again while it plays goes on from where it is, as the new file has it" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    try stage.play();
    try stage.step(120);
    try expectApprox(@as(f32, 4), stage.placeOf(stage.gate)[1], 1e-4);
    try stage.save(path,
        \\{ "length": 3, "keys": [ { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [2, 1, 0] } ] }
    );
    try stage.step(1);
    try expectEqual(@as(f32, 2), stage.placeOf(stage.gate)[0]);
    try expect(stage.timeline().time > 2);
}

test "a film, a conversation and a quest saved again are read again, the project's own and a package's" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    const stories = &stage.session.stories;
    inline for (.{ "", "packages/harbour/" }) |folder| {
        const film = folder ++ "timelines/ship.timeline.json";
        const talk = folder ++ "talks/ship.talk.json";
        const quest = folder ++ "quests/ship.quest.json";
        try stage.save(film, "{ \"length\": 1 }");
        try stage.save(talk, "{ \"lines\": [ { \"say\": \"Ahoy!\" } ] }");
        try stage.save(quest, "{ \"title\": \"The ship\", \"steps\": [ { \"id\": \"aboard\" } ] }");
        try expectEqual(@as(f64, 1), stories.runner.cache.get(film).?.length);
        try expectEqual(@as(usize, 1), stories.talking.runner.cache.get(talk).?.file.lines.len);
        try expectEqual(@as(usize, 1), stories.quests.get(quest).?.file.steps.len);

        try stage.save(film, "{ \"length\": 12 }");
        try stage.save(talk, "{ \"lines\": [ { \"say\": \"Ahoy!\" }, { \"say\": \"Who are you?\" } ] }");
        try stage.save(quest, "{ \"title\": \"The ship\", \"steps\": [ { \"id\": \"aboard\" }, { \"id\": \"sail\" } ] }");
        try expectEqual(@as(f64, 12), stories.runner.cache.get(film).?.length);
        try expectEqual(@as(usize, 2), stories.talking.runner.cache.get(talk).?.file.lines.len);
        try expectEqual(@as(usize, 2), stories.quests.get(quest).?.file.steps.len);
    }
}

test "saved in the middle of a film and loaded again, it goes on from there with the gate where it was" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    const world = &stage.session.world;
    try world.setComponent(stage.film, components.Persist, .{});
    try stage.play();
    try stage.step(60);
    const half_open = stage.placeOf(stage.gate)[1];
    try stage.session.ops().saveGame(.{ .slot = "middle" });
    try stage.step(120);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    try stage.session.ops().loadGame("middle");
    try expectEqual(components.timeline_mod.State.playing, stage.timeline().state);
    try stage.step(1);
    try expectApprox(half_open, stage.placeOf(stage.gate)[1], 0.12);
    try expectEqual(stage.film, components.camera_mod.activeEntity(world).?);
    try stage.step(119);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    try expectApprox(@as(f32, 4), stage.placeOf(stage.gate)[1], 1e-4);
}

test "a rollback puts a film back where it was" {
    var stage = try Stage.build(intro, false);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(50);
    const before = session.stateDigest();
    const kept = try StateSnapshot.capture(allocator, session);
    defer kept.destroy(session);
    try stage.step(60);
    const after = session.stateDigest();
    try expectEqual(@as(usize, 1), try stage.heard());
    try kept.restore(session);
    try expectEqual(before, session.stateDigest());
    session.resimulating = true;
    try stage.step(60);
    session.resimulating = false;
    try expectEqual(after, session.stateDigest());
    // The trace has a row for each time a step ran, and this one ran twice. That it is
    // heard once is the mixer's (`audio/rerun.zig`), and `net/rollback_story_tests.zig`
    // counts what a match hears.
    try expectEqual(@as(usize, 2), try stage.heard());
}

test "a film three kilometres out moves the world to its camera once, and everything in it is where the file says" {
    var stage = try Stage.init(
        \\{ "length": 2, "shots": [ { "at": 0, "position": [3000, 2, 9], "look_point": [3000, 1, 0] } ],
        \\  "keys": [ { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [3000, 1, 0] },
        \\            { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [3000, 4, 0] } ] }
    );
    defer stage.deinit();
    const world = &stage.session.world;
    const origin = try world.createNamedEntity("Origin");
    try world.setComponent(origin, components.FloatingOrigin, .{});
    try stage.play();
    try stage.step(90);
    try expectEqual(@as(u32, 1), world.getComponent(origin, components.FloatingOrigin).?.shifts);
    try expectPlace(.{ 3000, 2, 9 }, world, stage.film);
    try expectPlace(.{ 3000, 4, 0 }, world, stage.gate);
    // Over: the world is around the player again, and what the film moved stays there.
    try stage.step(60);
    try expectEqual(@as(u32, 2), world.getComponent(origin, components.FloatingOrigin).?.shifts);
    try expectEqual([3]i32{ 0, 0, 0 }, floating_origin.stateOf(world).?.origin);
    try expectPlace(.{ 3000, 4, 0 }, world, stage.gate);
}

/// Where somebody is in the numbers of the scene's file, wherever the world was moved to.
fn expectPlace(wanted: [3]f64, world: *const World, entity: Entity) !void {
    const state = floating_origin.stateOf(world).?;
    const place: [4]f32 = world.getComponent(entity, Transform).?.position;
    const found = floating_origin.worldOf(state.origin, state.cell, place[0..3].*);
    errdefer std.debug.print("{s} is at {any}, not at {any}\n", .{ world.getName(entity) orelse "", found, wanted });
    for (wanted, found) |want, have| try std.testing.expectApproxEqAbs(want, have, 1e-3);
}

test "stopped, the scene is as it was, and playing again starts from the beginning" {
    var stage = try Stage.init(intro);
    defer stage.deinit();
    const before = stage.session.stateDigest();
    var digests: [2]u64 = undefined;
    for (&digests) |*digest| {
        try stage.play();
        try stage.step(100);
        digest.* = stage.session.stateDigest();
        try stage.session.ops().setPlayState(.stopped);
        try expectEqual(before, stage.session.stateDigest());
    }
    try expectEqual(digests[0], digests[1]);
}

test "a close-up is of the face wherever the clip has it, and stands still over one that goes round" {
    var stage = try Stage.build(
        \\{ "length": 9, "shots": [ { "at": 0, "frame": ["Guard"], "size": "close", "side": 0 } ] }
    , false);
    defer stage.deinit();
    const session = stage.session;
    const puppet = try @import("../animation/puppet_fixture.zig").puppetGlb(allocator);
    defer allocator.free(puppet);
    try session.project.writeFile("assets/puppet.glb", puppet);
    const guard = try Stage.put(&session.world, "Guard", .{ 4, 0, 0 });
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("assets/puppet.glb");
    try session.world.setComponent(guard, components.MeshRenderer, mesh);
    var animator: components.Animator = .{};
    animator.setClip("Breathe");
    try session.world.setComponent(guard, components.Animator, animator);

    try stage.play();
    try stage.step(1);
    const first = session.world.getComponent(stage.film, Transform).?.position;
    // In front of it, as high as its face.
    try expect(first[2] > 0.3 and first[1] > 1.5 and first[1] < 1.8);
    for (0..40) |_| {
        try stage.step(1);
        try expectEqual(first, session.world.getComponent(stage.film, Transform).?.position);
    }

    // It leans far forward: the camera goes down with it, and back from it.
    const playing = session.world.getComponentMut(guard, components.Animator).?;
    playing.setClip("Recoil");
    playing.loop = false;
    try stage.step(120);
    const leans = session.world.getComponent(stage.film, Transform).?.position;
    try expect(leans[1] < first[1] - 0.05 and leans[2] > first[2] + 0.2);
}

test "somebody a film brings who plays that film again does not come, however many others are between" {
    const plays = "{{ \"zigame_scene\": 1, \"entities\": [ {{ \"id\": 0, \"name\": \"P\", \"parent\": null, \"components\": {{ \"Transform\": {{}} }} }}, {{ \"id\": 1, \"name\": \"Inside\", \"parent\": 0, \"components\": {{ \"Timeline\": {{ \"file\": \"timelines/{s}.timeline.json\", \"state\": \"playing\" }} }} }} ] }}";
    const brings = "{{ \"length\": 5, \"actors\": [ {{ \"name\": \"First\", \"prefab\": \"prefabs/{0s}.json\" }}, {{ \"name\": \"Second\", \"prefab\": \"prefabs/{0s}.json\" }} ] }}";
    // Each film brings two of a prefab, and which one that is.
    const Case = struct { prefab: []const u8, comes: usize };
    for ([_]Case{ .{ .prefab = "twin", .comes = 0 }, .{ .prefab = "egg", .comes = 2 } }) |case| {
        var buffer: [256]u8 = undefined;
        var stage = try Stage.build(try std.fmt.bufPrint(&buffer, brings, .{case.prefab}), false);
        defer stage.deinit();
        const project = &stage.session.project;
        try project.writeFile("prefabs/twin.json", std.fmt.comptimePrint(plays, .{"intro"}));
        try project.writeFile("prefabs/egg.json", std.fmt.comptimePrint(plays, .{"hatch"}));
        try project.writeFile("timelines/hatch.timeline.json", std.fmt.comptimePrint(brings, .{"twin"}));
        try stage.play();
        const before = stage.session.world.entityCount();
        try stage.step(12);
        // An egg is an entity and the one inside it.
        try expectEqual(before + 2 * case.comes, stage.session.world.entityCount());
        try expectEqual(components.timeline_mod.State.playing, stage.timeline().state);
    }
}

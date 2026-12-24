const std = @import("std");
const game_host = @import("game_host.zig");
const keys = @import("keys.zig");
const pads = @import("pads.zig");
const ops_mod = @import("../ops/ops.zig");
const device_ops = @import("../ops/device_ops.zig");
const player_ops = @import("../ops/player_ops.zig");
const prompt_ops = @import("../ops/prompt_ops.zig");
const behaviour = @import("../project/behaviour.zig");
const button_run = @import("../ui/button_run.zig");
const components = @import("../components/mod.zig");
const audio = @import("../audio/audio.zig");

const Host = game_host.Host;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;

/// A project made from a template in a temp directory (no git).
const TempProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn create(template: []const u8) !TempProject {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &path_buffer);
        const root = try std.fs.path.join(allocator, &.{ path_buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn write(self: *TempProject, relative: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
    }

    fn deinit(self: *TempProject) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const frame_ms: f64 = 1000.0 / 60.0;

fn keyIndex(name: []const u8) u32 {
    return keys.indexOfName(name) orelse @panic("a key the table has");
}

/// A steady 440 Hz sine, `seconds` long at 48 kHz mono, amplitude 0.5 (RMS
/// 0.354): a clip that loops seamlessly enough to be "a sound that plays".
fn toneWav(seconds: f32) ![]u8 {
    const rate: u32 = 48_000;
    const count: usize = @intFromFloat(@as(f32, @floatFromInt(rate)) * seconds);
    const samples = try allocator.alloc(i16, count);
    defer allocator.free(samples);
    for (samples, 0..) |*sample, index| {
        const time = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(rate));
        sample.* = @intFromFloat(@sin(time * 440.0 * 2.0 * std.math.pi) * 0.5 * 32000.0);
    }
    return audio.wav.encode(allocator, .{ .sample_rate = rate, .channels = 1 }, samples);
}

/// Give the project `assets/tone.wav`.
fn addTone(project: *TempProject) !void {
    const bytes = try toneWav(0.5);
    defer allocator.free(bytes);
    const assets = try std.fs.path.join(allocator, &.{ project.root, "assets" });
    defer allocator.free(assets);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, assets);
    try project.write("assets/tone.wav", bytes);
}

/// An entity playing `assets/tone.wav` on a loop, flat (not spatial), spawned
/// through the same op `zigame scene spawn` takes.
fn spawnTone(host: *Host) !void {
    _ = try host.session.ops().spawn(.{
        .name = "Tone",
        .components_json = "{\"AudioSource\":{\"clip\":\"assets/tone.wav\",\"looping\":true,\"play_on_start\":true}}",
    });
}

/// Root-mean-square over every sample of an interleaved block: "how loud".
fn rmsOf(samples: []const f32) f64 {
    if (samples.len == 0) return 0;
    var sum: f64 = 0;
    for (samples) |sample| sum += @as(f64, sample) * @as(f64, sample);
    return @sqrt(sum / @as(f64, @floatFromInt(samples.len)));
}

fn playerX(host: *const Host) f32 {
    const player = host.session.findEntityByName("Player") orelse return std.math.nan(f32);
    const transform = host.session.world.getComponent(player, components.Transform) orelse return std.math.nan(f32);
    const position: [4]f32 = transform.position;
    return position[0];
}

test "the host starts the top-down template on its title screen and a frame is one step" {
    var project = try TempProject.create("top_down_2d");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1280, .height = 720 });
    defer host.deinit();

    try std.testing.expectEqual(.playing, host.session.play_state);
    try std.testing.expect(host.session.screens.isShown("title"));
    try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms));
    try std.testing.expectEqual(@as(u64, 1), host.frameCount());
    // A display faster than 60 Hz: the steps come out of the accumulated time.
    try std.testing.expectEqual(@as(?u32, 0), host.frame(frame_ms / 2));
    try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms / 2));
}

test "a tab that slept folds at most a quarter second into the game" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    try std.testing.expectEqual(@as(?u32, 15), host.frame(10_000));
    // Nonsense from a page (NaN, negative) runs nothing rather than something.
    try std.testing.expectEqual(@as(?u32, 0), host.frame(std.math.nan(f64)));
    try std.testing.expectEqual(@as(?u32, 0), host.frame(-50));
}

test "a key tapped and released between two frames still reaches one step" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const snapshot = host.session.scriptInput().?;

    host.key(keyIndex("D"), true);
    host.key(keyIndex("D"), false);
    // A frame too short to step keeps the tap for the one that does.
    try std.testing.expectEqual(@as(?u32, 0), host.frame(1));
    try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms));
    try std.testing.expect(snapshot.isDown("D"));
    // …and exactly one: the next stepped frame has it up again.
    _ = host.frame(frame_ms);
    try std.testing.expect(!snapshot.isDown("D"));

    // A key past the table (a newer page) is ignored, not a crash.
    host.key(keys.count + 7, true);
    _ = host.frame(frame_ms);
}

test "a prompt shows what is printed on the player's own keys, and the key keeps its place" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    _ = host.frame(frame_ms);
    var line: [256]u8 = undefined;
    var plain: [256]u8 = undefined;
    try std.testing.expectEqualStrings("[W][A][S][D]", button_run.plain(prompt_ops.value(host.session, "action:Horizontal,Vertical", &line).?, .{}, &plain));
    // A French keyboard, as the page tells it; a key past the table and what
    // is no character are ignored.
    host.keyPrint(keyIndex("W"), 'Z');
    host.keyPrint(keyIndex("A"), 'Q');
    host.keyPrint(keys.count + 3, 'X');
    host.keyPrint(keyIndex("S"), 0xffff_ffff);
    try std.testing.expectEqualStrings("[Z][Q][S][D]", button_run.plain(prompt_ops.value(host.session, "action:Horizontal,Vertical", &line).?, .{}, &plain));
    // The same key walks: its place is what the map means.
    host.key(keyIndex("W"), true);
    _ = host.frame(frame_ms);
    try std.testing.expect(host.session.scriptInput().?.axis("Vertical") > 0.9);
}

test "the pointer reports its position and buttons, and a click shorter than a frame counts" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const snapshot = host.session.scriptInput().?;

    host.pointerAt(100, 50, 0);
    host.pointerAt(100, 50, 1);
    host.pointerAt(110, 50, 0);
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(@as(f32, 110), snapshot.axis("MouseX"));
    try std.testing.expectEqual(@as(f32, 50), snapshot.axis("MouseY"));
    try std.testing.expect(snapshot.isDown("Mouse1"));
    _ = host.frame(frame_ms);
    try std.testing.expect(!snapshot.isDown("Mouse1"));

    // Off the canvas: no position at all.
    host.pointerAt(-1, -1, 0);
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(@as(f32, 0), snapshot.axis("MouseInside"));
}

test "a turn of the wheel reaches the game once: on a slow page, on a fast one and in the replay" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try project.write("scripts/zoom.lua",
        \\function on_update(self, dt)
        \\  local place = self:get("Transform")
        \\  place.position.x = place.position.x + zigame.input.mouse_wheel()
        \\  self:set("Transform", place)
        \\end
    );
    try project.write("scenes/main.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Camera","components":{"Transform":{"position":[0,2,6]},"Camera":{}}},
        \\ {"id":1,"name":"Player","components":{"Transform":{},"Script":{"path":"scripts/zoom.lua"}}}]}
    );
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    try host.startRecording();
    // A frame that owes two steps turns it in one of them.
    host.wheelTurned(1);
    try std.testing.expectEqual(@as(?u32, 2), host.frame(frame_ms * 2));
    try std.testing.expectEqual(@as(f32, 1), playerX(&host));
    // The same turn again is another one.
    host.wheelTurned(1);
    try std.testing.expectEqual(@as(?u32, 2), host.frame(frame_ms * 2));
    try std.testing.expectEqual(@as(f32, 2), playerX(&host));
    // On a display faster than the steps a frame may step nothing: it waits.
    host.wheelTurned(-3);
    try std.testing.expectEqual(@as(?u32, 0), host.frame(frame_ms / 4));
    host.wheelTurned(-1);
    try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms));
    try std.testing.expectEqual(@as(f32, -2), playerX(&host));
    try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms));
    try std.testing.expectEqual(@as(f32, -2), playerX(&host));

    try project.write("wheel.replay", host.recordingText());
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    const replayed = try session.ops().replay(allocator, .{ .path = "wheel.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    try std.testing.expect(replayed.reproduced());
}

test "behaviour even_mouse_look: on a page a game of 1.0.0 turns the view less the faster the screen, as it did, and as far on every one once that is on" {
    // Half a second of a hand that moves 600 pixels a second: 15 full deflections, had the page one
    // step a picture. 1.0.0 lost what moved in a picture without a step.
    const Case = struct { engine: ?[]const u8 = null, block: ?[]const u8 = null, at_144: f32 };
    for ([_]Case{
        .{ .at_144 = 15 },
        .{ .engine = "\"1.0.0\"", .at_144 = 6.25 },
        .{ .engine = "\"1.0.0\"", .block = "{\"even_mouse_look\":true}", .at_144 = 15 },
    }) |case| {
        var project = try TempProject.create("empty");
        defer project.deinit();
        {
            var opened = try ops_mod.Project.open(allocator, project.root);
            defer opened.deinit();
            if (case.engine) |version| try opened.setManifestKey(allocator, "engine", version);
            if (case.block) |said| try opened.setManifestKey(allocator, behaviour.key, said);
        }
        for ([_]u32{ 60, 144 }, [_]f32{ 15, case.at_144 }) |rate, wanted| {
            var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
            defer host.deinit();
            const turned = turnedAt(&host, rate);
            std.testing.expectApproxEqAbs(wanted, turned, 0.55) catch |err| {
                std.debug.print("engine {s}, {s}, at {d} pictures a second: {d:.2} deflections\n", .{ case.engine orelse "this one", case.block orelse "no block", rate, turned });
                return err;
            };
        }
    }
}

/// How far half a second of a hand that moves 600 pixels a second turns the view, on a page that
/// draws `rate` pictures a second.
fn turnedAt(host: *Host, rate: u32) f32 {
    const snapshot = host.session.scriptInput().?;
    var x: f32 = 10;
    var turned: f32 = 0;
    host.pointerAt(x, 300, 0);
    for (0..rate / 2 + 1) |picture| {
        const steps = host.frame(1000.0 / @as(f64, @floatFromInt(rate))).?;
        if (picture > 0) turned += snapshot.axis("mousedx") * @as(f32, @floatFromInt(steps));
        x += 600.0 / @as(f32, @floatFromInt(rate));
        host.pointerAt(x, 300, 0);
    }
    return turned;
}

test "a pad is held while the page reports it and released the frame it stops" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const snapshot = host.session.scriptInput().?;

    host.gamepad(0, .{ .buttons = 1, .left_x = 0.8 });
    _ = host.frame(frame_ms);
    try std.testing.expect(snapshot.isDown("south"));
    try std.testing.expectEqual(@as(f32, 0.8), snapshot.axis("leftx"));
    // Not reported this frame (unplugged, or the page stopped): released.
    _ = host.frame(frame_ms);
    try std.testing.expect(!snapshot.isDown("south"));
    try std.testing.expectEqual(@as(f32, 0), snapshot.axis("leftx"));
    // The touch controls have a place of their own; nothing past it counts.
    host.gamepad(pads.touch_pad, .{ .buttons = 1 });
    _ = host.frame(frame_ms);
    try std.testing.expect(snapshot.isDown("south"));
    host.gamepad(pads.touch_pad + 1, .{ .buttons = 1 });
    _ = host.frame(frame_ms);
    try std.testing.expect(!snapshot.isDown("south"));
}

test "with two players, each of the page's pads drives its own and the touch controls stay player 1's" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    host.session.controllers.setPlayers(2);
    const first = host.session.playerInput(1).?;
    const second = host.session.playerInput(2).?;

    host.gamepad(0, .{});
    host.gamepad(2, .{});
    _ = host.frame(frame_ms);
    host.gamepad(0, .{ .buttons = 1 });
    host.gamepad(2, .{ .left_x = -1 });
    host.gamepad(pads.touch_pad, .{ .buttons = 2 });
    _ = host.frame(frame_ms);
    try std.testing.expect(first.isDown("south") and first.isDown("east"));
    try std.testing.expectEqual(@as(f32, 0), first.axis("leftx"));
    try std.testing.expect(!second.isDown("south") and !second.isDown("east"));
    try std.testing.expectEqual(@as(f32, -1), second.axis("leftx"));

    // The first one is unplugged, and comes back as who it was.
    host.gamepad(2, .{ .left_x = -1 });
    _ = host.frame(frame_ms);
    try std.testing.expect(!first.isDown("south"));
    try std.testing.expectEqual(@as(f32, -1), second.axis("leftx"));
    try std.testing.expect(!host.session.controllers.slice()[0].connected);
    host.gamepad(0, .{ .buttons = 1 });
    host.gamepad(2, .{});
    _ = host.frame(frame_ms);
    try std.testing.expect(first.isDown("south"));
    try std.testing.expect(!second.isDown("south"));
}

test "a rumble the game asks for waits for the page, on the controller of the player it is for" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    host.session.controllers.setPlayers(2);
    // The second player's shakes; the first one's is a kind the browser cannot reach.
    host.gamepadAbout(0, 2, 0);
    host.gamepadAbout(1, 1, 3);
    host.gamepad(0, .{});
    host.gamepad(1, .{});
    _ = host.frame(frame_ms);
    try std.testing.expectEqualStrings("PlayStation Controller 1", host.session.controllers.slice()[0].name());
    try std.testing.expectEqualStrings("Xbox Controller 2", host.session.controllers.slice()[1].name());

    try std.testing.expectEqual(@as(u8, 0), host.session.requestRumble(.{ .low = 1, .high = 0.5, .seconds = 0.2 }, null, .op).delivered);
    try std.testing.expect(host.takeRumble(0) == null);
    try std.testing.expectEqual(@as(u8, 1), host.session.requestRumble(.{ .low = 1, .high = 0.5, .seconds = 0.2, .player = 2 }, null, .op).delivered);
    const shake = host.takeRumble(1).?;
    try std.testing.expectEqual(@as(f32, 1), shake.low);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), shake.high, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), shake.seconds, 0.001);
    try std.testing.expect(host.takeRumble(1) == null);
}

test "a menu that is read aloud waits for the page, what cuts the last line short first" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const session = host.session;
    try session.ops().showScreen(.{ .name = "controls" });
    for (0..3) |_| _ = host.frame(frame_ms);
    try std.testing.expect(host.takeSpoken() == null);

    player_ops.setOption(session, 1, .read_aloud, 1);
    for (0..3) |_| _ = host.frame(frame_ms);
    const line = host.takeSpoken() orelse return error.NothingSaid;
    try std.testing.expectStringStartsWith(line.slice(), "!Controls. Keyboard. ");
    try std.testing.expect(host.takeSpoken() == null);
    // The menu is gone: quiet is a line too.
    try session.ops().hideScreen(.{ .name = "controls" });
    for (0..2) |_| _ = host.frame(frame_ms);
    try std.testing.expectEqualStrings("!", (host.takeSpoken() orelse return error.NotQuiet).slice());
    try std.testing.expect(host.takeSpoken() == null);
}

test "a resize lays the screens out for the new canvas" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    host.resize(1024, 768);
    try std.testing.expectEqual(@as(u32, 1024), host.session.ui_width);
    host.resize(0, 768);
    try std.testing.expectEqual(@as(u32, 1024), host.session.ui_width);
}

test "a system that asks for less movement gets it in a game where the player has chosen nothing" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const motion_ops = @import("../ops/motion_ops.zig");
    try std.testing.expect(!motion_ops.isStill(host.session));
    host.lessMotion(true);
    try std.testing.expect(motion_ops.isStill(host.session));
    // The player's own word is the last one.
    motion_ops.setStill(host.session, false);
    try std.testing.expect(!motion_ops.isStill(host.session));
}

test "a player in a browser reads the first of its languages that the game speaks, until they choose" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try project.write("strings.json", "{\"play\":\"Play\"}");
    try project.write("strings.de.json", "{\"play\":\"Spielen\"}");
    try project.write("strings.fr.json", "{\"play\":\"Jouer\"}");
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const language_ops = @import("../ops/language_ops.zig");
    try std.testing.expectEqualStrings("en", language_ops.current(host.session).tag.get());
    host.languages("it,de-AT,de,fr");
    try std.testing.expectEqualStrings("de", language_ops.current(host.session).tag.get());
    try std.testing.expect(language_ops.choose(host.session, "fr"));
    host.languages("de");
    try std.testing.expectEqualStrings("fr", language_ops.current(host.session).tag.get());
}

test "physics bodies are what makes a 3D project need Jolt" {
    var project = try TempProject.create("top_down_2d");
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try std.testing.expect(!game_host.hasPhysicsBodies(&session.world));
    try session.loadDefaultScene();
    try std.testing.expect(game_host.hasPhysicsBodies(&session.world));
}

test "each refusal has its own ABI code" {
    try std.testing.expectEqual(@as(i32, -2), game_host.startCode(error.NeedsJolt));
    try std.testing.expectEqual(@as(i32, -1), game_host.startCode(error.NotAProject));
    try std.testing.expectEqual(@as(i32, -1), game_host.startCode(error.InvalidManifest));
    try std.testing.expectEqual(@as(i32, -3), game_host.startCode(error.OutOfMemory));
}

test "a directory with no project is not started" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    try std.testing.expectError(error.NotAProject, Host.start(allocator, .{ .project_dir = path_buffer[0..len], .width = 800, .height = 600 }));
}

/// The scripted session both halves of the equivalence test play: Play on the
/// title (Return, one frame), right for a second, down for a bit over one,
/// then left while down is still held. Frames are SIMULATION frames.
const script = [_]struct { frame: u64, key: []const u8, down: bool }{
    .{ .frame = 10, .key = "Return", .down = true },
    .{ .frame = 11, .key = "Return", .down = false },
    .{ .frame = 20, .key = "D", .down = true },
    .{ .frame = 80, .key = "D", .down = false },
    .{ .frame = 85, .key = "S", .down = true },
    .{ .frame = 160, .key = "A", .down = true },
    .{ .frame = 170, .key = "S", .down = false },
    .{ .frame = 200, .key = "A", .down = false },
};
const last_frame: u64 = 240;

const replay_text =
    \\{"zigame_replay":1,"project":"proj","scene":"scenes/main.json","seed":1,"step":0.016666668,"viewport":[1280,720],"screens":["title"]}
    \\{"frame":10,"kind":"key","name":"Return","phase":"press","frames":1}
    \\{"frame":20,"kind":"key","name":"D","phase":"hold"}
    \\{"frame":80,"kind":"key","name":"D","phase":"release"}
    \\{"frame":85,"kind":"key","name":"S","phase":"hold"}
    \\{"frame":160,"kind":"key","name":"A","phase":"hold"}
    \\{"frame":170,"kind":"key","name":"S","phase":"release"}
    \\{"frame":200,"kind":"key","name":"A","phase":"release"}
    \\{"frame":240}
    \\
;

test "keys through the web host reach the same digest on every frame as the same keys replayed" {
    // The web host feeds keys the way a window does (the held set, through
    // the `KeyFeed`); a `.replay` injects them. Natively, frame for frame,
    // the two must be one game — which is what lets the wasm module's digests
    // be compared with `zigame run --replay --digest` at all (docs/WEB.md).
    var project = try TempProject.create("top_down_2d");
    defer project.deinit();
    try project.write("web.replay", replay_text);

    const reference = blk: {
        const session = try Session.open(allocator, std.testing.io, project.root);
        defer session.deinit();
        break :blk try session.ops().replay(allocator, .{ .path = "web.replay", .digests = true });
    };
    defer Session.freeReplayResult(allocator, reference);
    try std.testing.expectEqual(last_frame + 1, reference.digests.len);

    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1280, .height = 720 });
    defer host.deinit();
    const start_x = playerX(&host);
    var frame: u64 = 0;
    while (frame <= last_frame) : (frame += 1) {
        if (host.digest() != reference.digests[frame]) {
            std.debug.print("frame {d}: host {x:0>16}, replay {x:0>16}\n", .{ frame, host.digest(), reference.digests[frame] });
            return error.TestUnexpectedResult;
        }
        for (script) |row| {
            if (row.frame == frame) host.key(keyIndex(row.key), row.down);
        }
        try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms));
    }
    // …and the session really played: Play was pressed and the player walked.
    try std.testing.expect(!host.session.screens.isShown("title"));
    try std.testing.expect(playerX(&host) > start_x + 1);
    try std.testing.expectEqual(reference.final_digest, host.digest());
}

/// One animation frame's worth of the mix at 48 kHz and 60 Hz.
const audio_frames_per_frame: u32 = 800;

test "a looping AudioSource reaches the page's mix: loud frames after a few frames" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try addTone(&project);
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    try std.testing.expectEqual(game_host.default_audio_rate, host.audioRate());
    try spawnTone(&host);

    var block: [audio_frames_per_frame * game_host.audio_channels]f32 = undefined;
    var last_rms: f64 = 0;
    for (0..4) |_| {
        _ = host.frame(frame_ms);
        const written = host.pullAudio(&block, audio_frames_per_frame);
        try std.testing.expectEqual(audio_frames_per_frame, written);
        last_rms = rmsOf(block[0 .. written * game_host.audio_channels]);
    }
    // The tone is a 0.5 sine, flat at volume 1: RMS ~0.345 in both channels.
    try std.testing.expect(last_rms > 0.3);
}

test "a project with no sound hands the page silence, every frame it asks for" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();

    var block: [audio_frames_per_frame * game_host.audio_channels]f32 = @splat(1);
    for (0..3) |_| {
        _ = host.frame(frame_ms);
        try std.testing.expectEqual(audio_frames_per_frame, host.pullAudio(&block, audio_frames_per_frame));
        for (block) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    }
}

test "asking for more of the mix than the buffer holds is clamped to the buffer" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try addTone(&project);
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    try spawnTone(&host);
    _ = host.frame(frame_ms);

    // 64 frames of room (plus one odd float that holds no whole frame).
    var small: [64 * game_host.audio_channels + 1]f32 = @splat(0);
    try std.testing.expectEqual(@as(u32, 64), host.pullAudio(&small, 1000));
    try std.testing.expect(rmsOf(small[0 .. 64 * game_host.audio_channels]) > 0);
    try std.testing.expectEqual(@as(f32, 0), small[small.len - 1]);
    try std.testing.expectEqual(@as(u32, 0), host.pullAudio(&small, 0));
    try std.testing.expectEqual(@as(u32, 0), host.pullAudio(small[0..1], 10));
}

test "the mix is made at the page's rate; a rate miniaudio cannot mix gets 48 kHz" {
    try std.testing.expectEqual(@as(u32, 44_100), game_host.audioRateFor(44_100));
    try std.testing.expectEqual(@as(u32, 96_000), game_host.audioRateFor(96_000));
    try std.testing.expectEqual(game_host.default_audio_rate, game_host.audioRateFor(0));
    try std.testing.expectEqual(game_host.default_audio_rate, game_host.audioRateFor(4_000));
    try std.testing.expectEqual(game_host.default_audio_rate, game_host.audioRateFor(400_000));

    var project = try TempProject.create("empty");
    defer project.deinit();
    try addTone(&project);
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600, .audio_rate = 44_100 });
    defer host.deinit();
    try std.testing.expectEqual(@as(u32, 44_100), host.audioRate());
    try std.testing.expectEqual(game_host.audio_channels, host.session.audio.?.channels());
    // …and the mixer made at that rate is the one the game plays through.
    try std.testing.expect(host.session.scripts.?.audio == host.session.audio);
    try spawnTone(&host);
    var block: [735 * game_host.audio_channels]f32 = undefined;
    for (0..3) |_| {
        _ = host.frame(frame_ms);
        try std.testing.expectEqual(@as(u32, 735), host.pullAudio(&block, 735));
    }
    try std.testing.expect(rmsOf(&block) > 0.3);
}

test "pulling the mix never moves the simulation: the same digest on every frame, pulled or not" {
    // Audio is one-way (nothing in `audio/engine.zig` writes the world), so a
    // page that pulls the mix every frame plays the same game as one that
    // never does — which is what lets the gate's digests stand for both.
    var project = try TempProject.create("top_down_2d");
    defer project.deinit();
    try addTone(&project);

    var quiet_digests: [last_frame + 1]u64 = undefined;
    {
        var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1280, .height = 720 });
        defer host.deinit();
        try spawnTone(&host);
        for (&quiet_digests, 0..) |*digest, frame| {
            digest.* = host.digest();
            for (script) |row| {
                if (row.frame == frame) host.key(keyIndex(row.key), row.down);
            }
            _ = host.frame(frame_ms);
        }
    }

    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1280, .height = 720 });
    defer host.deinit();
    try spawnTone(&host);
    var block: [audio_frames_per_frame * game_host.audio_channels]f32 = undefined;
    var heard: f64 = 0;
    for (quiet_digests, 0..) |expected, frame| {
        if (host.digest() != expected) {
            std.debug.print("frame {d}: pulling {x:0>16}, not pulling {x:0>16}\n", .{ frame, host.digest(), expected });
            return error.TestUnexpectedResult;
        }
        for (script) |row| {
            if (row.frame == frame) host.key(keyIndex(row.key), row.down);
        }
        _ = host.frame(frame_ms);
        const written = host.pullAudio(&block, audio_frames_per_frame);
        heard = @max(heard, rmsOf(block[0 .. written * game_host.audio_channels]));
    }
    // The control: the mix really was pulled, and it was not silence.
    try std.testing.expect(heard > 0.3);
}

test "the page gets the project's touch layout: from its input map, or none when web.touch is false" {
    var project = try TempProject.create("top_down_2d");
    defer project.deinit();
    {
        var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
        defer host.deinit();
        const json = host.touchJson();
        try std.testing.expect(std.mem.startsWith(u8, json, "{\"enabled\":true,\"stick\":{\"kind\":\"axes\",\"side\":\"left\"},"));
        try std.testing.expect(std.mem.indexOf(u8, json, "{\"action\":\"pause\",\"label\":\"Pause\",\"pad\":9}") != null);
        // Asked again (a page that rebuilds its overlay), the same answer.
        try std.testing.expectEqualStrings(json, host.touchJson());
    }
    const manifest_path = try std.fs.path.join(allocator, &.{ project.root, "project.json" });
    defer allocator.free(manifest_path);
    const manifest = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, allocator, .limited(1 << 20));
    defer allocator.free(manifest);
    const off = try std.mem.concat(allocator, u8, &.{ "{\"web\":{\"touch\":false},", manifest[1..] });
    defer allocator.free(off);
    try project.write("project.json", off);
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    try std.testing.expectEqualStrings("{\"enabled\":false}", host.touchJson());
}

test "the touch controls send what the player's own map has, as they want them, and say so when that changed" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try project.write("project.json",
        \\{"name":"p","default_scene":"scenes/main.json","input":{"jump":{"keys":["Space"],"buttons":["south"]}},
        \\ "web":{"touch":{"stick":"none","buttons":[{"action":"jump","label":"Hop"}],"top":[]}}}
    );
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const session = host.session;
    _ = host.frame(frame_ms);
    try std.testing.expect(std.mem.indexOf(u8, host.touchJson(), "{\"action\":\"jump\",\"label\":\"Hop\",\"pad\":0}") != null);
    const before = host.touchRevision();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    _ = try session.ops().playerSettings(arena.allocator(), .{ .control = "jump", .input = "west" });
    try std.testing.expect(host.touchRevision() != before);
    player_ops.setOption(session, 1, .touch_mirrored, 1);
    const json = host.touchJson();
    try std.testing.expect(std.mem.indexOf(u8, json, "{\"action\":\"jump\",\"label\":\"Hop\",\"pad\":2}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mirrored\":true") != null);
}

test "a finger is told from a controller and from the mouse, for one step at least" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const session = host.session;
    _ = host.touchJson();
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(.keyboard, device_ops.familyOf(session, 1));
    // The controls are up: nobody pressed anything, and they are what there is.
    host.finger(1, false);
    try std.testing.expectEqual(.touch, device_ops.familyOf(session, 1));
    host.key(keyIndex("D"), true);
    host.key(keyIndex("D"), false);
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(.keyboard, device_ops.familyOf(session, 1));
    // A tap on the game's picture, over before the frame: the mouse's button
    // for the game, a finger for whoever asks.
    host.pointerAt(100, 100, 1);
    host.finger(0, true);
    host.pointerAt(100, 100, 0);
    host.finger(0, false);
    _ = host.frame(frame_ms);
    try std.testing.expect(session.scriptInput().?.isDown("Mouse1"));
    try std.testing.expectEqual(.touch, device_ops.familyOf(session, 1));
    _ = host.frame(frame_ms);
    // The jump drawn on the glass is a controller's button for the game.
    host.gamepad(pads.touch_pad, .{ .buttons = 1 });
    _ = host.frame(frame_ms);
    try std.testing.expect(session.scriptInput().?.actionDown("jump"));
    try std.testing.expectEqual(.touch, device_ops.familyOf(session, 1));
    var line: [256]u8 = undefined;
    var plain: [256]u8 = undefined;
    try std.testing.expectEqualStrings("[Jump]", button_run.plain(prompt_ops.value(session, "action:jump", &line).?, .{}, &plain));
    try std.testing.expectEqualStrings("[Stick]", button_run.plain(prompt_ops.value(session, "action:Horizontal,Vertical", &line).?, .{}, &plain));
    // A controller is one again.
    _ = host.frame(frame_ms);
    host.gamepad(0, .{ .buttons = 1 });
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(.xbox, device_ops.familyOf(session, 1));
}

/// The page's virtual pad at `frame` of a touch-played run: a tap on the
/// primary button (south: Play on the title), then the stick pushed at
/// changing angles and depths — the analogue values a thumb makes — with the
/// button held under it for a while, then let go.
fn touchPad(frame: u64) ?pads.Report {
    const t: f32 = @floatFromInt(frame);
    return switch (frame) {
        10 => .{ .buttons = 1 },
        20...159 => .{
            .left_x = 0.35 + 0.6 * @sin(t / 17.0),
            .left_y = 0.7 * @cos(t / 23.0),
            .buttons = if (frame >= 90 and frame < 110) 1 else 0,
        },
        else => null,
    };
}

const touch_last_frame: u64 = 200;

test "while a film is on the touch controls have a button for it, and holding it skips the film" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    const session = host.session;
    @import("../ops/story_ops_skip_tests.zig").standStill(session);
    try session.project.writeFile("timelines/intro.timeline.json",
        \\{ "length": 20, "shots": [ { "at": 0, "position": [0, 2, 9], "look_point": [0, 0, 0] } ] }
    );
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(@as(u32, 0), host.touchSkip());
    const film = try session.world.createNamedEntity("Film");
    var line: components.Timeline = .{ .state = .playing };
    line.setFile("timelines/intro.timeline.json");
    try session.world.setComponent(film, components.Timeline, line);
    _ = host.frame(frame_ms);
    // Esc, Backspace, or a pad's B: the page has the pad's.
    try std.testing.expectEqual(@as(u32, 2), host.touchSkip());
    for (0..60) |_| {
        const code = host.touchSkip();
        host.gamepad(pads.touch_pad, .{ .buttons = if (code == 0) 0 else @as(u32, 1) << @intCast(code - 1) });
        _ = host.frame(frame_ms);
    }
    try std.testing.expectEqual(components.timeline_mod.State.done, session.world.getComponent(film, components.Timeline).?.state);
    try std.testing.expectEqual(@as(u32, 0), host.touchSkip());
    // One of another action has that action's button, and one nobody may skip has none.
    const again = session.world.getComponentMut(film, components.Timeline).?;
    again.restart(20);
    again.setSkipAction("jump");
    _ = host.frame(frame_ms);
    try std.testing.expectEqual(@as(u32, 1), host.touchSkip());
    session.world.getComponentMut(film, components.Timeline).?.skip = .no;
    try std.testing.expectEqual(@as(u32, 0), host.touchSkip());
}

test "a touch-played session is recorded as replay rows that replay natively to the same digest on every frame" {
    // docs/WEB.md -> "Touch controls": the page's touch overlay reports a
    // virtual pad; the host records what it fed the game through
    // `Replay.recordHostInput`, as `zigame run --record` does, so the file
    // replays natively to the page's digests.
    var project = try TempProject.create("top_down_2d");
    defer project.deinit();

    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1280, .height = 720 });
    defer host.deinit();
    try host.startRecording();
    const start_x = playerX(&host);
    var played: [touch_last_frame + 2]u64 = undefined;
    var frame: u64 = 0;
    while (frame <= touch_last_frame) : (frame += 1) {
        played[frame] = host.digest();
        if (touchPad(frame)) |report| host.gamepad(pads.touch_pad, report);
        try std.testing.expectEqual(@as(?u32, 1), host.frame(frame_ms));
    }
    played[touch_last_frame + 1] = host.digest();
    try std.testing.expect(!host.session.screens.isShown("title"));
    try std.testing.expect(@abs(playerX(&host) - start_x) > 1);

    const text = host.recordingText();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"gamepad_axis\",\"name\":\"leftx\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"name\":\"south\",\"phase\":\"hold\"") != null);
    try project.write("touch.replay", text);

    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    const replayed = try session.ops().replay(allocator, .{ .path = "touch.replay", .digests = true });
    defer Session.freeReplayResult(allocator, replayed);
    // The file ends with the page's own digest: the replay checks it too.
    try std.testing.expect(replayed.reproduced());
    try std.testing.expectEqual(played.len, replayed.digests.len);
    for (played, replayed.digests, 0..) |page, native, at| {
        if (page != native) {
            std.debug.print("frame {d}: page {x:0>16}, replay {x:0>16}\n", .{ at, page, native });
            return error.TestUnexpectedResult;
        }
    }
}

test "a recording starts before the first step, or not at all" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 800, .height = 600 });
    defer host.deinit();
    try std.testing.expectEqualStrings("", host.recordingText());
    _ = host.frame(frame_ms);
    // A replay starts from the scene as loaded: one started mid-game could never replay.
    try std.testing.expectError(error.AlreadyStepped, host.startRecording());
    try std.testing.expectEqualStrings("", host.recordingText());
}

/// A screen with one field, and a script that moves the player as far as the text in it is long.
fn addNameScreen(project: *TempProject, field: []const u8) !void {
    try project.write("scripts/names.lua",
        \\function on_start(self)
        \\  zigame.on("ui_change", function(e)
        \\    local place = self:get("Transform")
        \\    place.position.x = #e.value
        \\    self:set("Transform", place)
        \\  end)
        \\end
    );
    try project.write("scenes/main.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Camera","components":{"Transform":{"position":[0,2,6]},"Camera":{}}},
        \\ {"id":1,"name":"Player","components":{"Transform":{},"Script":{"path":"scripts/names.lua"}}}]}
    );
    const screen = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene":1,"entities":[{{"id":0,"name":"Ask","components":{{"Screen":{{}}}}}},
        \\ {{"id":1,"name":"Name","parent":0,"components":{{"TextField":{s}}}}}]}}
    , .{field});
    defer allocator.free(screen);
    try project.write("ui/ask.json", screen);
}

test "what is typed on the page goes into the game's field, into the recording, and comes back in the replay" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try addNameScreen(&project, "{\"size\":[400,60]}");
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().showScreen(.{ .name = "ask" });
    try host.startRecording();
    _ = host.frame(frame_ms);
    host.pointerAt(960, 540, 1);
    _ = host.frame(frame_ms);
    host.pointerAt(960, 540, 0);
    _ = host.frame(frame_ms);
    // Before the frame it is one text; the key beside it is no second letter.
    host.typeText("Zo\u{eb}");
    host.key(keyIndex("E"), true);
    _ = host.frame(frame_ms);
    host.key(keyIndex("E"), false);
    _ = host.frame(frame_ms);
    const view = &host.session.screens.find("ask").?.view;
    try std.testing.expectEqualStrings("Zo\u{eb}", view.fields.get(view.typing).?.edit.getText());
    try std.testing.expectEqual(@as(f32, 4), playerX(&host));
    // The page copies what is chosen; nothing here writes a clipboard of its own.
    try std.testing.expectEqualStrings("", host.chosenText());
    host.key(keyIndex("Left Ctrl"), true);
    host.key(keyIndex("A"), true);
    _ = host.frame(frame_ms);
    host.key(keyIndex("A"), false);
    host.key(keyIndex("Left Ctrl"), false);
    _ = host.frame(frame_ms);
    try std.testing.expectEqualStrings("Zo\u{eb}", host.chosenText());

    const text = host.recordingText();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"text\",\"name\":\"Zo\u{eb}\"") != null);
    try project.write("typed.replay", text);
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    const replayed = try session.ops().replay(allocator, .{ .path = "typed.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    try std.testing.expect(replayed.reproduced());
}

/// A button in what a page reports of a pad.
fn bitOf(name: []const u8) u32 {
    for (pads.standard_buttons, 0..) |known, index| {
        if (std.mem.eql(u8, known orelse continue, name)) return @as(u32, 1) << @intCast(index);
    }
    unreachable;
}

test "what a pad typed with the keyboard on the screen comes back in the replay of its presses" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try addNameScreen(&project, "{\"size\":[400,60]}");
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().showScreen(.{ .name = "ask" });
    try host.startRecording();
    _ = host.frame(frame_ms);
    // The first press only brings the keyboard: the form was typed in with the real one.
    for ([_][]const u8{ "dpdown", "south", "dpright", "south", "north", "south" }) |button| {
        for (0..3) |_| {
            host.gamepad(0, .{ .buttons = bitOf(button) });
            _ = host.frame(frame_ms);
        }
        for (0..3) |_| {
            host.gamepad(0, .{});
            _ = host.frame(frame_ms);
        }
    }
    const view = &host.session.screens.find("ask").?.view;
    try std.testing.expectEqualStrings("qw w", view.fields.get(view.typing).?.edit.getText());
    try std.testing.expectEqual(@as(f32, 4), playerX(&host));

    try project.write("pad.replay", host.recordingText());
    try std.testing.expect(std.mem.indexOf(u8, host.recordingText(), "\"kind\":\"text\"") == null);
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    const replayed = try session.ops().replay(allocator, .{ .path = "pad.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    try std.testing.expect(replayed.reproduced());
}

test "a password is typed on the page like any text, and none of it is there to copy" {
    var project = try TempProject.create("empty");
    defer project.deinit();
    try addNameScreen(&project, "{\"size\":[400,60],\"password\":true}");
    var host = try Host.start(allocator, .{ .project_dir = project.root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().showScreen(.{ .name = "ask" });
    _ = host.frame(frame_ms);
    host.pointerAt(960, 540, 1);
    _ = host.frame(frame_ms);
    host.pointerAt(960, 540, 0);
    host.typeText("open sesame");
    _ = host.frame(frame_ms);
    host.key(keyIndex("Left Ctrl"), true);
    host.key(keyIndex("A"), true);
    _ = host.frame(frame_ms);
    const view = &host.session.screens.find("ask").?.view;
    try std.testing.expectEqualStrings("open sesame", view.fields.get(view.typing).?.edit.chosenText());
    try std.testing.expectEqualStrings("", host.chosenText());
}

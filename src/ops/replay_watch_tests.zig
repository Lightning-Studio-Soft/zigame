//! **Watch**: a recording played in a live session runs the frames that were
//! recorded, keeps its hands off the player's progress, stands still on its
//! last frame and leaves the session as it found it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const color_vision = @import("../runtime/color_vision.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const haptics = @import("../runtime/haptics.zig");
const player_ops = @import("player_ops.zig");
const read_aloud_ops = @import("read_aloud_ops.zig");
const replay_watch = @import("replay_watch.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const harness = @import("../harness/harness.zig");
const ui = @import("../ui/mod.zig");
const voice_mod = @import("../runtime/voice.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const mover =
    \\function on_update(self, dt)
    \\  if zigame.input.down("d") then
    \\    local x, y, z = self:position()
    \\    self:set_position(x + 3 * dt, y, z)
    \\  end
    \\end
;

const recorded_path = "replays/run.replay";

const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// The zigame the next recording says it is from.
    recorded_on: []const u8 = "",
    /// The state the recorded run ended in, and its last frame.
    ended: u64 = 0,
    last_frame: u64 = 0,

    fn open() !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Watch", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.project.writeFile("scripts/mover.lua", mover);
        _ = try session.ops().spawn(.{ .name = "Mover", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/mover.lua\"}}" });
        try session.ops().saveScene("scenes/main.json");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn close(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn x(self: *Game) f32 {
        const entity = self.session.findEntityByName("Mover") orelse return std.math.nan(f32);
        const transform = self.session.world.getComponent(entity, @import("../components/mod.zig").Transform) orelse return std.math.nan(f32);
        return transform.position[0];
    }

    /// Play `frames` frames with "d" held between two of them, and write them
    /// down as the Record button does: the closing digest is the last frame.
    fn record(self: *Game, frames: u64) !void {
        const session = self.session;
        const scene = session.scene_path.?;
        var recording = try harness.Replay.init(allocator, .{
            .scene = scene,
            .step = Session.fixed_dt,
            .engine = self.recorded_on,
            .project_hash = harness.replay.hashProject(io, session.project.root, scene),
        });
        defer recording.deinit();
        try session.ops().setPlayState(.playing);
        player_ops.noteSettings(session, &recording);
        while (session.frame < frames) {
            if (session.frame == 5) try self.press(&recording, .hold);
            if (session.frame == 35) try self.press(&recording, .release);
            session.tick(Session.fixed_dt);
        }
        self.ended = session.stateDigest();
        self.last_frame = frames;
        try recording.addDigest(frames, self.ended);
        try session.ops().setPlayState(.stopped);
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try session.project.writeFile(recorded_path, text);
    }

    fn press(self: *Game, recording: *harness.Replay, phase: @FieldType(harness.input.Request, "phase")) !void {
        const request: harness.input.Request = .{ .kind = .key, .name = "d", .phase = phase };
        try recording.addInput(self.session.frame, request);
        try self.session.submitInjection(request);
    }
};

test "watching a recording plays the frames that were recorded, then stands still" {
    var game = try Game.open();
    defer game.close();
    try game.record(60);
    const start_x = game.x();
    try replay_watch.start(game.session, recorded_path);
    try expectEqual(api.PlayState.playing, game.session.play_state);
    try expect(!game.session.watching.?.project_changed);
    while (game.session.frame < game.last_frame) game.session.tick(Session.fixed_dt);
    try expect(game.x() > start_x + 1);
    try expectEqual(game.ended, game.session.stateDigest());
    try expect(!game.session.watching.?.over);

    // One frame past the last row, as the editor would go on stepping.
    for (0..30) |_| game.session.tick(Session.fixed_dt);
    try expect(game.session.watching.?.over);
    try expectEqual(game.last_frame + 1, game.session.frame);

    try game.session.ops().setPlayState(.stopped);
    try expect(game.session.watching == null);
    try expectEqual(start_x, game.x());
}

test "watching leaves the player's progress and the session's own switches as they were" {
    var game = try Game.open();
    defer game.close();
    try game.record(20);
    game.session.interactive_play = true;
    game.session.local_people = true;
    const progress = gameflow_ops.progressOf(game.session);
    try expect(!game.session.gameflow.scratch);
    const before = progress.records().len;
    try replay_watch.start(game.session, recorded_path);
    try expect(game.session.gameflow.scratch);
    try expect(!game.session.interactive_play);
    try expect(!game.session.local_people);
    game.session.tick(Session.fixed_dt);
    try game.session.ops().setPlayState(.stopped);
    try expect(!game.session.gameflow.scratch);
    try expect(game.session.interactive_play);
    try expect(game.session.local_people);
    try expectEqual(before, gameflow_ops.progressOf(game.session).records().len);
}

test "a scene opened while watching ends it, and a recording of another scene opens that one" {
    var game = try Game.open();
    defer game.close();
    try game.record(20);
    try game.session.ops().saveScene("scenes/other.json");
    try game.session.ops().loadScene("scenes/other.json");
    try replay_watch.start(game.session, recorded_path);
    try std.testing.expectEqualStrings("scenes/main.json", game.session.scene_path.?);
    game.session.tick(Session.fixed_dt);
    try game.session.ops().loadScene("scenes/other.json");
    game.session.tick(Session.fixed_dt);
    try expect(game.session.watching == null);
    try expect(!game.session.gameflow.scratch);

    // The same when Play follows the scene at once, with no frame between them
    // to notice: that run is nobody's recording.
    try replay_watch.start(game.session, recorded_path);
    game.session.tick(Session.fixed_dt);
    try game.session.ops().loadScene("scenes/other.json");
    try game.session.ops().setPlayState(.playing);
    try expect(game.session.watching == null);
    try expect(!game.session.replayed_actions);
    try expect(!game.session.controllers.recorded);
    try expect(!game.session.gameflow.scratch);
    try game.session.ops().setPlayState(.stopped);
}

test "watching knows which zigame recorded it, when that is another one" {
    var game = try Game.open();
    defer game.close();
    for ([_][2][]const u8{ .{ "", "" }, .{ game.session.engine_versions_host.ours, "" }, .{ "1.0.0", "1.0.0" } }) |case| {
        game.recorded_on = case[0];
        try game.record(20);
        try replay_watch.start(game.session, recorded_path);
        try std.testing.expectEqualStrings(case[1], game.session.watching.?.recorded_on);
        try game.session.ops().setPlayState(.stopped);
    }
}

test "watching says when the project is not as it was, and refuses what is not a recording" {
    var game = try Game.open();
    defer game.close();
    try game.record(20);
    _ = try game.session.ops().spawn(.{ .name = "New since", .components_json = "{\"Transform\":{}}" });
    try game.session.ops().saveScene("scenes/main.json");
    try replay_watch.start(game.session, recorded_path);
    try expect(game.session.watching.?.project_changed);
    try game.session.ops().setPlayState(.stopped);

    try std.testing.expectError(error.NotFound, replay_watch.start(game.session, "replays/none.replay"));
    try std.testing.expectError(error.InvalidJson, replay_watch.start(game.session, "project.json"));
    try std.testing.expectError(error.IoFailed, replay_watch.start(game.session, "../outside.replay"));
    try expect(game.session.watching == null);
    try expectEqual(api.PlayState.stopped, game.session.play_state);
}

fn change(session: *Session, request: api.PlayerSettingsRequest) !void {
    const settings = try session.ops().playerSettings(allocator, request);
    settings.deinit();
}

/// Whether a line somebody says now is drawn for whoever looks.
fn isSubtitled(session: *Session) !bool {
    subtitle_ops.say(session, .{ .text = "Over here!" });
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try subtitle_ops.appendNodes(session, 1280, 720, &nodes);
    return nodes.items.len != 0;
}

/// How many controllers here a rumble of the game reaches.
fn shaken(session: *Session) !u8 {
    return (try session.ops().rumble(.{ .low = 1, .high = 1, .seconds = 0.1 })).delivered;
}

test "whoever watches a recording has their own colours, shaking, flashing, rumble, subtitles and voice, in the game that was played" {
    var game = try Game.open();
    defer game.close();
    const session = game.session;
    const Viewer = @TypeOf(session.world.viewer);
    var voice: voice_mod.RecordingVoice = .{};
    session.setVoice(voice.voice());
    defer session.setVoice(null);
    var pads: haptics.RecordingDevice = .{ .names = &.{"Pad"} };
    session.setHaptics(pads.device());
    defer session.setHaptics(null);
    session.local_people = true;
    // Somebody played it with larger words, a still picture and controller,
    // their colours moved, no subtitles and the menus read to them.
    try change(session, .{ .option = "text.size", .value = "1.5" });
    try change(session, .{ .option = "shake", .value = "0" });
    try change(session, .{ .option = "pad.rumble", .value = "0" });
    try change(session, .{ .option = "colors", .value = "protan" });
    try change(session, .{ .option = "subtitles", .value = "off" });
    try change(session, .{ .option = "read_aloud", .value = "on" });
    try game.record(20);

    // Somebody who changed nothing watches it. The words are as large as they
    // were: what a click met depends on it.
    try change(session, .{ .reset = .all });
    try replay_watch.start(session, recorded_path);
    session.tick(Session.fixed_dt);
    try expectEqual(Viewer{ .text = 1.5 }, session.world.viewer);
    try expect(player_ops.colorChange(session) == null);
    try expect(try isSubtitled(session));
    try expectEqual(@as(u8, 1), try shaken(session));
    read_aloud_ops.tell(session, "Two minutes left", .now);
    try expectEqual(@as(usize, 0), voice.count);
    try session.ops().setPlayState(.stopped);

    // Somebody whom flashes and a rumble hurt, who sees less green and hears
    // the menus.
    try change(session, .{ .option = "flash", .value = "0" });
    try change(session, .{ .option = "pad.rumble", .value = "0" });
    try change(session, .{ .option = "colors", .value = "deutan" });
    try change(session, .{ .option = "read_aloud", .value = "on" });
    try replay_watch.start(session, recorded_path);
    while (session.frame < game.last_frame) session.tick(Session.fixed_dt);
    try expectEqual(Viewer{ .flash = 0, .text = 1.5 }, session.world.viewer);
    try expectEqual(@as(?color_vision.Matrix, color_vision.correction(.deutan, 1)), player_ops.colorChange(session));
    try expectEqual(@as(u8, 0), try shaken(session));
    read_aloud_ops.tell(session, "Two minutes left", .now);
    try expectEqual(@as(usize, 1), voice.count);
    try expectEqual(game.ended, session.stateDigest());

    // Their own game afterwards is theirs as before.
    try session.ops().setPlayState(.stopped);
    try session.ops().setPlayState(.playing);
    session.tick(Session.fixed_dt);
    try expectEqual(Viewer{ .flash = 0 }, session.world.viewer);
    try expect(player_ops.colorChange(session) != null);

    // A run nobody plays goes by nobody's settings, after a Watch too.
    try session.ops().setPlayState(.stopped);
    session.local_people = false;
    try session.ops().setPlayState(.playing);
    session.tick(Session.fixed_dt);
    try expectEqual(Viewer{}, session.world.viewer);
}

//! **Watch**: a recording played in a live session runs the frames that were
//! recorded, keeps its hands off the player's progress, stands still on its
//! last frame and leaves the session as it found it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const replay_watch = @import("replay_watch.zig");
const harness = @import("../harness/harness.zig");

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
            .project_hash = harness.replay.hashProject(io, session.project.root, scene),
        });
        defer recording.deinit();
        try session.ops().setPlayState(.playing);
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

//! **Somebody changes the controls of the finished example game**, a key and a
//! button that another control already has, and it is their own affair: a run
//! recorded before plays the same after, frame for frame, and the same run
//! played by the changed keys is the same run. (On the page itself, with its
//! question and its *Swap*: the example's own play test, `tests/play.lua`.)
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const harness = @import("../harness/harness.zig");
const components = @import("../components/mod.zig");
const bindings = @import("../ui/bindings.zig");
const rig = @import("action_play_tests.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The keys of a player in level 1.
const Keys = struct { run: []const u8, jump: []const u8 };

const Example = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Example {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "example" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "platformer_game", "Example", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        session.local_people = true;
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Example) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// **Play from the title into level 1**, running to the right with a jump
    /// on the way, by a person at a keyboard who is recorded as `file`: the
    /// digest at the end.
    fn play(self: *Example, keys: Keys, file: []const u8) !u64 {
        const session = self.session;
        const ops = session.ops();
        try ops.setPlayState(.stopped);
        try session.startGame();
        try expectEqual(@as(u64, 0), session.frame);
        var recording = try harness.Replay.init(allocator, .{ .project = "Example", .scene = session.project.defaultScenePath(), .seed = session.seed, .step = Session.fixed_dt, .actions = true });
        defer recording.deinit();
        var screens: [harness.replay.max_initial_screens][]const u8 = @splat("");
        for (session.screens.shown(), 0..) |screen, index| screens[index] = screen.name();
        try recording.setInitialScreens(screens);
        session.recorder = &recording;
        defer session.recorder = null;
        var host: rig.HostKeys = .{ .session = session };
        for (0..170) |frame| {
            host.held.clear();
            if (frame >= 4 and frame < 8) host.held.add("Return");
            if (frame >= 40 and frame < 130) host.held.add(keys.run);
            if (frame >= 70 and frame < 82) host.held.add(keys.jump);
            try host.feed(&recording);
            try recording.addDigest(session.frame, session.stateDigest());
            try ops.step(1);
        }
        const end = session.stateDigest();
        try recording.addDigest(session.frame, end);
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try session.project.writeFile(file, text);
        return end;
    }

    /// Where the player is, and in which level.
    fn at(self: *Example) ![3]f32 {
        try expectEqual(@as(?u8, 0), self.session.gameflow.current);
        const world = &self.session.world;
        const position = world.getComponent(bindings.findByName(world, "Player").?, components.Transform).?.position;
        return .{ position[0], position[1], position[2] };
    }

    /// `file` played by itself: it goes the way it went in every frame. The
    /// digest it ends in, one frame past the last one recorded.
    fn expectSame(self: *Example, file: []const u8) !u64 {
        const again = try self.session.ops().replay(allocator, .{ .path = file });
        defer Session.freeReplayResult(allocator, again);
        if (again.diverged_frame) |frame| std.debug.print("{s} goes its own way at frame {d}\n", .{ file, frame });
        try expectEqual(@as(?u64, null), again.diverged_frame);
        try expectEqual(@as(u32, 0), again.skipped_inputs);
        return again.final_digest;
    }

    fn change(self: *Example, request: api.PlayerSettingsRequest) !api.PlayerSettings {
        return self.session.ops().playerSettings(allocator, request);
    }
};

test "changed controls: the example game's jump gets the key and the button that run, and a run recorded before plays the same after" {
    var example = try Example.init();
    defer example.deinit();
    const before = try example.play(.{ .run = "D", .jump = "Space" }, "replays/before.replay");
    try expect((try example.at())[0] > 3);
    const replayed = try example.expectSame("replays/before.replay");

    // Taken already, and told whose it is: nothing changes until somebody
    // says what is to become of the other.
    for ([_]api.PlayerSettingsRequest{
        .{ .control = "Jump", .input = "D" },
        .{ .control = "Jump", .device = .pad, .input = "dpright" },
    }) |asked| {
        const refused = try example.change(asked);
        defer refused.deinit();
        errdefer std.debug.print("it said \"{s}\"\n", .{refused.refused});
        try expect(std.mem.indexOf(u8, refused.refused, "Right") != null);
        var traded = asked;
        traded.way = .swap;
        const done = try example.change(traded);
        defer done.deinit();
        try expectEqualStrings("", done.refused);
    }

    // The recording knows nothing of it.
    try expectEqual(replayed, try example.expectSame("replays/before.replay"));
    // The changed keys do the same run, and the old ones no longer do.
    try expectEqual(before, try example.play(.{ .run = "Space", .jump = "D" }, "replays/after.replay"));
    try expectEqual(replayed, try example.expectSame("replays/after.replay"));
    try expect(before != try example.play(.{ .run = "D", .jump = "Space" }, "replays/old_keys.replay"));
}

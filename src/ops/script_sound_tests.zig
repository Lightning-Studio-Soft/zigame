//! **A script's sounds are in the event trace** (docs/TESTING.md -> "Event
//! trace", docs/AUDIO.md -> "The Lua surface").
//!
//! The recipe tells the agent to prove "every action makes a sound" with
//! `events` of kind `audio_play` after a playthrough — but until 2026-10-10
//! only the `play_sound` op (the tool, a reaction row) wrote that row, so
//! `zigame.audio.play` in a script was invisible: the Fox Islands dogfood game
//! (docs/GAME_QUALITY.md) played a sound for every gem and its own
//! play test read "each gem plays a sound, got 1". A sound is output a test
//! cannot hear, so — like a rumble — every request is a row on the frame it
//! was asked for, with or without a sound device.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const wav = @import("../audio/wav.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A throwaway top-down project with its default scene loaded and one real
/// clip, `assets/sfx/coin.wav`.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Sounds", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const clip = try wav.blip(allocator, .{}, 0.05, 880, 0.5);
        defer allocator.free(clip);
        try session.project.writeFile("assets/sfx/coin.wav", clip);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// Every `audio_play` row in the trace, oldest first. Caller frees.
    fn sounds(self: *Fixture) ![]api.EventRecord {
        return self.ops().events(allocator, .{ .kind = "audio_play", .max = 200 });
    }

    /// The frame of the first `script_event` row naming `name`.
    fn emittedAt(self: *Fixture, name: []const u8) !u64 {
        const list = try self.ops().events(allocator, .{ .kind = "script_event", .max = 200 });
        defer Session.freeEventRecords(allocator, list);
        for (list) |record| {
            if (std.mem.indexOf(u8, record.detail_json, name) != null) return record.frame;
        }
        return error.NoSuchEvent;
    }
};

test "zigame.audio.play and play_at write an audio_play row about the script's entity on the frame they ran" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/jukebox.lua",
        \\function on_update(self, dt)
        \\  self.state.frames = (self.state.frames or 0) + 1
        \\  if self.state.frames == 10 then
        \\    zigame.emit("gem")
        \\    zigame.audio.play("assets/sfx/coin.wav", { volume = 0.6, pitch = 1.1 })
        \\  end
        \\  if self.state.frames == 12 then
        \\    zigame.audio.play_at("assets/sfx/coin.wav", { 1, 2, 3 }, { bus = "ui" })
        \\  end
        \\end
    );
    _ = try fixture.ops().spawn(.{ .name = "Jukebox", .components_json = "{\"Script\":{\"path\":\"scripts/jukebox.lua\"}}" });

    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(20);

    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);
    const rows = try fixture.sounds();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 2), rows.len);
    try expectEqual(try fixture.emittedAt("gem"), rows[0].frame);
    try expectEqual(rows[0].frame + 2, rows[1].frame);
    try expectEqualStrings("Jukebox", rows[0].entity_name);
    try expectEqualStrings("Jukebox", rows[1].entity_name);
    try expectEqualStrings("{\"clip\":\"assets/sfx/coin.wav\",\"bus\":\"sfx\"}", rows[0].detail_json);
    try expectEqualStrings("{\"clip\":\"assets/sfx/coin.wav\",\"bus\":\"ui\"}", rows[1].detail_json);
}

test "a script's sound whose clip is not there is still a row, and says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/typo.lua",
        \\function on_start(self)
        \\  zigame.audio.play("assets/sfx/coin.wva")
        \\end
    );
    _ = try fixture.ops().spawn(.{ .name = "Typo", .components_json = "{\"Script\":{\"path\":\"scripts/typo.lua\"}}" });
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);

    const rows = try fixture.sounds();
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 1), rows.len);
    // A play test that counts rows must not pass on a sound nobody heard.
    try expectEqualStrings("{\"clip\":\"assets/sfx/coin.wva\",\"bus\":\"sfx\",\"missing\":true}", rows[0].detail_json);
}

test "a play test counts a script's sounds with t.events" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/chime.lua",
        \\function on_update(self, dt)
        \\  self.state.frames = (self.state.frames or 0) + 1
        \\  if self.state.frames % 5 == 0 then zigame.audio.play("assets/sfx/coin.wav") end
        \\end
    );
    _ = try fixture.ops().spawn(.{ .name = "Chime", .components_json = "{\"Script\":{\"path\":\"scripts/chime.lua\"}}" });
    try fixture.ops().saveScene("scenes/main.json");
    // The template's own play tests stay where they are; this one has a
    // folder of its own.
    try fixture.session.project.writeFile("tests_sound/chime.lua",
        \\test("every fifth frame chimes", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(20)
        \\  local chimes = #t.events({ kind = "audio_play" })
        \\  t.expect(chimes >= 3, "three chimes, got " .. chimes)
        \\end)
    );
    const report = try fixture.ops().runTests(allocator, .{ .dir = "tests_sound" });
    defer Session.freeTestRunResult(allocator, report);
    for (report.cases) |case| {
        if (case.outcome != .passed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(usize, 1), report.cases.len);
    try expectEqual(api.TestOutcome.passed, report.cases[0].outcome);
}

test "a Music track starting is an audio_play row, marked as music, once per track" {
    // Run 4 of the dogfood game could not tell whether its music played:
    // "the trace doesn't log music". A track that starts is a row, like a
    // one-shot, on the frame it starts — and a crossfade to another is one more.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const second = try wav.blip(allocator, .{}, 0.05, 440, 0.5);
    defer allocator.free(second);
    try fixture.session.project.writeFile("assets/sfx/boss.wav", second);
    const game = try fixture.ops().spawn(.{ .name = "Jukebox", .components_json = "{\"Music\":{\"track\":\"assets/sfx/coin.wav\",\"fade_in\":0.1}}" });

    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(10);
    try fixture.ops().setComponent(.{ .entity = game, .component = "Music", .fields_json = "{\"track\":\"assets/sfx/boss.wav\"}" });
    try fixture.ops().step(10);

    const rows = try fixture.sounds();
    defer Session.freeEventRecords(allocator, rows);
    var tracks: usize = 0;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row.detail_json, "\"music\":true") == null) continue;
        tracks += 1;
        try expectEqualStrings("Jukebox", row.entity_name);
    }
    try expectEqual(@as(usize, 2), tracks);
    try expect(std.mem.indexOf(u8, rows[0].detail_json, "assets/sfx/coin.wav") != null);
}

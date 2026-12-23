//! Tests for looking at and changing the words of a project's sounds
//! (`ops/subtitle_file_ops.zig`): what a request writes, what it is refused
//! for, and that a running game has the new words at once.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Voices", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        for ([_][]const u8{ "assets/voice/gate.wav", "assets/voice/intro.ogg", "assets/sounds/step.wav" }) |path| {
            try session.project.writeFile(path, "not a real recording");
        }
        try session.project.writeFile("assets/voice/notes.txt", "not a sound");
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn ask(self: *Fixture, request: api.SubtitlesRequest) !api.Subtitles {
        return self.session.ops().subtitles(allocator, request);
    }

    /// A change that is made.
    fn change(self: *Fixture, request: api.SubtitlesRequest) !void {
        const answer = try self.ask(request);
        defer answer.deinit();
        try expectEqualStrings("", answer.refused);
    }

    /// One that is not, with `part` in the reason, and the file as it was.
    fn refused(self: *Fixture, request: api.SubtitlesRequest, part: []const u8) !void {
        const before = try self.file();
        defer allocator.free(before);
        const answer = try self.ask(request);
        defer answer.deinit();
        errdefer std.debug.print("said \"{s}\", not \"{s}\"\n", .{ answer.refused, part });
        try expect(std.mem.indexOf(u8, answer.refused, part) != null);
        const after = try self.file();
        defer allocator.free(after);
        try expectEqualStrings(before, after);
    }

    fn file(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, "subtitles.json", 1 << 16) catch |err| switch (err) {
            error.FileNotFound => allocator.dupe(u8, ""),
            else => err,
        };
    }

    fn expectFile(self: *Fixture, wanted: []const u8) !void {
        const bytes = try self.file();
        defer allocator.free(bytes);
        try expectEqualStrings(wanted, bytes);
    }
};

test "subtitles: a sound gets its words, a longer one its lines, a speaker a name and a colour" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // A project without the file: its sounds, and that none has words.
    {
        const answer = try fixture.ask(.{});
        defer answer.deinit();
        try expectEqual(@as(usize, 0), answer.sounds.len);
        try expectEqual(@as(usize, 3), answer.without.len);
        try expectEqualStrings("assets/sounds/step.wav", answer.without[0]);
        try fixture.expectFile("");
    }

    try fixture.change(.{ .sound = "assets/voice/gate.wav", .text = "The gate is open.", .speaker = "Mira" });
    try fixture.change(.{ .sound = "voice/intro.ogg", .text = "We have one night.", .speaker = "Mira", .at = 0 });
    try fixture.change(.{ .sound = "assets/voice/intro.ogg", .text = "Press {action:jump} when I say so.", .at = 2.4 });
    try fixture.change(.{ .speaker = "Mira", .name = "@mira", .color = "#ffd37a" });
    try fixture.change(.{ .sound = "assets/sounds/later.wav", .text = " [thunder] ", .seconds = 2 });
    try fixture.expectFile(
        \\{
        \\  "sounds": {
        \\    "assets/sounds/later.wav": {
        \\      "text": "[thunder]",
        \\      "seconds": 2
        \\    },
        \\    "assets/voice/gate.wav": {
        \\      "speaker": "Mira",
        \\      "text": "The gate is open."
        \\    },
        \\    "assets/voice/intro.ogg": {
        \\      "speaker": "Mira",
        \\      "lines": [
        \\        {
        \\          "at": 0,
        \\          "text": "We have one night."
        \\        },
        \\        {
        \\          "at": 2.4,
        \\          "text": "Press {action:jump} when I say so."
        \\        }
        \\      ]
        \\    }
        \\  },
        \\  "speakers": {
        \\    "Mira": {
        \\      "name": "@mira",
        \\      "color": "#ffd37a"
        \\    }
        \\  }
        \\}
        \\
    );

    // Who says it, alone, leaves the words as they were; so does how long.
    try fixture.change(.{ .sound = "assets/voice/gate.wav", .speaker = "guard" });
    try fixture.change(.{ .sound = "assets/voice/gate.wav", .seconds = 4 });
    const answer = try fixture.ask(.{});
    defer answer.deinit();
    try expectEqual(@as(usize, 3), answer.sounds.len);
    try expect(answer.sounds[0].missing);
    try expect(!answer.sounds[1].missing);
    try expectEqualStrings("The gate is open.", answer.sounds[1].lines[0].text);
    try expectEqualStrings("guard", answer.sounds[1].lines[0].speaker);
    try expectEqual(@as(f32, 4), answer.sounds[1].lines[0].seconds);
    try expectEqual(@as(usize, 1), answer.speakers.len);
    try expectEqualStrings("#ffd37a", answer.speakers[0].color);
    try expectEqual(@as(usize, 1), answer.without.len);

    try fixture.change(.{ .sound = "assets/voice/intro.ogg", .at = 2.4, .remove = true });
    try fixture.change(.{ .sound = "assets/voice/gate.wav", .remove = true });
    try fixture.change(.{ .sound = "assets/sounds/later.wav", .remove = true });
    try fixture.change(.{ .speaker = "Mira", .remove = true, .place = .top });
    try fixture.expectFile(
        \\{
        \\  "sounds": {
        \\    "assets/voice/intro.ogg": {
        \\      "speaker": "Mira",
        \\      "text": "We have one night."
        \\    }
        \\  },
        \\  "speakers": {},
        \\  "place": "top"
        \\}
        \\
    );
}

test "subtitles: what cannot be done says why, and the file is as it was" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.change(.{ .sound = "assets/voice/gate.wav", .text = "The gate is open.", .speaker = "Mira" });

    try fixture.refused(.{ .text = "Who said that?" }, "which sound");
    try fixture.refused(.{ .sound = "assets/voice/intro.ogg", .speaker = "Mira" }, "say what it says");
    try fixture.refused(.{ .sound = "../secrets.wav", .text = "Out." }, "no file in the project");
    try fixture.refused(.{ .sound = &@as([250]u8, @splat('a')), .text = "Long." }, "no file in the project");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = "  " }, "no words");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = &@as([200]u8, @splat('o')) }, "at most 191");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = "Late.", .at = 9999 }, "0 to 3600");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = "Late.", .at = std.math.nan(f32) }, "0 to 3600");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = "Long.", .seconds = 61 }, "to 60");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = "Mine.", .color = "#ffffff" }, "a speaker's");
    try fixture.refused(.{ .sound = "assets/voice/intro.ogg", .remove = true }, "has no words");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .remove = true, .at = 3 }, "says nothing at 3");
    try fixture.refused(.{ .speaker = "Mira", .color = "yellow" }, "#rrggbb");
    try fixture.refused(.{ .speaker = "Nobody", .remove = true }, "no speaker");
    try fixture.refused(.{ .color = "#ffffff" }, "whose");
    try fixture.refused(.{ .remove = true }, "what to remove");
    try fixture.refused(.{ .speaker = "a name that is far too long to stand over a line of words" }, "up to 47");

    // A file somebody broke is theirs to mend: nothing in it is lost.
    try fixture.session.project.writeFile("subtitles.json", "{ \"sounds\": { \"assets/voice/gate.wav\": \"Open.\", } ");
    try fixture.refused(.{ .sound = "assets/voice/gate.wav", .text = "The gate is open." }, "does not load");
    const answer = try fixture.ask(.{});
    defer answer.deinit();
    try expectEqual(@as(usize, 1), answer.problems.len);
}

test "subtitles: a running game says the new words from the next time the sound is played" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    try fixture.change(.{ .sound = "assets/voice/gate.wav", .text = "The gate is open.", .speaker = "Mira" });
    _ = try session.ops().spawn(.{ .name = "Gate", .components_json = "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/voice/gate.wav\"}}" });
    try session.ops().step(1);
    const answer = try fixture.ask(.{});
    defer answer.deinit();
    try expectEqual(@as(usize, 1), answer.now.len);
    try expectEqualStrings("The gate is open.", answer.now[0].text);
    try expectEqualStrings("Mira", answer.now[0].speaker);
}

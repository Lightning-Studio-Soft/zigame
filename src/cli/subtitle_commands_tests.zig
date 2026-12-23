//! `zigame subtitles <dir> ls|set|rm|speaker|place` on a real project.
const std = @import("std");
const args = @import("args.zig");
const subtitle_commands = @import("subtitle_commands.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops_mod.Session,
    arena: std.heap.ArenaAllocator,
    output: std.Io.Writer.Allocating,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Voices", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.project.writeFile("assets/voice/gate.wav", "not a real recording");
        try session.project.writeFile("assets/step.wav", "not a real recording");
        return .{ .tmp = tmp, .session = session, .arena = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.arena.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// Run `zigame subtitles . <words>`: the exit code, and what it printed.
    fn run(self: *Fixture, words: []const []const u8) !u8 {
        self.output.clearRetainingCapacity();
        const arena = self.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "subtitles", "." }, words });
        return subtitle_commands.run(arena, self.session, try args.parse(argv), &self.output.writer);
    }

    fn said(self: *Fixture, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.output.written(), text) != null) return;
        std.debug.print("no \"{s}\" in:\n{s}\n", .{ text, self.output.written() });
        return error.NotSaid;
    }
};

test "zigame subtitles writes the words of a sound, and ls reads them back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The words are taken as they are, whatever is in them.
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "assets/voice/gate.wav", "at=last: 1 + 1 = 2", "speaker=Mira" }));
    try fixture.said("Mira: at=last: 1 + 1 = 2");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "assets/voice/gate.wav", "And 2 more.", "at=2.5", "seconds=3" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "speaker", "Mira", "#ffd37a", "name=Mira of the Mill" }));
    try fixture.said("#ffd37a Mira of the Mill");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "place", "top" }));

    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try expectEqualStrings(
        \\speakers:
        \\  Mira             #ffd37a Mira of the Mill
        \\1 sound(s) with words, at the top of the window
        \\  assets/voice/gate.wav
        \\      0.0 s  Mira: at=last: 1 + 1 = 2
        \\      2.5 s  Mira: And 2 more.  (3 s)
        \\without words:
        \\  assets/step.wav
        \\
    , fixture.output.written());

    try expectEqual(@as(u8, 0), try fixture.run(&.{ "ls", "--json" }));
    try fixture.said("\"sound\":\"assets/voice/gate.wav\",\"missing\":false");
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rm", "assets/voice/gate.wav", "at=2.5" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rm", "speaker=Mira" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "rm", "assets/voice/gate.wav" }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{"ls"}));
    try fixture.said("0 sound(s) with words");

    // What is printed is the sound that was named, and none that only ends the same.
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "assets/a_gate.wav", "Not this one." }));
    try expectEqual(@as(u8, 0), try fixture.run(&.{ "set", "gate.wav", "This one." }));
    try expectEqualStrings(
        \\  assets/gate.wav (no such file yet)
        \\      0.0 s  This one.
        \\kept in subtitles.json
        \\
    , fixture.output.written());
}

test "zigame subtitles says what a line that cannot be done needs" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(@as(u8, 1), try fixture.run(&.{ "rm", "assets/voice/gate.wav" }));
    try fixture.said("has no words");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "set", "assets/voice/gate.wav", "Now.", "at=soon" }));
    try fixture.said("at= is a number of seconds");
    try expectEqual(@as(u8, 2), try fixture.run(&.{ "place", "left" }));
    try fixture.said("bottom or top");
    try std.testing.expectError(error.UnknownSubtitlesAction, args.parse(&.{ "subtitles", ".", "sing" }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{ "subtitles", ".", "set", "assets/voice/gate.wav" }));
}

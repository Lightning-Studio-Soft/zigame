//! The system's voice with a program of the test's own in its place
//! (`system_voice.zig`): what it is started with, that one runs at a time, and
//! what cuts it short. Nothing here speaks, and the system's own programs are
//! never started.
const std = @import("std");
const builtin = @import("builtin");
const action_play_tests = @import("../ops/action_play_tests.zig");
const player_ops = @import("../ops/player_ops.zig");
const system_voice = @import("system_voice.zig");
const voice_mod = @import("../runtime/voice.zig");

const Program = system_voice.Program;
const Sapi = system_voice.Sapi;
const Spoken = system_voice.Spoken;
const Waiting = system_voice.Waiting;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Writes down what it was told, and is at it until it is ended when a line
/// says "long".
const stand_in =
    \\#!/bin/sh
    \\for word in "$@"; do printf '<%s>' "$word"; done >> "${0%/*}/said"
    \\echo >> "${0%/*}/said"
    \\case "$*" in *[Ll]ong*) exec sleep 30 ;; esac
    \\
;

const stand_ins = [_]Program{
    .{ .name = "no-such-voice" },
    .{ .name = "stand-in", .arguments = &.{ "--wait", "--as", "me" }, .quiet = &.{"--hush"} },
};

const Rig = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    spoken: Spoken,

    fn init() !Rig {
        // Programs of a test are shell scripts; the rest is the same there.
        if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "stand-in", .data = stand_in, .flags = .{ .permissions = .executable_file } });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try allocator.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
        return .{ .tmp = tmp, .root = root, .spoken = .{ .allocator = allocator, .io = io, .known = &stand_ins, .path_value = root } };
    }

    fn deinit(self: *Rig) void {
        self.spoken.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A frame at a time until `lines` were said, or it takes too long.
    fn expectSaid(self: *Rig, lines: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        var said: []const u8 = "";
        for (0..1000) |_| {
            self.spoken.pump();
            said = self.tmp.dir.readFile(io, "said", &buffer) catch "";
            if (said.len >= lines.len) break;
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        try expectEqualStrings(lines, said);
    }

    fn untilDone(self: *Rig) !void {
        for (0..1000) |_| {
            if (!self.spoken.isSpeaking()) return;
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return error.TestUnexpectedResult;
    }
};

test "system voice: the words are one argument behind the options, whatever is in them" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.spoken.say("--cancel \"all\"; $(rm x) `y` & 80 %", .now);
    try rig.expectSaid("<--wait><--as><me>< --cancel \"all\"; $(rm x) `y` & 80 %>\n");
    try rig.untilDone();
}

test "system voice: what comes after waits for its turn, what comes now does not, and the oldest give way" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.spoken.say("one", .after);
    rig.spoken.say("two", .after);
    rig.spoken.say("three", .after);
    try rig.expectSaid("<--wait><--as><me>< one>\n<--wait><--as><me>< two>\n<--wait><--as><me>< three>\n");

    // One that takes long, and more behind it than anyone wants to hear.
    rig.spoken.say("a long one", .now);
    try expect(rig.spoken.isSpeaking());
    var line: [16]u8 = undefined;
    for (0..Waiting.most + 3) |number| rig.spoken.say(try std.fmt.bufPrint(&line, "late {d}", .{number}), .after);
    try expectEqual(@as(usize, Waiting.most), rig.spoken.waiting.count);
    try expectEqualStrings("late 3", rig.spoken.waiting.lines[0].slice());
    rig.spoken.pump();
    try expectEqual(@as(usize, Waiting.most), rig.spoken.waiting.count);
    // The focus moved on: neither the rest of it nor what waited is said.
    rig.spoken.say("four", .now);
    try expectEqual(@as(usize, 0), rig.spoken.waiting.count);
    try rig.untilDone();
}

test "system voice: being quiet ends the program, and tells the service behind it" {
    var rig = try Rig.init();
    defer rig.deinit();
    // Nothing was said, so there is nothing to be told.
    rig.spoken.stop();
    try expect(rig.spoken.child == null);
    rig.spoken.say("a long one", .now);
    try rig.expectSaid("<--wait><--as><me>< a long one>\n");
    rig.spoken.say("later", .after);
    rig.spoken.stop();
    try rig.expectSaid("<--wait><--as><me>< a long one>\n<--hush>\n");
    try rig.untilDone();
    rig.spoken.pump();
    try expect(!rig.spoken.isSpeaking());
}

/// What Windows gives for a voice, with nothing behind it: it writes down what
/// it is told, and is at it until the test says that it is done.
const Stand = struct {
    voice: Sapi.Voice = .{ .table = &table },
    told: std.Io.Writer.Allocating = .init(allocator),
    /// Told, and not said yet.
    lines: usize = 0,
    /// Told one, ever: before that it is neither at one nor done.
    began: bool = false,

    const nothing: u8 = 0;
    const table: Sapi.Voice.Table = .{
        .query_interface = &nothing,
        .add_ref = &nothing,
        .release = release,
        .others = @splat(&nothing),
        .speak = speak,
        .speak_stream = &nothing,
        .get_status = getStatus,
    };

    fn from(voice: *Sapi.Voice) *Stand {
        return @alignCast(@fieldParentPtr("voice", voice));
    }

    fn release(_: *Sapi.Voice) callconv(Sapi.calls) u32 {
        return 0;
    }

    fn speak(voice: *Sapi.Voice, words: ?[*:0]const u16, flags: u32, _: ?*u32) callconv(Sapi.calls) i32 {
        const self = from(voice);
        // SPF_PURGEBEFORESPEAK: what it was told before is not said.
        if (flags & 2 != 0) self.lines = 0;
        self.told.writer.writeAll(if (flags & 2 != 0) "!" else "+") catch return -1;
        if (words) |some| {
            self.lines += 1;
            self.began = true;
            self.told.writer.print("{f}", .{std.unicode.fmtUtf16Le(std.mem.span(some))}) catch return -1;
        }
        self.told.writer.writeByte('\n') catch return -1;
        return 0;
    }

    fn getStatus(voice: *Sapi.Voice, status: *Sapi.Status, _: ?*?[*:0]u16) callconv(Sapi.calls) i32 {
        const self = from(voice);
        status.* = .{ .state = if (self.lines > 0) Sapi.Status.speaking else if (self.began) Sapi.Status.done else 0 };
        return 0;
    }

    fn expectTold(self: *Stand, lines: []const u8) !void {
        try expectEqualStrings(lines, self.told.written());
        self.told.clearRetainingCapacity();
    }
};

test "system voice: Windows is told a line when it is done with the one before, and the oldest give way" {
    var stand: Stand = .{};
    defer stand.told.deinit();
    var voice: Sapi = .{ .voice = &stand.voice, .looked = true };
    defer voice.deinit();
    voice.say("a long one", .now);
    var line: [16]u8 = undefined;
    for (0..Waiting.most + 3) |number| voice.say(try std.fmt.bufPrint(&line, "late {d}", .{number}), .after);
    voice.pump();
    try stand.expectTold("!a long one\n");
    for (0..Waiting.most + 3) |_| {
        stand.lines = 0;
        voice.pump();
    }
    try stand.expectTold("+late 3\n+late 4\n+late 5\n+late 6\n");

    // The focus moved on: neither the rest of it nor what waited is said.
    voice.say("one", .after);
    voice.say("two", .after);
    voice.say("three", .now);
    stand.lines = 0;
    voice.pump();
    try stand.expectTold("+one\n!three\n");
    // Nor when it is to be quiet.
    voice.say("four", .now);
    voice.say("five", .after);
    voice.stop();
    voice.pump();
    try stand.expectTold("!four\n!\n");
}

test "system voice: the very first line on Windows waits for none before it" {
    var stand: Stand = .{};
    defer stand.told.deinit();
    var voice: Sapi = .{ .voice = &stand.voice, .looked = true };
    defer voice.deinit();
    voice.say("hello", .after);
    try stand.expectTold("+hello\n");
}

test "system voice: a page of a running game is heard, and closing the game is quiet" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var rig = try Rig.init();
    defer rig.deinit();
    var game = try action_play_tests.Game.init(
        \\{ "long jump": { "keys": ["Space"] } }
    );
    defer game.deinit();
    const session = game.session;
    // As the window does (`standalone.zig`).
    var voice = system_voice.SystemVoice.init(allocator, io);
    defer voice.deinit();
    voice.speaker.known = &stand_ins;
    voice.speaker.path_value = rig.root;
    session.setVoice(voice.voice());
    session.local_people = true;
    try session.ops().setPlayState(.stopped);
    try session.ops().setPlayState(.playing);
    player_ops.setOption(session, 1, .read_aloud, 1);
    try session.ops().showScreen(.{ .name = "controls" });
    try session.ops().step(3);
    try rig.expectSaid("<--wait><--as><me>< Controls. Keyboard. Long jump. Space. Enter change, Delete clear, Page Up Page Down other pages>\n");
    try expect(voice.speaker.isSpeaking());
    session.setVoice(null);
    try rig.expectSaid("<--wait><--as><me>< Controls. Keyboard. Long jump. Space. Enter change, Delete clear, Page Up Page Down other pages>\n<--hush>\n");
}

test "system voice: a machine without one is asked once, and says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.spoken.path_value = "/no/such/folder";
    rig.spoken.say("hello", .now);
    try expect(rig.spoken.looked and rig.spoken.program == null);
    rig.spoken.path_value = rig.root;
    rig.spoken.say("hello", .now);
    try expect(rig.spoken.child == null);
}

test "system voice: every line fits, and nothing is looked for before there is one" {
    var voice = system_voice.SystemVoice.init(allocator, io);
    defer voice.deinit();
    // The two that say nothing.
    voice.voice().say("", .now);
    voice.voice().stop();
    voice.voice().pump();
    try expect(!voice.speaker.looked);
    if (comptime builtin.os.tag == .windows) return;
    for (system_voice.programs) |program| try expect(program.arguments.len <= 10);
    var rig = try Rig.init();
    defer rig.deinit();
    rig.spoken.say(&@as([voice_mod.max_words]u8, @splat('w')), .now);
    try rig.expectSaid("<--wait><--as><me>< " ++ @as([voice_mod.max_words]u8, @splat('w')) ++ ">\n");
}

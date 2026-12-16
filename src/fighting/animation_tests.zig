const std = @import("std");
const frame_data = @import("frame_data.zig");
const match = @import("match.zig");
const animation = @import("animation.zig");

const rei_json = @embedFile("fixtures/rei.moves.json");

fn parse(arena: std.mem.Allocator, text: []const u8) !frame_data.Moveset {
    var diagnostic: frame_data.Diagnostic = .{};
    return frame_data.parse(arena, text, &diagnostic) catch |err| {
        std.debug.print("{s}: {s}\n", .{ diagnostic.pathText(), diagnostic.messageText() });
        return err;
    };
}

fn expectRefusal(text: []const u8, path: []const u8, message_part: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: frame_data.Diagnostic = .{};
    try std.testing.expectError(error.InvalidMoveset, frame_data.parse(arena_state.allocator(), text, &diagnostic));
    std.testing.expectEqualStrings(path, diagnostic.pathText()) catch |err| {
        std.debug.print("message: {s}\n", .{diagnostic.messageText()});
        return err;
    };
    if (std.mem.indexOf(u8, diagnostic.messageText(), message_part) == null) {
        std.debug.print("message: {s}\n", .{diagnostic.messageText()});
        return error.TestUnexpectedResult;
    }
}

/// A fighter in the middle of `move_name`'s frame `frame`.
fn attacking(set: *const frame_data.Moveset, move_name: []const u8, frame: u16) match.State {
    return .{ .action = .attack, .move = set.find(move_name).?, .frame = frame };
}

test "a moveset without an animation object plays each state's own clip, a move its name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parse(arena_state.allocator(), rei_json);
    try std.testing.expectEqual(@as(u8, 1), rei.animation.step);
    try std.testing.expectEqualStrings("idle", animation.poseFor(.{ .action = .idle }, &rei).clip);
    try std.testing.expectEqualStrings("walk_back", animation.poseFor(.{ .action = .walk_back }, &rei).clip);
    try std.testing.expectEqualStrings("blockstun", animation.poseFor(.{ .action = .blockstun }, &rei).clip);
    // The three fallbacks.
    try std.testing.expectEqualStrings("crouch", animation.poseFor(.{ .action = .landing }, &rei).clip);
    try std.testing.expectEqualStrings("hitstun", animation.poseFor(.{ .action = .thrown }, &rei).clip);
    try std.testing.expectEqualStrings("knockdown", animation.poseFor(.{ .action = .ko }, &rei).clip);
    try std.testing.expectEqualStrings("Dash Strike", animation.poseFor(attacking(&rei, "Dash Strike", 3), &rei).clip);
}

test "a jab's clip time is its frame over 60 on every frame of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parse(arena_state.allocator(), rei_json);
    const jab = rei.moves[rei.find("5L").?];
    var frame: u16 = 1;
    while (frame <= jab.total) : (frame += 1) {
        const pose = animation.poseFor(attacking(&rei, "5L", frame), &rei);
        try std.testing.expectEqualStrings("5L", pose.clip);
        try std.testing.expectEqual(frame, pose.frame);
        try std.testing.expect(!pose.loop);
        try std.testing.expectEqual(@as(f32, @floatFromInt(frame)) / 60.0, pose.seconds());
    }
    // The first active frame is clip frame 5: the pose the artist keyed there.
    try std.testing.expectEqual(jab.startup(), animation.poseFor(attacking(&rei, "5L", jab.startup()), &rei).frame);
}

test "on twos a pose holds two frames, counted from the state's first frame" {
    const on_twos = [_]u16{ 0, 1, 1, 3, 3, 5, 5, 7 };
    for (on_twos, 0..) |expected, frame| try std.testing.expectEqual(expected, animation.stepped(@intCast(frame), 2));
    const on_threes = [_]u16{ 0, 1, 1, 1, 4, 4, 4, 7 };
    for (on_threes, 0..) |expected, frame| try std.testing.expectEqual(expected, animation.stepped(@intCast(frame), 3));
    for (0..20) |frame| try std.testing.expectEqual(@as(u16, @intCast(frame)), animation.stepped(@intCast(frame), 1));
}

const animated_json =
    \\{ "name": "Kai",
    \\  "animation": { "step": 2, "idle": "guard", "walk_forward": "walk", "walk_back": "walk_back",
    \\                 "crouch": "duck", "hitstun": "reel", "knockdown": "fall",
    \\                 "ko": { "clip": "fall", "hold": 20 } },
    \\  "moves": [
    \\    { "name": "5L", "command": "L", "frames": 16, "clip": "jab" },
    \\    { "name": "5H", "command": "H", "frames": 34, "step": 3 }
    \\  ] }
;

test "the animation object names the clips, and the fallbacks follow what they fall back to" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const kai = try parse(arena_state.allocator(), animated_json);
    try std.testing.expectEqual(@as(u8, 2), kai.animation.step);
    try std.testing.expectEqualStrings("guard", animation.poseFor(.{ .action = .idle, .frame = 9 }, &kai).clip);
    try std.testing.expect(animation.poseFor(.{ .action = .idle }, &kai).loop);
    try std.testing.expect(animation.poseFor(.{ .action = .walk_forward }, &kai).loop);
    try std.testing.expect(!animation.poseFor(.{ .action = .crouch }, &kai).loop);
    // landing follows the crouch it falls back to, thrown the hitstun.
    try std.testing.expectEqualStrings("duck", animation.poseFor(.{ .action = .landing }, &kai).clip);
    try std.testing.expectEqualStrings("reel", animation.poseFor(.{ .action = .thrown }, &kai).clip);
    // A state it leaves out plays its own name.
    try std.testing.expectEqualStrings("jump", animation.poseFor(.{ .action = .jump }, &kai).clip);
    try std.testing.expectEqualStrings("blockstun", animation.poseFor(.{ .action = .blockstun }, &kai).clip);
}

test "a move's own clip and step win over the moveset's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const kai = try parse(arena_state.allocator(), animated_json);
    // 5L plays "jab" on the moveset's twos.
    const jab = animation.poseFor(attacking(&kai, "5L", 6), &kai);
    try std.testing.expectEqualStrings("jab", jab.clip);
    try std.testing.expectEqual(@as(u16, 5), jab.frame);
    // 5H plays its name on its own threes.
    const heavy = animation.poseFor(attacking(&kai, "5H", 6), &kai);
    try std.testing.expectEqualStrings("5H", heavy.clip);
    try std.testing.expectEqual(@as(u16, 4), heavy.frame);
    // The idle on twos.
    try std.testing.expectEqual(@as(u16, 9), animation.poseFor(.{ .action = .idle, .frame = 10 }, &kai).frame);
}

test "a hold stops the clip on its frame: a KO lies on the knockdown's pose" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const kai = try parse(arena_state.allocator(), animated_json);
    const early = animation.poseFor(.{ .action = .ko, .frame = 7 }, &kai);
    try std.testing.expectEqualStrings("fall", early.clip);
    try std.testing.expectEqual(@as(u16, 7), early.frame);
    // On twos frame 20 still shows 19; from 21 on it holds on 20.
    try std.testing.expectEqual(@as(u16, 19), animation.poseFor(.{ .action = .ko, .frame = 20 }, &kai).frame);
    for ([_]u16{ 21, 22, 90, 4000 }) |frame| {
        const late = animation.poseFor(.{ .action = .ko, .frame = frame }, &kai);
        try std.testing.expectEqual(@as(u16, 20), late.frame);
        try std.testing.expect(!late.loop);
    }
    // The knockdown itself plays on to its end.
    try std.testing.expectEqual(@as(u16, 39), animation.poseFor(.{ .action = .knockdown, .frame = 40 }, &kai).frame);
}

test "an animation object is checked with its place named" {
    try expectRefusal(
        \\{ "animation": { "step": 0 }, "moves": [] }
    , "animation.step", "1 to 12");
    try expectRefusal(
        \\{ "animation": { "dash": "run" }, "moves": [] }
    , "animation", "\"dash\" is not a state");
    try expectRefusal(
        \\{ "animation": { "ko": { "hold": 3 } }, "moves": [] }
    , "animation.ko", "needs \"clip\"");
    try expectRefusal(
        \\{ "animation": { "idle": 4 }, "moves": [] }
    , "animation.idle", "a clip is an animation's name");
    try expectRefusal(
        \\{ "moves": [{ "name": "5L", "command": "L", "frames": 16, "clip": "" }] }
    , "moves[0].clip", "1 to 63 bytes");
    try expectRefusal(
        \\{ "moves": [{ "name": "5L", "command": "L", "frames": 16, "step": 13 }] }
    , "moves[0].step", "1 to 12");
}

test "a hit's impact frames are read from the file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const set = try parse(arena_state.allocator(),
        \\{ "moves": [{ "name": "Super", "command": "236S", "frames": 40, "level": "super",
        \\  "boxes": [{ "frames": [5, 8], "kind": "hit", "box": [0, 0, 1, 1] }],
        \\  "hit": { "damage": 100, "impact_frames": 4 } }] }
    );
    try std.testing.expectEqual(@as(u8, 4), set.moves[0].hit.impact_frames);
    const rei = try parse(arena_state.allocator(), rei_json);
    try std.testing.expectEqual(@as(u8, 0), rei.moves[0].hit.impact_frames);
}

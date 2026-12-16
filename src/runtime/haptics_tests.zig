//! Rumble, the pure half: the request's rules, the reaction row's value text,
//! the trace row's detail, and who a request reaches.
const std = @import("std");
const haptics = @import("haptics.zig");
const local_players = @import("local_players.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A one-player game: every controller is player 1.
const everyone_one = local_players.Controllers{};

test "a request in range has no problem, and every edge that is out says which" {
    try expectEqual(@as(?haptics.Rumble.Problem, null), (haptics.Rumble{}).problem());
    try expectEqual(@as(?haptics.Rumble.Problem, null), (haptics.Rumble{ .low = 0, .high = 1, .seconds = 10, .pad = 8 }).problem());
    try expectEqual(haptics.Rumble.Problem.low_out_of_range, (haptics.Rumble{ .low = 1.01 }).problem().?);
    try expectEqual(haptics.Rumble.Problem.low_out_of_range, (haptics.Rumble{ .low = -0.1 }).problem().?);
    try expectEqual(haptics.Rumble.Problem.high_out_of_range, (haptics.Rumble{ .high = std.math.nan(f32) }).problem().?);
    try expectEqual(haptics.Rumble.Problem.seconds_out_of_range, (haptics.Rumble{ .seconds = 10.5 }).problem().?);
    try expectEqual(haptics.Rumble.Problem.seconds_out_of_range, (haptics.Rumble{ .seconds = std.math.inf(f32) }).problem().?);
    try expectEqual(haptics.Rumble.Problem.pad_out_of_range, (haptics.Rumble{ .pad = 0 }).problem().?);
    try expectEqual(haptics.Rumble.Problem.pad_out_of_range, (haptics.Rumble{ .pad = 9 }).problem().?);
}

test "a strength becomes SDL's motor level, and zero anything is a stop" {
    try expectEqual(@as(u16, 0), haptics.level(0));
    try expectEqual(@as(u16, 65535), haptics.level(1));
    try expectEqual(@as(u16, 32768), haptics.level(0.5));
    try expectEqual(@as(u16, 65535), haptics.level(3));
    try expectEqual(@as(u16, 0), haptics.level(-1));

    const motors = (haptics.Rumble{ .low = 1, .high = 0.25, .seconds = 0.3 }).motors();
    try expectEqual(@as(u16, 65535), motors.low);
    try expectEqual(@as(u16, 16384), motors.high);
    try expectEqual(@as(u32, 300), motors.duration_ms);

    // A zero duration or two silent motors is a STOP: all three numbers zero,
    // which is how SDL is told to end a rumble.
    try expect((haptics.Rumble{ .seconds = 0 }).isStop());
    try expect((haptics.Rumble{ .low = 0, .high = 0 }).isStop());
    try expectEqual(haptics.Motors{}, (haptics.Rumble{ .low = 0, .high = 0, .seconds = 2 }).motors());
}

test "a reaction row's value reads like the Lua call's arguments" {
    const empty = try haptics.parseText("");
    try expectEqual(haptics.default_strength, empty.low);
    try expectEqual(haptics.default_strength, empty.high);
    try expectEqual(haptics.default_seconds, empty.seconds);

    const one = try haptics.parseText("0.8");
    try expectEqual(@as(f32, 0.8), one.low);
    try expectEqual(@as(f32, 0.8), one.high);
    try expectEqual(haptics.default_seconds, one.seconds);

    const two = try haptics.parseText("1, 0.3");
    try expectEqual(@as(f32, 1), two.low);
    try expectEqual(@as(f32, 0.3), two.high);

    const three = try haptics.parseText(" 1 ,0.3, 0.5 ");
    try expectEqual(@as(f32, 0.5), three.seconds);
    // The row never names a pad: a row is player 1's.
    try expectEqual(@as(?u8, null), three.pad);

    try std.testing.expectError(error.NotNumbers, haptics.parseText("hard"));
    try std.testing.expectError(error.NotNumbers, haptics.parseText("1, 1, 1, 1"));
    // The shape parses; whether 2 is a strength is `problem`'s question.
    try expectEqual(haptics.Rumble.Problem.low_out_of_range, (try haptics.parseText("2")).problem().?);
}

test "the trace row's detail round-trips through what t.rumbles() reads" {
    var buffer: [haptics.max_detail_len]u8 = undefined;
    const text = haptics.writeDetail(&buffer, .{ .low = 0.8, .high = 0.4, .seconds = 0.3, .pad = 2 }, .reaction, false);
    try expectEqualStrings("{\"low\":0.8,\"high\":0.4,\"seconds\":0.3,\"pad\":2,\"from\":\"reaction\",\"muted\":false}", text);
    const back = haptics.parseDetail(text).?;
    try expectEqual(@as(f32, 0.8), back.low);
    try expectEqual(@as(f32, 0.4), back.high);
    try expectEqual(@as(f32, 0.3), back.seconds);
    try expectEqual(@as(?u8, 2), back.pad);
    try expectEqual(haptics.Source.reaction, back.from);
    try expect(!back.muted);

    const player_one = haptics.writeDetail(&buffer, .{}, .script, true);
    try expect(std.mem.indexOf(u8, player_one, "\"pad\":null") != null);
    try expect(haptics.parseDetail(player_one).?.muted);
    try expect(haptics.parseDetail("{\"state\":\"playing\"}") == null);
}

test "player 1 reaches every controller, a numbered pad only its own" {
    var recording: haptics.RecordingDevice = .{ .names = &.{ "Pad A", "Pad B", "Pad C" } };
    const device = recording.device();

    const everyone = everyone_one.rumble(device, .{ .low = 1, .high = 0.5, .seconds = 0.2 }, null);
    try expectEqual(@as(u8, 3), everyone.connected);
    try expectEqual(@as(u8, 3), everyone.delivered);
    try expectEqual(@as(usize, 3), recording.slice().len);
    for (recording.slice(), 0..) |call, index| {
        try expectEqual(index, call.index);
        try expectEqual(haptics.Motors{ .low = 65535, .high = 32768, .duration_ms = 200 }, call.motors);
    }

    recording.clear();
    const second = everyone_one.rumble(device, .{ .pad = 2 }, null);
    try expectEqual(@as(u8, 1), second.delivered);
    try expectEqual(@as(usize, 1), recording.slice()[0].index);

    // A number past the last controller reaches nothing, and says so.
    recording.clear();
    const missing = everyone_one.rumble(device, .{ .pad = 4 }, null);
    try expectEqual(@as(u8, 3), missing.connected);
    try expectEqual(@as(u8, 0), missing.delivered);
    try expectEqual(@as(usize, 0), recording.slice().len);

    // A pad without motors is connected and does not take it.
    recording.without_motors[1] = true;
    recording.clear();
    const partly = everyone_one.rumble(device, .{}, null);
    try expectEqual(@as(u8, 2), partly.delivered);

    // …and silence is a zero call to every one of them.
    recording.without_motors[1] = false;
    recording.clear();
    haptics.silence(device);
    try expectEqual(@as(usize, 3), recording.slice().len);
    for (recording.slice()) |call| try expectEqual(haptics.Motors{}, call.motors);
}

test "a device with no controllers takes nothing and names nothing" {
    var recording: haptics.RecordingDevice = .{ .names = &.{} };
    const result = everyone_one.rumble(recording.device(), .{}, null);
    try expectEqual(@as(u8, 0), result.connected);
    try expectEqual(@as(u8, 0), result.delivered);
    var buffer: [16]u8 = undefined;
    try expectEqualStrings("", recording.device().name(0, &buffer));
}

//! Tests of the table of what a player may set (`player_options.zig`).
const std = @import("std");
const player_options = @import("player_options.zig");

const Option = player_options.Option;
const Values = player_options.Values;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "player_options: a player who chose nothing plays the game as it is" {
    const values: Values = .{};
    try expect(values.untouched());
    for (&player_options.table) |*row| {
        try expectEqual(row.default, values.get(row.option));
        // A default is a value the option can have, or `reset` would not be it.
        try expectEqual(row.default, player_options.held(row.option, row.default));
        try expectEqual(row.option, player_options.named(row.name).?);
    }
    try expectEqual(@as(?Option, null), player_options.named("look.sideways"));
}

test "player_options: a value is held to what the option can be" {
    var values: Values = .{};
    values.set(.look_mouse, 900);
    try expectEqual(@as(f32, 5), values.get(.look_mouse));
    values.set(.look_mouse, std.math.nan(f32));
    try expectEqual(@as(f32, 1), values.get(.look_mouse));
    values.set(.colors, 77);
    try expectEqualStrings("contrast", values.word(.colors));
    values.set(.shake, -1);
    try expectEqual(@as(f32, 0), values.get(.shake));
    values.set(.subtitles, 12);
    try expect(values.on(.subtitles));
}

test "player_options: left and right step a number, turn a choice and flip a switch" {
    var values: Values = .{};
    for (0..3) |_| values.step(.look_mouse, 1);
    try expectEqual(@as(f32, 1.3), values.get(.look_mouse));
    for (0..3) |_| values.step(.look_mouse, -1);
    try expect(values.isDefault(.look_mouse));
    values.step(.colors, -1);
    try expectEqualStrings("contrast", values.word(.colors));
    values.step(.colors, 1);
    try expectEqualStrings("off", values.word(.colors));
    values.step(.read_aloud, -1);
    try expect(values.on(.read_aloud));
    values.step(.read_aloud, -1);
    try expect(!values.on(.read_aloud));
    // A stop at the end is a stop, not a turn round.
    for (0..40) |_| values.step(.shake, 1);
    try expectEqual(@as(f32, 1), values.get(.shake));
}

test "player_options: reset puts back one page or all of them" {
    var values: Values = .{};
    values.set(.shake, 0);
    values.set(.look_mouse, 2);
    values.reset(.seeing);
    try expect(values.isDefault(.shake) and !values.isDefault(.look_mouse));
    values.reset(null);
    try expect(values.untouched());
}

test "player_options: a value is the same through text and through the file" {
    const allocator = std.testing.allocator;
    var described: [96]u8 = undefined;
    for (&player_options.table) |*row| {
        try expect(player_options.describe(row.option, &described).len > 0);
        var values: Values = .{};
        for (0..12) |_| {
            values.step(row.option, 1);
            const value = values.get(row.option);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            var jws: std.json.Stringify = .{ .writer = &out.writer };
            try player_options.writeValue(&jws, row.option, value);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
            defer parsed.deinit();
            try expectEqual(value, player_options.readValue(row.option, parsed.value).?);
        }
    }
    try expectEqual(@as(?f32, 1.2), player_options.parseValue(.look_mouse, "120%"));
    try expectEqual(@as(?f32, 1.5), player_options.parseValue(.look_mouse, "1.5x"));
    try expectEqual(@as(?f32, 1), player_options.parseValue(.look_invert_y, "ON"));
    try expectEqual(@as(?f32, 2), player_options.parseValue(.colors, "deutan"));
    for ([_][]const u8{ "", "ten", "11", "nan", "%" }) |wrong| {
        try expectEqual(@as(?f32, null), player_options.parseValue(.look_mouse, wrong));
    }
    try expectEqual(@as(?f32, null), player_options.parseValue(.colors, "blue"));
    // A number is no switch and a word no number: a file edited by hand.
    try expectEqual(@as(?f32, null), player_options.readValue(.subtitles, .{ .float = 0.5 }));
    try expectEqual(@as(?f32, null), player_options.readValue(.shake, .{ .bool = true }));
}

test "player_options: a page says a value in words, the game's own first" {
    var buffer: [32]u8 = undefined;
    try expectEqualStrings("120%", player_options.sayValue(.text_size, 1.2, .{}, &buffer));
    try expectEqualStrings("1.5x", player_options.sayValue(.look_mouse, 1.5, .{}, &buffer));
    try expectEqualStrings("On", player_options.sayValue(.subtitles, 1, .{}, &buffer));
    try expectEqualStrings("Hard to see green", player_options.sayValue(.colors, 2, .{}, &buffer));
    const Game = struct {
        fn lookup(_: ?*const anyopaque, key: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, key, "options.shake")) return "Tremblement";
            if (std.mem.eql(u8, key, "options.off")) return "Non";
            if (std.mem.eql(u8, key, "options.colors.deutan")) return "Le vert";
            return null;
        }
    };
    const words: player_options.Words = .{ .lookup = Game.lookup };
    try expectEqualStrings("Tremblement", player_options.labelOf(.shake, words));
    try expectEqualStrings("Flashes", player_options.labelOf(.flash, words));
    try expectEqualStrings("Non", player_options.sayValue(.subtitles, 0, words, &buffer));
    try expectEqualStrings("Le vert", player_options.sayValue(.colors, 2, words, &buffer));
}

test "player_options: a bar's share and its value are one line" {
    try expectEqual(@as(f32, 0.5), player_options.shareOf(.shake, 0.5));
    try expectEqual(@as(f32, 0), player_options.shareOf(.text_size, 1));
    try expectEqual(@as(f32, 1.5), player_options.atShare(.text_size, 0.52));
    try expectEqual(@as(f32, 1), player_options.atShare(.subtitles, 0.8));
    try expectEqual(@as(f32, 5), player_options.atShare(.look_mouse, 3));
}

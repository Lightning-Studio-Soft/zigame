//! Which keys the keyboard of a pad has: `src/ui/keyboard.zig`.
const std = @import("std");
const font_metrics = @import("font_metrics.zig");
const keyboard = @import("keyboard.zig");

const testing = std.testing;

/// The rows as one line each.
fn expectRows(expected: []const u8, ask: keyboard.Ask) !void {
    const rows = keyboard.rowsOf(ask);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (0..rows.len) |index| {
        if (index != 0) try writer.writeByte(' ');
        for (rows.row(index)) |letter| try writer.print("{u}", .{letter});
    }
    try testing.expectEqualStrings(expected, writer.buffered());
}

test "the keys are English ones where the game does not say, and a language's own where it does" {
    try expectRows("1234567890 qwertyuiop asdfghjkl' zxcvbnm,.-", .{});
    try expectRows("1234567890 QWERTYUIOP ASDFGHJKL\" ZXCVBNM;:_", .{ .is_shifted = true });
    try expectRows("1234567890ß qwertzuiopü asdfghjklöä yxcvbnm,.-", .{ .letters = "de" });
    try expectRows("1234567890ß QWERTZUIOPÜ ASDFGHJKLÖÄ YXCVBNM;:_", .{ .letters = "de-AT", .is_shifted = true });
    try expectRows("1234567890 QWERTYUIOPĞÜ ASDFGHJKLŞİ ZXCVBNMÖÇ;:_", .{ .letters = "tr", .is_shifted = true });
    try expectRows("1234567890 ЙЦУКЕНГШЩЗХЇ ФІВАПРОЛДЖЄҐ ЯЧСМИТЬБЮ\" ;:_", .{ .letters = "uk", .is_shifted = true });
    try expectRows("1234567890 ΣΕΡΤΥΘΙΟΠ ΑΣΔΦΓΗΞΚΛ ΖΧΨΩΒΝΜ;:_ ΆΈΉΊΌΎΏ", .{ .letters = "el", .is_shifted = true });
}

test "a game may write the rows itself" {
    try expectRows("あいうえお かきくけこ", .{ .letters = "あいうえお かきくけこ" });
    try expectRows("アイウエオ カキクケコ", .{ .letters = "あいうえお\nかきくけこ", .capitals = "アイウエオ カキクケコ", .is_shifted = true });
    // More than fits is left out.
    const rows = keyboard.rowsOf(.{ .letters = "abcdefghijklmnopqrstuvwxyz b c d e f g h i" });
    try testing.expectEqual(keyboard.max_rows, rows.len);
    try testing.expectEqual(keyboard.max_keys, rows.row(0).len);
}

test "a field that lets only some letters in gets only those keys" {
    try expectRows("1234567890", .{ .allow = "0-9" });
    try expectRows("1234567890 QWERTYUIOP ASDFGHJKL ZXCVBNM", .{ .allow = "A-Z0-9" });
    // The line under a letter is Shift's on the dash.
    try expectRows("1234567890 qwertyuiop asdfghjkl zxcvbnm_", .{ .allow = "\\w", .is_shifted = false });
    try testing.expectEqual(@as(usize, 0), keyboard.rowsOf(.{ .page = .accents, .allow = "0-9" }).len);
    // Another page is one that has something new.
    try testing.expectEqual(keyboard.Page.letters, keyboard.after(.{ .allow = "0-9" }));
    try testing.expectEqual(keyboard.Page.letters, keyboard.after(.{ .allow = "a-z0-9" }));
    try testing.expectEqual(keyboard.Page.accents, keyboard.after(.{ .allow = "0-9\u{e9}" }));
    try testing.expectEqual(keyboard.Page.symbols, keyboard.after(.{ .allow = "a-z!" }));
    try testing.expectEqual(keyboard.Page.symbols, keyboard.after(.{}));
    try testing.expectEqual(keyboard.Page.accents, keyboard.after(.{ .page = .symbols }));
    try testing.expectEqual(keyboard.Page.letters, keyboard.after(.{ .page = .accents }));
}

test "a letter the font cannot draw is no key" {
    const metrics = font_metrics.builtin(false, false);
    // Geist has no Hebrew.
    try expectRows("1234567890 ,.-", .{ .letters = "he", .metrics = metrics });
    const rows = keyboard.rowsOf(.{ .metrics = metrics });
    try testing.expectEqual(keyboard.rowsOf(.{}).count(), rows.count());
}

test "every language's rows fit the keyboard, and Shift gives each letter its capital" {
    const codes = [_][]const u8{ "en", "de", "fr", "es", "pt", "it", "pl", "cs", "sk", "hu", "ro", "tr", "sv", "fi", "da", "nb", "no", "ru", "uk", "el", "he", "ar" };
    for (codes) |code| {
        const small = keyboard.rowsOf(.{ .letters = code });
        const large = keyboard.rowsOf(.{ .letters = code, .is_shifted = true });
        try testing.expect(small.len >= 4 and small.len <= keyboard.max_rows);
        try testing.expect(small.isAlike(&large));
        for (0..small.len) |index| for (small.row(index), large.row(index)) |letter, capital| {
            // Two letters of one keyboard never look the same.
            if (letter > 0x7F and letter != 'ß' and letter < 0x590 and letter != '¿' and letter != '¡') {
                errdefer std.debug.print("{s}: {u} has no capital\n", .{ code, letter });
                try testing.expect(letter != capital);
            }
        };
    }
}

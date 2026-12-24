//! Text written from right to left: `src/ui/bidi.zig`.
const std = @import("std");
const testing = std.testing;
const bidi = @import("bidi.zig");
const button_run = @import("button_run.zig");
const font_metrics = @import("font_metrics.zig");
const components = @import("../components/mod.zig");
const page_test_kit = @import("page_test_kit.zig");

/// A face with Latin, Hebrew, Arabic and Arabic's forms, each letter half as wide
/// as it is tall.
const face = font_metrics.Table{
    .ascent = 0.8,
    .descent = 0.2,
    .missing = 500,
    .runs = &.{
        .{ .first = 0x20, .count = 0x60, .start = 0 },
        .{ .first = 0x5B0, .count = 0x40, .start = 0x60 },
        .{ .first = 0x600, .count = 0x100, .start = 0xA0 },
        .{ .first = 0xFE70, .count = 0x90, .start = 0x1A0 },
    },
    .advances = &.{500},
};
/// …and one that has the letters and none of the forms.
const plain = font_metrics.Table{ .ascent = 0.8, .descent = 0.2, .missing = 500, .runs = face.runs[0..3], .advances = &.{500} };

const Case = struct {
    arena: std.heap.ArenaAllocator,

    fn init() Case {
        return .{ .arena = .init(testing.allocator) };
    }

    fn line(self: *Case, text: []const u8, base: bidi.Base, metrics: *const font_metrics.Table) !bidi.Line {
        const arena = self.arena.allocator();
        const levels = try bidi.levelsOf(arena, text, base);
        return bidi.lineOf(arena, text, 0, text.len, levels, .{ .metrics = .{ .table = metrics }, .size = 20 });
    }

    fn expect(self: *Case, text: []const u8, drawn: []const u8) !void {
        try testing.expectEqualStrings(drawn, (try self.line(text, .by_first_letter, &face)).drawn);
    }
};

test "Hebrew is drawn from right to left, and what is Latin or a number in it is not" {
    var case = Case.init();
    defer case.arena.deinit();
    try case.expect("plain words", "plain words");
    try case.expect("שלום", "םולש");
    try case.expect("car שלום 123 end", "car 123 םולש end");
    try case.expect("שלום world!", "!world םולש");
    try case.expect("(שלום) ok", "ok (םולש)");
    try case.expect("שלום (טוב)", "(בוט) םולש");
    try case.expect("מחיר: 1,250.50 $", "$ 1,250.50 :ריחמ");
    // A mark stays on its letter.
    try case.expect("שָׁם", "םשָׁ");
    // A text of several lines keeps their order, for whoever only draws it (a `Label`).
    const look = bidi.Look{ .metrics = .{ .table = &face }, .size = 20 };
    try testing.expectEqualStrings("12 םולש\nwords\nבוט", try bidi.standing(case.arena.allocator(), "שלום 12\nwords\nטוב", look));
    const words = "words 12";
    try testing.expect((try bidi.standing(case.arena.allocator(), words, look)).ptr == words.ptr);
    // Each paragraph begins its own way.
    try testing.expect(bidi.beginsLeftward("123 שלום abc"));
    try testing.expect(!bidi.beginsLeftward("abc שלום"));
    try testing.expect(!bidi.beginsLeftward("123"));
}

test "a button drawn in a line is one letter of it and goes the way of the words round it" {
    var case = Case.init();
    defer case.arena.deinit();
    const arena = case.arena.allocator();
    var buffer: [button_run.max_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    // The key with a bracket on it: a bracket among the words is turned round.
    try button_run.write(&writer, .{ .shape = .key, .legend = "[" });
    const key = writer.buffered();
    const Lines = struct { said: []const u8, drawn: []const u8 };
    for ([_]Lines{
        .{ .said = "Press @ to jump", .drawn = "Press @ to jump" },
        .{ .said = "@ שלום", .drawn = "םולש @" },
        .{ .said = "שלום @ טוב", .drawn = "בוט @ םולש" },
        .{ .said = "car @ שלום", .drawn = "car @ םולש" },
    }) |line| {
        const said = try std.mem.replaceOwned(u8, arena, line.said, "@", key);
        const drawn = try std.mem.replaceOwned(u8, arena, line.drawn, "@", key);
        try case.expect(said, drawn);
        // As wide as its words and the button, and every letter in its place.
        const whole = try case.line(said, .by_first_letter, &face);
        const metrics = font_metrics.Metrics{ .table = &face };
        const words = try std.mem.replaceOwned(u8, arena, line.said, "@", "");
        try testing.expectApproxEqAbs(metrics.width(words, 20) + metrics.width(key, 20), whole.width, 0.001);
        var pen: f32 = 0;
        for (whole.letters) |letter| {
            try testing.expectApproxEqAbs(pen, letter.x, 0.001);
            pen += letter.w;
        }
    }
}

test "Arabic letters take the form their place in the word gives them" {
    var case = Case.init();
    defer case.arena.deinit();
    // Seen at the beginning, lam and alef as one at the end of it, meem alone.
    try case.expect("سلام", "\u{FEE1}\u{FEFC}\u{FEB3}");
    try case.expect("بيت", "\u{FE96}\u{FEF4}\u{FE91}");
    // A mark between two letters does not part them.
    try case.expect("بَيت", "\u{FE96}\u{FEF4}\u{FE91}\u{64E}");
    // Arabic digits after Arabic letters read from left to right.
    try case.expect("عدد ١٢٣", "١٢٣ \u{FEA9}\u{FEAA}\u{FECB}");
    // A font without the forms shows the letters.
    const bare = try case.line("بيت", .by_first_letter, &plain);
    try testing.expectEqualStrings("تيب", bare.drawn);
}

test "every letter knows where it stands, and two drawn as one share their room" {
    var case = Case.init();
    defer case.arena.deinit();
    const line = try case.line("aسلا", .left_to_right, &face);
    // a, then alef and lam in the room of one letter, then seen.
    try testing.expectEqual(@as(usize, 4), line.letters.len);
    try testing.expectEqual(@as(f32, 30), line.width);
    const places = [_][3]f32{ .{ 0, 0, 10 }, .{ 5, 10, 5 }, .{ 3, 15, 5 }, .{ 1, 20, 10 } };
    for (places, line.letters) |place, letter| {
        try testing.expectEqual(place[0], @as(f32, @floatFromInt(letter.start)));
        try testing.expectEqual(place[1], letter.x);
        try testing.expectEqual(place[2], letter.w);
        try testing.expectEqual(letter.start != 0, letter.goesLeft());
    }
}

test "a line that begins at the right keeps the spaces at its end at the left" {
    var case = Case.init();
    defer case.arena.deinit();
    const line = try case.line("abc  ", .right_to_left, &face);
    try testing.expect(line.goes_left);
    try testing.expectEqualStrings("  abc", line.drawn);
    const other = try case.line("abc  ", .left_to_right, &face);
    try testing.expect(!other.goes_left);
    try testing.expectEqualStrings("abc  ", other.drawn);
    // A paragraph in a longer text begins its own way.
    const arena = case.arena.allocator();
    const text = "one\nשתיים two\n3";
    const levels = try bidi.levelsOf(arena, text, .by_first_letter);
    const look = bidi.Look{ .metrics = .{ .table = &face }, .size = 20 };
    const end = std.mem.lastIndexOfScalar(u8, text, '\n').?;
    const middle = try bidi.lineOf(arena, text, 4, end, levels, look);
    try testing.expect(middle.goes_left);
    try testing.expectEqualStrings("two םייתש", middle.drawn);
    const last = try bidi.lineOf(arena, text, end + 1, text.len, levels, look);
    try testing.expect(!last.goes_left);
}

test "dots stand in for a password's letters, one for each" {
    var case = Case.init();
    defer case.arena.deinit();
    const text = "e\u{301}a1";
    const line = try bidi.lineOf(case.arena.allocator(), text, 0, text.len, .{}, .{ .metrics = .{ .table = &face }, .size = 20, .mask = "*" });
    try testing.expectEqualStrings("***", line.drawn);
    try testing.expectEqual(@as(u32, 3), line.letters[1].start);
}

test "bytes that are no text are laid out and lose none of their places" {
    var case = Case.init();
    defer case.arena.deinit();
    var random = std.Random.DefaultPrng.init(7);
    var bytes: [40]u8 = undefined;
    const parts = [_][]const u8{ "א", "ل", "ا", "(", ")", "7", " ", "\n", "\xFF", "\xD7", "a", "\u{64E}", "\u{202E}", "$", ",", "٣" };
    for (0..2000) |_| {
        var length: usize = 0;
        while (length + 4 < bytes.len) {
            const part = parts[random.random().uintLessThan(usize, parts.len)];
            @memcpy(bytes[length..][0..part.len], part);
            length += part.len;
        }
        const line = try case.line(bytes[0..length], .by_first_letter, &face);
        var covered: usize = 0;
        for (line.letters) |letter| covered += letter.end - letter.start;
        try testing.expectEqual(length, covered);
        _ = case.arena.reset(.retain_capacity);
    }
}

test "every widget's words are turned by the layout, line by line, and Latin words are left to the painter" {
    var page = try page_test_kit.Page.init(1280, 720);
    defer page.deinit();
    const title = try page.line("Title", page.root, "שלום 12", 40);
    page.instance.world.getComponentMut(title, components.Text).?.width_mode = .pixels;
    page.instance.world.getComponentMut(title, components.Text).?.size = .{ 400, 40, 0, 0 };
    page.instance.world.getComponentMut(title, components.Text).?.text_align = .right;
    var button = components.Button{};
    button.setLabel("שחק (now)");
    _ = try page.add("Play", page.root, button);
    _ = try page.line("Plain", page.root, "Settings", 40);
    _ = try page.layOut();

    const drawn = try page.node("Title");
    try testing.expectEqual(@as(usize, 1), drawn.runs.len);
    try testing.expectEqualStrings("12 םולש", drawn.runs[0].text);
    // What it says stays in reading order, for a dump and a search.
    try testing.expectEqualStrings("שלום 12", drawn.text);
    try testing.expectApproxEqAbs(drawn.rect.w, drawn.runs[0].x + drawn.runs[0].w, 1);
    try testing.expectEqualStrings("(now) קחש", (try page.node("Play")).runs[0].text);
    try testing.expectEqual(@as(usize, 0), (try page.node("Plain")).runs.len);
}

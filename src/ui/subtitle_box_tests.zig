//! Tests for how a subtitle looks (`ui/subtitle_box.zig`).
const std = @import("std");
const box = @import("subtitle_box.zig");
const layout = @import("layout.zig");
const button_run = @import("button_run.zig");
const subtitles = @import("../runtime/subtitles.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The boxes for some lines, and the words they borrow.
const Boxes = struct {
    drawn: [subtitles.max_rows]box.Drawn = undefined,
    nodes: std.ArrayList(layout.Node) = .empty,

    fn deinit(self: *Boxes) void {
        self.nodes.deinit(allocator);
    }

    fn make(self: *Boxes, lines: []const box.Line, look: box.Look) !void {
        self.nodes.clearRetainingCapacity();
        try box.append(allocator, &self.nodes, &self.drawn, lines, look);
    }

    fn find(self: *const Boxes, name: []const u8, number: usize) ?*const layout.Node {
        var left = number;
        for (self.nodes.items) |*node| {
            if (!std.mem.eql(u8, node.name, name)) continue;
            if (left == 0) return node;
            left -= 1;
        }
        return null;
    }
};

test "a line stands in a box at the lower edge, its speaker over it in their color" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    try boxes.make(&.{.{ .text = "The gate is open.", .speaker = "Mira", .color = .{ 1, 0.5, 0.25 } }}, .{ .width = 1920, .height = 1080, .font = "mono" });
    try expectEqual(@as(usize, 3), boxes.nodes.items.len);
    const panel = boxes.find("Subtitle", 0).?;
    const name = boxes.find("Subtitle.speaker", 0).?;
    const words = boxes.find("Subtitle.words", 0).?;
    try expectEqualStrings("The gate is open.", words.text);
    try expectEqualStrings("Mira", name.text);
    try expectEqualStrings("mono", words.font);
    try expectEqual([4]f32{ 1, 0.5, 0.25, 1 }, name.text_color);
    try expectEqual([4]f32{ 0, 0, 0, 0.6 }, panel.color);
    // In the middle, off the edge, and no wider than its words need.
    try expect(@abs(panel.rect.x + panel.rect.w / 2 - 960) <= 1);
    try expect(panel.rect.bottom() > 1000 and panel.rect.bottom() < 1030);
    try expect(panel.rect.w > 380 and panel.rect.w < 480);
    try expect(name.rect.bottom() <= words.rect.y + 1 and words.rect.bottom() <= panel.rect.bottom());

    // The same in a smaller window, at the top, twice as large, without a box.
    try boxes.make(&.{.{ .text = "The gate is open." }}, .{ .width = 960, .height = 540, .larger = 2, .background = 0, .place = .top });
    try expectEqual(@as(usize, 1), boxes.nodes.items.len);
    const large = &boxes.nodes.items[0];
    try expectEqual(words_size: {
        break :words_size @as(f32, 38);
    }, large.text_size);
    try expect(large.outline > 0 and large.rect.y > 30 and large.rect.y < 60);
}

test "a long line is broken into even lines, between words" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    try boxes.make(&.{.{ .text = "We have one night, and the river is already over the bridge at the mill." }}, .{ .width = 1920, .height = 1080 });
    const words = boxes.find("Subtitle.words", 0).?;
    try expectEqualStrings("We have one night, and the river is\nalready over the bridge at the mill.", words.text);
    // A narrow window has shorter ones, all of them inside.
    try boxes.make(&.{.{ .text = "We have one night, and the river is already over the bridge at the mill." }}, .{ .width = 607, .height = 1080, .larger = 1.5 });
    const narrow = boxes.find("Subtitle", 0).?;
    try expect(narrow.rect.x >= 0 and narrow.rect.right() <= 607);
    try expect(std.mem.count(u8, boxes.find("Subtitle.words", 0).?.text, "\n") >= 3);

    // Its own break is kept, and a word longer than a line is broken anywhere.
    try boxes.make(&.{.{ .text = "One\nTwo" }}, .{ .width = 1920, .height = 1080 });
    try expectEqualStrings("One\nTwo", boxes.find("Subtitle.words", 0).?.text);
    const long: [90]u8 = @splat('w');
    try boxes.make(&.{.{ .text = &long }}, .{ .width = 1920, .height = 1080 });
    const pieces = boxes.find("Subtitle.words", 0).?.text;
    try expectEqual(@as(usize, 2), std.mem.count(u8, pieces, "\n"));
    try expectEqual(@as(usize, 92), pieces.len);
}

test "words without spaces are broken between their signs, never inside one or inside a button" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    try boxes.make(&.{.{ .text = "我們只有一個晚上河水已經漫過磨坊旁邊的那座橋了快點走吧" }}, .{ .width = 1920, .height = 1080 });
    const words = boxes.find("Subtitle.words", 0).?.text;
    try expect(std.mem.count(u8, words, "\n") == 1);
    try expect(std.unicode.utf8ValidateSlice(words));

    // A button in the line is one piece of it.
    var line: std.Io.Writer.Allocating = .init(allocator);
    defer line.deinit();
    try line.writer.writeAll("Hold the rope tight and press the button on it, ");
    for (0..3) |_| try button_run.write(&line.writer, .{ .shape = .key, .legend = "Left Shift" });
    try boxes.make(&.{.{ .text = line.written() }}, .{ .width = 1920, .height = 1080 });
    var pictures: usize = 0;
    var pieces = std.mem.splitScalar(u8, boxes.find("Subtitle.words", 0).?.text, '\n');
    while (pieces.next()) |piece| {
        var runs = button_run.iterate(piece);
        while (runs.next()) |run| pictures += @intFromBool(run == .picture);
    }
    try expectEqual(@as(usize, 3), pictures);
}

test "an arrow stands on the side the voice comes from, and on both for one behind" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    const look: box.Look = .{ .width = 1920, .height = 1080 };
    for ([_]box.Turn{ .left, .right, .behind }) |turn| {
        try boxes.make(&.{.{ .text = "Over here!", .turn = turn }}, look);
        const panel = boxes.find("Subtitle", 0).?;
        const arrow = boxes.find("Subtitle.turn", 0).?;
        try expect(button_run.has(arrow.text));
        try expect(arrow.rect.x >= panel.rect.x and arrow.rect.right() <= panel.rect.right());
        const on_left = arrow.rect.x + arrow.rect.w / 2 < 960;
        try expectEqual(turn != .right, on_left);
        try expectEqual(turn == .behind, boxes.find("Subtitle.turn", 1) != null);
        var buffer: [32]u8 = undefined;
        try expectEqualStrings(switch (turn) {
            .left => "[left]",
            .right => "[right]",
            else => "[behind]",
        }, button_run.plain(arrow.text, .{}, &buffer));
    }
}

/// Every letter of `said` is in `drawn`, whatever broke its lines.
fn expectSameWords(said: []const u8, drawn: []const u8) !void {
    var letters = std.mem.tokenizeAny(u8, said, " \n");
    var pieces = std.mem.tokenizeAny(u8, drawn, " \n");
    var left: []const u8 = "";
    while (letters.next()) |word| {
        var rest = word;
        while (rest.len > 0) {
            if (left.len == 0) left = pieces.next() orelse return error.TestUnexpectedResult;
            const same = @min(rest.len, left.len);
            try expectEqualStrings(rest[0..same], left[0..same]);
            rest = rest[same..];
            left = left[same..];
        }
    }
    try expect(left.len == 0 and pieces.next() == null);
}

test "a box stays inside the window, whatever its shape, the letters' size and the length of the line" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    const sentence = "We have one night, and the river is already over the bridge at the mill, so whoever stays behind stays for good. ";
    const long = sentence ++ sentence ++ sentence;
    var failed: usize = 0;
    for ([_][2]u32{ .{ 720, 1280 }, .{ 1080, 2340 }, .{ 800, 600 }, .{ 360, 1280 }, .{ 1920, 1080 }, .{ 2560, 1080 } }) |window| {
        const wide: f32 = @floatFromInt(window[0]);
        const tall: f32 = @floatFromInt(window[1]);
        for ([_]f32{ 1, 1.5, 2 }) |larger| {
            for ([_]usize{ 80, 111, 240 }) |letters| {
                for ([_]@import("../project/subtitles.zig").Place{ .bottom, .top }) |place| {
                    for ([_]box.Line{ .{ .text = long[0..letters] }, .{ .text = long[0..letters], .speaker = "Mira", .turn = .behind } }) |line| {
                        try boxes.make(&.{ .{ .text = "Go." }, line }, .{ .width = window[0], .height = window[1], .larger = larger, .place = place });
                        // The newest is the last, and all of it is there.
                        const words = boxes.find("Subtitle.words", if (boxes.find("Subtitle.words", 1) != null) 1 else 0).?;
                        try expectSameWords(line.text, words.text);
                        var highest: f32 = 0;
                        for (boxes.nodes.items) |*node| {
                            highest = @max(highest, node.rect.h);
                            const inside = node.rect.y >= 0 and node.rect.bottom() <= tall and
                                (node.kind != .panel or (node.rect.x >= 0 and node.rect.right() <= wide));
                            if (inside) continue;
                            std.debug.print("{d}x{d} size {d} letters {d} {s}: {s} {d:.0},{d:.0} {d:.0}x{d:.0}\n", .{ window[0], window[1], larger, letters, @tagName(place), node.name, node.rect.x, node.rect.y, node.rect.w, node.rect.h });
                            failed += 1;
                        }
                        // Half of the window is left to the game.
                        if (highest > tall / 2 + 1) failed += 1;
                        // Smaller only as far as it has to be.
                        if (window[0] == 1920 and letters <= 111) try expectEqual(@round(38 * larger), words.text_size);
                    }
                }
            }
        }
    }
    try expectEqual(@as(usize, 0), failed);
}

/// How many words of `said` are in two pieces in `drawn`.
fn brokenWords(said: []const u8, drawn: []const u8) usize {
    var words = std.mem.tokenizeScalar(u8, said, ' ');
    var pieces = std.mem.tokenizeAny(u8, drawn, " \n");
    var broken: usize = 0;
    while (words.next()) |word| {
        var left = word.len;
        var parts: usize = 0;
        while (left > 0) : (parts += 1) left -= (pieces.next() orelse return broken + 1).len;
        if (parts > 1) broken += 1;
    }
    return broken;
}

test "an upright window has letters its lines have room for, and no word is broken in two" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    const lines = [_]box.Line{
        .{ .text = "[a branch breaks]", .turn = .right },
        .{ .text = "Put it in the basket before the wind takes the branch.", .speaker = "Mira" },
        .{ .text = "Nobody understands the lighthouse keeper's handwriting.", .turn = .behind },
        .{ .text = "Осторожно, железнодорожный мост закрывается!" },
    };
    var broken: usize = 0;
    var too_large: usize = 0;
    for ([_][2]u32{ .{ 720, 1280 }, .{ 1080, 2340 }, .{ 360, 1280 }, .{ 800, 600 }, .{ 1920, 1080 } }) |window| {
        for ([_]f32{ 1, 1.5, 2 }) |larger| {
            const look: box.Look = .{ .width = window[0], .height = window[1], .larger = larger };
            for (lines) |line| {
                try boxes.make(&.{line}, look);
                const words = boxes.find("Subtitle.words", 0).?;
                const pieces = brokenWords(line.text, words.text);
                broken += pieces;
                if (pieces > 0) std.debug.print("{d}x{d} size {d}, letters of {d}: \"{s}\"\n", .{ window[0], window[1], larger, words.text_size, words.text });
            }
            // Each step is larger, and a short word is as large as it was asked for.
            try boxes.make(&.{.{ .text = "Go." }}, look);
            const plain: f32 = if (window[0] < window[1]) @as(f32, @floatFromInt(window[0])) * 0.0443 else 38 * layout.scaleFor(window[1]);
            const size = boxes.find("Subtitle.words", 0).?.text_size;
            try expect(size >= plain * larger - 0.51);
            if (size > plain * larger + 0.51) too_large += 1;
        }
    }
    if (broken + too_large > 0) std.debug.print("{d} words in two pieces, {d} times letters too large for a line\n", .{ broken, too_large });
    try expectEqual(@as(usize, 0), broken + too_large);
}

test "letters that have no spaces between their words stay as large as asked, and keep their marks" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    // Japanese, Thai, and a word no line has room for even in small letters.
    for ([_][]const u8{
        "川はもう水車小屋の橋を越えているから残る者はずっと残ることになる",
        "น้ำขึ้นถึงสะพานข้างโรงสีแล้วใครที่อยู่ที่นี่ก็ต้องอยู่ตลอดไปและไม่มีใครกลับมา",
        "Llanfairpwllgwyngyllgogerychwyrndrobwllllantysiliogogogoch",
    }) |said| for ([_]f32{ 1.6, 1.7, 1.8, 1.9, 2, 2.2, 2.4, 2.6, 2.8, 3 }) |larger| {
        try boxes.make(&.{.{ .text = said }}, .{ .width = 1920, .height = 1080, .larger = larger });
        const words = boxes.find("Subtitle.words", 0).?;
        try expectEqual(@round(38 * larger), words.text_size);
        try expectSameWords(said, words.text);
        var parts = std.mem.splitScalar(u8, words.text, '\n');
        var count: usize = 0;
        while (parts.next()) |part| : (count += 1) {
            // A vowel or a tone over a letter is on that letter's line.
            const first = try std.unicode.utf8Decode(part[0..try std.unicode.utf8ByteSequenceLength(part[0])]);
            switch (first) {
                0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E => std.debug.print("size {d}: a line begins with U+{X:0>4}, which stands on the letter before it\n", .{ larger, first }),
                else => continue,
            }
            return error.TestUnexpectedResult;
        }
        try expect(count > 1);
    };
}

test "a name longer than a line is cut, with dots, and leaves the letters their size" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    const look: box.Look = .{ .width = 720, .height = 1280 };
    try boxes.make(&.{.{ .text = "Wait!", .speaker = "Mira" }}, look);
    const size = boxes.find("Subtitle.words", 0).?.text_size;
    for ([_][]const u8{ "Esmeralda Vane, keeper of the northern gate and of the bridge at the mill", "พลเอกหญิงผู้พิทักษ์ประตูทิศเหนือและสะพานข้างโรงสีริมแม่น้ำใหญ่" }) |name| {
        try boxes.make(&.{.{ .text = "Wait!", .speaker = name }}, look);
        const panel = boxes.find("Subtitle", 0).?;
        try expect(panel.rect.x >= 0 and panel.rect.right() <= 720);
        try expectEqual(size, boxes.find("Subtitle.words", 0).?.text_size);
        const shown = boxes.find("Subtitle.speaker", 0).?.text;
        try expect(std.unicode.utf8ValidateSlice(shown) and std.mem.endsWith(u8, shown, "…"));
        try expect(shown.len > 20 and std.mem.startsWith(u8, name, shown[0 .. shown.len - "…".len]));
    }
    // In a wide window all of it is there.
    try boxes.make(&.{.{ .text = "Wait!", .speaker = "Esmeralda Vane, keeper of the gate" }}, .{ .width = 1920, .height = 1080 });
    try expectEqualStrings("Esmeralda Vane, keeper of the gate", boxes.find("Subtitle.speaker", 0).?.text);
}

test "the newest line is nearest to the edge, none covers another, and the oldest goes when there is no room" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    const long = "We have one night, and the river is already over the bridge at the mill, so whoever stays behind stays for good.";
    const lines = [_]box.Line{ .{ .text = "One" }, .{ .text = "Two" }, .{ .text = "Three" } };
    for ([_]@import("../project/subtitles.zig").Place{ .bottom, .top }) |place| {
        try boxes.make(&lines, .{ .width = 1920, .height = 1080, .place = place });
        var rects: [3]layout.Rect = undefined;
        for (boxes.nodes.items) |*node| {
            for (lines, 0..) |line, index| {
                if (std.mem.eql(u8, node.text, line.text)) rects[index] = node.rect;
            }
        }
        const down: f32 = if (place == .bottom) 1 else -1;
        try expect((rects[1].y - rects[0].y) * down >= rects[0].h and (rects[2].y - rects[1].y) * down >= rects[1].h);
    }
    try boxes.make(&.{ .{ .text = long }, .{ .text = long ++ "!" }, .{ .text = "Go." } }, .{ .width = 800, .height = 600, .larger = 2 });
    try expect(boxes.find("Subtitle", 0) != null);
    var kept: usize = 0;
    for (boxes.nodes.items) |*node| {
        try expect(node.rect.y >= 0 and node.rect.bottom() <= 600);
        if (std.mem.eql(u8, node.text, "Go.")) kept += 1;
    }
    try expectEqual(@as(usize, 1), kept);
    try expect(boxes.find("Subtitle", 2) == null);
}

test "a line is in the dark beside a film's picture when it has room there, else whole on the picture, and never under who speaks" {
    var boxes: Boxes = .{};
    defer boxes.deinit();
    const lines = [_]box.Line{.{ .text = "One night." }};
    // In the middle of 138 dark pixels, below the picture or over it.
    try boxes.make(&lines, .{ .width = 1920, .height = 1080, .dark = 138 });
    var rect = boxes.find("Subtitle", 0).?.rect;
    try expect(rect.y >= 1080 - 138 and @abs(rect.y + rect.h / 2 - (1080 - 69)) < 1);
    try boxes.make(&lines, .{ .width = 1920, .height = 1080, .dark = 138, .place = .top });
    rect = boxes.find("Subtitle", 0).?.rect;
    try expect(rect.bottom() <= 138 and @abs(rect.y + rect.h / 2 - 69) < 1);
    // Too thin a bar has none of it.
    try boxes.make(&lines, .{ .width = 1920, .height = 1080, .dark = 40 });
    try expect(boxes.find("Subtitle", 0).?.rect.bottom() <= 1080 - 40);
    // Somebody speaks at that edge, over the bar and the picture.
    try boxes.make(&lines, .{ .width = 1920, .height = 1080, .dark = 138, .taken = 300 });
    try expect(boxes.find("Subtitle", 0).?.rect.bottom() <= 1080 - 300);
    try boxes.make(&lines, .{ .width = 1920, .height = 1080, .taken = 300, .place = .top });
    try expect(boxes.find("Subtitle", 0).?.rect.y >= 300);
}

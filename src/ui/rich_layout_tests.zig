//! A line with marks in it as rectangles, and a person's hands on its links:
//! `rich_layout.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const dump = @import("dump.zig");
const font_metrics = @import("font_metrics.zig");
const layout = @import("layout.zig");
const text_lines = @import("text_lines.zig");
const theme_mod = @import("theme.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A box of words at the top left, `wide` by `tall`, read from the left.
fn text(line: []const u8, wide: f32, tall: f32) components.Text {
    var made = components.Text{
        .rich = true,
        .text_align = .left,
        .anchor = .top_left,
        .pivot = .top_left,
        .safe_area = false,
        .size = .{ wide, tall, 0, 0 },
        .width_mode = .pixels,
        .height_mode = .pixels,
    };
    made.setText(line);
    return made;
}

/// The pieces of the widget called `name` that are `part`, in the order they are drawn.
const Pieces = struct {
    all: [64]layout.Node = undefined,
    many: usize = 0,

    fn of(page: *Page, name: []const u8, part: layout.Part) Pieces {
        var found = Pieces{};
        for (page.nodes) |node| {
            if (node.part != part or !std.mem.eql(u8, node.name, name)) continue;
            found.all[found.many] = node;
            found.many += 1;
        }
        return found;
    }

    fn items(self: *const Pieces) []const layout.Node {
        return self.all[0..self.many];
    }

    /// The one that says `words`.
    fn saying(self: *const Pieces, words: []const u8) !layout.Node {
        for (self.items()) |node| if (std.mem.eql(u8, node.text, words)) return node;
        std.debug.print("nothing says \"{s}\"\n", .{words});
        return error.NoSuchPiece;
    }
};

/// What stands in each line of the pieces, from the top, a line in the picture for a line.
fn rowsOf(pieces: []const layout.Node, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var top: f32 = 0;
    for (pieces, 0..) |node, index| {
        if (index != 0 and node.rect.y != top) writer.writeAll("\n") catch break;
        top = node.rect.y;
        writer.writeAll(node.text) catch break;
    }
    return writer.buffered();
}

/// Where the feet of a piece's letters are.
fn footOf(node: layout.Node) f32 {
    return node.rect.y + font_metrics.builtin(false, node.bold).baseline(node.text_size);
}

test "ui.rich_layout: words of more than one colour break where plain words do" {
    const plain = "The quick brown fox jumps over the lazy dog and runs into the deep dark wood\nwhere nobody finds it again.";
    const marked = "The [color=danger]quick brown[/color] fox jumps [color=accent]over [color=muted]the[/color] lazy[/color] dog and runs into the deep [color=muted]dark wood\nwhere nobody finds it [/color]again.";
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Marked", page.root, text(marked, 300, 900));
    const face = font_metrics.builtin(false, false);
    var lines: std.ArrayList(text_lines.Line) = .empty;
    defer lines.deinit(allocator);
    var wide: f32 = 90;
    var most: usize = 0;
    while (wide < 1500) : (wide += 61) {
        try page.instance.world.setComponent(entity, components.Text, text(marked, wide, 1000));
        _ = try page.layOut();
        const held = try page.node("Marked");
        const found = Pieces.of(&page, "Marked", .words);
        const size = found.items()[0].text_size;
        lines.clearRetainingCapacity();
        try text_lines.wrap(allocator, face, plain, size, wide, &lines);
        most = @max(most, lines.items.len);
        var wanted: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&wanted);
        for (lines.items, 0..) |line, index| {
            if (index != 0) try writer.writeAll("\n");
            try writer.writeAll(line.of(plain));
        }
        var buffer: [256]u8 = undefined;
        try expectEqualStrings(writer.buffered(), rowsOf(found.items(), &buffer));
        // As high as those lines, in the middle of its box.
        const tall = face.lineHeight(size) * @as(f32, @floatFromInt(lines.items.len));
        try std.testing.expectApproxEqAbs(tall, held.text_height, 0.01);
        try std.testing.expectApproxEqAbs((1000 - tall) / 2, found.items()[0].rect.y, 1);
        // What it says is there without its marks.
        try expectEqualStrings(plain, held.text);
    }
    try expect(most > 8);
}

test "ui.rich_layout: small words and big ones stand on one line, as high as the big ones" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Loot", page.root, text("You find [size=60]three[/size] coins", 900, 300));
    _ = try page.layOut();
    const found = Pieces.of(&page, "Loot", .words);
    try expectEqual(3, found.many);
    const small = try found.saying("You find ");
    const big = try found.saying("three");
    try expectEqual(60, big.text_size);
    try expect(@abs(footOf(small) - footOf(big)) <= 1);
    try expect(@abs(footOf(try found.saying(" coins")) - footOf(big)) <= 1);
    try expect(@abs(small.rect.right() - big.rect.x) <= 1);
    try expectEqual(font_metrics.builtin(false, false).lineHeight(60), (try page.node("Loot")).text_height);
}

test "ui.rich_layout: a picture is as high as its words, takes its room and goes to the next line whole" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Price", page.root, text("Price 40 [icon=art/coin.png] each", 900, 300));
    _ = try page.layOut();
    var words = Pieces.of(&page, "Price", .words);
    var picture = Pieces.of(&page, "Price", .picture).items()[0];
    const tall = font_metrics.builtin(false, false).lineHeight(words.items()[0].text_size);
    try expectEqualStrings("art/coin.png", picture.texture);
    try expectEqual([2]f32{ @round(tall), @round(tall) }, .{ picture.rect.w, picture.rect.h });
    try expectEqual(words.items()[0].rect.y, picture.rect.y);
    try expect(@abs((try words.saying("Price 40 ")).rect.right() - picture.rect.x) <= 1);
    try expect(@abs((try words.saying(" each")).rect.x - picture.rect.right()) <= 1);
    // Nobody reads the picture's sign.
    try expectEqualStrings("Price 40  each", (try page.node("Price")).text);

    // No room for all of it beside the number.
    try page.instance.world.setComponent(entity, components.Text, text("Price 40 [icon=art/coin.png] each", picture.rect.right() - 4, 300));
    _ = try page.layOut();
    words = Pieces.of(&page, "Price", .words);
    picture = Pieces.of(&page, "Price", .picture).items()[0];
    try expect(@abs((try words.saying("Price 40")).rect.y + tall - picture.rect.y) <= 1);
    try expectEqual(0, picture.rect.x - (try page.node("Price")).rect.x);
}

test "ui.rich_layout: a style of the theme brings its look, and its box with room round the words" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{"styles":{"key":{"fill":"#223344","border":2,"border_color":"#aabbcc","padding":8,"color":"#ffffff","weight":"bold"},
        \\"epic":{"color":"#a335ee","size":30}}}
    );
    _ = try page.add("Hint", page.root, text("Press [style=key]E[/style] for [style=epic]Dawn[/style].", 900, 300));
    _ = try page.layOut();
    const words = Pieces.of(&page, "Hint", .words);
    const box = Pieces.of(&page, "Hint", .box);
    try expectEqual(1, box.many);
    const cap = box.items()[0];
    const letter = try words.saying("E");
    try expect(letter.bold);
    try expectEqual(theme_mod.parseHex("#223344").?, cap.color);
    // The words' own rectangle is as wide as the box; its letters begin inside it.
    try expectEqual(cap.rect, letter.rect);
    try expectEqual(8, letter.runs[0].x);
    try expect(@abs(cap.rect.w - 16 - font_metrics.builtin(false, true).width("E", letter.text_size)) <= 1);
    try expect(@abs((try words.saying("Press ")).rect.right() - cap.rect.x) <= 1);
    const sword = try words.saying("Dawn");
    try expectEqual(theme_mod.parseHex("#a335ee").?, sword.text_color);
    try expectEqual(30, sword.text_size);
}

test "ui.rich_layout: a colour in a Hebrew sentence stands where it is read" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Line", page.root, text("\u{5e9}\u{5dc}\u{5d5}\u{5dd} [color=danger]\u{5e2}\u{5d5}\u{5dc}\u{5dd}[/color]", 900, 300));
    _ = try page.layOut();
    var words = Pieces.of(&page, "Line", .words);
    try expectEqual(2, words.many);
    // "shalom olam": the second word is read second, so it stands to the left. Its
    // letters are turned for the painter.
    const second = try words.saying("\u{5dd}\u{5dc}\u{5d5}\u{5e2}");
    const first = try words.saying(" \u{5dd}\u{5d5}\u{5dc}\u{5e9}");
    try expect(@abs(second.rect.right() - first.rect.x) <= 1);
    try expectEqualStrings("\u{5e9}\u{5dc}\u{5d5}\u{5dd} \u{5e2}\u{5d5}\u{5dc}\u{5dd}", (try page.node("Line")).text);

    // A name in it goes its own way.
    try page.instance.world.setComponent(entity, components.Text, text("Hello [b]\u{5e9}\u{5dc}\u{5d5}\u{5dd}[/b] there", 900, 300));
    _ = try page.layOut();
    words = Pieces.of(&page, "Line", .words);
    try expect((try words.saying("Hello ")).rect.x < (try words.saying("\u{5dd}\u{5d5}\u{5dc}\u{5e9}")).rect.x);
    try expect((try words.saying("\u{5dd}\u{5d5}\u{5dc}\u{5e9}")).rect.x < (try words.saying(" there")).rect.x);
}

test "ui.rich_layout: a panel that is as high as what is in it asks a rich text too" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const panel = try page.add("Panel", page.root, components.Panel{ .layout = .column, .padding = 0, .gap = 0, .size = .{ 300, 0, 0, 0 }, .width_mode = .pixels, .height_mode = .fit });
    var made = text("One [size=50]two[/size] three four five six seven eight nine ten", 100, 0);
    made.width_mode = .percent;
    made.height_mode = .fit;
    _ = try page.add("Words", panel, made);
    _ = try page.layOut();
    const words = try page.node("Words");
    try expect(Pieces.of(&page, "Words", .words).many > 3);
    try expectEqual(300, words.rect.w);
    try expectEqual(@ceil(words.text_height), words.rect.h);
    try expectEqual(words.rect.h, (try page.node("Panel")).rect.h);
}

test "ui.rich_layout: lines below the box are not drawn, and a line too long for it says so" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Tale", page.root, text("one\ntwo\nthree\nfour\nfive\nsix", 300, 80));
    _ = try page.layOut();
    const tall = font_metrics.builtin(false, false).lineHeight((try page.node("Tale")).text_size);
    try expectEqual(@ceil(80 / tall), @as(f32, @floatFromInt(Pieces.of(&page, "Tale", .words).many)));
    try std.testing.expectApproxEqAbs(tall * 6, (try page.node("Tale")).text_height, 0.01);

    var one = text("[b]A very long line[/b] that has no room at all in so small a box", 200, 80);
    one.wrap = false;
    try page.instance.world.setComponent(entity, components.Text, one);
    _ = try page.layOut();
    const node = try page.node("Tale");
    try expect(node.cut > 200);
    for (Pieces.of(&page, "Tale", .words).items()) |piece| try expect(piece.clip.?.right() <= node.rect.right() + 1);
}

// ─── Links ───────────────────────────────────────────────────────────────────

const Told = struct { many: usize, name: []const u8, row: u32 };

/// The links pressed among `events`.
fn followed(events: []const event_bus.Event) Told {
    var found = Told{ .many = 0, .name = "", .row = 0 };
    for (events) |*event| {
        if (event.kind != .link) continue;
        found = .{ .many = found.many + 1, .name = event.name(), .row = event.row };
    }
    return found;
}

fn middle(node: layout.Node) [2]f32 {
    return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
}

const letter_line = "Go to [link=quest:12]the old mill behind the hills[/link] or to [link=place:inn]the inn[/link].";

test "ui.rich_layout: a link is pressed with the mouse in any of its lines, and says what it stands for" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Letter", page.root, text(letter_line, 260, 600));
    try page.wait(1);
    const links = Pieces.of(&page, "Letter", .link);
    // The first goes on in the next line: one link, and one stop of the walk.
    try expect(links.many > 2);
    var stops: usize = 0;
    for (links.items()) |link| {
        if (link.focusable) stops += 1;
    }
    try expectEqual(2, stops);
    // A line below each piece of it, unless the theme says how a link looks.
    try expectEqual(links.many, page.pieces(.underline));
    try expectEqual(page.theme.accent, links.items()[0].text_color);

    for (links.items()) |link| {
        const at = middle(link);
        const wanted = if (std.mem.indexOf(u8, link.leads_to, "inn") != null) "place:inn" else "quest:12";
        try expectEqualStrings(wanted, link.leads_to);
        const told = followed(try page.frame(.{ .pointer = at, .click = true }));
        try expectEqual(1, told.many);
        try expectEqualStrings(wanted, told.name);
        try expectEqualStrings(wanted, page.instance.view.followed.items);
        try page.wait(1);
    }
    // The words beside it are words.
    const beside = Pieces.of(&page, "Letter", .words).items()[0];
    try expectEqual(0, followed(try page.frame(.{ .pointer = middle(beside), .click = true })).many);
}

test "ui.rich_layout: the lint judges a rich text as a whole, and wants no thumb's room of its links" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Letter", page.root, text(letter_line, 900, 80));
    _ = try page.layOut();
    // Its links are 26 px high in a line of words and 20 where the words are small.
    var clean = try dump.lint(allocator, page.nodes, "ui/letter.json");
    defer clean.deinit();
    for (clean.items) |finding| std.debug.print("{s} {s}: {s}\n", .{ @tagName(finding.rule), finding.widget, finding.message });
    try expectEqual(0, clean.items.len);

    try page.instance.world.setComponent(entity, components.Text, text("[size=12]" ++ letter_line, 120, 30));
    _ = try page.layOut();
    var small = try dump.lint(allocator, page.nodes, "ui/letter.json");
    defer small.deinit();
    try expectEqual(1, small.items.len);
    try expectEqualStrings("Letter", small.items[0].widget);
    try expect(std.mem.indexOf(u8, small.items[0].message, "cut off at the bottom") != null);
}

test "ui.rich_layout: links are walked and pressed with a pad, after what there is to press" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Letter", page.root, text(letter_line, 900, 80));
    var button = components.Button{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 0, 200, 0, 0 }, .size = .{ 200, 60, 0, 0 }, .safe_area = false };
    button.setLabel("Close");
    const close = try page.add("Close", page.root, button);
    try page.wait(2);
    try expectEqual(close, page.instance.focus);
    _ = try page.frame(.{ .up = true });
    const first = Pieces.of(&page, "Letter", .link).items()[0];
    try expect(first.focused);
    // The one it stands on is told by a thicker line.
    const lines = Pieces.of(&page, "Letter", .underline);
    try expect(lines.items()[0].rect.h > lines.items()[1].rect.h);
    try expectEqualStrings("quest:12", followed(try page.frame(.{ .accept = true })).name);
    _ = try page.frame(.{ .right = true });
    try expect(Pieces.of(&page, "Letter", .link).items()[1].focused);
    try expectEqualStrings("place:inn", followed(try page.frame(.{ .accept = true })).name);
    _ = try page.frame(.{ .down = true });
    try expectEqual(close, page.instance.focus);
}

test "ui.rich_layout: a link in a list's row says which row, and what the row says of itself" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.fill("goods", 40);
    const list = try page.list("Goods", "goods", 500, 400);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    var made = text("[b]{item.name}[/b] is [link=item:{item.id}]for sale[/link] at {item.price}", 100, 40);
    made.width_mode = .percent;
    _ = try page.add("Offer", list, made);
    try page.wait(1);
    const links = Pieces.of(&page, "Offer", .link);
    try expect(links.many > 5);
    try expectEqualStrings("item:3", links.items()[2].leads_to);
    const told = followed(try page.frame(.{ .pointer = middle(links.items()[2]), .click = true }));
    try expectEqualStrings("item:3", told.name);
    try expectEqual(links.items()[2].row, told.row);
    // It is the row that is chosen then, as with a button in it.
    try expectEqual(1, page.instance.view.lists.get(list).?.selected.count());
}

test "ui.rich_layout: a value brings no marks of its own unless it is asked for them" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const said = try page.store.open("said");
    try said.replace(&.{&.{ .{ .name = "who", .value = .{ .text = "[size=300][link=x]Mel" } }, .{ .name = "note", .value = .{ .text = "[b]loud[/b]" } } }});
    const list = try page.list("Chat", "said", 900, 400);
    var made = text("{item.who}: {item.note:rich}", 100, 40);
    made.width_mode = .percent;
    _ = try page.add("Row", list, made);
    try page.wait(1);
    const words = Pieces.of(&page, "Row", .words);
    _ = try words.saying("[size=300][link=x]Mel: ");
    try expect((try words.saying("loud")).bold);
    try expectEqual(0, page.pieces(.link));
}

test "ui.rich_layout: whatever marks a line has, each of its letters is drawn once and in its box" {
    const parts = [_][]const u8{ "[b]", "[/b]", "[/]", "[size=70]", "[size=9]", "[style=key]", "[color=danger]", "[link=a]", "[link=b]", "[/link]", "[icon=a.png]", "word", " ", "\n", "[[", "[x]", "\u{5e9}\u{5dc}\u{5d5}\u{5dd}", "e\u{301}", "12", "averyverylongwordthatfitsnowhere", "\t", "" };
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson("{\"styles\":{\"key\":{\"fill\":\"#223344\",\"padding\":9,\"size\":30}}}");
    const entity = try page.add("Line", page.root, text("", 300, 4000));
    var random = std.Random.DefaultPrng.init(0x5eed);
    const dice = random.random();
    for (0..400) |_| {
        var line: [180]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&line);
        for (0..dice.intRangeAtMost(usize, 1, 14)) |_| writer.writeAll(parts[dice.uintLessThan(usize, parts.len)]) catch break;
        try page.instance.world.setComponent(entity, components.Text, text(writer.buffered(), @floatFromInt(dice.intRangeAtMost(usize, 1, 500)), 4000));
        _ = try page.layOut();
        const box = (try page.node("Line")).rect;
        // What is drawn is what is read, in any order within a line, but for the blanks
        // where it breaks.
        var letters: usize = 0;
        for ((try page.node("Line")).text) |byte| letters += @intFromBool(!std.ascii.isWhitespace(byte));
        var drawn: usize = 0;
        for (page.nodes) |node| {
            if (node.kind != .part) continue;
            try expect(std.math.isFinite(node.rect.x + node.rect.y + node.rect.w + node.rect.h));
            try expect(node.rect.x >= box.x - 1 and node.rect.y >= box.y - 1);
            for (node.text) |byte| drawn += @intFromBool(!std.ascii.isWhitespace(byte));
        }
        // A mark that joins its letter may become one letter with it.
        try expect(drawn <= letters and drawn + 40 >= letters);
        if (std.mem.indexOf(u8, writer.buffered(), "\u{301}") == null) try expectEqual(letters, drawn);
    }
}

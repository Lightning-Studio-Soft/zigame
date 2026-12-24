//! A line with marks in it, taken apart: `rich.zig`.
const std = @import("std");
const testing = std.testing;
const rich = @import("rich.zig");

/// The line as its stretches, each with what is said of it, and its faults.
fn expectRead(line: []const u8, wanted: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var faults: std.ArrayList(rich.Fault) = .empty;
    const found = try rich.read(arena, line, &faults);
    var out: std.Io.Writer.Allocating = .init(arena);
    var at: u32 = 0;
    for (found.spans) |span| {
        // Every byte of the words is in one stretch.
        try testing.expectEqual(at, span.start);
        at = span.end;
        const look = span.look;
        try out.writer.writeAll("(");
        if (look.is_bold) try out.writer.writeAll("bold ");
        if (look.color.len != 0) try out.writer.print("color {s} ", .{look.color});
        if (look.size != 0) try out.writer.print("size {d} ", .{look.size});
        if (look.font.len != 0) try out.writer.print("font {s} ", .{look.font});
        if (look.style.len != 0) try out.writer.print("style {s} ", .{look.style});
        if (look.link != 0) try out.writer.print("to {s} ", .{found.links[look.link - 1]});
        if (span.icon.len != 0) try out.writer.print("picture {s})", .{span.icon}) else try out.writer.print("{s})", .{found.words[span.start..span.end]});
    }
    try testing.expectEqual(found.words.len, at);
    for (faults.items) |fault| switch (fault) {
        inline else => |text, kind| try out.writer.print(" !{s} {s}", .{ @tagName(kind), text }),
    };
    try testing.expectEqualStrings(wanted, out.written());
}

test "ui.rich: marks say how the words between them look, one inside the other" {
    try expectRead("You find [b]three[/b] coins", "(You find )(bold three)( coins)");
    try expectRead("[color=danger]Low [b]life[/b]![/color] Run", "(color danger Low )(bold color danger life)(color danger !)( Run)");
    try expectRead("[size=40]Big[/size][font=Cinzel]Old[/font]", "(size 40 Big)(font Cinzel Old)");
    try expectRead("[ color = #ff8800 ]warm[/]", "(color #ff8800 warm)");
    // The last one said wins, and what it hid is back when it is closed.
    try expectRead("[color=text]a[color=muted]b[/color]c[/color]", "(color text a)(color muted b)(color text c)");
}

test "ui.rich: a style is a whole look and not mixed with what is round it" {
    try expectRead("[b][color=danger]a[style=epic]b[size=30]c[/][/]d[/][/]", "(bold color danger a)(style epic b)(size 30 style epic c)(bold color danger d)");
}

test "ui.rich: a picture stands in the words where it is written" {
    try expectRead("Price: 40 [icon=art/coin.png]!", "(Price: 40 )(picture art/coin.png)(!)");
    try expectRead("[size=48][icon=art/sun.png][/size]", "(size 48 picture art/sun.png)");
    // A row with no picture for it.
    try expectRead("a[icon=]b", "(a)(b)");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const found = try rich.read(arena_state.allocator(), "40 [icon=a.png] and 2 [icon=b.png]", null);
    try testing.expectEqualStrings("40  and 2 ", try found.plain(arena_state.allocator()));
}

test "ui.rich: a link says what it stands for and keeps its look inside" {
    try expectRead("Go to [link=quest:12]the [b]old[/b] mill[/link].", "(Go to )(to quest:12 the )(bold to quest:12 old)(to quest:12  mill)(.)");
    try expectRead("[link=item:3][style=epic]Dawn[/style][/link]", "(style epic to item:3 Dawn)");
    // Nothing to go to: words.
    try expectRead("[link=]nowhere[/link]", "(nowhere)");
}

test "ui.rich: a bracket can be written, and what is no mark is words" {
    try expectRead("Press [[E] to open", "(Press [E] to open)");
    try expectRead("Press [E] to open", "(Press [E] to open) !unknown E");
    try expectRead("a [ b", "(a [ b)");
    try expectRead("a [b", "(a [b)");
    try expectRead("", "");
    try expectRead("[bold]x[/bold]", "([bold]x[/bold]) !unknown bold !unknown /bold");
}

test "ui.rich: what is left open, closed twice or worth nothing is said" {
    try expectRead("[b]a", "(bold a) !open b");
    try expectRead("a[/b]c", "(ac) !stray b");
    try expectRead("[size=big]a[/size]", "(a) !value size=big");
    try expectRead("[size=-4]a[/size]", "(a) !value size=-4");
    // Closed from outside: what was opened inside it is over too.
    try expectRead("[color=muted]a[b]b[/color]c", "(color muted a)(bold color muted b)(c) !open b");
}

test "ui.rich: marks without end change nothing after a while, and still close" {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    for (0..200) |_| try line.appendSlice(testing.allocator, "[b]");
    try line.appendSlice(testing.allocator, "deep");
    for (0..200) |_| try line.appendSlice(testing.allocator, "[/b]");
    try line.appendSlice(testing.allocator, "out");
    try expectRead(line.items, "(bold deep)(out)");
}

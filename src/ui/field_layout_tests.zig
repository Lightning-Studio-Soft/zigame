//! The rectangles of a field: `src/ui/field_layout.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const dump = @import("dump.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;
const TextField = components.TextField;

/// A field at the top left, 300 wide unless it says otherwise.
fn addTo(page: *Page, name: []const u8, made: TextField) !u32 {
    var placed = made;
    placed.anchor = .top_left;
    placed.pivot = .top_left;
    placed.size[0] = 300;
    return page.add(name, page.root, placed);
}

fn piece(page: *Page, wanted: layout.Part) ?layout.Node {
    for (page.nodes) |node| if (node.part == wanted) return node;
    return null;
}

/// Where on the window the first line of the field's words begins.
fn wordsAt(page: *Page) f32 {
    const node = piece(page, .words).?;
    return node.rect.x + node.runs[0].x;
}

test "a field is as tall as a button, and one of many lines as tall as what stands in it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const line = try addTo(&page, "Name", .{ .height_mode = .fit });
    var made = TextField{ .height_mode = .fit, .multiline = true };
    made.setText("one\ntwo\nthree\nfour\nfive");
    const note = try addTo(&page, "Note", made);
    _ = try page.layOut();
    const button = page.theme.button_height;
    try testing.expectEqual(button, (try page.node("Name")).rect.h);
    try testing.expectEqual(@as(f32, 300), (try page.node("Name")).rect.w);
    const five = (try page.node("Note")).rect.h;
    try testing.expect(five > button * 1.5);
    page.instance.world.getComponentMut(note, TextField).?.setText("one");
    _ = try page.layOut();
    try testing.expectEqual(button, (try page.node("Note")).rect.h);
    // With nothing said it is as tall as a button as well.
    page.instance.world.getComponentMut(line, TextField).?.height_mode = .pixels;
    _ = try page.layOut();
    try testing.expectEqual(button, (try page.node("Name")).rect.h);
}

test "words stand where the field says, and Hebrew begins at the right by itself" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = TextField{};
    made.setText("Rowan");
    const entity = try addTo(&page, "Name", made);
    _ = try page.layOut();
    const box = (try page.node("Name")).content;
    const wide = piece(&page, .words).?.runs[0].w;
    try testing.expectEqual(box.x, wordsAt(&page));
    const placed = [_]struct { @TypeOf(made.text_align), f32 }{
        .{ .left, box.x },
        .{ .center, box.x + (box.w - wide) / 2 },
        .{ .right, box.right() - wide },
    };
    for (placed) |wanted| {
        page.instance.world.getComponentMut(entity, TextField).?.text_align = wanted[0];
        _ = try page.layOut();
        // The caret has room after the last letter.
        try testing.expectApproxEqAbs(wanted[1], wordsAt(&page), 3);
    }
    const said = page.instance.world.getComponentMut(entity, TextField).?;
    said.text_align = .start;
    said.setText("\u{5e9}\u{5dc}\u{5d5}\u{5dd}");
    _ = try page.layOut();
    try testing.expectApproxEqAbs(box.right(), wordsAt(&page) + piece(&page, .words).?.runs[0].w, 3);
}

test "a field nobody has touched goes along with what it begins with, and one somebody typed in does not" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = TextField{};
    made.setText("Rowan");
    const entity = try addTo(&page, "Name", made);
    _ = try page.layOut();
    // Its file is edited while it is up.
    page.instance.world.getComponentMut(entity, TextField).?.setText("Ash");
    _ = try page.layOut();
    try testing.expectEqualStrings("Ash", (try page.node("Name")).text);
    const field = page.instance.view.fields.get(entity).?;
    _ = try field.edit.insert("y", .{});
    page.instance.view.touch();
    page.instance.world.getComponentMut(entity, TextField).?.setText("Hazel");
    _ = try page.layOut();
    try testing.expectEqualStrings("Ashy", (try page.node("Name")).text);
    _ = try page.layOut();
    try testing.expectEqualStrings("Ashy", (try page.node("Name")).text);
}

test "a field says by its looks that it is off, that it is typed in and that what it holds is wrong" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var made = TextField{};
    made.setPlaceholder("Your name");
    made.setPattern("[a-z]+");
    const entity = try addTo(&page, "Name", made);
    _ = try page.layOut();
    // Empty: the hint, quiet, and nothing is wrong yet.
    try testing.expectEqualStrings("Your name", piece(&page, .words).?.runs[0].text);
    try testing.expectEqual(page.theme.muted, piece(&page, .words).?.text_color);
    try testing.expectEqualStrings("", (try page.node("Name")).text);
    try testing.expectEqual(page.theme.muted, (try page.node("Name")).border_color);
    page.instance.world.getComponentMut(entity, TextField).?.setText("R2");
    _ = try page.layOut();
    try testing.expectEqual(page.theme.danger, (try page.node("Name")).border_color);
    try testing.expectEqual(page.theme.text, piece(&page, .words).?.text_color);
    page.instance.world.getComponentMut(entity, TextField).?.setText("rowan");
    _ = try page.layOut();
    try testing.expectEqual(page.theme.muted, (try page.node("Name")).border_color);
    try testing.expect(piece(&page, .caret) == null);
    page.instance.view.startTyping(entity);
    _ = try page.layOut();
    try testing.expectEqual(page.theme.focus, (try page.node("Name")).border_color);
    try testing.expect(piece(&page, .caret) != null);
    page.instance.view.stopTyping();
    page.instance.world.getComponentMut(entity, TextField).?.enabled = false;
    _ = try page.layOut();
    const off = try page.node("Name");
    try testing.expect(!off.enabled and !off.focusable);
    try testing.expectEqual(page.theme.muted, piece(&page, .words).?.text_color);
}

test "a style called field dresses every field, state by state" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{"styles":{"field":{"fill":"#102030","border":2,"border_color":"#405060","padding":24,
        \\ "invalid":{"border_color":"#ff8800"},"focus":{"fill":"#203040"}}}}
    );
    var made = TextField{};
    made.setPattern("[a-z]+");
    made.setText("rowan");
    const entity = try addTo(&page, "Name", made);
    _ = try page.layOut();
    var box = try page.node("Name");
    try testing.expectEqual(box.rect.x + 24, box.content.x);
    try testing.expectEqual(@as(f32, 16.0 / 255.0), box.color[0]);
    page.instance.world.getComponentMut(entity, TextField).?.setText("7");
    _ = try page.layOut();
    page.instance.view.startTyping(entity);
    _ = try page.layOut();
    box = try page.node("Name");
    try testing.expectEqual(@as(f32, 32.0 / 255.0), box.color[0]);
    try testing.expectEqual(@as(f32, 1), box.border_color[0]);
}

test "a password is dots in every answer, and a field in a list's row says what the row holds" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var secret = TextField{ .password = true };
    secret.setText("h\u{fc}t");
    _ = try addTo(&page, "Password", secret);
    _ = try page.layOut();
    try testing.expectEqualStrings("\u{2022}\u{2022}\u{2022}", (try page.node("Password")).text);
    try testing.expectEqualStrings("\u{2022}\u{2022}\u{2022}", piece(&page, .words).?.runs[0].text);

    _ = try page.fill("goods", 3);
    const list = try page.list("Goods", "goods", 400, 300);
    var named = TextField{ .size = .{ 200, 40, 0, 0 } };
    named.setText("{item.name}");
    _ = try page.add("Tag", list, named);
    _ = try page.layOut();
    try testing.expectEqualStrings("Thing 1", (try page.node("Tag")).text);
}

test "a long text in a field scrolls, which is no fault; a hint that is cut is one" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var long = TextField{ .offset = .{ 0, 20, 0, 0 } };
    long.setText("a name that is very much longer than the field it stands in");
    long.setPlaceholder("Your name");
    const name = try addTo(&page, "Name", long);
    var lines = TextField{ .offset = .{ 0, 120, 0, 0 }, .multiline = true, .size = .{ 300, 90, 0, 0 } };
    lines.setText("one\ntwo\nthree\nfour\nfive\nsix\nseven");
    const note = try addTo(&page, "Note", lines);
    for ([_]u32{ name, note }) |entity| {
        page.instance.view.startTyping(entity);
        _ = try page.layOut();
        page.instance.view.fields.get(entity).?.edit.chooseAll();
        page.instance.view.touch();
        _ = try page.layOut();
        try testing.expect(piece(&page, .chosen) != null and piece(&page, .caret) != null);
        var fine = try dump.lint(testing.allocator, page.nodes, "ui/form.json");
        defer fine.deinit();
        for (fine.items) |finding| std.debug.print("unexpected: {s} {s}\n", .{ finding.widget, finding.message });
        try testing.expectEqual(@as(usize, 0), fine.items.len);
    }
    const field = page.instance.world.getComponentMut(name, TextField).?;
    field.setText("");
    field.setPlaceholder("What should the others in this game call you from now on?");
    _ = try page.layOut();
    var cut = try dump.lint(testing.allocator, page.nodes, "ui/form.json");
    defer cut.deinit();
    try testing.expectEqual(@as(usize, 1), cut.items.len);
    try testing.expectEqualStrings("Name", cut.items[0].widget);
    try testing.expect(cut.items[0].rule == .clipped);
}

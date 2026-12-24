//! What keys and pointer do to a field, on a screen laid out as a player sees it:
//! `src/ui/typing.zig`, `src/ui/field_layout.zig` and the typing part of
//! `src/ui/interact.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const layout = @import("layout.zig");
const names_mod = @import("names.zig");
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const stack = @import("stack.zig");
const typing = @import("typing.zig");
const words = @import("words.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;
const Key = typing.Key;
const TextField = components.TextField;

/// A screen with fields one under the other, and the fingers of whoever types.
const Desk = struct {
    page: Page,
    many: f32 = 0,

    fn init() !Desk {
        return .{ .page = try Page.init(1920, 1080) };
    }

    fn deinit(self: *Desk) void {
        self.page.deinit();
    }

    /// The next field down, 300 wide.
    fn field(self: *Desk, name: []const u8, made: TextField) !u32 {
        var placed = made;
        placed.anchor = .top_left;
        placed.pivot = .top_left;
        placed.offset = .{ 0, self.many * 200, 0, 0 };
        placed.size[0] = 300;
        self.many += 1;
        const entity = try self.page.add(name, self.page.root, placed);
        _ = try self.page.layOut();
        return entity;
    }

    fn text(self: *Desk, entity: u32) []const u8 {
        return self.page.instance.view.fields.get(entity).?.edit.getText();
    }

    fn chosen(self: *Desk, entity: u32) []const u8 {
        return self.page.instance.view.fields.get(entity).?.edit.chosenText();
    }

    fn caret(self: *Desk, entity: u32) usize {
        return self.page.instance.view.fields.get(entity).?.edit.caret.index;
    }

    fn typing_in(self: *Desk) u32 {
        return self.page.instance.view.typing;
    }

    /// One frame of the keyboard.
    fn keys(self: *Desk, given: typing.Keys) ![]const event_bus.Event {
        return self.page.frame(.{ .typed = &given });
    }

    fn write(self: *Desk, letters: []const u8) ![]const event_bus.Event {
        return self.keys(.{ .text = letters });
    }

    fn hit(self: *Desk, key: Key) ![]const event_bus.Event {
        return self.keys(.{ .pressed = .initOne(key) });
    }

    fn shift(self: *Desk, key: Key) ![]const event_bus.Event {
        return self.keys(.{ .pressed = .initOne(key), .shift = true });
    }

    fn control(self: *Desk, key: Key) ![]const event_bus.Event {
        return self.keys(.{ .pressed = .initOne(key), .control = true });
    }

    /// A press and its end, at a place on the window.
    fn click(self: *Desk, at: [2]f32) !void {
        _ = try self.page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
        _ = try self.page.frame(.{ .pointer = at });
    }

    /// Where the letter before the caret at byte `index` ends, for a press there.
    fn placeOf(self: *Desk, entity: u32, index: usize) ![2]f32 {
        const held = self.page.instance.view.fields.get(entity).?;
        const before = held.edit.caret;
        held.edit.moveTo(.{ .index = index }, false);
        self.page.instance.view.touch();
        const was = self.page.instance.view.typing;
        self.page.instance.view.startTyping(entity);
        _ = try self.page.layOut();
        const at = self.part(.caret).?.rect;
        held.edit.moveTo(before, false);
        if (was == entity) self.page.instance.view.startTyping(was) else self.page.instance.view.stopTyping();
        _ = try self.page.layOut();
        return .{ at.x, at.y + at.h / 2 };
    }

    fn part(self: *Desk, wanted: layout.Part) ?layout.Node {
        for (self.page.nodes) |node| if (node.part == wanted) return node;
        return null;
    }

    /// The words as they are drawn, line after line.
    fn drawn(self: *Desk, buffer: []u8) []const u8 {
        const node = self.part(.words) orelse return "";
        var writer: std.Io.Writer = .fixed(buffer);
        for (node.runs, 0..) |run, index| {
            if (index != 0) writer.writeByte('/') catch break;
            writer.writeAll(run.text) catch break;
        }
        return writer.buffered();
    }
};

fn holds(events: []const event_bus.Event, kind: event_bus.Kind, source: u32) bool {
    for (events) |event| if (event.kind == kind and event.source == source) return true;
    return false;
}

test "a press puts the caret between two letters, and what is typed goes in there" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setText("Hallo there");
    const name = try desk.field("Name", made);
    try testing.expectEqual(null, desk.part(.caret));

    try desk.click(try desk.placeOf(name, 5));
    try testing.expectEqual(name, desk.typing_in());
    try testing.expectEqual(@as(usize, 5), desk.caret(name));
    try testing.expect(desk.part(.caret) != null);

    const said = try desk.write(", you");
    try testing.expect(holds(said, .change, name));
    try testing.expectEqualStrings("Hallo, you there", desk.text(name));
    // Nothing typed is nothing said.
    try testing.expect(!holds(try desk.keys(.{}), .change, name));

    // A press on nothing at all is the end of it.
    try desk.click(.{ 1500, 900 });
    try testing.expectEqual(null_entity, desk.typing_in());
    _ = try desk.write("x");
    try testing.expectEqualStrings("Hallo, you there", desk.text(name));
}

test "arrows, words, the ends of a line and what is chosen on the way" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setText("one two three");
    const name = try desk.field("Name", made);
    try desk.click(try desk.placeOf(name, 4));

    _ = try desk.hit(.right);
    try testing.expectEqual(@as(usize, 5), desk.caret(name));
    _ = try desk.control(.right);
    try testing.expectEqual(@as(usize, 8), desk.caret(name));
    _ = try desk.hit(.left);
    _ = try desk.control(.left);
    try testing.expectEqual(@as(usize, 4), desk.caret(name));
    _ = try desk.hit(.end);
    try testing.expectEqual(@as(usize, 13), desk.caret(name));
    _ = try desk.keys(.{ .pressed = .initOne(.left), .shift = true, .control = true });
    try testing.expectEqualStrings("three", desk.chosen(name));
    try testing.expectEqual(@as(usize, 1), desk.page.pieces(.chosen));
    // An arrow lets go of it, at the end it points to.
    _ = try desk.hit(.right);
    try testing.expectEqualStrings("", desk.chosen(name));
    try testing.expectEqual(@as(usize, 13), desk.caret(name));
    try testing.expectEqual(@as(usize, 0), desk.page.pieces(.chosen));
    _ = try desk.shift(.home);
    try testing.expectEqualStrings("one two three", desk.chosen(name));
    _ = try desk.hit(.left);
    try testing.expectEqual(@as(usize, 0), desk.caret(name));

    _ = try desk.control(.a);
    try testing.expectEqualStrings("one two three", desk.chosen(name));
    // A letter takes the place of what is chosen.
    _ = try desk.write("x");
    try testing.expectEqualStrings("x", desk.text(name));
}

test "taking away: a letter, a word, what is chosen, and all of it comes back" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setText("red green blue");
    const name = try desk.field("Name", made);
    try desk.click(try desk.placeOf(name, 14));

    _ = try desk.hit(.backspace);
    try testing.expectEqualStrings("red green blu", desk.text(name));
    _ = try desk.control(.backspace);
    try testing.expectEqualStrings("red green ", desk.text(name));
    _ = try desk.hit(.home);
    _ = try desk.hit(.delete);
    try testing.expectEqualStrings("ed green ", desk.text(name));
    _ = try desk.control(.delete);
    try testing.expectEqualStrings("green ", desk.text(name));
    // Nothing is before the first letter.
    try testing.expect(!holds(try desk.hit(.backspace), .change, name));

    var steps: usize = 0;
    while (holds(try desk.control(.z), .change, name)) steps += 1;
    try testing.expectEqualStrings("red green blue", desk.text(name));
    while (holds(try desk.keys(.{ .pressed = .initOne(.z), .control = true, .shift = true }), .change, name)) {}
    try testing.expectEqualStrings("green ", desk.text(name));
    _ = try desk.control(.z);
    _ = try desk.control(.y);
    try testing.expectEqualStrings("green ", desk.text(name));
    try testing.expect(steps >= 2);
}

test "copy, cut and paste, and nothing is copied out of a password" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setText("alpha beta");
    const name = try desk.field("Name", made);
    var secret = TextField{ .password = true };
    secret.setText("hunter two");
    const word = try desk.field("Secret", secret);

    try desk.click(try desk.placeOf(name, 0));
    _ = try desk.keys(.{ .pressed = .initOne(.right), .shift = true, .control = true });
    const view = &desk.page.instance.view;
    _ = try desk.control(.c);
    try testing.expectEqualStrings("alpha ", view.copied.items);
    try testing.expectEqualStrings("alpha beta", desk.text(name));
    try testing.expect(holds(try desk.control(.x), .change, name));
    try testing.expectEqualStrings("alpha ", view.copied.items);
    try testing.expectEqualStrings("beta", desk.text(name));
    // A frame later it is nobody's news.
    _ = try desk.keys(.{});
    try testing.expectEqualStrings("", view.copied.items);
    _ = try desk.hit(.end);
    _ = try desk.keys(.{ .pressed = .initOne(.v), .control = true, .kept = "+alpha" });
    try testing.expectEqualStrings("beta+alpha", desk.text(name));

    try desk.click(try desk.placeOf(word, 0));
    _ = try desk.control(.a);
    _ = try desk.control(.c);
    try testing.expectEqualStrings("", view.copied.items);
    _ = try desk.control(.x);
    try testing.expectEqualStrings("", view.copied.items);
    try testing.expectEqualStrings("hunter two", desk.text(word));
    // Neither does anything that reads the screen see it: a dot for each letter.
    for (desk.page.nodes) |node| {
        try testing.expect(std.mem.find(u8, node.text, "hunter") == null);
        for (node.runs) |run| try testing.expect(std.mem.find(u8, run.text, "hunter") == null);
    }
    for (desk.page.nodes) |node| if (node.part == .words and std.mem.eql(u8, node.name, "Secret")) {
        try testing.expectEqualStrings("\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}", node.runs[0].text);
    };
}

test "Enter submits what is right, and says nothing when it is not" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setPattern("[A-Z]{4}");
    made.setAllow("a-zA-Z");
    made.max_length = 6;
    const code = try desk.field("Code", made);
    try desk.click(try desk.placeOf(code, 0));
    const calm = (try desk.page.node("Code")).border_color;

    // An empty field is not wrong yet, but nothing is submitted either.
    try testing.expect(!holds(try desk.hit(.enter), .submit, code));
    _ = try desk.write("AB");
    try testing.expect(!holds(try desk.hit(.enter), .submit, code));
    const wrong = (try desk.page.node("Code")).border_color;
    try testing.expect(!std.meta.eql(calm, wrong));
    try testing.expectEqual(desk.page.theme.danger, wrong);
    // A digit is not one of its letters, and never more than six.
    _ = try desk.write("1C2D");
    try testing.expectEqualStrings("ABCD", desk.text(code));
    try testing.expectEqual(calm, (try desk.page.node("Code")).border_color);
    try testing.expect(holds(try desk.hit(.enter), .submit, code));
    _ = try desk.write("EFGH");
    try testing.expectEqualStrings("ABCDEF", desk.text(code));
}

test "a chat's line is empty again once what was said has been read" {
    var desk = try Desk.init();
    defer desk.deinit();
    const line = try desk.field("Line", .{ .clear_on_submit = true });
    try desk.click(try desk.placeOf(line, 0));
    _ = try desk.write("hello");
    const said = try desk.hit(.enter);
    try testing.expect(holds(said, .submit, line));
    // The rows and the scripts read it first (`stack.drain`).
    try testing.expectEqualStrings("hello", desk.text(line));
    desk.page.instance.view.clearSubmitted();
    try testing.expectEqualStrings("", desk.text(line));
    // Over a menu the next line may follow at once.
    try testing.expectEqual(line, desk.typing_in());
    _ = try desk.write("again");
    try testing.expectEqualStrings("again", desk.text(line));
}

test "Tab goes from field to field, and a letter then takes the place of what is there" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setText("first");
    const first = try desk.field("First", made);
    made.setText("second");
    const second = try desk.field("Second", made);
    var done = components.Button{ .anchor = .bottom_left, .pivot = .bottom_left };
    done.setLabel("Done");
    const button = try desk.page.add("Done", desk.page.root, done);
    _ = try desk.page.layOut();

    try desk.click(try desk.placeOf(first, 0));
    _ = try desk.hit(.tab);
    try testing.expectEqual(second, desk.typing_in());
    try testing.expectEqualStrings("second", desk.chosen(second));
    _ = try desk.write("2");
    try testing.expectEqualStrings("2", desk.text(second));
    // To the button, where nobody types, and back again.
    _ = try desk.hit(.tab);
    try testing.expectEqual(null_entity, desk.typing_in());
    try testing.expectEqual(button, desk.page.instance.focus);
    _ = try desk.page.frame(.{ .up = true, .is_arrows = true });
    try testing.expectEqual(second, desk.typing_in());
    _ = try desk.shift(.tab);
    try testing.expectEqual(first, desk.typing_in());
    // In a field of one line the arrows up and down walk on, as in any menu.
    _ = try desk.hit(.down);
    try testing.expectEqual(second, desk.typing_in());
    _ = try desk.hit(.escape);
    try testing.expectEqual(null_entity, desk.typing_in());
    try testing.expectEqual(second, desk.page.instance.focus);
    // W, A, S, D and a pad only bring the focus; accept is what types.
    _ = try desk.page.frame(.{ .up = true });
    try testing.expectEqual(first, desk.page.instance.focus);
    try testing.expectEqual(null_entity, desk.typing_in());
    _ = try desk.page.frame(.{ .accept = true });
    try testing.expectEqual(first, desk.typing_in());
    try testing.expectEqual(@as(usize, 5), desk.caret(first));
}

test "two presses choose the word, three the line, and a drag what it goes over" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setText("one two three");
    const name = try desk.field("Name", made);
    const at = try desk.placeOf(name, 5);
    try desk.click(at);
    try testing.expectEqualStrings("", desk.chosen(name));
    try desk.click(at);
    try testing.expectEqualStrings("two", desk.chosen(name));
    try desk.click(at);
    try testing.expectEqualStrings("one two three", desk.chosen(name));
    try desk.click(at);
    try testing.expectEqualStrings("", desk.chosen(name));

    // Shift goes on from where the caret is.
    const end = try desk.placeOf(name, 13);
    try desk.page.wait(40);
    _ = try desk.page.frame(.{ .pointer = end, .pointer_moved = true, .click = true, .held = true, .shift = true });
    _ = try desk.page.frame(.{ .pointer = end });
    try testing.expectEqualStrings("wo three", desk.chosen(name));

    try desk.page.wait(40);
    const from = try desk.placeOf(name, 4);
    const to = try desk.placeOf(name, 9);
    _ = try desk.page.frame(.{ .pointer = from, .pointer_moved = true, .click = true, .held = true });
    _ = try desk.page.frame(.{ .pointer = to, .pointer_moved = true, .held = true });
    try testing.expectEqualStrings("two t", desk.chosen(name));
    // Off the field it goes on, and past the first letter there is no more.
    _ = try desk.page.frame(.{ .pointer = .{ 0, 700 }, .pointer_moved = true, .held = true });
    try testing.expectEqualStrings("one ", desk.chosen(name));
    _ = try desk.page.frame(.{ .pointer = .{ 0, 700 } });
    try testing.expectEqual(name, desk.typing_in());
    try testing.expectEqualStrings("one ", desk.chosen(name));
}

test "a line too long for its field is moved so that the caret is in sight" {
    var desk = try Desk.init();
    defer desk.deinit();
    const name = try desk.field("Name", .{});
    try desk.click(try desk.placeOf(name, 0));
    _ = try desk.write("The quick brown fox jumps over the lazy dog, and then it does so once more.");
    const box = try desk.page.node("Name");
    const end = desk.part(.caret).?.rect;
    try testing.expect(end.x >= box.content.x and end.right() <= box.content.right() + 0.5);
    try testing.expect(desk.part(.words).?.runs[0].x < 0);
    _ = try desk.hit(.home);
    const begin = desk.part(.caret).?.rect;
    try testing.expectEqual(box.content.x, begin.x);
    try testing.expectEqual(@as(f32, 0), desk.part(.words).?.runs[0].x);
    // Nobody types there any more: it is read from its beginning.
    _ = try desk.hit(.end);
    try testing.expect(desk.part(.words).?.runs[0].x < 0);
    _ = try desk.hit(.escape);
    try testing.expectEqual(@as(f32, 0), desk.part(.words).?.runs[0].x);
    try testing.expectEqual(null, desk.part(.caret));
}

test "many lines: Enter makes one, up and down keep their place, and the page follows" {
    var desk = try Desk.init();
    defer desk.deinit();
    const note = try desk.field("Note", .{ .multiline = true, .size = .{ 300, 140, 0, 0 } });
    try desk.click(try desk.placeOf(note, 0));
    _ = try desk.write("abcdef");
    try testing.expect(!holds(try desk.hit(.enter), .submit, note));
    _ = try desk.write("gh");
    _ = try desk.hit(.enter);
    _ = try desk.write("abcdef");
    try testing.expectEqualStrings("abcdef\ngh\nabcdef", desk.text(note));
    // Up through the short line and on to where the walk began.
    _ = try desk.hit(.up);
    try testing.expectEqual(@as(usize, 9), desk.caret(note));
    _ = try desk.hit(.up);
    try testing.expectEqual(@as(usize, 6), desk.caret(note));
    _ = try desk.hit(.home);
    _ = try desk.hit(.down);
    try testing.expectEqual(@as(usize, 7), desk.caret(note));
    _ = try desk.control(.end);
    try testing.expectEqual(@as(usize, 16), desk.caret(note));
    try testing.expect(holds(try desk.control(.enter), .submit, note));

    for (0..12) |_| _ = try desk.hit(.enter);
    const box = try desk.page.node("Note");
    const below = desk.part(.caret).?.rect;
    try testing.expect(below.y >= box.content.y - 0.5 and below.bottom() <= box.content.bottom() + 0.5);
    try testing.expect(desk.part(.scroll_thumb) != null);
    // The wheel leaves the caret behind; the next letter brings it back.
    _ = try desk.page.frame(.{ .pointer = .{ box.rect.x + 20, box.rect.y + 20 }, .wheel = 20 });
    for (0..60) |_| _ = try desk.page.frame(.{ .pointer = .{ box.rect.x + 20, box.rect.y + 20 } });
    try testing.expectEqual(@as(f64, 0), desk.page.instance.view.areas.get(note).?.y.offset);
    _ = try desk.write("z");
    try testing.expect(desk.page.instance.view.areas.get(note).?.y.offset > 0);
    _ = try desk.keys(.{ .pressed = .initOne(.page_up) });
    const above = desk.part(.caret).?.rect;
    try testing.expect(above.y >= box.content.y - 0.5 and above.bottom() <= box.content.bottom() + 0.5);
}

test "in Hebrew the arrows go the way they point, and the caret begins at the right" {
    var desk = try Desk.init();
    defer desk.deinit();
    const name = try desk.field("Name", .{});
    try desk.click(try desk.placeOf(name, 0));
    // Shin, lamed, vav, mem.
    _ = try desk.write("\u{5E9}\u{5DC}\u{5D5}\u{5DD}");
    const box = try desk.page.node("Name");
    const end = desk.part(.caret).?.rect.x;
    const run = desk.part(.words).?.runs[0];
    try testing.expectEqualStrings("\u{5DD}\u{5D5}\u{5DC}\u{5E9}", run.text);
    // The line stands at the right, its end at its left.
    try testing.expect(@abs(box.content.x + run.x + run.w - box.content.right()) <= 3);
    try testing.expect(end < box.content.x + run.x + 2);
    _ = try desk.hit(.right);
    try testing.expect(desk.part(.caret).?.rect.x > end);
    try testing.expectEqual(@as(usize, 6), desk.caret(name));
    _ = try desk.hit(.left);
    try testing.expectEqual(@as(usize, 8), desk.caret(name));
    _ = try desk.hit(.backspace);
    try testing.expectEqualStrings("\u{5E9}\u{5DC}\u{5D5}", desk.text(name));
}

test "what an input method has so far is drawn with a line under it, and is no text yet" {
    var desk = try Desk.init();
    defer desk.deinit();
    const name = try desk.field("Name", .{});
    try desk.click(try desk.placeOf(name, 0));
    _ = try desk.write("ab");
    const view = &desk.page.instance.view;
    try view.typed().?.edit.compose("kana", 0, 4);
    view.touch();
    _ = try desk.page.layOut();
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("abkana", desk.drawn(&buffer));
    try testing.expect(desk.part(.underline) != null);
    try testing.expectEqualStrings("ab", desk.text(name));
    // Its keys are its own: Enter chooses a word there and submits nothing here.
    try testing.expect(!holds(try desk.hit(.enter), .submit, name));
    try view.typed().?.edit.compose("", 0, 0);
    _ = try desk.write("\u{4EEE}\u{540D}");
    try testing.expectEqualStrings("ab\u{4EEE}\u{540D}", desk.text(name));
    try testing.expectEqual(null, desk.part(.underline));
}

test "the caret comes and goes with no layout, and stands while somebody types" {
    var desk = try Desk.init();
    defer desk.deinit();
    const name = try desk.field("Name", .{});
    try desk.click(try desk.placeOf(name, 0));
    const stats = &desk.page.instance.view.stats;
    // The pointer leaves.
    _ = try desk.keys(.{});
    const passes = stats.passes;
    var shown: usize = 0;
    for (0..128) |_| {
        _ = try desk.keys(.{});
        if (desk.part(.caret).?.color[3] > 0) shown += 1;
    }
    try testing.expect(shown > 48 and shown < 80);
    try testing.expectEqual(passes, stats.passes);
    for (0..100) |_| {
        _ = try desk.write("x");
        try testing.expect(desk.part(.caret).?.color[3] > 0);
    }
    try testing.expectEqual(@as(usize, 100), desk.text(name).len);
}

test "a field that is off, or in a list's row, is read and not typed in" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{ .enabled = false };
    made.setText("closed");
    const name = try desk.field("Name", made);
    const box = try desk.page.node("Name");
    try testing.expect(!box.focusable);
    try desk.click(.{ box.rect.x + 40, box.rect.y + box.rect.h / 2 });
    try testing.expectEqual(null_entity, desk.typing_in());
    _ = try desk.write("x");
    try testing.expectEqualStrings("closed", desk.text(name));

    // Switched off while somebody types.
    if (desk.page.instance.world.getComponentMut(name, TextField)) |field| field.enabled = true;
    _ = try desk.page.layOut();
    try desk.click(.{ box.rect.x + 40, box.rect.y + box.rect.h / 2 });
    try testing.expectEqual(name, desk.typing_in());
    if (desk.page.instance.world.getComponentMut(name, TextField)) |field| field.enabled = false;
    _ = try desk.write("x");
    try testing.expectEqual(null_entity, desk.typing_in());
    try testing.expectEqualStrings("closed", desk.text(name));

    _ = try desk.page.fill("things", 3);
    const list = try desk.page.list("List", "things", 300, 300);
    if (desk.page.instance.world.getComponentMut(list, components.List)) |changed| changed.offset = .{ 600, 0, 0, 0 };
    const template = try desk.page.add("Row", list, components.Panel{ .size = .{ 100, 50, 0, 0 }, .height_mode = .pixels });
    var inner = TextField{ .size = .{ 200, 0, 0, 0 } };
    inner.setText("{item.name}");
    _ = try desk.page.add("Inner", template, inner);
    _ = try desk.page.frame(.{});
    const first = try desk.page.node("Inner");
    try testing.expectEqualStrings("Thing 1", first.text);
    try desk.click(.{ first.rect.x + 20, first.rect.y + first.rect.h / 2 });
    try testing.expectEqual(null_entity, desk.typing_in());
}

test "{Name.value}, {Name.length} and {Name.valid} are what stands in it" {
    var desk = try Desk.init();
    defer desk.deinit();
    var made = TextField{};
    made.setPattern("\\w{3,}");
    const name = try desk.field("Name", made);
    try desk.click(try desk.placeOf(name, 0));
    _ = try desk.write("ab");
    var theirs = names_mod.Names{ .sources = .{}, .own = .{ .world = &desk.page.instance.world, .view = &desk.page.instance.view, .tables = &desk.page.store } };
    var buffer: [words.value_room]u8 = undefined;
    try testing.expectEqualStrings("ab", theirs.outside().find("Name.value", &buffer).?.text);
    try testing.expectEqual(@as(f64, 2), theirs.outside().find("Name.length", &buffer).?.number);
    try testing.expectEqual(false, theirs.outside().find("Name.valid", &buffer).?.boolean);
    _ = try desk.write("c");
    try testing.expectEqual(true, theirs.outside().find("Name.valid", &buffer).?.boolean);
}

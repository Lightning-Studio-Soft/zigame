//! A text being typed: `src/ui/edit.zig`.
const std = @import("std");
const edit_mod = @import("edit.zig");

const Edit = edit_mod.Edit;
const Rules = edit_mod.Rules;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const one_line = Rules{};
const page = Rules{ .is_multiline = true };

/// Type `text` as a person does, a letter at a time.
fn typed(edit: *Edit, text: []const u8, rules: Rules) !void {
    var letters = (try std.unicode.Utf8View.init(text)).iterator();
    while (letters.nextCodepointSlice()) |letter| _ = try edit.insert(letter, rules);
}

/// The text with `|` where the caret is and `[` where what is chosen began.
fn expectShown(edit: *const Edit, wanted: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const text = edit.getText();
    for (0..text.len + 1) |index| {
        if (edit.hasChosen() and index == edit.anchor) try writer.writeByte('[');
        if (index == edit.caret.index) try writer.writeByte('|');
        if (index < text.len) try writer.writeByte(text[index]);
    }
    try expectEqualStrings(wanted, writer.buffered());
}

test "letters go in at the caret and in place of what is chosen" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    try typed(&edit, "sword", one_line);
    try expectShown(&edit, "sword|");
    edit.moveTo(.{ .index = 0 }, false);
    try expect(try edit.insert("a ", one_line));
    try expectShown(&edit, "a |sword");
    edit.choose(2, 7);
    try expectEqualStrings("sword", edit.chosenText());
    _ = try edit.insert("é", one_line);
    try expectShown(&edit, "a é|");
    edit.chooseAll();
    try expect(try edit.erase(.back, .letter, .{ 0, 0 }));
    try expectShown(&edit, "|");
    try expect(!try edit.erase(.back, .letter, .{ 0, 0 }));
}

test "backspace and delete take a letter as a person counts it, a word, or the rest of the line" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    // An e with its accent beside it, and a family of three: a letter each.
    try edit.setText("ne\u{301}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", one_line);
    _ = try edit.erase(.back, .letter, .{ 0, 0 });
    try expectEqualStrings("ne\u{301}", edit.getText());
    _ = try edit.erase(.back, .letter, .{ 0, 0 });
    try expectEqualStrings("n", edit.getText());
    // A point under a Hebrew letter is a sign of its own.
    try edit.setText("\u{5E9}\u{5B8}", one_line);
    _ = try edit.erase(.back, .letter, .{ 0, 0 });
    try expectEqualStrings("\u{5E9}", edit.getText());

    try edit.setText("the old mill\nburns", page);
    edit.moveTo(.{ .index = 8 }, false);
    _ = try edit.erase(.back, .word, .{ 0, 12 });
    try expectShown(&edit, "the |mill\nburns");
    _ = try edit.erase(.forward, .line, .{ 0, 8 });
    try expectShown(&edit, "the |\nburns");
    _ = try edit.erase(.forward, .letter, .{ 0, 4 });
    try expectShown(&edit, "the |burns");
    _ = try edit.erase(.back, .line, .{ 0, 9 });
    try expectShown(&edit, "|burns");
    _ = try edit.erase(.forward, .word, .{ 0, 5 });
    try expectShown(&edit, "|");
}

test "a word typed is one step back, and what was taken away comes back in one" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    try typed(&edit, "two words", one_line);
    try expect(try edit.undo());
    try expectShown(&edit, "two |");
    try expect(try edit.undo());
    try expectShown(&edit, "|");
    try expect(!try edit.undo());
    try expect(try edit.redo());
    try expect(try edit.redo());
    try expectShown(&edit, "two words|");
    try expect(!try edit.redo());

    for (0..3) |_| _ = try edit.erase(.back, .letter, .{ 0, 0 });
    try expectShown(&edit, "two wo|");
    _ = try edit.undo();
    try expectShown(&edit, "two words|");
    // Something else typed: what was undone is gone for good.
    try typed(&edit, "!", one_line);
    try expect(!try edit.redo());
    // A caret put elsewhere begins a step of its own, there and back.
    edit.moveTo(.{ .index = 3 }, false);
    try typed(&edit, "x", one_line);
    edit.moveTo(.{ .index = 4 }, false);
    try typed(&edit, "y", one_line);
    _ = try edit.undo();
    try expectShown(&edit, "twox| words!");
    // What was chosen when it was replaced is chosen again.
    edit.choose(5, 10);
    try typed(&edit, "ab", one_line);
    try expectShown(&edit, "twox ab|!");
    _ = try edit.undo();
    try expectShown(&edit, "twox [words|!");
}

test "a field lets in what its rules say, whoever types or pastes it" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    _ = try edit.insert("12a-3", .{ .allow = "0-9" });
    try expectEqualStrings("123", edit.getText());
    try expect(!try edit.insert("x", .{ .allow = "0-9" }));
    // Five letters, an accent beside its letter among them.
    try edit.setText("", one_line);
    _ = try edit.insert("ae\u{301}bcdefg", .{ .max_length = 5 });
    try expectEqualStrings("ae\u{301}bcd", edit.getText());
    try expect(!try edit.insert("z", .{ .max_length = 5 }));
    try expect(try edit.insert("\u{301}", .{ .max_length = 5 }));
    // In place of two letters there is room for two.
    edit.choose(0, 4);
    _ = try edit.insert("xyz", .{ .max_length = 5 });
    try expectEqualStrings("xybcd\u{301}", edit.getText());
    // One line stays one; a page keeps its lines, however the system ends them.
    try edit.setText("", one_line);
    _ = try edit.insert("a\r\nb\tc\x07\u{202E}d\xFF", one_line);
    try expectEqualStrings("a b cd", edit.getText());
    try edit.setText("", page);
    _ = try edit.insert("a\r\nb\rc", page);
    try expectEqualStrings("a\nb\nc", edit.getText());
    // More than a field holds is cut between two letters.
    const long: [edit_mod.max_bytes / 2]([2]u8) = @splat("é".*);
    try edit.setText("x", one_line);
    _ = try edit.insert(std.mem.asBytes(&long), one_line);
    try expectEqual(edit_mod.max_bytes - 1, edit.getText().len);
    try expect(std.unicode.utf8ValidateSlice(edit.getText()));
}

/// A man, a woman and a girl, joined: five characters, and one letter to a person.
const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";

test "delete inside a family emoji in a field that is full takes all of it or nothing" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    const one = Rules{ .max_length = 1 };
    for (0..family.len + 1) |index| for ([_]Edit.Side{ .back, .forward }) |way| {
        try edit.setText("", one);
        try expect(try edit.insert(family, one));
        edit.moveTo(.{ .index = index }, false);
        const is_gone = try edit.erase(way, .letter, .{ 0, 0 });
        try expectEqualStrings(if (is_gone) "" else family, edit.getText());
        // From before it Delete takes it, from behind it Backspace: there is nothing between.
        try expectEqual((way == .forward) == (index == 0), is_gone);
        if (is_gone) try expect(try edit.undo());
        try expectEqualStrings(family, edit.getText());
        // Half of it cannot be chosen either.
        edit.choose(index, family.len);
        try expectEqualStrings(if (index == 0) family else "", edit.chosenText());
    };
    // A man and a joiner typed before the woman who is there make a couple, with the caret
    // behind both: Backspace takes the couple, and the way back and on again ends there too.
    try edit.setText("\u{1F469}!", one_line);
    edit.moveTo(.{ .index = 0 }, false);
    _ = try edit.insert("\u{1F468}\u{200D}", one_line);
    try expectShown(&edit, "\u{1F468}\u{200D}\u{1F469}|!");
    _ = try edit.undo();
    try expectShown(&edit, "|\u{1F469}!");
    _ = try edit.redo();
    try expectShown(&edit, "\u{1F468}\u{200D}\u{1F469}|!");
    _ = try edit.erase(.back, .letter, .{ 0, 0 });
    try expectShown(&edit, "|!");
}

test "a part of an emoji pasted into a field takes the room of what is seen of it" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    const one = Rules{ .max_length = 1, .is_multiline = true };
    // Cut off behind the man: nobody sees the joiner that is left, and it joins nothing here.
    try expect(try edit.insert("\u{200D}\u{1F469}", one));
    try expectEqualStrings("\u{1F469}", edit.getText());
    try expect(!try edit.insert("\u{1F467}", one));
    // Behind the letter it belongs to it is the rest of that letter, in a full field too.
    try expect(try edit.insert("\u{200D}\u{1F467}", one));
    try expectEqualStrings("\u{1F469}\u{200D}\u{1F467}", edit.getText());
    try expect(!try edit.insert("\u{1F467}", one));
    // So is a flag's second sign, and a third one is the next flag's.
    try edit.setText("\u{1F1EB}", one);
    try expect(try edit.insert("\u{1F1F7}\u{1F1E9}", one));
    try expectEqualStrings("\u{1F1EB}\u{1F1F7}", edit.getText());
    // An accent that has no letter under it is seen, and counts as one.
    try edit.setText("\u{301}ab", .{ .max_length = 2 });
    try expectEqualStrings("\u{301}a", edit.getText());
    // On a new line there is nothing to join either, however the line came.
    for ([_][2][]const u8{ .{ "a\n", "" }, .{ "a", "\n" }, .{ "a", "\r" } }) |line| {
        try edit.setText(line[0], page);
        _ = try edit.insert(line[1], page);
        try expect(try edit.insert("\u{200D}\u{1F469}\u{1F469}", .{ .max_length = 3, .is_multiline = true }));
        try expectEqualStrings("a\n\u{1F469}", edit.getText());
    }
    try edit.setText("a\r\u{200D}\u{1F469}\u{1F469}", .{ .max_length = 3, .is_multiline = true });
    try expectEqualStrings("a\n\u{1F469}", edit.getText());
    // What a script writes is cut the same way.
    try edit.setText("\u{FE0F}\u{200D}\u{1F469}!", one);
    try expectEqualStrings("\u{1F469}", edit.getText());
}

test "what a script writes is taken as it is, and there is no way back past it" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    try typed(&edit, "abc", one_line);
    const before = edit.changes;
    try edit.setText("abc", .{ .allow = "0-9" });
    try expectEqual(before, edit.changes);
    try edit.setText("any thing", .{ .allow = "0-9", .max_length = 3 });
    try expectShown(&edit, "any|");
    try expect(!try edit.undo());
}

test "only so many steps are remembered, and the text is right after any of them" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    for (0..600) |index| {
        edit.moveTo(.{ .index = 0 }, false);
        _ = try edit.insert(&.{@intCast('a' + index % 26)}, one_line);
    }
    try expectEqual(@as(usize, 600), edit.getText().len);
    var steps: usize = 0;
    while (try edit.undo()) steps += 1;
    try expectEqual(@as(usize, 256), steps);
    try expectEqual(@as(usize, 600 - 256), edit.getText().len);
    while (try edit.redo()) {}
    try expectEqual(@as(usize, 600), edit.getText().len);
}

test "what an input method has so far is beside the text and no part of it" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    try typed(&edit, "a", one_line);
    const changes = edit.changes;
    try edit.compose("にほん", 1, 2);
    try expect(edit.isComposing());
    try expectEqual([2]usize{ 3, 9 }, .{ edit.composition.start, edit.composition.end });
    try expectEqualStrings("a", edit.getText());
    try expectEqual(changes, edit.changes);
    _ = try edit.insert("日本", one_line);
    try expect(!edit.isComposing());
    try expectEqualStrings("a日本", edit.getText());
    // A length past its end, and bytes that are no text.
    try edit.compose("ab", 9, 9);
    try expectEqual([2]usize{ 2, 2 }, .{ edit.composition.start, edit.composition.end });
    try edit.compose("\xff", 0, 1);
    try expect(!edit.isComposing());
}

test "a copy of a text is all of it: the words, the caret, what is chosen and the way back" {
    var edit = Edit.init(allocator);
    defer edit.deinit();
    try typed(&edit, "two words", one_line);
    edit.moveTo(.{ .index = 4, .lean = .after }, true);
    var copy = try edit.copy();
    defer copy.deinit();
    try edit.setText("none", one_line);
    try expect(!try edit.undo());
    try expectShown(&copy, "two |words[");
    try expect(try copy.undo());
    try expectShown(&copy, "two |");
    try expect(try copy.redo());
    try expectShown(&copy, "two words|");
}

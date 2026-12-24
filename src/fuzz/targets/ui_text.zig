//! Fuzz target: a text field of a screen under any keys (docs/UI.md -> "Typing").
//! The first two lines are what a screen's file says of it, `allow` and `pattern`;
//! the rest is typed, and says as it goes which keys come between: a walk, a click,
//! something chosen, erased, taken back, half typed.
//!
//! Whatever comes, the text stays text and as long as the field allows, only what is
//! allowed is typed into it, the caret stands between two letters, and every step
//! leads back to an empty field and here again.
//!
//! What was typed is then a rich text's line ("Rich text"): each letter of it has one
//! look, and with its brackets doubled, as a value in such a line has them, no mark is
//! left in it.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const edit_mod = @import("../../ui/edit.zig");
const field_shape = @import("../../ui/field_shape.zig");
const font_metrics = @import("../../ui/font_metrics.zig");
const graphemes = @import("../../ui/graphemes.zig");
const rich = @import("../../ui/rich.zig");
const text_rules = @import("../../ui/text_rules.zig");

const Allocator = std.mem.Allocator;
const Edit = edit_mod.Edit;
const Shape = field_shape.Shape;

/// Fewer than the steps a field remembers, so all of them lead back.
const max_keys: usize = 200;

pub const target = fuzz.Target{
    .name = "ui_text",
    .format = .text,
    .run = runText,
    .max_input_bytes = 4096,
    .dictionary = &.{ "a-z", "^<>", "\\w{3,16}", "\\d", "[^a]*", "{2,5}", "|", "\u{5e9}\u{5dc}\u{5d5}\u{5dd}", "e\u{301}", "\u{1f468}\u{200d}\u{1f469}", "\r\n", "\u{202e}", "[b]", "[/]", "[link=a]", "[size=9]", "[icon=a.png]", "[[", "[/color]" },
};

/// What stands in a field right after a key.
const Held = struct {
    edit: *Edit,
    rules: edit_mod.Rules,

    fn check(self: *const Held) !void {
        const text = self.edit.getText();
        if (!std.unicode.utf8ValidateSlice(text)) return common.oracle("ui_text: what is typed is no text any more", text, "");
        if (text.len > edit_mod.max_bytes) return common.oracle("ui_text: a field holds more than it may", "", "");
        if (self.rules.max_length != 0 and graphemes.count(text) > self.rules.max_length) return common.oracle("ui_text: more letters than max_length", text, "");
        if (!self.rules.is_multiline and std.mem.indexOfScalar(u8, text, '\n') != null) return common.oracle("ui_text: a second line in a field of one", text, "");
        for ([_]usize{ self.edit.caret.index, self.edit.anchor }) |index| {
            if (index != graphemes.boundaryAt(text, index)) return common.oracle("ui_text: the caret is inside a letter", text, "");
        }
        var index: usize = 0;
        while (index < text.len) {
            const found = graphemes.decode(text, index);
            index += found.length;
            if (found.letter == '\n' or graphemes.isMark(found.letter)) continue;
            if (!text_rules.allows(self.rules.allow, found.letter)) return common.oracle("ui_text: a letter that is not allowed", text, self.rules.allow);
        }
    }
};

fn runText(allocator: Allocator, input: []const u8) anyerror!void {
    var lines = std.mem.splitScalar(u8, input, '\n');
    const allow = lines.next() orelse "";
    const pattern = lines.next() orelse "";
    const typed = lines.rest();
    // A screen's file is text, and its rules with it.
    if (!std.unicode.utf8ValidateSlice(allow) or !std.unicode.utf8ValidateSlice(pattern)) return error.NoRules;
    if (text_rules.problem(pattern) == null and text_rules.shortest(pattern) > text_rules.max_steps) return common.oracle("ui_text: a pattern wants more letters than it has steps", pattern, "");

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var edit = Edit.init(allocator);
    defer edit.deinit();
    const held = Held{ .edit = &edit, .rules = .{ .allow = allow, .max_length = typed.len % 64, .is_multiline = typed.len & 1 == 1 } };
    const look = field_shape.Look{
        .metrics = font_metrics.builtin(false, false),
        .size = 24,
        .width = @floatFromInt(40 + typed.len % 300),
        .wraps = held.rules.is_multiline,
        .mask = if (typed.len % 5 == 4) "\u{2022}" else "",
        .align_x = if (typed.len % 3 == 0) 0.5 else null,
        .caret = 2,
    };

    var index: usize = 0;
    var keys: usize = 0;
    while (index < typed.len and keys < max_keys) : (keys += 1) {
        const key = typed[index];
        const next = @min(index + 1 + key / 16, typed.len);
        _ = arena.reset(.retain_capacity);
        try press(arena.allocator(), &held, key, typed[index..next], look);
        try held.check();
        _ = text_rules.matches(pattern, edit.getText());
        index = next;
    }
    try edit.compose("", 0, 0);

    const last = try allocator.dupe(u8, edit.getText());
    defer allocator.free(last);
    while (try edit.redo()) try held.check();
    const whole = try allocator.dupe(u8, edit.getText());
    defer allocator.free(whole);
    while (try edit.undo()) try held.check();
    if (edit.getText().len != 0) return common.oracle("ui_text: the first step back is not an empty field", edit.getText(), last);
    while (try edit.redo()) {}
    if (!std.mem.eql(u8, edit.getText(), whole)) return common.oracle("ui_text: the steps on do not lead back here", edit.getText(), whole);
    _ = arena.reset(.retain_capacity);
    try marks(arena.allocator(), typed);
}

/// A line with whatever marks are in it, and the same one as a value.
fn marks(arena: Allocator, line: []const u8) !void {
    var faults: std.ArrayList(rich.Fault) = .empty;
    const found = try rich.read(arena, line, &faults);
    var at: usize = 0;
    for (found.spans) |span| {
        if (span.start != at or span.end <= span.start) return common.oracle("ui_text: letters of a rich text have no look, or two", line, "");
        if (span.look.link > found.links.len) return common.oracle("ui_text: a link of a rich text leads nowhere", line, "");
        at = span.end;
    }
    if (at != found.words.len) return common.oracle("ui_text: the end of a rich text has no look", line, "");

    const doubled = try std.mem.replaceOwned(u8, arena, line, "[", "[[");
    const value = try rich.read(arena, doubled, null);
    if (value.spans.len > 1 or !std.mem.eql(u8, value.words, line)) return common.oracle("ui_text: a value brings marks of its own", line, value.words);
}

/// One key, by a byte of what is typed: most of them type.
fn press(arena: Allocator, held: *const Held, key: u8, text: []const u8, look: field_shape.Look) !void {
    const edit = held.edit;
    const shape = try Shape.of(arena, edit.getText(), look);
    const caret = edit.caret;
    const keeps = key & 0x20 == 0;
    switch (key % 16) {
        0 => _ = try edit.erase(.back, .letter, .{ 0, 0 }),
        1 => _ = try edit.erase(.forward, .letter, .{ 0, 0 }),
        2 => _ = try edit.erase(.back, .word, .{ 0, 0 }),
        3 => _ = try edit.erase(if (keeps) .back else .forward, .line, shape.ends(caret)),
        4 => edit.moveTo(try shape.beside(arena, caret, .left), keeps),
        5 => edit.moveTo(try shape.beside(arena, caret, .right), keeps),
        6 => edit.moveTo(try shape.beyond(arena, caret, if (keeps) 1 else -1, @floatFromInt(key)), keeps),
        7 => edit.moveTo(try shape.nearest(arena, @as(f32, @floatFromInt(key)) * 3, @as(f32, @floatFromInt(text.len)) * 9), keeps),
        8 => _ = try edit.undo(),
        9 => _ = try edit.redo(),
        10 => try edit.compose(text, key % 3, key % 5),
        11 => edit.moveTo(.{ .index = if (keeps) graphemes.previousWord(edit.getText(), caret.index) else graphemes.nextWord(edit.getText(), caret.index) }, keeps),
        12 => {
            const word = graphemes.wordAround(edit.getText(), caret.index);
            edit.choose(word[0], word[1]);
        },
        else => _ = try edit.insert(text, held.rules),
    }
    try inPlace(arena, edit, look);
}

/// The text with what is half typed, as it is drawn: every letter has a place, and
/// the caret is in the field.
fn inPlace(arena: Allocator, edit: *const Edit, look: field_shape.Look) !void {
    const shown = try field_shape.Shown.of(arena, edit);
    const shape = try Shape.of(arena, shown.text, look);
    const place = try shape.place(arena, shown.caret);
    if (place.line >= shape.lines.len or !std.math.isFinite(place.x) or place.x < 0 or place.x > shape.width) return common.oracle("ui_text: the caret is out of the field", shown.text, "");
    var boxes: std.ArrayList(field_shape.Stretch) = .empty;
    const chosen = edit.chosen();
    for (shape.lines, 0..) |*line, number| {
        if (line.start > line.stop or line.stop > line.next or line.next > shown.text.len) return common.oracle("ui_text: a line is not in the text", shown.text, "");
        if (shown.composed[0] == shown.composed[1]) try shape.stretches(arena, number, chosen[0], chosen[1], &boxes);
    }
    for (boxes.items) |box| if (!std.math.isFinite(box.x + box.w) or box.w < 0) return common.oracle("ui_text: what is chosen has no place", shown.text, "");
}

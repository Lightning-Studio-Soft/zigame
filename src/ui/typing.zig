//! **What a keyboard and a pointer do to the field that is typed in** (docs/UI.md
//! -> "Typing"): the keys every text field has, on every system, and the letters
//! under the pointer.
//!
//! `interact.zig` says which field that is and tells the screen what came of it.
const std = @import("std");
const components = @import("../components/mod.zig");
const edit_mod = @import("edit.zig");
const field_layout = @import("field_layout.zig");
const field_shape = @import("field_shape.zig");
const font_metrics = @import("font_metrics.zig");
const graphemes = @import("graphemes.zig");
const layout = @import("layout.zig");
const view_mod = @import("view.zig");

const Edit = edit_mod.Edit;
const Shape = field_shape.Shape;
const TextField = components.TextField;
const Error = error{OutOfMemory};

/// The keys a field knows besides the ones that type.
pub const Key = enum { left, right, up, down, home, end, page_up, page_down, backspace, delete, enter, tab, escape, a, c, v, x, y, z };

/// One frame of the keyboard, for the field that is typed in.
pub const Keys = struct {
    /// Went down in this frame, or was held long enough to count again.
    pressed: std.EnumSet(Key) = .empty,
    shift: bool = false,
    /// Ctrl, and the Command key of a Mac.
    control: bool = false,
    command: bool = false,
    /// Alt, by which a Mac goes from word to word.
    option: bool = false,
    /// What was typed or pasted, and what an input method has so far.
    text: []const u8 = "",
    /// What was copied last, where no system's clipboard can be asked.
    kept: []const u8 = "",

    pub fn isEmpty(self: *const Keys) bool {
        return self.text.len == 0 and self.pressed.count() == 0;
    }
};

/// What came of it.
pub const Said = struct {
    changed: bool = false,
    submitted: bool = false,
    /// Escape: the keys go back to where they were.
    left: bool = false,
    walk: ?Walk = null,

    pub const Walk = enum { next, previous, up, down };
};

/// A field and what it takes to know where its letters are.
pub const Page = struct {
    field: *const TextField,
    edit: *Edit,
    node: *const layout.Node,
    metrics: font_metrics.Metrics,
    scale: f32,
    arena: std.mem.Allocator,

    /// The text as it stands now, whatever it was when it was drawn.
    fn shape(self: *const Page) Error!Shape {
        return Shape.of(self.arena, self.edit.getText(), field_layout.lookFor(self.field, self.node, self.metrics, self.node.content.w, self.scale));
    }

    /// The letters nearest to a point on the window.
    fn at(self: *const Page, area: *const view_mod.Area, spot: [2]f32) Error!edit_mod.Caret {
        const made = try self.shape();
        const room = self.node.content;
        const dx: f32 = @floatCast(@min(area.x.offset * self.scale, @max(made.width - room.w, 0)));
        const dy: f32 = @floatCast(area.y.offset * self.scale);
        const top = if (self.field.multiline) room.y - dy else room.y + (room.h - made.line_height) / 2;
        return made.nearest(self.arena, spot[0] - room.x + dx, spot[1] - top);
    }
};

// ─── The keyboard ────────────────────────────────────────────────────────────

/// One frame of `keys`.
pub fn type_(page: *const Page, keys: *const Keys) Error!Said {
    var said = Said{};
    const edit = page.edit;
    const before = edit.changes;
    const rules = field_layout.rulesOf(page.field);
    // While an input method is at work the keys are its own.
    const is_composing = edit.isComposing();
    if (keys.text.len != 0) _ = try edit.insert(keys.text, rules);
    if (!is_composing) {
        var pressed = keys.pressed.iterator();
        while (pressed.next()) |key| try press(page, keys, key, rules, &said);
    }
    said.changed = edit.changes != before;
    return said;
}

fn press(page: *const Page, keys: *const Keys, key: Key, rules: edit_mod.Rules, said: *Said) Error!void {
    const edit = page.edit;
    // A right Alt that says Ctrl too types letters on many keyboards.
    const is_shortcut = (keys.control or keys.command) and !keys.option;
    switch (key) {
        .a => if (is_shortcut) edit.chooseAll(),
        .z => if (is_shortcut) {
            _ = if (keys.shift) try edit.redo() else try edit.undo();
        },
        .y => if (is_shortcut) {
            _ = try edit.redo();
        },
        .v => if (is_shortcut and keys.text.len == 0 and keys.kept.len != 0) {
            _ = try edit.insert(keys.kept, rules);
        },
        // What is copied goes out through the view; cutting takes it away.
        .x => if (is_shortcut and edit.hasChosen() and !page.field.password) {
            _ = try edit.erase(.back, .letter, .{ 0, 0 });
        },
        .c => {},
        .backspace => try erase(page, keys, .back),
        .delete => try erase(page, keys, .forward),
        .left => try sideways(page, keys, .left),
        .right => try sideways(page, keys, .right),
        .home, .end => {
            const text = edit.getText();
            const ends = if (keys.control or keys.command) [2]usize{ 0, text.len } else (try page.shape()).ends(edit.caret);
            edit.moveTo(if (key == .home) .{ .index = ends[0] } else .{ .index = ends[1], .lean = .before }, keys.shift);
        },
        .up => if (page.field.multiline) try along(page, keys, -1) else {
            said.walk = .up;
        },
        .down => if (page.field.multiline) try along(page, keys, 1) else {
            said.walk = .down;
        },
        .page_up, .page_down => if (page.field.multiline) {
            const lines = @floor(page.node.content.h / page.metrics.lineHeight(layout.drawnSize(page.node.text_size)));
            const by: isize = @intFromFloat(@max(lines - 1, 1));
            try along(page, keys, if (key == .page_up) -by else by);
        },
        .enter => if (page.field.multiline and !is_shortcut) {
            _ = try edit.insert("\n", rules);
        } else {
            said.submitted = field_layout.isRight(page.field, edit.getText());
        },
        .tab => said.walk = if (keys.shift) .previous else .next,
        .escape => said.left = true,
    }
}

fn erase(page: *const Page, keys: *const Keys, way: Edit.Side) Error!void {
    const reach: Edit.Reach = if (keys.command) .line else if (keys.control or keys.option) .word else .letter;
    // Where the words of a password end is nobody's business.
    const whole = page.field.password and reach == .word;
    const line = if (reach == .line or whole) (try page.shape()).ends(page.edit.caret) else [2]usize{ 0, 0 };
    _ = try page.edit.erase(way, if (whole) .line else reach, line);
}

fn sideways(page: *const Page, keys: *const Keys, way: field_shape.Way) Error!void {
    const edit = page.edit;
    const shape = try page.shape();
    if (keys.command) {
        const ends = shape.ends(edit.caret);
        const to_start = (way == .left) != shape.goesLeft(edit.caret);
        return edit.moveTo(if (to_start) .{ .index = ends[0] } else .{ .index = ends[1], .lean = .before }, keys.shift);
    }
    if (keys.control or keys.option) {
        const text = edit.getText();
        const is_back = (way == .left) != shape.goesLeft(edit.caret);
        if (page.field.password) return edit.moveTo(.{ .index = if (is_back) 0 else text.len }, keys.shift);
        const index = if (is_back) graphemes.previousWord(text, edit.caret.index) else graphemes.nextWord(text, edit.caret.index);
        return edit.moveTo(.{ .index = index, .lean = if (is_back) .after else .before }, keys.shift);
    }
    if (edit.hasChosen() and !keys.shift) {
        // An arrow lets go of what is chosen, at the end it points to.
        const range = edit.chosen();
        const first = edit_mod.Caret{ .index = range[0] };
        const last = edit_mod.Caret{ .index = range[1], .lean = .before };
        const from = try shape.place(page.arena, first);
        const to = try shape.place(page.arena, last);
        const is_first_left = if (from.line != to.line) from.line < to.line else from.x <= to.x;
        return edit.moveTo(if (is_first_left == (way == .left)) first else last, false);
    }
    edit.moveTo(try shape.beside(page.arena, edit.caret, way), keys.shift);
}

/// Line by line, as near as it goes to where the walk began.
fn along(page: *const Page, keys: *const Keys, by: isize) Error!void {
    const edit = page.edit;
    const shape = try page.shape();
    const x = edit.wanted orelse (try shape.place(page.arena, edit.caret)).x;
    edit.moveTo(try shape.beyond(page.arena, edit.caret, by, x), keys.shift);
    edit.wanted = x;
}

// ─── The pointer ─────────────────────────────────────────────────────────────

/// The pointer went down on the field: the caret comes there; `times` in a row
/// choose the word, then the line. `keeps` (Shift) goes on from what is chosen.
pub fn point(page: *const Page, area: *const view_mod.Area, to: [2]f32, times: u8, keeps: bool) Error!void {
    const edit = page.edit;
    const caret = try page.at(area, to);
    switch (times) {
        0, 1 => edit.moveTo(caret, keeps),
        2 => {
            const word = if (page.field.password) [2]usize{ 0, edit.getText().len } else graphemes.wordAround(edit.getText(), caret.index);
            edit.choose(word[0], word[1]);
        },
        else => {
            const line = (try page.shape()).ends(caret);
            edit.choose(line[0], line[1]);
        },
    }
}

/// …and goes on over it while it is held.
pub fn drag(page: *const Page, area: *view_mod.Area, to: [2]f32) Error!void {
    const room = page.node.content;
    page.edit.moveTo(try page.at(area, to), true);
    if (!page.field.multiline) return;
    // Past the top or the bottom the page comes along.
    const over: f64 = if (to[1] < room.y) to[1] - room.y else if (to[1] > room.bottom()) to[1] - room.bottom() else return;
    _ = area.y.push(over / page.scale / 8);
}

test {
    _ = @import("typing_tests.zig");
}

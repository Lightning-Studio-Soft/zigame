//! **What there is to say of a screen** (docs/CONTROLS.md → "Read aloud"), for
//! a player who hears the game's menus: what a screen says as it comes up,
//! what the focus goes to, and what changes under it. A frame's laid-out
//! widgets in, words out; who speaks them is the session's
//! (`ops/read_aloud_ops.zig`).
//!
//! **In the order a person would ask**: where am I, what is this called, what
//! is it set to, what does it do. What was just said is not said again, so a
//! walk down a list is its names and values.
//!
//! **Only what holds still.** A clock, a line typed out letter by letter and a
//! volume held down change every frame: words are said when they have stopped,
//! numbers alone not at all, and a value under the focus now and then.
const std = @import("std");
const button_run = @import("button_run.zig");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const page_mod = @import("../components/settings_page.zig");
const player_options = @import("../runtime/player_options.zig");
const settings_page = @import("settings_page.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const voice = @import("../runtime/voice.zig");
const world_mod = @import("../ecs/world.zig");

pub const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const Line = voice.Line;
const Node = layout.Node;
const SettingsPage = page_mod.SettingsPage;
const World = world_mod.World;

/// The screen that has the input, as it is this frame.
pub const Screen = struct {
    /// Another number for another screen; never 0.
    id: u64,
    world: *const World,
    /// Its widgets as laid out this frame.
    nodes: []const Node,
    focus: Entity = null_entity,
    words: player_options.Words = .{},
};

pub const Said = struct {
    /// In the reader, until it looks again.
    words: []const u8,
    when: voice.When = .now,
};

/// How many frames a changed line has to hold still before it is said.
pub const settle: u8 = 12;
/// How many frames the value under the focus is left alone once it was said.
pub const breath: u8 = 20;
/// How many lines of a screen are looked at.
const max_texts = 24;

/// What the widget in focus is, a part for each thing to say of it. Its value
/// is in a line of its own.
const Focused = struct {
    /// The page of the settings that is open, and what the lines there have in
    /// common.
    page: []const u8 = "",
    heading: []const u8 = "",
    name: []const u8 = "",
    hint: []const u8 = "",
    /// The hint is about this line alone, so it is said whenever the focus
    /// comes to it, and not only when it is another.
    own_hint: bool = false,
    /// The hint is a question, and the focus is on an answer.
    asks: bool = false,
};

pub const Reader = struct {
    screen: u64 = 0,
    focus: Entity = null_entity,
    /// Something is another since the last frame. What it says is there from
    /// the next one: the page follows the focus.
    fresh: enum { no, focus, screen } = .no,
    /// What was last said of each part.
    page: u64 = 0,
    heading: u64 = 0,
    name: u64 = 0,
    value: u64 = 0,
    /// The last few hints.
    hints: [3]u64 = @splat(0),
    next_hint: u8 = 0,
    /// Frames the value is still left alone.
    rest: u8 = 0,
    texts: [max_texts]Text = undefined,
    text_count: u8 = 0,
    line: Line = .{},

    /// One line of the screen, and for how long it has been what it is.
    const Text = struct { entity: Entity, letters: u64, still: u8, seen: bool };

    /// **What to say this frame**, or null. Called once a frame with the
    /// screen that has the input.
    pub fn look(self: *Reader, screen: *const Screen) ?Said {
        if (screen.id != self.screen) {
            self.* = .{ .screen = screen.id, .focus = screen.focus, .fresh = .screen };
            return null;
        }
        if (screen.focus != self.focus) {
            self.focus = screen.focus;
            if (self.fresh == .no) self.fresh = .focus;
            return null;
        }
        const fresh = self.fresh;
        self.fresh = .no;
        self.line = .{};
        if (fresh == .screen) self.open(screen);
        if (fresh == .no and self.rest > 0) {
            self.rest -= 1;
        } else if (self.readFocus(screen, fresh != .no) and fresh == .no) self.rest = breath;
        if (self.line.len > 0) return .{ .words = self.line.slice() };
        if (fresh == .no) self.readChanges(screen);
        return if (self.line.len > 0) .{ .words = self.line.slice(), .when = .after } else null;
    }

    /// Everything the screen says that is no button, from the top.
    fn open(self: *Reader, screen: *const Screen) void {
        var order: [max_texts]usize = undefined;
        for (inOrder(screen, &order)) |index| {
            const node = &screen.nodes[index];
            addText(&self.line, node.text, screen.words);
            self.texts[self.text_count] = .{ .entity = node.entity, .letters = lettersOf(node.text), .still = settle, .seen = true };
            self.text_count += 1;
        }
    }

    /// The widget in focus: all of it when the focus came to it, else what is
    /// another. True when there was something.
    fn readFocus(self: *Reader, screen: *const Screen, moved: bool) bool {
        var value: Line = .{};
        const here = focusedOf(screen, &value);
        const before = self.line.len;
        const page = differs(&self.page, here.page, screen.words);
        const heading = differs(&self.heading, here.heading, screen.words);
        const name = differs(&self.name, here.name, screen.words);
        const said = std.hash.Wyhash.hash(1, value.slice());
        const valued = moved or name or said != self.value;
        self.value = said;
        const hint = self.isNewHint(here.hint) or (here.own_hint and (moved or name));

        if (page) addText(&self.line, here.page, screen.words);
        if (heading) addText(&self.line, here.heading, screen.words);
        if (hint and here.asks) addText(&self.line, here.hint, screen.words);
        if (name) addText(&self.line, here.name, screen.words);
        if (valued) self.line.add(value.slice());
        if (hint and !here.asks) addText(&self.line, here.hint, screen.words);
        return self.line.len > before;
    }

    /// Lines of the screen that became others and have held still since.
    fn readChanges(self: *Reader, screen: *const Screen) void {
        for (self.texts[0..self.text_count]) |*text| text.seen = false;
        var order: [max_texts]usize = undefined;
        for (inOrder(screen, &order)) |index| {
            const node = &screen.nodes[index];
            const letters = lettersOf(node.text);
            const text = self.textOf(node.entity) orelse continue;
            text.seen = true;
            if (text.letters != letters) {
                text.letters = letters;
                text.still = 0;
            } else if (text.still < settle) {
                text.still += 1;
                if (text.still == settle) addText(&self.line, node.text, screen.words);
            }
        }
        // One that is gone is news when it comes back.
        for (self.texts[0..self.text_count]) |*text| if (!text.seen) {
            text.letters = 0;
        };
    }

    /// What is known of a line; one that was not there before is new.
    fn textOf(self: *Reader, entity: Entity) ?*Text {
        for (self.texts[0..self.text_count]) |*text| if (text.entity == entity) return text;
        if (self.text_count == max_texts) return null;
        const text = &self.texts[self.text_count];
        self.text_count += 1;
        text.* = .{ .entity = entity, .letters = 0, .still = 0, .seen = true };
        return text;
    }

    /// Whether this hint is none of the last few. The seconds that count down
    /// in one make it no other.
    fn isNewHint(self: *Reader, hint: []const u8) bool {
        const letters = lettersOf(hint);
        if (letters == 0 or std.mem.indexOfScalar(u64, &self.hints, letters) != null) return false;
        self.hints[self.next_hint] = letters;
        self.next_hint = (self.next_hint + 1) % @as(u8, self.hints.len);
        return true;
    }
};

/// Whether `text` sounds another way than the last, and like something: the
/// dot behind the name of what a player changed makes it no other name.
fn differs(last: *u64, text: []const u8, words: player_options.Words) bool {
    if (text.len == 0) return false;
    var heard: Line = .{};
    addText(&heard, text, words);
    if (heard.len == 0) return false;
    const now = std.hash.Wyhash.hash(1, heard.slice());
    defer last.* = now;
    return now != last.*;
}

/// A line without its numbers, as a number; 0 when nothing is left.
fn lettersOf(text: []const u8) u64 {
    var hash: std.hash.Wyhash = .init(1);
    var any = false;
    for (text) |byte| {
        if (byte <= ' ' or std.ascii.isDigit(byte)) continue;
        hash.update(&.{byte});
        any = true;
    }
    return if (any) hash.final() else 0;
}

/// A line of a widget, a button drawn in it by its name.
fn addText(line: *Line, text: []const u8, words: player_options.Words) void {
    if (!button_run.has(text)) return line.add(text);
    var buffer: [512]u8 = undefined;
    line.add(button_run.plain(text, words, &buffer));
}

/// The lines that are the screen's own, from the top and from the left.
fn inOrder(screen: *const Screen, order: *[max_texts]usize) []const usize {
    var count: usize = 0;
    for (screen.nodes, 0..) |*node, index| {
        if (count == max_texts) break;
        if (!isOwnText(screen.nodes, index)) continue;
        var at = count;
        while (at > 0 and isBefore(node.rect, screen.nodes[order[at - 1]].rect)) : (at -= 1) order[at] = order[at - 1];
        order[at] = index;
        count += 1;
    }
    return order[0..count];
}

/// Two lines that share half their height are side by side.
fn isBefore(first: layout.Rect, second: layout.Rect) bool {
    const shared = @min(first.bottom(), second.bottom()) - @max(first.y, second.y);
    if (shared > 0.5 * @min(first.h, second.h)) return first.x < second.x;
    return first.y < second.y;
}

/// Whether it is a line of the screen itself: not a button's, a setting's or
/// a list's, which are said when the focus is there.
fn isOwnText(nodes: []const Node, index: usize) bool {
    const node = &nodes[index];
    if (node.kind != .text or node.text.len == 0) return false;
    var above = node.parent;
    for (0..nodes.len) |_| {
        const at = above orelse return true;
        if (at >= nodes.len) return true;
        switch (nodes[at].kind) {
            .button, .setting, .settings_page, .credits, .save_slots, .level_select => return false,
            else => above = nodes[at].parent,
        }
    }
    return true;
}

fn indexOf(nodes: []const Node, entity: Entity) ?usize {
    if (entity == null_entity) return null;
    for (nodes, 0..) |*node, index| if (node.entity == entity) return index;
    return null;
}

/// What a widget shows, or "" when it is not on the screen.
fn textAt(screen: *const Screen, entity: Entity) []const u8 {
    return if (indexOf(screen.nodes, entity)) |index| screen.nodes[index].text else "";
}

/// The widget in focus. What it shows goes into `value`.
fn focusedOf(screen: *const Screen, value: *Line) Focused {
    const at = indexOf(screen.nodes, screen.focus) orelse return .{};
    if (settings_page.find(screen.world)) |entity| {
        const widget = screen.world.getComponent(entity, SettingsPage).?;
        if (onPage(screen, widget, value)) |found| return found;
    }
    addText(value, screen.nodes[at].text, screen.words);
    // A button made of a picture and words of its own.
    for (screen.nodes, 0..) |*node, index| {
        if (node.kind == .text and isUnder(screen.nodes, index, at)) addText(value, node.text, screen.words);
    }
    // One with a picture alone goes by the name its maker gave it.
    if (value.len == 0) value.add(screen.world.getName(screen.focus) orelse "");
    const parent = screen.nodes[at].parent orelse return .{};
    if (parent >= screen.nodes.len or screen.nodes[parent].kind != .setting) return .{};
    for (screen.nodes) |*node| if (node.kind == .text and node.parent == parent) return .{ .name = node.text };
    return .{};
}

fn isUnder(nodes: []const Node, index: usize, ancestor: usize) bool {
    var above = nodes[index].parent;
    for (0..nodes.len) |_| {
        const at = above orelse return false;
        if (at == ancestor) return true;
        if (at >= nodes.len) return false;
        above = nodes[at].parent;
    }
    return false;
}

/// The same on a page of settings, whose lines are several widgets each. Null
/// when the focus is on none of its own.
fn onPage(screen: *const Screen, widget: *const SettingsPage, value: *Line) ?Focused {
    const focus = screen.focus;
    const words = screen.words;
    const widgets = &widget.widgets;
    const shown = textAt(screen, focus);
    if (focus == widgets.up or focus == widgets.down) {
        value.add(if (focus == widgets.up) words.say("settings.up", "Further up") else words.say("settings.down", "Further down"));
        return .{};
    }
    if (std.mem.indexOfScalar(Entity, &widgets.tabs, focus) != null) {
        addText(value, shown, words);
        return .{};
    }
    const hint = textAt(screen, widgets.hint);
    if (std.mem.indexOfScalar(Entity, &widgets.answers, focus) != null) {
        addText(value, shown, words);
        return .{ .hint = hint, .asks = true };
    }
    for (widgets.rows[0..widget.inView()], 0..) |*row, place| {
        if (focus != row.first and focus != row.second and focus != row.value) continue;
        const device = settings_page.deviceOf(widget.page) orelse .keyboard;
        // A narrow page has no room for it in the box.
        addText(value, if (std.mem.eql(u8, shown, "…")) settings_page.pressWhat(device, words) else shown, words);
        if (value.len == 0) value.add(words.say("settings.nothing", "Nothing"));
        return .{
            .page = textAt(screen, widgets.tabs[@backingInt(widget.page)]),
            .heading = headingOver(screen, widget, place),
            .name = textAt(screen, row.name),
            .hint = hint,
            .own_hint = focus == row.value,
        };
    }
    return null;
}

/// The nearest heading over a row, as far as it is in view.
fn headingOver(screen: *const Screen, widget: *const SettingsPage, place: usize) []const u8 {
    var at = place;
    while (at > 0) {
        at -= 1;
        const heading = textAt(screen, widget.widgets.rows[at].heading);
        if (heading.len > 0) return heading;
    }
    return "";
}

test {
    _ = @import("read_aloud_tests.zig");
}

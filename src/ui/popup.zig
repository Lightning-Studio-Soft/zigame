//! **A list that opens over the screen**: what a drop-down has to choose from (docs/UI.md
//! -> "Values"), or what can be done with a thing (`menus.zig`). It is drawn over
//! everything else, on the side of its widget that has room, and while it is open the keys
//! and the pointer are its own.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const menus = @import("menus.zig");
const options_mod = @import("options.zig");
const scroll_mod = @import("scroll.zig");
const theme_mod = @import("theme.zig");
const value_layout = @import("value_layout.zig");
const view_mod = @import("view.zig");

const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Error = Pass.Error;

/// Between a widget and the list it opened, and between a list's edge and its lines,
/// pixels at 1080p.
pub const air: f32 = 4;
pub const edge: f32 = 6;
/// How much of a button's height a line has.
pub const line_share: f32 = 0.8;
/// How solid the box of the line that accept takes is.
pub const lit_share: f32 = 0.35;

/// What is open.
pub const Popup = struct {
    kind: Kind = .options,
    owner: view_mod.Spot,
    /// A menu's: who has the `ContextMenu`, with the row it is of, and where the pointer
    /// asked for it, in pixels at 1080p; null when the keys did.
    menu: view_mod.Spot = .{},
    at: ?[2]f32 = null,
    /// The options a menu's lines are of, as the last layout found them: not all of them
    /// are there for every row, and some are only looked at.
    lines: [max_lines]Offer = @splat(.{}),
    /// The line accept takes, from 0; null in a menu the pointer opened, until somebody
    /// points or walks.
    lit: ?usize = 0,
    scroll: scroll_mod.Scroll = .{},
    /// It has just opened: the line that is lit is in sight from the first frame.
    is_new: bool = true,
    /// Its lines as the last layout found them: how many, and how tall one is in pixels
    /// at 1080p.
    count: usize = 0,
    line: f64 = 0,

    pub const Kind = enum { options, menu };
    pub const Offer = struct { option: u8 = 0, enabled: bool = false };

    /// Another line, and the list with it.
    pub fn light(self: *Popup, index: usize) void {
        const lit = @min(index, self.count -| 1);
        self.lit = lit;
        const top = @as(f64, @floatFromInt(lit)) * self.line;
        self.scroll.reveal(top, top + self.line, 0);
    }

    /// Whether the line at `index` can be taken.
    pub fn takes(self: *const Popup, index: usize) bool {
        return switch (self.kind) {
            .options => index < self.count,
            .menu => index < self.count and self.lines[index].enabled,
        };
    }

    /// The line `by` further, over those that cannot be taken; the one it is on when there
    /// is no other that way.
    pub fn further(self: *const Popup, by: isize) ?usize {
        if (self.count == 0 or by == 0) return self.lit;
        const last: isize = @intCast(self.count - 1);
        const from: isize = if (self.lit) |lit| @intCast(lit) else if (by > 0) -1 else last + 1;
        const goal = std.math.clamp(from +| by, 0, last);
        const way: isize = if (by > 0) 1 else -1;
        // On from where it should come to, else back from there.
        var at = goal;
        while (at >= 0 and at <= last) : (at += way) if (self.takes(@intCast(at))) return @intCast(at);
        at = goal;
        while (at != from and at >= 0 and at <= last) : (at -= way) if (self.takes(@intCast(at))) return @intCast(at);
        return self.lit;
    }
};

/// The most lines a menu has.
const max_lines = components.context_menu_mod.max_options;

/// The list that is open, over the nodes of the whole screen.
pub fn layoutPopup(pass: *Pass, window: Rect) Error!void {
    const view = pass.options.view orelse return;
    if (pass.options.arena == null) return;
    const open = if (view.popup) |*held| held else return;
    switch (open.kind) {
        .options => try layoutOptions(pass, window, open),
        .menu => try menus.layoutMenu(pass, window, open),
    }
}

fn layoutOptions(pass: *Pass, window: Rect, open: *Popup) Error!void {
    const owner_index = ownerIn(pass.out.items, open.owner) orelse return;
    const owner = pass.out.items[owner_index];
    const dropdown = pass.world.getComponent(owner.entity, components.Dropdown) orelse return;
    const options = options_mod.Options.of(dropdown, pass.options.data);
    const count = options.count();
    if (count == 0) return;

    const scale = pass.scale;
    const style = try pass.plainLine(dropdown.getStyle());
    const tall = @max(@round(pass.options.theme.button_height * line_share * scale), 1);
    const margin = @round(edge * scale);
    const gap = @round(air * scale);
    const shown: f32 = @floatFromInt(@min(count, @as(usize, @intCast(std.math.clamp(dropdown.shown, 1, 64)))));
    const wanted = shown * tall + margin * 2;
    const below = window.bottom() - owner.rect.bottom() - gap;
    const above = owner.rect.y - window.y - gap;
    const goes_up = wanted > below and above > below;
    const high = @max(@min(wanted, if (goes_up) above else below), @min(tall + margin * 2, window.h));
    const wide = @min(owner.rect.w, window.w);
    const box = (Rect{
        .x = std.math.clamp(owner.rect.x, window.x, @max(window.right() - wide, window.x)),
        .y = if (goes_up) owner.rect.y - gap - high else @min(owner.rect.bottom() + gap, window.bottom() - high),
        .w = wide,
        .h = high,
    }).snapped();

    var sheet = try Sheet.begin(pass, open, &owner, .{ .box = box, .look = try value_layout.pieceLook(pass, style, "menu", .empty), .tall = tall, .count = count });
    var index = sheet.first;
    while (sheet.place(index)) |rect| : (index += 1) try addLine(pass, sheet.index, open, style, .{
        .index = index,
        .rect = rect,
        .is_chosen = owner.value == @as(f64, @floatFromInt(index)),
        .text_size = dropdown.text_size,
    }, options);
    try sheet.end(pass, open);
}

/// The box of an open list, and what of it scrolls. Its lines are laid by whoever knows
/// them, between `begin` and `end`.
pub const Sheet = struct {
    /// Its node, and where its lines are.
    index: usize,
    room: Rect,
    tall: f32,
    count: usize,
    /// The first line in sight.
    first: usize,
    offset: f32,
    has_bar: bool,
    outer: ?Rect,

    pub const Made = struct {
        box: Rect,
        look: ?*const theme_mod.Style,
        /// One line, and how many there are.
        tall: f32,
        count: usize,
        /// What stands over the lines and does not scroll.
        head: f32 = 0,
    };

    pub fn begin(pass: *Pass, open: *Popup, owner: *const Node, made: Made) Error!Sheet {
        const scale = pass.scale;
        const margin = @round(edge * scale);
        var frame = Node{
            .entity = owner.entity,
            .parent = null,
            .depth = 1,
            .kind = .part,
            .part = .popup,
            .name = owner.name,
            .list = owner.list,
            .row = owner.row,
            .rect = made.box,
            .content = made.box.inset(margin, margin),
            .over = true,
            .scroll = .vertical,
        };
        look_mod.applyBox(&frame, pass.options.theme, scale, .{}, made.look, "surface");
        if (made.look == null) {
            frame.border = look_mod.strokePixels(1, scale);
            frame.border_color = pass.options.theme.muted;
        }
        try pass.out.append(pass.allocator, frame);

        const total = made.tall * @as(f32, @floatFromInt(made.count));
        var room = frame.content;
        room.y += made.head;
        room.h = @max(room.h - made.head, 0);
        const has_bar = total > room.h + 0.5;
        if (has_bar) room.w = @max(room.w - pass.barRoom(), 0);
        // A picture taken at another size than the player's window moves nothing.
        if (leads(pass)) {
            open.count = made.count;
            open.line = made.tall / scale;
            open.scroll.measure(total / scale, room.h / scale);
            if (open.is_new) {
                if (open.lit) |lit| open.light(lit);
                open.scroll.jump(open.scroll.target);
                open.is_new = false;
            }
        }
        const offset: f32 = @floatCast(@round(@min(open.scroll.offset * scale, @max(total - room.h, 0))));
        const sheet = Sheet{
            .index = pass.out.items.len - 1,
            .room = room,
            .tall = made.tall,
            .count = made.count,
            .first = @intFromFloat(@max(@floor(offset / made.tall), 0)),
            .offset = offset,
            .has_bar = has_bar,
            .outer = pass.clip,
        };
        pass.clip = room;
        return sheet;
    }

    /// Where the line at `index` stands; null when neither it nor any after it is seen.
    pub fn place(self: *const Sheet, index: usize) ?Rect {
        if (index >= self.count) return null;
        const top = self.room.y + self.tall * @as(f32, @floatFromInt(index)) - self.offset;
        if (top >= self.room.bottom()) return null;
        return .{ .x = self.room.x, .y = top, .w = self.room.w, .h = self.tall };
    }

    pub fn end(self: *const Sheet, pass: *Pass, open: *Popup) Error!void {
        defer pass.clip = self.outer;
        pass.clip = null;
        if (!self.has_bar) return;
        const frame = pass.out.items[self.index];
        const from = pass.out.items.len;
        try pass.addBar(frame.entity, self.index, 2, .{ .x = frame.content.right() - pass.barRoom(), .y = self.room.y, .w = pass.barRoom(), .h = self.room.h }, &open.scroll, true);
        for (pass.out.items[from..]) |*node| node.over = true;
    }
};

/// Whether this layout is the player's own: what is open goes by that one.
pub fn leads(pass: *const Pass) bool {
    return pass.options.kept == null or pass.options.kept.?.leads;
}

const Line = struct {
    index: usize,
    rect: Rect,
    is_chosen: bool,
    text_size: f32,
};

fn addLine(pass: *Pass, frame_index: usize, open: *const Popup, style: []const u8, line: Line, options: options_mod.Options) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const frame = pass.out.items[frame_index];
    const spot = view_mod.Spot{ .entity = frame.entity, .row = frame.row, .piece = @intCast(line.index + 1) };
    const view = pass.options.view.?;
    var states: theme_mod.States = .empty;
    if (open.lit != null and line.index == open.lit.?) states.insert(.focus);
    if (line.is_chosen) states.insert(.selected);
    if (view.pressed.is(spot)) states.insert(.pressed);
    const look = try value_layout.pieceLook(pass, style, "option", states);
    var node = Node{
        .entity = frame.entity,
        .parent = frame_index,
        .depth = 2,
        .kind = .part,
        .part = .option,
        .name = frame.name,
        .list = frame.list,
        .row = frame.row,
        .piece = spot.piece,
        .rect = line.rect,
        .content = line.rect,
        .clip = pass.clip,
        .over = true,
        .focusable = true,
        .focused = states.contains(.focus),
        .selected = line.is_chosen,
    };
    look_mod.applyBox(&node, theme, scale, .{}, look, "none");
    if (states.contains(.focus) and value_layout.lacksState(pass, style, "option", .focus)) node.color = look_mod.faded(theme.accent, lit_share);
    look_mod.applyWords(&node, theme, scale, .{ .size = line.text_size }, look, "text");
    var buffer: [2048]u8 = undefined;
    node.text = try pass.arena.dupe(u8, options.labelAt(line.index, &pass.scope, &buffer));
    node.align_x = 0;
    node.wrap = false;
    const side = @round(12 * scale);
    const mark = @round(theme.button_height * 0.3 * scale);
    node.mark = if (line.is_chosen) .tick else .none;
    node.mark_rect = (Rect{ .x = node.rect.right() - side - mark, .y = node.rect.y + (node.rect.h - mark) / 2, .w = mark, .h = mark }).snapped();
    const words_room = Rect{ .x = node.rect.x + side, .y = node.rect.y, .w = @max(node.rect.w - side * 3 - mark, 0), .h = node.rect.h };
    try pass.setRuns(&node, words_room, .dots);
    try pass.out.append(pass.allocator, node);
}

/// The node of the widget that opened it; null when that is not drawn any more.
pub fn ownerIn(nodes: []const Node, owner: view_mod.Spot) ?usize {
    for (nodes, 0..) |*node, index| {
        if (node.entity == owner.entity and node.row == owner.row and node.piece == owner.piece and node.kind != .part) return index;
    }
    return null;
}

/// The node a menu is beside: a widget, or a row of a list. What is open over the screen
/// comes after them all.
pub fn nodeOf(nodes: []const Node, spot: view_mod.Spot) ?usize {
    for (nodes, 0..) |*node, index| {
        if (node.entity == spot.entity and node.row == spot.row and node.piece == spot.piece and !node.is_ghost) return index;
    }
    return null;
}

test {
    _ = @import("popup_tests.zig");
}

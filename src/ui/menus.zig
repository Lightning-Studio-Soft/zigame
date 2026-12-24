//! **What can be done with a thing** (docs/UI.md -> "Menus and questions"): the lines of a
//! `ContextMenu`, where the pointer asked for them or beside what has the focus.
//!
//! It is an open list like a drop-down's (`popup.zig`): it is over everything, and the
//! keys and the pointer are its own while it is there. Which of its options are there
//! goes by the row it is of, so the lines are found again in every layout.
const std = @import("std");
const components = @import("../components/mod.zig");
const conditions = @import("conditions.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const names_mod = @import("names.zig");
const popup_mod = @import("popup.zig");
const theme_mod = @import("theme.zig");
const value_layout = @import("value_layout.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;

const Node = layout.Node;
const Pass = layout.Pass;
const Popup = popup_mod.Popup;
const Rect = layout.Rect;
const Spot = view_mod.Spot;
const Error = Pass.Error;
const ContextMenu = components.ContextMenu;

/// Between the menu and the window's edge, left and right of its words, and after a
/// picture, pixels at 1080p.
const margin: f32 = 8;
const side_air: f32 = 12;
const icon_gap: f32 = 10;
/// How much of a line's height its picture and its tick have.
const icon_share: f32 = 0.62;
const mark_share: f32 = 0.38;
/// How solid the picture of a line that cannot be taken is.
const grey_share: f32 = 0.4;

/// One line that is there.
const Line = struct {
    option: u8,
    enabled: bool,
    has_tick: bool,
    text: []const u8,
    icon: []const u8,
    /// What it is called when it is taken.
    value: []const u8,
};

/// The menu that is open, over the nodes of the whole screen. Nothing when none of its
/// options is there: it closes then.
pub fn layoutMenu(outer: *Pass, window: Rect, open: *Popup) Error!void {
    const menu = outer.world.getComponent(open.menu.entity, ContextMenu) orelse return;
    const owner_index = popup_mod.nodeOf(outer.out.items, open.owner) orelse return;
    const owner = outer.out.items[owner_index];
    var inner = outer.*;
    inner.scope = scopeOf(outer, open.menu);
    inner.clip = null;
    const pass = &inner;

    const room = window.inset(@round(margin * pass.scale), @round(margin * pass.scale));
    var made = Made{ .pass = pass, .menu = menu, .style = try pass.plainLine(menu.getStyle()) };
    try made.read();
    if (made.count == 0) return;
    const size = try made.measure(room);
    const place = if (open.at) |at|
        underPointer(.{ at[0] * pass.scale, at[1] * pass.scale }, size, room)
    else
        besideWidget(if (owner.clip) |clip| owner.rect.meet(clip) else owner.rect, size, room, @round(popup_mod.air * pass.scale));
    if (popup_mod.leads(pass)) {
        for (made.lines[0..made.count], open.lines[0..made.count]) |*line, *known| known.* = .{ .option = line.option, .enabled = line.enabled };
        // The keys begin at the first line that can be taken.
        if (open.is_new and open.at == null) {
            open.count = made.count;
            open.lit = null;
            open.lit = open.further(1);
        }
    }

    // What it is of, whatever it stands beside.
    var whose = owner;
    whose.entity = open.menu.entity;
    whose.row = open.menu.row;
    whose.name = pass.world.getName(open.menu.entity) orelse "";
    var sheet = try popup_mod.Sheet.begin(pass, open, &whose, .{
        .box = (Rect{ .x = place[0], .y = place[1], .w = size[0], .h = size[1] }).snapped(),
        .look = try made.boxLook(),
        .tall = made.tall,
        .count = made.count,
        .head = made.head,
    });
    try made.addTitle(sheet.index);
    var index = sheet.first;
    while (sheet.place(index)) |rect| : (index += 1) try made.addLine(open, sheet.index, index, rect);
    try sheet.end(pass, open);
}

/// What the names in its lines mean: the row it is of, and what the screen says elsewhere.
fn scopeOf(pass: *const Pass, menu: Spot) words.Scope {
    var scope = words.Scope{ .outside = pass.scope.outside, .strings = pass.scope.strings };
    const tables = pass.options.data orelse return scope;
    const own = names_mod.Own{ .world = pass.world, .view = pass.options.view.?, .tables = tables };
    const found = names_mod.rowOf(own, menu.entity, menu.row) orelse return scope;
    scope.row = &found.set.rows.items[found.index];
    scope.index = found.index;
    return scope;
}

/// Its corner is where the pointer is; where there is no room it goes the other way.
fn underPointer(at: [2]f32, size: [2]f32, room: Rect) [2]f32 {
    const left = if (at[0] + size[0] <= room.right()) at[0] else at[0] - size[0];
    const top = if (at[1] + size[1] <= room.bottom()) at[1] else at[1] - size[1];
    return within(.{ left, top }, size, room);
}

fn besideWidget(anchor: Rect, size: [2]f32, room: Rect, gap: f32) [2]f32 {
    const below = anchor.bottom() + gap;
    const above = anchor.y - gap - size[1];
    const goes_up = below + size[1] > room.bottom() and above >= room.y;
    return within(.{ anchor.x, if (goes_up) above else below }, size, room);
}

fn within(corner: [2]f32, size: [2]f32, room: Rect) [2]f32 {
    return .{
        std.math.clamp(corner[0], room.x, @max(room.right() - size[0], room.x)),
        std.math.clamp(corner[1], room.y, @max(room.bottom() - size[1], room.y)),
    };
}

/// A menu's lines with their words, before they stand anywhere.
const Made = struct {
    pass: *Pass,
    menu: *const ContextMenu,
    style: []const u8,
    lines: [components.context_menu_mod.max_options]Line = undefined,
    count: usize = 0,
    title: []const u8 = "",
    tall: f32 = 0,
    head: f32 = 0,
    has_icons: bool = false,
    has_ticks: bool = false,

    fn read(self: *Made) Error!void {
        for (self.menu.getOptions(), 0..) |*option, index| {
            const holds = conditions.met(option.getWhen(), &self.pass.scope);
            if (option.effect == .show and !holds) continue;
            const text = try self.pass.line(option.getLabel());
            const icon = if (option.icon_len == 0) "" else try self.pass.pictureLine(option.getIcon());
            if (text.len == 0 and icon.len == 0) continue;
            self.lines[self.count] = .{
                .option = @intCast(index),
                .enabled = option.effect != .enable or holds,
                .has_tick = option.effect == .select and option.when_len != 0 and holds,
                .text = text,
                .icon = icon,
                .value = if (option.value_len == 0) text else try self.pass.plainLine(option.getValue()),
            };
            self.has_icons = self.has_icons or icon.len != 0;
            self.has_ticks = self.has_ticks or option.effect == .select;
            self.count += 1;
        }
        if (self.menu.title_len != 0) self.title = try self.pass.line(self.menu.getTitle());
    }

    /// As wide as its longest words, and as tall as its lines; no bigger than `room`.
    fn measure(self: *Made, room: Rect) Error![2]f32 {
        const pass = self.pass;
        const scale = pass.scale;
        self.tall = @max(@round(pass.options.theme.button_height * popup_mod.line_share * scale), 1);
        var wide = @round(self.menu.width * scale);
        for (self.lines[0..self.count]) |*line| {
            const node = try self.lineNode(line, .empty);
            wide = @max(wide, @ceil(pass.metricsOf(&node).width(line.text, layout.drawnSize(node.text_size))) + self.before() + self.after());
        }
        if (self.title.len != 0) {
            const node = try self.titleNode();
            const size = layout.drawnSize(node.text_size);
            const metrics = pass.metricsOf(&node);
            wide = @max(wide, @ceil(metrics.width(self.title, size)) + 2 * @round(side_air * scale));
            self.head = @round(metrics.lineHeight(size) * 1.5);
        }
        const inset = 2 * @round(popup_mod.edge * scale);
        const high = self.head + self.tall * @as(f32, @floatFromInt(self.count)) + inset;
        // What scrolls keeps its words beside the bar.
        const bar = if (high > room.h) pass.barRoom() else 0;
        return .{ @min(wide + inset + bar, room.w), @min(high, room.h) };
    }

    /// The room before a line's words and after them.
    fn before(self: *const Made) f32 {
        const scale = self.pass.scale;
        const icon = if (self.has_icons) @round(self.tall * icon_share) + @round(icon_gap * scale) else 0;
        return @round(side_air * scale) + icon;
    }

    fn after(self: *const Made) f32 {
        const scale = self.pass.scale;
        const mark = if (self.has_ticks) @round(self.tall * mark_share) + @round(icon_gap * scale) else 0;
        return @round(side_air * scale) + mark;
    }

    /// The style the box goes by: its own, else the one named `menu`.
    fn boxLook(self: *const Made) Error!?*const theme_mod.Style {
        if (self.style.len != 0) if (try self.pass.lookOf(self.style, .empty)) |look| return look;
        return self.pass.lookOf("menu", .empty);
    }

    fn titleNode(self: *const Made) Error!Node {
        const theme = self.pass.options.theme;
        var node = Node{ .depth = 2, .kind = .part, .part = .words, .text = self.title, .over = true };
        const name = try std.fmt.allocPrint(self.pass.arena, "{s}_title", .{self.style});
        const own = if (self.style.len != 0) try self.pass.lookOf(name, .empty) else null;
        look_mod.applyWords(&node, theme, self.pass.scale, .{ .size = theme.text_sm }, own orelse try self.pass.lookOf("menu_title", .empty), "muted");
        node.align_x = 0;
        node.wrap = false;
        return node;
    }

    fn addTitle(self: *const Made, frame_index: usize) Error!void {
        if (self.title.len == 0) return;
        const pass = self.pass;
        const frame = pass.out.items[frame_index];
        var node = try self.titleNode();
        node.entity = frame.entity;
        node.name = frame.name;
        node.list = frame.list;
        node.row = frame.row;
        node.parent = frame_index;
        node.rect = .{ .x = frame.content.x, .y = frame.content.y, .w = frame.content.w, .h = self.head };
        node.content = node.rect.inset(@round(side_air * pass.scale), 0);
        try pass.setRuns(&node, node.content, .dots);
        try pass.out.append(pass.allocator, node);
    }

    fn lineNode(self: *const Made, line: *const Line, given: theme_mod.States) Error!Node {
        const pass = self.pass;
        const theme = pass.options.theme;
        var states = given;
        if (line.has_tick) states.insert(.selected);
        if (!line.enabled) states.insert(.disabled);
        const look = try value_layout.pieceLook(pass, self.style, "option", states);
        var node = Node{ .depth = 2, .kind = .part, .part = .option, .over = true, .text = line.text, .enabled = line.enabled };
        look_mod.applyBox(&node, theme, pass.scale, .{}, look, "none");
        if (states.contains(.focus) and value_layout.lacksState(pass, self.style, "option", .focus)) node.color = look_mod.faded(theme.accent, popup_mod.lit_share);
        look_mod.applyWords(&node, theme, pass.scale, .{ .size = self.menu.text_size }, look, if (line.enabled) "text" else "muted");
        node.align_x = 0;
        node.wrap = false;
        return node;
    }

    fn addLine(self: *const Made, open: *const Popup, frame_index: usize, index: usize, rect: Rect) Error!void {
        const pass = self.pass;
        const scale = pass.scale;
        const frame = pass.out.items[frame_index];
        const line = &self.lines[index];
        const spot = Spot{ .entity = frame.entity, .row = frame.row, .piece = @intCast(index + 1) };
        var states: theme_mod.States = .empty;
        const is_lit = open.lit != null and open.lit.? == index and line.enabled;
        if (is_lit) states.insert(.focus);
        if (pass.options.view.?.pressed.is(spot)) states.insert(.pressed);
        var node = try self.lineNode(line, states);
        node.entity = spot.entity;
        node.row = spot.row;
        node.piece = spot.piece;
        node.parent = frame_index;
        node.name = frame.name;
        node.list = frame.list;
        node.rect = rect.snapped();
        node.content = node.rect;
        node.clip = pass.clip;
        node.focusable = line.enabled;
        node.focused = is_lit;
        node.selected = line.has_tick;
        node.leads_to = line.value;
        const mark = @round(self.tall * mark_share);
        const side = @round(side_air * scale);
        if (line.has_tick) {
            node.mark = .tick;
            node.mark_rect = (Rect{ .x = node.rect.right() - side - mark, .y = node.rect.y + (node.rect.h - mark) / 2, .w = mark, .h = mark }).snapped();
        }
        const start = self.before();
        try pass.setRuns(&node, .{ .x = node.rect.x + start, .y = node.rect.y, .w = @max(node.rect.w - start - self.after(), 0), .h = node.rect.h }, .dots);
        try pass.out.append(pass.allocator, node);
        if (line.icon.len == 0) return;
        const size = @round(self.tall * icon_share);
        const place = (Rect{ .x = node.rect.x + side, .y = node.rect.y + (node.rect.h - size) / 2, .w = size, .h = size }).snapped();
        try pass.out.append(pass.allocator, .{
            .entity = node.entity,
            .parent = pass.out.items.len - 1,
            .depth = 3,
            .kind = .part,
            .part = .picture,
            .name = node.name,
            .list = node.list,
            .row = node.row,
            .rect = place,
            .content = place,
            .clip = pass.clip,
            .over = true,
            .texture = line.icon,
            .color = .{ 1, 1, 1, if (line.enabled) 1 else grey_share },
        });
    }
};

/// The nearest `ContextMenu` round the node at `from`, up to its screen, with the row it
/// is of; none when nothing there has one. A list's is of its rows alone.
pub fn around(world: *const World, nodes: []const Node, from: usize) ?Spot {
    var row: u32 = 0;
    var at: ?usize = from;
    while (at) |index| : (at = nodes[index].parent) {
        const node = &nodes[index];
        if (node.row != 0 and node.row < view_mod.first_piece) row = node.row;
        const is_list = world.hasComponent(node.entity, components.List);
        if (world.getComponent(node.entity, ContextMenu)) |menu| {
            if (menu.option_count != 0 and (!is_list or row != 0)) return .{ .entity = node.entity, .row = row };
        }
        // What the list stands in is of all its rows.
        if (node.kind == .list) row = 0;
    }
    return null;
}

test {
    _ = @import("menus_tests.zig");
}

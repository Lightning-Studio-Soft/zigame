//! **What a widget says of itself** (docs/UI.md -> "Tooltips"): which `Tooltip` is up
//! and how long it has waited, the ones that are pinned, and where each of them stands,
//! with what it is compared with beside it.
//!
//! They are drawn last, over everything else on the screen. The one that comes by itself
//! is only looked at: a press goes through it to what is under it. Whose it is and when
//! it comes is `tip_input.zig`'s.
const std = @import("std");
const components = @import("../components/mod.zig");
const conditions = @import("conditions.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const names_mod = @import("names.zig");
const rich_layout = @import("rich_layout.zig");
const strings_mod = @import("strings.zig");
const theme_mod = @import("theme.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;

const Entity = sparse_set.Entity;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Error = Pass.Error;
const Tooltip = components.Tooltip;
const Side = components.tooltip_mod.Side;

/// The most that are pinned; one more takes the first one down.
pub const max_pinned: usize = 6;
/// This many frames after one went, the next comes at once.
pub const grace: u32 = 20;
/// Between a widget and what it says, between two that are compared, and to the window's
/// edge, pixels at 1080p.
const air: f32 = 10;
const between: f32 = 6;
const margin: f32 = 8;
/// From the pointer to what stands beside it.
const beside_pointer: f32 = 18;
/// The room in its box when the style says none.
const own_padding: f32 = 14;
/// Left and right of what is said over the one that is compared with.
const title_air: f32 = 10;

/// The rows of a `Spot` in a pinned tooltip: which one it is, and which of its two boxes.
/// No table counts so far.
pub const first_row: u32 = 0xFFFE_0000;
const max_number: u32 = 0x7F00;

/// What is asked about: a widget that has a `Tooltip`, in a row, or one of its links.
pub const About = struct {
    spot: view_mod.Spot,
    link: []const u8 = "",
};

pub const Tip = struct {
    spot: view_mod.Spot,
    /// What the link stands for, its own copy.
    link: []u8 = &.{},
    /// Where the pointer was; null when it is of the focus. Like every place here in
    /// pixels at 1080p.
    at: ?[2]f32 = null,
    /// Where it stood last, and whether that was to the left of what it is about: a
    /// pinned one stays so.
    place: ?[2]f32 = null,
    is_leftward: bool = false,
    /// Tells a pinned one from the others for as long as it is up.
    number: u32 = 0,
    /// The rows it is about, by their identity: its own, and the one that is compared.
    rows: [2]u32 = .{ 0, 0 },
    /// The last layout found nothing for it to say.
    is_empty: bool = false,

    pub fn isAbout(self: *const Tip, about: About) bool {
        return self.spot.is(about.spot) and std.mem.eql(u8, self.link, about.link);
    }

    fn free(self: *Tip, allocator: std.mem.Allocator) void {
        allocator.free(self.link);
        self.* = undefined;
    }
};

pub const Tips = struct {
    /// The one that comes by itself, waiting or up.
    live: ?Tip = null,
    is_up: bool = false,
    /// Frames it has waited, and frames since one was up.
    waited: u32 = 0,
    since: u32 = grace,
    /// Whose it is: what the pointer is on, or what has the focus.
    by: enum { nobody, pointer, keys } = .nobody,
    pinned: std.ArrayList(Tip) = .empty,
    made: u32 = 0,
    /// Whose the one was that went last, for the focus when that was in it.
    back_to: ?view_mod.Spot = null,

    pub fn deinit(self: *Tips, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.pinned.deinit(allocator);
        self.* = undefined;
    }

    /// The screen's widgets are other ones now.
    pub fn clear(self: *Tips, allocator: std.mem.Allocator) void {
        _ = self.drop(allocator);
        for (self.pinned.items) |*tip| tip.free(allocator);
        self.pinned.clearRetainingCapacity();
        self.back_to = null;
    }

    pub fn areAny(self: *const Tips) bool {
        return self.is_up or self.pinned.items.len != 0;
    }

    /// The one that came by itself goes. True when it was up.
    pub fn drop(self: *Tips, allocator: std.mem.Allocator) bool {
        const was_up = self.is_up;
        if (self.live) |*tip| tip.free(allocator);
        self.live = null;
        self.is_up = false;
        self.waited = 0;
        if (was_up) self.since = 0;
        return was_up;
    }

    /// How one frame asks for the next.
    pub const Asked = struct {
        /// Frames of being asked about before it comes.
        wait: u32,
        at: ?[2]f32 = null,
        /// It stands beside the pointer and goes with it.
        moves: bool = false,
    };

    /// One frame of hands on `about`. True when what is drawn is another.
    pub fn follow(self: *Tips, allocator: std.mem.Allocator, about: ?About, asked: Asked) error{OutOfMemory}!bool {
        if (!self.is_up) self.since +|= 1;
        const next = about orelse return self.drop(allocator);
        if (self.pinnedAbout(next) != null) return self.drop(allocator);
        if (self.live) |*tip| if (tip.isAbout(next)) {
            if (self.is_up) {
                if (!asked.moves or std.meta.eql(tip.at, asked.at)) return false;
                tip.at = asked.at;
                return true;
            }
            tip.at = asked.at;
            self.waited +|= 1;
            self.is_up = self.waited >= asked.wait;
            return self.is_up;
        };
        const was_up = self.drop(allocator);
        self.live = .{ .spot = next.spot, .link = try allocator.dupe(u8, next.link), .at = asked.at };
        self.is_up = asked.wait == 0 or self.since < grace;
        return was_up or self.is_up;
    }

    /// It comes at once, whatever it had to wait.
    pub fn show(self: *Tips, allocator: std.mem.Allocator, about: About, at: ?[2]f32) error{OutOfMemory}!void {
        _ = try self.follow(allocator, about, .{ .wait = 0, .at = at });
        self.is_up = self.live != null;
    }

    /// The one that is up stays from here on. False when none is.
    pub fn pin(self: *Tips, allocator: std.mem.Allocator) error{OutOfMemory}!bool {
        if (!self.is_up) return false;
        try self.pinned.ensureUnusedCapacity(allocator, 1);
        if (self.pinned.items.len >= max_pinned) self.unpin(allocator, 0);
        var tip = self.live orelse return false;
        self.made = (self.made + 1) % max_number;
        tip.number = self.made;
        tip.is_empty = false;
        self.pinned.appendAssumeCapacity(tip);
        self.live = null;
        self.is_up = false;
        self.waited = 0;
        return true;
    }

    /// The pinned one at `index` goes.
    pub fn unpin(self: *Tips, allocator: std.mem.Allocator, index: usize) void {
        var gone = self.pinned.orderedRemove(index);
        self.back_to = gone.spot;
        gone.free(allocator);
    }

    pub fn pinnedAbout(self: *const Tips, about: About) ?usize {
        for (self.pinned.items, 0..) |*tip, index| if (tip.isAbout(about)) return index;
        return null;
    }

    /// The pinned one a `Spot.row` is in.
    pub fn pinnedWith(self: *const Tips, row: u32) ?usize {
        if (!isRow(row)) return null;
        for (self.pinned.items, 0..) |*tip, index| if (tip.number == (row - first_row) / 2) return index;
        return null;
    }

    /// The table and the row that what stands in a pinned one is about.
    pub fn rowOf(self: *const Tips, own: names_mod.Own, row: u32) ?names_mod.Happened {
        const tip = &self.pinned.items[self.pinnedWith(row) orelse return null];
        const tooltip = own.world.getComponent(tip.spot.entity, Tooltip) orelse return null;
        const is_other = (row - first_row) % 2 == 1;
        const source = if (is_other) tooltip.getCompare() else tooltip.getItems();
        if (source.len == 0) return names_mod.rowOf(own, tip.spot.entity, tip.spot.row);
        const set = own.tables.find(source) orelse return null;
        return .{ .list = sparse_set.null_entity, .set = set, .index = set.indexOf(tip.rows[@intFromBool(is_other)]) orelse return null };
    }
};

/// Whether a row is one of a pinned tooltip's.
pub fn isRow(row: u32) bool {
    return row >= first_row and row < view_mod.first_piece;
}

// ─── What is come to for what it says ────────────────────────────────────────

/// Whether a widget says something of itself, has a menu or can be dragged, or is a slot
/// while something is: the keys and a pad come to it for that, though it is not pressed.
pub fn isTeller(world: *const World, entity: Entity, is_carrying: bool) bool {
    if (world.hasComponent(entity, Tooltip) or world.hasComponent(entity, components.ContextMenu)) return true;
    return world.hasComponent(entity, components.Draggable) or (is_carrying and world.hasComponent(entity, components.DropSlot));
}

/// A picture, a bar, a line or a panel that is one is come to with the keys and a pad as
/// well, unless something in it or round it is.
pub fn markTellers(pass: *Pass) Error!void {
    const view = pass.options.view orelse return;
    var tellers: usize = 0;
    inline for (.{ Tooltip, components.ContextMenu, components.Draggable, components.DropSlot }) |Beside| tellers += pass.world.entitiesWith(Beside).len;
    if (tellers == 0) return;
    const count = pass.out.items.len;
    for (0..count) |index| {
        const node = &pass.out.items[index];
        switch (node.kind) {
            .panel, .image, .model, .text, .bar => {},
            else => continue,
        }
        if (node.focusable or node.is_ghost or !isTeller(pass.world, node.entity, view.carried != null)) continue;
        // (A list in a row is only looked at, so nothing is held of it.)
        if (node.list != sparse_set.null_entity and !view.lists.contains(node.list)) continue;
        if (isBesideFocus(pass.out.items[0..count], index)) continue;
        node.focusable = true;
        node.tells = true;
        node.focused = pass.isFocusOn(.{ .entity = node.entity, .row = node.row });
        if (!node.focused) continue;
        const theme = pass.options.theme;
        try pass.out.append(pass.allocator, .{
            .entity = node.entity,
            .parent = index,
            .depth = node.depth + 1,
            .kind = .part,
            .part = .row_ring,
            .name = node.name,
            .list = node.list,
            .row = node.row,
            .row_index = node.row_index,
            .rect = node.rect,
            .content = node.rect,
            .clip = node.clip,
            .radius = node.radius,
            .border = @round(theme.focus_ring * pass.scale),
            .border_color = theme.focus,
            // It is drawn over what stands in front of its widget, and is not there itself.
            .is_ghost = true,
        });
    }
}

/// Whether something in the node at `index`, or what it is in, takes the focus itself.
fn isBesideFocus(nodes: []const Node, index: usize) bool {
    var around = nodes[index].parent;
    while (around) |at| : (around = nodes[at].parent) if (nodes[at].focusable) return true;
    // What is in a node comes right after it.
    for (nodes[index + 1 ..]) |*node| {
        if (node.depth <= nodes[index].depth) return false;
        if (node.focusable) return true;
    }
    return false;
}

// ─── Where they stand ────────────────────────────────────────────────────────

/// Everything that is up, over the nodes of the whole screen.
pub fn layoutTips(pass: *Pass, window: Rect) Error!void {
    const view = pass.options.view orelse return;
    if (pass.options.arena == null) return;
    for (view.tips.pinned.items) |*tip| try addTip(pass, window, tip, true);
    if (view.tips.is_up) if (view.tips.live) |*tip| try addTip(pass, window, tip, false);
}

fn addTip(pass: *Pass, window: Rect, tip: *Tip, is_pinned: bool) Error!void {
    // A picture taken at another size than the player's window changes nothing.
    const leads = pass.options.kept == null or pass.options.kept.?.leads;
    if (leads) tip.is_empty = true;
    const tooltip = pass.world.getComponent(tip.spot.entity, Tooltip) orelse return;
    const scale = pass.scale;
    const anchor = anchorOf(pass, tip);
    if (anchor == null and !(is_pinned and tip.place != null)) return;

    var scope = words.Scope{ .outside = pass.scope.outside, .strings = pass.scope.strings, .link = tip.link, .compares = true };
    if (pass.options.data) |tables| {
        const own = names_mod.Own{ .world = pass.world, .view = pass.options.view.?, .tables = tables };
        if (names_mod.rowOf(own, tip.spot.entity, tip.spot.row)) |found| {
            scope.row = &found.set.rows.items[found.index];
            scope.index = found.index;
        }
    }
    if (tooltip.items_len != 0) scope.row = try rowWanted(pass, tooltip.getItems(), tooltip.getWhere(), &scope) orelse return;
    const other: ?*const data.Row = if (tooltip.compare_len == 0) null else blk: {
        const found = try rowWanted(pass, tooltip.getCompare(), tooltip.getCompareWhere(), &scope) orelse break :blk null;
        // What is worn is not compared with itself.
        break :blk if (found == scope.row) null else found;
    };
    scope.other = other;
    // The one it is held against says what it is, and not how much worse.
    var other_scope = scope;
    other_scope.row = other;
    other_scope.other = null;
    other_scope.index = 0;

    const room = window.inset(@round(margin * scale), @round(margin * scale));
    var first = try Card.of(pass, tooltip, scope, "", room) orelse return;
    var second = if (other != null) try Card.of(pass, tooltip, other_scope, tooltip.getCompareTitle(), room) else null;
    if (leads) {
        tip.is_empty = false;
        tip.rows = .{ if (scope.row) |row| row.identity else 0, if (other) |row| row.identity else 0 };
    }
    first.row = if (is_pinned) first_row + tip.number * 2 else 0;
    if (second) |*card| card.row = if (is_pinned) first_row + tip.number * 2 + 1 else 0;

    const gap = @round(between * scale);
    var size = first.size;
    // Side by side, or one under the other in a window that is too narrow for both.
    const is_stacked = if (second) |*card| first.size[0] + gap + card.size[0] > room.w else false;
    if (second) |*card| {
        const along: usize = if (is_stacked) 1 else 0;
        size[along] += gap + card.size[along];
        size[1 - along] = @max(size[1 - along], card.size[1 - along]);
    }
    var spot = if (is_pinned and tip.place != null)
        Place{ .x = tip.place.?[0] * scale, .y = tip.place.?[1] * scale, .is_leftward = tip.is_leftward }
    else
        placeFor(tooltip.side, anchor.?, if (tip.at) |at| .{ at[0] * scale, at[1] * scale } else null, size, room, scale);
    spot.x = @round(std.math.clamp(spot.x, room.x, @max(room.right() - size[0], room.x)));
    spot.y = @round(std.math.clamp(spot.y, room.y, @max(room.bottom() - size[1], room.y)));
    if (leads and !is_pinned) {
        tip.place = .{ spot.x / scale, spot.y / scale };
        tip.is_leftward = spot.is_leftward;
    }

    const from = pass.out.items.len;
    const states: theme_mod.States = if (is_pinned) .initOne(.selected) else .empty;
    var places = [2][2]f32{ .{ spot.x, spot.y }, .{ spot.x, spot.y } };
    if (second) |*card| {
        if (is_stacked) {
            places[1][1] += first.size[1] + gap;
        } else if (spot.is_leftward) {
            // What it is about stands nearest to it.
            places[0][0] += card.size[0] + gap;
        } else {
            places[1][0] += first.size[0] + gap;
        }
    }
    try first.draw(pass, tip.spot.entity, places[0], states);
    if (second) |*card| try card.draw(pass, tip.spot.entity, places[1], states);
    for (pass.out.items[from..]) |*node| {
        node.over = true;
        if (is_pinned) continue;
        node.is_ghost = true;
        node.focusable = false;
    }
}

/// What it is about, as it is drawn: the widget, the row of the list, or the piece of the
/// link the pointer is on. Null when that is not in sight.
fn anchorOf(pass: *const Pass, tip: *const Tip) ?Rect {
    var found: ?Rect = null;
    for (pass.out.items) |*node| {
        if (node.entity != tip.spot.entity or node.row != tip.spot.row or node.is_ghost) continue;
        if (node.piece != tip.spot.piece and tip.spot.piece != 0) continue;
        if (!node.isSeen()) continue;
        const seen = if (node.clip) |clip| node.rect.meet(clip) else node.rect;
        const is_here = if (tip.at) |at| seen.holds(at[0] * pass.scale, at[1] * pass.scale) else true;
        if (found == null or is_here) found = seen;
        if (is_here) break;
    }
    return found;
}

/// The first row of a table that is as `where` wants it; none when that asks for a value
/// there is not.
fn rowWanted(pass: *Pass, items: []const u8, where: []const u8, scope: *const words.Scope) Error!?*const data.Row {
    const tables = pass.options.data orelse return null;
    const set = tables.find(items) orelse return null;
    if (words.lacks(where, scope)) return null;
    const filter = try conditions.Filter.of(pass.arena, where, scope);
    for (set.rows.items) |*row| if (filter.passes(row)) return row;
    return null;
}

const Place = struct {
    x: f32,
    y: f32,
    /// It stands to the left of what it is about.
    is_leftward: bool = false,
};

/// Where something `size` big stands beside `anchor`.
fn placeFor(side: Side, anchor: Rect, at: ?[2]f32, size: [2]f32, room: Rect, scale: f32) Place {
    const gap = @round(air * scale);
    const by_pointer = side == .pointer and at != null;
    const past = @round(beside_pointer * scale) - gap;
    const box: Rect = if (by_pointer) .{ .x = at.?[0], .y = at.?[1], .w = past, .h = past } else anchor;
    // Under something wide it begins where the pointer is.
    const along = if (at != null and box.w > size[0]) at.?[0] else box.x;
    const places = [_]Place{
        .{ .x = box.right() + gap, .y = box.y },
        .{ .x = box.x - gap - size[0], .y = box.y, .is_leftward = true },
        .{ .x = along, .y = box.bottom() + gap },
        .{ .x = along, .y = box.y - gap - size[1] },
    };
    switch (side) {
        .right => return places[0],
        .left => return places[1],
        .below => return places[2],
        .above => return places[3],
        .auto, .pointer => {},
    }
    if (places[0].x + size[0] <= room.right()) return places[0];
    if (places[1].x >= room.x) return places[1];
    if (places[2].y + size[1] <= room.bottom()) return places[2];
    if (places[3].y >= room.y) return places[3];
    // No side has room for all of it: the one with the most.
    return if (room.bottom() - box.bottom() >= box.y - room.y) places[2] else places[3];
}

/// Whether a panel has something to say of the row: a value named in it that is something,
/// and its own `ShowWhen` when it has one.
fn hasWords(world: *const World, template: Entity, scope: *const words.Scope) bool {
    if (world.getComponent(template, components.ShowWhen)) |shown| {
        if (shown.effect == .show) return conditions.met(shown.getWhen(), scope);
    }
    var tally = Tally{ .scope = scope };
    tally.look(world, template, 0);
    return !tally.counted.isEmpty();
}

const Tally = struct {
    scope: *const words.Scope,
    counted: words.Counted = .{},

    fn look(self: *Tally, world: *const World, entity: Entity, depth: usize) void {
        if (depth >= layout.max_depth) return;
        view_mod.forEachLine(world, entity, self, note);
        for (world.getChildren(entity) orelse &.{}) |child| self.look(world, child, depth + 1);
    }

    fn note(self: *Tally, line: []const u8) void {
        self.counted.add(strings_mod.spoken(self.scope.strings, line), self.scope);
    }
};

/// One box: a line, or a panel of the screen.
const Card = struct {
    tooltip: *const Tooltip,
    scope: words.Scope,
    template: ?Entity = null,
    /// What it says when it has no template, and what stands over it.
    source: []const u8 = "",
    title: []const u8 = "",
    title_height: f32 = 0,
    size: [2]f32 = .{ 0, 0 },
    /// What tells its pieces from those of the other tooltips; 0 in one that is only
    /// looked at.
    row: u32 = 0,
    /// The name of its style, with the row's values in it.
    style: []const u8,

    /// Null when it has nothing to say.
    fn of(pass: *Pass, tooltip: *const Tooltip, scope: words.Scope, title: []const u8, room: Rect) Error!?Card {
        var inner = try passFor(pass, scope, 0);
        var card = Card{ .tooltip = tooltip, .scope = scope, .style = try inner.plainLine(tooltip.getStyle()) };
        if (tooltip.template_len != 0) {
            const template = panelNamed(pass.world, tooltip.getTemplate()) orelse return null;
            if (!hasWords(pass.world, template, &scope)) return null;
            card.template = template;
            card.size = try inner.sizeOf(template, .{ .box = room, .open = .{ true, true } });
            card.size = .{ @min(@ceil(card.size[0]), room.w), @min(@ceil(card.size[1]), room.h) };
        } else {
            const line = strings_mod.spoken(scope.strings, tooltip.getText());
            if (words.lacksAll(line, &scope)) return null;
            card.source = try inner.richLine(line, line);
            if (std.mem.trim(u8, card.source, " \n\t").len == 0) return null;
            var node = try card.box(pass, .empty);
            const edge = try card.edgeOf(pass);
            const wide = @min(@round(tooltip.width * pass.scale), room.w) - edge * 2;
            node.wrap = true;
            const natural = try rich_layout.sizeOfWords(pass, &node, card.source, @max(wide, 1));
            card.size = .{ @round(natural[0] + edge * 2), @round(natural[1] + edge * 2) };
        }
        if (title.len != 0) {
            card.title = try inner.line(title);
            const node = try card.titleNode(pass);
            card.title_height = @round(pass.metricsOf(&node).lineHeight(node.text_size) + between * pass.scale);
            card.size[1] += card.title_height;
        }
        return card;
    }

    /// The room between the box and its words.
    fn edgeOf(self: *const Card, pass: *Pass) Error!f32 {
        const look = try pass.lookOf(self.style, .empty);
        const own = if (look) |style| style.padding else -1;
        return @round((if (own >= 0) own else own_padding) * pass.scale);
    }

    fn box(self: *const Card, pass: *Pass, states: theme_mod.States) Error!Node {
        const theme = pass.options.theme;
        const look = try pass.lookOf(self.style, states);
        var node = Node{ .depth = 1, .kind = .part, .part = .tip };
        look_mod.applyBox(&node, theme, pass.scale, .{}, look, "surface");
        look_mod.applyWords(&node, theme, pass.scale, .{}, look, "text");
        if (look == null) {
            node.border = look_mod.strokePixels(1, pass.scale);
            node.border_color = theme.muted;
        }
        if (states.contains(.selected)) markKept(pass, &node, self.style);
        node.align_x = 0;
        return node;
    }

    /// When the theme says nothing of one that is kept, its edge does.
    fn markKept(pass: *const Pass, node: *Node, style: []const u8) void {
        if (pass.options.theme.styleIn(style, .selected) != null) return;
        node.border = look_mod.strokePixels(2, pass.scale);
        node.border_color = pass.options.theme.accent;
    }

    fn titleNode(self: *const Card, pass: *Pass) Error!Node {
        const theme = pass.options.theme;
        var node = Node{ .depth = 1, .kind = .part, .part = .words, .text = self.title };
        look_mod.applyWords(&node, theme, pass.scale, .{ .size = theme.text_sm }, try pass.lookOf("tooltip_title", .empty), "muted");
        node.align_x = 0;
        node.wrap = false;
        return node;
    }

    fn draw(self: *const Card, pass: *Pass, owner: Entity, corner: [2]f32, states: theme_mod.States) Error!void {
        const whole = (Rect{ .x = corner[0], .y = corner[1], .w = self.size[0], .h = self.size[1] }).bounded().snapped();
        const at = pass.out.items.len;
        try self.drawBox(pass, owner, .{ .x = whole.x, .y = whole.y + self.title_height, .w = whole.w, .h = whole.h - self.title_height }, states);
        if (self.title.len == 0 or pass.out.items.len == at) return;
        const under = pass.out.items[at].color;

        var line = try self.titleNode(pass);
        line.entity = owner;
        line.name = pass.world.getName(owner) orelse "";
        line.row = self.row;
        const side = @round(title_air * pass.scale);
        const words_wide = @ceil(pass.metricsOf(&line).width(self.title, line.text_size));
        line.rect = .{ .x = whole.x, .y = whole.y, .w = @min(words_wide + side * 2, whole.w), .h = self.title_height };
        // On a plate of its own, or it is read together with the words behind it.
        var plate = Node{ .entity = owner, .depth = 1, .kind = .part, .part = .box, .name = line.name, .row = self.row, .rect = line.rect, .content = line.rect };
        look_mod.applyBox(&plate, pass.options.theme, pass.scale, .{}, try pass.lookOf("tooltip_title", .empty), "none");
        if (plate.color[3] == 0 and plate.texture.len == 0) plate.color = under;
        try pass.out.append(pass.allocator, plate);
        line.content = line.rect.inset(side, 0);
        try pass.setRuns(&line, line.content, .dots);
        try pass.out.append(pass.allocator, line);
    }

    fn drawBox(self: *const Card, pass: *Pass, owner: Entity, rect: Rect, states: theme_mod.States) Error!void {
        const name = pass.world.getName(owner) orelse "";
        if (self.template) |template| {
            var inner = try passFor(pass, self.scope, self.row);
            const is_kept = states.contains(.selected);
            if (is_kept) inner.chosen = template;
            const from = pass.out.items.len;
            try inner.emit(template, null, rect, 1);
            if (!is_kept or pass.out.items.len == from) return;
            const style = pass.world.getComponent(template, components.Panel).?.getStyle();
            return markKept(pass, &pass.out.items[from], try inner.plainLine(style));
        }
        const edge = try self.edgeOf(pass);
        var node = try self.box(pass, states);
        node.entity = owner;
        node.name = name;
        node.row = self.row;
        node.rect = rect;
        node.content = rect.inset(edge, edge);
        node.wrap = true;
        node.words_apart = true;
        try pass.out.append(pass.allocator, node);
        try rich_layout.layWords(pass, self.source, .{ .index = pass.out.items.len - 1, .box = node.content, .depth = 2 });
    }
};

/// The same walk with the names of what a tooltip is about.
pub fn passFor(outer: *Pass, scope: words.Scope, row: u32) Error!Pass {
    var pass = outer.*;
    // The same panel is another size for another row.
    const fits = try outer.working.create(layout.Fits);
    fits.* = .empty;
    pass.fits = fits;
    pass.scope = scope;
    pass.row = .{ .identity = row };
    pass.within = 1;
    pass.clip = null;
    return pass;
}

/// The panel of the screen a `Tooltip.template` names.
pub fn panelNamed(world: *const World, name: []const u8) ?Entity {
    for (world.entitiesWith(components.Panel)) |entity| {
        if (std.mem.eql(u8, world.getName(entity) orelse "", name)) return entity;
    }
    return null;
}

test {
    _ = @import("tips_tests.zig");
}

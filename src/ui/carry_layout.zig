//! **Dragging, as it looks** (docs/UI.md -> "Drag and drop"): every slot says whether it
//! takes what is in the hand, what was taken is faint where it was, and the thing itself
//! goes with the pointer or the focus, over every screen.
const std = @import("std");
const carry = @import("carry.zig");
const components = @import("../components/mod.zig");
const conditions = @import("conditions.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const theme_mod = @import("theme.zig");
const tips = @import("tips.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");

const Error = layout.Pass.Error;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Entity = sparse_set.Entity;

/// How much is seen of what is in the hand, of the place it was taken from, and of a slot
/// that does not take it.
const hand_share: f32 = 0.9;
const left_share: f32 = 0.35;
const refused_share: f32 = 0.45;
/// How much of the accent lies over the slot it would go to.
const wanted_share: f32 = 0.35;

/// What the slot `entity` says to what is in the hand; `.none` while nothing is.
pub fn answerOf(pass: *const Pass, entity: Entity, row: ?*const data.Row, index: usize) carry.Answer {
    const view = pass.options.view orelse return .none;
    const carried = view.carried orelse return .none;
    return carried.answer(&.{
        .world = pass.world,
        .spot = .{ .entity = entity, .row = if (row) |found| found.identity else 0 },
        .row = row,
        .index = index,
        .outside = pass.scope.outside,
        .strings = pass.scope.strings,
    });
}

/// The state a theme's style may say something of.
pub fn stateOf(answer: carry.Answer) ?theme_mod.State {
    return switch (answer) {
        .takes => .takes,
        .refuses => .refuses,
        .none, .home => null,
    };
}

/// Whether a widget, or a row of a list, can be taken now.
pub fn canTake(pass: *const Pass, entity: Entity, scope: *const words.Scope) bool {
    if (pass.options.view == null) return false;
    const draggable = pass.world.getComponent(entity, components.Draggable) orelse return false;
    if (scope.row) |row| if (pass.world.hasComponent(entity, components.List)) {
        if (carry.isBare(row, pass.world.getComponent(entity, components.DropSlot))) return false;
    };
    return conditions.met(draggable.getWhen(), scope);
}

/// What a slot shows when its `style` says nothing of it: an edge when it takes the thing,
/// filled where it would go, and the theme's danger there when it does not.
pub fn mark(pass: *const Pass, node: *Node, answer: carry.Answer, style: []const u8, is_pointed: bool) void {
    node.offer = answer;
    const state = stateOf(answer) orelse return;
    node.is_wanted = is_pointed;
    const theme = pass.options.theme;
    if (style.len != 0 and theme.styleIn(style, state) != null) return;
    if (answer == .refuses and !is_pointed) return;
    node.border = @max(node.border, look_mod.strokePixels(2, pass.scale));
    node.border_color = if (answer == .takes) theme.accent else theme.danger;
    if (answer == .takes and is_pointed) node.color = over(node.color, look_mod.faded(theme.accent, wanted_share));
}

/// One colour laid over another.
fn over(under: theme_mod.Color, top: theme_mod.Color) theme_mod.Color {
    const share = top[3] + under[3] * (1 - top[3]);
    if (share <= 0) return under;
    var out: theme_mod.Color = undefined;
    for (0..3) |channel| out[channel] = (top[channel] * top[3] + under[channel] * under[3] * (1 - top[3])) / share;
    out[3] = share;
    return out;
}

/// After everything else of the screen: what is faint, and what is in the hand.
pub fn finish(pass: *Pass) Error!void {
    const view = pass.options.view orelse return;
    const carried = view.carried orelse return;
    const is_from_here = carried.world == pass.world;
    const nodes = pass.out.items;
    for (nodes, 0..) |*node, index| {
        const is_left = is_from_here and node.offer != .takes and isAt(node, carried.spot);
        if (is_left) {
            fadeTree(nodes, index, left_share);
        } else if (node.offer == .refuses and !node.is_wanted) {
            fadeTree(nodes, index, refused_share);
        }
    }
    if (is_from_here) try addHeld(pass, carried);
}

/// Whether a node is the whole of what is at `spot`.
fn isAt(node: *const Node, spot: view_mod.Spot) bool {
    if (spot.row == 0) return node.entity == spot.entity and node.part == .none;
    return node.part == .row and node.list == spot.entity and node.row == spot.row;
}

/// A node and everything in it.
pub fn fadeTree(nodes: []Node, index: usize, share: f32) void {
    fade(&nodes[index], share);
    for (nodes[index + 1 ..]) |*node| {
        if (node.depth <= nodes[index].depth) return;
        fade(node, share);
    }
}

/// Everything a node draws, its picture too, seen through this much.
pub fn fade(node: *Node, share: f32) void {
    node.drawn.seen *= share;
}

/// The thing itself: the row as its list shows it, or the widget, where the hand is.
fn addHeld(pass: *Pass, carried: *const carry.Carried) Error!void {
    if (pass.options.arena == null) return;
    const scale = pass.scale;
    const rect = (Rect{ .x = carried.at[0] * scale, .y = carried.at[1] * scale, .w = carried.size[0] * scale, .h = carried.size[1] * scale }).bounded().snapped();
    if (rect.w <= 0 or rect.h <= 0) return;
    const entity = carried.spot.entity;
    const from = pass.out.items.len;
    const list = pass.world.getComponent(entity, components.List);
    var scope = words.Scope{ .outside = pass.scope.outside, .strings = pass.scope.strings };
    if (carried.table_len != 0) scope.row = carried.row();
    var inner = try tips.passFor(pass, scope, 0);
    // It goes with the hand, and by nothing else.
    inner.moves = null;
    if (list) |shown| {
        const style = shown.getRowStyle();
        var box = Node{ .entity = entity, .depth = 1, .kind = .part, .part = .held, .name = pass.world.getName(entity) orelse "", .rect = rect, .content = rect };
        look_mod.applyBox(&box, pass.options.theme, scale, .{}, try pass.lookOf(style, .empty), "surface");
        if (box.color[3] == 0 and box.texture.len == 0) box.color = pass.options.theme.surface;
        try pass.out.append(pass.allocator, box);
        const template = for (pass.world.getChildren(entity) orelse &.{}) |child| {
            if (layout.kindOf(pass.world, child) != null) break child;
        } else null;
        if (template) |found| {
            try inner.emit(found, null, rect, 2);
        } else {
            // A table's row is as long as its columns: what is carried is its first value.
            var line: [components.ui_list_mod.max_value_len + 16]u8 = undefined;
            const columns = shown.getColumns();
            const value = if (columns.len != 0) columns[0].getValue() else "value";
            var node = Node{ .entity = entity, .depth = 2, .kind = .part, .part = .words, .rect = rect, .wrap = false };
            node.content = rect.inset(@round(8 * scale), 0);
            node.text = try inner.line(if (std.mem.indexOfScalar(u8, value, '{') != null) value else std.fmt.bufPrint(&line, "{{item.{s}}}", .{value}) catch value);
            look_mod.applyWords(&node, pass.options.theme, scale, .{}, try pass.lookOf(style, .empty), "text");
            try pass.setRuns(&node, node.content, .dots);
            try pass.out.append(pass.allocator, node);
        }
    } else {
        try inner.emit(entity, null, rect, 1);
    }
    for (pass.out.items[from..]) |*node| {
        node.over = true;
        node.is_ghost = true;
        node.focusable = false;
        node.focused = false;
        node.offer = .none;
        node.lifts = false;
        fade(node, hand_share);
    }
}

/// **Where a thing would go from here**: the slot that is under a point, or round what has
/// the focus. A box or a button without one hides what is behind it.
pub fn slotUnder(nodes: []const Node, at: [2]f32) ?usize {
    var index = nodes.len;
    while (index > 0) {
        index -= 1;
        const node = &nodes[index];
        if (node.is_ghost or !node.isUnder(at[0], at[1])) continue;
        if (slotAround(nodes, index)) |slot| return slot;
        if (node.focusable or @import("interact.zig").isBox(node)) return null;
    }
    return null;
}

/// What hides everything behind it from a thing that is let go at `at`: the button or the box
/// on top there.
pub fn coverAt(nodes: []const Node, at: [2]f32) ?usize {
    var index = nodes.len;
    while (index > 0) {
        index -= 1;
        const node = &nodes[index];
        if (node.is_ghost or !node.isUnder(at[0], at[1])) continue;
        if (node.focusable or @import("interact.zig").isBox(node)) return index;
    }
    return null;
}

pub fn slotAround(nodes: []const Node, from: usize) ?usize {
    var at: ?usize = from;
    while (at) |index| : (at = nodes[index].parent) if (nodes[index].offer != .none) return index;
    return null;
}

/// The thing round the node at `from` that can be taken.
pub fn liftAround(nodes: []const Node, from: usize) ?usize {
    var at: ?usize = from;
    while (at) |index| : (at = nodes[index].parent) if (nodes[index].lifts) return index;
    return null;
}

/// Where a node is, as a place of its screen.
pub fn spotOf(node: *const Node) view_mod.Spot {
    if (node.part == .row) return .{ .entity = node.list, .row = node.row };
    return .{ .entity = node.entity, .row = node.row };
}

test {
    _ = @import("carry_tests.zig");
}

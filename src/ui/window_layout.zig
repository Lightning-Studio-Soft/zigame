//! **A player's window, as rectangles** (docs/UI.md -> "Windows a player arranges"): where
//! its panel stands for this player, the bar over it with its title, its lock and its
//! cross, and the corner it is made bigger at.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const popup = @import("popup.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const theme_mod = @import("theme.zig");
const view_mod = @import("view.zig");
const windows_mod = @import("windows.zig");

const Entity = sparse_set.Entity;
const Error = layout.Pass.Error;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Style = theme_mod.Style;
const States = theme_mod.States;
const Window = components.Window;

/// The pieces of a window that are pressed by themselves (`Spot.piece`).
pub const title_piece: u32 = 1;
pub const lock_piece: u32 = 2;
pub const close_piece: u32 = 3;

// What no style says, pixels at 1080p.
const title_size: f32 = 22;
const title_padding: f32 = 8;
const title_side: f32 = 14;
/// Between a button of the bar and the bar's edge.
const button_inset: f32 = 4;
const grip_size: f32 = 18;
/// How much of the words' colour the line under the bar has, and a button under the
/// pointer; and of the accent a bar that is in the hand.
const line_share: f32 = 0.16;
const hover_share: f32 = 0.16;
const held_share: f32 = 0.35;
/// How big a button's cross or lock is in it.
const mark_share: f32 = 0.42;

/// Where the panel of `entity` stands: what its file says, unless this player put it
/// somewhere else.
pub fn placed(pass: *Pass, entity: Entity, window: *const Window, raw: Rect) Error!Rect {
    const view = pass.options.view orelse return raw;
    if (pass.options.is_design or !pass.row.isNone()) return raw;
    const scale = pass.scale;
    const own = windows_mod.Box{ .at = .{ raw.x / scale, raw.y / scale }, .size = .{ raw.w / scale, raw.h / scale } };
    if (popup.leads(pass)) try view.windows.own.put(view.allocator, entity, own);
    const place = view.windows.places.get(entity) orelse return raw;
    const limits = windows_mod.Limits{
        .least = .{ window.min_size[0], window.min_size[1] },
        .most = .{ window.max_size[0], window.max_size[1] },
        .room = .{ @as(f32, @floatFromInt(pass.options.width)) / scale, @as(f32, @floatFromInt(pass.options.height)) / scale },
    };
    const box = windows_mod.boxOf(own, place, &limits);
    if (std.meta.eql(box, own)) return raw;
    return .{ .x = box.at[0] * scale, .y = box.at[1] * scale, .w = box.size[0] * scale, .h = box.size[1] * scale };
}

/// How wide the bar over a window has to be for its words and its buttons, and how tall it
/// is, physical pixels; nothing without one.
pub fn barSize(pass: *Pass, window: *const Window) Error![2]f32 {
    if (window.title_len == 0) return .{ 0, 0 };
    const look = try lookOf(pass, window, "title", .empty);
    var node = Node{ .kind = .part, .part = .title_bar };
    applyTitle(pass, &node, look);
    const metrics = pass.metricsOf(&node);
    const padding: f32 = if (look) |found| (if (found.padding >= 0) found.padding else title_padding) else title_padding;
    const buttons: f32 = @floatFromInt(@as(u8, @intFromBool(window.locks)) + @intFromBool(window.closes));
    const least = layout.leastPressed(pass.scale) + if (buttons > 0) 2 * @round(button_inset * pass.scale) else 0;
    const tall = @max(@ceil(metrics.lineHeight(node.text_size)) + 2 * @round(padding * pass.scale), least);
    const words = @ceil(metrics.width(try pass.line(window.getTitle()), layout.drawnSize(node.text_size)));
    return .{ words + 2 * @round(title_side * pass.scale) + buttons * tall + 1, tall };
}

fn applyTitle(pass: *Pass, node: *Node, look: ?*const Style) void {
    look_mod.applyWords(node, pass.options.theme, pass.scale, .{ .size = sizeOf(look), .bold = look == null or look.?.size <= 0 }, look, "text");
}

/// The bar over the panel that is node `index`, and less room under it. Gives the box
/// what is in the window is seen through.
pub fn layoutBar(pass: *Pass, window: *const Window, index: usize, depth: u16) Error!Rect {
    const height = (try barSize(pass, window))[1];
    const theme = pass.options.theme;
    const scale = pass.scale;
    const frame = pass.out.items[index];
    const edge = frame.border;
    var inside = Rect{ .x = frame.rect.x + edge, .y = frame.rect.y + edge, .w = @max(frame.rect.w - edge * 2, 0), .h = @max(frame.rect.h - edge * 2, 0) };
    if (height <= 0) return inside;
    const strip = (Rect{ .x = inside.x, .y = inside.y, .w = inside.w, .h = @min(height, inside.h) }).snapped();
    // The height first: a rectangle made of itself reads what is already the new one.
    inside.h = @max(inside.bottom() - strip.bottom(), 0);
    inside.y = strip.bottom();
    const content = &pass.out.items[index].content;
    const top = @max(content.y - frame.rect.y - edge, 0) + strip.bottom();
    content.h = @max(content.bottom() - top, 0);
    content.y = top;

    const place = if (pass.options.view) |view| view.windows.placeOf(frame.entity) else windows_mod.Place{};
    var bar = pieceOf(pass, index, depth, .title_bar, title_piece, strip);
    const states = statesOf(pass, &bar);
    const is_held = states.contains(.pressed);
    bar.focusable = pass.options.view != null and !place.is_locked and (window.moves or window.resizes);
    const look = try lookOf(pass, window, "title", states);
    look_mod.applyBox(&bar, theme, scale, .{}, look, "none");
    if (is_held and lacks(pass, window, "title", .pressed)) bar.color = look_mod.faded(theme.accent, held_share);
    if (look == null or look.?.radius < 0) bar.radius = @max(frame.radius - edge, 0);
    if (bar.focused and lacks(pass, window, "title", .focus)) ring(pass, &bar);
    applyTitle(pass, &bar, look);
    bar.text = try pass.line(window.getTitle());
    bar.align_x = 0;
    bar.wrap = false;

    const inset = @round(button_inset * scale);
    const size = @max(strip.h - inset * 2, 0);
    var right = strip.right() - inset;
    var buttons: [2]?Node = .{ null, null };
    if (window.closes) {
        buttons[1] = try buttonOf(pass, window, index, depth + 1, .{ .x = right - size, .y = strip.y + inset, .w = size, .h = size }, close_piece, .cross);
        right -= size + inset;
    }
    if (window.locks) {
        buttons[0] = try buttonOf(pass, window, index, depth + 1, .{ .x = right - size, .y = strip.y + inset, .w = size, .h = size }, lock_piece, if (place.is_locked) .lock else .unlock);
        right -= size + inset;
    }
    const side = @round(title_side * scale);
    if (pass.options.arena != null) try pass.setRuns(&bar, .{ .x = strip.x + side, .y = strip.y, .w = @max(right - strip.x - side * 2, 0), .h = strip.h }, .dots);
    try pass.out.append(pass.allocator, bar);
    const bar_index = pass.out.items.len - 1;
    // The buttons come first: the walk goes along them (`walk.zig`).
    for (buttons) |made| if (made) |button| {
        var under = button;
        under.parent = bar_index;
        try pass.out.append(pass.allocator, under);
    };
    if (!isFilled(look)) {
        const thick = look_mod.strokePixels(1, scale);
        var line = pieceOf(pass, bar_index, depth + 1, .underline, 0, .{ .x = strip.x, .y = strip.bottom() - thick, .w = strip.w, .h = thick });
        line.color = look_mod.faded(theme.text, line_share);
        try pass.out.append(pass.allocator, line);
    }
    return inside;
}

fn buttonOf(pass: *Pass, window: *const Window, index: usize, depth: u16, rect: Rect, piece: u32, mark: layout.Mark) Error!Node {
    const theme = pass.options.theme;
    var node = pieceOf(pass, index, depth, .window_button, piece, rect);
    const states = statesOf(pass, &node);
    node.focusable = pass.options.view != null;
    const look = try lookOf(pass, window, "button", states);
    look_mod.applyBox(&node, theme, pass.scale, .{}, look, "none");
    if (node.hovered and lacks(pass, window, "button", .hover)) node.color = if (isFilled(look)) look_mod.brighter(node.color) else look_mod.faded(theme.text, hover_share);
    if (look == null or look.?.radius < 0) node.radius = @floor(node.rect.h / 5);
    if (node.focused and lacks(pass, window, "button", .focus)) ring(pass, &node);
    look_mod.applyWords(&node, theme, pass.scale, .{}, look, "text");
    const size = @round(node.rect.h * mark_share);
    node.mark = mark;
    node.mark_rect = (Rect{ .x = node.rect.x + (node.rect.w - size) / 2, .y = node.rect.y + (node.rect.h - size) / 2, .w = size, .h = size }).snapped();
    return node;
}

/// The corner a window is made bigger at, over what is in it, and the edges the pointer is
/// at.
pub fn layoutGrip(pass: *Pass, window: *const Window, index: usize, depth: u16) Error!void {
    if (!window.resizes) return;
    const frame = pass.out.items[index];
    if (pass.options.view) |view| {
        if (view.windows.placeOf(frame.entity).is_locked) return;
        const edge = &view.windows.edge;
        if (edge.entity == frame.entity) try lightEdges(pass, index, depth, edge.grip);
    }
    const size = @round(grip_size * pass.scale);
    if (frame.rect.w < size or frame.rect.h < size) return;
    const inset = frame.border + @round(2 * pass.scale);
    var node = pieceOf(pass, index, depth, .window_grip, 0, .{ .x = frame.rect.right() - size - inset, .y = frame.rect.bottom() - size - inset, .w = size, .h = size });
    // Its corner is found by where the pointer is (`window_input.zig`).
    node.is_ghost = true;
    const look = try lookOf(pass, window, "grip", .empty);
    look_mod.applyBox(&node, pass.options.theme, pass.scale, .{}, look, "none");
    look_mod.applyWords(&node, pass.options.theme, pass.scale, .{}, look, "muted");
    if (node.texture.len == 0) node.mark = .grip;
    node.mark_rect = node.rect;
    try pass.out.append(pass.allocator, node);
}

/// A line along each edge that would be dragged.
fn lightEdges(pass: *Pass, index: usize, depth: u16, grip: windows_mod.Grip) Error!void {
    const rect = pass.out.items[index].rect;
    const round = @min(pass.out.items[index].radius, @min(rect.w, rect.h) / 2);
    const thick = look_mod.strokePixels(2, pass.scale);
    var lines: [2]?Rect = .{ null, null };
    if (grip.x != 0) lines[0] = .{ .x = if (grip.x < 0) rect.x else rect.right() - thick, .y = rect.y + round, .w = thick, .h = rect.h - round * 2 };
    if (grip.y != 0) lines[1] = .{ .x = rect.x + round, .y = if (grip.y < 0) rect.y else rect.bottom() - thick, .w = rect.w - round * 2, .h = thick };
    for (lines) |found| if (found) |line| {
        var node = pieceOf(pass, index, depth, .window_grip, 0, line);
        node.is_ghost = true;
        node.color = pass.options.theme.accent;
        try pass.out.append(pass.allocator, node);
    };
}

/// The children of a screen, or of a panel that lays nothing out, as they lie on each
/// other: the windows among them change places so that the one pressed last is on top.
pub fn inOrder(pass: *Pass, children: []Entity) Error!void {
    const view = pass.options.view orelse return;
    if (pass.options.is_design or view.windows.raised.items.len == 0) return;
    var places: std.ArrayList(usize) = .empty;
    var those: std.ArrayList(Entity) = .empty;
    for (children, 0..) |entity, index| if (pass.world.hasComponent(entity, Window)) {
        try places.append(pass.working, index);
        try those.append(pass.working, entity);
    };
    if (those.items.len < 2) return;
    std.mem.sort(Entity, those.items, &view.windows, isLower);
    for (places.items, those.items) |index, entity| children[index] = entity;
}

fn isLower(held: *const windows_mod.Windows, left: Entity, right: Entity) bool {
    return held.heightOf(left) < held.heightOf(right);
}

// ─── What they share ─────────────────────────────────────────────────────────

fn pieceOf(pass: *Pass, index: usize, depth: u16, part: layout.Part, piece: u32, rect: Rect) Node {
    const owner = &pass.out.items[index];
    const snapped = rect.bounded().snapped();
    return .{
        .entity = owner.entity,
        .parent = index,
        .depth = depth,
        .kind = .part,
        .part = part,
        .piece = piece,
        .name = owner.name,
        .rect = snapped,
        .content = snapped,
        .clip = pass.clip,
    };
}

/// What the hands do with a piece, and what that is called in a style.
fn statesOf(pass: *Pass, node: *Node) States {
    const spot = view_mod.Spot{ .entity = node.entity, .piece = node.piece };
    var states: States = .empty;
    node.focused = pass.isFocusOn(spot);
    if (node.focused) states.insert(.focus);
    const view = pass.options.view orelse return states;
    if (view.hover.is(spot)) states.insert(.hover);
    const is_held = if (view.windows.held) |held| held.entity == node.entity and node.part == .title_bar else false;
    if (view.pressed.is(spot) or is_held) states.insert(.pressed);
    node.hovered = states.contains(.hover);
    return states;
}

/// `<style>_title`, else the theme's own `window_title`.
fn lookOf(pass: *Pass, window: *const Window, piece: []const u8, states: States) Error!?*const Style {
    var buffer: [name_room]u8 = undefined;
    return pass.lookOf(nameOf(pass, window, piece, &buffer), states);
}

fn lacks(pass: *Pass, window: *const Window, piece: []const u8, state: theme_mod.State) bool {
    var buffer: [name_room]u8 = undefined;
    return pass.options.theme.styleIn(nameOf(pass, window, piece, &buffer), state) == null;
}

const name_room = theme_mod.max_style_name_len * 2 + 2;

fn nameOf(pass: *Pass, window: *const Window, piece: []const u8, buffer: *[name_room]u8) []const u8 {
    for ([_][]const u8{ window.getStyle(), "window" }) |own| {
        const name = std.fmt.bufPrint(buffer, "{s}_{s}", .{ own, piece }) catch continue;
        if (pass.options.theme.style(name) != null) return name;
    }
    return "";
}

fn sizeOf(look: ?*const Style) f32 {
    return if (look) |found| (if (found.size > 0) found.size else title_size) else title_size;
}

fn isFilled(look: ?*const Style) bool {
    const found = look orelse return false;
    return found.fill_len != 0 or found.image_len != 0;
}

fn ring(pass: *Pass, node: *Node) void {
    node.border = @max(node.border, @round(pass.options.theme.focus_ring * pass.scale));
    node.border_color = pass.options.theme.focus;
}

test {
    _ = @import("window_layout_tests.zig");
}

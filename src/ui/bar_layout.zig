//! **A bar that is more than a box in a box** (docs/UI.md -> "Round bars"): a ring, a
//! pie, the shade of a cooldown, and one with a style of the theme's. The bar's own
//! node is what is behind; the filled part is a piece over it.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const value_layout = @import("value_layout.zig");

const Bar = components.Bar;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Error = Pass.Error;

/// How wide a ring is of its size, and how solid the shade over what is not ready is,
/// where nothing says.
const ring_share: f32 = 1.0 / 7.0;
const shade_share: f32 = 0.7;

/// Whether a bar has its filled part as a piece of its own.
pub fn isOne(bar: *const Bar) bool {
    return bar.shape != .bar or bar.style_len != 0;
}

/// What is behind the filled part.
pub fn describe(pass: *Pass, node: *Node, bar: *const Bar) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const style = try pass.plainLine(bar.getStyle());
    const look = if (style.len != 0) try pass.lookOf(style, .empty) else null;
    look_mod.applyBox(node, theme, scale, .{ .fill = try pass.plainLine(bar.getColor()), .radius = bar.radius }, look, if (bar.shape == .sweep) "none" else "surface");
    if (bar.shape == .bar) {
        // The filled part leaves the frame round it.
        const air = if (look) |found| (if (found.padding >= 0) @round(found.padding * scale) else node.border) else 0;
        node.content = node.rect.inset(air, air);
        return;
    }
    node.shape = bar.shape;
    node.turns = between(bar, 0, 1);
    if (bar.shape == .sweep) return;
    const side = @min(node.rect.w, node.rect.h);
    node.content = .{ .x = node.rect.x + (node.rect.w - side) / 2, .y = node.rect.y + (node.rect.h - side) / 2, .w = side, .h = side };
    node.rounded = node.radius > 0;
    node.radius = side / 2;
    if (bar.shape == .pie) return;
    const wide = if (bar.thickness > 0) bar.thickness * scale else side * ring_share;
    node.thickness = @min(@max(@round(wide), 1), side / 2);
}

/// The filled part of the bar that is node `index`.
pub fn layoutPieces(pass: *Pass, bar: *const Bar, index: usize, depth: u16) Error!void {
    const owner = pass.out.items[index];
    if (!(owner.fill > 0)) return;
    const theme = pass.options.theme;
    const style = try pass.plainLine(bar.getStyle());
    const look = if (style.len != 0) try value_layout.pieceLook(pass, style, "filled", .empty) else null;
    var node = Node{
        .entity = owner.entity,
        .parent = index,
        .depth = depth,
        .kind = .part,
        .part = .filled,
        .name = owner.name,
        .list = owner.list,
        .row = owner.row,
        .row_index = owner.row_index,
        .clip = pass.clip,
    };
    look_mod.applyBox(&node, theme, pass.scale, .{ .fill = try pass.plainLine(bar.getFillColor()) }, look, if (bar.shape == .sweep) "background" else "accent");
    if (bar.shape == .bar) {
        const filled = layout.fillRect(owner.content, owner.fill, bar.direction);
        node.rect = filled;
        if (look == null or look.?.radius < 0) node.radius = owner.radius;
        if (node.texture.len != 0) {
            // A picture is uncovered, not squeezed.
            node.rect = owner.content;
            node.clip = if (pass.clip) |clip| clip.meet(filled) else filled;
        }
    } else {
        node.rect = owner.rect;
        node.content = owner.content;
        node.shape = bar.shape;
        node.thickness = owner.thickness;
        node.rounded = owner.rounded;
        node.radius = owner.radius;
        node.turns = if (bar.shape == .sweep) between(bar, 1 - owner.fill, 1) else between(bar, 0, owner.fill);
        if (bar.shape == .sweep and bar.fill_color_len == 0 and (look == null or look.?.fill_len == 0)) node.color = look_mod.faded(theme.background, shade_share);
    }
    if (bar.shape == .bar) node.content = node.rect;
    try pass.out.append(pass.allocator, node);
}

/// Two shares of the way round as turns from the top, the first never after the
/// second.
fn between(bar: *const Bar, from: f32, to: f32) [2]f32 {
    const start = (if (std.math.isFinite(bar.start)) @rem(bar.start, 360) else 0) / 360;
    const arc = (if (std.math.isFinite(bar.arc)) std.math.clamp(bar.arc, 1, 360) else 360) / 360;
    if (bar.direction == .right_to_left) return .{ start - arc * to, start - arc * from };
    return .{ start + arc * from, start + arc * to };
}

test {
    _ = @import("bar_layout_tests.zig");
}

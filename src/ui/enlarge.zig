//! **Larger words and buttons on every screen** (`text.size`, docs/CONTROLS.md
//! → "The options"): a screen is laid out as if the window were smaller, so
//! its words, its pictures and the room round them grow together and stay
//! where its maker put them.
//!
//! As far as everything on it is still whole: what the player asked for, or
//! the largest step below at which no widget leaves the window or the room its
//! panel gives it, covers another it did not cover, or cuts off words it had
//! room for. A screen that is full already stays as it is.
const std = @import("std");
const layout_mod = @import("layout.zig");

const Node = layout_mod.Node;
const Rect = layout_mod.Rect;

/// How much smaller the next try is, and the most anybody can ask for.
const step: f32 = 0.05;
const most: f32 = 4;
/// A pixel of rounding is nobody's fault.
const slack: f32 = 1.5;
/// Past this many widgets only the edges are looked at, not each pair.
const most_paired: usize = 256;

/// A screen that changes with the window: what it does to its world to be laid
/// out `larger` than it was made (fewer rows, taller lines), and whether it can
/// be that large at all.
pub const Prepare = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, larger: f32) bool,

    fn at(self: ?Prepare, larger: f32) bool {
        const prepare = self orelse return true;
        return prepare.call(prepare.ctx, larger);
    }
};

/// **How much larger `world`'s screen can be shown**, from 1 to `wanted`; it is
/// left prepared for the answer.
pub fn fitting(allocator: std.mem.Allocator, world: *const layout_mod.World, options: layout_mod.Options, wanted: f32, prepare: ?Prepare) std.mem.Allocator.Error!f32 {
    var plain: std.ArrayList(Node) = .empty;
    defer plain.deinit(allocator);
    var larger: std.ArrayList(Node) = .empty;
    defer larger.deinit(allocator);
    const largest = if (wanted > 1) @min(wanted, most) else 1;
    var smaller: f32 = 0;
    while (largest - smaller * step > 1) : (smaller += 1) {
        const tries = largest - smaller * step;
        if (!Prepare.at(prepare, tries)) continue;
        // As it was made, with what it was just made to show.
        if (prepare != null or plain.items.len == 0) try layOut(allocator, world, options, 1, &plain);
        if (plain.items.len == 0) break;
        try layOut(allocator, world, options, tries, &larger);
        if (isWhole(plain.items, larger.items, options)) return tries;
    }
    _ = Prepare.at(prepare, 1);
    return 1;
}

fn layOut(allocator: std.mem.Allocator, world: *const layout_mod.World, options: layout_mod.Options, enlarged: f32, out: *std.ArrayList(Node)) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    var asked = options;
    asked.enlarged = enlarged;
    try layout_mod.layout(allocator, world, asked, out);
}

/// Whether everything the player could see and read before still can be.
fn isWhole(plain: []const Node, larger: []const Node, options: layout_mod.Options) bool {
    // Fewer or other widgets: a list that shows fewer rows is no fault, and
    // there is no telling which is which.
    if (plain.len != larger.len) return false;
    const measure = options.measure orelse layout_mod.syntheticMeasure();
    const wide: f32 = @floatFromInt(options.width);
    const tall: f32 = @floatFromInt(options.height);
    const window: Rect = .{ .x = 0, .y = 0, .w = wide, .h = tall };
    for (plain, larger) |*before, *after| {
        if (before.parent) |parent| {
            if (parent < plain.len and isInside(before.rect, plain[parent].content) and !isInside(after.rect, larger[parent].content)) return false;
        }
        if (!isRead(before)) continue;
        if (isInside(before.rect, window) and !isInside(after.rect, window)) return false;
        if (!isCut(before, measure) and isCut(after, measure)) return false;
    }
    if (plain.len > most_paired) return true;
    for (plain, larger, 0..) |*before, *after, index| {
        if (!isRead(before)) continue;
        for (plain[0..index], larger[0..index], 0..) |*other_before, *other_after, other| {
            if (!isRead(other_before) or isAbove(plain, other, index)) continue;
            if (!cover(before.rect, other_before.rect) and cover(after.rect, other_after.rect)) return false;
        }
    }
    return true;
}

/// A widget somebody reads or presses; a panel is only what it stands on.
fn isRead(node: *const Node) bool {
    return switch (node.kind) {
        .screen, .panel => false,
        .image => node.rect.w * node.rect.h > 0,
        else => true,
    };
}

fn isInside(rect: Rect, of: Rect) bool {
    return rect.x >= of.x - slack and rect.y >= of.y - slack and rect.right() <= of.right() + slack and rect.bottom() <= of.bottom() + slack;
}

fn cover(first: Rect, second: Rect) bool {
    return first.x + slack < second.right() and second.x + slack < first.right() and
        first.y + slack < second.bottom() and second.y + slack < first.bottom();
}

/// Words that have no room: too long for their line, or too tall for the box.
fn isCut(node: *const Node, measure: layout_mod.Measure) bool {
    if (node.text.len == 0 or node.content.w <= 0) return false;
    if (node.text_size > node.content.h + slack) return true;
    const wide = measure.call(measure.ctx, node.text, node.text_size, node.font);
    if (!node.wrap) return wide > node.content.w + slack;
    // Wrapped words need a line for each width of the box, and a little more
    // for where the lines break.
    const lines = @ceil(wide / node.content.w * 1.08);
    return lines * node.text_size * 1.2 > node.content.h + slack;
}

/// Whether the widget at `above` holds the one at `index`.
fn isAbove(nodes: []const Node, above: usize, index: usize) bool {
    var at = nodes[index].parent;
    // A parent comes before its children, so this ends.
    while (at) |parent| {
        if (parent == above) return true;
        if (parent >= nodes.len) return false;
        at = nodes[parent].parent;
    }
    return false;
}

test {
    _ = @import("enlarge_tests.zig");
}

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

/// What was found for one window: how much larger somebody wants it, and how much of that
/// there is room for.
pub const Found = struct { wanted: f32 = 1, larger: f32 = 1 };

/// Whoever knows what the player wants: asked when what the screen shows is another than it
/// was, with what was found for this window before (`kept.zig`).
pub const Ask = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, options: *const layout_mod.Options, before: Found) std.mem.Allocator.Error!Found,
};

/// How much smaller the next try is, and the most anybody can ask for.
const step: f32 = 0.05;
const most_wanted: f32 = 4;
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
    var plain: Laid = .init(allocator);
    defer plain.deinit();
    var larger: Laid = .init(allocator);
    defer larger.deinit();
    const largest = if (wanted > 1) @min(wanted, most_wanted) else 1;
    var smaller: f32 = 0;
    while (largest - smaller * step > 1) : (smaller += 1) {
        const tries = largest - smaller * step;
        if (!Prepare.at(prepare, tries)) continue;
        // As it was made, with what it was just made to show.
        if (prepare != null or plain.nodes.items.len == 0) try plain.layOut(world, options, 1);
        if (plain.nodes.items.len == 0) break;
        try larger.layOut(world, options, tries);
        if (isWhole(plain.nodes.items, larger.nodes.items, options)) return tries;
    }
    _ = Prepare.at(prepare, 1);
    return 1;
}

/// A box that is as big as what is in it, and has to stand in the window as a whole
/// however much that is (what somebody says, with eight answers).
pub const Box = struct {
    entity: layout_mod.Entity,
    /// What it leaves free over and under it, pixels at 1080p.
    room: f32 = 24,
    /// The smallest its screen gets, as a share of how it was made.
    least: f32 = 0.5,
    /// What was found the last time: most of the time it is that again.
    before: f32 = 1,
};

/// **How large a screen may be for `box` to stand in the window**: `wanted` where there
/// is room, and smaller than it was made where there is not. It is left prepared for
/// the answer.
pub fn standing(allocator: std.mem.Allocator, world: *const layout_mod.World, options: layout_mod.Options, box: Box, wanted: f32, prepare: ?Prepare) std.mem.Allocator.Error!f32 {
    var laid: Laid = .init(allocator);
    defer laid.deinit();
    const most: usize = @intFromFloat(@max(@round((@min(wanted, most_wanted) - box.least) / step), 0));
    var tries: usize = @min(most, @as(usize, @intFromFloat(@max(@round((box.before - box.least) / step), 0))));
    var stands = try standsAt(&laid, world, options, box, prepare, tries);
    if (stands) {
        while (tries < most) : (tries += 1) {
            if (try standsAt(&laid, world, options, box, prepare, tries + 1)) continue;
            stands = false;
            break;
        }
        if (!stands) _ = Prepare.at(prepare, sizeAt(box, tries));
    } else while (!stands and tries > 0) {
        tries -= 1;
        stands = try standsAt(&laid, world, options, box, prepare, tries);
    }
    return sizeAt(box, tries);
}

fn sizeAt(box: Box, tries: usize) f32 {
    const size = box.least + step * @as(f32, @floatFromInt(tries));
    // As its file has it, to the last bit.
    return if (@abs(size - 1) < step / 2) 1 else size;
}

fn standsAt(laid: *Laid, world: *const layout_mod.World, options: layout_mod.Options, box: Box, prepare: ?Prepare, tries: usize) std.mem.Allocator.Error!bool {
    const size = sizeAt(box, tries);
    if (!Prepare.at(prepare, size)) return false;
    try laid.layOut(world, options, size);
    const window: Rect = .{ .w = @floatFromInt(options.width), .h = @floatFromInt(options.height) };
    const clear = layout_mod.clearOf(options.theme, options.edges, window);
    const free = box.room * layout_mod.scaleOf(options.theme, options.width, options.height) * size;
    for (laid.nodes.items) |*node| {
        if (node.entity != box.entity) continue;
        return node.rect.y >= clear.y + free - slack and node.rect.bottom() <= clear.bottom() - free + slack;
    }
    // It is not seen now.
    return true;
}

/// A screen as it would be, and what its words are kept in.
const Laid = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,

    fn init(allocator: std.mem.Allocator) Laid {
        return .{ .allocator = allocator, .arena = .init(allocator) };
    }

    fn deinit(self: *Laid) void {
        self.nodes.deinit(self.allocator);
        self.arena.deinit();
    }

    /// As it is with nobody at it: a list is its row once, however many there are, and
    /// nothing is open, in a hand or scrolled away.
    fn layOut(self: *Laid, world: *const layout_mod.World, options: layout_mod.Options, enlarged: f32) std.mem.Allocator.Error!void {
        self.nodes.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        var asked = options;
        asked.enlarged = enlarged;
        asked.view = null;
        asked.kept = null;
        asked.working = null;
        asked.arena = self.arena.allocator();
        try layout_mod.layout(self.allocator, world, asked, &self.nodes);
        try self.leaveBarsOut();
    }

    /// The bar of what scrolls is there or not as there is room: no widget came or went.
    fn leaveBarsOut(self: *Laid) std.mem.Allocator.Error!void {
        const nodes = self.nodes.items;
        const places = try self.arena.allocator().alloc(usize, nodes.len);
        var count: usize = 0;
        for (nodes, places) |node, *place| {
            place.* = count;
            if (node.part == .scroll_track or node.part == .scroll_thumb) continue;
            nodes[count] = node;
            // A parent comes before its children, and a bar has none.
            if (node.parent) |parent| nodes[count].parent = places[parent];
            count += 1;
        }
        self.nodes.shrinkRetainingCapacity(count);
    }
};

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
        // What stands in something that scrolls has all the room it wants.
        const scrolls = before.clip != null;
        if (before.parent) |parent| {
            if (!scrolls and parent < plain.len and isInside(before.rect, plain[parent].content) and !isInside(after.rect, larger[parent].content)) return false;
        }
        if (!isRead(before)) continue;
        if (!scrolls and isInside(before.rect, window) and !isInside(after.rect, window)) return false;
        if (!isCut(before, measure) and isCut(after, measure)) return false;
    }
    if (plain.len > most_paired) return true;
    for (plain, larger, 0..) |*before, *after, index| {
        if (!isRead(before) or before.clip != null) continue;
        for (plain[0..index], larger[0..index], 0..) |*other_before, *other_after, other| {
            if (!isRead(other_before) or other_before.clip != null or isAbove(plain, other, index)) continue;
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
    if (node.cut > slack) return true;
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

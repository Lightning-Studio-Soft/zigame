//! **Where the focus goes by how a screen is built** (docs/UI.md -> "Navigation"): a
//! panel that lays its children out in a column knows which of them comes next, so down
//! from a short button on the left is the next line of the page, and not whatever has
//! its middle nearest.
//!
//! From the widget outwards each panel is asked in turn. A column for up and down, and a
//! row for left and right, goes on to the next of its children with something in it to
//! focus. One that lays out the other way has nothing that way and is left. Where
//! children stand anywhere (no layout, a grid, the screen itself) the nearest box counts.
//!
//! This is for a screen with one of the widgets that came with it. One of buttons alone
//! is walked by the middles of its widgets, as it was from the first version on
//! (`navigation.zig`), and a recording of somebody in such a menu goes where it went.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const navigation = @import("navigation.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;

const Direction = navigation.Direction;
const Entity = sparse_set.Entity;
const Node = layout.Node;
const Rect = layout.Rect;
const null_entity = sparse_set.null_entity;

/// How much a pixel that two boxes' middles are off counts, where nothing else tells two
/// places apart.
const off_weight: f32 = 0.1;

/// Whether a screen has anything in it that came with this walk.
pub fn isFor(nodes: []const Node) bool {
    for (nodes) |*node| {
        if (node.scroll != .none or node.part == .link or node.part == .title_bar) return true;
        switch (node.kind) {
            .list, .field, .slider, .toggle, .tabs, .dropdown => return true,
            .model => if (node.focusable) return true,
            else => {},
        }
    }
    return false;
}

/// One step of the focus.
pub const Walk = struct {
    world: *const World,
    nodes: []const Node,
    from: usize,
    direction: Direction,
    /// The list that is left: nothing in its rows is further that way.
    skipped: Entity = null_entity,

    /// What each panel's own order says of this step.
    const Flow = enum { along, across, free };

    /// Where the focus goes; null when there is nothing that way.
    pub fn next(self: *const Walk) ?usize {
        var child = self.from;
        if (self.barAround()) |bar| {
            if (self.fromBar(bar)) |index| return index;
            child = self.nodes[bar].parent orelse return null;
        } else if (self.skipped != null_entity) {
            if (self.direction == .up) if (self.titleAbove()) |index| return index;
            while (self.nodes[child].kind != .list) child = self.nodes[child].parent orelse break;
        }
        while (true) {
            const parent = self.nodes[child].parent;
            const found = switch (if (parent) |index| self.flowOf(index) else .free) {
                .along => self.following(parent.?, child),
                .across => null,
                .free => self.nearestIn(parent, child, .past) orelse self.nearestIn(parent, child, .beyond),
            };
            if (found) |index| return index;
            if (self.direction == .up) if (parent) |frame| if (self.barOver(frame)) |index| return index;
            child = parent orelse return null;
        }
    }

    // ─── A window's bar ──────────────────────────────────────────────────────

    /// The bar of a window the focus is on, itself or one of its buttons.
    fn barAround(self: *const Walk) ?usize {
        return switch (self.nodes[self.from].part) {
            .title_bar => self.from,
            .window_button => self.nodes[self.from].parent,
            else => null,
        };
    }

    /// A step from there: along the bar, or down into the window however that is laid out.
    fn fromBar(self: *const Walk, bar: usize) ?usize {
        const frame = self.nodes[bar].parent orelse return null;
        switch (self.direction) {
            .up => return null,
            .down => return if (self.flowOf(frame) == .along) self.following(frame, bar) else self.nearestIn(frame, bar, .any),
            .left, .right => {},
        }
        // Its buttons come right after it, from the left to the right.
        var index = self.from;
        while (true) {
            if (self.direction == .right) index += 1 else if (index == bar) return null else index -= 1;
            if (index >= self.nodes.len or (index != bar and self.nodes[index].parent != bar)) return null;
            if (self.nodes[index].focusable) return index;
        }
    }

    /// The bar over what is in a window: it comes right after its box.
    fn barOver(self: *const Walk, frame: usize) ?usize {
        const bar = frame + 1;
        if (bar >= self.nodes.len or self.nodes[bar].part != .title_bar) return null;
        return self.enter(bar);
    }

    fn isUpright(self: *const Walk) bool {
        return self.direction == .up or self.direction == .down;
    }

    fn flowOf(self: *const Walk, index: usize) Flow {
        const node = &self.nodes[index];
        if (node.kind != .panel) return .free;
        const panel = self.world.getComponent(node.entity, components.Panel) orelse return .free;
        return switch (panel.layout) {
            .column => if (self.isUpright()) .along else .across,
            .row => if (self.isUpright()) .across else .along,
            .absolute, .grid => .free,
        };
    }

    /// The next of a panel's children that way with something in it to focus; from its
    /// near end when it is come to from outside (`child` is null).
    fn following(self: *const Walk, parent: usize, child: ?usize) ?usize {
        if (self.direction == .down or self.direction == .right) {
            for (self.nodes[(child orelse parent) + 1 ..], (child orelse parent) + 1..) |*node, index| {
                if (node.parent == parent) if (self.enter(index)) |found| return found;
            }
            return null;
        }
        var index = child orelse self.nodes.len;
        while (index > parent + 1) {
            index -= 1;
            if (self.nodes[index].parent == parent) if (self.enter(index)) |found| return found;
        }
        return null;
    }

    /// Where the focus lands that comes into a widget from outside it.
    fn enter(self: *const Walk, index: usize) ?usize {
        if (self.isStop(index)) return index;
        return switch (self.flowOf(index)) {
            .along => self.following(index, null),
            .across => self.nearestAcross(index),
            .free => self.nearestIn(index, null, .any),
        };
    }

    /// Of what stands side by side, the one that is the least to the side.
    fn nearestAcross(self: *const Walk, parent: usize) ?usize {
        var best: ?usize = null;
        var best_cost: f32 = std.math.floatMax(f32);
        for (self.nodes[parent + 1 ..], parent + 1..) |*node, index| {
            if (node.parent != parent) continue;
            const found = self.enter(index) orelse continue;
            const cost = self.apart(self.nodes[found].rect) + self.off(self.nodes[found].rect) * off_weight;
            if (cost >= best_cost) continue;
            best = found;
            best_cost = cost;
        }
        return best;
    }

    const Side = enum {
        /// Its middle is past the edge of where the focus is.
        past,
        /// Its middle is further that way.
        beyond,
        /// It is that way whatever its middle says: the panel it is in is.
        any,
    };

    /// The nearest thing that way in `parent` (null: on the screen), and not in `child`.
    fn nearestIn(self: *const Walk, parent: ?usize, child: ?usize, side: Side) ?usize {
        var best: ?usize = null;
        var best_cost: f32 = std.math.floatMax(f32);
        const from = &self.nodes[self.from];
        for (self.nodes, 0..) |*node, index| {
            if (!self.isStop(index) or self.isOfRow(index)) continue;
            if (parent) |around| if (!self.isIn(index, around)) continue;
            if (child) |left| if (index == left or self.isIn(index, left)) continue;
            switch (side) {
                .past => if (!navigation.isPast(from, node, self.direction)) continue,
                .beyond => if (navigation.costTo(from, node, self.direction) == null) continue,
                .any => {},
            }
            const cost = @max(self.along(node.rect), 0) + self.apart(node.rect) * navigation.cross_axis_weight + self.off(node.rect) * off_weight;
            if (cost >= best_cost) continue;
            best = index;
            best_cost = cost;
        }
        return best;
    }

    /// The title of the column over the first row of the list that is left.
    fn titleAbove(self: *const Walk) ?usize {
        var best: ?usize = null;
        for (self.nodes, 0..) |*node, index| {
            if (node.part != .header_cell or node.list != self.skipped or !node.focusable) continue;
            if (best == null or self.off(node.rect) < self.off(self.nodes[best.?].rect)) best = index;
        }
        return best;
    }

    /// Whether the focus may come to rest on a node.
    fn isStop(self: *const Walk, index: usize) bool {
        const node = &self.nodes[index];
        const from = &self.nodes[self.from];
        if (!node.focusable or index == self.from or node.over != from.over) return false;
        // Titles are over the rows: what comes to a table comes to those.
        if (node.part == .header_cell and from.part != .header_cell) return false;
        return node.isSeen() or self.isInOnePage(index);
    }

    /// Whether a widget is in a row that takes the focus as a whole: the row is come to
    /// first, and what is in it from there.
    fn isOfRow(self: *const Walk, index: usize) bool {
        if (self.nodes[index].part == .row or !self.nodes[index].isInRow()) return false;
        var at = self.nodes[index].parent;
        while (at) |around| : (at = self.nodes[around].parent) {
            if (self.nodes[around].part == .row) return self.nodes[around].focusable and !self.isIn(self.from, around);
        }
        return false;
    }

    /// What is out of sight is come to where the page the focus is in brings it into
    /// sight, and not when a page is come to from outside.
    fn isInOnePage(self: *const Walk, index: usize) bool {
        var at = self.nodes[index].parent;
        while (at) |around| : (at = self.nodes[around].parent) {
            if (self.nodes[around].kind == .panel and self.nodes[around].scroll != .none and self.isIn(self.from, around)) return true;
        }
        return false;
    }

    fn isIn(self: *const Walk, index: usize, ancestor: usize) bool {
        var at = self.nodes[index].parent;
        while (at) |around| : (at = self.nodes[around].parent) if (around == ancestor) return true;
        return false;
    }

    // ─── How far ─────────────────────────────────────────────────────────────

    /// The room between two boxes along the way; less than 0 when they overlap.
    fn along(self: *const Walk, to: Rect) f32 {
        const from = self.nodes[self.from].rect;
        return switch (self.direction) {
            .up => from.y - to.bottom(),
            .down => to.y - from.bottom(),
            .left => from.x - to.right(),
            .right => to.x - from.right(),
        };
    }

    /// The room between them to the side; 0 when one is straight that way.
    fn apart(self: *const Walk, to: Rect) f32 {
        const from = self.nodes[self.from].rect;
        const room = if (self.isUpright()) @max(to.x - from.right(), from.x - to.right()) else @max(to.y - from.bottom(), from.y - to.bottom());
        return @max(room, 0);
    }

    /// How far their middles are off.
    fn off(self: *const Walk, to: Rect) f32 {
        const from = self.nodes[self.from].rect;
        return if (self.isUpright()) @abs(to.x + to.w / 2 - from.x - from.w / 2) else @abs(to.y + to.h / 2 - from.y - from.h / 2);
    }
};

test {
    _ = @import("walk_tests.zig");
}

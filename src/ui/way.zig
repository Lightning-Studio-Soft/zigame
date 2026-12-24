//! **The way a pad has to a widget** (docs/TESTING.md -> "Screens by name"): the fewest
//! presses of the d-pad from what has the focus, asked of the hands that play
//! (`interact.whereTo`) without moving anything.
//!
//! One press is answered at a time and the rest is asked again after it: a row that comes
//! into sight, or a page that turns, changes what is there to go over.
const std = @import("std");
const interact = @import("interact.zig");
const layout = @import("layout.zig");
const navigation = @import("navigation.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const stack = @import("stack.zig");
const view_mod = @import("view.zig");

const Allocator = std.mem.Allocator;
const Direction = navigation.Direction;
const Entity = sparse_set.Entity;
const Node = layout.Node;
const Spot = view_mod.Spot;

/// Where the focus is to come to.
pub const Goal = union(enum) {
    /// Something drawn, by its place among the nodes.
    node: usize,
    /// A row of a list, by its place among those shown, which is too far off to be drawn.
    row: struct { list: Entity, position: usize },
};

/// What to press next.
pub const Next = union(enum) {
    /// Nothing: the focus is there.
    there,
    press: Direction,
    /// No press leads there.
    none,
};

/// The next press on the shortest way from the focus of `instance`, as `nodes` draw it.
/// `input` is a frame of a pad with nothing pressed, the tables in it.
pub fn next(arena: Allocator, instance: *stack.Instance, nodes: []const Node, input: *const interact.Input, goal: Goal) error{OutOfMemory}!Next {
    const view = &instance.view;
    const from = Spot{ .entity = instance.focus, .row = view.focus_row, .piece = view.focus_piece };
    // Out of sight, or nowhere yet: any press brings the focus back to where it is.
    const start = interact.indexOf(nodes, from) orelse return .{ .press = .down };
    if (goal == .node and goal.node == start) return .there;

    // By which first press each thing drawn is come to; the nearest are met first.
    const by = try arena.alloc(?Direction, nodes.len);
    @memset(by, null);
    var found: std.ArrayList(usize) = .empty;
    try found.append(arena, start);
    var nearer = Nearer{ .goal = goal, .gap = if (rowOf(nodes, start)) |row| gapTo(goal, row.list, row.position) else null };
    var at: usize = 0;
    while (at < found.items.len) : (at += 1) {
        const index = found.items[at];
        for (std.enums.values(Direction)) |way| {
            const first = if (index == start) way else by[index].?;
            const to = switch (interact.whereTo(instance, nodes, input, spotOf(&nodes[index]), way)) {
                .nowhere => continue,
                .node => |other| other,
                .row => |row| to: {
                    nearer.see(row.list, row.position, first);
                    const same = Spot{ .entity = nodes[index].entity, .row = row.identity, .piece = nodes[index].piece };
                    break :to interact.indexOf(nodes, same) orelse
                        interact.indexOf(nodes, .{ .entity = row.list, .row = row.identity }) orelse continue;
                },
            };
            if (to == start or by[to] != null) continue;
            by[to] = first;
            if (goal == .node and goal.node == to) return .{ .press = first };
            if (rowOf(nodes, to)) |row| nearer.see(row.list, row.position, first);
            try found.append(arena, to);
        }
    }
    return if (nearer.by) |first| .{ .press = first } else .none;
}

/// The row nearest to the one wanted that has been come to: where that one is not drawn yet
/// the walk goes there and looks again.
const Nearer = struct {
    goal: Goal,
    gap: ?usize,
    by: ?Direction = null,

    fn see(self: *Nearer, list: Entity, position: usize, first: Direction) void {
        const gap = gapTo(self.goal, list, position) orelse return;
        if (self.gap) |least| if (gap >= least) return;
        self.gap = gap;
        self.by = first;
    }
};

/// How many rows are between this one and the one wanted; null in another list.
fn gapTo(goal: Goal, list: Entity, position: usize) ?usize {
    if (goal != .row or goal.row.list != list) return null;
    return @max(goal.row.position, position) - @min(goal.row.position, position);
}

fn rowOf(nodes: []const Node, index: usize) ?struct { list: Entity, position: usize } {
    const node = &nodes[index];
    return if (node.isInRow()) .{ .list = node.list, .position = node.row_index } else null;
}

fn spotOf(node: *const Node) Spot {
    return .{ .entity = node.entity, .row = node.row, .piece = node.piece };
}

test {
    _ = @import("way_tests.zig");
}

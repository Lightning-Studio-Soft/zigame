//! **Where a pad gets to on a screen** (docs/UI.md -> "Checking every screen"): from where
//! the focus begins, every direction at every stop, with the hands that play
//! (`interact.apply`). What is never come to that way, and what is never left again, is a
//! dead end for whoever has no mouse.
//!
//! The rows of a list are alike, so of a list are gone to its first row, its last and one
//! between them: 5,000 rows cost what three do.
const std = @import("std");
const interact = @import("interact.zig");
const layout = @import("layout.zig");
const navigation = @import("navigation.zig");
const scroll_mod = @import("scroll.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const stack = @import("stack.zig");
const view_mod = @import("view.zig");

const Allocator = std.mem.Allocator;
const Direction = navigation.Direction;
const Entity = sparse_set.Entity;
const Node = layout.Node;
const Spot = view_mod.Spot;

/// More stops than any screen has; one that goes on longer is not walked to its end.
const max_stops: usize = 512;

/// Whoever lays the screen out as it is now.
pub const Layouts = struct {
    ctx: *anyopaque,
    nodes: *const fn (ctx: *anyopaque) error{OutOfMemory}![]const Node,

    fn get(self: Layouts) error{OutOfMemory}![]const Node {
        return self.nodes(self.ctx);
    }
};

/// Where a stop of the focus is, whichever row of its list it is in.
pub const Stop = struct {
    spot: Spot,
    list: Entity = sparse_set.null_entity,
    place: Place = .alone,

    const Place = enum { alone, first, between, last };

    fn is(self: Stop, other: Stop) bool {
        return self.spot.entity == other.spot.entity and self.spot.piece == other.spot.piece and self.place == other.place and
            (self.place != .alone or self.spot.row == other.spot.row);
    }

    /// The same widget, in whichever row.
    fn isWith(self: Stop, other: Stop) bool {
        return self.spot.entity == other.spot.entity and self.spot.piece == other.spot.piece and (self.place == .alone) == (other.place == .alone) and
            (self.place != .alone or self.spot.row == other.spot.row);
    }
};

/// What a walk of the whole screen found, in the arena it was given.
pub const Found = struct {
    /// Where the focus begins; null for a screen with nothing to stop at.
    start: ?Stop = null,
    /// Every stop come to.
    stops: []const Stop = &.{},
    /// What can be pressed and is never come to, by its place in the layout.
    missed: []const Missed = &.{},
    /// The stops from which the focus never comes back to where it began.
    stuck: []const Stop = &.{},
};

pub const Missed = struct {
    index: usize,
    /// The stop come to that stands nearest, and which way it is from there.
    nearest: ?usize = null,
    way: Direction = .down,
};

const Walker = struct {
    arena: Allocator,
    instance: *stack.Instance,
    layouts: Layouts,
    input: interact.Input,
    stops: std.ArrayList(Stop) = .empty,
    /// Where each direction leads from each stop.
    ways: std.ArrayList([4]u16) = .empty,

    fn add(self: *Walker, stop: Stop) error{OutOfMemory}!u16 {
        for (self.stops.items, 0..) |known, index| if (known.is(stop)) return @intCast(index);
        if (self.stops.items.len == max_stops) return 0;
        try self.stops.append(self.arena, stop);
        try self.ways.append(self.arena, @splat(nowhere));
        return @intCast(self.stops.items.len - 1);
    }

    /// The focus as it is now, and the ends of the list it is in.
    fn here(self: *Walker) error{OutOfMemory}!?u16 {
        const view = &self.instance.view;
        const spot = Spot{ .entity = self.instance.focus, .row = view.focus_row, .piece = view.focus_piece };
        if (spot.entity == sparse_set.null_entity) return null;
        const in = self.listOf(spot) orelse return try self.add(.{ .spot = spot });
        const last = in.held.order.items.len - 1;
        const place: Stop.Place = if (in.position == 0) .first else if (in.position == last) .last else .between;
        const at = try self.add(.{ .spot = spot, .list = in.entity, .place = place });
        for ([_]usize{ 0, last }) |position| {
            const row = in.held.rowAt(in.set, position) orelse continue;
            _ = try self.add(.{ .spot = .{ .entity = spot.entity, .row = row.identity, .piece = spot.piece }, .list = in.entity, .place = if (position == 0) .first else .last });
        }
        return at;
    }

    const InList = struct { entity: Entity, held: *view_mod.ListView, set: *const @import("data.zig").Set, position: usize };

    fn listOf(self: *Walker, spot: Spot) ?InList {
        if (spot.row == 0 or spot.row >= view_mod.first_piece) return null;
        const world = &self.instance.world;
        var at = spot.entity;
        const entity = for (0..layout.max_depth) |_| {
            if (world.getComponent(at, components.List) != null) break at;
            at = world.getParent(at) orelse return null;
        } else return null;
        const held = self.instance.view.lists.get(entity) orelse return null;
        const tables = self.input.tables orelse return null;
        const set = tables.find(world.getComponent(entity, components.List).?.getItems()) orelse return null;
        if (held.order.items.len == 0) return null;
        return .{ .entity = entity, .held = held, .set = set, .position = held.positionOf(set, spot.row) orelse return null };
    }

    /// The focus on a stop, as if it had been walked to a while ago.
    fn stand(self: *Walker, stop: Stop) error{OutOfMemory}!void {
        const view = &self.instance.view;
        view.closePopup();
        self.instance.stopTyping();
        self.instance.focus = stop.spot.entity;
        self.instance.focus_seeded = true;
        view.setFocusPlace(stop.spot.row, stop.spot.piece);
        if (stop.list != sparse_set.null_entity) if (view.lists.get(stop.list)) |held| {
            held.wanted = stop.spot.row;
        };
        view.touch();
        // A row out of sight is laid out once the list has gone there, and the focus
        // settles in it.
        try self.press(null);
        try self.press(null);
    }

    fn press(self: *Walker, way: ?Direction) error{OutOfMemory}!void {
        var input = self.input;
        if (way) |direction| switch (direction) {
            .up => input.up = true,
            .down => input.down = true,
            .left => input.left = true,
            .right => input.right = true,
        };
        interact.apply(self.instance, try self.layouts.get(), input);
        self.arrive();
    }

    /// What scrolls is where it was going to: nobody waits for a glide here.
    fn arrive(self: *Walker) void {
        const view = &self.instance.view;
        var has_moved = false;
        for (view.lists.values()) |held| has_moved = isBrought(&held.scroll) or has_moved;
        for (view.areas.values()) |area| {
            has_moved = isBrought(&area.x) or has_moved;
            has_moved = isBrought(&area.y) or has_moved;
        }
        if (has_moved) view.touch();
    }

    fn isBrought(scroll: *scroll_mod.Scroll) bool {
        if (!scroll.isMoving()) return false;
        scroll.jump(scroll.target);
        return true;
    }

    fn go(self: *Walker, from: u16) error{OutOfMemory}!void {
        for (std.enums.values(Direction)) |way| {
            try self.stand(self.stops.items[from]);
            try self.press(way);
            // It may have come to a row that is not laid out yet.
            try self.press(null);
            const to = try self.here() orelse continue;
            self.ways.items[from][@backingInt(way)] = to;
        }
    }
};

/// How far everything that scrolls was scrolled.
const Places = struct {
    areas: []const AreaPlace,
    lists: []const ListPlace,

    const AreaPlace = struct { entity: Entity, area: view_mod.Area };
    const ListPlace = struct { entity: Entity, scroll: scroll_mod.Scroll, anchor: u32, anchor_by: f64, follows: bool };

    fn of(arena: Allocator, view: *const view_mod.View) error{OutOfMemory}!Places {
        const areas = try arena.alloc(AreaPlace, view.areas.count());
        for (areas, view.areas.keys(), view.areas.values()) |*place, entity, area| place.* = .{ .entity = entity, .area = area.* };
        const lists = try arena.alloc(ListPlace, view.lists.count());
        for (lists, view.lists.keys(), view.lists.values()) |*place, entity, held| {
            place.* = .{ .entity = entity, .scroll = held.scroll, .anchor = held.anchor, .anchor_by = held.anchor_by, .follows = held.follows };
        }
        return .{ .areas = areas, .lists = lists };
    }

    fn putBack(self: *const Places, view: *view_mod.View) void {
        for (self.areas) |*place| if (view.areas.get(place.entity)) |area| {
            area.* = place.area;
        };
        for (self.lists) |*place| if (view.lists.get(place.entity)) |held| {
            held.scroll = place.scroll;
            held.anchor = place.anchor;
            held.anchor_by = place.anchor_by;
            held.follows = place.follows;
            held.wanted = 0;
        };
        view.touch();
    }
};

const nowhere: u16 = std.math.maxInt(u16);

/// Go everywhere on `instance`, which stands as it was found when this is over but for its
/// focus. `input` is a frame of a pad with nothing pressed, the tables and the scale in it.
pub fn walk(arena: Allocator, instance: *stack.Instance, layouts: Layouts, input: interact.Input) error{OutOfMemory}!Found {
    var walker = Walker{ .arena = arena, .instance = instance, .layouts = layouts, .input = input };
    // What scrolls is known once it has been laid out.
    _ = try layouts.get();
    const places = try Places.of(arena, &instance.view);
    instance.focus = sparse_set.null_entity;
    instance.focus_seeded = false;
    instance.view.setFocusPlace(0, 0);
    try walker.press(null);
    try walker.press(null);
    const start = try walker.here() orelse return .{};
    var next: usize = 0;
    while (next < walker.stops.items.len) : (next += 1) try walker.go(@intCast(next));
    try walker.stand(walker.stops.items[start]);
    places.putBack(&instance.view);

    return .{
        .start = walker.stops.items[start],
        .stops = walker.stops.items,
        .missed = try missedIn(arena, try layouts.get(), walker.stops.items),
        .stuck = try stuckIn(arena, &walker, start),
    };
}

/// What takes the focus in this layout and is none of `stops`.
fn missedIn(arena: Allocator, nodes: []const Node, stops: []const Stop) error{OutOfMemory}![]const Missed {
    var out: std.ArrayList(Missed) = .empty;
    each: for (nodes, 0..) |*node, index| {
        if (!node.focusable or node.over or node.leaves) continue;
        const stop = stopOf(node);
        for (stops) |known| if (known.isWith(stop)) continue :each;
        // One row speaks for all of them.
        for (out.items) |before| if (stopOf(&nodes[before.index]).isWith(stop)) continue :each;
        var missed = Missed{ .index = index };
        var least: f32 = std.math.floatMax(f32);
        for (nodes, 0..) |*other, at| {
            if (!other.focusable or other.over) continue;
            const known = for (stops) |known| {
                if (known.isWith(stopOf(other))) break true;
            } else false;
            if (!known) continue;
            const from = navigation.middle(other);
            const to = navigation.middle(node);
            const right = to[0] - from[0];
            const down = to[1] - from[1];
            const far = right * right + down * down;
            if (far >= least) continue;
            least = far;
            missed.nearest = at;
            missed.way = if (@abs(right) > @abs(down)) (if (right > 0) .right else .left) else (if (down > 0) .down else .up);
        }
        try out.append(arena, missed);
    }
    return out.items;
}

fn stopOf(node: *const Node) Stop {
    return .{ .spot = .{ .entity = node.entity, .row = node.row, .piece = node.piece }, .list = node.list, .place = if (node.isInRow()) .between else .alone };
}

/// The stops no way leads back from.
fn stuckIn(arena: Allocator, walker: *const Walker, start: u16) error{OutOfMemory}![]const Stop {
    const count = walker.stops.items.len;
    const comes_back = try arena.alloc(bool, count);
    @memset(comes_back, false);
    comes_back[start] = true;
    var has_changed = true;
    while (has_changed) {
        has_changed = false;
        for (walker.ways.items, 0..) |ways, from| {
            if (comes_back[from]) continue;
            for (ways) |to| if (to != nowhere and comes_back[to]) {
                comes_back[from] = true;
                has_changed = true;
                break;
            };
        }
    }
    var out: std.ArrayList(Stop) = .empty;
    for (walker.stops.items, comes_back) |stop, is_back| {
        if (is_back) continue;
        for (out.items) |before| {
            if (before.isWith(stop)) break;
        } else try out.append(arena, stop);
    }
    return out.items;
}

const components = @import("../components/mod.zig");

test {
    _ = @import("reach_tests.zig");
}

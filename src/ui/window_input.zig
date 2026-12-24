//! **A window in somebody's hand** (docs/UI.md -> "Windows a player arranges"): taken by its
//! title, by its handle or at an edge with the pointer; taken by its title with keys or a
//! pad, moved with the directions and put down with accept.
//!
//! Where it goes is `windows.zig`'s to say; `interact.zig` asks here first.
const std = @import("std");
const components = @import("../components/mod.zig");
const interact = @import("interact.zig");
const layout = @import("layout.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const view_mod = @import("view.zig");
const window_layout = @import("window_layout.zig");
const windows_mod = @import("windows.zig");
const World = @import("../ecs/world.zig").World;

const Entity = sparse_set.Entity;
const Node = layout.Node;
const Box = windows_mod.Box;
const Grip = windows_mod.Grip;
const Window = components.Window;

/// How near its edge the pointer has a window by that, and how far from a corner by both,
/// pixels at 1080p.
const edge_reach: f32 = 7;
const corner_reach: f32 = 22;
/// How far one press of a direction moves it, and how fast a stick does in a frame.
const key_step: f32 = 32;
const stick_step: f32 = 14;
/// How far the pointer goes before it is meant: less than what is in a window needs, for a
/// title is not pressed for anything else.
const least_drag: f32 = interact.drag_distance / 2;
/// The most windows of one screen that another comes to stand at.
pub const max_others: usize = 32;

/// One frame of the hands on the windows of one screen.
pub const Desk = struct {
    view: *view_mod.View,
    world: *const World,
    nodes: []const Node,
    input: *const interact.Input,

    // ─── The pointer ─────────────────────────────────────────────────────────

    /// The edge it could take now lights up, and the one it has.
    pub fn point(self: *const Desk, drawn: ?usize, target: ?usize) void {
        const windows = &self.view.windows;
        var edge = windows_mod.Edge{};
        if (windows.held) |*held| {
            if (!held.by_keys and !held.grip.isWhole()) edge = .{ .entity = held.entity, .grip = held.grip };
        } else if (self.input.pointer) |at| if (drawn) |under| if (self.view.hold.kind == .none) {
            if (self.around(under)) |index| if (self.gripAt(index, under, target, at)) |grip| {
                if (!grip.isWhole()) edge = .{ .entity = self.nodes[index].entity, .grip = grip };
            };
        };
        if (std.meta.eql(edge, windows.edge)) return;
        windows.edge = edge;
        self.view.touch();
    }

    /// The button went down over the node `drawn`, on what is pressed as `target`: the
    /// window there comes to the front. True when the pointer has hold of it now.
    pub fn take(self: *const Desk, at: [2]f32, drawn: ?usize, target: ?usize) bool {
        const under = drawn orelse return false;
        const index = self.around(under) orelse return false;
        if (self.input.is_rerun) return false;
        self.front(self.nodes[index].entity);
        const grip = self.gripAt(index, under, target, at) orelse return false;
        self.begin(index, grip, at);
        return true;
    }

    fn front(self: *const Desk, entity: Entity) void {
        if (self.view.windows.raise(self.view.allocator, entity) catch false) self.view.touch();
    }

    /// What of the window the pointer would have; null for a press that is meant for what
    /// is in it.
    fn gripAt(self: *const Desk, index: usize, drawn: usize, target: ?usize, at: [2]f32) ?Grip {
        const node = &self.nodes[index];
        const window = self.world.getComponent(node.entity, Window).?;
        if (self.view.windows.placeOf(node.entity).is_locked) return null;
        const is_title = self.nodes[drawn].part == .title_bar;
        if (window.resizes) if (edgesAt(node.rect, at, self.input.scale)) |edges| {
            // A corner is a corner whatever lies in it; along an edge what is pressed or
            // scrolled goes first.
            const is_free = is_title or (target == null and self.nodes[drawn].kind != .part);
            if (is_free or (edges.x == 1 and edges.y == 1)) return edges;
        };
        if (!window.moves) return null;
        if (is_title) return .{};
        if (window.handle_len == 0 or target != null) return null;
        var around_it: ?usize = drawn;
        while (around_it) |inner| : (around_it = self.nodes[inner].parent) {
            if (std.mem.eql(u8, self.nodes[inner].name, window.getHandle())) return .{};
            if (inner == index) return null;
        }
        return null;
    }

    fn begin(self: *const Desk, index: usize, grip: Grip, at: ?[2]f32) void {
        const node = &self.nodes[index];
        const scale = self.input.scale;
        self.view.windows.held = .{
            .entity = node.entity,
            .grip = grip,
            .by_keys = at == null,
            .from = at orelse .{ 0, 0 },
            .box = boxOf(node, scale),
            .before = self.view.windows.placeOf(node.entity),
        };
        self.view.touch();
    }

    /// The button is still down. Nothing moves until the pointer has gone far enough to
    /// mean it.
    pub fn drag(self: *const Desk, at: [2]f32) void {
        const held = if (self.view.windows.held) |*found| found else return;
        const scale = self.input.scale;
        const by = [2]f32{ (at[0] - held.from[0]) / scale, (at[1] - held.from[1]) / scale };
        if (!held.is_going and @max(@abs(by[0]), @abs(by[1])) <= least_drag) return;
        held.is_going = true;
        const window = self.world.getComponent(held.entity, Window) orelse return;
        self.set(held, by, held.grip, window.snap);
    }

    /// It came up. Twice in a row on the title, and the window is where its file has it.
    pub fn release(self: *const Desk) void {
        const windows = &self.view.windows;
        const held = windows.held orelse return;
        if (!held.is_going and held.grip.isWhole()) {
            const again = windows.pressed == held.entity and self.view.clock -% windows.pressed_at <= interact.double_press_frames;
            windows.pressed = if (again) sparse_set.null_entity else held.entity;
            windows.pressed_at = self.view.clock;
            if (again) windows.put(self.view.allocator, held.entity, .{}) catch {};
        }
        windows.letGo(self.view.allocator, true);
        self.view.touch();
    }

    // ─── Keys and pads ───────────────────────────────────────────────────────

    /// Accept or a press on a piece of a window. False when it is none.
    pub fn press(self: *const Desk, index: usize) bool {
        const node = &self.nodes[index];
        const windows = &self.view.windows;
        switch (node.part) {
            .title_bar => {
                const frame = node.parent orelse return true;
                if (self.input.is_rerun) return true;
                self.front(node.entity);
                self.begin(frame, .{}, null);
            },
            .window_button => {
                if (self.input.is_rerun) return true;
                if (node.piece == window_layout.close_piece) {
                    windows.closes = true;
                    return true;
                }
                var place = windows.placeOf(node.entity);
                place.is_locked = !place.is_locked;
                windows.put(self.view.allocator, node.entity, place) catch return true;
                windows.changed = node.entity;
                self.view.touch();
            },
            else => return false,
        }
        return true;
    }

    /// While a pad has a window the whole of the frame is about that. False when none does.
    pub fn work(self: *const Desk) bool {
        const windows = &self.view.windows;
        const held = if (windows.held) |*found| found else return false;
        if (!held.by_keys) return false;
        const input = self.input;
        const window = self.world.getComponent(held.entity, Window);
        // Its panel is gone, or somebody goes on with something else.
        if (window == null or self.indexOf(held.entity) == null or input.click or !input.walks) {
            windows.letGo(self.view.allocator, window != null);
            self.view.touch();
            return false;
        }
        if (input.is_rerun) return true;
        if (input.accept or input.back) {
            windows.letGo(self.view.allocator, input.accept);
            self.view.touch();
            return true;
        }
        // The left stick is both: it leans, and it is a direction of a menu.
        const leans = input.lean[0] != 0 or input.lean[1] != 0;
        const way: [2]f32 = if (leans) .{ 0, 0 } else .{ one(input.right) - one(input.left), one(input.down) - one(input.up) };
        const target = if (input.shift or !window.?.moves) &held.grown else &held.moved;
        for (0..2) |axis| {
            target[axis] += way[axis] * key_step;
            held.moved[axis] += input.lean[axis] * stick_step;
            held.grown[axis] += input.stick[axis] * stick_step;
        }
        if (!window.?.moves) held.moved = .{ 0, 0 };
        if (!window.?.resizes) held.grown = .{ 0, 0 };
        const limits = self.limitsOf(held.entity);
        var box = windows_mod.dragged(held.box, .{}, held.moved, &limits, &.{}, 0);
        const has_grown = held.grown[0] != 0 or held.grown[1] != 0;
        const corner = Grip{ .x = 1, .y = 1 };
        if (has_grown) box = windows_mod.dragged(box, corner, held.grown, &limits, &.{}, 0);
        self.write(held, box, if (has_grown) corner else .{});
        // What the edge of the screen held back is not kept for the way home.
        for (0..2) |axis| {
            held.moved[axis] = box.at[axis] - held.box.at[axis];
            held.grown[axis] = box.size[axis] - held.box.size[axis];
        }
        return true;
    }

    fn one(is_down: bool) f32 {
        return if (is_down) 1 else 0;
    }

    // ─── Where it goes ───────────────────────────────────────────────────────

    fn set(self: *const Desk, held: *const windows_mod.Held, by: [2]f32, grip: Grip, snap: f32) void {
        var others: [max_others]Box = undefined;
        var count: usize = 0;
        for (self.nodes) |*node| {
            if (count == others.len) break;
            if (node.kind != .panel or node.entity == held.entity or !self.world.hasComponent(node.entity, Window)) continue;
            others[count] = boxOf(node, self.input.scale);
            count += 1;
        }
        for (self.input.others) |other| {
            if (count == others.len) break;
            others[count] = other;
            count += 1;
        }
        const limits = self.limitsOf(held.entity);
        self.write(held, windows_mod.dragged(held.box, grip, by, &limits, others[0..count], snap), grip);
    }

    fn write(self: *const Desk, held: *const windows_mod.Held, box: Box, grip: Grip) void {
        const windows = &self.view.windows;
        const own = windows.own.get(held.entity) orelse return;
        const place = windows_mod.placeOf(own, box, held.before, grip);
        if (std.meta.eql(place, windows.placeOf(held.entity))) return;
        windows.put(self.view.allocator, held.entity, place) catch return;
        self.view.touch();
    }

    fn limitsOf(self: *const Desk, entity: Entity) windows_mod.Limits {
        const window = self.world.getComponent(entity, Window).?;
        const scale = self.input.scale;
        return .{
            .least = .{ window.min_size[0], window.min_size[1] },
            .most = .{ window.max_size[0], window.max_size[1] },
            .room = .{ self.input.room[0] / scale, self.input.room[1] / scale },
        };
    }

    /// The window a node is in, or is.
    fn around(self: *const Desk, from: usize) ?usize {
        var at: ?usize = from;
        while (at) |index| : (at = self.nodes[index].parent) {
            const node = &self.nodes[index];
            // What stands over every screen is in no window.
            if (node.over) return null;
            if (node.kind == .panel and self.world.hasComponent(node.entity, Window)) return index;
        }
        return null;
    }

    fn indexOf(self: *const Desk, entity: Entity) ?usize {
        for (self.nodes, 0..) |*node, index| if (node.kind == .panel and node.entity == entity) return index;
        return null;
    }
};

/// Where a node is, in pixels at 1080p.
pub fn boxOf(node: *const Node, scale: f32) Box {
    return .{ .at = .{ node.rect.x / scale, node.rect.y / scale }, .size = .{ node.rect.w / scale, node.rect.h / scale } };
}

/// Which edges of `rect` a point is at; null for none.
fn edgesAt(rect: layout.Rect, at: [2]f32, scale: f32) ?Grip {
    const near = edge_reach * scale;
    const corner = corner_reach * scale;
    const left = at[0] - rect.x;
    const right = rect.right() - at[0];
    const top = at[1] - rect.y;
    const bottom = rect.bottom() - at[1];
    if (@min(@min(left, right), @min(top, bottom)) < 0) return null;
    var out = Grip{};
    if (@min(@min(left, right), @min(top, bottom)) > near) {
        // The mark in the lower right corner is as big as it is drawn.
        return if (right <= corner and bottom <= corner) .{ .x = 1, .y = 1 } else null;
    }
    // At an edge, and near the end of it: both.
    if (left <= corner and (left <= near or @min(top, bottom) <= near)) out.x = -1;
    if (right <= corner and (right <= near or @min(top, bottom) <= near)) out.x = 1;
    if (top <= corner and (top <= near or @min(left, right) <= near)) out.y = -1;
    if (bottom <= corner and (bottom <= near or @min(left, right) <= near)) out.y = 1;
    return if (out.isWhole()) null else out;
}

test {
    _ = @import("window_input_tests.zig");
}

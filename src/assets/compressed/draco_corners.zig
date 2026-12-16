//! Which triangle touches which, for the Draco decoder (`draco.zig`): the
//! corner table the edge-breaker rebuilds, and its view through one
//! attribute's seams. Ported from Google's Draco 1.5.7 (Apache-2.0; see
//! PORTING.md).
//!
//! A corner is `3 * face + 0..2`. `none` stands for "no such corner" and "no
//! such vertex", and every function here takes it and answers `none` back, so
//! a walk off the edge of a damaged mesh ends instead of reading past an array.
const std = @import("std");
const entropy = @import("draco_entropy.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;
const Error = entropy.Error;

pub const none: u32 = std.math.maxInt(u32);

pub fn next(corner: u32) u32 {
    if (corner == none) return none;
    return if (corner % 3 == 2) corner - 2 else corner + 1;
}

pub fn previous(corner: u32) u32 {
    if (corner == none) return none;
    return if (corner % 3 == 0) corner + 2 else corner - 1;
}

pub const CornerTable = struct {
    /// The vertex at each corner.
    vertices: []u32,
    /// The corner across the edge facing each corner. Always set in pairs,
    /// which is what makes every walk around a vertex come back or end.
    opposites: []u32,
    /// Each vertex's left-most corner; `none` for one merged away.
    leftmost: std.ArrayList(u32),

    pub fn init(allocator: Allocator, faces: usize, vertex_capacity: usize) Error!CornerTable {
        const vertices = try allocator.alloc(u32, faces * 3);
        @memset(vertices, none);
        const opposites = try allocator.alloc(u32, faces * 3);
        @memset(opposites, none);
        return .{ .vertices = vertices, .opposites = opposites, .leftmost = try .initCapacity(allocator, vertex_capacity) };
    }

    pub fn faceCount(self: *const CornerTable) usize {
        return self.vertices.len / 3;
    }

    pub fn vertex(self: *const CornerTable, corner: u32) u32 {
        return if (corner < self.vertices.len) self.vertices[corner] else none;
    }

    pub fn opposite(self: *const CornerTable, corner: u32) u32 {
        return if (corner < self.opposites.len) self.opposites[corner] else none;
    }

    pub fn leftmostCorner(self: *const CornerTable, of: u32) u32 {
        return if (of < self.leftmost.items.len) self.leftmost.items[of] else none;
    }

    pub fn swingRight(self: *const CornerTable, corner: u32) u32 {
        return previous(self.opposite(previous(corner)));
    }

    pub fn swingLeft(self: *const CornerTable, corner: u32) u32 {
        return next(self.opposite(next(corner)));
    }

    /// A new vertex, refused past the number the file declared.
    pub fn addVertex(self: *CornerTable) Error!u32 {
        if (self.leftmost.items.len == self.leftmost.capacity) return error.BadData;
        self.leftmost.appendAssumeCapacity(none);
        return @intCast(self.leftmost.items.len - 1);
    }

    pub fn setVertex(self: *CornerTable, corner: u32, of: u32) Error!void {
        if (corner >= self.vertices.len or of >= self.leftmost.items.len) return error.BadData;
        self.vertices[corner] = of;
    }

    pub fn setLeftmost(self: *CornerTable, of: u32, corner: u32) Error!void {
        if (of >= self.leftmost.items.len) return error.BadData;
        self.leftmost.items[of] = corner;
    }

    /// Join two corners across an edge. Both must be free: an edge joined
    /// twice would break the pairing every walk relies on.
    pub fn join(self: *CornerTable, left: u32, right: u32) Error!void {
        if (left == right or left >= self.opposites.len or right >= self.opposites.len) return error.BadData;
        if (self.opposites[left] != none or self.opposites[right] != none) return error.BadData;
        self.opposites[left] = right;
        self.opposites[right] = left;
    }
};

/// One attribute's seams: the edges across which it has two values, so its
/// own vertices are the mesh's split along them.
pub const Seams = struct {
    edge_on_seam: []bool,
    vertex_on_seam: []bool,
    vertices: []u32,
    leftmost: []const u32 = &.{},

    pub fn init(allocator: Allocator, table: *const CornerTable) Error!Seams {
        const edge_on_seam = try allocator.alloc(bool, table.vertices.len);
        @memset(edge_on_seam, false);
        const vertex_on_seam = try allocator.alloc(bool, table.leftmost.items.len);
        @memset(vertex_on_seam, false);
        const vertices = try allocator.alloc(u32, table.vertices.len);
        @memset(vertices, none);
        return .{ .edge_on_seam = edge_on_seam, .vertex_on_seam = vertex_on_seam, .vertices = vertices };
    }

    /// Cut along the edge facing `corner`, on both sides of it.
    pub fn cut(self: *Seams, table: *const CornerTable, corner: u32) Error!void {
        for ([_]u32{ corner, table.opposite(corner) }) |side| {
            if (side == none) continue;
            self.edge_on_seam[side] = true;
            for ([_]u32{ next(side), previous(side) }) |end| {
                const of = table.vertex(end);
                if (of >= self.vertex_on_seam.len) return error.BadData;
                self.vertex_on_seam[of] = true;
            }
        }
    }

    /// Number the attribute's own vertices, once every seam is cut.
    pub fn number(self: *Seams, allocator: Allocator, table: *const CornerTable) Error!void {
        const view = View{ .table = table, .seams = self };
        var leftmost: std.ArrayList(u32) = .empty;
        try leftmost.ensureTotalCapacity(allocator, table.leftmost.items.len);
        for (table.leftmost.items, 0..) |start, index| {
            if (start == none) continue;
            var first = start;
            if (self.vertex_on_seam[index]) {
                var corner = view.swingLeft(first);
                while (corner != none) {
                    first = corner;
                    corner = view.swingLeft(corner);
                    if (corner == start) return error.BadData;
                }
            }
            self.vertices[first] = @intCast(leftmost.items.len);
            try leftmost.append(allocator, first);
            var corner = table.swingRight(first);
            while (corner != none and corner != first) : (corner = table.swingRight(corner)) {
                if (self.edge_on_seam[next(corner)]) try leftmost.append(allocator, corner);
                self.vertices[corner] = @intCast(leftmost.items.len - 1);
            }
        }
        self.leftmost = leftmost.items;
    }
};

/// The mesh as one attribute sees it: the whole table, or the table with that
/// attribute's seams cut open.
pub const View = struct {
    table: *const CornerTable,
    seams: ?*const Seams = null,

    pub fn vertexCount(self: View) usize {
        return if (self.seams) |seams| seams.leftmost.len else self.table.leftmost.items.len;
    }

    pub fn vertex(self: View, corner: u32) u32 {
        const seams = self.seams orelse return self.table.vertex(corner);
        return if (corner < seams.vertices.len) seams.vertices[corner] else none;
    }

    pub fn opposite(self: View, corner: u32) u32 {
        if (self.seams) |seams| {
            if (corner >= seams.edge_on_seam.len or seams.edge_on_seam[corner]) return none;
        }
        return self.table.opposite(corner);
    }

    pub fn swingRight(self: View, corner: u32) u32 {
        return previous(self.opposite(previous(corner)));
    }

    pub fn swingLeft(self: View, corner: u32) u32 {
        return next(self.opposite(next(corner)));
    }

    fn onBoundary(self: View, of: u32) bool {
        const corner = if (self.seams) |seams|
            (if (of < seams.leftmost.len) seams.leftmost[of] else none)
        else
            self.table.leftmostCorner(of);
        return self.swingLeft(corner) == none;
    }
};

/// The corners around one vertex: left from where it starts, then right from
/// there when the left walk met an edge of the mesh.
pub const Ring = struct {
    view: View,
    start: u32,
    corner: u32,
    leftward: bool = true,

    pub fn init(view: View, corner: u32) Ring {
        return .{ .view = view, .start = corner, .corner = corner };
    }

    pub fn advance(self: *Ring) void {
        if (!self.leftward) {
            self.corner = self.view.swingRight(self.corner);
            return;
        }
        self.corner = self.view.swingLeft(self.corner);
        if (self.corner == none) {
            self.corner = self.view.swingRight(self.start);
            self.leftward = false;
        } else if (self.corner == self.start) {
            self.corner = none;
        }
    }
};

/// The order an attribute's values are stored in, found by walking the mesh
/// the way the encoder did.
pub const Order = struct {
    /// The corner each stored value was written for.
    corners: std.ArrayList(u32),
    /// The stored value of each of the view's vertices.
    value_of: []u32,

    pub const Walk = enum { depth_first, prediction_degree };

    pub fn init(allocator: Allocator, scratch: Allocator, budget: *Budget, view: View, walk: Walk) Error!Order {
        const faces = view.table.faceCount();
        try budget.spend(faces * 3);
        const count = view.vertexCount();
        const value_of = try allocator.alloc(u32, count);
        @memset(value_of, none);
        var walker = Walker{
            .view = view,
            .scratch = scratch,
            .order = .{ .corners = try .initCapacity(allocator, count), .value_of = value_of },
            .faces_seen = try scratch.alloc(bool, faces),
        };
        @memset(walker.faces_seen, false);
        switch (walk) {
            .depth_first => for (0..faces) |face| try walker.depthFirst(@intCast(face * 3)),
            .prediction_degree => {
                walker.degrees = try scratch.alloc(u32, count);
                @memset(walker.degrees, 0);
                for (0..faces) |face| try walker.byDegree(@intCast(face * 3));
            },
        }
        return walker.order;
    }
};

const Walker = struct {
    view: View,
    scratch: Allocator,
    order: Order,
    faces_seen: []bool,
    stack: std.ArrayList(u32) = .empty,
    /// `prediction_degree` only: corners waiting, the most predictable first.
    waiting: [3]std.ArrayList(u32) = @splat(.empty),
    best: usize = 0,
    degrees: []u32 = &.{},

    fn faceSeen(self: *const Walker, corner: u32) bool {
        return corner == none or self.faces_seen[corner / 3];
    }

    fn vertexSeen(self: *const Walker, of: u32) Error!bool {
        if (of >= self.order.value_of.len) return error.BadData;
        return self.order.value_of[of] != none;
    }

    /// The vertex at `corner` gets the next stored value, if it has none yet.
    fn visit(self: *Walker, corner: u32) Error!void {
        const of = self.view.vertex(corner);
        if (try self.vertexSeen(of)) return;
        self.order.value_of[of] = @intCast(self.order.corners.items.len);
        self.order.corners.appendAssumeCapacity(corner);
    }

    fn right(self: *const Walker, corner: u32) u32 {
        return self.view.opposite(next(corner));
    }

    fn left(self: *const Walker, corner: u32) u32 {
        return self.view.opposite(previous(corner));
    }

    fn depthFirst(self: *Walker, first: u32) Error!void {
        if (self.faceSeen(first)) return;
        self.stack.clearRetainingCapacity();
        try self.stack.append(self.scratch, first);
        try self.visit(next(first));
        try self.visit(previous(first));
        while (self.stack.getLastOrNull()) |top| {
            if (self.faceSeen(top)) {
                _ = self.stack.pop();
                continue;
            }
            var corner = top;
            while (true) {
                self.faces_seen[corner / 3] = true;
                const of = self.view.vertex(corner);
                if (!try self.vertexSeen(of)) {
                    const boundary = self.view.onBoundary(of);
                    try self.visit(corner);
                    if (!boundary) {
                        corner = self.right(corner);
                        if (corner == none) return error.BadData;
                        continue;
                    }
                }
                const right_corner = self.right(corner);
                const left_corner = self.left(corner);
                const right_seen = self.faceSeen(right_corner);
                const left_seen = self.faceSeen(left_corner);
                if (right_seen and left_seen) {
                    _ = self.stack.pop();
                    break;
                }
                if (right_seen) {
                    corner = left_corner;
                } else if (left_seen) {
                    corner = right_corner;
                } else {
                    self.stack.items[self.stack.items.len - 1] = left_corner;
                    try self.stack.append(self.scratch, right_corner);
                    break;
                }
            }
        }
    }

    fn byDegree(self: *Walker, first: u32) Error!void {
        if (self.degrees.len == 0) return;
        try self.waiting[0].append(self.scratch, first);
        self.best = 0;
        try self.visit(next(first));
        try self.visit(previous(first));
        try self.visit(first);
        while (self.popWaiting()) |popped| {
            if (self.faceSeen(popped)) continue;
            var corner = popped;
            while (true) {
                self.faces_seen[corner / 3] = true;
                try self.visit(corner);
                const right_corner = self.right(corner);
                const left_corner = self.left(corner);
                const right_seen = self.faceSeen(right_corner);
                if (!self.faceSeen(left_corner)) {
                    const priority = try self.priorityOf(left_corner);
                    if (right_seen and priority <= self.best) {
                        corner = left_corner;
                        continue;
                    }
                    try self.wait(left_corner, priority);
                }
                if (!right_seen) {
                    const priority = try self.priorityOf(right_corner);
                    if (priority <= self.best) {
                        corner = right_corner;
                        continue;
                    }
                    try self.wait(right_corner, priority);
                }
                break;
            }
        }
    }

    fn popWaiting(self: *Walker) ?u32 {
        for (self.waiting[self.best..], self.best..) |*list, priority| {
            if (list.pop()) |corner| {
                self.best = priority;
                return corner;
            }
        }
        return null;
    }

    fn wait(self: *Walker, corner: u32, priority: usize) Error!void {
        try self.waiting[priority].append(self.scratch, corner);
        self.best = @min(self.best, priority);
    }

    fn priorityOf(self: *Walker, corner: u32) Error!usize {
        const of = self.view.vertex(corner);
        if (try self.vertexSeen(of)) return 0;
        self.degrees[of] += 1;
        return if (self.degrees[of] > 1) 1 else 2;
    }
};

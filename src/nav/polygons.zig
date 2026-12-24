//! A tile's regions as convex polygons that know their neighbours
//! (docs/NAVIGATION.md → "How the ground is found", step 5).
const std = @import("std");
const contours = @import("contours.zig");
const triangulate = @import("triangulate.zig");

const Allocator = std.mem.Allocator;
const Corner = contours.Corner;

/// The most corners a polygon has.
pub const max_corners: u32 = 6;
/// "No polygon past this edge."
pub const no_polygon: u16 = std.math.maxInt(u16);

/// A convex polygon with its inside on the left (x to the right, z up).
pub const Polygon = struct {
    count: u8,
    region: u32,
    corners: [max_corners]Corner,
    /// The polygon of the same tile past each edge, or `no_polygon`. The edge's
    /// `beyond` says what is there when there is none.
    beside: [max_corners]u16 = @splat(no_polygon),
};

pub const Polygons = struct {
    items: []Polygon,
    /// Edges between two regions that found no partner: 0, or the outlines on
    /// the two sides of an edge were not drawn alike.
    unmatched: u32,
    /// Regions that could not be drawn: 0, or one of them meets itself.
    lost: u32,
};

/// Draw polygons in every region. `outlines` come from `contours.trace`.
pub fn build(arena: Allocator, outlines: *const contours.Outlines) Allocator.Error!Polygons {
    const count = outlines.starts.len - 2;
    const closeness = try arena.alloc(contours.Closeness, count + 1);
    @memset(closeness, .straight);
    const drawn = try arena.alloc(?[]Polygon, count + 1);
    @memset(drawn, null);

    var lost: u32 = 0;
    // A region that has to be drawn closer changes the edges it shares, so its
    // neighbours are drawn again too. Each region is brought closer twice at most.
    var changed = true;
    while (changed) {
        changed = false;
        for (1..count + 1) |region| {
            if (drawn[region] != null) continue;
            const label: u32 = @intCast(region);
            if (try drawRegion(arena, outlines, label, closeness)) |polygons| {
                drawn[region] = polygons;
                continue;
            }
            if (closeness[region] == .exact) {
                // An outline along the cells never crosses itself; a region that
                // still can't be drawn is left out rather than drawn wrong.
                drawn[region] = &.{};
                lost += 1;
                continue;
            }
            closeness[region] = if (closeness[region] == .straight) .near else .exact;
            changed = true;
            forgetNeighbours(outlines, label, drawn);
        }
    }

    var items: std.ArrayList(Polygon) = .empty;
    for (drawn[1..]) |region| try items.appendSlice(arena, region.?);
    if (items.items.len > no_polygon) items.items.len = no_polygon;
    const unmatched = try connect(arena, items.items);
    return .{ .items = items.items, .unmatched = unmatched, .lost = lost };
}

fn forgetNeighbours(outlines: *const contours.Outlines, label: u32, drawn: []?[]Polygon) void {
    for (outlines.loops[outlines.starts[label]..outlines.starts[label + 1]]) |loop| {
        for (loop.corners) |corner| {
            if (corner.beyond != contours.wall and contours.sideOf(corner.beyond) == null) drawn[corner.beyond] = null;
        }
    }
}

/// The polygons of one region, or null when its outlines cross as drawn.
fn drawRegion(arena: Allocator, outlines: *const contours.Outlines, label: u32, closeness: []const contours.Closeness) Allocator.Error!?[]Polygon {
    var corners: std.ArrayList(Corner) = .empty;
    var points: std.ArrayList(triangulate.Point) = .empty;
    var edges: std.ArrayList(triangulate.Edge) = .empty;
    var numbers: std.AutoArrayHashMapUnmanaged([2]i32, u32) = .empty;
    for (outlines.starts[label]..outlines.starts[label + 1]) |index| {
        const loop = &outlines.loops[index];
        const straight = try contours.straighten(arena, loop, outlines.kept[index], closeness);
        if (straight.len < 3) return null;
        const first: u32 = @intCast(edges.items.len);
        for (straight) |corner| {
            const slot = try numbers.getOrPut(arena, .{ corner.x, corner.z });
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(points.items.len);
                try points.append(arena, .{ corner.x, corner.z });
                try corners.append(arena, corner);
            }
            try edges.append(arena, .{ .from = slot.value_ptr.*, .to = undefined, .tag = corner.beyond });
        }
        const loop_edges = edges.items[first..];
        for (loop_edges, 0..) |*edge, at| edge.to = loop_edges[(at + 1) % loop_edges.len].from;
    }
    const triangles = try triangulate.triangulate(arena, points.items, edges.items) orelse return null;
    if (triangles.len == 0) return null;
    return try joinConvex(arena, label, corners.items, points.items, triangles);
}

/// A polygon while triangles are joined into it: corners by number.
const Shape = struct {
    count: u32,
    corners: [max_corners]u32,
    tags: [max_corners]u32,
};

/// Join triangles across their longest shared edge first, as long as what comes
/// of it is convex and has no more than `max_corners` corners.
fn joinConvex(
    arena: Allocator,
    label: u32,
    corners: []const Corner,
    points: []const triangulate.Point,
    triangles: []const triangulate.Triangle,
) Allocator.Error![]Polygon {
    const shapes = try arena.alloc(Shape, triangles.len);
    const owner = try arena.alloc(u32, triangles.len);
    const Shared = struct {
        length: i64,
        from: u32,
        to: u32,
        left: u32,
        right: u32,

        fn before(_: void, one: @This(), other: @This()) bool {
            if (one.length != other.length) return one.length > other.length;
            if (one.from != other.from) return one.from < other.from;
            return one.to < other.to;
        }
    };
    var half: std.AutoArrayHashMapUnmanaged([2]u32, u32) = .empty;
    var shared: std.ArrayList(Shared) = .empty;
    for (triangles, 0..) |*triangle, index| {
        const number: u32 = @intCast(index);
        owner[index] = number;
        shapes[index] = .{ .count = 3, .corners = undefined, .tags = undefined };
        for (0..3) |edge| {
            const from = triangle.corners[edge];
            const to = triangle.corners[(edge + 1) % 3];
            shapes[index].corners[edge] = from;
            shapes[index].tags[edge] = triangle.tags[edge];
            if (triangle.tags[edge] != triangulate.inner) continue;
            if (half.get(.{ to, from })) |other| {
                const across = @as(i64, points[to][0] - points[from][0]);
                const along = @as(i64, points[to][1] - points[from][1]);
                try shared.append(arena, .{
                    .length = across * across + along * along,
                    .from = @min(from, to),
                    .to = @max(from, to),
                    .left = other,
                    .right = number,
                });
            } else try half.put(arena, .{ from, to }, number);
        }
    }
    std.sort.pdq(Shared, shared.items, {}, Shared.before);
    for (shared.items) |edge| {
        const left = ownerOf(owner, edge.left);
        const right = ownerOf(owner, edge.right);
        if (left == right) continue;
        const joined = join(&shapes[left], &shapes[right], edge.from, edge.to, points) orelse continue;
        const kept = @min(left, right);
        shapes[kept] = joined;
        owner[@max(left, right)] = kept;
    }

    var polygons: std.ArrayList(Polygon) = .empty;
    for (shapes, 0..) |*shape, index| {
        if (owner[index] != index) continue;
        var polygon: Polygon = .{ .count = @intCast(shape.count), .region = label, .corners = undefined };
        for (0..shape.count) |at| {
            polygon.corners[at] = corners[shape.corners[at]];
            // An edge inside the region has its own region beyond it.
            polygon.corners[at].beyond = if (shape.tags[at] == triangulate.inner) label else shape.tags[at];
        }
        try polygons.append(arena, polygon);
    }
    return polygons.items;
}

fn ownerOf(owner: []const u32, index: u32) u32 {
    var at = index;
    while (owner[at] != at) at = owner[at];
    return at;
}

/// The two shapes as one across the edge between two corners, or null when that
/// is not convex or has too many corners.
fn join(left: *const Shape, right: *const Shape, one: u32, other: u32, points: []const triangulate.Point) ?Shape {
    if (left.count + right.count - 2 > max_corners) return null;
    const left_edge = edgeOf(left, one, other) orelse return null;
    const right_edge = edgeOf(right, one, other) orelse return null;
    var joined: Shape = .{ .count = 0, .corners = undefined, .tags = undefined };
    // All of `left` from the end of the shared edge round to its beginning, then `right` likewise.
    inline for (.{ .{ left, left_edge }, .{ right, right_edge } }) |part| {
        const shape: *const Shape = part[0];
        for (1..shape.count) |step| {
            const at = (part[1] + step) % shape.count;
            joined.corners[joined.count] = shape.corners[at];
            joined.tags[joined.count] = shape.tags[at];
            joined.count += 1;
        }
    }
    for (0..joined.count) |at| {
        const before = joined.corners[(at + joined.count - 1) % joined.count];
        const here = joined.corners[at];
        const after = joined.corners[(at + 1) % joined.count];
        if (before == after) return null;
        if (triangulate.turn(points[before], points[here], points[after]) < 0) return null;
    }
    return joined;
}

fn edgeOf(shape: *const Shape, one: u32, other: u32) ?usize {
    for (0..shape.count) |at| {
        const from = shape.corners[at];
        const to = shape.corners[(at + 1) % shape.count];
        if ((from == one and to == other) or (from == other and to == one)) return at;
    }
    return null;
}

/// Join the polygons that share an edge. An edge is known by its two corners
/// and the regions on its sides, never by its height: two floors above each
/// other have edges over the same cells.
fn connect(arena: Allocator, polygons: []Polygon) Allocator.Error!u32 {
    const Key = struct { from: [2]i32, to: [2]i32, low: u32, high: u32 };
    const Half = struct { polygon: u16, edge: u8 };
    var open: std.AutoArrayHashMapUnmanaged(Key, Half) = .empty;
    for (polygons, 0..) |*polygon, index| {
        for (0..polygon.count) |edge| {
            const corner = &polygon.corners[edge];
            const next = &polygon.corners[(edge + 1) % polygon.count];
            if (corner.beyond == contours.wall or contours.sideOf(corner.beyond) != null) continue;
            const region = polygon.region;
            // The direction as the lower region sees it. Inside one region an
            // edge is met once each way, and the lower corner comes first.
            const forward = if (region != corner.beyond) region < corner.beyond else corner.x < next.x or (corner.x == next.x and corner.z < next.z);
            const here: [2]i32 = .{ corner.x, corner.z };
            const there: [2]i32 = .{ next.x, next.z };
            const key: Key = .{
                .from = if (forward) here else there,
                .to = if (forward) there else here,
                .low = @min(region, corner.beyond),
                .high = @max(region, corner.beyond),
            };
            if (open.fetchSwapRemove(key)) |entry| {
                const other = entry.value;
                polygon.beside[edge] = other.polygon;
                polygons[other.polygon].beside[other.edge] = @intCast(index);
            } else try open.put(arena, key, .{ .polygon = @intCast(index), .edge = @intCast(edge) });
        }
    }
    for (open.values()) |half| {
        // Nothing is there after all: the edge is a wall.
        polygons[half.polygon].corners[half.edge].beyond = contours.wall;
    }
    return @intCast(open.count());
}

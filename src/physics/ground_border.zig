//! **Where one mesh of ground goes on in another** (docs/PHYSICS.md → "Streamed
//! terrain chunks"). The chunks of a seamless world are one surface in many
//! bodies. Jolt forgives a body the edges between its own triangles and knows
//! nothing of the next body's, so whatever rolled or walked over a chunk's border
//! met an edge there and was sent up by it.
//!
//! A mark on a triangle says which of its corners are on the border, and how far
//! the ground bends down there. A hit on such a corner, or on the edge between
//! two of them, counts only as far as the bend goes; past it the next chunk's own
//! triangles hold what is there (`JoltPhysicsC_Zigame.cpp`, `groundKeepsHit`).
//! The two chunks share the corner's normal, so the hits one of them leaves out
//! are among those the other keeps, and nothing falls between them.
const std = @import("std");

/// What is said of a triangle: five bits, a number Jolt keeps with each one.
pub const Mark = packed struct(u8) {
    /// Its corners on the border, bit N for corner N.
    corners: u3 = 0,
    bend: Bend = .none,
    unused: u3 = 0,
};

/// How far the ground bends down at a triangle's border: the angle between the
/// triangle and the ground's own slant there. A hit counts to one a little wider.
pub const Bend = enum(u2) {
    /// To half a degree, or the ground bends up.
    none,
    /// To 3 degrees: hits count to 4.
    slight,
    /// To 9 degrees: hits count to 10.5.
    some,
    /// More: a ridge, where every hit counts.
    ridge,

    fn of(degrees: f32) Bend {
        // The negations take what is not a number for a ridge.
        if (degrees <= 0.5) return .none;
        if (degrees <= 3) return .slight;
        if (degrees <= 9) return .some;
        return .ridge;
    }
};

/// The marks of a mesh's triangles, from vertices with a place (`px`, `py`, `pz`)
/// and the ground's normal there (`nx`, `ny`, `nz`). Its border is every edge that
/// has a triangle on one side only. The caller's.
pub fn marksOf(comptime Vertex: type, allocator: std.mem.Allocator, vertices: []const Vertex, indices: []const u32) error{OutOfMemory}![]Mark {
    const marks = try allocator.alloc(Mark, indices.len / 3);
    errdefer allocator.free(marks);
    var edges = try Edges.init(allocator, indices);
    defer edges.deinit(allocator);
    var border = try std.DynamicBitSetUnmanaged.initEmpty(allocator, vertices.len);
    defer border.deinit(allocator);
    for (0..marks.len) |number| {
        const corners = indices[number * 3 ..][0..3];
        for (corners, 0..) |corner, side| {
            const next = corners[(side + 1) % 3];
            if (!edges.isOpen(corner, next)) continue;
            border.set(corner);
            border.set(next);
        }
    }
    for (marks, 0..) |*mark, number| {
        const corners = indices[number * 3 ..][0..3];
        mark.* = .{};
        for (corners, 0..) |corner, side| if (border.isSet(corner)) {
            mark.corners |= @as(u3, 1) << @intCast(side);
        };
        if (mark.corners == 0) continue;
        var places: [3][3]f32 = undefined;
        var normals: [3][3]f32 = undefined;
        for (corners, &places, &normals) |corner, *place, *normal| {
            const vertex = &vertices[corner];
            place.* = .{ vertex.px, vertex.py, vertex.pz };
            normal.* = .{ vertex.nx, vertex.ny, vertex.nz };
        }
        const face = cross(minus(places[1], places[0]), minus(places[2], places[0]));
        var bend: f32 = 0;
        var told: u3 = 0;
        for (0..3) |side| {
            const next = (side + 1) % 3;
            if (!edges.isOpen(corners[side], corners[next])) continue;
            told |= (@as(u3, 1) << @intCast(side)) | (@as(u3, 1) << @intCast(next));
            // Across the edge: how far the ground leans out of the triangle.
            const outward = cross(minus(places[next], places[side]), face);
            const slant = plus(normals[side], normals[next]);
            bend = @max(bend, angle(dot(slant, outward) / length(outward), dot(slant, face) / length(face)));
        }
        // Three corners on the border have an edge between two of them that is
        // none of it, or are a triangle by itself.
        if (told != mark.corners or mark.corners == 7) for (normals, 0..) |normal, side| {
            if (mark.corners & (@as(u3, 1) << @intCast(side)) == 0) continue;
            bend = @max(bend, angle(length(cross(normal, face)), dot(normal, face)));
        };
        mark.bend = .of(bend);
    }
    return marks;
}

fn angle(sine: f32, cosine: f32) f32 {
    return std.math.radiansToDegrees(std.math.atan2(sine, cosine));
}

/// Every edge of a list of triangles, and whether two of them have it.
const Edges = struct {
    /// An edge's corners, the lower one in the high half, or `empty`. The top bit
    /// is set once a second triangle has it.
    slots: []u64,

    const empty = std.math.maxInt(u64);
    const shared = @as(u64, 1) << 63;

    fn init(allocator: std.mem.Allocator, indices: []const u32) error{OutOfMemory}!Edges {
        const size = std.math.ceilPowerOfTwo(usize, indices.len + indices.len / 2 + 1) catch return error.OutOfMemory;
        const self = Edges{ .slots = try allocator.alloc(u64, size) };
        @memset(self.slots, empty);
        for (0..indices.len / 3) |number| {
            const corners = indices[number * 3 ..][0..3];
            for (corners, 0..) |corner, side| {
                const key = keyOf(corner, corners[(side + 1) % 3]);
                const slot = self.slotOf(key);
                slot.* = if (slot.* == empty) key else key | shared;
            }
        }
        return self;
    }

    fn deinit(self: *Edges, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
    }

    fn isOpen(self: *const Edges, from: u32, to: u32) bool {
        return self.slotOf(keyOf(from, to)).* & shared == 0;
    }

    fn keyOf(from: u32, to: u32) u64 {
        return @as(u64, @min(from, to)) << 32 | @max(from, to);
    }

    /// Where `key` is, or belongs.
    fn slotOf(self: *const Edges, key: u64) *u64 {
        const mask = self.slots.len - 1;
        var place: usize = @truncate((key *% 0x9E37_79B9_7F4A_7C15) >> 20);
        while (true) : (place += 1) {
            const slot = &self.slots[place & mask];
            if (slot.* == empty or slot.* & ~shared == key) return slot;
        }
    }
};

fn plus(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] + right[0], left[1] + right[1], left[2] + right[2] };
}

fn minus(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

fn cross(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[1] * right[2] - left[2] * right[1], left[2] * right[0] - left[0] * right[2], left[0] * right[1] - left[1] * right[0] };
}

fn dot(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn length(vector: [3]f32) f32 {
    return @sqrt(dot(vector, vector));
}

test {
    _ = @import("ground_border_tests.zig");
}

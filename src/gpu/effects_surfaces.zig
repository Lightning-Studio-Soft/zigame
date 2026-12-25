//! **Places all over a model's skin** (docs/EFFECTS.md -> "Where particles
//! start"): what `shape: mesh` starts from. A thousand of them a model, spread
//! by area, found once; a particle starts anywhere between one and the next.
const std = @import("std");
const math = @import("../math/vec.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const params = @import("../effects/params.zig");
const random = @import("../effects/random.zig");
const Primitive = @import("world_renderer.zig").Primitive;
const log = @import("../util/log.zig").scoped(.render);

const Allocator = std.mem.Allocator;
const SurfacePoint = params.SurfacePoint;

/// The places one model has.
pub const places_each = 1024;

/// One piece of a model and where it stands in it.
pub const Piece = struct { vertices: []const Vertex, indices: []const u32, placed: math.Mat };

/// Some of `Surfaces.points` in a row.
pub const Span = struct { first: u32, count: u32 };

/// What asking for a model's skin gives.
pub const Answer = union(enum) { pending, span: Span };

pub const Surfaces = struct {
    allocator: Allocator,
    /// The skins of every model asked for, one after the other.
    points: std.ArrayList(SurfacePoint) = .empty,
    known: std.StringHashMapUnmanaged(Span) = .empty,
    /// Moves when what was handed out no longer lies where it lay.
    version: u32 = 1,

    pub fn init(allocator: Allocator) Surfaces {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Surfaces) void {
        self.forget();
        self.known.deinit(self.allocator);
        self.points.deinit(self.allocator);
        self.* = undefined;
    }

    /// Find every skin again when it is next asked for: a file changed.
    pub fn forget(self: *Surfaces) void {
        if (self.known.count() == 0) return;
        var names = self.known.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.known.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        self.version +%= 1;
    }

    pub fn list(self: *const Surfaces, span: Span) []const SurfacePoint {
        return self.points.items[span.first..][0..span.count];
    }

    /// The skin of `mesh`: a cube, a sphere, or a model of the project
    /// (`assets/rock.glb#Name`). One that cannot be had has no places.
    pub fn of(self: *Surfaces, assets: *asset_cache.AssetCache, mesh: []const u8) Allocator.Error!Answer {
        if (self.known.get(mesh)) |span| return .{ .span = span };
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var pieces: std.ArrayList(Piece) = .empty;
        if (Primitive.fromName(mesh)) |primitive| {
            const cpu = primitive.build(arena) catch return error.OutOfMemory;
            try pieces.append(arena, .{ .vertices = cpu.vertices, .indices = cpu.indices, .placed = math.identity() });
        } else if (asset_path.isAssetRef(mesh)) {
            const ref = asset_path.parseRef(mesh);
            if (assets.mesh(ref.path)) |asset| {
                for (asset.model.primitives) |*primitive| {
                    if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
                    try pieces.append(arena, .{ .vertices = primitive.mesh.vertices, .indices = primitive.mesh.indices, .placed = primitive.transform });
                }
            } else if (assets.isPending(ref.path)) return .pending;
        }
        try self.points.ensureUnusedCapacity(self.allocator, places_each);
        const name = try self.allocator.dupe(u8, mesh);
        errdefer self.allocator.free(name);
        try self.known.ensureUnusedCapacity(self.allocator, 1);
        const count = try scatter(arena, pieces.items, self.points.unusedCapacitySlice()[0..places_each]);
        if (count == 0) log.warn("an effect starts from the surface of '{s}', which has none: it starts from one point", .{mesh});
        const span: Span = .{ .first = @intCast(self.points.items.len), .count = @intCast(count) };
        self.points.items.len += count;
        self.known.putAssumeCapacity(name, span);
        return .{ .span = span };
    }
};

/// Spread the places of `out` evenly over `pieces`, the same ones every time.
/// How many there are: all of them, or none when nothing has any surface.
pub fn scatter(allocator: Allocator, pieces: []const Piece, out: []SurfacePoint) Allocator.Error!usize {
    var triangles: usize = 0;
    for (pieces) |*piece| triangles += piece.indices.len / 3;
    if (triangles == 0) return 0;
    // How much surface there is up to the end of each triangle.
    const upto = try allocator.alloc(f64, triangles);
    defer allocator.free(upto);
    var whole: f64 = 0;
    var number: usize = 0;
    for (pieces) |*piece| for (0..piece.indices.len / 3) |triangle| {
        const area: f64 = if (cornersOf(piece, triangle)) |corners| corners.area else 0;
        whole += if (std.math.isFinite(area)) area else 0;
        upto[number] = whole;
        number += 1;
    };
    if (!(whole > 0)) return 0;
    const apart: f32 = @floatCast(@sqrt(whole / @as(f64, @floatFromInt(out.len))));
    var piece_index: usize = 0;
    var before: usize = 0;
    var at: usize = 0;
    for (out, 0..) |*slot, index| {
        const seed: u32 = @intCast(index);
        // One in each equal share of the surface: evener than chance.
        const share = (@as(f64, @floatFromInt(index)) + random.number(1, seed, 0)) / @as(f64, @floatFromInt(out.len));
        while (at + 1 < triangles and upto[at] < share * whole) at += 1;
        while (at - before >= pieces[piece_index].indices.len / 3) {
            before += pieces[piece_index].indices.len / 3;
            piece_index += 1;
        }
        const corners = cornersOf(&pieces[piece_index], at - before) orelse {
            slot.* = .{ .apart = apart };
            continue;
        };
        const first = @sqrt(random.number(1, seed, 1));
        const second = random.number(1, seed, 2);
        const weights: [3]f32 = .{ 1 - first, first * (1 - second), first * second };
        slot.* = .{ .position = .{ 0, 0, 0 }, .apart = apart, .normal = corners.normal };
        for (corners.places, weights) |place, weight| for (&slot.position, place) |*lane, value| {
            lane.* += value * weight;
        };
    }
    return out.len;
}

const Corners = struct { places: [3][3]f32, normal: [3]f32, area: f64 };

/// Triangle `triangle` of `piece` where it stands; null when its numbers name
/// corners it does not have.
fn cornersOf(piece: *const Piece, triangle: usize) ?Corners {
    var places: [3][3]f32 = undefined;
    for (&places, piece.indices[triangle * 3 ..][0..3]) |*place, index| {
        if (index >= piece.vertices.len) return null;
        const vertex = &piece.vertices[index];
        const moved = math.mul(math.vec4(vertex.px, vertex.py, vertex.pz, 1), piece.placed);
        place.* = .{ moved[0], moved[1], moved[2] };
    }
    const first = less(places[1], places[0]);
    const second = less(places[2], places[0]);
    const cross: [3]f32 = .{
        first[1] * second[2] - first[2] * second[1],
        first[2] * second[0] - first[0] * second[2],
        first[0] * second[1] - first[1] * second[0],
    };
    const long = @sqrt(cross[0] * cross[0] + cross[1] * cross[1] + cross[2] * cross[2]);
    const flat = !(long > 1e-20);
    return .{
        .places = places,
        .normal = if (flat) .{ 0, 1, 0 } else .{ cross[0] / long, cross[1] / long, cross[2] / long },
        .area = if (flat) 0 else 0.5 * @as(f64, long),
    };
}

fn less(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

test {
    _ = @import("effects_surfaces_tests.zig");
}

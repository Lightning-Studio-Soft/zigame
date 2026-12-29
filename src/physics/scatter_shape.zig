//! Coarse static triangles for scattered models. Cluster in model space,
//! retaining the original winding and dropping collapsed and duplicate faces.
//! Built once on the loader, independent of the renderer or any camera.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const decode = @import("../assets/decode.zig");
const import_settings = @import("../assets/import_settings.zig");
const asset_path = @import("../assets/asset_path.zig");
const Allocator = std.mem.Allocator;
const Point = [3]f32;
const resolution = 16;
const limit = 32768;

pub const Shape = struct {
    /// Metres along the longest side of the model's box: `vertices` and `bounds`
    /// are multiples of it, `radius` is in metres.
    unit: f32,
    vertices: []Point,
    indices: []u32,
    bounds: gltf.Bounds,
    radius: f32,

    pub fn deinit(self: *Shape, allocator: Allocator) void {
        allocator.free(self.vertices);
        allocator.free(self.indices);
    }
};

/// Load only geometry and the import transform, using the worker's own Io.
pub fn load(source: decode.Source, root: []const u8, mesh: []const u8) !Shape {
    const allocator = source.allocator;
    const ref = asset_path.parseRef(mesh);
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const key = asset_path.normalize(&buffer, ref.path) orelse return error.InvalidPath;
    const path = try asset_path.joinUnder(allocator, root, key) orelse return error.InvalidPath;
    defer allocator.free(path);
    const bytes = try source.reader.read(source.io, allocator, path, gltf.max_file_bytes);
    defer allocator.free(bytes);
    var resolver = decode.ReaderResolver{ .dir = std.fs.path.dirname(path) orelse ".", .source = source };
    var model = try gltf.parse(allocator, bytes, resolver.resolver(), null);
    defer model.deinit();
    const sidecar = try import_settings.sidecarPath(allocator, path);
    defer allocator.free(sidecar);
    try model.applyImport(decode.readSettings(source, sidecar, key).modelImport());
    return coarse(allocator, &model, ref.fragment);
}

/// Whether physics takes a triangle for one: it leaves out what is all but a line
/// or a point, and takes no shape in which nothing is left. It measures that in
/// the numbers it is given, whatever they are of: hence `Shape.unit`.
fn hasArea(one: Point, two: Point, three: Point) bool {
    var along: [2]@Vector(3, f32) = undefined;
    for (&along, [_]Point{ two, three }) |*side, to| side.* = @as(@Vector(3, f32), to) - @as(@Vector(3, f32), one);
    const across = [3]f32{
        along[0][1] * along[1][2] - along[0][2] * along[1][1],
        along[0][2] * along[1][0] - along[0][0] * along[1][2],
        along[0][0] * along[1][1] - along[0][1] * along[1][0],
    };
    return across[0] * across[0] + across[1] * across[1] + across[2] * across[2] > 1e-12;
}

fn coarse(allocator: Allocator, model: *const gltf.Model, fragment: ?[]const u8) !Shape {
    const bounds = model.boundsNamed(fragment) orelse return error.EmptyMesh;
    const extent = bounds.extent();
    var radius: f32 = 0;
    for (bounds.min, bounds.max, extent) |low, high, length| {
        if (!std.math.isFinite(length) or @max(@abs(low), @abs(high)) > 1.0e7) return error.InvalidMesh;
        radius += @max(low * low, high * high);
    }
    const unit = @max(extent[0], extent[1], extent[2]);
    if (!(unit > 0)) return error.EmptyMesh;
    var vertices: std.ArrayList(Point) = .empty;
    defer vertices.deinit(allocator);
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(allocator);
    var faces: std.AutoHashMapUnmanaged([3]u32, void) = .empty;
    defer faces.deinit(allocator);
    var bins: [resolution * resolution * resolution]?u32 = @splat(null);
    var remap: std.ArrayList(u32) = .empty;
    defer remap.deinit(allocator);
    for (model.primitives) |primitive| {
        if (fragment) |part| if (!std.mem.eql(u8, part, primitive.name)) continue;
        try remap.resize(allocator, primitive.mesh.vertices.len);
        for (primitive.mesh.vertices, remap.items) |vertex, *index| {
            const point = gltf.placePoint(primitive.transform, .{ vertex.px, vertex.py, vertex.pz });
            var bin: usize = 0;
            for (point, bounds.min, extent) |value, low, size| {
                if (!std.math.isFinite(value)) return error.InvalidMesh;
                const fraction = if (size > unit * 1e-6) (value - low) / size else 0;
                bin = bin * resolution + @as(usize, @intFromFloat(std.math.clamp(fraction * resolution, 0, resolution - 1)));
            }
            if (bins[bin] == null) {
                bins[bin] = @intCast(vertices.items.len);
                try vertices.append(allocator, inUnits(point, unit));
            }
            index.* = bins[bin].?;
        }
        const source = primitive.mesh.indices;
        for (0..source.len / 3) |triangle| {
            var face: [3]u32 = undefined;
            for (&face, source[triangle * 3 ..][0..3]) |*slot, raw| {
                if (raw >= remap.items.len) return error.InvalidMesh;
                slot.* = remap.items[raw];
            }
            if (face[0] == face[1] or face[1] == face[2] or face[2] == face[0]) continue;
            if (!hasArea(vertices.items[face[0]], vertices.items[face[1]], vertices.items[face[2]])) continue;
            // Never `face = .{ face[1], face[2], face[0] }`: that writes the first
            // corner before it reads it for the last.
            while (face[0] > face[1] or face[0] > face[2]) std.mem.rotate(u32, &face, 1);
            if ((try faces.getOrPut(allocator, face)).found_existing) continue;
            if (faces.count() > limit) return error.TooManyTriangles;
            try indices.appendSlice(allocator, &face);
        }
    }
    if (indices.items.len == 0) return error.EmptyMesh;
    const points = try vertices.toOwnedSlice(allocator);
    errdefer allocator.free(points);
    return .{ .vertices = points, .indices = try indices.toOwnedSlice(allocator), .bounds = .{ .min = inUnits(bounds.min, unit), .max = inUnits(bounds.max, unit) }, .unit = unit, .radius = @sqrt(radius) };
}

fn inUnits(point: Point, unit: f32) Point {
    return .{ point[0] / unit, point[1] / unit, point[2] / unit };
}

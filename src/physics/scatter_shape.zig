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
    vertices: []Point,
    indices: []u32,
    bounds: gltf.Bounds,
    radius: f32,
    signature: u64,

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

fn coarse(allocator: Allocator, model: *const gltf.Model, fragment: ?[]const u8) !Shape {
    const bounds = model.boundsNamed(fragment) orelse return error.EmptyMesh;
    const extent = bounds.extent();
    var radius: f32 = 0;
    for (bounds.min, bounds.max, extent) |low, high, length| {
        if (!std.math.isFinite(length) or @max(@abs(low), @abs(high)) > 1.0e7) return error.InvalidMesh;
        radius += @max(low * low, high * high);
    }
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
                const fraction = if (size > 1e-6) (value - low) / size else 0;
                bin = bin * resolution + @as(usize, @intFromFloat(std.math.clamp(fraction * resolution, 0, resolution - 1)));
            }
            if (bins[bin] == null) {
                bins[bin] = @intCast(vertices.items.len);
                try vertices.append(allocator, point);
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
            while (face[0] > face[1] or face[0] > face[2]) face = .{ face[1], face[2], face[0] };
            if ((try faces.getOrPut(allocator, face)).found_existing) continue;
            if (faces.count() > limit) return error.TooManyTriangles;
            try indices.appendSlice(allocator, &face);
        }
    }
    if (indices.items.len == 0) return error.EmptyMesh;
    const points = try vertices.toOwnedSlice(allocator);
    errdefer allocator.free(points);
    // Stable across worker schedules, but a changed shape at the same path
    // requires a new body even when all its transforms are unchanged.
    var hash = std.hash.Wyhash.init(0x514d0001);
    hash.update(std.mem.sliceAsBytes(points));
    hash.update(std.mem.sliceAsBytes(indices.items));
    return .{ .vertices = points, .indices = try indices.toOwnedSlice(allocator), .bounds = bounds, .radius = @sqrt(radius), .signature = hash.final() };
}

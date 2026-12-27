//! The same inspection for project validation, the CLI and MCP. All returned
//! slices live in the supplied arena. Validation never writes review files.
const std = @import("std");
const Project = @import("../project/project.zig").Project;
const Fur = @import("../components/fur.zig").Fur;
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const fur_map = @import("../assets/fur_map.zig");
const places = @import("places.zig");
const report = @import("report.zig");
const space = @import("space.zig");
const coat = @import("coat.zig");
const Part = report.Part;
const Point = space.Point;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Image = @import("../image/png.zig").Image;

pub const Input = struct {
    model: Text,
    entity: bool = false,
    fur: ?*const Fur = null,
    out: ?Text = null,
};
pub fn run(arena: Allocator, project: *const Project, input: Input) !report.Report {
    if (asset_path.escapesProject(input.model)) return error.InvalidModelPath;
    const ref = asset_path.parseRef(input.model);
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = try arena.dupe(u8, asset_path.normalize(&buffer, ref.path) orelse return error.InvalidModelPath);
    if (asset_path.kindOf(path) != .gltf or !std.mem.startsWith(u8, path, "assets/") or asset_path.escapesProject(path)) return error.InvalidModelPath;
    const file = try std.mem.concat(arena, u8, &.{ path, places.suffix });
    const text = project.readFile(arena, file, places.max_bytes) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var config = if (text) |bytes| try places.parse(arena, bytes) else places.Config{};
    if (input.entity) {
        config.shape = "";
        config.color = "";
        config.long = null;
        if (input.fur) |fur| if (fur.active()) {
            if (fur.partName().len > 0) {
                if (ref.fragment) |fragment| if (!std.mem.eql(u8, fragment, fur.partName())) return error.FurPartDoesNotMatchMesh;
                config.part = fur.partName();
            }
            config.shape = fur.shapeMap();
            config.color = fur.colorMap();
            config.long = fur.length;
        };
    }
    if (ref.fragment) |name| config.part = name;
    const absolute = try project.resolve(arena, path);
    var resolver = gltf.FileResolver{ .dir = std.fs.path.dirname(absolute) orelse "." };
    var model = try gltf.inspect(arena, try project.readFile(arena, path, gltf.max_file_bytes), resolver.resolver());
    defer model.deinit();
    try model.applyImport(@import("../assets/import_settings.zig").read(arena, project, path).modelImport());
    const parts = try unpack(arena, &model, config.part);
    const shape = try readMap(arena, project, config.shape, false);
    const color = try readMap(arena, project, config.color, true);
    if (shape != null and color != null and (shape.?.width != color.?.width or shape.?.height != color.?.height)) return error.FurMapSizesDiffer;
    const maps: ?coat.Maps = if (shape != null or color != null or config.long != null)
        .{ .shape = shape, .color = color, .long = config.long orelse (Fur{}).length }
    else
        null;
    var review = try inspect(arena, config, parts, maps);
    review.report.model = path;
    if (input.out) |out| {
        review.report.marks = try std.mem.concat(arena, u8, &.{ out, "/marks.png" });
        review.report.json = try std.mem.concat(arena, u8, &.{ out, "/report.json" });
        const picture = try @import("picture.zig").draw(arena, parts, review.marks.items);
        try project.writeFile(review.report.marks, picture);
        try project.writeFile(review.report.json, try std.json.Stringify.valueAlloc(arena, review.report, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }));
    }
    return review.report;
}

fn readMap(arena: Allocator, project: *const Project, path: Text, rgb: bool) !?Image {
    if (path.len == 0) return null;
    if (!fur_map.validPath(path)) return error.InvalidFurMapPath;
    return try fur_map.decode(arena, try project.readFile(arena, path, fur_map.max_bytes), rgb);
}

/// Body first. Combine a node's material primitives before welding or
/// comparing cuts. Loading through gltf keeps sparse and strided data safe.
fn unpack(arena: Allocator, model: *const gltf.Model, wanted: Text) ![]Part {
    const Builder = struct { vertices: std.ArrayList(report.Vertex) = .empty, faces: std.ArrayList(report.Face) = .empty, skinned: bool = false };
    // The loaded glTF goes away before the answer. Own the names once per
    // node, even when thousands of samples point to the same joint.
    const names = try arena.alloc(Text, model.nodes.len);
    for (names, model.nodes) |*name, node| name.* = try arena.dupe(u8, node.name);
    var builders: std.StringArrayHashMapUnmanaged(Builder) = .empty;
    var count: usize = 0;
    for (model.primitives) |primitive| {
        const mesh = primitive.mesh;
        if (mesh.indices.len == 0) continue;
        if (mesh.indices.len % 3 != 0) return error.InvalidFaces;
        if (mesh.vertices.len > 500_000 or mesh.indices.len > 1_500_000) return error.ModelTooLarge;
        count += mesh.vertices.len + mesh.indices.len;
        if (count > 2_000_000 or builders.count() > 512) return error.ModelTooLarge;
        const entry = try builders.getOrPut(arena, primitive.name);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const builder = entry.value_ptr;
        const base = builder.vertices.items.len;
        for (mesh.vertices, 0..) |source, index| {
            const point = gltf.placePoint(primitive.transform, .{ source.px, source.py, source.pz });
            const normal = gltf.placeNormal(primitive.transform, .{ source.nx, source.ny, source.nz });
            var vertex: report.Vertex = .{ .point = .{ point[0], point[1], point[2] }, .normal = .{ normal[0], normal[1], normal[2] }, .uv = .{ source.u, source.v } };
            for (vertex.point, vertex.normal) |coord, direction| if (!(@abs(coord) < 1e9 and std.math.isFinite(direction))) return error.InvalidVertex;
            for (vertex.uv) |coord| if (!std.math.isFinite(coord)) return error.InvalidUV;
            if (primitive.skin) |skin| {
                builder.skinned = true;
                vertex.weight = 0;
                if (primitive.skin_vertices) |weights| {
                    var strongest: f32 = -1;
                    const influence = weights[index];
                    for (influence.weights, influence.joints) |weight, joint| {
                        if (!std.math.isFinite(weight)) return error.InvalidWeight;
                        vertex.weight += weight;
                        if (weight <= strongest) continue;
                        strongest = weight;
                        const bone = names[model.skins[skin].joints[joint]];
                        if (bone.len > 0) vertex.bone = bone;
                    }
                }
            }
            try builder.vertices.append(arena, vertex);
        }
        var start: usize = 0;
        while (start < mesh.indices.len) : (start += 3) {
            var face: report.Face = undefined;
            for (&face, mesh.indices[start..][0..3]) |*id, index| {
                if (index >= mesh.vertices.len) return error.InvalidFaces;
                id.* = index + base;
            }
            try builder.faces.append(arena, face);
        }
    }
    if (builders.count() == 0) return error.NoUsableFaces;
    const parts = try arena.alloc(Part, builders.count());
    var primary: usize = 0;
    for (builders.keys(), builders.values(), parts, 0..) |name, builder, *part, index| {
        part.* = .{ .name = try arena.dupe(u8, name), .vertices = builder.vertices.items, .faces = builder.faces.items };
        const best = builders.values()[primary];
        if ((builder.skinned and !best.skinned) or (builder.skinned == best.skinned and builder.faces.items.len > best.faces.items.len)) primary = index;
    }
    if (wanted.len != 0) primary = builders.getIndex(wanted) orelse return error.MissingBodyPart;
    std.mem.swap(Part, &parts[0], &parts[primary]);
    return parts;
}

pub fn inspect(arena: Allocator, config: places.Config, parts: []const Part, maps: ?coat.Maps) !report.Review {
    var review = try report.Review.init(arena, config, parts[0]);
    var other_points: std.ArrayList(Point) = .empty;
    for (parts[1..]) |part| for (part.vertices) |vertex| try other_points.append(arena, vertex.point);
    var others = try space.Tree.init(arena, other_points.items);
    const mesh = @import("mesh.zig");
    try mesh.inspect(&review, parts[0], &others, true);
    for (parts[1..]) |part| try mesh.inspect(&review, part, &review.tree, false);
    const dots = try @import("surface.zig").spread(&review);
    if (maps) |hair| {
        if (dots.len > 0) {
            review.report.fur = "checked";
            try coat.inspect(&review, dots, hair, &others, parts[1..]);
        } else {
            review.report.fur = "skipped (no usable UVs)";
            const point = parts[0].vertices[0].point;
            try review.count(parts[0].name, "missing fur layout", &.{.{ .point = point }}, "Unwrap the first UV set into the picture.");
        }
    }
    try @import("measure.zig").inspect(&review, dots, parts[1..]);
    return review;
}
test {
    _ = @import("check_tests.zig");
}

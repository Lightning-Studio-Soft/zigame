//! Fuzz target: glTF 2.0 / GLB (`assets/gltf.zig`) — every model a person
//! drops in. The accepted model is held to the invariants every consumer
//! relies on (`checkModel`), animated, and merged; a GLB is edited through
//! its JSON chunk and rebuilt so the container stays valid.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const gltf = @import("../../assets/gltf.zig");
const morph_targets = @import("../../assets/morph_targets.zig");
const animator = @import("../../animation/animator.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// glTF 2.0 / GLB (`assets/gltf.zig`): every model a person drops in.
pub const target = Target{
    .name = "gltf",
    .format = .json,
    .run = runGltf,
    .mutate = mutateGlb,
    .dictionary = &.{
        "asset",               "scene",      "scenes",               "nodes",                 "meshes",                     "primitives",            "attributes",
        "POSITION",            "NORMAL",     "TEXCOORD_0",           "JOINTS_0",              "WEIGHTS_0",                  "indices",               "material",
        "accessors",           "bufferView", "byteOffset",           "byteLength",            "byteStride",                 "count",                 "componentType",
        "type",                "SCALAR",     "VEC2",                 "VEC3",                  "VEC4",                       "MAT4",                  "buffers",
        "bufferViews",         "uri",        "images",               "textures",              "materials",                  "skins",                 "joints",
        "inverseBindMatrices", "animations", "channels",             "samplers",              "input",                      "output",                "interpolation",
        "CUBICSPLINE",         "STEP",       "target",               "node",                  "path",                       "rotation",              "translation",
        "matrix",              "children",   "mesh",                 "skin",                  "mode",                       "sparse",                "normalized",
        "min",                 "max",        "pbrMetallicRoughness", "baseColorTexture",      "index",                      "source",                "mimeType",
        // The external-file rule (docs/ASSETS.md -> "External files"): every
        // spelling of "somewhere other than the model's own folder".
        "../",                 "..\\",       "%2e%2e/",              "%2e%2e%2f",             "%5c",                        "file:///",              "C:\\",
        "%00",                 "/etc/",
        // Extensions (docs/ASSETS.md -> "glTF extensions").
             "extensions",           "extensionsUsed",        "extensionsRequired",         "KHR_texture_transform", "offset",
        "scale",               "texCoord",   "KHR_materials_unlit",  "KHR_mesh_quantization", "KHR_draco_mesh_compression", "EXT_texture_webp",
        // Shapes (docs/RENDERING.md -> "Morph targets").
             "targets",
        "weights",             "extras",     "targetNames",
    },
};

fn runGltf(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = gltf.Diag{};
    var resolver_state = ResolverState{};
    const parsed = gltf.parse(allocator, input, resolverFor(&resolver_state), &diag);
    // Checked whether the parse succeeded or not: an escaping path must never
    // reach a resolver, even on the way to a refusal.
    if (resolver_state.escaped_len > 0) {
        if (parsed) |accepted| {
            var model = accepted;
            model.deinit();
        } else |_| {}
        return modelBroken("the resolver was asked for \"{f}\", which is not inside the model's folder", .{std.zig.fmtString(resolver_state.escaped[0..resolver_state.escaped_len])});
    }
    var model = try parsed;
    defer model.deinit();
    try checkModel(&model);
    // What the renderer, the importer and the animator do with a model.
    _ = model.bounds();
    _ = model.triangleCount();
    for (model.skins) |*skin| {
        for (model.animations) |*clip| {
            for ([_]f32{ 0, clip.duration * 0.5, clip.duration, clip.duration + 1 }) |time| {
                const joints = try animator.evaluateSkin(allocator, &model, clip, skin, time);
                allocator.free(joints);
            }
        }
    }
    try model.applyImport(.{ .scale = 0.01, .z_up = true, .merge = true });
    try checkModel(&model);
}

/// What every consumer of a `Model` assumes: every index points inside its
/// own arrays. The renderer, the physics' mesh shapes, the merge and the
/// animator all index with these numbers, so the LOADER must refuse a file
/// whose numbers do not hold, or the first consumer walks off an array.
fn checkModel(model: *const gltf.Model) error{FuzzOracle}!void {
    // The importer copies every dependency into the project and the renderer
    // reads each one from the model's folder: none may point anywhere else.
    for (model.dependencies) |dependency| {
        if (!isInsideFolder(dependency)) return modelBroken("dependency \"{f}\" is not inside the model's folder", .{std.zig.fmtString(dependency)});
    }
    for (model.primitives, 0..) |primitive, index| {
        for (primitive.mesh.indices) |vertex| {
            if (vertex >= primitive.mesh.vertices.len) return modelBroken("primitive {d}: index {d} past {d} vertices", .{ index, vertex, primitive.mesh.vertices.len });
        }
        if (primitive.material) |material| {
            if (material >= model.materials.len) return modelBroken("primitive {d}: material {d} of {d}", .{ index, material, model.materials.len });
        }
        for (primitive.variants) |variant| {
            const material = (variant orelse continue).material orelse continue;
            if (material >= model.materials.len) return modelBroken("primitive {d}: material {d} of {d} in a variant", .{ index, material, model.materials.len });
        }
        if (primitive.uvs1) |uvs1| {
            if (uvs1.len != primitive.mesh.vertices.len) return modelBroken("primitive {d}: {d} second UVs for {d} vertices", .{ index, uvs1.len, primitive.mesh.vertices.len });
        }
        if (primitive.skin) |skin| {
            if (skin >= model.skins.len) return modelBroken("primitive {d}: skin {d} of {d}", .{ index, skin, model.skins.len });
            const influences = primitive.skin_vertices orelse return modelBroken("primitive {d}: skinned without influences", .{index});
            if (influences.len != primitive.mesh.vertices.len) return modelBroken("primitive {d}: {d} influences for {d} vertices", .{ index, influences.len, primitive.mesh.vertices.len });
            for (influences) |influence| {
                for (influence.joints) |joint| {
                    if (joint >= model.skins[skin].joints.len) return modelBroken("primitive {d}: joint {d} of {d}", .{ index, joint, model.skins[skin].joints.len });
                }
            }
        }
        if (model.nodes.len > 0 and primitive.node >= model.nodes.len) return modelBroken("primitive {d}: node {d} of {d}", .{ index, primitive.node, model.nodes.len });
        if (primitive.morph) |*morph| try checkShapes(model, index, primitive.mesh.vertices.len, morph);
    }
    for (model.materials, 0..) |material, index| {
        for (std.enums.values(gltf.Map)) |map| {
            const image = material.imageOf(map) orelse continue;
            if (image >= model.images.len) return modelBroken("material {d}: {s} image {d} of {d}", .{ index, map.label(), image, model.images.len });
        }
    }
    for (model.nodes, 0..) |node, index| {
        if (node.parent) |parent| {
            if (parent >= model.nodes.len) return modelBroken("node {d}: parent {d}", .{ index, parent });
        }
        for (node.children) |child| {
            if (child >= model.nodes.len) return modelBroken("node {d}: child {d}", .{ index, child });
        }
        if (node.skin) |skin| {
            if (skin >= model.skins.len) return modelBroken("node {d}: skin {d}", .{ index, skin });
        }
    }
    for (model.skins, 0..) |skin, index| {
        if (skin.inverse_bind.len != skin.joints.len) return modelBroken("skin {d}: {d} bind matrices for {d} joints", .{ index, skin.inverse_bind.len, skin.joints.len });
        for (skin.joints) |joint| {
            if (joint >= model.nodes.len) return modelBroken("skin {d}: joint node {d} of {d}", .{ index, joint, model.nodes.len });
        }
    }
    for (model.animations, 0..) |clip, index| {
        for (clip.channels) |channel| {
            if (channel.node >= model.nodes.len) return modelBroken("animation {d}: node {d}", .{ index, channel.node });
            if (channel.sampler >= clip.samplers.len) return modelBroken("animation {d}: sampler {d}", .{ index, channel.sampler });
            // The animator reads a translation or scale as three lanes and a
            // rotation as four, straight out of `values`.
            const wanted: usize = switch (channel.path) {
                .translation, .scale => 3,
                .rotation => 4,
                .weights => continue,
            };
            if (clip.samplers[channel.sampler].components != wanted) return modelBroken("animation {d}: a {s} channel over a {d}-lane sampler", .{ index, @tagName(channel.path), clip.samplers[channel.sampler].components });
        }
        for (clip.samplers, 0..) |sampler, sampler_index| {
            const per_key = sampler.components * @as(usize, if (sampler.interpolation == .cubicspline) 3 else 1);
            if (sampler.values.len != sampler.times.len * per_key) return modelBroken("animation {d} sampler {d}: {d} values for {d} keys", .{ index, sampler_index, sampler.values.len, sampler.times.len });
        }
    }
}

/// The renderer blends straight into a copy of the part's points with these
/// lists, and hands them to the graphics card as they are.
fn checkShapes(model: *const gltf.Model, part: usize, points: usize, morph: *const morph_targets.Morph) error{FuzzOracle}!void {
    const count = morph.targets.len;
    if (count > morph_targets.max_targets) return modelBroken("primitive {d}: {d} shapes", .{ part, count });
    if (morph.default_weights.len != 0 and morph.default_weights.len != count) return modelBroken("primitive {d}: {d} weights for {d} shapes", .{ part, morph.default_weights.len, count });
    if (morph.target_names.len > count) return modelBroken("primitive {d}: {d} names for {d} shapes", .{ part, morph.target_names.len, count });
    if (morph.shapes.len != morph.target_names.len) return modelBroken("primitive {d}: {d} of {d} names are looked up", .{ part, morph.shapes.len, morph.target_names.len });
    for (morph.shapes, morph.target_names) |shape, name| {
        if (shape == morph_targets.unnamed) continue;
        if (shape >= model.shapes.list.len) return modelBroken("primitive {d}: name {d} of {d}", .{ part, shape, model.shapes.list.len });
        if (!std.mem.eql(u8, model.shapes.list[shape], name)) return modelBroken("primitive {d}: \"{f}\" is looked up as \"{f}\"", .{ part, std.zig.fmtString(name), std.zig.fmtString(model.shapes.list[shape]) });
    }
    for (morph.targets, 0..) |*target_shape, index| {
        const moves = target_shape.positions.len;
        if (target_shape.normals) |normals| {
            if (normals.len != moves) return modelBroken("primitive {d} shape {d}: {d} normals for {d} moves", .{ part, index, normals.len, moves });
        }
        const listed = target_shape.vertices orelse {
            if (moves != points) return modelBroken("primitive {d} shape {d}: {d} moves for {d} points", .{ part, index, moves, points });
            continue;
        };
        if (listed.len != moves) return modelBroken("primitive {d} shape {d}: {d} points listed for {d} moves", .{ part, index, listed.len, moves });
        for (listed, 0..) |vertex, entry| {
            if (vertex >= points) return modelBroken("primitive {d} shape {d}: point {d} of {d}", .{ part, index, vertex, points });
            if (entry > 0 and vertex <= listed[entry - 1]) return modelBroken("primitive {d} shape {d}: point {d} after {d}", .{ part, index, vertex, listed[entry - 1] });
        }
    }
}

fn modelBroken(comptime fmt: []const u8, args: anytype) error{FuzzOracle} {
    std.debug.print("\nfuzz oracle: gltf: the loader accepted a model that breaks its own invariant: " ++ fmt ++ "\n", args);
    return error.FuzzOracle;
}

/// Whether a path a resolver was handed stays in the model's folder: relative,
/// `/`-separated, no `.`/`..` segment, no drive or scheme, no control byte —
/// what `gltf.externalPath` promises, checked independently of it.
fn isInsideFolder(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '\\' or byte == ':') return false;
    }
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    }
    return true;
}

/// What the resolver saw during one parse: the first path outside the
/// model's folder it was asked for, if any.
const ResolverState = struct {
    escaped: [256]u8 = undefined,
    escaped_len: usize = 0,
};

/// External buffers and images out of memory: every `.bin` is 64 KiB of
/// zeros (big enough that a file naming one a thousand times shows in the
/// budget), every `.png` a 1 x 1 picture, anything else is missing — so the
/// loader's external-resource paths run without a disk.
fn resolverFor(state: *ResolverState) gltf.Resolver {
    return .{ .ctx = state, .loadFn = loadFromMemory };
}

const external_bin_bytes = 64 * 1024;
const one_pixel_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xf9\xcf\xc0\xf0\x1f\x00\x05\x14\x02\x03\xe2\x52\xb0\x7b\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

fn loadFromMemory(context: *anyopaque, allocator: Allocator, uri: []const u8) anyerror![]u8 {
    const state: *ResolverState = @ptrCast(@alignCast(context));
    if (!isInsideFolder(uri)) {
        if (state.escaped_len == 0) {
            state.escaped_len = @max(1, @min(uri.len, state.escaped.len));
            @memcpy(state.escaped[0..@min(uri.len, state.escaped.len)], uri[0..@min(uri.len, state.escaped.len)]);
        }
        return error.FileNotFound;
    }
    if (std.mem.endsWith(u8, uri, ".bin")) {
        const bytes = try allocator.alloc(u8, external_bin_bytes);
        @memset(bytes, 0);
        return bytes;
    }
    if (std.mem.endsWith(u8, uri, ".png")) return allocator.dupe(u8, one_pixel_png);
    return error.FileNotFound;
}

/// A GLB edit that keeps the container valid: the JSON chunk edited as a
/// document (or as bytes), the binary chunk as bytes, the container rebuilt.
pub fn mutateGlb(edits: *fuzz.Mutator, allocator: Allocator, input: []const u8) error{OutOfMemory}!?[]u8 {
    if (input.len < 20 or std.mem.readInt(u32, input[0..4], .little) != gltf.glb_magic) return null;
    const json_len: usize = std.mem.readInt(u32, input[12..16], .little);
    if (json_len > input.len - 20) return null;
    const json = input[20..][0..json_len];
    const rest = input[20 + json_len ..];
    const bin: []const u8 = if (rest.len >= 8) blk: {
        const bin_len: usize = std.mem.readInt(u32, rest[0..4], .little);
        break :blk if (bin_len <= rest.len - 8) rest[8..][0..bin_len] else &.{};
    } else &.{};
    if (edits.random.uintLessThan(u8, 4) != 0) {
        const edited = try edits.mutate(allocator, std.mem.trimEnd(u8, json, " "), .json, 1 << 20);
        defer allocator.free(edited);
        return try gltf.encodeGlb(allocator, edited, bin);
    }
    const edited = try edits.mutateBytes(allocator, bin, .binary, 1 << 20);
    defer allocator.free(edited);
    return try gltf.encodeGlb(allocator, json, edited);
}

//! A skinned model stands at its real size before anything animates it
//! (docs/ASSETS.md → "A skinned model at rest"). A file may keep its vertices
//! in units of their own and put the matrix that undoes them in the inverse
//! bind matrices (gltfpack's quantized rigs), or above the joints (an armature
//! node scaled by 0.01); with no `Animator` nothing applies either, so the
//! loader carries the vertices there.
const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");
const math = @import("../math/vec.zig");
const animator = @import("../animation/animator.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// How tall and wide the rig is, in metres, once it is posed.
pub const tall: f32 = 4;
pub const wide: f32 = 4381.0 / 16383.0 * tall;

/// A 4 m square tube on two joints, the second half way up, made here in code.
pub const Rig = struct {
    /// 16-bit positions in 0..16383 and the scale that undoes them in the
    /// inverse bind matrices, as gltfpack writes; else float centimetres
    /// under an armature node scaled by 0.01, as Blender writes a Mixamo rig.
    quantized: bool = true,
    /// Members put inside the second joint's node, after its translation.
    second_joint: []const u8 = "",
    /// Members put inside the primitive (morph targets).
    primitive: []const u8 = "",
    /// Members put inside the armature node.
    armature: ?[]const u8 = null,
    /// What every vertex's first weight byte holds.
    weight: u8 = 255,
    /// The joint the upper vertices name.
    upper_joint: u8 = 1,
    /// Written over every lane of both inverse bind matrices.
    bind_lane: ?f32 = null,
    /// How many tubes share the one mesh, each on a skin of its own.
    tubes: usize = 1,

    const pos_at = 0;
    const joints_at = 96;
    const weights_at = 128;
    const bind_at = 160;
    const index_at = 288;
    const time_at = 360;
    const turn_at = 368;
    const bin_len = 400;

    /// The file's `.gltf` text; the caller frees it.
    pub fn file(self: Rig) ![]u8 {
        var bin: [bin_len]u8 = @splat(0);
        const unit: f32 = if (self.quantized) tall / 16383.0 else 1;
        const high: f32 = if (self.quantized) 16383 else tall * 100;
        const side: f32 = if (self.quantized) 4381 else wide * 100;
        for (0..8) |corner| {
            const point = [3]f32{
                if (corner & 1 != 0) side else 0,
                if (corner & 2 != 0) high else 0,
                if (corner & 4 != 0) side else 0,
            };
            for (point, 0..) |value, lane| {
                if (self.quantized)
                    std.mem.writeInt(u16, bin[pos_at + corner * 8 + lane * 2 ..][0..2], @intFromFloat(value), .little)
                else
                    putFloat(&bin, pos_at + corner * 12 + lane * 4, value);
            }
            bin[joints_at + corner * 4] = if (corner & 2 != 0) self.upper_joint else 0;
            bin[weights_at + corner * 4] = self.weight;
        }
        for (0..2) |joint| {
            const down: f32 = if (joint == 0) 0 else if (self.quantized) tall / 2 else tall * 50;
            const middle = side * unit / 2;
            const bind = [16]f32{ unit, 0, 0, 0, 0, unit, 0, 0, 0, 0, unit, 0, -middle, -down, -middle, 1 };
            for (bind, 0..) |value, lane| putFloat(&bin, bind_at + joint * 64 + lane * 4, self.bind_lane orelse value);
        }
        const faces = [36]u16{ 0, 4, 6, 0, 6, 2, 1, 3, 7, 1, 7, 5, 0, 1, 5, 0, 5, 4, 2, 6, 7, 2, 7, 3, 0, 2, 3, 0, 3, 1, 4, 5, 7, 4, 7, 6 };
        for (faces, 0..) |index, at| std.mem.writeInt(u16, bin[index_at + at * 2 ..][0..2], index, .little);
        putFloat(&bin, time_at + 4, 1);
        const turns = [8]f32{ 0, 0, 0, 1, 0, 0, 0.70710677, 0.70710677 };
        for (turns, 0..) |value, lane| putFloat(&bin, turn_at + lane * 4, value);

        const uri = try fixtures.dataUri(allocator, &bin);
        defer allocator.free(uri);
        var skins: std.ArrayList(u8) = .empty;
        defer skins.deinit(allocator);
        var roots: std.ArrayList(u8) = .empty;
        defer roots.deinit(allocator);
        var nodes: std.ArrayList(u8) = .empty;
        defer nodes.deinit(allocator);
        for (1..self.tubes) |tube| {
            try skins.appendSlice(allocator, ",{\"joints\":[2,3],\"inverseBindMatrices\":3}");
            try roots.print(allocator, ",{d}", .{3 + tube});
            try nodes.print(allocator, ",{{\"mesh\":0,\"skin\":{d}}}", .{tube});
        }
        return std.fmt.allocPrint(allocator,
            \\{{"asset":{{"version":"2.0"}},{s}
            \\"buffers":[{{"byteLength":400,"uri":"{s}"}}],
            \\"bufferViews":[{{"buffer":0,"byteLength":96,"byteStride":{d}}},{{"buffer":0,"byteOffset":96,"byteLength":32}},
            \\{{"buffer":0,"byteOffset":128,"byteLength":32}},{{"buffer":0,"byteOffset":160,"byteLength":128}},
            \\{{"buffer":0,"byteOffset":288,"byteLength":72}},{{"buffer":0,"byteOffset":360,"byteLength":8}},{{"buffer":0,"byteOffset":368,"byteLength":32}}],
            \\"accessors":[{{"bufferView":0,"componentType":{d},"count":8,"type":"VEC3"}},{{"bufferView":1,"componentType":5121,"count":8,"type":"VEC4"}},
            \\{{"bufferView":2,"componentType":5121,"normalized":true,"count":8,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":2,"type":"MAT4"}},
            \\{{"bufferView":4,"componentType":5123,"count":36,"type":"SCALAR"}},{{"bufferView":5,"componentType":5126,"count":2,"type":"SCALAR"}},
            \\{{"bufferView":6,"componentType":5126,"count":2,"type":"VEC4"}}],
            \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}},"indices":4{s}}}]}}],
            \\"skins":[{{"joints":[2,3],"inverseBindMatrices":3}}{s}],
            \\"animations":[{{"name":"bend","samplers":[{{"input":5,"output":6}}],"channels":[{{"sampler":0,"target":{{"node":3,"path":"rotation"}}}}]}}],
            \\"scenes":[{{"nodes":[0,1{s}]}}],
            \\"nodes":[{{"name":"Tube","mesh":0,"skin":0,"translation":[7,0,0]}},{{"name":"Armature","children":[2]{s}}},
            \\{{"name":"Low","children":[3]}},{{"name":"High","translation":[0,{d},0]{s}}}{s}]}}
        , .{
            if (self.quantized) "\"extensionsUsed\":[\"KHR_mesh_quantization\"],\"extensionsRequired\":[\"KHR_mesh_quantization\"]," else "",
            uri,
            @as(u8, if (self.quantized) 8 else 12),
            @as(u16, if (self.quantized) 5123 else 5126),
            self.primitive,
            skins.items,
            roots.items,
            self.armature orelse if (self.quantized) "" else ",\"scale\":[0.01,0.01,0.01]",
            if (self.quantized) tall / 2 else tall * 50,
            self.second_joint,
            nodes.items,
        });
    }

    pub fn parse(self: Rig, diag: ?*gltf.Diag) !gltf.Model {
        const bytes = try self.file();
        defer allocator.free(bytes);
        return gltf.parse(allocator, bytes, null, diag);
    }
};

fn putFloat(bin: []u8, at: usize, value: f32) void {
    std.mem.writeInt(u32, bin[at..][0..4], @bitCast(value), .little);
}

/// The box a model's skinned primitives draw in with an `Animator` at `time`
/// of its first clip: the vertex shader's sums, then the primitive's placement.
pub fn posedBounds(model: *const gltf.Model, time: f32) !gltf.Bounds {
    var box = gltf.Bounds.empty;
    for (model.primitives) |*primitive| {
        const joints = try animator.evaluateSkin(allocator, model, &model.animations[0], &model.skins[primitive.skin.?], time);
        defer allocator.free(joints);
        for (primitive.mesh.vertices, primitive.skin_vertices.?) |vertex, influence| {
            const posed = animator.skinPosition(influence, joints, math.vec3(vertex.px, vertex.py, vertex.pz));
            box.include(gltf.placePoint(primitive.transform, .{ posed[0], posed[1], posed[2] }));
        }
    }
    return box;
}

fn expectBox(box: gltf.Bounds, min: [3]f32, max: [3]f32) !void {
    for (0..3) |axis| {
        try testing.expectApproxEqAbs(min[axis], box.min[axis], 1e-3);
        try testing.expectApproxEqAbs(max[axis], box.max[axis], 1e-3);
    }
}

const half = wide / 2;

test "rest pose: a quantized rig measures 4 m, not 16383 units, and stands where its Animator draws it" {
    var model = try (Rig{}).parse(null);
    defer model.deinit();
    const box = model.bounds().?;
    try expectBox(box, .{ -half, 0, -half }, .{ half, tall, half });
    const posed = try posedBounds(&model, 0);
    try expectBox(box, posed.min, posed.max);
    // Bent half over, the pose is what the file says: the upper half lies down.
    const bent = try posedBounds(&model, 1);
    try expectBox(bent, .{ -tall / 2, 0, -half }, .{ half, tall / 2 + half, half });
}

test "rest pose: a centimetre rig under an armature scaled by 0.01 measures metres" {
    var model = try (Rig{ .quantized = false }).parse(null);
    defer model.deinit();
    const box = model.bounds().?;
    try expectBox(box, .{ -half, 0, -half }, .{ half, tall, half });
    const posed = try posedBounds(&model, 0);
    try expectBox(box, posed.min, posed.max);
}

test "rest pose: a rig already in metres keeps its vertices and bind matrices to the bit" {
    var model = try (Rig{ .quantized = false, .armature = "" }).parse(null);
    defer model.deinit();
    try testing.expectEqual(tall * 100, model.bounds().?.max[1]);
    const bind: [4]f32 = model.skins[0].inverse_bind[1][3];
    try testing.expectEqual(-tall * 50, bind[1]);
}

test "rest pose: an import's scale and up axis are applied once, animated or not" {
    var model = try (Rig{}).parse(null);
    defer model.deinit();
    try model.applyImport(.{ .scale = 0.5, .z_up = true });
    // Z up stood upright: the tube's height was its Y, so it now lies along -Z.
    const box = model.bounds().?;
    const posed = try posedBounds(&model, 0);
    try expectBox(box, posed.min, posed.max);
    try testing.expectApproxEqAbs(tall / 2, box.max[2] - box.min[2], 1e-3);
    try testing.expectApproxEqAbs(wide / 2, box.max[1] - box.min[1], 1e-3);
}

test "rest pose: a rig that does not rest at its bind pose still measures metres" {
    var model = try (Rig{ .second_joint = ",\"rotation\":[0,0,0.70710677,0.70710677]" }).parse(null);
    defer model.deinit();
    const box = model.bounds().?;
    for (0..3) |axis| try testing.expect(box.max[axis] - box.min[axis] < 1.5 * tall);
    try testing.expect(box.max[1] - box.min[1] > 1);
}

test "rest pose: a morph target moves as far as it did" {
    // The target is the positions again: at weight 1 every corner is twice as
    // far from the quantized origin, so the rig is twice as tall and wide.
    var model = try (Rig{ .primitive = ",\"targets\":[{\"POSITION\":0}]" }).parse(null);
    defer model.deinit();
    const primitive = &model.primitives[0];
    var box = gltf.Bounds.empty;
    for (primitive.mesh.vertices, primitive.morph.?.targets[0].positions) |vertex, delta| {
        box.include(.{ vertex.px + delta[0], vertex.py + delta[1], vertex.pz + delta[2] });
    }
    try expectBox(box, .{ -half, 0, -half }, .{ 2 * wide - half, 2 * tall, 2 * wide - half });
}

test "rest pose: hostile weights, joints and matrices are refused or left alone, never indexed" {
    // No weight at all: the vertex is joint 0's.
    var weightless = try (Rig{ .weight = 0 }).parse(null);
    defer weightless.deinit();
    try testing.expectApproxEqAbs(tall, weightless.bounds().?.max[1], 1e-3);

    var diag: gltf.Diag = .{};
    try testing.expectError(error.InvalidDocument, (Rig{ .upper_joint = 200 }).parse(&diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "joint 200") != null);

    // A matrix with no inverse, or not of numbers, moves nothing.
    for ([_]f32{ 0, std.math.nan(f32), std.math.inf(f32), 1e38 }) |lane| {
        var model = try (Rig{ .bind_lane = lane }).parse(null);
        defer model.deinit();
        try testing.expectEqual(@as(f32, 16383), model.bounds().?.max[1]);
    }
}

test "rest pose: a mesh two skins share is carried once for each" {
    var model = try (Rig{ .tubes = 3 }).parse(null);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 3), model.primitives.len);
    for (model.primitives) |primitive| {
        var box = gltf.Bounds.empty;
        for (primitive.mesh.vertices) |vertex| box.include(.{ vertex.px, vertex.py, vertex.pz });
        try expectBox(box, .{ -half, 0, -half }, .{ half, tall, half });
    }
}

test "rest pose: a small file that multiplies one mesh by thousands of skins is refused" {
    // 36 vertices and 64 morph targets, worn by 2,000 skins: 4.7 million.
    const targets = comptime blk: {
        var text: []const u8 = ",\"targets\":[{\"POSITION\":0}";
        for (1..64) |_| text = text ++ ",{\"POSITION\":0}";
        break :blk text ++ "]";
    };
    var diag: gltf.Diag = .{};
    try testing.expectError(error.Unsupported, (Rig{ .tubes = 2000, .primitive = targets }).parse(&diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "4194304 vertices") != null);
}

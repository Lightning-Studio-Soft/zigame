//! Fixtures for the stylized rendering tests (docs/RENDERING.md → "Toon
//! shading", "Outlines", "Anime face shading"): a skinned humanoid with vertex
//! colours and a head of its own, a synthetic face-shadow map and a colour
//! grading `.cube`, all built in code so every number a test reads is one it
//! can write down. `zig build fixtures -- <dir>` writes them as sample assets
//! too (`fixtures.samples`).
//!
//! **`humanoidGlb`** — metres, Y up, facing +Z, seven joints, two mesh nodes:
//!
//! ```
//!   Hips      (0, 1.00, 0)          root joint
//!   ├ Spine   (0, 1.20, 0)          the torso's joint
//!   │ ├ Head  (0, 1.60, 0)          the head mesh's joint
//!   │ ├ LeftArm  ( 0.28, 1.50, 0)   the left arm's joint
//!   │ └ RightArm (-0.28, 1.50, 0)   the right arm's joint (the one `Wave` swings)
//!   ├ LeftLeg   ( 0.12, 0.95, 0)
//!   └ RightLeg  (-0.12, 0.95, 0)
//!   Body      node 7: mesh "Body" (torso + four limbs, one primitive), skin 0
//!   Head      node 8: mesh "Head" (one box), skin 0
//! ```
//!
//! Every vertex carries `COLOR_0` (RGBA floats): the RGB is a flat tint per
//! part, the **alpha is the outline width factor** — 1 on the torso, the head
//! and the arms, `leg_outline_alpha` (0.5) on the legs — which is what an
//! `Outline` with `vertex_alpha_width` reads (docs/RENDERING.md → "Outlines").
//! The head's +Z face is UV-mapped over the whole 0..1 square (u left→right, v
//! top→bottom), so a face-shadow map lands on the face.
//!
//! Clips (LINEAR, 1 s): `Idle` holds the rest pose; `Wave` swings `RightArm`
//! from rest to 150° about -Z — out to the side and up, clear of the torso
//! and the head — and back (at 0.25 s it points outward, a little below
//! level; at 0.5 s up and out).
//!
//! **`faceShadowPng`** — the SDF face-shadow map (docs/RENDERING.md → "Anime
//! face shading"): each texel holds, in 0..1, the light angle (as a fraction
//! of 180°) around the head at which it falls into shadow when the light
//! swings from the front toward the head's RIGHT. The synthetic map is a ramp
//! from `face_shadow_left` on the left edge to `face_shadow_right` on the
//! right, with a shallow cheek bump; so with the light 90° to the right, the
//! right half stays lit and the left half falls dark.
//!
//! **`warmCube`** — an Adobe `.cube` 3D LUT that leaves green alone, lifts red
//! by `warm_red_gain` and lowers blue by `warm_blue_gain`: a neutral grey comes
//! out warmer, which is what the LUT grading test measures.
const std = @import("std");
const gltf = @import("gltf.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;

/// glTF component types used here.
const float_type = 5126;
const ubyte_type = 5121;

/// The outline width factor of the legs' vertex colours (the rest are 1).
pub const leg_outline_alpha: f32 = 0.5;

/// The face-shadow ramp's value at the head's left edge (u = 0) and right edge (u = 1).
pub const face_shadow_left: f32 = 0.1;
pub const face_shadow_right: f32 = 0.9;

/// What `warmCube` does to red and blue.
pub const warm_red_gain: f32 = 1.15;
pub const warm_blue_gain: f32 = 0.8;

/// The joints, in skin order.
const Joint = enum(u8) { hips = 0, spine = 1, head = 2, left_arm = 3, right_arm = 4, left_leg = 5, right_leg = 6 };

/// Rest position of every joint (world space; the rest pose is pure translation).
const joint_positions = [_][3]f32{
    .{ 0, 1.0, 0 },
    .{ 0, 1.2, 0 },
    .{ 0, 1.6, 0 },
    .{ 0.28, 1.5, 0 },
    .{ -0.28, 1.5, 0 },
    .{ 0.12, 0.95, 0 },
    .{ -0.12, 0.95, 0 },
};

/// A binary buffer plus one bufferView + accessor per `add` (the shape
/// `anim_fixtures.zig` uses), so a fixture names its data by accessor index.
const Builder = struct {
    allocator: Allocator,
    bin: std.ArrayList(u8) = .empty,
    views: std.ArrayList(u8) = .empty,
    accessors: std.ArrayList(u8) = .empty,
    count: u32 = 0,

    fn deinit(self: *Builder) void {
        self.bin.deinit(self.allocator);
        self.views.deinit(self.allocator);
        self.accessors.deinit(self.allocator);
    }

    fn separator(list: *std.ArrayList(u8), allocator: Allocator) !void {
        if (list.items.len != 0) try list.append(allocator, ',');
    }

    fn floats(self: *Builder, values: []const f32, kind: []const u8, count: usize) !u32 {
        const offset = self.bin.items.len;
        for (values) |value| {
            var word: [4]u8 = undefined;
            std.mem.writeInt(u32, &word, @bitCast(value), .little);
            try self.bin.appendSlice(self.allocator, &word);
        }
        return self.finish(offset, float_type, kind, count, values);
    }

    fn unsignedBytes(self: *Builder, values: []const u8, kind: []const u8, count: usize) !u32 {
        const offset = self.bin.items.len;
        try self.bin.appendSlice(self.allocator, values);
        while (self.bin.items.len % 4 != 0) try self.bin.append(self.allocator, 0);
        return self.finish(offset, ubyte_type, kind, count, null);
    }

    fn finish(self: *Builder, offset: usize, component: u32, kind: []const u8, count: usize, values: ?[]const f32) !u32 {
        const length = self.bin.items.len - offset;
        try separator(&self.views, self.allocator);
        try self.views.print(self.allocator, "{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ offset, length });
        try separator(&self.accessors, self.allocator);
        try self.accessors.print(self.allocator, "{{\"bufferView\":{d},\"componentType\":{d},\"count\":{d},\"type\":\"{s}\"", .{ self.count, component, count, kind });
        if (values) |numbers| {
            if (std.mem.eql(u8, kind, "VEC3") or std.mem.eql(u8, kind, "SCALAR")) {
                const lanes: usize = if (std.mem.eql(u8, kind, "VEC3")) 3 else 1;
                var low: [3]f32 = @splat(std.math.floatMax(f32));
                var high: [3]f32 = @splat(-std.math.floatMax(f32));
                for (0..count) |element| {
                    for (0..lanes) |lane| {
                        low[lane] = @min(low[lane], numbers[element * lanes + lane]);
                        high[lane] = @max(high[lane], numbers[element * lanes + lane]);
                    }
                }
                if (lanes == 3) {
                    try self.accessors.print(self.allocator, ",\"min\":[{d},{d},{d}],\"max\":[{d},{d},{d}]", .{ low[0], low[1], low[2], high[0], high[1], high[2] });
                } else {
                    try self.accessors.print(self.allocator, ",\"min\":[{d}],\"max\":[{d}]", .{ low[0], high[0] });
                }
            }
        }
        try self.accessors.append(self.allocator, '}');
        self.count += 1;
        return self.count - 1;
    }
};

/// The geometry of one mesh being assembled: every attribute in step.
const Geometry = struct {
    allocator: Allocator,
    positions: std.ArrayList(f32) = .empty,
    normals: std.ArrayList(f32) = .empty,
    uvs: std.ArrayList(f32) = .empty,
    colors: std.ArrayList(f32) = .empty,
    joints: std.ArrayList(u8) = .empty,
    weights: std.ArrayList(f32) = .empty,
    indices: std.ArrayList(f32) = .empty,
    vertex_count: u32 = 0,

    fn deinit(self: *Geometry) void {
        self.positions.deinit(self.allocator);
        self.normals.deinit(self.allocator);
        self.uvs.deinit(self.allocator);
        self.colors.deinit(self.allocator);
        self.joints.deinit(self.allocator);
        self.weights.deinit(self.allocator);
        self.indices.deinit(self.allocator);
    }

    /// One axis-aligned box, six faces of four vertices wound counter-clockwise
    /// from outside (`scene/mesh/mesh.zig`'s winding contract), every vertex
    /// bound wholly to `joint` and coloured `color`. `face_uv` maps the +Z
    /// face over the whole 0..1 square; the other faces get planar UVs.
    fn box(self: *Geometry, low: [3]f32, high: [3]f32, joint: Joint, color: [4]f32, face_uv: bool) !void {
        const x0 = low[0];
        const y0 = low[1];
        const z0 = low[2];
        const x1 = high[0];
        const y1 = high[1];
        const z1 = high[2];
        const Face = struct { normal: [3]f32, corners: [4][3]f32 };
        const faces = [6]Face{
            .{ .normal = .{ 0, 0, 1 }, .corners = .{ .{ x0, y0, z1 }, .{ x1, y0, z1 }, .{ x1, y1, z1 }, .{ x0, y1, z1 } } },
            .{ .normal = .{ 0, 0, -1 }, .corners = .{ .{ x1, y0, z0 }, .{ x0, y0, z0 }, .{ x0, y1, z0 }, .{ x1, y1, z0 } } },
            .{ .normal = .{ 1, 0, 0 }, .corners = .{ .{ x1, y0, z1 }, .{ x1, y0, z0 }, .{ x1, y1, z0 }, .{ x1, y1, z1 } } },
            .{ .normal = .{ -1, 0, 0 }, .corners = .{ .{ x0, y0, z0 }, .{ x0, y0, z1 }, .{ x0, y1, z1 }, .{ x0, y1, z0 } } },
            .{ .normal = .{ 0, 1, 0 }, .corners = .{ .{ x0, y1, z1 }, .{ x1, y1, z1 }, .{ x1, y1, z0 }, .{ x0, y1, z0 } } },
            .{ .normal = .{ 0, -1, 0 }, .corners = .{ .{ x1, y0, z1 }, .{ x0, y0, z1 }, .{ x0, y0, z0 }, .{ x1, y0, z0 } } },
        };
        for (faces, 0..) |face, face_index| {
            const base = self.vertex_count;
            for (face.corners) |corner| {
                try self.positions.appendSlice(self.allocator, &corner);
                try self.normals.appendSlice(self.allocator, &face.normal);
                // Planar UVs: the front face over the whole square when asked,
                // every other face by its two in-plane axes.
                var u: f32 = 0.5;
                var v: f32 = 0.5;
                if (face_index == 0 and face_uv) {
                    u = (corner[0] - x0) / @max(x1 - x0, 1e-6);
                    v = 1.0 - (corner[1] - y0) / @max(y1 - y0, 1e-6);
                } else if (face.normal[1] != 0) {
                    u = (corner[0] - x0) / @max(x1 - x0, 1e-6);
                    v = (corner[2] - z0) / @max(z1 - z0, 1e-6);
                } else if (face.normal[0] != 0) {
                    u = (corner[2] - z0) / @max(z1 - z0, 1e-6);
                    v = 1.0 - (corner[1] - y0) / @max(y1 - y0, 1e-6);
                } else {
                    u = (corner[0] - x0) / @max(x1 - x0, 1e-6);
                    v = 1.0 - (corner[1] - y0) / @max(y1 - y0, 1e-6);
                }
                try self.uvs.appendSlice(self.allocator, &.{ u, v });
                try self.colors.appendSlice(self.allocator, &color);
                try self.joints.appendSlice(self.allocator, &.{ @backingInt(joint), 0, 0, 0 });
                try self.weights.appendSlice(self.allocator, &.{ 1, 0, 0, 0 });
                self.vertex_count += 1;
            }
            const first: f32 = @floatFromInt(base);
            try self.indices.appendSlice(self.allocator, &.{ first, first + 1, first + 2, first, first + 2, first + 3 });
        }
    }

    /// Index values as unsigned bytes... they are floats in `indices` for the
    /// builder's sake; glTF wants an integer accessor, so this writes them as
    /// UNSIGNED_SHORT through `Builder.finish`'s raw path.
    fn indexBytes(self: *const Geometry, allocator: Allocator) ![]u8 {
        const out = try allocator.alloc(u8, self.indices.items.len * 2);
        for (self.indices.items, 0..) |value, index| {
            const as_int: u16 = @intFromFloat(value);
            std.mem.writeInt(u16, out[index * 2 ..][0..2], as_int, .little);
        }
        return out;
    }
};

/// An UNSIGNED_SHORT SCALAR accessor over `bytes` (indices).
fn indexAccessor(builder: *Builder, bytes: []const u8, count: usize) !u32 {
    const offset = builder.bin.items.len;
    try builder.bin.appendSlice(builder.allocator, bytes);
    while (builder.bin.items.len % 4 != 0) try builder.bin.append(builder.allocator, 0);
    return builder.finish(offset, 5123, "SCALAR", count, null);
}

/// The body's parts: torso, two legs, two arms.
fn buildBody(geometry: *Geometry) !void {
    // Torso (blue coat), outline width 1.
    try geometry.box(.{ -0.2, 1.0, -0.12 }, .{ 0.2, 1.55, 0.12 }, .spine, .{ 0.2, 0.4, 0.9, 1.0 }, false);
    // Legs (dark trousers), outline width halved by their vertex alpha.
    try geometry.box(.{ 0.05, 0.0, -0.1 }, .{ 0.2, 1.0, 0.1 }, .left_leg, .{ 0.25, 0.25, 0.3, leg_outline_alpha }, false);
    try geometry.box(.{ -0.2, 0.0, -0.1 }, .{ -0.05, 1.0, 0.1 }, .right_leg, .{ 0.25, 0.25, 0.3, leg_outline_alpha }, false);
    // Arms (skin), outline width 1.
    try geometry.box(.{ 0.22, 0.95, -0.08 }, .{ 0.36, 1.5, 0.08 }, .left_arm, .{ 0.9, 0.7, 0.6, 1.0 }, false);
    try geometry.box(.{ -0.36, 0.95, -0.08 }, .{ -0.22, 1.5, 0.08 }, .right_arm, .{ 0.9, 0.7, 0.6, 1.0 }, false);
}

/// The head: one box, its front face UV-mapped for the face-shadow map.
fn buildHead(geometry: *Geometry) !void {
    try geometry.box(.{ -0.16, 1.6, -0.16 }, .{ 0.16, 1.92, 0.16 }, .head, .{ 0.95, 0.8, 0.7, 1.0 }, true);
}

/// The `Wave` peak as a quaternion about Z: 150° about -Z is
/// (0, 0, sin(-75°), cos(-75°)) — the hanging arm swung out past level to
/// point up and outward. (+90° about +Z, the first draft, swung it INTO the
/// torso, whose box it lies inside.)
const wave_half_sin: f32 = -0.96592583;
const wave_half_cos: f32 = 0.25881905;

/// The humanoid as a `.glb` (see the file comment). Caller frees.
pub fn humanoidGlb(allocator: Allocator) ![]u8 {
    var builder = Builder{ .allocator = allocator };
    defer builder.deinit();

    var body = Geometry{ .allocator = allocator };
    defer body.deinit();
    try buildBody(&body);
    var head = Geometry{ .allocator = allocator };
    defer head.deinit();
    try buildHead(&head);

    const body_positions = try builder.floats(body.positions.items, "VEC3", body.vertex_count);
    const body_normals = try builder.floats(body.normals.items, "VEC3", body.vertex_count);
    const body_uvs = try builder.floats(body.uvs.items, "VEC2", body.vertex_count);
    const body_colors = try builder.floats(body.colors.items, "VEC4", body.vertex_count);
    const body_joints = try builder.unsignedBytes(body.joints.items, "VEC4", body.vertex_count);
    const body_weights = try builder.floats(body.weights.items, "VEC4", body.vertex_count);
    const body_index_bytes = try body.indexBytes(allocator);
    defer allocator.free(body_index_bytes);
    const body_indices = try indexAccessor(&builder, body_index_bytes, body.indices.items.len);

    const head_positions = try builder.floats(head.positions.items, "VEC3", head.vertex_count);
    const head_normals = try builder.floats(head.normals.items, "VEC3", head.vertex_count);
    const head_uvs = try builder.floats(head.uvs.items, "VEC2", head.vertex_count);
    const head_colors = try builder.floats(head.colors.items, "VEC4", head.vertex_count);
    const head_joints = try builder.unsignedBytes(head.joints.items, "VEC4", head.vertex_count);
    const head_weights = try builder.floats(head.weights.items, "VEC4", head.vertex_count);
    const head_index_bytes = try head.indexBytes(allocator);
    defer allocator.free(head_index_bytes);
    const head_indices = try indexAccessor(&builder, head_index_bytes, head.indices.items.len);

    // Inverse bind matrices: the rest pose is pure translation, so each is the
    // translation back from the joint's rest position (row-major, translation
    // in the last row — glTF's column-major layout of the same matrix).
    var inverse_bind: [joint_positions.len * 16]f32 = undefined;
    for (joint_positions, 0..) |position, joint| {
        const base = joint * 16;
        @memset(inverse_bind[base .. base + 16], 0);
        inverse_bind[base + 0] = 1;
        inverse_bind[base + 5] = 1;
        inverse_bind[base + 10] = 1;
        inverse_bind[base + 12] = -position[0];
        inverse_bind[base + 13] = -position[1];
        inverse_bind[base + 14] = -position[2];
        inverse_bind[base + 15] = 1;
    }
    const inverse_bind_accessor = try builder.floats(&inverse_bind, "MAT4", joint_positions.len);

    const second = try builder.floats(&.{ 0, 1 }, "SCALAR", 2);
    const wave_times = try builder.floats(&.{ 0, 0.5, 1 }, "SCALAR", 3);
    const arm_still = try builder.floats(&.{ 0, 0, 0, 1, 0, 0, 0, 1 }, "VEC4", 2);
    // Rest → 150° about -Z (out and up) → rest.
    const arm_wave = try builder.floats(&.{ 0, 0, 0, 1, 0, 0, wave_half_sin, wave_half_cos, 0, 0, 0, 1 }, "VEC4", 3);

    const uri_bytes = builder.bin.items;
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame toon_fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{s}],
        \\"accessors":[{s}],
        \\"materials":[
        \\  {{"name":"Body","pbrMetallicRoughness":{{"baseColorFactor":[0.85,0.85,0.85,1],"metallicFactor":0,"roughnessFactor":0.7}}}},
        \\  {{"name":"Skin","pbrMetallicRoughness":{{"baseColorFactor":[0.95,0.8,0.7,1],"metallicFactor":0,"roughnessFactor":0.6}}}}
        \\],
        \\"meshes":[
        \\  {{"name":"Body","primitives":[{{"attributes":{{"POSITION":{d},"NORMAL":{d},"TEXCOORD_0":{d},"COLOR_0":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"indices":{d},"material":0}}]}},
        \\  {{"name":"Head","primitives":[{{"attributes":{{"POSITION":{d},"NORMAL":{d},"TEXCOORD_0":{d},"COLOR_0":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"indices":{d},"material":1}}]}}
        \\],
        \\"skins":[{{"joints":[0,1,2,3,4,5,6],"inverseBindMatrices":{d},"skeleton":0}}],
        \\"animations":[
        \\  {{"name":"Idle","samplers":[{{"input":{d},"output":{d},"interpolation":"LINEAR"}}],
        \\   "channels":[{{"sampler":0,"target":{{"node":4,"path":"rotation"}}}}]}},
        \\  {{"name":"Wave","samplers":[{{"input":{d},"output":{d},"interpolation":"LINEAR"}}],
        \\   "channels":[{{"sampler":0,"target":{{"node":4,"path":"rotation"}}}}]}}
        \\],
        \\"nodes":[
        \\  {{"name":"Hips","translation":[0,1,0],"children":[1,5,6]}},
        \\  {{"name":"Spine","translation":[0,0.2,0],"children":[2,3,4]}},
        \\  {{"name":"Head","translation":[0,0.4,0]}},
        \\  {{"name":"LeftArm","translation":[0.28,0.3,0]}},
        \\  {{"name":"RightArm","translation":[-0.28,0.3,0]}},
        \\  {{"name":"LeftLeg","translation":[0.12,-0.05,0]}},
        \\  {{"name":"RightLeg","translation":[-0.12,-0.05,0]}},
        \\  {{"name":"Body","mesh":0,"skin":0}},
        \\  {{"name":"Face","mesh":1,"skin":0}}
        \\],
        \\"scenes":[{{"nodes":[0,7,8]}}],"scene":0}}
    , .{
        uri_bytes.len,  builder.views.items, builder.accessors.items,
        body_positions, body_normals,        body_uvs,
        body_colors,    body_joints,         body_weights,
        body_indices,   head_positions,      head_normals,
        head_uvs,       head_colors,         head_joints,
        head_weights,   head_indices,        inverse_bind_accessor,
        second,         arm_still,           wave_times,
        arm_wave,
    });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, uri_bytes);
}

/// The node name of the head mesh in `humanoidGlb` (`assets/humanoid.glb#Face`).
pub const head_node = "Face";
/// The node name of the body mesh in `humanoidGlb` (`assets/humanoid.glb#Body`).
pub const body_node = "Body";

/// The face-shadow value at texel `(u, v)` (0..1 each): what `faceShadowPng`
/// writes, on the CPU, so a test can predict a texel.
pub fn faceShadowAt(u: f32, v: f32) f32 {
    const ramp = face_shadow_left + (face_shadow_right - face_shadow_left) * u;
    // A shallow cheek bump: the middle rows go to shadow a little later.
    const cheek = 0.05 * @sin(v * std.math.pi);
    return std.math.clamp(ramp + cheek, 0.0, 1.0);
}

/// The synthetic SDF face-shadow map, `size` × `size` grey PNG. Caller frees.
pub fn faceShadowPng(allocator: Allocator, size: u32) ![]u8 {
    const rgba = try allocator.alloc(u8, @as(usize, size) * size * 4);
    defer allocator.free(rgba);
    for (0..size) |row| {
        for (0..size) |column| {
            const u = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(size));
            const v = (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(size));
            const value: u8 = @intFromFloat(@round(faceShadowAt(u, v) * 255.0));
            const index = (row * size + column) * 4;
            rgba[index] = value;
            rgba[index + 1] = value;
            rgba[index + 2] = value;
            rgba[index + 3] = 255;
        }
    }
    return png.encodeRgba(allocator, size, size, rgba);
}

/// A toon ramp: two hard bands (a dark blue shadow, a warm lit tone) with a
/// thin mid tone, `width` × 1 PNG. Caller frees.
pub fn rampPng(allocator: Allocator, width: u32) ![]u8 {
    const rgba = try allocator.alloc(u8, @as(usize, width) * 4);
    defer allocator.free(rgba);
    for (0..width) |column| {
        const x = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(width));
        // The lit tone is warm enough to read through the tone curve: red
        // 85/255 above blue (255,240,220 came out 14 luma apart at 0.25 grey).
        const tone: [3]u8 = if (x < 0.45) .{ 60, 70, 140 } else if (x < 0.55) .{ 150, 140, 170 } else .{ 255, 225, 170 };
        rgba[column * 4] = tone[0];
        rgba[column * 4 + 1] = tone[1];
        rgba[column * 4 + 2] = tone[2];
        rgba[column * 4 + 3] = 255;
    }
    return png.encodeRgba(allocator, width, 1, rgba);
}

/// What `warmCube` maps an input colour to (the LUT's function, on the CPU).
pub fn warmAt(rgb: [3]f32) [3]f32 {
    return .{
        std.math.clamp(rgb[0] * warm_red_gain, 0.0, 1.0),
        rgb[1],
        std.math.clamp(rgb[2] * warm_blue_gain, 0.0, 1.0),
    };
}

/// A `.cube` 3D LUT of `size` steps per axis applying `warmAt`. Caller frees.
pub fn warmCube(allocator: Allocator, size: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "TITLE \"zigame warm\"\nLUT_3D_SIZE {d}\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n", .{size});
    // Red varies fastest, then green, then blue — the format's order.
    for (0..size) |blue| {
        for (0..size) |green| {
            for (0..size) |red| {
                const step = @as(f32, @floatFromInt(size - 1));
                const mapped = warmAt(.{ @as(f32, @floatFromInt(red)) / step, @as(f32, @floatFromInt(green)) / step, @as(f32, @floatFromInt(blue)) / step });
                try out.print(allocator, "{d:.6} {d:.6} {d:.6}\n", .{ mapped[0], mapped[1], mapped[2] });
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// A custom WGSL material for the tests (docs/RENDERING.md → "Custom
/// materials"): world-space stripes, unlit, so a rendered pixel is predictable.
pub const stripes_wgsl =
    \\// Stripes along world X, one metre apart: a test material.
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    let band = fract(in.world_position.x);
    \\    // 0.03: ACES lifts a 0.1 dark to 99/255 on the LDR path.
    \\    let stripe = select(vec3<f32>(0.03, 0.03, 0.03), vec3<f32>(1.0, 0.85, 0.05), band < 0.5);
    \\    return vec4<f32>(stripe, 1.0);
    \\}
;

/// A custom WGSL material that will not compile (an undefined function).
pub const broken_wgsl =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    return vec4<f32>(no_such_function(in.uv), 1.0);
    \\}
;

test {
    _ = @import("toon_fixtures_tests.zig");
}

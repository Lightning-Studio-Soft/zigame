//! Animated glTF fixtures built in code (docs/RENDERING.md → "Animation"):
//! small models whose every joint position, keyframe and blend result is a
//! number a test can write down. `zig build fixtures -- <dir>` writes them as
//! sample assets too (`fixtures.samples`).
//!
//! **`walkerGlb`** — a one-legged rig, metres, Y up, facing +Z:
//!
//! ```
//!   Hips       (0, 1, 0)        root joint, the root-motion bone
//!   └ LeftUpper (0.1, 0.9, 0)   hip joint of the leg
//!     └ LeftLower (0.1, 0.45, 0)  knee
//!       └ LeftFoot  (0.1, 0, 0)     ankle, on the ground at rest
//!   Body       the skinned mesh: two primitives sharing the one skin — a
//!              triangle on the hips (material "Torso") and one on the foot
//!              (material "Boot")
//! ```
//!
//! Clips (LINEAR):
//!
//! | clip | length | Hips translation | LeftUpper rotation |
//! | --- | --- | --- | --- |
//! | `Idle` | 1 s | (0, 1, 0) throughout | identity |
//! | `Walk` | 1 s | (0, 1, 0) → (0, 1, 2) | identity → 90° about +X |
//! | `Run` | 0.5 s | (0, 1, 0) → (0, 1, 2) | 45° about +X throughout |
//!
//! So `Walk` carries its root 2 m forward per cycle (2 m/s) and `Run` 2 m per
//! half-second cycle (4 m/s): what root motion, a cross-fade and a blend tree
//! are measured against.
const std = @import("std");
const gltf = @import("gltf.zig");

const Allocator = std.mem.Allocator;

/// glTF component types used here.
const float_type = 5126;
const ubyte_type = 5121;
const ushort_type = 5123;

/// A binary buffer plus one bufferView + accessor per `add`, so a fixture
/// names its data by accessor index and never computes an offset by hand.
pub const Builder = struct {
    allocator: Allocator,
    bin: std.ArrayList(u8) = .empty,
    views: std.ArrayList(u8) = .empty,
    accessors: std.ArrayList(u8) = .empty,
    count: u32 = 0,

    pub fn deinit(self: *Builder) void {
        self.bin.deinit(self.allocator);
        self.views.deinit(self.allocator);
        self.accessors.deinit(self.allocator);
    }

    fn separator(list: *std.ArrayList(u8), allocator: Allocator) !void {
        if (list.items.len != 0) try list.append(allocator, ',');
    }

    /// Append `values` as floats; returns the accessor index.
    pub fn floats(self: *Builder, values: []const f32, kind: []const u8, count: usize) !u32 {
        const offset = self.bin.items.len;
        for (values) |value| {
            var word: [4]u8 = undefined;
            std.mem.writeInt(u32, &word, @bitCast(value), .little);
            try self.bin.appendSlice(self.allocator, &word);
        }
        return self.finish(offset, float_type, kind, count, values);
    }

    /// Append `values` as unsigned bytes (JOINTS_0); returns the accessor index.
    pub fn unsignedBytes(self: *Builder, values: []const u8, kind: []const u8, count: usize) !u32 {
        const offset = self.bin.items.len;
        try self.bin.appendSlice(self.allocator, values);
        while (self.bin.items.len % 4 != 0) try self.bin.append(self.allocator, 0);
        return self.finish(offset, ubyte_type, kind, count, null);
    }

    /// The same as unsigned shorts, for more bones than a byte counts.
    pub fn unsignedShorts(self: *Builder, values: []const u16, kind: []const u8, count: usize) !u32 {
        const offset = self.bin.items.len;
        for (values) |value| try self.bin.appendSlice(self.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, value)));
        while (self.bin.items.len % 4 != 0) try self.bin.append(self.allocator, 0);
        return self.finish(offset, ushort_type, kind, count, null);
    }

    fn finish(self: *Builder, offset: usize, component: u32, kind: []const u8, count: usize, values: ?[]const f32) !u32 {
        const length = self.bin.items.len - offset;
        try separator(&self.views, self.allocator);
        try self.views.print(self.allocator, "{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ offset, length });
        try separator(&self.accessors, self.allocator);
        try self.accessors.print(self.allocator, "{{\"bufferView\":{d},\"componentType\":{d},\"count\":{d},\"type\":\"{s}\"", .{ self.count, component, count, kind });
        // POSITION accessors carry min/max (the spec requires it; SCALAR
        // keyframe inputs get them too, which is harmless).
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

/// sin/cos of 22.5° and 45° (half-angles of 45° and 90° rotations).
const sin_22_5: f32 = 0.38268343;
const cos_22_5: f32 = 0.92387953;
const sin_45: f32 = 0.70710678;

/// The walker rig as a `.glb` (see the file comment). Caller frees.
pub fn walkerGlb(allocator: Allocator) ![]u8 {
    return walkerGlbWith(allocator, 0);
}

/// The walker with `extra` more joints in its skin: children of `Hips` at
/// its origin (`Extra0`, `Extra1`, …) that weigh no vertex — a skin as big
/// as a character's whose hair has bones (CharLab's: 44 body joints and 112
/// in the hair). Caller frees.
pub fn walkerGlbWith(allocator: Allocator, extra: usize) ![]u8 {
    var builder = Builder{ .allocator = allocator };
    defer builder.deinit();

    // Torso triangle around the hips, foot triangle at the ankle — both in
    // the XY plane facing +Z, wound counter-clockwise from the front.
    const torso_positions = try builder.floats(&.{ -0.2, 0.8, 0, 0.2, 0.8, 0, 0, 1.2, 0 }, "VEC3", 3);
    const torso_normals = try builder.floats(&.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 }, "VEC3", 3);
    const torso_joints = try builder.unsignedBytes(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, "VEC4", 3);
    const torso_weights = try builder.floats(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, "VEC4", 3);
    const boot_positions = try builder.floats(&.{ 0, 0, 0, 0.2, 0, 0, 0.1, 0.2, 0 }, "VEC3", 3);
    const boot_normals = try builder.floats(&.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 }, "VEC3", 3);
    const boot_joints = try builder.unsignedBytes(&.{ 3, 0, 0, 0, 3, 0, 0, 0, 3, 0, 0, 0 }, "VEC4", 3);
    const boot_weights = try builder.floats(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, "VEC4", 3);
    // Inverse bind matrices: the rest pose is pure translation, so each is the
    // translation back from the joint's rest position (row-major, translation
    // in the last row — glTF's column-major layout of the same matrix).
    var inverse_bind_floats: std.ArrayList(f32) = .empty;
    defer inverse_bind_floats.deinit(allocator);
    try inverse_bind_floats.appendSlice(allocator, &.{
        1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0,    -1,    0, 1,
        1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -0.1, -0.9,  0, 1,
        1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -0.1, -0.45, 0, 1,
        1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -0.1, 0,     0, 1,
    });
    // An extra joint rests at the hips' origin (0, 1, 0): its inverse bind
    // is the translation back from there.
    for (0..extra) |_| try inverse_bind_floats.appendSlice(allocator, &.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -1, 0, 1 });
    const inverse_bind = try builder.floats(inverse_bind_floats.items, "MAT4", 4 + extra);
    // The extra joints: in the skin after the four, as nodes after `Body` (4).
    var extra_joints: std.Io.Writer.Allocating = .init(allocator);
    defer extra_joints.deinit();
    var extra_nodes: std.Io.Writer.Allocating = .init(allocator);
    defer extra_nodes.deinit();
    for (0..extra) |index| {
        try extra_joints.writer.print(",{d}", .{5 + index});
        try extra_nodes.writer.print(",\n  {{\"name\":\"Extra{d}\"}}", .{index});
    }
    const second = try builder.floats(&.{ 0, 1 }, "SCALAR", 2);
    const half_second = try builder.floats(&.{ 0, 0.5 }, "SCALAR", 2);
    const hips_still = try builder.floats(&.{ 0, 1, 0, 0, 1, 0 }, "VEC3", 2);
    const hips_forward = try builder.floats(&.{ 0, 1, 0, 0, 1, 2 }, "VEC3", 2);
    const leg_still = try builder.floats(&.{ 0, 0, 0, 1, 0, 0, 0, 1 }, "VEC4", 2);
    const leg_swing = try builder.floats(&.{ 0, 0, 0, 1, sin_45, 0, 0, sin_45 }, "VEC4", 2);
    const leg_raised = try builder.floats(&.{ sin_22_5, 0, 0, cos_22_5, sin_22_5, 0, 0, cos_22_5 }, "VEC4", 2);

    const uri_bytes = builder.bin.items;
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame anim_fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{s}],
        \\"accessors":[{s}],
        \\"materials":[
        \\  {{"name":"Torso","pbrMetallicRoughness":{{"baseColorFactor":[0.9,0.3,0.2,1]}}}},
        \\  {{"name":"Boot","pbrMetallicRoughness":{{"baseColorFactor":[0.2,0.4,0.9,1]}}}}
        \\],
        \\"meshes":[{{"name":"Body","primitives":[
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"material":0}},
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"material":1}}
        \\]}}],
        \\"skins":[{{"joints":[0,1,2,3{s}],"inverseBindMatrices":{d},"skeleton":0}}],
        \\"animations":[
        \\  {{"name":"Idle","samplers":[
        \\    {{"input":{d},"output":{d},"interpolation":"LINEAR"}},
        \\    {{"input":{d},"output":{d},"interpolation":"LINEAR"}}],
        \\   "channels":[{{"sampler":0,"target":{{"node":0,"path":"translation"}}}},{{"sampler":1,"target":{{"node":1,"path":"rotation"}}}}]}},
        \\  {{"name":"Walk","samplers":[
        \\    {{"input":{d},"output":{d},"interpolation":"LINEAR"}},
        \\    {{"input":{d},"output":{d},"interpolation":"LINEAR"}}],
        \\   "channels":[{{"sampler":0,"target":{{"node":0,"path":"translation"}}}},{{"sampler":1,"target":{{"node":1,"path":"rotation"}}}}]}},
        \\  {{"name":"Run","samplers":[
        \\    {{"input":{d},"output":{d},"interpolation":"LINEAR"}},
        \\    {{"input":{d},"output":{d},"interpolation":"LINEAR"}}],
        \\   "channels":[{{"sampler":0,"target":{{"node":0,"path":"translation"}}}},{{"sampler":1,"target":{{"node":1,"path":"rotation"}}}}]}}
        \\],
        \\"nodes":[
        \\  {{"name":"Hips","translation":[0,1,0],"children":[1{s}]}},
        \\  {{"name":"LeftUpper","translation":[0.1,-0.1,0],"children":[2]}},
        \\  {{"name":"LeftLower","translation":[0,-0.45,0],"children":[3]}},
        \\  {{"name":"LeftFoot","translation":[0,-0.45,0]}},
        \\  {{"name":"Body","mesh":0,"skin":0}}{s}
        \\],
        \\"scenes":[{{"nodes":[0,4]}}],"scene":0}}
    , .{
        uri_bytes.len,   builder.views.items,    builder.accessors.items,
        torso_positions, torso_normals,          torso_joints,
        torso_weights,   boot_positions,         boot_normals,
        boot_joints,     boot_weights,           extra_joints.written(),
        inverse_bind,    second,                 hips_still,
        second,          leg_still,              second,
        hips_forward,    second,                 leg_swing,
        half_second,     hips_forward,           half_second,
        leg_raised,      extra_joints.written(), extra_nodes.written(),
    });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, uri_bytes);
}

/// **`morphGlb`** — a 1 m quad standing on the origin in the XY plane (facing
/// +Z), with two morph targets on its top edge: `Grow` lifts it 0.5 m, `Lean`
/// pushes it 0.3 m along +X. The mesh's default weights are 0 and 0; the clip
/// `Grow` animates the weights from (0, 0) to (1, 0) over one second (a
/// SCALAR sampler output, one float per target per key, as glTF writes
/// them). Caller frees.
pub fn morphGlb(allocator: Allocator) ![]u8 {
    return morphGlbPlaced(allocator,
        \\"nodes":[{"name":"Quad","mesh":0}],
        \\"scenes":[{"nodes":[0]}],"scene":0
    );
}

/// **`morphPairGlb`** — `morphGlb`'s quad placed twice: nodes `Left` (1 m to
/// the left) and `Right` (1 m to the right) share its morphed mesh, so a
/// `mesh: "morph_pair.glb#Left"` entity draws one of two morphed primitives
/// (a character split into one entity per part). Caller frees.
pub fn morphPairGlb(allocator: Allocator) ![]u8 {
    return morphGlbPlaced(allocator,
        \\"nodes":[{"name":"Left","mesh":0,"translation":[-1,0,0]},{"name":"Right","mesh":0,"translation":[1,0,0]}],
        \\"scenes":[{"nodes":[0,1]}],"scene":0
    );
}

/// `morphGlb`'s document with `nodes_and_scenes` (the `"nodes"` and
/// `"scenes"` members, ending without a comma) in place of its one node.
fn morphGlbPlaced(allocator: Allocator, nodes_and_scenes: []const u8) ![]u8 {
    var builder = Builder{ .allocator = allocator };
    defer builder.deinit();
    const positions = try builder.floats(&.{ -0.5, 0, 0, 0.5, 0, 0, -0.5, 1, 0, 0.5, 1, 0 }, "VEC3", 4);
    const normals = try builder.floats(&.{ 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1 }, "VEC3", 4);
    const indices = try builder.unsignedBytes(&.{ 0, 1, 2, 2, 1, 3 }, "SCALAR", 6);
    const grow = try builder.floats(&.{ 0, 0, 0, 0, 0, 0, 0, 0.5, 0, 0, 0.5, 0 }, "VEC3", 4);
    const lean = try builder.floats(&.{ 0, 0, 0, 0, 0, 0, 0.3, 0, 0, 0.3, 0, 0 }, "VEC3", 4);
    const times = try builder.floats(&.{ 0, 1 }, "SCALAR", 2);
    const weights = try builder.floats(&.{ 0, 0, 1, 0 }, "SCALAR", 4);

    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame anim_fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{s}],
        \\"accessors":[{s}],
        \\"materials":[{{"name":"Paper","pbrMetallicRoughness":{{"baseColorFactor":[0.95,0.9,0.2,1]}}}}],
        \\"meshes":[{{"name":"Quad","weights":[0,0],"extras":{{"targetNames":["Grow","Lean"]}},"primitives":[
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d}}},"indices":{d},"material":0,
        \\   "targets":[{{"POSITION":{d}}},{{"POSITION":{d}}}]}}
        \\]}}],
        \\"animations":[{{"name":"Grow","samplers":[{{"input":{d},"output":{d},"interpolation":"LINEAR"}}],
        \\  "channels":[{{"sampler":0,"target":{{"node":0,"path":"weights"}}}}]}}],
        \\{s}}}
    , .{ builder.bin.items.len, builder.views.items, builder.accessors.items, positions, normals, indices, grow, lean, times, weights, nodes_and_scenes });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, builder.bin.items);
}

/// **`paintedMorphGlb`** — a closed box standing on the origin, 1 m wide and
/// tall and half as deep, its left corners painted red and its right ones blue
/// (`COLOR_0`), with one morph target: `Grow` lifts its top 0.5 m. A blend shape
/// moves its vertices and leaves the paint alone. Caller frees.
pub fn paintedMorphGlb(allocator: Allocator) ![]u8 {
    var builder = Builder{ .allocator = allocator };
    defer builder.deinit();
    const slant = 0.57735026;
    const positions = try builder.floats(&.{
        -0.5, 0, -0.25, 0.5, 0, -0.25, -0.5, 1, -0.25, 0.5, 1, -0.25,
        -0.5, 0, 0.25,  0.5, 0, 0.25,  -0.5, 1, 0.25,  0.5, 1, 0.25,
    }, "VEC3", 8);
    const normals = try builder.floats(&.{
        -slant, -slant, -slant, slant, -slant, -slant, -slant, slant, -slant, slant, slant, -slant,
        -slant, -slant, slant,  slant, -slant, slant,  -slant, slant, slant,  slant, slant, slant,
    }, "VEC3", 8);
    const colors = try builder.floats(&.{
        1, 0, 0, 1, 0, 0, 1, 1, 1, 0, 0, 1, 0, 0, 1, 1,
        1, 0, 0, 1, 0, 0, 1, 1, 1, 0, 0, 1, 0, 0, 1, 1,
    }, "VEC4", 8);
    const indices = try builder.unsignedBytes(&.{
        4, 5, 7, 4, 7, 6, 1, 0, 2, 1, 2, 3, 5, 1, 3, 5, 3, 7,
        0, 4, 6, 0, 6, 2, 6, 7, 3, 6, 3, 2, 0, 1, 5, 0, 5, 4,
    }, "SCALAR", 36);
    const grow = try builder.floats(&.{
        0, 0, 0, 0, 0, 0, 0, 0.5, 0, 0, 0.5, 0,
        0, 0, 0, 0, 0, 0, 0, 0.5, 0, 0, 0.5, 0,
    }, "VEC3", 8);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame anim_fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{s}],
        \\"accessors":[{s}],
        \\"meshes":[{{"name":"Box","weights":[0],"extras":{{"targetNames":["Grow"]}},"primitives":[
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d},"COLOR_0":{d}}},"indices":{d},"targets":[{{"POSITION":{d}}}]}}
        \\]}}],
        \\"nodes":[{{"name":"Box","mesh":0}}],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ builder.bin.items.len, builder.views.items, builder.accessors.items, positions, normals, colors, indices, grow });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, builder.bin.items);
}

/// **`manyMorphGlb`** — the same quad with `count` morph targets, target `i`
/// lifting the top edge by `0.1 * (i + 1)` metres and named `Lift<i + 1>`
/// (`extras.targetNames`): what an anime face with dozens of blend shapes
/// looks like to the loader ("more morph targets than 8").
/// `count` up to 99. Caller frees.
pub fn manyMorphGlb(allocator: Allocator, count: usize) ![]u8 {
    var builder = Builder{ .allocator = allocator };
    defer builder.deinit();
    const positions = try builder.floats(&.{ -0.5, 0, 0, 0.5, 0, 0, -0.5, 1, 0, 0.5, 1, 0 }, "VEC3", 4);
    const normals = try builder.floats(&.{ 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1 }, "VEC3", 4);
    const indices = try builder.unsignedBytes(&.{ 0, 1, 2, 2, 1, 3 }, "SCALAR", 6);
    var targets: std.Io.Writer.Allocating = .init(allocator);
    defer targets.deinit();
    var default_weights: std.Io.Writer.Allocating = .init(allocator);
    defer default_weights.deinit();
    var names: std.Io.Writer.Allocating = .init(allocator);
    defer names.deinit();
    for (0..count) |index| {
        const lift: f32 = 0.1 * @as(f32, @floatFromInt(index + 1));
        const accessor = try builder.floats(&.{ 0, 0, 0, 0, 0, 0, 0, lift, 0, 0, lift, 0 }, "VEC3", 4);
        try targets.writer.print("{s}{{\"POSITION\":{d}}}", .{ if (index == 0) "" else ",", accessor });
        try default_weights.writer.print("{s}0", .{if (index == 0) "" else ","});
        try names.writer.print("{s}\"Lift{d}\"", .{ if (index == 0) "" else ",", index + 1 });
    }
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame anim_fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{s}],
        \\"accessors":[{s}],
        \\"meshes":[{{"name":"Quad","weights":[{s}],"extras":{{"targetNames":[{s}]}},"primitives":[
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d}}},"indices":{d},"targets":[{s}]}}
        \\]}}],
        \\"nodes":[{{"name":"Quad","mesh":0}}],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ builder.bin.items.len, builder.views.items, builder.accessors.items, default_weights.written(), names.written(), positions, normals, indices, targets.written() });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, builder.bin.items);
}

test {
    _ = @import("anim_fixtures_tests.zig");
}

//! **The climber and its cliff**, built in code for limb IK's tests and its
//! climbing gate (docs/RENDERING.md → "Animation" → "Limb IK").
//!
//! The climber is a jointed mannequin, metres, Y up, facing +Z, every joint
//! unturned at rest (a T-pose: arms out along ±X, palms down), so each joint's
//! inverse bind is the way back from where it stands:
//!
//! ```
//!   Hips        (0, 1, 0)             root joint
//!   ├ Spine       (0, 1.12, 0)
//!   │ └ Chest       (0, 1.3, 0)
//!   │   ├ Neck        (0, 1.5, 0)
//!   │   │ └ Head        (0, 1.58, 0)
//!   │   │   ├ LeftEye     (0.035, 1.65, 0.09)
//!   │   │   └ RightEye    (-0.035, 1.65, 0.09)
//!   │   └ LeftUpperArm (0.18, 1.45, 0)  (Right… at -x)
//!   │     └ LeftForearm  (0.46, 1.45, 0)
//!   │       └ LeftHand     (0.72, 1.45, 0)   the palm faces -Y; its centre is
//!   │         ├ LeftIndex1..3, LeftIndexTip   (0.045, -0.015, 0) from the wrist
//!   │         ├ LeftMiddle…, LeftRing…, LeftPinky…   along +x
//!   │         └ LeftThumb1..3, LeftThumbTip   along +z
//!   └ LeftThigh   (0.1, 0.95, 0)
//!     └ LeftShin    (0.1, 0.5, 0)
//!       └ LeftFoot    (0.1, 0.08, 0)   the sole faces -Y; its centre is
//!                                       (0, -0.08, 0.05) from the ankle
//! ```
//!
//! Each bone is a box skinned to its joint alone. Clips (two keys, held):
//! `Idle` stands, arms down; `Hang` holds the arms up and the knees bent.
//!
//! The cliff is a rock face 2 m wide and 2.6 m high whose front leans out
//! into an overhang near the top, uneven all over, with nine holds of
//! different tilts and a ledge on top 2 m deep (`cliffGlb`, no skin: a mesh
//! collider's file).
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const Allocator = std.mem.Allocator;

/// One node of the climber.
pub const Spec = struct {
    name: []const u8,
    parent: ?u32,
    /// Its offset from the parent at rest (the parent is unturned).
    at: [3]f32,
    /// A finger's tip: a node with no box and no place in the skin.
    tip: bool = false,
    /// The box drawn on it: centre and half sizes, from the joint at rest.
    box_centre: [3]f32 = .{ 0, 0, 0 },
    box_half: [3]f32 = .{ 0, 0, 0 },
    material: u8 = 0,
};

const Finger = struct { name: []const u8, root: [3]f32, lengths: [3]f32, along_z: bool = false };
const fingers = [_]Finger{
    .{ .name = "Index", .root = .{ 0.09, 0, 0.03 }, .lengths = .{ 0.04, 0.03, 0.025 } },
    .{ .name = "Middle", .root = .{ 0.095, 0, 0.01 }, .lengths = .{ 0.045, 0.032, 0.026 } },
    .{ .name = "Ring", .root = .{ 0.09, 0, -0.01 }, .lengths = .{ 0.04, 0.03, 0.024 } },
    .{ .name = "Pinky", .root = .{ 0.08, 0, -0.03 }, .lengths = .{ 0.032, 0.024, 0.02 } },
    .{ .name = "Thumb", .root = .{ 0.025, -0.005, 0.045 }, .lengths = .{ 0.035, 0.028, 0.022 }, .along_z = true },
};

/// Materials: 0 body, 1 hands, 2 feet, 3 head, 4 eyes.
const material_count = 5;

/// Every node, joints first (a joint's index in the skin is its node index),
/// then the finger tips, then the mesh (`body_node`).
pub const nodes = buildNodes();
/// Joints in the skin: every node before the tips.
pub const joint_count: u32 = 7 + 2 * (3 + fingers.len * 3 + 3);
/// The mesh node.
pub const body_node: u32 = nodes.len;

fn side(comptime mirror: f32, comptime name: []const u8) []const u8 {
    return (if (mirror > 0) "Left" else "Right") ++ name;
}

fn buildNodes() [joint_count + 2 * fingers.len]Spec {
    @setEvalBranchQuota(20000);
    var list: [joint_count + 2 * fingers.len]Spec = undefined;
    var count: u32 = 0;
    const add = struct {
        fn one(out: *[joint_count + 2 * fingers.len]Spec, at: *u32, spec: Spec) u32 {
            out[at.*] = spec;
            at.* += 1;
            return at.* - 1;
        }
    }.one;
    const hips = add(&list, &count, .{ .name = "Hips", .parent = null, .at = .{ 0, 1, 0 }, .box_half = .{ 0.14, 0.07, 0.09 } });
    const spine = add(&list, &count, .{ .name = "Spine", .parent = hips, .at = .{ 0, 0.12, 0 }, .box_centre = .{ 0, 0.09, 0 }, .box_half = .{ 0.13, 0.09, 0.08 } });
    const chest = add(&list, &count, .{ .name = "Chest", .parent = spine, .at = .{ 0, 0.18, 0 }, .box_centre = .{ 0, 0.1, 0 }, .box_half = .{ 0.16, 0.1, 0.09 } });
    const neck = add(&list, &count, .{ .name = "Neck", .parent = chest, .at = .{ 0, 0.2, 0 }, .box_centre = .{ 0, 0.04, 0 }, .box_half = .{ 0.04, 0.04, 0.04 } });
    const head = add(&list, &count, .{ .name = "Head", .parent = neck, .at = .{ 0, 0.08, 0 }, .box_centre = .{ 0, 0.08, 0.01 }, .box_half = .{ 0.08, 0.1, 0.085 }, .material = 3 });
    _ = add(&list, &count, .{ .name = "LeftEye", .parent = head, .at = .{ 0.035, 0.07, 0.09 }, .box_centre = .{ 0, 0, 0.008 }, .box_half = .{ 0.015, 0.012, 0.01 }, .material = 4 });
    _ = add(&list, &count, .{ .name = "RightEye", .parent = head, .at = .{ -0.035, 0.07, 0.09 }, .box_centre = .{ 0, 0, 0.008 }, .box_half = .{ 0.015, 0.012, 0.01 }, .material = 4 });
    var finger_last: [2][fingers.len]u32 = undefined;
    for ([_]f32{ 1, -1 }, 0..) |mirror, side_index| {
        const upper = add(&list, &count, .{ .name = side(mirror, "UpperArm"), .parent = chest, .at = .{ 0.18 * mirror, 0.15, 0 }, .box_centre = .{ 0.14 * mirror, 0, 0 }, .box_half = .{ 0.14, 0.04, 0.04 } });
        const fore = add(&list, &count, .{ .name = side(mirror, "Forearm"), .parent = upper, .at = .{ 0.28 * mirror, 0, 0 }, .box_centre = .{ 0.13 * mirror, 0, 0 }, .box_half = .{ 0.13, 0.035, 0.035 } });
        const hand = add(&list, &count, .{ .name = side(mirror, "Hand"), .parent = fore, .at = .{ 0.26 * mirror, 0, 0 }, .box_centre = .{ 0.045 * mirror, 0, 0 }, .box_half = .{ 0.045, 0.015, 0.045 }, .material = 1 });
        for (fingers, 0..) |finger, finger_index| {
            var parent = hand;
            var offset = finger.root;
            offset[0] *= mirror;
            for (0..3) |joint| {
                const length = finger.lengths[joint];
                const centre: [3]f32 = if (finger.along_z) .{ 0, 0, length / 2 } else .{ length / 2 * mirror, 0, 0 };
                const half: [3]f32 = if (finger.along_z) .{ 0.009, 0.009, length / 2 } else .{ length / 2, 0.008, 0.008 };
                parent = add(&list, &count, .{ .name = side(mirror, finger.name ++ &[_]u8{"123"[joint]}), .parent = parent, .at = offset, .box_centre = centre, .box_half = half, .material = 1 });
                offset = if (finger.along_z) .{ 0, 0, length } else .{ length * mirror, 0, 0 };
            }
            finger_last[side_index][finger_index] = parent;
        }
        const thigh = add(&list, &count, .{ .name = side(mirror, "Thigh"), .parent = hips, .at = .{ 0.1 * mirror, -0.05, 0 }, .box_centre = .{ 0, -0.225, 0 }, .box_half = .{ 0.06, 0.225, 0.06 } });
        const shin = add(&list, &count, .{ .name = side(mirror, "Shin"), .parent = thigh, .at = .{ 0, -0.45, 0 }, .box_centre = .{ 0, -0.21, 0 }, .box_half = .{ 0.05, 0.21, 0.05 } });
        _ = add(&list, &count, .{ .name = side(mirror, "Foot"), .parent = shin, .at = .{ 0, -0.42, 0 }, .box_centre = .{ 0, -0.04, 0.05 }, .box_half = .{ 0.045, 0.04, 0.11 }, .material = 2 });
    }
    std.debug.assert(count == joint_count);
    for ([_]f32{ 1, -1 }, 0..) |mirror, side_index| {
        for (fingers, 0..) |finger, finger_index| {
            const length = finger.lengths[2];
            const at: [3]f32 = if (finger.along_z) .{ 0, 0, length } else .{ length * mirror, 0, 0 };
            _ = add(&list, &count, .{ .name = side(mirror, finger.name ++ "Tip"), .parent = finger_last[side_index][finger_index], .at = at, .tip = true });
        }
    }
    return list;
}

/// The node called `name` (a test's shorthand; a compile error when there is
/// none).
pub fn node(comptime name: []const u8) u32 {
    const found = comptime blk: {
        for (nodes, 0..) |spec, index| {
            if (std.mem.eql(u8, spec.name, name)) break :blk index;
        }
        @compileError("the climber has no node " ++ name);
    };
    return found;
}

/// Where `index` stands at rest (model space).
pub fn restOf(index: u32) [3]f32 {
    var at: [3]f32 = .{ 0, 0, 0 };
    var walk: ?u32 = index;
    while (walk) |current| : (walk = nodes[current].parent) {
        for (0..3) |lane| at[lane] += nodes[current].at[lane];
    }
    return at;
}

/// The finger roots of one hand, as `LimbIk` lists them.
pub const left_fingers = "LeftIndex1, LeftMiddle1, LeftRing1, LeftPinky1, LeftThumb1";
/// The same for the right hand.
pub const right_fingers = "RightIndex1, RightMiddle1, RightRing1, RightPinky1, RightThumb1";
/// Where a palm's centre sits from its wrist at rest, and a sole's from its ankle.
pub const left_palm = [3]f32{ 0.045, -0.015, 0 };
/// The right palm's.
pub const right_palm = [3]f32{ -0.045, -0.015, 0 };
/// Under the left hand's knuckles, from its wrist: what a climber grips
/// with, the palm behind it and the fingers over the hold.
pub const left_knuckles = [3]f32{ 0.085, -0.015, 0 };
/// The right hand's.
pub const right_knuckles = [3]f32{ -0.085, -0.015, 0 };
/// A sole's, from its ankle.
pub const sole = [3]f32{ 0, -0.08, 0.05 };
/// Under the toes' end, from its ankle: what a climber stands on, and the
/// foot's tip (limb IK keeps a limb clear up to its pad).
pub const toes = [3]f32{ 0, -0.08, 0.16 };

const Axis = enum { x, y, z };
const Turn = struct { node: []const u8, axis: Axis, degrees: f32 };
const Clip = struct { name: []const u8, turns: []const Turn };
const clips = [_]Clip{
    .{ .name = "Idle", .turns = &.{
        .{ .node = "LeftUpperArm", .axis = .z, .degrees = -75 },
        .{ .node = "RightUpperArm", .axis = .z, .degrees = 75 },
    } },
    .{ .name = "Hang", .turns = &.{
        .{ .node = "LeftUpperArm", .axis = .z, .degrees = 50 },
        .{ .node = "LeftForearm", .axis = .z, .degrees = 30 },
        .{ .node = "RightUpperArm", .axis = .z, .degrees = -50 },
        .{ .node = "RightForearm", .axis = .z, .degrees = -30 },
        .{ .node = "LeftThigh", .axis = .x, .degrees = -35 },
        .{ .node = "LeftShin", .axis = .x, .degrees = 55 },
        .{ .node = "RightThigh", .axis = .x, .degrees = -35 },
        .{ .node = "RightShin", .axis = .x, .degrees = 55 },
    } },
};

fn quaternion(axis: Axis, degrees: f32) [4]f32 {
    const half = std.math.degreesToRadians(degrees) * 0.5;
    var out = [4]f32{ 0, 0, 0, @cos(half) };
    out[@backingInt(axis)] = @sin(half);
    return out;
}

/// The six faces of a box as 36 corners (two triangles a face, counter-
/// clockwise seen from outside) and their normals.
fn appendBox(positions: *std.ArrayList(f32), normals: *std.ArrayList(f32), allocator: Allocator, centre: [3]f32, half: [3]f32, turn: ?[4]f32) !void {
    const faces = [6][3]f32{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 } };
    for (faces) |normal| {
        // Two axes across the face, so `first × second` is the normal.
        const axis: usize = if (normal[0] != 0) 0 else if (normal[1] != 0) 1 else 2;
        const first = (axis + 1) % 3;
        const second = (axis + 2) % 3;
        const sign = normal[axis];
        var corners: [4][3]f32 = undefined;
        const signs = [4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
        for (signs, 0..) |pair, corner| {
            var point: [3]f32 = undefined;
            point[axis] = sign * half[axis];
            // Flip one axis on the negative face so the winding stays outward.
            point[first] = pair[0] * half[first] * sign;
            point[second] = pair[1] * half[second];
            corners[corner] = point;
        }
        const order = [6]usize{ 0, 1, 2, 0, 2, 3 };
        for (order) |corner| {
            const point = rotated(corners[corner], turn);
            const facing = rotated(normal, turn);
            for (0..3) |lane| {
                try positions.append(allocator, centre[lane] + point[lane]);
                try normals.append(allocator, facing[lane]);
            }
        }
    }
}

/// `point` turned by the unit quaternion `turn` (none: as it is).
fn rotated(point: [3]f32, turn: ?[4]f32) [3]f32 {
    const quat = turn orelse return point;
    const axis = [3]f32{ quat[0], quat[1], quat[2] };
    const cross_one = cross(axis, point);
    const twice = [3]f32{ 2 * cross_one[0], 2 * cross_one[1], 2 * cross_one[2] };
    const cross_two = cross(axis, twice);
    return .{ point[0] + quat[3] * twice[0] + cross_two[0], point[1] + quat[3] * twice[1] + cross_two[1], point[2] + quat[3] * twice[2] + cross_two[2] };
}

fn cross(first: [3]f32, second: [3]f32) [3]f32 {
    return .{ first[1] * second[2] - first[2] * second[1], first[2] * second[0] - first[0] * second[2], first[0] * second[1] - first[1] * second[0] };
}

/// The climber as a `.glb` (see the file comment). Caller frees.
pub fn climberGlb(allocator: Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder = anim_fixtures.Builder{ .allocator = allocator };
    defer builder.deinit();

    // One primitive per material, each box on its own joint.
    var primitives: std.Io.Writer.Allocating = .init(arena);
    for (0..material_count) |material| {
        var positions: std.ArrayList(f32) = .empty;
        var normals: std.ArrayList(f32) = .empty;
        var joints: std.ArrayList(u8) = .empty;
        var weights: std.ArrayList(f32) = .empty;
        for (nodes, 0..) |spec, index| {
            if (spec.tip or spec.material != material) continue;
            const at = restOf(@intCast(index));
            const centre = [3]f32{ at[0] + spec.box_centre[0], at[1] + spec.box_centre[1], at[2] + spec.box_centre[2] };
            const before = positions.items.len / 3;
            try appendBox(&positions, &normals, arena, centre, spec.box_half, null);
            const joint_byte: u8 = @intCast(index);
            for (before..positions.items.len / 3) |_| {
                try joints.appendSlice(arena, &.{ joint_byte, 0, 0, 0 });
                try weights.appendSlice(arena, &.{ 1, 0, 0, 0 });
            }
        }
        const vertices = positions.items.len / 3;
        const position_accessor = try builder.floats(positions.items, "VEC3", vertices);
        const normal_accessor = try builder.floats(normals.items, "VEC3", vertices);
        const joint_accessor = try builder.unsignedBytes(joints.items, "VEC4", vertices);
        const weight_accessor = try builder.floats(weights.items, "VEC4", vertices);
        if (material > 0) try primitives.writer.writeByte(',');
        try primitives.writer.print(
            \\{{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"material":{d}}}
        , .{ position_accessor, normal_accessor, joint_accessor, weight_accessor, material });
    }

    // Every joint is unturned at rest, so its inverse bind is the way back.
    var inverse_bind: [joint_count * 16]f32 = @splat(0);
    for (0..joint_count) |joint| {
        const matrix = inverse_bind[joint * 16 ..][0..16];
        for (0..4) |lane| matrix[lane * 4 + lane] = 1;
        const at = restOf(@intCast(joint));
        for (0..3) |lane| matrix[12 + lane] = -at[lane];
    }
    const binds = try builder.floats(&inverse_bind, "MAT4", joint_count);

    var animations: std.Io.Writer.Allocating = .init(arena);
    for (clips, 0..) |clip, clip_index| {
        const times = try builder.floats(&.{ 0, 1 }, "SCALAR", 2);
        var samplers: std.Io.Writer.Allocating = .init(arena);
        var channels: std.Io.Writer.Allocating = .init(arena);
        for (clip.turns, 0..) |turn, turn_index| {
            const key = quaternion(turn.axis, turn.degrees);
            const keys = try builder.floats(&(key ++ key), "VEC4", 2);
            const comma: []const u8 = if (turn_index > 0) "," else "";
            try samplers.writer.print(
                \\{s}{{"input":{d},"output":{d},"interpolation":"LINEAR"}}
            , .{ comma, times, keys });
            try channels.writer.print(
                \\{s}{{"sampler":{d},"target":{{"node":{d},"path":"rotation"}}}}
            , .{ comma, turn_index, nodeIndex(turn.node) });
        }
        if (clip_index > 0) try animations.writer.writeByte(',');
        try animations.writer.print(
            \\{{"name":"{s}","samplers":[{s}],"channels":[{s}]}}
        , .{ clip.name, samplers.written(), channels.written() });
    }

    var node_json: std.Io.Writer.Allocating = .init(arena);
    for (nodes, 0..) |spec, index| {
        if (index > 0) try node_json.writer.writeByte(',');
        try node_json.writer.print(
            \\{{"name":"{s}","translation":[{d},{d},{d}]
        , .{ spec.name, spec.at[0], spec.at[1], spec.at[2] });
        var first = true;
        for (nodes, 0..) |child, child_index| {
            if (child.parent != @as(?u32, @intCast(index))) continue;
            try node_json.writer.writeAll(if (first) ",\"children\":[" else ",");
            try node_json.writer.print("{d}", .{child_index});
            first = false;
        }
        if (!first) try node_json.writer.writeByte(']');
        try node_json.writer.writeByte('}');
    }
    var joint_list: std.Io.Writer.Allocating = .init(arena);
    for (0..joint_count) |joint| {
        if (joint > 0) try joint_list.writer.writeByte(',');
        try joint_list.writer.print("{d}", .{joint});
    }

    const bin = builder.bin.items;
    const json = try std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0","generator":"zigame climb_fixture"}},
        \\"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"materials":[
        \\  {{"name":"Body","pbrMetallicRoughness":{{"baseColorFactor":[0.78,0.62,0.42,1],"roughnessFactor":0.8}}}},
        \\  {{"name":"Hands","pbrMetallicRoughness":{{"baseColorFactor":[0.2,0.75,0.3,1],"roughnessFactor":0.8}}}},
        \\  {{"name":"Feet","pbrMetallicRoughness":{{"baseColorFactor":[0.2,0.35,0.85,1],"roughnessFactor":0.8}}}},
        \\  {{"name":"Head","pbrMetallicRoughness":{{"baseColorFactor":[0.9,0.75,0.6,1],"roughnessFactor":0.8}}}},
        \\  {{"name":"Eyes","pbrMetallicRoughness":{{"baseColorFactor":[0.05,0.05,0.08,1],"roughnessFactor":0.5}}}}
        \\],
        \\"meshes":[{{"name":"Climber","primitives":[{s}]}}],
        \\"skins":[{{"joints":[{s}],"inverseBindMatrices":{d},"skeleton":0}}],
        \\"animations":[{s}],
        \\"nodes":[{s},{{"name":"Body","mesh":0,"skin":0}}],
        \\"scenes":[{{"nodes":[0,{d}]}}],"scene":0}}
    , .{ bin.len, builder.views.items, builder.accessors.items, primitives.written(), joint_list.written(), binds, animations.written(), node_json.written(), body_node });
    return gltf.encodeGlb(allocator, json, bin);
}

fn nodeIndex(name: []const u8) u32 {
    for (nodes, 0..) |spec, index| {
        if (std.mem.eql(u8, spec.name, name)) return @intCast(index);
    }
    unreachable;
}

/// The climber, parsed. Caller `deinit`s.
pub fn climberModel(allocator: Allocator) !gltf.Model {
    const bytes = try climberGlb(allocator);
    defer allocator.free(bytes);
    return gltf.parse(allocator, bytes, null, null);
}

// ─── The cliff ──────────────────────────────────────────────────────────────

/// The cliff's measures (metres): the face rises from `z = face_z` at the
/// floor to `height`, leaning out by `overhang` from `overhang_from` up; the
/// ledge on top runs back to `top_back`.
pub const face_z: f32 = 0.5;
pub const height: f32 = 2.6;
pub const overhang: f32 = 0.12;
pub const overhang_from: f32 = 1.5;
pub const overhang_to: f32 = 2.3;
pub const half_width: f32 = 1.0;
pub const top_back: f32 = 2.5;

/// Where the face is at height `y` and across `x` (before holds): the lean
/// and a few centimetres of unevenness.
pub fn faceZ(x: f32, y: f32) f32 {
    const t = std.math.clamp((y - overhang_from) / (overhang_to - overhang_from), 0, 1);
    const lean = overhang * t * t * (3 - 2 * t);
    const bumps = 0.025 * @sin(3.1 * x + 1.0) * @cos(2.3 * y) + 0.015 * @sin(6.7 * y + 0.5 * x);
    // The top edge stays square, so the ledge meets the face.
    const edge = std.math.clamp((height - y) / 0.1, 0, 1);
    return face_z - lean + bumps * edge;
}

/// One hold: where it sits on the face, and how it is tilted (degrees about
/// the wall's across axis, x, and about the out axis, z).
pub const Hold = struct { x: f32, y: f32, pitch: f32, roll: f32 };

/// The holds, from the floor up.
pub const holds = [_]Hold{
    .{ .x = -0.16, .y = 0.42, .pitch = 10, .roll = -12 },
    .{ .x = 0.18, .y = 0.6, .pitch = -15, .roll = 18 },
    .{ .x = -0.2, .y = 0.95, .pitch = 20, .roll = 10 },
    .{ .x = 0.2, .y = 1.2, .pitch = -8, .roll = -20 },
    .{ .x = -0.26, .y = 1.6, .pitch = 25, .roll = -8 },
    .{ .x = 0.26, .y = 1.82, .pitch = -20, .roll = 15 },
    .{ .x = -0.22, .y = 2.05, .pitch = 12, .roll = 22 },
    .{ .x = 0.24, .y = 2.25, .pitch = 30, .roll = -15 },
    .{ .x = -0.05, .y = 1.4, .pitch = -25, .roll = 0 },
};

/// A hold's box: 14 cm across, 5 cm thick, 9 cm out from the face.
pub const hold_half = [3]f32{ 0.07, 0.025, 0.045 };

/// The rotation of hold `hold` (pitch about x, then roll about z).
pub fn holdTurn(hold: Hold) [4]f32 {
    const pitch = quaternion(.x, hold.pitch);
    const roll = quaternion(.z, hold.roll);
    // "pitch, then roll": roll · pitch in Hamilton order.
    return .{
        roll[3] * pitch[0] + roll[0] * pitch[3] + roll[1] * pitch[2] - roll[2] * pitch[1],
        roll[3] * pitch[1] - roll[0] * pitch[2] + roll[1] * pitch[3] + roll[2] * pitch[0],
        roll[3] * pitch[2] + roll[0] * pitch[1] - roll[1] * pitch[0] + roll[2] * pitch[3],
        roll[3] * pitch[3] - roll[0] * pitch[0] - roll[1] * pitch[1] - roll[2] * pitch[2],
    };
}

/// Where hold `hold`'s box is centred: half in the rock.
pub fn holdCentre(hold: Hold) [3]f32 {
    return .{ hold.x, hold.y, faceZ(hold.x, hold.y) - 0.005 };
}

/// A point on a hold's top, and the top's normal.
pub const HoldPoint = struct { point: [3]f32, normal: [3]f32 };

/// The middle of a hold's top, the face a hand or a foot finds (and its normal).
pub fn holdTop(hold: Hold) HoldPoint {
    // The outer half of the top face: what sticks out of the rock.
    return holdTopAt(hold, 0.45);
}

/// A point of a hold's top `out` of the way from its middle to its front
/// edge (the climber's side), and its normal.
pub fn holdTopAt(hold: Hold, out: f32) HoldPoint {
    const turn = holdTurn(hold);
    const centre = holdCentre(hold);
    const local = rotated(.{ 0, hold_half[1], -hold_half[2] * out }, turn);
    return .{ .point = .{ centre[0] + local[0], centre[1] + local[1], centre[2] + local[2] }, .normal = rotated(.{ 0, 1, 0 }, turn) };
}

const columns = 20;
const rows = 26;

/// The cliff as a `.glb`: the face, the ledge's top and the holds, one mesh
/// of triangles that face the climber. Caller frees.
pub fn cliffGlb(allocator: Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder = anim_fixtures.Builder{ .allocator = allocator };
    defer builder.deinit();

    var positions: std.ArrayList(f32) = .empty;
    var normals: std.ArrayList(f32) = .empty;
    // The face: a grid of quads, two triangles each, facing -z (the climber).
    for (0..rows) |row| {
        for (0..columns) |column| {
            var corners: [4][3]f32 = undefined;
            const steps = [4][2]usize{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 } };
            for (steps, 0..) |step, corner| {
                const x = -half_width + 2 * half_width * @as(f32, @floatFromInt(column + step[0])) / columns;
                const y = height * @as(f32, @floatFromInt(row + step[1])) / rows;
                corners[corner] = .{ x, y, faceZ(x, y) };
            }
            try appendQuad(&positions, &normals, arena, corners);
        }
    }
    // The ledge's top, facing up, from the face's edge back.
    try appendQuad(&positions, &normals, arena, .{
        .{ -half_width, height, faceZ(-half_width, height) },
        .{ -half_width, height, top_back },
        .{ half_width, height, top_back },
        .{ half_width, height, faceZ(half_width, height) },
    });
    // The floor in front, so the climber starts and the camera sees ground.
    try appendQuad(&positions, &normals, arena, .{ .{ -2, 0, -1.5 }, .{ -2, 0, 0.55 }, .{ 2, 0, 0.55 }, .{ 2, 0, -1.5 } });
    const rock_positions = try builder.floats(positions.items, "VEC3", positions.items.len / 3);
    const rock_normals = try builder.floats(normals.items, "VEC3", normals.items.len / 3);

    var hold_positions: std.ArrayList(f32) = .empty;
    var hold_normals: std.ArrayList(f32) = .empty;
    for (holds) |hold| try appendBox(&hold_positions, &hold_normals, arena, holdCentre(hold), hold_half, holdTurn(hold));
    const holds_at = try builder.floats(hold_positions.items, "VEC3", hold_positions.items.len / 3);
    const holds_normals = try builder.floats(hold_normals.items, "VEC3", hold_normals.items.len / 3);

    const bin = builder.bin.items;
    const json = try std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0","generator":"zigame climb_fixture"}},
        \\"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"materials":[
        \\  {{"name":"Rock","pbrMetallicRoughness":{{"baseColorFactor":[0.46,0.44,0.42,1],"roughnessFactor":0.95}}}},
        \\  {{"name":"Holds","pbrMetallicRoughness":{{"baseColorFactor":[0.85,0.45,0.2,1],"roughnessFactor":0.9}}}}
        \\],
        \\"meshes":[{{"name":"Cliff","primitives":[
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d}}},"material":0}},
        \\  {{"attributes":{{"POSITION":{d},"NORMAL":{d}}},"material":1}}
        \\]}}],
        \\"nodes":[{{"name":"Cliff","mesh":0}}],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ bin.len, builder.views.items, builder.accessors.items, rock_positions, rock_normals, holds_at, holds_normals });
    return gltf.encodeGlb(allocator, json, bin);
}

/// Where the face's triangles are at height `y` and across `x`: `faceZ` at
/// the grid's corners, flat across each triangle, as `cliffGlb` draws and a
/// mesh collider sees it. Null beyond the face's sides or above its top.
pub fn meshFaceZ(x: f32, y: f32) ?f32 {
    if (!(x >= -half_width and x <= half_width and y >= 0 and y <= height)) return null;
    const column_width = 2 * half_width / columns;
    const row_height = height / rows;
    const column: f32 = @min(@floor((x + half_width) / column_width), columns - 1);
    const row: f32 = @min(@floor(y / row_height), rows - 1);
    const x0 = -half_width + column_width * column;
    const x1 = -half_width + column_width * (column + 1);
    const y0 = row_height * row;
    const y1 = row_height * (row + 1);
    const across = (x - x0) / column_width;
    const up = (y - y0) / row_height;
    // A quad's corners 0 (x0, y0), 1 (x0, y1), 2 (x1, y1), 3 (x1, y0); its
    // triangles (0, 1, 2) above the diagonal and (0, 2, 3) below it.
    const z0 = faceZ(x0, y0);
    const z2 = faceZ(x1, y1);
    if (up >= across) {
        const z1 = faceZ(x0, y1);
        return z0 + (z2 - z1) * across + (z1 - z0) * up;
    }
    const z3 = faceZ(x1, y0);
    return z0 + (z3 - z0) * across + (z2 - z3) * up;
}

/// How deep a point (world, the cliff where `cliffGlb` puts it) is in the
/// rock, metres: behind the face and under the ledge's top, under the floor,
/// or inside a hold; the shortest way out. 0 outside.
pub fn depthInRock(point: [3]f32) f32 {
    var deepest: f32 = 0;
    if (meshFaceZ(point[0], point[1])) |face| {
        if (point[2] > face and point[2] < top_back) {
            deepest = @max(deepest, @min(@min(height - point[1], point[2] - face), @min(top_back - point[2], half_width - @abs(point[0]))));
        }
    }
    if (point[1] < 0 and @abs(point[0]) < 2 and point[2] > -1.5 and point[2] < 0.55) deepest = @max(deepest, -point[1]);
    for (holds) |hold| {
        const centre = holdCentre(hold);
        const offset = [3]f32{ point[0] - centre[0], point[1] - centre[1], point[2] - centre[2] };
        if (offset[0] * offset[0] + offset[1] * offset[1] + offset[2] * offset[2] > 0.1 * 0.1) continue;
        // Into the hold's own frame: turned back by its rotation.
        const turn = holdTurn(hold);
        const local = rotated(offset, .{ -turn[0], -turn[1], -turn[2], turn[3] });
        var inside: f32 = std.math.inf(f32);
        for (0..3) |lane| inside = @min(inside, hold_half[lane] - @abs(local[lane]));
        deepest = @max(deepest, inside);
    }
    return deepest;
}

/// A quad as two triangles, wound so `(b - a) × (c - a)` is its normal.
fn appendQuad(positions: *std.ArrayList(f32), normals: *std.ArrayList(f32), allocator: Allocator, corners: [4][3]f32) !void {
    const edge_one = [3]f32{ corners[1][0] - corners[0][0], corners[1][1] - corners[0][1], corners[1][2] - corners[0][2] };
    const edge_two = [3]f32{ corners[2][0] - corners[0][0], corners[2][1] - corners[0][1], corners[2][2] - corners[0][2] };
    var normal = cross(edge_one, edge_two);
    const length = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
    if (length > 0) normal = .{ normal[0] / length, normal[1] / length, normal[2] / length };
    for ([6]usize{ 0, 1, 2, 0, 2, 3 }) |corner| {
        try positions.appendSlice(allocator, &corners[corner]);
        try normals.appendSlice(allocator, &normal);
    }
}

/// A temporary project holding `assets/climber.glb` and `assets/cliff.glb`.
pub const ClimbProject = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    /// Make the folder and write both models into it.
    pub fn init() !ClimbProject {
        var project: ClimbProject = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets");
        try project.write("assets/climber.glb", climberGlb);
        try project.write("assets/cliff.glb", cliffGlb);
        return project;
    }

    fn write(self: *ClimbProject, path: []const u8, make: *const fn (Allocator) anyerror![]u8) !void {
        const bytes = try make(std.testing.allocator);
        defer std.testing.allocator.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// The project folder's path.
    pub fn root(self: *const ClimbProject) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Delete the folder.
    pub fn deinit(self: *ClimbProject) void {
        self.tmp.cleanup();
    }
};

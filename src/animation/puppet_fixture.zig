//! **The puppet**: a rig with a spine, a head, an arm and a leg, for the
//! animation layers' tests (docs/RENDERING.md → "Animation" → "Layers").
//! Metres, Y up, facing +Z, every joint with no turn at rest:
//!
//! ```
//!   Hips      (0, 1, 0)        root joint
//!   ├ Spine     (0, 1.2, 0)
//!   │ ├ Head      (0, 1.6, 0)
//!   │ └ Arm       (0.2, 1.5, 0)
//!   │   └ Hand      (0.5, 1.5, 0)
//!   └ Leg       (0.1, 0.9, 0)
//!     └ Foot      (0.1, 0, 0)
//!   Body      the mesh: a triangle on the spine (red), one on the hand
//!             (green) and one on the foot (blue), 0.2 m each
//! ```
//!
//! Clips (LINEAR, two keys: a turn about one axis, in degrees, or a place):
//!
//! | clip | length | moves |
//! | --- | --- | --- |
//! | `Stand` | 1 s | Spine, Arm and Leg held at 0° |
//! | `Walk` | 1 s | Hips (0, 1, 0) → (0, 1, 2); Leg 0° → 90° X; Arm 0° → 40° X |
//! | `Twist` | 1 s | Spine held at 90° Y |
//! | `Slash` | 0.5 s | Spine 0° → 60° Y; Arm 0° → 90° Z |
//! | `Point` | 1 s | Arm held at 90° Y |
//! | `Recoil` | 0.5 s | Spine 20° → 50° X; Head (0, 0.4, 0) → (0, 0.5, 0) |
//! | `Zero` | 1 s | Spine held at 10° X |
//! | `Lunge` | 1 s | Hips (0, 1, 0) → (0, 1, 4) |
//! | `Breathe` | 1 s | Spine 0° → 6° X |
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");

const Allocator = std.mem.Allocator;

/// The nodes, by their index in the file.
pub const Node = enum(u32) { hips, spine, head, arm, hand, leg, foot, body };

/// `@intFromEnum`, as every array of a pose is indexed.
pub fn at(node: Node) usize {
    return @backingInt(node);
}

const Axis = enum { x, y, z };
const Turn = struct { node: Node, axis: Axis, from: f32, to: f32 };
const Place = struct { node: Node, from: [3]f32, to: [3]f32 };
const Clip = struct { name: []const u8, seconds: f32, turns: []const Turn = &.{}, places: []const Place = &.{} };

const clips = [_]Clip{
    .{ .name = "Stand", .seconds = 1, .turns = &.{ hold(.spine, .x, 0), hold(.arm, .x, 0), hold(.leg, .x, 0) } },
    .{
        .name = "Walk",
        .seconds = 1,
        .turns = &.{ .{ .node = .leg, .axis = .x, .from = 0, .to = 90 }, .{ .node = .arm, .axis = .x, .from = 0, .to = 40 } },
        .places = &.{.{ .node = .hips, .from = .{ 0, 1, 0 }, .to = .{ 0, 1, 2 } }},
    },
    .{ .name = "Twist", .seconds = 1, .turns = &.{hold(.spine, .y, 90)} },
    .{ .name = "Slash", .seconds = 0.5, .turns = &.{ .{ .node = .spine, .axis = .y, .from = 0, .to = 60 }, .{ .node = .arm, .axis = .z, .from = 0, .to = 90 } } },
    .{ .name = "Point", .seconds = 1, .turns = &.{hold(.arm, .y, 90)} },
    .{
        .name = "Recoil",
        .seconds = 0.5,
        .turns = &.{.{ .node = .spine, .axis = .x, .from = 20, .to = 50 }},
        .places = &.{.{ .node = .head, .from = .{ 0, 0.4, 0 }, .to = .{ 0, 0.5, 0 } }},
    },
    .{ .name = "Zero", .seconds = 1, .turns = &.{hold(.spine, .x, 10)} },
    .{ .name = "Lunge", .seconds = 1, .places = &.{.{ .node = .hips, .from = .{ 0, 1, 0 }, .to = .{ 0, 1, 4 } }} },
    .{ .name = "Breathe", .seconds = 1, .turns = &.{.{ .node = .spine, .axis = .x, .from = 0, .to = 6 }} },
};

fn hold(node: Node, axis: Axis, degrees: f32) Turn {
    return .{ .node = node, .axis = axis, .from = degrees, .to = degrees };
}

fn quaternion(axis: Axis, degrees: f32) [4]f32 {
    const half = std.math.degreesToRadians(degrees) * 0.5;
    var out = [4]f32{ 0, 0, 0, @cos(half) };
    out[@backingInt(axis)] = @sin(half);
    return out;
}

/// Where each joint is at rest, in node order (`body` has none).
const rest = [_][3]f32{ .{ 0, 1, 0 }, .{ 0, 1.2, 0 }, .{ 0, 1.6, 0 }, .{ 0.2, 1.5, 0 }, .{ 0.5, 1.5, 0 }, .{ 0.1, 0.9, 0 }, .{ 0.1, 0, 0 } };

/// The puppet as a `.glb` (see the file comment). Caller frees.
pub fn puppetGlb(allocator: Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder = anim_fixtures.Builder{ .allocator = allocator };
    defer builder.deinit();

    // A triangle 0.2 m across on each of three joints, facing +Z.
    const normals = try builder.floats(&.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 }, "VEC3", 3);
    const weights = try builder.floats(&.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, "VEC4", 3);
    var primitives: std.Io.Writer.Allocating = .init(arena);
    for ([_]Node{ .spine, .hand, .foot }, 0..) |joint, material| {
        const centre = rest[at(joint)];
        const positions = try builder.floats(&.{
            centre[0] - 0.1, centre[1] - 0.1, 0,
            centre[0] + 0.1, centre[1] - 0.1, 0,
            centre[0],       centre[1] + 0.1, 0,
        }, "VEC3", 3);
        const index: u8 = @intCast(at(joint));
        const joints = try builder.unsignedBytes(&.{ index, 0, 0, 0, index, 0, 0, 0, index, 0, 0, 0 }, "VEC4", 3);
        if (material > 0) try primitives.writer.writeByte(',');
        try primitives.writer.print(
            \\{{"attributes":{{"POSITION":{d},"NORMAL":{d},"JOINTS_0":{d},"WEIGHTS_0":{d}}},"material":{d}}}
        , .{ positions, normals, joints, weights, material });
    }

    // Every joint is unturned at rest, so its inverse bind is the way back.
    var inverse_bind: [rest.len * 16]f32 = @splat(0);
    for (rest, 0..) |place, joint| {
        const matrix = inverse_bind[joint * 16 ..][0..16];
        for (0..4) |lane| matrix[lane * 4 + lane] = 1;
        for (0..3) |lane| matrix[12 + lane] = -place[lane];
    }
    const binds = try builder.floats(&inverse_bind, "MAT4", rest.len);

    var animations: std.Io.Writer.Allocating = .init(arena);
    for (clips, 0..) |clip, clip_index| {
        const times = try builder.floats(&.{ 0, clip.seconds }, "SCALAR", 2);
        var samplers: std.Io.Writer.Allocating = .init(arena);
        var channels: std.Io.Writer.Allocating = .init(arena);
        var count: usize = 0;
        for (clip.turns) |turn| {
            const keys = try builder.floats(&(quaternion(turn.axis, turn.from) ++ quaternion(turn.axis, turn.to)), "VEC4", 2);
            try channel(&samplers.writer, &channels.writer, &count, times, keys, turn.node, "rotation");
        }
        for (clip.places) |place| {
            const keys = try builder.floats(&(place.from ++ place.to), "VEC3", 2);
            try channel(&samplers.writer, &channels.writer, &count, times, keys, place.node, "translation");
        }
        if (clip_index > 0) try animations.writer.writeByte(',');
        try animations.writer.print(
            \\{{"name":"{s}","samplers":[{s}],"channels":[{s}]}}
        , .{ clip.name, samplers.written(), channels.written() });
    }

    const bin = builder.bin.items;
    const json = try std.fmt.allocPrint(arena,
        \\{{"asset":{{"version":"2.0","generator":"zigame puppet_fixture"}},
        \\"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"materials":[
        \\  {{"name":"Torso","pbrMetallicRoughness":{{"baseColorFactor":[0.9,0.1,0.1,1]}}}},
        \\  {{"name":"Hand","pbrMetallicRoughness":{{"baseColorFactor":[0.1,0.9,0.1,1]}}}},
        \\  {{"name":"Foot","pbrMetallicRoughness":{{"baseColorFactor":[0.1,0.1,0.9,1]}}}}
        \\],
        \\"meshes":[{{"name":"Body","primitives":[{s}]}}],
        \\"skins":[{{"joints":[0,1,2,3,4,5,6],"inverseBindMatrices":{d},"skeleton":0}}],
        \\"animations":[{s}],
        \\"nodes":[
        \\  {{"name":"Hips","translation":[0,1,0],"children":[1,5]}},
        \\  {{"name":"Spine","translation":[0,0.2,0],"children":[2,3]}},
        \\  {{"name":"Head","translation":[0,0.4,0]}},
        \\  {{"name":"Arm","translation":[0.2,0.3,0],"children":[4]}},
        \\  {{"name":"Hand","translation":[0.3,0,0]}},
        \\  {{"name":"Leg","translation":[0.1,-0.1,0],"children":[6]}},
        \\  {{"name":"Foot","translation":[0,-0.9,0]}},
        \\  {{"name":"Body","mesh":0,"skin":0}}
        \\],
        \\"scenes":[{{"nodes":[0,7]}}],"scene":0}}
    , .{ bin.len, builder.views.items, builder.accessors.items, primitives.written(), binds, animations.written() });
    return gltf.encodeGlb(allocator, json, bin);
}

fn channel(samplers: *std.Io.Writer, channels: *std.Io.Writer, count: *usize, times: u32, keys: u32, node: Node, path: []const u8) !void {
    const comma: []const u8 = if (count.* > 0) "," else "";
    try samplers.print(
        \\{s}{{"input":{d},"output":{d},"interpolation":"LINEAR"}}
    , .{ comma, times, keys });
    try channels.print(
        \\{s}{{"sampler":{d},"target":{{"node":{d},"path":"{s}"}}}}
    , .{ comma, count.*, at(node), path });
    count.* += 1;
}

/// The puppet, parsed. Caller `deinit`s.
pub fn puppetModel(allocator: Allocator) !gltf.Model {
    const bytes = try puppetGlb(allocator);
    defer allocator.free(bytes);
    return gltf.parse(allocator, bytes, null, null);
}

/// A temporary project holding `assets/puppet.glb`.
pub const PuppetProject = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    pub fn init() !PuppetProject {
        var project: PuppetProject = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try puppetGlb(std.testing.allocator);
        defer std.testing.allocator.free(bytes);
        try project.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/puppet.glb", .data = bytes });
        return project;
    }

    pub fn root(self: *const PuppetProject) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn deinit(self: *PuppetProject) void {
        self.tmp.cleanup();
    }
};

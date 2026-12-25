//! `render_asset` without a GPU (docs/ASSETS.md → "The engine's own views"): what each named view
//! means and that the camera frames the whole model, the file's numbers (bounds in metres,
//! triangles, vertices, materials, skins, morph targets, the import settings applied), every
//! refusal, and the contact sheet. The pictures themselves are `asset_render_gpu_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const gltf = @import("../assets/gltf.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const figures = @import("../animation/figure_fixture.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const validate = @import("../project/validate.zig");
const CountingAllocator = @import("../harness/bench.zig").CountingAllocator;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

// ─── A marked model ─────────────────────────────────────────────────────────

/// One box of `markedGlb`: its node name, middle, half extents, and colour —
/// lit (`emissive` false) or glowing, so a marker reads the same in any light.
pub const MarkedPart = struct { name: []const u8, center: [3]f32, half: [3]f32, color: [3]f32, emissive: bool };

/// **The asymmetric marked model**: a grey 1 m cube standing on the ground
/// with a glowing marker on three of its sides, each its own node, mesh and
/// material. In glTF's frame (+Y up, facing +Z): `Front` (blue) sticks out of
/// +Z, `Left` (red) out of +X, which is the model's OWN left, and `Top`
/// (green) out of +Y. Every view that names a side must show its marker where
/// that side is.
pub const marked_parts = [_]MarkedPart{
    .{ .name = "Body", .center = .{ 0, 0.5, 0 }, .half = .{ 0.5, 0.5, 0.5 }, .color = .{ 0.6, 0.6, 0.6 }, .emissive = false },
    .{ .name = "Left", .center = .{ 0.75, 0.5, 0 }, .half = .{ 0.25, 0.18, 0.18 }, .color = .{ 1, 0, 0 }, .emissive = true },
    .{ .name = "Front", .center = .{ 0, 0.5, 0.75 }, .half = .{ 0.18, 0.18, 0.25 }, .color = .{ 0, 0, 1 }, .emissive = true },
    .{ .name = "Top", .center = .{ 0, 1.2, 0 }, .half = .{ 0.18, 0.2, 0.18 }, .color = .{ 0, 1, 0 }, .emissive = true },
};

fn appendFloats(list: *std.ArrayList(u8), values: []const f32) !void {
    for (values) |value| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(value), .little);
        try list.appendSlice(allocator, &bytes);
    }
}

fn appendU16(list: *std.ArrayList(u8), values: []const u16) !void {
    for (values) |value| {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, value, .little);
        try list.appendSlice(allocator, &bytes);
    }
}

/// `parts` as a `.glb`: one node, mesh, primitive and material per part,
/// faces wound counter-clockwise outward. Caller frees (with the testing allocator).
pub fn markedGlb(parts: []const MarkedPart) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(allocator);
    var views: std.ArrayList(u8) = .empty;
    defer views.deinit(allocator);
    var accessors: std.ArrayList(u8) = .empty;
    defer accessors.deinit(allocator);
    var materials: std.ArrayList(u8) = .empty;
    defer materials.deinit(allocator);
    var meshes: std.ArrayList(u8) = .empty;
    defer meshes.deinit(allocator);
    var nodes: std.ArrayList(u8) = .empty;
    defer nodes.deinit(allocator);
    var scene_nodes: std.ArrayList(u8) = .empty;
    defer scene_nodes.deinit(allocator);
    for (parts, 0..) |part, index| {
        const c = part.center;
        const h = part.half;
        const faces = [6]struct { normal: [3]f32, corners: [4][3]f32 }{
            .{ .normal = .{ 0, 0, 1 }, .corners = .{ .{ -h[0], -h[1], h[2] }, .{ h[0], -h[1], h[2] }, .{ h[0], h[1], h[2] }, .{ -h[0], h[1], h[2] } } },
            .{ .normal = .{ 0, 0, -1 }, .corners = .{ .{ h[0], -h[1], -h[2] }, .{ -h[0], -h[1], -h[2] }, .{ -h[0], h[1], -h[2] }, .{ h[0], h[1], -h[2] } } },
            .{ .normal = .{ -1, 0, 0 }, .corners = .{ .{ -h[0], -h[1], -h[2] }, .{ -h[0], -h[1], h[2] }, .{ -h[0], h[1], h[2] }, .{ -h[0], h[1], -h[2] } } },
            .{ .normal = .{ 1, 0, 0 }, .corners = .{ .{ h[0], -h[1], h[2] }, .{ h[0], -h[1], -h[2] }, .{ h[0], h[1], -h[2] }, .{ h[0], h[1], h[2] } } },
            .{ .normal = .{ 0, 1, 0 }, .corners = .{ .{ -h[0], h[1], h[2] }, .{ h[0], h[1], h[2] }, .{ h[0], h[1], -h[2] }, .{ -h[0], h[1], -h[2] } } },
            .{ .normal = .{ 0, -1, 0 }, .corners = .{ .{ -h[0], -h[1], -h[2] }, .{ h[0], -h[1], -h[2] }, .{ h[0], -h[1], h[2] }, .{ -h[0], -h[1], h[2] } } },
        };
        const positions_at = bin.items.len;
        for (faces) |face| {
            for (face.corners) |corner| try appendFloats(&bin, &.{ c[0] + corner[0], c[1] + corner[1], c[2] + corner[2] });
        }
        const normals_at = bin.items.len;
        for (faces) |face| {
            for (0..4) |_| try appendFloats(&bin, &face.normal);
        }
        const indices_at = bin.items.len;
        for (0..6) |face_index| {
            const base: u16 = @intCast(face_index * 4);
            try appendU16(&bin, &.{ base, base + 1, base + 2, base, base + 2, base + 3 });
        }
        const end = bin.items.len;
        while (bin.items.len % 4 != 0) try bin.append(allocator, 0);
        const comma: []const u8 = if (index == 0) "" else ",";
        try views.print(allocator, "{s}{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}},{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}},{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ comma, positions_at, normals_at - positions_at, normals_at, indices_at - normals_at, indices_at, end - indices_at });
        const view = index * 3;
        try accessors.print(allocator, "{s}{{\"bufferView\":{d},\"componentType\":5126,\"count\":24,\"type\":\"VEC3\",\"min\":[{d},{d},{d}],\"max\":[{d},{d},{d}]}},{{\"bufferView\":{d},\"componentType\":5126,\"count\":24,\"type\":\"VEC3\"}},{{\"bufferView\":{d},\"componentType\":5123,\"count\":36,\"type\":\"SCALAR\"}}", .{ comma, view, c[0] - h[0], c[1] - h[1], c[2] - h[2], c[0] + h[0], c[1] + h[1], c[2] + h[2], view + 1, view + 2 });
        if (part.emissive) {
            try materials.print(allocator, "{s}{{\"name\":\"{s}\",\"pbrMetallicRoughness\":{{\"baseColorFactor\":[0,0,0,1],\"metallicFactor\":0,\"roughnessFactor\":1}},\"emissiveFactor\":[{d},{d},{d}]}}", .{ comma, part.name, part.color[0], part.color[1], part.color[2] });
        } else {
            try materials.print(allocator, "{s}{{\"name\":\"{s}\",\"pbrMetallicRoughness\":{{\"baseColorFactor\":[{d},{d},{d},1],\"metallicFactor\":0,\"roughnessFactor\":0.8}}}}", .{ comma, part.name, part.color[0], part.color[1], part.color[2] });
        }
        try meshes.print(allocator, "{s}{{\"name\":\"{s}\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d}}},\"indices\":{d},\"material\":{d}}}]}}", .{ comma, part.name, view, view + 1, view + 2, index });
        try nodes.print(allocator, "{s}{{\"name\":\"{s}\",\"mesh\":{d}}}", .{ comma, part.name, index });
        try scene_nodes.print(allocator, "{s}{d}", .{ comma, index });
    }
    try json.print(allocator, "{{\"asset\":{{\"version\":\"2.0\",\"generator\":\"zigame render_asset tests\"}},\"buffers\":[{{\"byteLength\":{d}}}],\"bufferViews\":[{s}],\"accessors\":[{s}],\"materials\":[{s}],\"meshes\":[{s}],\"nodes\":[{s}],\"scenes\":[{{\"nodes\":[{s}]}}],\"scene\":0}}", .{ bin.items.len, views.items, accessors.items, materials.items, meshes.items, nodes.items, scene_nodes.items });
    return gltf.encodeGlb(allocator, json.items, bin.items);
}

// ─── A project to read from ─────────────────────────────────────────────────

/// A project with no git and an empty scene (the GPU tests share it).
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    pub fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    pub fn write(self: *Fixture, rel: []const u8, bytes: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
        try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    pub fn writeMarked(self: *Fixture) !void {
        const bytes = try markedGlb(&marked_parts);
        defer allocator.free(bytes);
        try self.write("assets/marked.glb", bytes);
    }

    pub fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn render(fixture: *Fixture, request: api.RenderAssetRequest) !api.RenderAssetResult {
    return fixture.session.ops().renderAsset(allocator, request);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectNear(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 1e-3);
}

fn expectVecNear(expected: [3]f32, actual: math.Vec) !void {
    const got = [3]f32{ actual[0], actual[1], actual[2] };
    for (0..3) |axis| {
        if (@abs(expected[axis] - got[axis]) > 1e-3) {
            std.debug.print("expected ({d:.3}, {d:.3}, {d:.3}), got ({d:.3}, {d:.3}, {d:.3})\n", .{ expected[0], expected[1], expected[2], actual[0], actual[1], actual[2] });
            return error.TestExpectedApproxEqAbs;
        }
    }
}

// ─── What each view means ───────────────────────────────────────────────────

const unit_box = gltf.Bounds{ .min = .{ -0.5, 0, -0.5 }, .max = .{ 0.5, 1, 0.5 } };

/// Where the camera stands (unit vector from the middle), which way the
/// picture's right points, and which way its up points, in glTF's frame.
const Expected = struct { name: []const u8, from: [3]f32, right: [3]f32, up: ?[3]f32 = null };

test "render_asset: each view looks at the side it names, the asset's own left included" {
    // glTF: +Y up, the asset faces +Z, so its own left is +X. `front` sees
    // its face with its left hand on the picture's right; `left` stands at
    // +X and sees its face pointing to the picture's LEFT (CharLab's harness
    // drew `left` mirrored for many experiments); `top` looks down with the
    // face at the bottom of the picture.
    const cases = [_]Expected{
        .{ .name = "front", .from = .{ 0, 0, 1 }, .right = .{ 1, 0, 0 } },
        .{ .name = "back", .from = .{ 0, 0, -1 }, .right = .{ -1, 0, 0 } },
        .{ .name = "left", .from = .{ 1, 0, 0 }, .right = .{ 0, 0, -1 } },
        .{ .name = "right", .from = .{ -1, 0, 0 }, .right = .{ 0, 0, 1 } },
        .{ .name = "top", .from = .{ 0, 1, 0 }, .right = .{ 1, 0, 0 }, .up = .{ 0, 0, -1 } },
    };
    for (cases) |case| {
        const angle = asset_render_ops.viewAngle(case.name) orelse return error.TestUnknownView;
        const frame = asset_render_ops.frameCamera(unit_box, angle, 1);
        const place = Transform{ .rotation = frame.rotation };
        const middle = [3]f32{ 0, 0.5, 0 };
        const offset = math.normalize3(math.vec3(frame.position[0] - middle[0], frame.position[1] - middle[1], frame.position[2] - middle[2]));
        // Front, back and the sides are seen from a little above (8°, as
        // the Blender views are); only the horizontal direction is exact.
        if (case.up == null) {
            try expectVecNear(case.from, math.normalize3(math.vec3(offset[0], 0, offset[2])));
            try expect(offset[1] > 0 and offset[1] < 0.2);
        } else {
            try expectVecNear(case.from, offset);
            try expectVecNear(case.up.?, place.up());
        }
        // The camera looks at the middle and its right is the case's.
        try expectVecNear(.{ -offset[0], -offset[1], -offset[2] }, place.forward());
        try expectVecNear(case.right, math.normalize3(math.vec3(place.right()[0], 0, place.right()[2])));
    }
    // The three-quarter view sees the face and the asset's own left from above.
    const three = asset_render_ops.frameCamera(unit_box, asset_render_ops.viewAngle("three_quarter").?, 1);
    try expect(three.position[0] > 0 and three.position[2] > 0 and three.position[1] > 0.5);
    try expect(three.position[2] > three.position[0]);
    // A turntable starts at the front and turns toward the asset's left.
    try expectNear(0, asset_render_ops.turntableAngle(0, 4).azimuth);
    try expectNear(90, asset_render_ops.turntableAngle(1, 4).azimuth);
    try expect(asset_render_ops.viewAngle("bottom") == null);
}

test "render_asset: the camera frames the whole box in every view, wide or tall" {
    const boxes = [_]gltf.Bounds{
        unit_box,
        .{ .min = .{ -0.02, 0, -0.01 }, .max = .{ 0.02, 0.05, 0.01 } }, // a ring
        .{ .min = .{ -40, 0, -3 }, .max = .{ 40, 12, 3 } }, // a wall
        .{ .min = .{ 3, 1, -7 }, .max = .{ 5, 9, -6 } }, // off the origin
    };
    const aspects = [_]f32{ 1, 2, 0.5 };
    const angles = [_]asset_render_ops.Angle{
        asset_render_ops.viewAngle("front").?, asset_render_ops.viewAngle("back").?,
        asset_render_ops.viewAngle("left").?,  asset_render_ops.viewAngle("right").?,
        asset_render_ops.viewAngle("top").?,   asset_render_ops.viewAngle("three_quarter").?,
        asset_render_ops.turntableAngle(3, 8),
    };
    for (boxes) |box| {
        for (aspects) |aspect| {
            // Framed, not lost in the middle of the picture: one distance
            // serves every view, and the view that shows the box widest
            // fills the picture to the margin.
            var widest: f32 = 0;
            for (angles) |angle| {
                const frame = asset_render_ops.frameCamera(box, angle, aspect);
                const place = Transform{ .position = math.vec3(frame.position[0], frame.position[1], frame.position[2]), .rotation = frame.rotation };
                const view = math.lookAtRh(place.position, place.position + place.forward(), place.up());
                const projection = math.perspectiveFovRh(math.toRadians(frame.fov_degrees), aspect, frame.near, frame.far);
                const view_projection = math.mul(view, projection);
                for (0..8) |corner| {
                    const point = math.vec4(
                        if (corner & 1 == 0) box.min[0] else box.max[0],
                        if (corner & 2 == 0) box.min[1] else box.max[1],
                        if (corner & 4 == 0) box.min[2] else box.max[2],
                        1,
                    );
                    const clip = math.mul(point, view_projection);
                    try expect(clip[3] > 0);
                    const x = clip[0] / clip[3];
                    const y = clip[1] / clip[3];
                    const z = clip[2] / clip[3];
                    try expect(@abs(x) < 1 and @abs(y) < 1);
                    try expect(z > 0 and z < 1);
                    widest = @max(widest, @max(@abs(x), @abs(y)));
                }
            }
            try expect(widest > 0.75);
        }
    }
}

// ─── The numbers ────────────────────────────────────────────────────────────

test "render_asset: the numbers of the marked model, and why nothing was drawn without a renderer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    var result = try render(&fixture, .{ .file = "assets/marked.glb" });
    defer result.deinit();
    try expect(!result.ok);
    try expectContains(result.refused, "no renderer");
    try std.testing.expectEqualStrings("assets/marked.glb", result.file);
    try expectEqual(@as(usize, 0), result.paths.len);
    try expectNear(-0.5, result.bounds_min[0]);
    try expectNear(0, result.bounds_min[1]);
    try expectNear(-0.5, result.bounds_min[2]);
    try expectNear(1, result.bounds_max[0]);
    try expectNear(1.4, result.bounds_max[1]);
    try expectNear(1, result.bounds_max[2]);
    try expectNear(1.5, result.size[0]);
    try expectNear(1.4, result.size[1]);
    try expectNear(1.5, result.size[2]);
    try expectEqual(@as(u32, 4), result.primitives);
    try expectEqual(@as(u64, 48), result.triangles);
    try expectEqual(@as(u64, 96), result.vertices);
    try expectEqual(@as(usize, 4), result.materials.len);
    try std.testing.expectEqualStrings("Left", result.materials[1].name);
    try expectNear(1, result.materials[1].emissive[0]);
    try expectEqual(@as(usize, 0), result.skins.len);
    try expectEqual(@as(usize, 0), result.morphs.len);
    try expect(!result.import_applied);
}

test "render_asset: #Node measures only what that node places" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    var result = try render(&fixture, .{ .file = "assets/marked.glb#Left" });
    defer result.deinit();
    try expectNear(0.5, result.bounds_min[0]);
    try expectNear(1, result.bounds_max[0]);
    try expectNear(0.5, result.size[0]);
    try expectEqual(@as(u32, 1), result.primitives);
    try expectEqual(@as(u64, 12), result.triangles);
    try expectEqual(@as(usize, 1), result.materials.len);
    try std.testing.expectEqualStrings("Left", result.materials[0].name);
}

test "render_asset: the import settings are applied to the numbers, as to the picture" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    try fixture.write("assets/marked.glb.import.json", "{\"scale\": 0.5}");
    var result = try render(&fixture, .{ .file = "assets/marked.glb" });
    defer result.deinit();
    try expect(result.import_applied);
    try expectNear(0.75, result.size[0]);
    try expectNear(0.7, result.size[1]);
}

test "render_asset: a skinned file names its skin and clips, a morphed one its targets and default weights" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const walker = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(walker);
    try fixture.write("assets/walker.glb", walker);
    const morph = try anim_fixtures.morphGlb(allocator);
    defer allocator.free(morph);
    try fixture.write("assets/morph.glb", morph);

    var skinned = try render(&fixture, .{ .file = "assets/walker.glb" });
    defer skinned.deinit();
    try expectEqual(@as(usize, 1), skinned.skins.len);
    try expectEqual(@as(u32, 4), skinned.skins[0].joints);
    try expectEqual(@as(usize, 3), skinned.animations.len);
    try std.testing.expectEqualStrings("Idle", skinned.animations[0]);

    var morphed = try render(&fixture, .{ .file = "assets/morph.glb" });
    defer morphed.deinit();
    try expectEqual(@as(usize, 1), morphed.morphs.len);
    try expectEqual(@as(u32, 2), morphed.morphs[0].targets);
    try std.testing.expectEqualStrings("Grow", morphed.morphs[0].names[0]);
    try std.testing.expectEqualStrings("Lean", morphed.morphs[0].names[1]);
    try expectEqual(@as(usize, 2), morphed.morphs[0].default_weights.len);
    try expectNear(0, morphed.morphs[0].default_weights[0]);
}

test "render_asset: a clip by its name says how long it is and which moments its strip shows, a kept pose just one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    try fixture.write("assets/hero.glb", hero);
    try fixture.write("assets/hero.glb.poses.json", "{\"poses\": {\"Wave\": {\"LeftArm\": [0, 0, 60]}}}");
    try fixture.write("assets/stocky.glb.clips.json", "{\"assets/hero.glb\": {\"clips\": {\"Go\": \"Walk\"}}}");
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    try fixture.write("assets/stocky.glb", stocky);

    var walk = try render(&fixture, .{ .file = "assets/hero.glb", .clip = "Walk", .views = &.{"none"}, .turntable_frames = 5 });
    defer walk.deinit();
    try std.testing.expectEqualStrings("", walk.refused);
    try expect(walk.ok);
    var document: std.Io.Writer.Allocating = .init(allocator);
    defer document.deinit();
    var json: std.json.Stringify = .{ .writer = &document.writer };
    try asset_render_ops.writeJson(&json, &walk, .every);
    try expectContains(document.written(), "\"clip\":{\"name\":\"Walk\",\"seconds\":1,\"times\":[0,0.25,0.5,0.75,1]}");
    // The numbers stay the ones of the model at rest.
    var plain = try render(&fixture, .{ .file = "assets/hero.glb", .views = &.{"none"} });
    defer plain.deinit();
    try expect(plain.clip == null);
    try std.testing.expectEqualDeep(plain.size, walk.size);

    var wave = try render(&fixture, .{ .file = "assets/hero.glb", .clip = "Wave", .views = &.{"none"} });
    defer wave.deinit();
    try expectEqual(@as(usize, 1), wave.clip.?.times.len);
    // What the command prints of the two.
    document.clearRetainingCapacity();
    try walk.clip.?.writeText(&document.writer);
    try wave.clip.?.writeText(&document.writer);
    try std.testing.expectEqualStrings(
        \\Walk: 1.00 s, seen at 0.00 0.25 0.50 0.75 1.00
        \\Wave stands still: one picture a view
        \\
    , document.written());
    var borrowed = try render(&fixture, .{ .file = "assets/stocky.glb", .clip = "Go", .views = &.{"none"} });
    defer borrowed.deinit();
    try expectEqual(@as(usize, 8), borrowed.clip.?.times.len);

    const cases = [_]Refusal{
        .{ .request = .{ .file = "assets/hero.glb", .clip = "walk" }, .says = "assets/hero.glb has no clip \"walk\"; did you mean \"Walk\"?" },
        .{ .request = .{ .file = "assets/hero.glb", .clip = "Walk", .views = &.{ "left", "turntable" } }, .says = "a clip is seen from front, back, left, right, top and three_quarter" },
        .{ .request = .{ .file = "assets/hero.glb#Tail", .clip = "Walk" }, .says = "no node called \"Tail\"" },
        .{ .request = .{ .file = "assets/hero.glb", .clip = "Walk", .turntable_frames = 72 }, .says = "72 pictures of a clip from 2 views are too many at once (at most 88 in all)" },
    };
    for (cases) |case| {
        var refused = try render(&fixture, case.request);
        defer refused.deinit();
        try expect(!refused.ok);
        try expectContains(refused.refused, case.says);
    }
}

// ─── Refusals ───────────────────────────────────────────────────────────────

const Refusal = struct { request: api.RenderAssetRequest, says: []const u8 };

test "render_asset: a missing, foreign or hostile file, a bad view or size is a clear refusal" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    try fixture.write("assets/garbage.glb", "this is not a model at all, just words");
    // A GLB header that promises a JSON chunk far longer than the file.
    try fixture.write("assets/truncated.glb", &[_]u8{ 'g', 'l', 'T', 'F', 2, 0, 0, 0, 40, 0, 0, 0, 0xff, 0xff, 0xff, 0x7f, 'J', 'S', 'O', 'N', '{' });
    try fixture.write("art/tripo/job/model.glb", "elsewhere");
    try fixture.write("art/tripox/job/model.glb", "elsewhere");
    try fixture.write("art/model.glb", "elsewhere");
    try fixture.write("assets/notes.txt", "words");
    const cases = [_]Refusal{
        .{ .request = .{ .file = "assets/nothing_here.glb" }, .says = "does not exist" },
        // A Tripo job's own model is the one file outside assets/ it reads
        // (`assets/tripo_preview.zig`): this one is read, and is no model.
        .{ .request = .{ .file = "art/tripo/job/model.glb" }, .says = "not a model this engine reads" },
        .{ .request = .{ .file = "art/tripo/job/missing.glb" }, .says = "does not exist" },
        // Everything else outside assets/ is refused, and the refusal names
        // the one exception.
        .{ .request = .{ .file = "art/tripox/job/model.glb" }, .says = "under assets/" },
        .{ .request = .{ .file = "art/tripox/job/model.glb" }, .says = "art/tripo/<job>/" },
        .{ .request = .{ .file = "art/model.glb" }, .says = "under assets/" },
        .{ .request = .{ .file = "art/tripo/model.glb" }, .says = "under assets/" },
        .{ .request = .{ .file = "art/tripo/../../outside.glb" }, .says = "under assets/" },
        .{ .request = .{ .file = "art/tripo/job/front.png" }, .says = "under assets/" },
        .{ .request = .{ .file = "../outside.glb" }, .says = "under assets/" },
        .{ .request = .{ .file = "assets/../../outside.glb" }, .says = "under assets/" },
        .{ .request = .{ .file = "" }, .says = "under assets/" },
        .{ .request = .{ .file = "assets/notes.txt" }, .says = ".glb or .gltf" },
        .{ .request = .{ .file = "assets/garbage.glb" }, .says = "not a model this engine reads" },
        .{ .request = .{ .file = "assets/truncated.glb" }, .says = "not a model this engine reads" },
        .{ .request = .{ .file = "assets/marked.glb#Tail" }, .says = "no node called \"Tail\"" },
        .{ .request = .{ .file = "assets/marked.glb", .views = &.{ "front", "bottom" } }, .says = "no view is called bottom" },
        .{ .request = .{ .file = "assets/marked.glb", .width = 0 }, .says = "pixels a side" },
        .{ .request = .{ .file = "assets/marked.glb", .height = 9000 }, .says = "pixels a side" },
        .{ .request = .{ .file = "assets/marked.glb", .out_dir = "assets/views" }, .says = "under .zigame/" },
        .{ .request = .{ .file = "assets/marked.glb", .out_dir = ".zigame/../assets" }, .says = "under .zigame/" },
    };
    for (cases) |case| {
        var result = try render(&fixture, case.request);
        defer result.deinit();
        try expect(!result.ok);
        try expectContains(result.refused, case.says);
        try expectEqual(@as(usize, 0), result.paths.len);
    }
    // The node a refusal could not find is listed with the ones there are.
    var named = try render(&fixture, .{ .file = "assets/marked.glb#Tail" });
    defer named.deinit();
    try expectContains(named.refused, "Body, Left, Front, Top");
}

// ─── The contact sheet ──────────────────────────────────────────────────────

fn solid(alloc: std.mem.Allocator, width: u32, height: u32, color: [4]u8) ![]u8 {
    const pixels = try alloc.alloc(u8, width * height * 4);
    for (0..width * height) |index| @memcpy(pixels[index * 4 ..][0..4], &color);
    return pixels;
}

fn pixelAt(sheet: *const asset_render_ops.Sheet, x: u32, y: u32) [4]u8 {
    const at = (y * sheet.width + x) * 4;
    return sheet.pixels[at..][0..4].*;
}

test "render_asset: the contact sheet lays the pictures out in order, labelled, and shrinks a big one" {
    const red = try solid(allocator, 40, 40, .{ 255, 0, 0, 255 });
    defer allocator.free(red);
    const green = try solid(allocator, 40, 40, .{ 0, 255, 0, 255 });
    defer allocator.free(green);
    const blue = try solid(allocator, 40, 40, .{ 0, 0, 255, 255 });
    defer allocator.free(blue);
    const tiles = [_]asset_render_ops.Tile{
        .{ .pixels = red, .label = "front" },
        .{ .pixels = green, .label = "left" },
        .{ .pixels = blue, .label = "three_quarter" },
    };
    var sheet = try asset_render_ops.composeSheet(allocator, &tiles, 40, 40, 4096);
    defer sheet.deinit(allocator);
    // Three pictures: two columns, two rows, a gutter round each.
    const gutter = asset_render_ops.sheet_gutter;
    try expectEqual(@as(u32, 2), sheet.columns);
    try expectEqual(2 * 40 + 3 * gutter, sheet.width);
    try expectEqual(2 * 40 + 3 * gutter, sheet.height);
    // Bottom-right corner of each tile (clear of its label), in order.
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, &pixelAt(&sheet, gutter + 38, gutter + 38));
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixelAt(&sheet, 2 * gutter + 40 + 38, gutter + 38));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, &pixelAt(&sheet, gutter + 38, 2 * gutter + 40 + 38));
    // The label: white strokes in the tile's top-left corner.
    var white: usize = 0;
    for (gutter..gutter + 12) |y| {
        for (gutter..gutter + 30) |x| {
            const pixel = pixelAt(&sheet, @intCast(x), @intCast(y));
            if (pixel[0] == 255 and pixel[1] == 255 and pixel[2] == 255) white += 1;
        }
    }
    try expect(white > 10);

    // Past the longest side the pictures are shrunk by a whole factor.
    var small = try asset_render_ops.composeSheet(allocator, &tiles, 40, 40, 64);
    defer small.deinit(allocator);
    try expectEqual(@as(u32, 2), small.scale);
    try expectEqual(2 * 20 + 3 * gutter, small.width);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixelAt(&small, 2 * gutter + 20 + 18, gutter + 18));

    // Three in a row, and a place left empty.
    var rows = try asset_render_ops.Sheet.begin(allocator, 4, 40, 40, 4096, 3);
    defer rows.deinit(allocator);
    for ([_]usize{ 0, 2, 3 }, &tiles) |place, tile| rows.put(place, tile);
    try expectEqual(3 * 40 + 4 * gutter, rows.width);
    try expectEqual(2 * 40 + 3 * gutter, rows.height);
    try std.testing.expectEqualSlices(u8, &pixelAt(&rows, 0, 0), &pixelAt(&rows, 2 * gutter + 40 + 38, gutter + 38));
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, &pixelAt(&rows, 3 * gutter + 80 + 38, gutter + 38));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, &pixelAt(&rows, gutter + 38, 2 * gutter + 40 + 38));
}

/// A renderer that draws nothing: every picture is white.
const Blank = struct {
    var nothing: u8 = 0;
    const renderer = ops_mod.Renderer{ .ctx = &nothing, .vtable = &.{ .render = white } };

    fn white(_: *anyopaque, into: std.mem.Allocator, _: *const @import("../ecs/world.zig").World, _: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        const pixels = try into.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0xff);
        return pixels;
    }
};

test "render_asset has one picture in memory at a time, however many it draws" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    const session = fixture.session;
    session.setRenderer(Blank.renderer);
    defer session.setRenderer(null);
    const own = session.allocator;
    defer session.allocator = own;
    var counting = CountingAllocator{ .child = own };
    session.allocator = counting.allocator();
    const side = 256;
    var drawn = try render(&fixture, .{ .file = "assets/marked.glb", .views = &.{"turntable"}, .turntable_frames = 12, .width = side, .height = side });
    defer drawn.deinit();
    try expectEqual(@as(usize, 12), drawn.paths.len);
    // Twelve of them are the sheet, on which so many of this size are not
    // shrunk. The rest is the picture that is being drawn, and what a PNG takes.
    const picture = side * side * 4;
    const pictures = @as(f32, @floatFromInt(counting.peak_bytes)) / picture;
    std.debug.print("[render_asset] at most {d:.1} pictures in memory, the sheet of twelve among them\n", .{pictures});
    try expect(pictures < 18);
}

// ─── How much one call draws ────────────────────────────────────────────────

test "render_asset refuses more pixels than one call draws, and says what it does draw" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    var refused = try render(&fixture, .{ .file = "assets/marked.glb", .views = &.{ "turntable", "front" }, .turntable_frames = 72, .width = 8192, .height = 8192 });
    defer refused.deinit();
    try expect(!refused.ok);
    try expectContains(refused.refused, "73 pictures of 8192x8192");
    try expectContains(refused.refused, "16 or fewer at that size");
    try expectContains(refused.refused, "all 73 at 3835x3835 or smaller");
    // The numbers alone draw nothing, so no size is too much for them.
    var numbers = try render(&fixture, .{ .file = "assets/marked.glb", .views = &.{"none"}, .turntable_frames = 72, .width = 8192, .height = 8192 });
    defer numbers.deinit();
    try expect(numbers.ok);

    // What the refusal says to ask for is drawn, whichever of the two is asked for.
    for ([_][3]u32{ .{ 88, 8192, 8192 }, .{ 17, 8192, 8192 }, .{ 1152, 8192, 1 }, .{ 1152, 1920, 1080 }, .{ 78, 8192, 4320 }, .{ 16, 8192, 8192 }, .{ 14, 512, 512 } }) |case| {
        const count, const width, const height = case;
        const instead = asset_render_ops.tooMuch(count, width, height) orelse continue;
        try expect(instead.count >= 1 and instead.count < count);
        try expectEqual(null, asset_render_ops.tooMuch(instead.count, width, height));
        try expectEqual(null, asset_render_ops.tooMuch(count, instead.width, instead.height));
    }
    try expectEqual(null, asset_render_ops.tooMuch(16, 8192, 8192));
    try expect(asset_render_ops.tooMuch(17, 8192, 8192) != null);
}

/// A renderer that draws nothing and counts how many of its pictures are held at once.
const Painter = struct {
    held: usize = 0,
    most: usize = 0,
    drawn: usize = 0,
    const side = 64;

    fn paint(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = world;
        _ = camera;
        _ = time;
        const self: *Painter = @ptrCast(@alignCast(ctx));
        self.drawn += 1;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 200);
        return pixels;
    }

    /// The session's allocator with this one's eye on every block the size of a picture.
    fn watched(self: *Painter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *Painter = @ptrCast(@alignCast(ctx));
        if (len == side * side * 4) {
            self.held += 1;
            self.most = @max(self.most, self.held);
        }
        return allocator.rawAlloc(len, alignment, return_address);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *Painter = @ptrCast(@alignCast(ctx));
        if (memory.len == side * side * 4) self.held -= 1;
        allocator.rawFree(memory, alignment, return_address);
    }
};

test "render_asset holds one full picture at a time, however many it draws" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    var painter = Painter{};
    const own = fixture.session.allocator;
    fixture.session.renderer = .{ .ctx = &painter, .vtable = &.{ .render = Painter.paint } };
    fixture.session.allocator = painter.watched();
    defer {
        fixture.session.allocator = own;
        fixture.session.renderer = null;
    }
    var result = try render(&fixture, .{ .file = "assets/marked.glb", .turntable_frames = 20, .width = Painter.side, .height = Painter.side });
    defer result.deinit();
    try expect(result.ok);
    try expectEqual(@as(usize, 26), painter.drawn);
    try expectEqual(@as(usize, 1), painter.most);
    try expectEqual(@as(usize, 0), painter.held);
}

// ─── A Tripo job's own model ────────────────────────────────────────────────

test {
    // The rule `render_asset` and the renderer's cache share.
    _ = @import("../assets/tripo_preview.zig");
}

test "render_asset reads a Tripo job's own model before it is imported, and zigame check still calls it missing in a scene or a prefab" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const bytes = try markedGlb(&marked_parts);
    defer allocator.free(bytes);
    try fixture.write("art/tripo/hero/clean/hero.glb", bytes);

    // Read where it is: the numbers are the file's (no renderer here).
    var result = try render(&fixture, .{ .file = "art/tripo/hero/clean/hero.glb" });
    defer result.deinit();
    try expectContains(result.refused, "no renderer");
    try expectEqual(@as(u32, 4), result.primitives);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), result.size[0], 0.001);

    // A scene, and a prefab a scene places, that name it are told it is
    // missing: a game draws a model once `tripo_import` has brought it under
    // assets/, never from art/ (a packaged game has no art/).
    try fixture.write("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Camera", "components": {"Transform": {}, "Camera": {}}},
        \\{"id": 1, "name": "Hero", "components": {"Transform": {}, "MeshRenderer": {"mesh": "art/tripo/hero/clean/hero.glb"}}},
        \\{"id": 2, "name": "Placed", "parent": null, "prefab": "prefabs/hero.json", "components": {}}]}
    );
    try fixture.write("prefabs/hero.json",
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "HeroPrefab", "parent": null, "components": {"Transform": {}, "MeshRenderer": {"mesh": "art/tripo/hero/hero.glb"}}}]}
    );
    try fixture.write("art/tripo/hero/hero.glb", bytes);
    const diagnostics = try validate.validateProject(allocator, &fixture.session.project, &fixture.session.registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var missing: usize = 0;
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity != .err) continue;
        if (std.mem.indexOf(u8, diagnostic.message, "assets/art/tripo/hero/clean/hero.glb does not exist") != null) missing += 1;
        if (std.mem.indexOf(u8, diagnostic.message, "assets/art/tripo/hero/hero.glb does not exist") != null) missing += 1;
    }
    if (missing != 2) {
        for (diagnostics) |diagnostic| std.debug.print("{s}: {s}\n", .{ @tagName(diagnostic.severity), diagnostic.message });
        return error.TestUnexpectedResult;
    }
}

test "render_asset lists every #Node name and views=none inspects a model with no GPU" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeMarked();
    var result = try render(&fixture, .{ .file = "assets/marked.glb", .views = &.{"none"} });
    defer result.deinit();
    try expect(result.ok);
    try expectEqual(@as(usize, 0), result.refused.len);
    try expectEqual(@as(usize, 0), result.paths.len);
    try expectEqual(@as(usize, 4), result.nodes.len);
    try std.testing.expectEqualStrings("Body", result.nodes[0]);
    try std.testing.expectEqualStrings("Left", result.nodes[1]);
}

test "gltf_material: render_asset lists the looks a file offers" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const bytes = try material_fixture.glb(allocator, .{
        .head = "\"extensions\":{\"KHR_materials_variants\":{\"variants\":[{\"name\":\"Midnight\"},{\"name\":\"Beach\"}]}},",
    });
    defer allocator.free(bytes);
    try fixture.write("assets/shoe.glb", bytes);
    var result = try render(&fixture, .{ .file = "assets/shoe.glb", .views = &.{"none"} });
    defer result.deinit();
    try expectEqual(@as(usize, 2), result.variants.len);
    try std.testing.expectEqualStrings("Beach", result.variants[1]);

    // The project check names the ones there are when a scene asks for another.
    try fixture.write("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [
        \\{"id": 1, "name": "Right", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/shoe.glb", "variant": "beach"}}},
        \\{"id": 2, "name": "Wrong", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/shoe.glb", "variant": "Dusk"}}}]}
    );
    const diagnostics = try validate.validateProject(allocator, &fixture.session.project, &fixture.session.registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var said: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "variant") == null) continue;
        said += 1;
        try std.testing.expectEqualStrings("\"Wrong\" (id 2): mesh \"assets/shoe.glb\" has no variant named \"Dusk\" (it has Midnight, Beach); it draws the file's own look", diagnostic.message);
    }
    try expectEqual(@as(usize, 1), said);
}

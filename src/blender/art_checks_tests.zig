//! **The stage checks measure what they say** (docs/ASSETS.md → "The stage
//! checks"): meshes and rigs made with known faults, checked through the
//! engine's own op, and the numbers held to the faults.
//!
//! - `art_check_mesh` counts facing flips, open edges, edges on three or more
//!   faces and loose scraps, and reads a GLB's triangle fans back as the
//!   quads they were (glTF stores triangles only).
//! - `art_check_rig` bends every deforming bone of any skeleton (here 301
//!   joints) and finds a planted weight leak, drawn on its contact sheet.
//! - `blender_render`'s named views are each named for the side of the model
//!   they show, `left` its OWN left, none mirrored (CharLab's harness
//!   rendered "left" mirrored for many experiments).
//!
//! Each needs a REAL Blender and skips without one, as `made_art_tests.zig`
//! does; the params merge needs none.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const art_ops = @import("../ops/art_ops.zig");
const discover = @import("discover.zig");
const project_mod = @import("../project/project.zig");
const png = @import("../image/png.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// A project in a fresh temporary folder (no git).
const Scratch = struct {
    tmp: std.testing.TmpDir,
    project: []u8,

    fn init(name: []const u8) !Scratch {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const project = try std.fs.path.join(allocator, &.{ buffer[0..length], name });
        errdefer allocator.free(project);
        var made = try project_mod.Project.createWithOptions(allocator, project, "empty", name, .{ .git = false });
        made.deinit();
        return .{ .tmp = tmp, .project = project };
    }

    fn deinit(self: *Scratch) void {
        allocator.free(self.project);
        self.tmp.cleanup();
    }

    fn read(self: *const Scratch, relative: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.project, relative });
        defer allocator.free(path);
        return Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20));
    }
};

/// A real Blender, or skip (the swarmling's and the made art's rule).
fn requireBlender() !void {
    var env = try discover.ProcessEnv.init(allocator);
    defer env.deinit();
    var found = (try discover.find(allocator, io, env.env())) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
}

fn openReal(scratch: *const Scratch) !*Session {
    const session = try Session.open(allocator, io, scratch.project);
    errdefer session.deinit();
    try session.loadDefaultScene();
    session.blender_host = .{ .synchronous_exports = true };
    return session;
}

/// Run `script` into `file` (made and saved), or fail with what Blender said.
fn build(ops: api.Ops, script: []const u8, params: []const u8, file: []const u8) !void {
    var built = try ops.blenderRun(allocator, .{ .script = script, .params_json = params, .file = file, .background = true });
    defer built.deinit();
    if (!built.ok) std.debug.print("building {s} failed (exit {d}): {s}\n{s}\n{s}\n", .{ file, built.exit_code, built.refused, built.stdout, built.stderr });
    try expect(built.ok);
}

/// A JSON number as f64 (0 for anything else).
fn number(value: ?std.json.Value) f64 {
    const known = value orelse return 0;
    return switch (known) {
        .integer => |int| @floatFromInt(int),
        .float => |float| float,
        else => 0,
    };
}

/// The value at a dotted path of an object ("topology.facing_flips").
fn at(root: std.json.Value, path: []const u8) ?std.json.Value {
    var value = root;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |key| {
        if (value != .object) return null;
        value = value.object.get(key) orelse return null;
    }
    return value;
}

fn expectNumber(report: std.json.Value, path: []const u8, expected: f64) !void {
    const actual = at(report, path) orelse {
        std.debug.print("no {s} in the report\n", .{path});
        return error.TestExpectedEqual;
    };
    if (number(actual) != expected) std.debug.print("{s}: {d}, expected {d}\n", .{ path, number(actual), expected });
    try expectEqual(expected, number(actual));
}

fn findingWith(result: *const api.ArtCheckResult, severity: anytype, words: []const u8) bool {
    for (result.findings) |finding| {
        if (finding.severity == severity and std.mem.indexOf(u8, finding.message, words) != null) return true;
    }
    return false;
}

fn printFindings(result: *const api.ArtCheckResult) void {
    for (result.findings) |finding| std.debug.print("  {s}: {s}\n", .{ @tagName(finding.severity), finding.message });
}

// ─── The params merge (no Blender) ───────────────────────────────────────

test "art_checks: a check's params are merged over its request's fields, and refused when they are not an object" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const merged = switch (try art_ops.checkParams(scratch, .{ .file = "art/x.blend", .object = "Hero", .params_json = "{\"angle\": 45, \"render_poses\": false}" })) {
        .ok => |text| text,
        .refused => |words| {
            std.debug.print("refused: {s}\n", .{words});
            return error.TestUnexpectedResult;
        },
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, scratch, merged, .{});
    try expectEqualStrings("Hero", parsed.value.object.get("object").?.string);
    try expectEqual(@as(f64, 20000), number(parsed.value.object.get("triangle_budget")));
    try expectEqual(@as(f64, 45), number(parsed.value.object.get("angle")));
    // The params win over a field's default.
    try expect(!parsed.value.object.get("render_poses").?.bool);
    try expect(try art_ops.checkParams(scratch, .{ .file = "art/x.blend", .params_json = "[1, 2]" }) == .refused);
    try expect(try art_ops.checkParams(scratch, .{ .file = "art/x.blend", .params_json = "{not json" }) == .refused);
}

// ─── art_check_mesh ──────────────────────────────────────────────────────

/// A closed subdivided cube with four faults: one face wound backwards, one
/// deleted (a hole), a fin on an edge (three faces there) and a stray
/// triangle beside it (a scrap).
const faults_script =
    \\import bpy
    \\import bmesh
    \\
    \\for obj in list(bpy.data.objects):
    \\    bpy.data.objects.remove(obj)
    \\bm = bmesh.new()
    \\bmesh.ops.create_cube(bm, size=1.0)
    \\bmesh.ops.subdivide_edges(bm, edges=bm.edges[:], cuts=3, use_grid_fill=True)
    \\bm.faces.ensure_lookup_table()
    \\first = bm.faces[0]
    \\start = first.calc_center_median()
    \\far = max(bm.faces, key=lambda face: (face.calc_center_median() - start).length)
    \\near = set(first.verts) | set(far.verts)
    \\bmesh.ops.reverse_faces(bm, faces=[first])
    \\bmesh.ops.delete(bm, geom=[far], context="FACES_ONLY")
    \\edge = next(edge for edge in bm.edges if len(edge.link_faces) == 2 and not (set(edge.verts) & near)
    \\            and not any(set(face.verts) & near for face in edge.link_faces))
    \\a, b = edge.verts
    \\inner = [bm.verts.new(vert.co * 0.6) for vert in (a, b)]
    \\bm.faces.new((a, b, inner[1], inner[0]))
    \\scrap = [bm.verts.new(co) for co in ((3.0, 0.0, 0.0), (3.2, 0.0, 0.0), (3.0, 0.2, 0.0))]
    \\bm.faces.new(scrap)
    \\mesh = bpy.data.meshes.new("Faulty")
    \\bm.to_mesh(mesh)
    \\bm.free()
    \\bpy.context.scene.collection.objects.link(bpy.data.objects.new("Faulty", mesh))
    \\zigame.result({"ok": True, "faces": len(mesh.polygons)})
;

test "art_checks: art_check_mesh counts facing flips, open edges, edges on three faces and loose scraps, and finds them" {
    try requireBlender();
    var scratch = try Scratch.init("faults");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();
    try build(ops, faults_script, "{}", "art/faulty.blend");

    var checked = try ops.artCheck(allocator, .mesh, .{ .file = "art/faulty.blend" });
    defer checked.deinit();
    std.debug.print("\nfaulty mesh: {s}\n", .{checked.report_json});
    printFindings(&checked);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
    defer parsed.deinit();
    const report = parsed.value;
    // The backwards quad disagrees with its four neighbours; the hole's four
    // edges, the fin's three and the scrap's three are open; the fin's root
    // edge has three faces; the fin and the scrap are pieces of one polygon.
    try expectNumber(report, "topology.facing_flips", 4);
    try expectNumber(report, "topology.open_edges", 10);
    try expectNumber(report, "topology.edges_on_3_or_more_faces", 1);
    try expectNumber(report, "topology.pieces", 3);
    try expectNumber(report, "topology.scraps", 2);
    try expectNumber(report, "non_manifold_edges", 11);
    try expectEqualStrings("faces", (at(report, "topology.read_from") orelse return error.TestUnexpectedResult).string);
    try expect(!checked.ok);
    try expect(findingWith(&checked, .err, "10 open"));
    try expect(findingWith(&checked, .warn, "wind opposite ways"));
    try expect(findingWith(&checked, .warn, "2 loose scraps"));
}

/// A GLB as a generator writes one: every quad of a subdivided cube as two
/// triangles fanned from its first corner, each quad with its own four
/// vertices (split, as UV seams split them); imported, so the file holds only
/// triangles.
const fans_script =
    \\import json
    \\import os
    \\import struct
    \\import bpy
    \\import bmesh
    \\
    \\for obj in list(bpy.data.objects):
    \\    bpy.data.objects.remove(obj)
    \\bm = bmesh.new()
    \\bmesh.ops.create_cube(bm, size=1.0)
    \\bmesh.ops.subdivide_edges(bm, edges=bm.edges[:], cuts=3, use_grid_fill=True)
    \\positions = []
    \\indices = []
    \\for face in bm.faces:
    \\    base = len(positions)
    \\    # glTF is Y up; the importer turns it back to Blender's Z up.
    \\    positions.extend((vert.co.x, vert.co.z, -vert.co.y) for vert in face.verts)
    \\    indices.extend((base, base + 1, base + 2, base, base + 2, base + 3))
    \\quads = len(bm.faces)
    \\bm.free()
    \\points = b"".join(struct.pack("<3f", *point) for point in positions)
    \\corners = struct.pack("<%dI" % len(indices), *indices)
    \\document = {
    \\    "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "name": "Fans"}],
    \\    "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
    \\    "buffers": [{"byteLength": len(points) + len(corners)}],
    \\    "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": len(points)},
    \\                    {"buffer": 0, "byteOffset": len(points), "byteLength": len(corners)}],
    \\    "accessors": [{"bufferView": 0, "componentType": 5126, "count": len(positions), "type": "VEC3",
    \\                   "min": [min(p[i] for p in positions) for i in range(3)], "max": [max(p[i] for p in positions) for i in range(3)]},
    \\                  {"bufferView": 1, "componentType": 5125, "count": len(indices), "type": "SCALAR"}],
    \\}
    \\text = json.dumps(document).encode()
    \\text += b" " * (-len(text) % 4)
    \\binary = points + corners
    \\path = os.path.join(zigame.out, "fans.glb")
    \\with open(path, "wb") as handle:
    \\    handle.write(struct.pack("<4sII", b"glTF", 2, 12 + 8 + len(text) + 8 + len(binary)))
    \\    handle.write(struct.pack("<I4s", len(text), b"JSON") + text)
    \\    handle.write(struct.pack("<I4s", len(binary), b"BIN\x00") + binary)
    \\bpy.ops.import_scene.gltf(filepath=path)
    \\mesh = next(obj for obj in bpy.data.objects if obj.type == "MESH").data
    \\zigame.result({"ok": True, "quads": quads, "vertices": len(mesh.vertices), "polygons": len(mesh.polygons)})
;

test "art_checks: art_check_mesh reads a GLB's triangle fans back as the quads they were, welded across its split vertices" {
    try requireBlender();
    var scratch = try Scratch.init("fans");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();
    try build(ops, fans_script, "{}", "art/fans.blend");

    var checked = try ops.artCheck(allocator, .mesh, .{ .file = "art/fans.blend" });
    defer checked.deinit();
    std.debug.print("\nfans: {s}\n", .{checked.report_json});
    printFindings(&checked);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
    defer parsed.deinit();
    const report = parsed.value;
    // 192 triangles, every second one continuing a fan: 96 quads, one closed
    // piece once 384 split corners weld to the cube's 98 vertices, every
    // inner vertex but the 8 corners meeting 4 edges.
    try expectNumber(report, "triangles", 192);
    try expectEqualStrings("triangle_fans", (at(report, "topology.read_from") orelse return error.TestUnexpectedResult).string);
    try expectNumber(report, "topology.polygons", 96);
    try expectNumber(report, "topology.quad_share", 1);
    try expectNumber(report, "topology.welded_vertices", 384 - 98);
    try expectNumber(report, "topology.open_edges", 0);
    try expectNumber(report, "topology.facing_flips", 0);
    try expectNumber(report, "topology.pieces", 1);
    try expectNumber(report, "topology.regular_valence", 4);
    try expectNumber(report, "topology.regular_share", 0.9184);
    try expectNumber(report, "non_manifold_edges", 0);
    try expectNumber(report, "loose_parts", 1);

    // Read as the faces Blender holds, the same file is 96 islands of two
    // triangles each, every edge open: the reading is the difference.
    var faces = try ops.artCheck(allocator, .mesh, .{ .file = "art/fans.blend", .params_json = "{\"polygons\": \"faces\"}" });
    defer faces.deinit();
    const as_faces = try std.json.parseFromSlice(std.json.Value, allocator, faces.report_json, .{});
    defer as_faces.deinit();
    try expectEqualStrings("faces", (at(as_faces.value, "topology.read_from") orelse return error.TestUnexpectedResult).string);
    try expectNumber(as_faces.value, "topology.quad_share", 0);
    try expectNumber(as_faces.value, "topology.open_edges", 384);
    try expect(!faces.ok);
}

// ─── art_check_rig ───────────────────────────────────────────────────────

/// A 301-joint creature: a body and 12 tentacles of 25 bones, skinned with
/// smooth blends at every joint. `leak` plants a fifth of tentacle 0's tip's
/// weight on the middle of tentacle 6, across the body (a hand's weight on a
/// thigh).
const many_script =
    \\import math
    \\import bpy
    \\import bmesh
    \\from mathutils import Vector
    \\
    \\for obj in list(bpy.data.objects):
    \\    bpy.data.objects.remove(obj)
    \\legs, segments, length, centre = 12, 25, 0.04, Vector((0.0, 0.0, 0.5))
    \\data = bpy.data.armatures.new("Many")
    \\rig = bpy.data.objects.new("Many", data)
    \\bpy.context.scene.collection.objects.link(rig)
    \\bpy.context.view_layer.objects.active = rig
    \\bpy.ops.object.mode_set(mode="EDIT")
    \\root = data.edit_bones.new("root")
    \\root.head, root.tail = centre, centre + Vector((0.0, 0.0, 0.2))
    \\names = ["root"]
    \\directions = []
    \\for leg in range(legs):
    \\    angle = 2.0 * math.pi * leg / legs
    \\    direction = Vector((math.cos(angle), math.sin(angle), 0.0))
    \\    directions.append(direction)
    \\    parent = root
    \\    for index in range(segments):
    \\        bone = data.edit_bones.new("t%02d_%02d" % (leg, index))
    \\        bone.head = centre + direction * (0.1 + index * length)
    \\        bone.tail = centre + direction * (0.1 + (index + 1) * length)
    \\        bone.parent = parent
    \\        bone.use_connect = index > 0
    \\        parent = bone
    \\        names.append(bone.name)
    \\bpy.ops.object.mode_set(mode="OBJECT")
    \\group = {name: index for index, name in enumerate(names)}
    \\
    \\bm = bmesh.new()
    \\deform = bm.verts.layers.deform.verify()
    \\bmesh.ops.create_uvsphere(bm, u_segments=24, v_segments=12, radius=0.1)
    \\bmesh.ops.translate(bm, verts=bm.verts, vec=centre)
    \\for vert in bm.verts:
    \\    vert[deform][group["root"]] = 1.0
    \\leak = bool(zigame.params.get("leak", False))
    \\planted = 0
    \\ring_count, per_bone = 10, 3
    \\for leg, direction in enumerate(directions):
    \\    side = direction.cross(Vector((0.0, 0.0, 1.0)))
    \\    rings = []
    \\    for step in range(segments * per_bone + 1):
    \\        u = step / per_bone
    \\        radius = 0.022 - 0.014 * u / segments
    \\        ring = []
    \\        for k in range(ring_count):
    \\            a = 2.0 * math.pi * k / ring_count
    \\            vert = bm.verts.new(centre + direction * (0.1 + u * length) + (side * math.cos(a) + Vector((0.0, 0.0, 1.0)) * math.sin(a)) * radius)
    \\            joint = int(round(u))
    \\            near = u - joint
    \\            if joint == 0:
    \\                owned = [("t%02d_00" % leg, 1.0)]
    \\            elif joint < segments and abs(near) < 0.5:
    \\                owned = [("t%02d_%02d" % (leg, joint), 0.5 + near), ("t%02d_%02d" % (leg, joint - 1), 0.5 - near)]
    \\            else:
    \\                owned = [("t%02d_%02d" % (leg, min(int(u), segments - 1)), 1.0)]
    \\            if leak and leg == 6 and 5 <= u <= 17:
    \\                owned = [(name, weight * 0.8) for name, weight in owned] + [("t00_24", 0.2)]
    \\                planted += 1
    \\            for name, weight in owned:
    \\                if weight > 0.0:
    \\                    vert[deform][group[name]] = weight
    \\            ring.append(vert)
    \\        rings.append(ring)
    \\    for a, b in zip(rings, rings[1:]):
    \\        for k in range(ring_count):
    \\            bm.faces.new((a[k], a[(k + 1) % ring_count], b[(k + 1) % ring_count], b[k]))
    \\    bm.faces.new(list(reversed(rings[-1])))
    \\mesh = bpy.data.meshes.new("ManySkin")
    \\bm.to_mesh(mesh)
    \\bm.free()
    \\skin = bpy.data.objects.new("ManySkin", mesh)
    \\bpy.context.scene.collection.objects.link(skin)
    \\for name in names:
    \\    skin.vertex_groups.new(name=name)
    \\skin.parent = rig
    \\skin.modifiers.new("Armature", "ARMATURE").object = rig
    \\zigame.result({"ok": True, "bones": len(data.bones), "vertices": len(mesh.vertices), "planted": planted})
;

/// The pixels of `image` that are mostly one channel (0 red, 1 green, 2
/// blue): how many, and their mean position over the picture's size (0..1).
const Spot = struct { count: usize = 0, x: f64 = 0, y: f64 = 0 };

fn spot(image: anytype, channel: usize) Spot {
    var found: Spot = .{};
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const pixel = image.rgba[(y * image.width + x) * 4 ..][0..4];
            const own: f64 = @floatFromInt(pixel[channel]);
            const other: f64 = @floatFromInt(@max(pixel[(channel + 1) % 3], pixel[(channel + 2) % 3]));
            if (own > 90 and own > other * 1.8) {
                found.count += 1;
                sum_x += @floatFromInt(x);
                sum_y += @floatFromInt(y);
            }
        }
    }
    if (found.count > 0) {
        const count: f64 = @floatFromInt(found.count);
        found.x = sum_x / count / @as(f64, @floatFromInt(image.width));
        found.y = sum_y / count / @as(f64, @floatFromInt(image.height));
    }
    return found;
}

test "art_checks: art_check_rig bends every deforming bone of a 301-joint creature, clean; a planted weight leak is found and drawn" {
    try requireBlender();
    var scratch = try Scratch.init("many");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();
    try build(ops, many_script, "{}", "art/many.blend");
    try build(ops, many_script, "{\"leak\": true}", "art/leaky.blend");

    // Clean: every bone bent on its three axes both ways, nothing found.
    {
        var checked = try ops.artCheck(allocator, .rig, .{ .file = "art/many.blend", .render_poses = false });
        defer checked.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
        defer parsed.deinit();
        const sweep = at(parsed.value, "sweep") orelse return error.TestUnexpectedResult;
        std.debug.print("\n301 joints: {d} bones bent, {d} poses in {d} s\n", .{ number(at(sweep, "bones_bent")), number(at(sweep, "poses")), number(at(sweep, "seconds")) });
        printFindings(&checked);
        try expect(checked.ok);
        try expectNumber(parsed.value, "deform_bones", 301);
        try expectNumber(sweep, "bones_bent", 301);
        try expectNumber(sweep, "poses", 6 * 301);
        try expectNumber(sweep, "poses_leaking", 0);
        try expectNumber(sweep, "poses_folding", 0);
        try expectEqual(@as(usize, 0), checked.findings.len);
    }
    // The leak: tentacle 6's middle follows tentacle 0's tip across the body.
    var checked = try ops.artCheck(allocator, .rig, .{ .file = "art/leaky.blend" });
    defer checked.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
    defer parsed.deinit();
    const sweep = at(parsed.value, "sweep") orelse return error.TestUnexpectedResult;
    std.debug.print("leaky: {d} poses leaking, most {d} of the skin\n", .{ number(at(sweep, "poses_leaking")), number(at(sweep, "most_leak_share")) });
    printFindings(&checked);
    try expect(number(at(sweep, "poses_leaking")) > 0);
    try expect(number(at(sweep, "most_leak_share")) > 0.02);
    try expect(findingWith(&checked, .warn, "weights leak"));
    try expect(findingWith(&checked, .warn, "t00_"));

    // The contact sheet: the sheet first, then each worst pose; its top-left
    // tile IS the worst pose (Blender's pixels run bottom row first, and a
    // sheet composed without minding it comes out upside down) ...
    try expectEqual(@as(usize, 7), checked.renders.len);
    try expect(std.mem.endsWith(u8, checked.renders[0], "worst_poses.png"));
    try expect(std.mem.endsWith(u8, checked.renders[1], "worst_1.png"));
    const sheet_bytes = try scratch.read(checked.renders[0]);
    defer allocator.free(sheet_bytes);
    var sheet = try png.decode(allocator, sheet_bytes);
    defer sheet.deinit(allocator);
    const tile_bytes = try scratch.read(checked.renders[1]);
    defer allocator.free(tile_bytes);
    var tile = try png.decode(allocator, tile_bytes);
    defer tile.deinit(allocator);
    try expectEqual(tile.width * 3, sheet.width);
    try expectEqual(tile.height * 2, sheet.height);
    var differ: usize = 0;
    for (0..tile.height) |y| {
        for (0..tile.width) |x| {
            const want = tile.rgba[(y * tile.width + x) * 4 ..][0..3];
            const got = sheet.rgba[(y * sheet.width + x) * 4 ..][0..3];
            for (want, got) |a, b| {
                if (@abs(@as(i32, a) - @as(i32, b)) > 2) differ += 1;
            }
        }
    }
    if (differ > 0) std.debug.print("the sheet's top-left tile differs from worst_1.png in {d} channels\n", .{differ});
    try expectEqual(@as(usize, 0), differ);
    // ... and the leak is drawn in red where the camera sees it.
    const red = spot(tile, 0);
    std.debug.print("worst_1.png: {d} red pixels\n", .{red.count});
    try expect(red.count > 50);
}

// ─── blender_render's named views ────────────────────────────────────────

/// A grey cube with a marker on three sides: green at -Y (the front, where
/// a model faces), red at +X (so on the model's OWN left), blue on top.
const marked_script =
    \\import bpy
    \\
    \\for obj in list(bpy.data.objects):
    \\    if obj.type == "MESH":
    \\        bpy.data.objects.remove(obj)
    \\def block(name, centre, size, colour):
    \\    bpy.ops.mesh.primitive_cube_add(size=size, location=centre)
    \\    obj = bpy.context.active_object
    \\    obj.name = name
    \\    material = bpy.data.materials.new(name)
    \\    material.diffuse_color = colour
    \\    obj.data.materials.append(material)
    \\block("Body", (0.0, 0.0, 0.0), 1.0, (0.5, 0.5, 0.5, 1.0))
    \\block("Red", (0.6, 0.0, 0.0), 0.4, (1.0, 0.0, 0.0, 1.0))
    \\block("Green", (0.0, -0.6, 0.0), 0.4, (0.0, 1.0, 0.0, 1.0))
    \\block("Blue", (0.0, 0.0, 0.6), 0.4, (0.0, 0.0, 1.0, 1.0))
    \\zigame.result({"ok": True})
;

test "art_checks: blender_render's named views each show the side of the model they name, its own left included" {
    try requireBlender();
    var scratch = try Scratch.init("views");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();
    try build(ops, marked_script, "{}", "art/marked.blend");
    const asked = [_][]const u8{ "front", "back", "left", "right", "top", "three_quarter", "turntable" };
    var rendered = try ops.blenderRender(allocator, .{ .file = "art/marked.blend", .views = &asked, .turntable_frames = 4, .width = 128, .height = 128 });
    defer rendered.deinit();
    if (!rendered.ok) std.debug.print("render failed: {s}\n{s}\n", .{ rendered.refused, rendered.stderr });
    try expect(rendered.ok);
    // A turntable turns from the front toward the model's own left: its four
    // frames are front, left, back and right.
    const views = [_][]const u8{ "front", "back", "left", "right", "top", "three_quarter", "turntable_00", "turntable_01", "turntable_02", "turntable_03" };
    try expectEqual(views.len, rendered.paths.len);

    // Where each marker lands (x right, y down, 0..1), or null when hidden.
    // A view is named for the side of the model it shows: `left` looks at
    // its own left (+X; Blender's Left view, from -X, shows its right),
    // `right` at its own right, `top` down with its front at the bottom.
    const Expect = struct { red: ?[2]i8, green: ?[2]i8 };
    // -1 is left of (or above) the middle, 1 right of (or below) it, 0 near it.
    const expected = [_]Expect{
        .{ .red = .{ 1, 0 }, .green = .{ 0, 0 } }, // front: its own left on the right
        .{ .red = .{ -1, 0 }, .green = null }, // back: its left on the left, the front hidden
        .{ .red = .{ 0, 0 }, .green = .{ -1, 0 } }, // left: its own left face on, the front to the left
        .{ .red = null, .green = .{ 1, 0 } }, // right: its own right, the left hidden, the front to the right
        .{ .red = .{ 1, 0 }, .green = .{ 0, 1 } }, // top: its left on the right, the front at the bottom
        .{ .red = .{ 1, 0 }, .green = .{ -1, 0 } }, // three_quarter: the front and its own left
        .{ .red = .{ 1, 0 }, .green = .{ 0, 0 } }, // turntable_00: the front
        .{ .red = .{ 0, 0 }, .green = .{ -1, 0 } }, // turntable_01: its own left
        .{ .red = .{ -1, 0 }, .green = null }, // turntable_02: the back
        .{ .red = null, .green = .{ 1, 0 } }, // turntable_03: its own right
    };
    for (views, rendered.paths, expected) |view, path, want| {
        const bytes = try scratch.read(path);
        defer allocator.free(bytes);
        var image = try png.decode(allocator, bytes);
        defer image.deinit(allocator);
        const red = spot(image, 0);
        const green = spot(image, 1);
        const blue = spot(image, 2);
        std.debug.print("{s}: red {d} at ({d:.2}, {d:.2}), green {d} at ({d:.2}, {d:.2}), blue {d} at ({d:.2}, {d:.2})\n", .{ view, red.count, red.x, red.y, green.count, green.x, green.y, blue.count, blue.x, blue.y });
        // The top marker is always seen, and above the middle unless seen
        // from straight above.
        try expect(blue.count > 20);
        if (!std.mem.eql(u8, view, "top")) try expect(blue.y < 0.45);
        inline for (.{ .{ "red", 0 }, .{ "green", 1 } }) |marker| {
            const found = if (marker[1] == 0) red else green;
            const place = if (marker[1] == 0) want.red else want.green;
            if (place) |where| {
                if (found.count <= 20) std.debug.print("{s}: the {s} marker is not seen\n", .{ view, marker[0] });
                try expect(found.count > 20);
                inline for (.{ 0, 1 }) |axis| {
                    const value = if (axis == 0) found.x else found.y;
                    switch (where[axis]) {
                        -1 => try expect(value < 0.42),
                        1 => try expect(value > 0.58),
                        else => try expect(value > 0.3 and value < 0.7),
                    }
                }
            } else {
                if (found.count > 20) std.debug.print("{s}: the {s} marker should be hidden\n", .{ view, marker[0] });
                try expect(found.count <= 20);
            }
        }
    }
}

//! **Art made to a bar** (docs/ASSETS.md → "Made to a bar"): the creature
//! stage and the prop stages, through the engine's own doors.
//!
//! With the fake Blender (`ops/gate23/fixture.zig`): every one of the stages
//! runs headless with its parameters reaching the job.
//!
//! With a REAL Blender (skipped when none is found, like the swarmling's
//! test): the fox and the fox kid from their descriptions, and every prop,
//! each built headless, checked by the three stage checks (green: ok, and
//! nothing found worse than an info), exported and read back by the engine's
//! loader, rendered — and held to what can be measured of the bar: the
//! triangle budget, a smooth surface (no faceted normals: the exported mesh
//! is welded, the face angles small), a silhouette that fills its outline at
//! the three-quarter view, the face's eyes, glints and nose and the ears and
//! tail present. The judgement is in the pictures; these keep the numbers
//! from sliding back.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const fixture = @import("../ops/gate23/fixture.zig");
const discover = @import("discover.zig");
const project_mod = @import("../project/project.zig");
const gltf = @import("../assets/gltf.zig");
const png = @import("../image/png.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The stages this file holds, in the order the art recipe names them.
const made_stages = [_][]const u8{ "creature", "rock", "island", "tree", "bush", "crystal", "lantern" };

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// A project in a fresh temporary folder (no git), and its absolute path.
const Scratch = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: []u8,

    fn init(name: []const u8) !Scratch {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const project = try std.fs.path.join(allocator, &.{ root, name });
        errdefer allocator.free(project);
        var made = try project_mod.Project.createWithOptions(allocator, project, "empty", name, .{ .git = false });
        made.deinit();
        return .{ .tmp = tmp, .root = root, .project = project };
    }

    fn deinit(self: *Scratch) void {
        allocator.free(self.project);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn read(self: *const Scratch, relative: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.project, relative });
        defer allocator.free(path);
        return Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20));
    }
};

test "the made-to-a-bar stages run headless through the fake Blender, their parameters reaching the job" {
    var scratch = try Scratch.init("bar");
    defer scratch.deinit();
    const bin = try std.fs.path.join(allocator, &.{ scratch.root, "bin" });
    defer allocator.free(bin);
    const home = try std.fs.path.join(allocator, &.{ scratch.root, "home" });
    defer allocator.free(home);
    const tools = try std.fs.path.join(allocator, &.{ scratch.root, "tools" });
    defer allocator.free(tools);
    try Dir.cwd().createDirPath(io, home);
    const fake = try fixture.writeFakeBlender(allocator, bin, .{});
    defer allocator.free(fake);

    const session = try Session.open(allocator, io, scratch.project);
    defer session.deinit();
    try session.loadDefaultScene();
    session.blender_host = .{
        .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = tools },
        .synchronous_exports = true,
    };
    const ops = session.ops();
    {
        const blend = try std.fs.path.join(allocator, &.{ scratch.project, "art", "made.blend" });
        defer allocator.free(blend);
        try Dir.cwd().createDirPath(io, std.fs.path.dirname(blend).?);
        try Dir.cwd().writeFile(io, .{ .sub_path = blend, .data = "BLENDER-v502 (a stand-in)" });
    }
    for (made_stages) |stage| {
        // A stage refuses a key it does not take: a creature is described
        // and a lantern turned, neither seeded, so their 41 is another key.
        const params = if (std.mem.eql(u8, stage, "creature"))
            "{\"fps\": 41, \"name\": \"Made\"}"
        else if (std.mem.eql(u8, stage, "lantern"))
            "{\"ribs\": 41, \"name\": \"Made\"}"
        else
            "{\"seed\": 41, \"name\": \"Made\"}";
        var ran = try ops.blenderRun(allocator, .{ .stage = stage, .params_json = params, .file = "art/made.blend", .background = true });
        defer ran.deinit();
        if (!ran.ok) std.debug.print("{s}: {s} / {s}\n", .{ stage, ran.refused, ran.stderr });
        try expect(ran.ok);
        try expectEqualStrings(stage, ran.stage);
        try expectEqual(api.BlenderMode.background, ran.mode);
        // The fake echoes params.json: the description reached the stage.
        try expectContains(ran.result_json, "41");
        try expectContains(ran.result_json, "Made");
    }
}

// ─── With a real Blender ──────────────────────────────────────────────────

fn realBlender() !?discover.Found {
    var env = try discover.ProcessEnv.init(allocator);
    defer env.deinit();
    return discover.find(allocator, io, env.env());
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

/// The value at a dotted path of an object ("smoothness.p95_degrees").
fn at(root: std.json.Value, path: []const u8) ?std.json.Value {
    var value = root;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |key| {
        if (value != .object) return null;
        value = value.object.get(key) orelse return null;
    }
    return value;
}

/// What a stage's build must measure, at least.
const Bar = struct {
    budget: u32,
    /// The surface's smoothness: the 95th percentile of the angle between
    /// neighbouring faces (a stone's facets bend more than a sculpt).
    p95_degrees: f64,
    /// The silhouette at three-quarter: how much of its convex outline it
    /// fills (a stick figure is low, a ball is 1) ...
    solidity: [2]f64,
    /// ... and of the picture (it is framed, not lost in it).
    fill: f64 = 0.05,
    /// Closed pieces the mesh declares (eyes, berries, gems).
    parts: u32 = 1,
    /// Skinned, and its clips.
    skinned: bool = false,
    clips: u32 = 0,
    /// The exported mesh is welded (shaded smooth): fewer vertices than
    /// triangles. A gem's facets are flat on purpose.
    welded: bool = true,
    /// Its height over its widest side, at least: a floating island hangs
    /// deep, an inverted mountain, never a pancake on a few teeth.
    deep: f64 = 0,
};

/// The three stage checks on `file`: ok, and nothing found worse than an
/// info (a clip that runs in place is told as one: the game moves it).
fn expectGreen(ops: api.Ops, file: []const u8, bar: Bar) !void {
    inline for (.{ api.ArtCheckKind.mesh, api.ArtCheckKind.rig, api.ArtCheckKind.animation }) |kind| {
        var checked = try ops.artCheck(allocator, kind, .{ .file = file, .triangle_budget = bar.budget, .render_poses = false });
        defer checked.deinit();
        var worse: usize = 0;
        for (checked.findings) |finding| {
            if (finding.severity != .info) {
                worse += 1;
                std.debug.print("{s} {s} check: {s}: {s}\n", .{ file, @tagName(kind), @tagName(finding.severity), finding.message });
            }
        }
        if (!checked.ok) std.debug.print("{s} {s} check: {s}\n", .{ file, @tagName(kind), checked.report_json });
        try expect(checked.ok);
        try expectEqual(@as(usize, 0), worse);
        if (kind == .mesh) {
            try expectContains(checked.report_json, "\"non_manifold_edges\": 0");
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
            defer parsed.deinit();
            try expectEqual(@as(f64, @floatFromInt(bar.parts)), number(parsed.value.object.get("loose_parts")));
        }
        // The numbers the checks answer even when green (docs/ASSETS.md ->
        // "The stage checks"): no face wound inward, no stray scraps; every
        // deforming bone of a rig bent on its three axes both ways.
        const report = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
        defer report.deinit();
        if (kind == .mesh) {
            try expect(at(report.value, "topology.facing_flips") != null and at(report.value, "topology.scraps") != null);
            try expectEqual(@as(f64, 0), number(at(report.value, "topology.facing_flips")));
            try expectEqual(@as(f64, 0), number(at(report.value, "topology.scraps")));
        }
        if (kind == .rig) {
            if (at(report.value, "sweep")) |sweep| {
                try expect(number(at(sweep, "bones_bent")) > 0);
                try expectEqual(6 * number(at(sweep, "bones_bent")), number(at(sweep, "poses")));
            }
        }
    }
}

/// Build `stage` with `params` into `file`, hold the answer to `bar`, check
/// it green, export it and read it back, render it: answers the build's
/// JSON (the caller frees it).
fn makeToBar(scratch: *const Scratch, ops: api.Ops, stage: []const u8, params: []const u8, file: []const u8, bar: Bar) ![]u8 {
    var built = try ops.blenderRun(allocator, .{ .stage = stage, .params_json = params, .file = file, .background = true });
    defer built.deinit();
    if (!built.ok) std.debug.print("{s} failed (exit {d}):\n{s}\n{s}\n", .{ stage, built.exit_code, built.stdout, built.stderr });
    try expect(built.ok);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, built.result_json, .{});
    defer parsed.deinit();
    const answer = parsed.value;
    const triangles = number(at(answer, "triangles"));
    const p95 = number(at(answer, "smoothness.p95_degrees"));
    const solidity = number(at(answer, "silhouette.solidity"));
    const fill = number(at(answer, "silhouette.fill"));
    std.debug.print("\n{s} ({s}): {d} triangles, {d} vertices, p95 {d:.1} deg, silhouette solidity {d:.3} fill {d:.3}, {d} ms\n", .{ stage, file, triangles, number(at(answer, "vertices")), p95, solidity, fill, built.milliseconds });
    try expect(answer.object.get("ok").? == .bool and answer.object.get("ok").?.bool);
    try expect(triangles > 0 and triangles <= @as(f64, @floatFromInt(bar.budget)));
    try expect(p95 < bar.p95_degrees);
    try expect(solidity >= bar.solidity[0] and solidity <= bar.solidity[1]);
    try expect(fill >= bar.fill);
    try expectEqual(@as(f64, @floatFromInt(bar.parts)), number(at(answer, "parts")));
    if (bar.deep > 0) {
        // A prop answers its size; a creature does not (it answers its bones).
        const size = (at(answer, "size") orelse return error.TestUnexpectedResult).array.items;
        const deep = number(size[2]) / @max(number(size[0]), number(size[1]));
        if (deep < bar.deep) std.debug.print("{s}: {d:.2} deep of its width, under {d:.2}\n", .{ stage, deep, bar.deep });
        try expect(deep >= bar.deep);
    }

    try expectGreen(ops, file, bar);

    var exported = try ops.blenderExport(allocator, .{ .file = file });
    defer exported.deinit();
    if (!exported.ok) std.debug.print("export failed: {s}\n{s}\n", .{ exported.refused, exported.stderr });
    try expect(exported.ok);
    try expectEqual(@as(u32, if (bar.skinned) 1 else 0), exported.skins);
    try expectEqual(bar.clips, exported.animations);
    const bytes = try scratch.read(exported.asset_path);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    var vertices: usize = 0;
    var exported_triangles: usize = 0;
    for (model.primitives) |primitive| {
        vertices += primitive.mesh.vertices.len;
        exported_triangles += primitive.mesh.indices.len / 3;
        // Every primitive carries COLOR_0 (the outline's width reads its alpha).
        try expect(primitive.colors != null);
    }
    std.debug.print("  exported {s}: {d} primitives, {d} vertices, {d} triangles, {d} clips\n", .{ exported.asset_path, model.primitives.len, vertices, exported_triangles, model.animations.len });
    if (bar.welded) try expect(vertices < exported_triangles);

    var rendered = try ops.blenderRender(allocator, .{ .file = file, .views = &.{"three_quarter"}, .width = 256, .height = 256 });
    defer rendered.deinit();
    if (!rendered.ok) std.debug.print("render failed: {s}\n{s}\n", .{ rendered.refused, rendered.stderr });
    try expect(rendered.ok);
    try expectEqual(@as(usize, 1), rendered.paths.len);
    const picture = try scratch.read(rendered.paths[0]);
    defer allocator.free(picture);
    var image = try png.decode(allocator, picture);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 256), image.width);
    // The model is in the picture: pixels that are not the backdrop's.
    const backdrop = image.rgba[0..4];
    var covered: usize = 0;
    var pixel: usize = 0;
    while (pixel < image.rgba.len) : (pixel += 4) {
        if (!std.mem.eql(u8, image.rgba[pixel..][0..4], backdrop)) covered += 1;
    }
    try expect(covered * 20 > image.rgba.len / 4);
    return allocator.dupe(u8, built.result_json);
}

fn openReal(scratch: *const Scratch) !*Session {
    const session = try Session.open(allocator, io, scratch.project);
    errdefer session.deinit();
    try session.loadDefaultScene();
    session.blender_host = .{ .synchronous_exports = true };
    return session;
}

test "the fox from its description: a real Blender sculpts, rigs and animates it to the bar, every check green, exported with its clips and rendered" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init("fox");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    // Two eyes, two glints and a nose: six closed pieces with the body.
    const answer = try makeToBar(&scratch, ops, "creature", "{\"preset\": \"fox\"}", "art/fox.blend", .{
        .budget = 12000,
        .p95_degrees = 30,
        .solidity = .{ 0.6, 0.85 },
        .parts = 6,
        .skinned = true,
        .clips = 3,
    });
    defer allocator.free(answer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
    defer parsed.deinit();
    const fox = parsed.value;
    try expectEqual(@as(f64, 2), number(at(fox, "face.eyes")));
    try expectEqual(@as(f64, 2), number(at(fox, "face.glints")));
    try expectEqual(@as(f64, 1), number(at(fox, "face.nose")));
    try expectEqual(@as(f64, 2), number(at(fox, "ears")));
    try expect(at(fox, "tail").? == .bool and at(fox, "tail").?.bool);
    try expectEqual(@as(f64, 0), number(at(fox, "unweighted_vertices")));
    try expect(number(at(fox, "max_influences")) <= 4);
    // A sculpt, not a primitive: thousands of vertices, and none of the
    // mesh's faces bent like an eight-sided primitive's.
    const vertices = number(at(fox, "vertices"));
    try expect(vertices >= 4000 and vertices <= 7000);
}

test "the fox kid (a biped) from its description: every check green, a face, ears and a tail" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init("kit");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    const answer = try makeToBar(&scratch, ops, "creature", "{\"preset\": \"kit\"}", "art/kit.blend", .{
        .budget = 12000,
        .p95_degrees = 30,
        .solidity = .{ 0.6, 0.9 },
        .parts = 6,
        .skinned = true,
        .clips = 3,
    });
    defer allocator.free(answer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
    defer parsed.deinit();
    try expectEqualStrings("biped", at(parsed.value, "kind").?.string);
    try expectEqual(@as(f64, 2), number(at(parsed.value, "face.eyes")));
    try expectEqual(@as(f64, 2), number(at(parsed.value, "ears")));
    try expect(at(parsed.value, "tail").?.bool);
}

test "the fox kid with anime eyes and a chosen iris colour: twelve closed pieces, within budget, every check green" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init("kit-anime");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    // Body + two each of (eye, iris, pupil, glint, glint2) + nose = 12 pieces.
    const answer = try makeToBar(
        &scratch,
        ops,
        "creature",
        "{\"preset\": \"kit\", \"features\": {\"anime_eyes\": true}, \"palette\": {\"iris\": \"#3bc7b2\"}}",
        "art/kit_anime.blend",
        .{
            .budget = 12000,
            .p95_degrees = 30,
            .solidity = .{ 0.6, 0.9 },
            .parts = 12,
            .skinned = true,
            .clips = 3,
        },
    );
    defer allocator.free(answer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
    defer parsed.deinit();
    try expect(at(parsed.value, "face.anime_eyes").?.bool);
    try expectEqual(@as(f64, 2), number(at(parsed.value, "face.irises")));
    try expectEqual(@as(f64, 2), number(at(parsed.value, "face.pupils")));
    try expectEqual(@as(f64, 4), number(at(parsed.value, "face.glints")));
}

test "the props from their descriptions: a rock, a floating island, a tree and a pine, a bush, crystals and a lantern, each checked green, exported and rendered" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init("props");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    const Prop = struct { stage: []const u8, params: []const u8, file: []const u8, bar: Bar };
    const props = [_]Prop{
        // A stone's facets bend more than a sculpt's surface, by design.
        .{ .stage = "rock", .params = "{}", .file = "art/rock.blend", .bar = .{ .budget = 1500, .p95_degrees = 32, .solidity = .{ 0.9, 1.0 } } },
        .{ .stage = "island", .params = "{}", .file = "art/island.blend", .bar = .{ .budget = 4000, .p95_degrees = 30, .solidity = .{ 0.85, 1.0 }, .deep = 0.65 } },
        .{ .stage = "tree", .params = "{}", .file = "art/tree.blend", .bar = .{ .budget = 5000, .p95_degrees = 30, .solidity = .{ 0.65, 0.9 }, .skinned = true, .clips = 1 } },
        .{ .stage = "tree", .params = "{\"kind\": \"pine\", \"seed\": 2, \"name\": \"Pine\"}", .file = "art/pine.blend", .bar = .{ .budget = 5000, .p95_degrees = 70, .solidity = .{ 0.65, 0.95 }, .skinned = true, .clips = 1 } },
        .{ .stage = "bush", .params = "{}", .file = "art/bush.blend", .bar = .{ .budget = 3000, .p95_degrees = 34, .solidity = .{ 0.85, 1.0 }, .parts = 8 } },
        .{ .stage = "crystal", .params = "{}", .file = "art/crystal.blend", .bar = .{ .budget = 2000, .p95_degrees = 90, .solidity = .{ 0.4, 0.9 }, .parts = 6, .welded = false } },
        .{ .stage = "lantern", .params = "{}", .file = "art/lantern.blend", .bar = .{ .budget = 3000, .p95_degrees = 65, .solidity = .{ 0.6, 1.0 }, .parts = 5 } },
    };
    for (props) |prop| {
        const answer = try makeToBar(&scratch, ops, prop.stage, prop.params, prop.file, prop.bar);
        allocator.free(answer);
    }
}

// ─── Levels of detail: the `lods` stage (docs/ASSETS.md → "Levels of detail") ──

/// A two-part model for the `lods` stage: a UV-mapped ball in two materials
/// split along a wavy border, and a bevelled post (its modifier applied by the
/// stage) whose top cap is one wavy 48-sided face — a polygon that does not
/// lie in a plane, as Tripo's filled openings do. Saved to the file the run
/// names.
const lods_model_script =
    \\import bpy, math
    \\lib = zigame.lib
    \\lib.clear_scene()
    \\bpy.ops.mesh.primitive_uv_sphere_add(segments=64, ring_count=32, radius=0.5, location=(0, 0, 0.5))
    \\ball = bpy.context.active_object
    \\ball.name = "Ball"
    \\bpy.ops.object.shade_smooth()
    \\for name, rgb in (("Red", (0.8, 0.1, 0.1, 1)), ("Blue", (0.1, 0.2, 0.8, 1))):
    \\    material = bpy.data.materials.new(name)
    \\    material.diffuse_color = rgb
    \\    ball.data.materials.append(material)
    \\for poly in ball.data.polygons:
    \\    poly.material_index = 1 if poly.center.z > 0.5 + 0.1 * math.sin(poly.center.x * 12) else 0
    \\def unwrap():
    \\    bpy.ops.object.mode_set(mode="EDIT")
    \\    bpy.ops.mesh.select_all(action="SELECT")
    \\    bpy.ops.uv.smart_project(angle_limit=math.radians(66), island_margin=0.02)
    \\    bpy.ops.object.mode_set(mode="OBJECT")
    \\unwrap()
    \\bpy.ops.mesh.primitive_cylinder_add(vertices=48, radius=0.15, depth=0.6, location=(0.8, 0, 0.3))
    \\post = bpy.context.active_object
    \\post.name = "Post"
    \\for vertex in post.data.vertices:
    \\    if vertex.co.z > 0:
    \\        vertex.co.z += 0.03 * math.sin(6 * math.atan2(vertex.co.y, vertex.co.x))
    \\bevel = post.modifiers.new("Bevel", "BEVEL")
    \\bevel.width = 0.02
    \\bevel.segments = 4
    \\post.data.materials.append(bpy.data.materials["Red"])
    \\unwrap()
    \\zigame.result({"ok": True})
;

test "the lods stage runs headless through the fake Blender, its view and levels reaching the job" {
    var scratch = try Scratch.init("lods");
    defer scratch.deinit();
    const bin = try std.fs.path.join(allocator, &.{ scratch.root, "bin" });
    defer allocator.free(bin);
    const home = try std.fs.path.join(allocator, &.{ scratch.root, "home" });
    defer allocator.free(home);
    const tools = try std.fs.path.join(allocator, &.{ scratch.root, "tools" });
    defer allocator.free(tools);
    try Dir.cwd().createDirPath(io, home);
    const fake = try fixture.writeFakeBlender(allocator, bin, .{});
    defer allocator.free(fake);
    const session = try Session.open(allocator, io, scratch.project);
    defer session.deinit();
    try session.loadDefaultScene();
    session.blender_host = .{
        .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = tools },
        .synchronous_exports = true,
    };
    var ran = try session.ops().blenderRun(allocator, .{ .stage = "lods", .params_json = "{\"view\": {\"distance\": 1.063, \"fov\": 42, \"height\": 1440}, \"levels\": [0.5, 2]}", .file = "art/ball.blend", .background = true });
    defer ran.deinit();
    if (!ran.ok) std.debug.print("lods: {s} / {s}\n", .{ ran.refused, ran.stderr });
    try expect(ran.ok);
    try expectEqualStrings("lods", ran.stage);
    try expectContains(ran.result_json, "1.063");
    try expectContains(ran.result_json, "1440");
}

/// The number at `path` in `root`, or a test failure naming it.
fn need(root: std.json.Value, path: []const u8) !f64 {
    const value = at(root, path) orelse {
        std.debug.print("the answer has no {s}\n", .{path});
        return error.TestUnexpectedResult;
    };
    return number(value);
}

/// Triangles of the primitives a `#Node` selector draws.
fn trianglesNamed(model: *const gltf.Model, name: []const u8) usize {
    var total: usize = 0;
    for (model.primitives) |primitive| {
        if (std.mem.eql(u8, primitive.name, name)) total += primitive.mesh.indices.len / 3;
    }
    return total;
}

test "the lods stage on a real Blender: levels sized by on-screen error, borders kept, the detailed mesh untouched, one glb a Lod reads" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init("lods");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    var built = try ops.blenderRun(allocator, .{ .script = lods_model_script, .file = "art/ball.blend", .background = true });
    defer built.deinit();
    if (!built.ok) std.debug.print("the model: {s}\n{s}\n", .{ built.refused, built.stderr });
    try expect(built.ok);

    // The closest view: a metre from the surface, 50 degrees tall, 1080 px.
    // LOD1 may move 1 pixel there, LOD2 4; a swap may show 1 pixel.
    var ran = try ops.blenderRun(allocator, .{ .stage = "lods", .params_json = "{\"view\": {\"distance\": 1.0, \"fov\": 50, \"height\": 1080}, \"levels\": [1, 4], \"tolerance\": 1}", .file = "art/ball.blend", .background = true });
    defer ran.deinit();
    if (!ran.ok) std.debug.print("lods failed (exit {d}): {s}\n{s}\n", .{ ran.exit_code, ran.refused, ran.stderr });
    try expect(ran.ok);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, ran.result_json, .{});
    defer parsed.deinit();
    const answer = parsed.value;
    try expect(at(answer, "ok").?.bool);
    try expectEqualStrings("assets/models/ball_lods.glb", at(answer, "to").?.string);

    // One metre at 50 degrees over 1080 px: a pixel is 0.8635 mm.
    const pixel_mm = 2.0 * 1000.0 * @tan(std.math.degreesToRadians(25.0)) / 1080.0;
    try expect(@abs(try need(answer, "view.pixel_mm") - pixel_mm) < 1e-3);
    // The ball (3,968 triangles) and the post with its bevel applied (956).
    const detailed = try need(answer, "LOD0.triangles");
    try expectEqual(@as(f64, 3968 + 956), detailed);
    const detailed_borders = try need(answer, "LOD0.border_edges");
    try expect(detailed_borders > 0);

    const levels = at(answer, "levels").?.array.items;
    try expectEqual(@as(usize, 2), levels.len);
    var lighter = detailed;
    for (levels, [_]f64{ 1, 4 }) |level, pixels| {
        const triangles = try need(level, "triangles");
        const largest_mm = try need(level, "largest_mm");
        std.debug.print("\n{s}: {d} triangles ({d:.0} %), largest {d:.3} mm = {d:.3} px (tolerance {d} px), swap at {d} m\n", .{ at(level, "node").?.string, triangles, 100 * triangles / detailed, largest_mm, try need(level, "largest_pixels"), pixels, try need(level, "distance") });
        // Reduced, each level further than the one before, by no hard-coded
        // count: as far as its surface stays within its pixels.
        try expect(triangles < lighter);
        lighter = triangles;
        try expect(largest_mm > 0);
        try expect(try need(level, "largest_pixels") <= pixels);
        try expect(largest_mm <= pixels * pixel_mm + 1e-6);
        // UV seams and material borders kept: every border edge is there,
        // and none moved.
        try expectEqual(detailed_borders, try need(level, "border_edges"));
        try expectEqual(@as(f64, 0), try need(level, "border_mm"));
        try expect(at(level, "applied").?.bool);
    }
    // Each part is reduced at each level, and within its pixels: the
    // measure finds an untouched mesh 0 away from itself, a wavy face too
    // (sampled at its face centres, the cap's own centre lay 1.6 mm off the
    // surface, and the post could not be reduced at all).
    for ([_][]const u8{ "objects.Ball", "objects.Post" }) |object| {
        const whole = at(answer, object).?;
        var heavier = try need(whole, "triangles");
        for ([_][]const u8{ "LOD1", "LOD2" }, [_]f64{ 1, 4 }) |node, pixels| {
            const part = whole.object.get(node).?;
            const triangles = try need(part, "triangles");
            if (triangles >= heavier or try need(part, "largest_pixels") > pixels) std.debug.print("{s} {s}: {d} triangles of {d}, {d} px over {d}\n", .{ object, node, triangles, heavier, try need(part, "largest_pixels"), pixels });
            try expect(triangles < heavier);
            try expect(try need(part, "largest_pixels") <= pixels);
            heavier = triangles;
        }
    }

    // The distances: where each level's largest deviation is 1 pixel on the
    // camera, plus the model's reach from its origin (the Lod measures to
    // the origin), rounded up to the centimetre.
    const radius = try need(answer, "radius");
    try expect(radius > 1.0 and radius < 1.2);
    const lod = at(answer, "apply.Lod").?;
    for (levels, [_][]const u8{ "distance1", "distance2" }) |level, key| {
        const wanted = @ceil(((try need(level, "largest_mm")) / pixel_mm + radius) * 100.0) / 100.0;
        try expect(@abs(number(lod.object.get(key)) - wanted) < 0.011);
    }
    try expect(number(lod.object.get("distance1")) < number(lod.object.get("distance2")));
    try expectEqualStrings("assets/models/ball_lods.glb#LOD1", lod.object.get("mesh1").?.string);
    try expectEqualStrings("assets/models/ball_lods.glb#LOD2", lod.object.get("mesh2").?.string);
    try expectEqualStrings("assets/models/ball_lods.glb#LOD0", at(answer, "apply.MeshRenderer.mesh").?.string);

    // One glb, its nodes the names the Lod reads, each the level's triangles.
    const bytes = try scratch.read("assets/models/ball_lods.glb");
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, @intFromFloat(detailed)), trianglesNamed(&model, "LOD0"));
    try expectEqual(@as(usize, @intFromFloat(try need(levels[0], "triangles"))), trianglesNamed(&model, "LOD1"));
    try expectEqual(@as(usize, @intFromFloat(try need(levels[1], "triangles"))), trianglesNamed(&model, "LOD2"));

    // The .blend keeps only the detailed model: two meshes, the post's
    // bevel still a modifier.
    var report = try ops.blenderRun(allocator, .{ .stage = "report", .file = "art/ball.blend", .background = true });
    defer report.deinit();
    try expect(report.ok);
    const listed = try std.json.parseFromSlice(std.json.Value, allocator, report.result_json, .{});
    defer listed.deinit();
    const objects = at(listed.value, "objects").?.array.items;
    try expectEqual(@as(usize, 2), objects.len);
    for (objects) |object| {
        try expect(std.mem.indexOf(u8, at(object, "name").?.string, "LOD") == null);
    }

    // The answer applies as it stands: set_component's fields on an entity.
    const entity = try ops.spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{}}" });
    for ([_][]const u8{ "MeshRenderer", "Lod" }) |component| {
        const fields = try std.json.Stringify.valueAlloc(allocator, at(answer, "apply").?.object.get(component).?, .{});
        defer allocator.free(fields);
        try ops.setComponent(.{ .entity = entity, .component = component, .fields_json = fields });
    }
    const components = @import("../components/mod.zig");
    const set = session.world.getComponent(entity, components.Lod).?;
    const base = session.world.getComponent(entity, components.MeshRenderer).?.getMesh();
    try expectEqualStrings("assets/models/ball_lods.glb#LOD0", base);
    try expectEqualStrings("assets/models/ball_lods.glb#LOD0", set.choose(base, 1.0).?);
    try expectEqualStrings("assets/models/ball_lods.glb#LOD1", set.choose(base, set.distance1 + 0.01).?);
    try expectEqualStrings("assets/models/ball_lods.glb#LOD2", set.choose(base, set.distance2 + 0.01).?);
}

/// A ball with fins beside it, in one mesh: each two hexagonal fans `gap`
/// metres apart on one rim (a glove of CharLab's dealer has such an edge).
/// Every plane at a rim vertex is nearly the fin's, so the collapse sees
/// next to no cost in sliding the vertex along it and cuts the fin early.
const lods_fins_body =
    \\import bpy, math
    \\lib = zigame.lib
    \\lib.clear_scene()
    \\bpy.ops.mesh.primitive_uv_sphere_add(segments=48, ring_count=24, radius=0.5, location=(0, 0, 0.5))
    \\ball = bpy.context.active_object; ball.name = "Finned"
    \\bpy.ops.object.shade_smooth()
    \\verts, faces = [], []
    \\for k, gap in enumerate(gaps):
    \\    cx, cy, b = 0.68 * math.cos(k * math.pi / 3), 0.68 * math.sin(k * math.pi / 3), len(verts)
    \\    verts += [(cx + 0.06 * math.cos(a * math.pi / 3), cy + 0.06 * math.sin(a * math.pi / 3), 0.5) for a in range(6)]
    \\    verts += [(cx, cy, 0.5 + gap * 0.5), (cx, cy, 0.5 - gap * 0.5)]
    \\    faces += [(b + i, b + (i + 1) % 6, b + 6) for i in range(6)] + [(b + (i + 1) % 6, b + i, b + 7) for i in range(6)]
    \\mesh = bpy.data.meshes.new("fin"); mesh.from_pydata(verts, [], faces); mesh.update()
    \\fin = bpy.data.objects.new("fin", mesh); bpy.context.scene.collection.objects.link(fin)
    \\bpy.ops.object.select_all(action="DESELECT")
    \\fin.select_set(True); ball.select_set(True); bpy.context.view_layer.objects.active = ball
    \\bpy.ops.object.join()
    \\zigame.result({"ok": True})
;
/// One fin 0.2 mm thick: next to no cost, cut first of all.
const lods_fin_script = "gaps = [0.0002]\n" ++ lods_fins_body;
/// Six fins 2 to 4.5 mm thick: each is cut only as the ball's own
/// reduction reaches it, one after another (the dealer's left glove: a fin
/// at a ratio of 0.9, the next blocker just below it).
const lods_fins_script = "gaps = [0.002, 0.0025, 0.003, 0.0035, 0.004, 0.0045]\n" ++ lods_fins_body;

test "the lods stage on a real Blender: a thin fin the collapse would cut first is held, and the rest still reduced" {
    try finnedLevels("lods-fin", lods_fin_script, 1);
}

test "the lods stage on a real Blender: fins the collapse meets one after another are each held as it meets them" {
    // Held only at the try just past the answer and run again, the search
    // met the next fin a step below, gained under a twentieth, and stopped
    // at 2,210 of 2,280 triangles (the left glove at 9,373 of 10,357).
    try finnedLevels("lods-fins", lods_fins_script, 6);
}

fn finnedLevels(name: []const u8, script: []const u8, fins: f64) !void {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init(name);
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    var built = try ops.blenderRun(allocator, .{ .script = script, .file = "art/fin.blend", .background = true });
    defer built.deinit();
    if (!built.ok) std.debug.print("the model: {s}\n{s}\n", .{ built.refused, built.stderr });
    try expect(built.ok);

    var ran = try ops.blenderRun(allocator, .{ .stage = "lods", .params_json = "{\"view\": {\"distance\": 2, \"fov\": 60, \"height\": 1080}, \"levels\": [2, 8]}", .file = "art/fin.blend", .background = true });
    defer ran.deinit();
    if (!ran.ok) std.debug.print("lods failed (exit {d}): {s}\n{s}\n", .{ ran.exit_code, ran.refused, ran.stderr });
    try expect(ran.ok);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, ran.result_json, .{});
    defer parsed.deinit();
    const whole = at(parsed.value, "objects.Finned").?;
    // The ball's 2,208 triangles and each fin's 12.
    const detailed = try need(whole, "triangles");
    try expectEqual(2208 + 12 * fins, detailed);
    // The fin's moved vertices are held where they are and the search runs
    // again: the ball goes on to under half at 2 pixels, the fin intact (a
    // rim vertex cut moves the outline 30 mm, 14 pixels). Without it the
    // search stopped where the fin was cut and nothing was reduced.
    for ([_][]const u8{ "LOD1", "LOD2" }, [_]f64{ 2, 8 }) |node, pixels| {
        const part = whole.object.get(node).?;
        const triangles = try need(part, "triangles");
        std.debug.print("\nFinned {s}: {d} triangles of {d}, {d} px (tolerance {d}), {d} vertices held\n", .{ node, triangles, detailed, try need(part, "largest_pixels"), pixels, need(part, "held") catch -1 });
        try expect(triangles < 0.5 * detailed);
        try expect(try need(part, "largest_pixels") <= pixels);
        try expect(try need(part, "held") > 0);
    }
}

/// A ball and, in the same mesh beside it, a patch cut from the hair of
/// CharLab's dealer and scaled up a hundredfold, its UV islands as they were
/// (16 vertices: a pocket of three faces, and cards meeting three and four
/// to an edge). There the collapse turns an edge into a border at any ratio,
/// 41 mm from any border of the detailed mesh, though no border moved.
const lods_cards_script =
    \\import bpy, math
    \\lib = zigame.lib
    \\lib.clear_scene()
    \\bpy.ops.mesh.primitive_uv_sphere_add(segments=48, ring_count=24, radius=0.5, location=(0, 0, 0.5))
    \\ball = bpy.context.active_object; ball.name = "Carded"
    \\bpy.ops.object.shade_smooth()
    \\verts = [(-0.1776, -0.125358, 0.099337), (-0.1776, -0.125358, 0.117338), (-0.1776, -0.017359, 0.135326), (-0.1596, -0.125358, 0.117338), (0.056399, -0.017359, -0.026667), (0.002399, -0.053359, -0.062668), (-0.0516, 0.018641, 0.027335), (0.056399, -0.161358, -0.09867), (0.002399, -0.089359, -0.026667), (0.128399, -0.125358, -0.080669), (0.002399, 0.090641, 0.027335), (-0.0696, 0.054641, 0.009334), (-0.1056, 0.108641, 0.117338), (-0.1056, 0.16264, 0.081336), (-0.033601, 0.18064, 0.099337), (0.056399, -0.197358, -0.080669)]
    \\faces = [(0, 1, 2), (1, 3, 2), (2, 3, 0), (4, 5, 6), (7, 8, 5), (9, 5, 4), (10, 6, 8, 4), (8, 9, 4), (11, 12, 13), (10, 12, 6), (10, 13, 14), (5, 8, 6), (6, 11, 10), (10, 4, 6), (7, 15, 8), (9, 7, 5), (8, 15, 9), (11, 6, 12), (10, 14, 12), (10, 11, 13)]
    \\uvs = [(0.91862, 0.12479), (0.91838, 0.12471), (0.91874, 0.12316), (0.34277, 0.32466), (0.34251, 0.32468), (0.34281, 0.32316), (0.91874, 0.12316), (0.91898, 0.12476), (0.91862, 0.12479), (0.38675, 0.24717), (0.38703, 0.24818), (0.38542, 0.24881), (0.38877, 0.24836), (0.38722, 0.24886), (0.38703, 0.24818), (0.3888, 0.24717), (0.38703, 0.24818), (0.38675, 0.24717), (0.20332, 0.97228), (0.20452, 0.97275), (0.20455, 0.97463), (0.20335, 0.97415), (0.20455, 0.97463), (0.20323, 0.97615), (0.20335, 0.97415), (0.55662, 0.03239), (0.55828, 0.03166), (0.55852, 0.03258), (0.20332, 0.97228), (0.20466, 0.97075), (0.20452, 0.97275), (0.55674, 0.03357), (0.55852, 0.03258), (0.55849, 0.0337), (0.38703, 0.24818), (0.38722, 0.24886), (0.38542, 0.24881), (0.38542, 0.24881), (0.38505, 0.24835), (0.38484, 0.24723), (0.38484, 0.24723), (0.38675, 0.24717), (0.38542, 0.24881), (0.38877, 0.24836), (0.38915, 0.24882), (0.38722, 0.24886), (0.3888, 0.24717), (0.38877, 0.24836), (0.38703, 0.24818), (0.20455, 0.97463), (0.20463, 0.97653), (0.20323, 0.97615), (0.55662, 0.03239), (0.55626, 0.03187), (0.55828, 0.03166), (0.20332, 0.97228), (0.2032, 0.97057), (0.20466, 0.97075), (0.55674, 0.03357), (0.55662, 0.03239), (0.55852, 0.03258)]
    \\mesh = bpy.data.meshes.new("cards"); mesh.from_pydata([(x + 0.9, y, z + 0.5) for x, y, z in verts], [], faces); mesh.update()
    \\layer = mesh.uv_layers.new(name=ball.data.uv_layers.active.name)
    \\for loop, uv in zip(layer.data, uvs):
    \\    loop.uv = uv
    \\cards = bpy.data.objects.new("cards", mesh); bpy.context.scene.collection.objects.link(cards)
    \\bpy.ops.object.select_all(action="DESELECT")
    \\cards.select_set(True); ball.select_set(True); bpy.context.view_layer.objects.active = ball
    \\bpy.ops.object.join()
    \\zigame.result({"ok": True})
;

test "the lods stage on a real Blender: where cards meet three to an edge, a border the collapse makes is no border that moved" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch = try Scratch.init("lods-cards");
    defer scratch.deinit();
    const session = try openReal(&scratch);
    defer session.deinit();
    const ops = session.ops();

    var built = try ops.blenderRun(allocator, .{ .script = lods_cards_script, .file = "art/cards.blend", .background = true });
    defer built.deinit();
    if (!built.ok) std.debug.print("the model: {s}\n{s}\n", .{ built.refused, built.stderr });
    try expect(built.ok);

    var ran = try ops.blenderRun(allocator, .{ .stage = "lods", .params_json = "{\"view\": {\"distance\": 2, \"fov\": 60, \"height\": 1080}, \"levels\": [2, 8]}", .file = "art/cards.blend", .background = true });
    defer ran.deinit();
    if (!ran.ok) std.debug.print("lods failed (exit {d}): {s}\n{s}\n", .{ ran.exit_code, ran.refused, ran.stderr });
    try expect(ran.ok);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, ran.result_json, .{});
    defer parsed.deinit();
    const whole = at(parsed.value, "objects.Carded").?;
    // The ball's 2,208 triangles and the patch's 21.
    const detailed = try need(whole, "triangles");
    try expectEqual(@as(f64, 2229), detailed);
    const detailed_borders = try need(whole, "border_edges");
    // Every border of the detailed mesh is still in place at each level, and
    // the ball is reduced. Measured both ways, the new border failed every
    // try and nothing was reduced (the dealer's hair: 49,123 at LOD1).
    for ([_][]const u8{ "LOD1", "LOD2" }, [_]f64{ 2, 8 }) |node, pixels| {
        const part = whole.object.get(node).?;
        const triangles = try need(part, "triangles");
        std.debug.print("\nCarded {s}: {d} triangles of {d}, {d} px (tolerance {d}), {d} border edges of {d}\n", .{ node, triangles, detailed, try need(part, "largest_pixels"), pixels, try need(part, "border_edges"), detailed_borders });
        try expect(triangles < 0.5 * detailed);
        try expect(try need(part, "largest_pixels") <= pixels);
        try expectEqual(@as(f64, 0), try need(part, "border_mm"));
        try expect(try need(part, "border_edges") >= detailed_borders);
    }
}

test "the lods stage ships, sized by pixels and never by a count, and keeps what building it taught" {
    const scripts = @import("scripts.zig");
    const source = (scripts.stage("lods") orelse return error.TestStageMissing).source;
    try expect(std.mem.indexOf(u8, source, "zigame.result(") != null);
    // No triangle count anywhere: a level is as far as its pixels allow.
    try expect(std.mem.indexOf(u8, source, "triangle_budget") == null);
    // The borders are locked: any factor above 0 locks the inverted group
    // (freed, the collapse moved a test ball's borders 44-128 mm).
    try expect(std.mem.indexOf(u8, source, "decimate.invert_vertex_group = True") != null);
    try expect(std.mem.indexOf(u8, source, "decimate.vertex_group_factor = 1.0") != null);
    // The levels go to the glb alone: in the .blend, Blender's exporter wrote
    // them into the file's own twin even from an excluded collection.
    try expect(std.mem.indexOf(u8, source, "layer.exclude") == null);
    try expect(std.mem.indexOf(u8, source, "bpy.data.collections.remove(holder)") != null);
    // Measured on the triangles as drawn, bent polygons split first (at
    // polygon centres, a wavy cap was 1.6 mm from itself and nothing on
    // CharLab's dealer was reduced).
    try expect(std.mem.indexOf(u8, source, "mesh.loop_triangles.foreach_get(\"vertices\"") != null);
    try expect(std.mem.indexOf(u8, source, "def triangulate_bent(") != null);
    // What stops the search short is held and the search runs again (a thin
    // fin the collapse cuts first stopped it at once).
    try expect(std.mem.indexOf(u8, source, "def hold(") != null);
    try expect(std.mem.indexOf(u8, source, "HOLD_ROUNDS") != null);
    // Held at any try, and let go when the try still failed (kept, the low
    // tries' holds left the dealer's right glove heavier).
    try expect(std.mem.indexOf(u8, source, "def release(") != null);
}

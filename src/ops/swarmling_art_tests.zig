//! **Swarmfall's swarmling, made from its description by a real Blender**
//! (docs/ASSETS.md; skipped where none is
//! found, like gate 23's live half). The example ships `art/creature.py` and
//! `art/swarmling.json`; this runs them through the engine's own doors — the
//! script headless (never in a connected window), the three stage checks, the
//! export — and holds the result to what the crowd needs:
//!
//! - under the 800-triangle budget, one manifold symmetric piece, every
//!   vertex on at most 4 bones, every check green with NOTHING found;
//! - six feet the animation check measures (it found only `foot.L`/`foot.R`
//!   before), none sliding in any clip, every clip a seamless loop, the walk
//!   carrying its root one crowd cycle at the crowd's scale (1.2 m a walk
//!   cycle at `unit_height` 0.7: `crowd/simulation.zig` `stride`);
//! - exported with its walk, idle, attack and climb, read back by the
//!   engine's loader with its glowing material, and baked for a crowd small;
//! - the same model the example ships (an equivalent model, not the same
//!   bytes: Blender's boolean moves a triangle or two between runs);
//! - and its mid-distance level (`lods.mid`, given the full creature's walk
//!   travel): under 320 triangles in the twelve closed pieces it declares,
//!   every check green, exported beside it with the same four clips.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const discover = @import("../blender/discover.zig");
const project_mod = @import("../project/project.zig");
const gltf = @import("../assets/gltf.zig");
const vat = @import("../assets/vat.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn realBlender() !?discover.Found {
    var env = try discover.ProcessEnv.init(allocator);
    defer env.deinit();
    return discover.find(allocator, io, env.env());
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// The number after `"key": ` in a report, the first one.
fn reportNumber(report: []const u8, key: []const u8) !f64 {
    var buffer: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&buffer, "\"{s}\": ", .{key});
    const at = std.mem.indexOf(u8, report, needle) orelse return error.NoSuchKey;
    const start = at + needle.len;
    var end = start;
    while (end < report.len and (std.ascii.isDigit(report[end]) or report[end] == '.' or report[end] == '-' or report[end] == 'e')) end += 1;
    return std.fmt.parseFloat(f64, report[start..end]);
}

/// A JSON number as f64 (0 for anything else).
fn number(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |int| @floatFromInt(int),
        .float => |float| float,
        else => 0,
    };
}

test "the swarmling from its description: built, rigged and animated by a real Blender, every check green, six planted feet, exported and baked for the crowd" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const project = try std.fs.path.join(allocator, &.{ buffer[0..length], "swarmfall" });
    defer allocator.free(project);
    var made = try project_mod.Project.createWithOptions(allocator, project, "swarmfall", "swarmfall", .{ .git = false });
    made.deinit();

    const session = try Session.open(allocator, io, project);
    defer session.deinit();
    try session.loadDefaultScene();
    session.blender_host = .{ .synchronous_exports = true };
    const ops = session.ops();

    // The shipped model, for comparison at the end.
    const shipped_path = try std.fs.path.join(allocator, &.{ project, "assets", "creatures", "swarmling.glb" });
    defer allocator.free(shipped_path);
    const shipped_bytes = try Dir.cwd().readFileAlloc(io, shipped_path, allocator, .limited(8 << 20));
    defer allocator.free(shipped_bytes);
    var shipped = try gltf.parse(allocator, shipped_bytes, null, null);
    defer shipped.deinit();

    // The script, run headless whatever window may be connected.
    const script_path = try std.fs.path.join(allocator, &.{ project, "art", "creature.py" });
    defer allocator.free(script_path);
    const script = try Dir.cwd().readFileAlloc(io, script_path, allocator, .limited(1 << 20));
    defer allocator.free(script);
    var walk_travel: f64 = 0;
    {
        var built = try ops.blenderRun(allocator, .{ .script = script, .params_json = "{\"creature\": \"swarmling\"}", .file = "art/swarmling.blend", .background = true });
        defer built.deinit();
        if (!built.ok) std.debug.print("creature.py failed (exit {d}):\n{s}\n{s}\n", .{ built.exit_code, built.stdout, built.stderr });
        try expect(built.ok);
        try expectContains(built.result_json, "\"claws_under_ground\": []");
        const triangles = try reportNumber(built.result_json[std.mem.indexOf(u8, built.result_json, "\"mesh\": {").?..], "triangles");
        walk_travel = try reportNumber(built.result_json, "model_metres_per_cycle");
        std.debug.print("\nswarmling: {d} triangles, built in {d} ms, its walk {d:.4} m a cycle\n", .{ triangles, built.milliseconds, walk_travel });
        try expect(triangles <= 800);
    }
    try expectGreen(ops, "art/swarmling.blend", 800, 1);

    var exported = try ops.blenderExport(allocator, .{ .file = "art/swarmling.blend" });
    defer exported.deinit();
    if (!exported.ok) std.debug.print("export failed: {s}\n{s}\n", .{ exported.refused, exported.stderr });
    try expect(exported.ok);
    try std.testing.expectEqualStrings("assets/creatures/swarmling.glb", exported.asset_path);
    try expectEqual(@as(u32, 4), exported.animations);
    const bytes = try Dir.cwd().readFileAlloc(io, shipped_path, allocator, .limited(8 << 20));
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    try expectEqual(@as(usize, 1), model.skins.len);
    var glowing: usize = 0;
    for (model.materials) |material| {
        if (material.emissive[0] > 1) glowing += 1;
    }
    try expectEqual(@as(usize, 1), glowing);
    const crowd_clips = [_][]const u8{ "walk", "idle" };
    var baked = try vat.bake(allocator, &model, .{ .clips = &crowd_clips });
    defer baked.deinit();
    std.debug.print("swarmling baked: {d} vertices, {d} triangles, {d} frames, {d:.2} MB\n", .{ baked.vertexCount(), baked.indices.len / 3, baked.frame_count, @as(f64, @floatFromInt(baked.frameBytes().len)) / 1e6 });
    try expectEqual(@as(usize, 2), baked.clips.len);
    try expect(baked.vertexCount() <= 800);
    try expect(baked.indices.len / 3 <= 800);

    // An equivalent of the shipped model: the same primitives and clips, the
    // triangle count within a few.
    try expectEqual(shipped.primitives.len, model.primitives.len);
    try expectEqual(shipped.animations.len, model.animations.len);
    var shipped_triangles: usize = 0;
    for (shipped.primitives) |primitive| shipped_triangles += primitive.mesh.indices.len / 3;
    const difference = @as(i64, @intCast(shipped_triangles)) - @as(i64, @intCast(baked.indices.len / 3));
    try expect(@abs(difference) <= 8);

    // The mid-distance level: the same description's `lods.mid`, carried the
    // full creature's walk travel, so one set of frames draws both.
    {
        var params_buffer: [128]u8 = undefined;
        const params = try std.fmt.bufPrint(&params_buffer, "{{\"creature\": \"swarmling\", \"lod\": \"mid\", \"model_metres_per_cycle\": {d}}}", .{walk_travel});
        var built = try ops.blenderRun(allocator, .{ .script = script, .params_json = params, .file = "art/swarmling_lod.blend", .background = true });
        defer built.deinit();
        if (!built.ok) std.debug.print("creature.py (mid) failed (exit {d}):\n{s}\n{s}\n", .{ built.exit_code, built.stdout, built.stderr });
        try expect(built.ok);
        try expectContains(built.result_json, "\"claws_under_ground\": []");
        try expectContains(built.result_json, "\"travel_given\": true");
        const triangles = try reportNumber(built.result_json[std.mem.indexOf(u8, built.result_json, "\"mesh\": {").?..], "triangles");
        std.debug.print("swarmling, mid level: {d} triangles, built in {d} ms\n", .{ triangles, built.milliseconds });
        try expect(triangles <= 320);
    }
    try expectGreen(ops, "art/swarmling_lod.blend", 320, 12);
    var exported_mid = try ops.blenderExport(allocator, .{ .file = "art/swarmling_lod.blend" });
    defer exported_mid.deinit();
    if (!exported_mid.ok) std.debug.print("export (mid) failed: {s}\n{s}\n", .{ exported_mid.refused, exported_mid.stderr });
    try expect(exported_mid.ok);
    try std.testing.expectEqualStrings("assets/creatures/swarmling_lod.glb", exported_mid.asset_path);
    try expectEqual(@as(u32, 4), exported_mid.animations);
    // The pieces are built, not cut: the same model the example ships,
    // triangle for triangle.
    var shipped_mid = try gltf.parse(allocator, @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb"), null, null);
    defer shipped_mid.deinit();
    var mid = try swarmfallModel(project, "assets/creatures/swarmling_lod.glb");
    defer mid.deinit();
    try expectEqual(trianglesOf(&shipped_mid), trianglesOf(&mid));
    try expectEqual(shipped_mid.primitives.len, mid.primitives.len);
    try expectEqual(shipped_mid.animations.len, mid.animations.len);
}

/// The three stage checks on `file`: green means ok AND nothing found. The
/// mesh in `parts` closed pieces (a level of detail declares its own), six
/// feet measured, none sliding, every clip a closed loop, the walk carrying
/// its root about one crowd cycle.
fn expectGreen(ops: api.Ops, file: []const u8, budget: u32, parts: u32) !void {
    inline for (.{ api.ArtCheckKind.mesh, api.ArtCheckKind.rig, api.ArtCheckKind.animation }) |kind| {
        var checked = try ops.artCheck(allocator, kind, .{ .file = file, .triangle_budget = budget });
        defer checked.deinit();
        std.debug.print("{s} {s} check: {s}\n", .{ file, @tagName(kind), checked.report_json });
        for (checked.findings) |finding| std.debug.print("  {s}: {s}\n", .{ @tagName(finding.severity), finding.message });
        try expect(checked.ok);
        try expectEqual(@as(usize, 0), checked.findings.len);
        switch (kind) {
            .mesh => {
                try expectEqual(@as(f64, @floatFromInt(parts)), try reportNumber(checked.report_json, "loose_parts"));
                try expectContains(checked.report_json, "\"non_manifold_edges\": 0");
            },
            .rig => try expect(try reportNumber(checked.report_json, "max_influences") <= 4),
            .animation => {
                // Six feet measured, none sliding, every loop closed.
                try expectContains(checked.report_json, "\"feet\": [");
                inline for (.{ "foot1.L", "foot1.R", "foot2.L", "foot2.R", "foot3.L", "foot3.R" }) |foot| {
                    try expectContains(checked.report_json, "\"" ++ foot ++ "\"");
                }
                // Per clip, from the report itself: walk, idle, attack, climb.
                const parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.report_json, .{});
                defer parsed.deinit();
                const clips = parsed.value.object.get("clips").?.array.items;
                try expectEqual(@as(usize, 4), clips.len);
                var travel: f64 = 0;
                for (clips) |clip| {
                    try expect(number(clip.object.get("foot_slide").?) < 0.005);
                    try expect(number(clip.object.get("loop_seam_error").?) < 0.001);
                    travel = @max(travel, number(clip.object.get("root_motion").?));
                }
                // The walk carries its root about one cycle (the attack, the
                // climb and the idle stand where they are).
                try expect(travel > 1.0 and travel < 1.4);
            },
        }
    }
}

/// A model file of a fresh Swarmfall project, loaded.
fn swarmfallModel(project: []const u8, path: []const u8) !gltf.Model {
    const absolute = try std.fs.path.join(allocator, &.{ project, path });
    defer allocator.free(absolute);
    return gltf.loadFile(allocator, absolute, null);
}

/// Triangles over every primitive of a model.
fn trianglesOf(model: *const gltf.Model) usize {
    var total: usize = 0;
    for (model.primitives) |primitive| total += primitive.mesh.indices.len / 3;
    return total;
}

test "the swarmling ships a mid-distance level: under 320 triangles, its legs full length, the same rig and the same four clips — walk, idle, attack, climb — frame for frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const project = try std.fs.path.join(allocator, &.{ buffer[0..length], "swarmfall" });
    defer allocator.free(project);
    var made = try project_mod.Project.createWithOptions(allocator, project, "swarmfall", "swarmfall", .{ .git = false });
    made.deinit();

    var full = try swarmfallModel(project, "assets/creatures/swarmling.glb");
    defer full.deinit();
    var mid = try swarmfallModel(project, "assets/creatures/swarmling_lod.glb");
    defer mid.deinit();
    const full_triangles = trianglesOf(&full);
    const mid_triangles = trianglesOf(&mid);
    std.debug.print("\nswarmling: {d} triangles; its mid level {d}\n", .{ full_triangles, mid_triangles });
    try expect(mid_triangles <= 320);
    try expect(mid_triangles * 2 <= full_triangles);
    // The same skeleton and the same materials: one skin of as many joints,
    // one primitive per material.
    try expectEqual(@as(usize, 1), mid.skins.len);
    try expectEqual(full.skins[0].joints.len, mid.skins[0].joints.len);
    try expectEqual(full.primitives.len, mid.primitives.len);

    // Every clip a crowd plays, in both, of the same length: so one set of
    // frame numbers draws either (docs/SCALE.md -> "A mid-distance mesh").
    const clips = [_][]const u8{ "walk", "idle", "attack", "climb" };
    for (clips) |name| {
        errdefer std.debug.print("clip {s}\n", .{name});
        const in_full = full.findAnimation(name) orelse return error.TestNoSuchClip;
        const in_mid = mid.findAnimation(name) orelse return error.TestNoSuchClip;
        try std.testing.expectApproxEqAbs(in_full.duration, in_mid.duration, 1e-4);
    }
    var full_bake = try vat.bake(allocator, &full, .{ .clips = &clips });
    defer full_bake.deinit();
    var mid_bake = try vat.bake(allocator, &mid, .{ .clips = &clips });
    defer mid_bake.deinit();
    try expectEqual(full_bake.clips.len, mid_bake.clips.len);
    for (full_bake.clips, mid_bake.clips) |in_full, in_mid| {
        try expectEqual(in_full.first, in_mid.first);
        try expectEqual(in_full.frames, in_mid.frames);
    }
    // Walking and idling, the two fill the same box to a centimetre — the
    // claws reach as far, the knees stand as high — so the level drawn at the
    // full creature's scale stands where the full one stood.
    const walk_idle = clips[0..2];
    var full_box = try vat.bake(allocator, &full, .{ .clips = walk_idle });
    defer full_box.deinit();
    var mid_box = try vat.bake(allocator, &mid, .{ .clips = walk_idle });
    defer mid_box.deinit();
    std.debug.print("swarmling box walking and idling: ({d:.3}, {d:.3}, {d:.3})-({d:.3}, {d:.3}, {d:.3}); mid ({d:.3}, {d:.3}, {d:.3})-({d:.3}, {d:.3}, {d:.3})\n", .{ full_box.bounds_min[0], full_box.bounds_min[1], full_box.bounds_min[2], full_box.bounds_max[0], full_box.bounds_max[1], full_box.bounds_max[2], mid_box.bounds_min[0], mid_box.bounds_min[1], mid_box.bounds_min[2], mid_box.bounds_max[0], mid_box.bounds_max[1], mid_box.bounds_max[2] });
    for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(full_box.bounds_min[axis], mid_box.bounds_min[axis], 0.01);
        try std.testing.expectApproxEqAbs(full_box.bounds_max[axis], mid_box.bounds_max[axis], 0.01);
    }
    // Closed, so its shadow culls back faces as the full one's does.
    try expect(mid_bake.closed);
}

/// Cells of a `grid`-square raster, `span` metres a side centred on the
/// origin, that some triangle of `baked`'s frame `frame` covers, seen along
/// one axis: `across` and `up` name the two model axes the picture is drawn
/// in (0 x, 1 y, 2 z). A silhouette's area, counted the way a rasteriser
/// covers pixels (a cell whose centre is inside).
fn silhouetteCells(baked: *const vat.Vat, frame: u32, across: usize, up: usize, comptime grid: usize, span: f32, mask: ?*[grid * grid]bool) usize {
    var own: [grid * grid]bool = @splat(false);
    const covered = mask orelse &own;
    const scale = @as(f32, @floatFromInt(grid)) / span;
    const half = span * 0.5;
    const last: f32 = @floatFromInt(grid - 1);
    var corner: usize = 0;
    while (corner + 2 < baked.indices.len) : (corner += 3) {
        var points: [3][2]f32 = undefined;
        for (&points, 0..) |*point, offset| {
            const position = baked.position(frame, baked.indices[corner + offset]);
            point.* = .{ (position[across] + half) * scale, (position[up] + half) * scale };
        }
        const low_x: usize = @intFromFloat(std.math.clamp(@floor(@min(points[0][0], @min(points[1][0], points[2][0]))), 0, last));
        const high_x: usize = @intFromFloat(std.math.clamp(@ceil(@max(points[0][0], @max(points[1][0], points[2][0]))), 0, last));
        const low_y: usize = @intFromFloat(std.math.clamp(@floor(@min(points[0][1], @min(points[1][1], points[2][1]))), 0, last));
        const high_y: usize = @intFromFloat(std.math.clamp(@ceil(@max(points[0][1], @max(points[1][1], points[2][1]))), 0, last));
        const area = (points[1][0] - points[0][0]) * (points[2][1] - points[0][1]) - (points[2][0] - points[0][0]) * (points[1][1] - points[0][1]);
        if (area == 0) continue;
        var row = low_y;
        while (row <= high_y) : (row += 1) {
            var column = low_x;
            while (column <= high_x) : (column += 1) {
                const centre = [2]f32{ @as(f32, @floatFromInt(column)) + 0.5, @as(f32, @floatFromInt(row)) + 0.5 };
                var inside = true;
                for (0..3) |side| {
                    const from = points[side];
                    const to = points[(side + 1) % 3];
                    const edge = (to[0] - from[0]) * (centre[1] - from[1]) - (to[1] - from[1]) * (centre[0] - from[0]);
                    if ((area > 0 and edge < 0) or (area < 0 and edge > 0)) inside = false;
                }
                if (inside) covered[row * grid + column] = true;
            }
        }
    }
    var count: usize = 0;
    for (covered) |cell| count += @intFromBool(cell);
    return count;
}

test "the swarmling's mid level covers what the swarmling covers: from above, from the side and from the front, its walk's silhouette within 5 % of the full creature's" {
    var full = try gltf.parse(allocator, @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb"), null, null);
    defer full.deinit();
    var mid = try gltf.parse(allocator, @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb"), null, null);
    defer mid.deinit();
    const walk = [_][]const u8{"walk"};
    var full_bake = try vat.bake(allocator, &full, .{ .clips = &walk });
    defer full_bake.deinit();
    var mid_bake = try vat.bake(allocator, &mid, .{ .clips = &walk });
    defer mid_bake.deinit();
    // From above (x, z), from the side (z, y), from the front (x, y), at
    // three frames of the walk: 2 mm cells over a 1.6 m square.
    const views = [_][2]usize{ .{ 0, 2 }, .{ 2, 1 }, .{ 0, 1 } };
    const names = [_][]const u8{ "above", "side", "front" };
    for (views, names) |view, name| {
        var full_cells: usize = 0;
        var mid_cells: usize = 0;
        for ([_]u32{ 0, 8, 16 }) |frame| {
            full_cells += silhouetteCells(&full_bake, frame, view[0], view[1], 800, 1.6, null);
            mid_cells += silhouetteCells(&mid_bake, frame, view[0], view[1], 800, 1.6, null);
        }
        if (std.c.getenv("ZIGAME_CROWD_DUMP")) |folder| {
            var full_mask: [800 * 800]bool = @splat(false);
            var mid_mask: [800 * 800]bool = @splat(false);
            _ = silhouetteCells(&full_bake, 0, view[0], view[1], 800, 1.6, &full_mask);
            _ = silhouetteCells(&mid_bake, 0, view[0], view[1], 800, 1.6, &mid_mask);
            const pixels = try allocator.alloc(u8, 800 * 800 * 4);
            defer allocator.free(pixels);
            for (full_mask, mid_mask, 0..) |in_full, in_mid, cell| {
                const flipped = (799 - cell / 800) * 800 + cell % 800;
                const colour: [4]u8 = if (in_full and in_mid) .{ 90, 90, 90, 255 } else if (in_full) .{ 255, 40, 40, 255 } else if (in_mid) .{ 40, 255, 40, 255 } else .{ 0, 0, 0, 255 };
                pixels[flipped * 4 ..][0..4].* = colour;
            }
            const png = try @import("../image/png.zig").encodeRgba(allocator, 800, 800, pixels);
            defer allocator.free(png);
            const path = try std.fmt.allocPrint(allocator, "{s}/silhouette-{s}.png", .{ std.mem.sliceTo(folder, 0), name });
            defer allocator.free(path);
            try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
        }
        const ratio = @as(f64, @floatFromInt(mid_cells)) / @as(f64, @floatFromInt(full_cells));
        std.debug.print("swarmling silhouette from {s}: {d} cells, its mid level {d} ({d:.1} %)\n", .{ name, full_cells, mid_cells, (ratio - 1) * 100 });
        try expect(@abs(ratio - 1) < 0.05);
    }
}

/// The entity called `name` in the session's world.
fn byName(session: *Session, name: []const u8) ?u32 {
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

/// Ten seconds of `scene` played from Play, its state digest at the end.
fn playedDigest(session: *Session, scene: []const u8) !u64 {
    const ops = session.ops();
    try ops.loadScene(scene);
    try ops.setPlayState(.playing);
    try ops.step(600);
    const digest = session.stateDigest();
    try ops.setPlayState(.stopped);
    return digest;
}

test "Swarmfall's swarm is the swarmling: both scenes dress the crowd in its look — walking, idling, attacking, climbing, its mid level past 24 m — and it plays the very game the cubes did" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const project = try std.fs.path.join(allocator, &.{ buffer[0..length], "swarmfall" });
    defer allocator.free(project);
    var made = try project_mod.Project.createWithOptions(allocator, project, "swarmfall", "swarmfall", .{ .git = false });
    made.deinit();
    const session = try Session.open(allocator, io, project);
    defer session.deinit();
    const ops = session.ops();
    const components = @import("../components/mod.zig");

    for ([_][]const u8{ "scenes/main.json", "scenes/drill.json" }) |scene| {
        errdefer std.debug.print("scene {s}\n", .{scene});
        try ops.loadScene(scene);
        const swarm = byName(session, "Swarm") orelse return error.TestUnexpectedResult;
        const crowd = session.world.getComponent(swarm, components.Crowd) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("assets/creatures/swarmling.glb", crowd.getModel());
        try std.testing.expectEqualStrings("walk", crowd.getWalkClip());
        try std.testing.expectEqualStrings("idle", crowd.getIdleClip());
        try expectEqual(components.Crowd.Look.model, crowd.look);
        // Followers and cards still on.
        try expectEqual(@as(u32, 3), crowd.followers);
        try expectEqual(@as(f32, 140), crowd.impostor_distance);
        // The mid level past 24 m, the attack at the base and the turrets,
        // the scramble up the pile.
        try std.testing.expectEqualStrings("assets/creatures/swarmling_lod.glb", crowd.getLodModel());
        try expectEqual(@as(f32, 24), crowd.lod_distance);
        try std.testing.expectEqualStrings("attack", crowd.getAttackClip());
        try std.testing.expectEqualStrings("climb", crowd.getClimbClip());
    }
    // The model the scenes name, with the clips they ask for.
    const model_path = try std.fs.path.join(allocator, &.{ project, "assets", "creatures", "swarmling.glb" });
    defer allocator.free(model_path);
    var model = try gltf.loadFile(allocator, model_path, null);
    defer model.deinit();
    try std.testing.expect(model.findAnimation("walk") != null);
    try std.testing.expect(model.findAnimation("idle") != null);
    try std.testing.expect(model.findAnimation("attack") != null);
    try std.testing.expect(model.findAnimation("climb") != null);

    // Draw-only: ten seconds of the drill — a wave spawned, walking to the
    // gap — digest the same with the swarmling (its clips and its mid level
    // with it) as with the cubes.
    const with_creature = try playedDigest(session, "scenes/drill.json");
    try ops.loadScene("scenes/drill.json");
    const swarm = byName(session, "Swarm") orelse return error.TestUnexpectedResult;
    try ops.setComponent(.{ .entity = swarm, .component = "Crowd", .fields_json = "{\"model\": \"\", \"walk_clip\": \"\", \"idle_clip\": \"\", \"look\": \"material\", \"lod_model\": \"\", \"lod_distance\": 0, \"attack_clip\": \"\", \"climb_clip\": \"\"}" });
    try ops.setPlayState(.playing);
    try ops.step(600);
    const with_cubes = session.stateDigest();
    const alive = session.crowds.instanceOf(swarm).?.sim.aliveCount();
    try ops.setPlayState(.stopped);
    std.debug.print("\nswarmfall drill, 10 s: {d} units alive, digest {x} with the swarmling, {x} with cubes\n", .{ alive, with_creature, with_cubes });
    try std.testing.expect(alive > 0);
    try expectEqual(with_cubes, with_creature);
}

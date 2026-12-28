//! **"Why is it slow?" on a real graphics card** (docs/TESTING.md → "Why is
//! it slow?"): a game slowed on purpose for one reason at a time, a script,
//! a light and a texture, and the report of a run of it names that reason
//! first, with its entity, its line and what to change. So do the depth in a
//! surface, what wears one, and decals. The same with exact times is
//! `ops/frame_report_ops_tests.zig` and the `ops/culprit*_tests.zig`.
//!
//! What is slow is slow by a wide margin, so a busy machine changes the
//! numbers and not the answer. A good card draws even that in a millisecond
//! or two, so the budget is one: nothing is too small to be told. A software
//! adapter times what the processor drew, where a texture is no dearer than a
//! colour, and what wears a surface is cheap next to the rest of a pixel: those
//! two are skipped there, and said.
const std = @import("std");
const api = @import("../ops/api.zig");
const harness = @import("../harness/harness.zig");
const fixtures = @import("../assets/fixtures.zig");
const png = @import("../image/png.zig");
const bindings = @import("../ui/bindings.zig");
const frame_trial = @import("../ops/frame_trial.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;

const testing = std.testing;
const allocator = std.testing.allocator;

/// The report of a short run of what was spawned.
fn ask(scene: *Scene, frames: u32, width: u32, height: u32) !api.PerfReport {
    try scene.session.ops().saveScene(scene.session.scene_path.?);
    try scene.session.ops().setPerfSettings("{\"budget_ms\":1}");
    const answer = try scene.session.ops().perfReport(allocator, .{ .frames = frames, .width = width, .height = height });
    std.debug.print("{s} On {s}:\n", .{ answer.report.verdict, if (scene.device.software) "a software adapter" else "a graphics card" });
    for (answer.report.findings) |*finding| std.debug.print("  {d:.2} ms {t}: {s}\n", .{ finding.ms, finding.kind, finding.what });
    return answer;
}

/// How wide a test's picture is. The processor fills a software adapter's
/// pixels as well, and one fills them ten times slower than another: at 320 by
/// 180 a plain floor took longer than a shadow of 65,000 triangles. How large
/// the picture is changes nothing of a script or of a shadow's triangles.
fn pictureWidth(scene: *const Scene) u32 {
    return if (scene.device.software) 64 else 1280;
}

/// What costs the graphics card the most. In a Debug build the processor
/// takes longer than any card, and comes first.
fn dearestOnTheCard(found: *const harness.frame_report.Report) !*const harness.frame_report.Finding {
    for (found.findings) |*finding| if (finding.side == .gpu) return finding;
    return error.NothingFound;
}

test "a real run names a slow script, its entity and its line first" {
    var scene = try Scene.init();
    defer scene.deinit();
    try scene.write("scripts/tower.lua",
        \\local enemies = {}
        \\for index = 1, 700 do enemies[index] = { x = index * 7 % 101, z = index * 13 % 97 } end
        \\function on_update(self, dt)
        \\  for _, enemy in ipairs(enemies) do
        \\    for _, other in ipairs(enemies) do if other.x == enemy.z then enemy.target = other end end
        \\  end
        \\end
    );
    // Its shadow is a picture of its own, however small the other one is.
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    const tower = try scene.spawn("Tower", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cylinder\",\"material\":\"red\"},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    const width = pictureWidth(&scene);
    const answer = try ask(&scene, 12, width, width / 16 * 9);
    defer answer.deinit();
    const first = answer.report.culprit().?;
    try testing.expectEqual(harness.frame_report.Kind.script, first.kind);
    try testing.expectEqualStrings("scripts/tower.lua", first.name);
    try testing.expectEqual(@as(?u32, tower), first.entity);
    try testing.expect(std.mem.startsWith(u8, first.next, "Open scripts/tower.lua:5 "));
}

/// 2,700 small boxes in a cube: 32,400 triangles in one draw.
fn denseModel() ![]u8 {
    const parts = try allocator.alloc(fixtures.BoxPart, 2700);
    defer allocator.free(parts);
    for (parts, 0..) |*part, index| {
        const place = [3]f32{ @floatFromInt(index % 14), @floatFromInt(index / 14 % 14), @floatFromInt(index / 196) };
        part.* = .{ .center = .{ place[0] / 14 - 0.5, place[1] / 14 - 0.5, place[2] / 14 - 0.5 }, .half = .{ 0.02, 0.02, 0.02 } };
    }
    return fixtures.boxesGlb(allocator, parts, .{ 0.6, 0.6, 0.5 });
}

test "a real run names a light that redraws every shadow first" {
    var scene = try Scene.init();
    defer scene.deinit();
    const model = try denseModel();
    defer allocator.free(model);
    try scene.write("assets/statue.glb", model);
    // Night: the lamp is all that casts a shadow. It swings, and the statues
    // stand around it behind the camera, so nothing of them is in the picture.
    try scene.write("scripts/swing.lua",
        \\local time = 0
        \\function on_update(self, dt)
        \\  time = time + dt
        \\  self:set("Transform", { position = { x = math.sin(time), y = 3, z = 16 } })
        \\end
    );
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    // A software adapter draws a fiftieth of the triangles a second.
    const statues: usize = if (scene.device.software) 2 else 60;
    for (0..statues) |index| {
        var name: [24]u8 = undefined;
        var components: [220]u8 = undefined;
        const across: i32 = @intCast(index % 6);
        const away: i32 = @intCast(index / 6);
        _ = try scene.spawn(
            try std.fmt.bufPrint(&name, "Statue {d}", .{index + 1}),
            try std.fmt.bufPrint(&components, "{{\"Transform\":{{\"position\":[{d},0,{d}]}},\"MeshRenderer\":{{\"mesh\":\"assets/statue.glb\",\"detail_levels\":false}}}}", .{ (across - 3) * 2, 9 + 2 * away }),
        );
    }
    _ = try scene.spawn("Square", "{\"Transform\":{\"scale\":[20,1,20]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"}}");
    const lamp = try scene.spawn("Street 12", "{\"Transform\":{\"position\":[0,3,16]},\"Light\":{\"kind\":\"point\",\"intensity\":20,\"range\":40,\"cast_shadows\":true},\"Script\":{\"path\":\"scripts/swing.lua\"}}");
    _ = try scene.spawn("Candle", "{\"Transform\":{\"position\":[2,1,0]},\"Light\":{\"kind\":\"point\",\"intensity\":1,\"range\":2,\"cast_shadows\":false}}");
    const width = pictureWidth(&scene);
    const answer = try ask(&scene, 6, width, width / 16 * 9);
    defer answer.deinit();
    const first = try dearestOnTheCard(&answer.report);
    try testing.expectEqual(harness.frame_report.Kind.light, first.kind);
    try testing.expectEqualStrings("Street 12", first.name);
    try testing.expectEqual(@as(?u32, lamp), first.entity);
    try testing.expect(std.mem.indexOf(u8, first.next, "`cast_shadows`") != null);
}

test "a real run names a texture nobody shrank first" {
    var scene = try Scene.init();
    defer scene.deinit();
    if (scene.device.software) {
        std.debug.print("a software adapter reads a texture as fast as it fills a colour; skipping the slow texture\n", .{});
        return error.SkipZigTest;
    }
    const side = 2048;
    const pixels = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(pixels);
    var random: std.Random.DefaultPrng = .init(7);
    random.random().bytes(pixels);
    for (0..side * side) |index| pixels[index * 4 + 3] = 255;
    const picture = try png.encodeRgbaOptions(allocator, side, side, pixels, .{ .filter = .none, .compression = .fastest });
    defer allocator.free(picture);
    try scene.write("assets/noise.png", picture);
    try scene.write("assets/noise.png.import.json", "{\"mipmaps\": false, \"compress\": false}\n");
    // Nothing but that is dear about the floor.
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    // In all four of its slots, and tiled so often that no two pixels read the same part of it, and in
    // patches, for which each pixel reads three parts: a good card reads anything else quickly.
    const floor = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[200,200,200]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/noise.png\",\"normal_texture\":\"assets/noise.png\",\"metallic_roughness_texture\":\"assets/noise.png\",\"emissive_texture\":\"assets/noise.png\",\"uv_scale\":[512,512],\"tiling\":\"scattered\"}}");
    const answer = try ask(&scene, 6, 3840, 2160);
    defer answer.deinit();
    // The floor with its pictures and without, timed here as well: a card whose cache holds all of the
    // texture may read it so quickly that the floor is dear for itself, and then the report has to say that.
    var timed = [_]frame_trial.Suspect{ .{ .kind = .model, .members = &.{floor} }, .{ .kind = .texture, .members = &.{floor} } };
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    try frame_trial.measure(arena_state.allocator(), &.{ .session = scene.session, .renderer = scene.renderer.renderer(), .width = 3840, .height = 2160 }, &timed);
    const share = timed[1].ms / timed[0].ms;
    std.debug.print("  the texture is {d:.2} of the floor's {d:.2} ms\n", .{ timed[1].ms, timed[0].ms });
    // Whatever the card, its pictures are seen to cost something.
    try testing.expect(share > 0.02);
    const dearest = try dearestOnTheCard(&answer.report);
    try testing.expectEqual(@as(?u32, floor), dearest.entity);
    // The report blames the texture from a half on, and else all of the material or the floor. Near a half
    // two timings may fall to either side.
    switch (dearest.kind) {
        .texture => {
            try testing.expectEqualStrings("assets/noise.png", dearest.name);
            try testing.expect(share > 0.4);
        },
        .material, .mesh => try testing.expect(share < 0.6),
        else => return error.NothingOfTheFloor,
    }
}

test "a real run tells an effect by its file, and none of its passes by itself" {
    var scene = try Scene.init();
    defer scene.deinit();
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    for ([_]i32{ -2, 0, 2 }) |across| {
        var components: [120]u8 = undefined;
        _ = try scene.spawn("Chimney", try std.fmt.bufPrint(&components, "{{\"Transform\":{{\"position\":[{d},0,0]}},\"Effect\":{{\"effect\":\"smoke\"}}}}", .{across}));
    }
    const width = pictureWidth(&scene);
    // On a card as slow as this one may be there is room for none of them, and
    // it says so.
    try scene.session.ops().setPerfSettings("{\"effects_ms\":0.01}");
    const crowded = try ask(&scene, 6, width, width / 16 * 9);
    defer crowded.deinit();
    const left_out = for (crowded.report.findings) |*finding| {
        if (finding.side == .gpu and std.mem.startsWith(u8, finding.name, "effects")) break finding;
    } else return error.NoEffect;
    try testing.expect(std.mem.endsWith(u8, left_out.what, " Effects may take 0.01 ms, so all 3 are left out."));
    // With no limit all of them are in the picture, whatever they take.
    try scene.session.ops().setPerfSettings("{\"effects_ms\":0}");
    const answer = try ask(&scene, 30, width, width / 16 * 9);
    defer answer.deinit();
    const found = &answer.report;
    const smoke = for (found.findings) |*finding| {
        if (finding.side == .gpu and finding.kind == .effect_file) break finding;
    } else return error.NoEffect;
    try testing.expectEqualStrings("smoke", smoke.name);
    try testing.expect(std.mem.indexOf(u8, smoke.what, "3 of them are in the picture") != null);
    for (found.findings) |*finding| try testing.expect(finding.kind != .pass or !std.mem.startsWith(u8, finding.name, "effects"));
    // And what the processor does for them is told apart from the rest.
    const expected = [_][2][]const u8{ .{ "drawing", "drawing the effects" }, .{ "particles", "effects" } };
    for (expected) |one| {
        const system = for (found.systems) |*row| {
            if (std.mem.eql(u8, row.name, one[0])) break row;
        } else return error.NoSuchSystem;
        for (system.rows) |*row| {
            if (std.mem.eql(u8, row.name, one[1])) break;
        } else {
            for (system.rows) |*row| std.debug.print("  {s}: {s}\n", .{ system.name, row.name });
            return error.NoSuchRow;
        }
    }
}

test "a real run names the depth in a surface first" {
    var scene = try Scene.init();
    defer scene.deinit();
    // Its shadow is a picture of its own, however empty it is.
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    // Posts far apart, and nothing between them: a ray goes all the way down.
    const side = 256;
    const pixels = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(pixels);
    for (0..side * side) |index| {
        const tall: u8 = if (index % side % 64 < 2 and index / side % 64 < 2) 255 else 0;
        pixels[index * 4 ..][0..4].* = .{ tall, tall, tall, 255 };
    }
    const picture = try png.encodeRgba(allocator, side, side, pixels);
    defer allocator.free(picture);
    try scene.write("assets/heights.png", picture);
    // In patches, which each step of the ray works out again: next to the rest
    // of a pixel, plain steps cost a software adapter too little.
    const floor = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[200,1,200]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\",\"cast_shadows\":false},\"Material\":{\"height_texture\":\"assets/heights.png\",\"depth\":8,\"uv_scale\":[40,40],\"tiling\":\"scattered\"}}");
    const width: u32 = if (scene.device.software) 320 else 3840;
    const answer = try ask(&scene, 6, width, width / 16 * 9);
    defer answer.deinit();
    const dearest = try dearestOnTheCard(&answer.report);
    try testing.expectEqual(harness.frame_report.Kind.depth, dearest.kind);
    try testing.expectEqualStrings("Floor", dearest.name);
    try testing.expectEqual(@as(?u32, floor), dearest.entity);
    try testing.expect(std.mem.indexOf(u8, dearest.next, "`depth`") != null);
}

test "a real run names what wears a surface first" {
    var scene = try Scene.init();
    defer scene.deinit();
    if (scene.device.software) {
        std.debug.print("a software adapter takes longer for the rest of a pixel than for what wears it; skipping the worn wall\n", .{});
        return error.SkipZigTest;
    }
    // At night, so that what is left to work out is the wall's own look, in
    // patches so wide that each pixel shows where they end.
    const sun = bindings.findByName(&scene.session.world, "Sun").?;
    try scene.session.ops().setComponent(.{ .entity = sun, .component = "Light", .fields_json = "{\"intensity\":0,\"cast_shadows\":false}" });
    const wall = try scene.spawn("Wall", "{\"Transform\":{\"position\":[0,0,-20],\"scale\":[200,200,1]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"white\",\"cast_shadows\":false},\"SurfaceWear\":{\"dirt\":0.5,\"dust\":0.5,\"moss\":0.5,\"snow\":0.3,\"wetness\":0.5,\"edge_wear\":0.5,\"patch_size\":500}}");
    const answer = try ask(&scene, 6, 3840, 2160);
    defer answer.deinit();
    const dearest = try dearestOnTheCard(&answer.report);
    try testing.expectEqual(harness.frame_report.Kind.wear, dearest.kind);
    try testing.expectEqualStrings("Wall", dearest.name);
    try testing.expectEqual(@as(?u32, wall), dearest.entity);
    try testing.expect(std.mem.indexOf(u8, dearest.next, "SurfaceWear") != null);
}

test "a real run names the decals that lie over each other first" {
    var scene = try Scene.init();
    defer scene.deinit();
    // At night: the Sun lights every one of them, and is nearly as dear.
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    _ = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[200,1,200]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\",\"cast_shadows\":false}}");
    var first: ?u32 = null;
    for (0..20) |index| {
        var name: [16]u8 = undefined;
        const stain = try scene.spawn(try std.fmt.bufPrint(&name, "Stain {d}", .{index + 1}), "{\"Transform\":{},\"Decal\":{\"size\":[60,4,60],\"lit\":true}}");
        if (first == null) first = stain;
    }
    const width: u32 = if (scene.device.software) 320 else 1920;
    const answer = try ask(&scene, 6, width, width / 16 * 9);
    defer answer.deinit();
    const dearest = try dearestOnTheCard(&answer.report);
    try testing.expectEqual(harness.frame_report.Kind.decals, dearest.kind);
    try testing.expectEqualStrings("Stain", dearest.name);
    try testing.expectEqual(first, dearest.entity);
    try testing.expect(std.mem.indexOf(u8, dearest.next, "`lit`") != null);
}

test "a real run names what is drawn a second time under a decal first" {
    var scene = try Scene.init();
    defer scene.deinit();
    // Its shadow is a picture of its own, however empty it is.
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    const model = try denseModel();
    defer allocator.free(model);
    try scene.write("assets/statue.glb", model);
    // Each of a colour of its own, so none of them takes much by itself, and
    // so far off that all there is to them is their triangles.
    const statues: usize = if (scene.device.software) 5 else 60;
    for (0..statues) |index| {
        var name: [24]u8 = undefined;
        var components: [260]u8 = undefined;
        _ = try scene.spawn(
            try std.fmt.bufPrint(&name, "Statue {d}", .{index + 1}),
            try std.fmt.bufPrint(&components, "{{\"Transform\":{{\"position\":[{d},0,-24]}},\"MeshRenderer\":{{\"mesh\":\"assets/statue.glb\",\"material\":\"#{x:0>2}8060\",\"detail_levels\":false,\"cast_shadows\":false}}}}", .{ @as(f32, @floatFromInt(index)) * 0.02, index * 4 }),
        );
    }
    _ = try scene.spawn("Puddle", "{\"Transform\":{\"position\":[0,0,-24]},\"Decal\":{\"size\":[3,3,3],\"lit\":true}}");
    const width = pictureWidth(&scene);
    const answer = try ask(&scene, 6, width, width / 16 * 9);
    defer answer.deinit();
    // The scene is drawn from the same triangles and takes as long. Where other
    // programs keep the processor too busy to tell the statues' parts of that
    // apart, it is told as a whole.
    const dearest = for (answer.report.findings) |*finding| {
        if (finding.side == .gpu and !std.mem.eql(u8, finding.name, "main")) break finding;
    } else return error.NothingFound;
    try testing.expectEqual(harness.frame_report.Kind.decals, dearest.kind);
    try testing.expect(std.mem.startsWith(u8, dearest.what, "Finding out what lies under the decals takes "));
    try testing.expect(std.mem.startsWith(u8, dearest.next, "Turn `lit` off on the Decal Puddle where it hardly shows"));
}

test "a real run names the air that light shines through" {
    var scene = try Scene.init();
    defer scene.deinit();
    try scene.session.ops().destroy(bindings.findByName(&scene.session.world, "Sun").?);
    // The finest grid, and lamps all through it. The picture is small: the
    // grid is as fine as ever, and nothing else takes long.
    try scene.session.ops().setRenderingSettings("{\"air_quality\":\"high\"}");
    for (0..48) |index| {
        var components: [200]u8 = undefined;
        const across: i32 = @intCast(index % 8);
        const away: i32 = @intCast(index / 8);
        _ = try scene.spawn("Lamp", try std.fmt.bufPrint(&components, "{{\"Transform\":{{\"position\":[{d},3,{d}]}},\"Light\":{{\"kind\":\"point\",\"intensity\":4,\"range\":60,\"cast_shadows\":false}}}}", .{ across * 4 - 14, -4 * away }));
    }
    const fields = "{\"air\":true,\"air_density\":0.03}";
    const owner = @import("../components/mod.zig").environment_mod.owner(&scene.session.world);
    const weather = owner orelse try scene.spawn("Weather", "{\"Environment\":{}}");
    try scene.session.ops().setComponent(.{ .entity = weather, .component = "Environment", .fields_json = fields });
    const answer = try ask(&scene, 8, 320, 180);
    defer answer.deinit();
    const air = for (answer.report.findings) |*finding| {
        if (finding.kind == .effect and std.mem.eql(u8, finding.name, "air")) break finding;
    } else return error.NothingFound;
    // What the lamps cost is mostly what they cost in the air: which of the two
    // is the larger by a hair goes by the card. Nothing else comes before it.
    const dearest = try dearestOnTheCard(&answer.report);
    try testing.expect(dearest == air or dearest.kind == .light);
    try testing.expect(air.ms * 2 > dearest.ms);
    try testing.expectEqual(@as(?u32, weather), air.entity);
    try testing.expect(std.mem.indexOf(u8, air.next, "`air_quality`") != null);
}

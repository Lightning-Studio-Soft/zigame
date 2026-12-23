//! **"Why is it slow?" on a real graphics card** (docs/TESTING.md → "Why is
//! it slow?"): a game slowed on purpose for one reason at a time, a script,
//! a light and a texture, and the report of a run of it names that reason
//! first, with its entity, its line and what to change. The same with exact
//! times is `ops/frame_report_ops_tests.zig`.
//!
//! What is slow is slow by a wide margin, so a busy machine changes the
//! numbers and not the answer. A good card draws even that in a millisecond
//! or two, so the budget is one: nothing is too small to be told. A software
//! adapter times what the processor drew, where a texture is no dearer than a
//! colour: the texture's part is skipped there, and said.
const std = @import("std");
const api = @import("../ops/api.zig");
const harness = @import("../harness/harness.zig");
const fixtures = @import("../assets/fixtures.zig");
const png = @import("../image/png.zig");
const bindings = @import("../ui/bindings.zig");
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
    // In all four of its slots, and tiled so often that no two pixels read
    // the same part of it: a good card reads anything else quickly.
    const floor = try scene.spawn("Floor", "{\"Transform\":{\"scale\":[200,200,200]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/noise.png\",\"normal_texture\":\"assets/noise.png\",\"metallic_roughness_texture\":\"assets/noise.png\",\"emissive_texture\":\"assets/noise.png\",\"uv_scale\":[512,512]}}");
    const answer = try ask(&scene, 6, 3840, 2160);
    defer answer.deinit();
    const dearest = try dearestOnTheCard(&answer.report);
    try testing.expectEqual(harness.frame_report.Kind.texture, dearest.kind);
    try testing.expectEqualStrings("assets/noise.png", dearest.name);
    try testing.expectEqual(@as(?u32, floor), dearest.entity);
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

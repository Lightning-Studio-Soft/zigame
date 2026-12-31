//! What an effect does to the picture behind it and to the whole of it.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const effects_screen = @import("effects_screen.zig");
const gpu_errors = @import("gpu_errors.zig");
const passes = @import("passes.zig");
const world_camera = @import("world_camera.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "effects: a part of the picture is whole pixels and never outside of it" {
    try testing.expectEqual(effects_screen.Rect{ .left = 25, .top = 10, .width = 51, .height = 40 }, effects_screen.Rect.of(.{ 0.25, 0.1, 0.755, 0.5 }, 100, 100));
    try testing.expectEqual(effects_screen.Rect{ .left = 0, .top = 0, .width = 100, .height = 60 }, effects_screen.Rect.of(.{ -3, -1, 9, 2 }, 100, 60));
    // Off the screen.
    try testing.expectEqual(@as(u32, 0), effects_screen.Rect.of(.{ 1.2, 0, 1.6, 1 }, 100, 60).width);
}

/// Dark posts on the wall, so that a bend shows.
fn posts(studio: *Studio) !void {
    for (0..13) |number| {
        var name: [16]u8 = undefined;
        const entity = try studio.world.createNamedEntity(try std.fmt.bufPrint(&name, "Post{d}", .{number}));
        try studio.world.setComponent(entity, Transform, .{ .position = math.vec3(@as(f32, @floatFromInt(number)) * 0.5 - 3, 1.4, -3.7), .scale = math.vec3(0.14, 2.8, 0.1) });
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh("cube");
        mesh.setMaterial("#302820");
        try studio.world.setComponent(entity, components.MeshRenderer, mesh);
    }
}

test "effects: a shock wave bends what is behind it and leaves the rest alone" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try posts(&studio);
    const still = try studio.picture(480, 300);
    defer allocator.free(still);
    try studio.put("wave",
        \\{"length": 0.8, "emitters": [{"name": "front", "burst": 1, "life": 0.8, "offset": [0, 1.2, 0], "sprite": "wave", "size": 3, "size_over_life": [0.1, 1], "color": ["#ffffff", "#ffffff00"], "distort": 1.6}]}
    );
    _ = try studio.play(&.{ .name = "wave", .seed = 2 });
    try studio.strip("wave", 4, 8, 480, 300);
    const bent = try studio.picture(480, 300);
    defer allocator.free(bent);
    errdefer std.debug.print("{d} bytes differ\n", .{support.differingBytes(still, bent)});
    try testing.expect(support.differingBytes(still, bent) > 3000);
    // It takes nothing of the light away, and adds none.
    const before = support.meanColor(still, 480, 140, 340, 60, 200);
    const after = support.meanColor(bent, 480, 140, 340, 60, 200);
    for (before, after) |was, is| try testing.expectApproxEqAbs(was, is, 4);
    // The corner is as it was.
    var corners: [2][40][60 * 4]u8 = undefined;
    for ([_][]const u8{ still, bent }, &corners) |pixels, *corner| {
        for (corner, 0..) |*row, down| row.* = pixels[down * 480 * 4 ..][0 .. 60 * 4].*;
    }
    try reference_picture.expectSame(std.mem.asBytes(&corners[0]), std.mem.asBytes(&corners[1]));
    studio.run(60);
    const over = try studio.picture(480, 300);
    defer allocator.free(over);
    try reference_picture.expectSame(still, over);
}

test "effects: what stands before hot air is not bent by it" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.put("hot",
        \\{"length": 1, "loop": true, "emitters": [{"name": "air", "rate": 30, "life": 1, "offset": [2.6, 1, -3], "shape": {"kind": "sphere", "radius": 0.6}, "size": 1.4, "distort": 3}]}
    );
    const still = try studio.picture(480, 300);
    defer allocator.free(still);
    _ = try studio.play(&.{ .name = "hot" });
    studio.run(60);
    const bent = try studio.picture(480, 300);
    defer allocator.free(bent);
    // The pillar's own middle, well inside its edges.
    const before = support.meanColor(still, 480, 334, 340, 110, 160);
    const after = support.meanColor(bent, 480, 334, 340, 110, 160);
    for (before, after) |was, is| try testing.expectApproxEqAbs(was, is, 1.0);
}

test "effects: a picture with nothing but a flash in it begins no pass for anything else" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.put("flash",
        \\{"length": 1, "screens": [{"name": "white", "flash": 1, "lasts": 1}]}
    );
    _ = try studio.play(&.{ .name = "flash" });
    studio.run(1);
    const timers = try passes.PassTimers.init(allocator, studio.device.device, studio.device.queue) orelse return error.SkipZigTest;
    defer timers.deinit();
    timers.beginFrame();
    try studio.frame(320, 200);
    timers.endFrame();
    timers.finish();
    const drawn = timers.latest() orelse return error.NoPassTimes;
    // One takes the picture, one lays the flash over it.
    for ([_]struct { name: []const u8, times: u32 }{ .{ .name = "effects", .times = 0 }, .{ .name = "effects screen", .times = 2 } }) |row| {
        var times: u32 = 0;
        for (drawn.slice()) |*pass| {
            if (std.mem.eql(u8, pass.name.slice(), row.name)) times += pass.count;
        }
        errdefer std.debug.print("{d} passes are called \"{s}\"\n", .{ times, row.name });
        try testing.expectEqual(row.times, times);
    }
}

test "effects: a flash whitens the picture, a dark edge leaves its middle, and both go" {
    // With the post pass and without: one is written as light, one as shown.
    for ([_]bool{ true, false }) |graded| {
        var studio = try Studio.init(.day);
        defer studio.deinit();
        if (!graded) {
            const camera = world_camera.activeCameraEntity(&studio.world).?;
            studio.world.removeComponent(camera, components.PostProcess);
        }
        const still = try studio.picture(480, 300);
        defer allocator.free(still);
        try studio.put("flash",
            \\{"length": 0.6, "screens": [{"name": "white", "flash": 1, "lasts": 0.3}, {"name": "hurt", "at": 0.3, "lasts": 0.3, "over_time": 1, "edge": 1, "color": "#900000"}]}
        );
        try studio.put("daze",
            \\{"length": 1, "screens": [{"name": "daze", "over_time": 1, "lasts": 1, "blur": 0.9, "split": 0.8, "grey": 0.7}]}
        );
        _ = try studio.play(&.{ .name = "flash" });
        studio.run(1);
        const white = try studio.picture(480, 300);
        defer allocator.free(white);
        const mean = support.meanColor(white, 480, 0, 480, 0, 300);
        errdefer std.debug.print("graded {}: white {any}\n", .{ graded, mean });
        for (mean) |lane| try testing.expect(lane > 225);
        // A share of it is about that share of what is seen, not of the light:
        // a quarter of the light is still a white picture.
        const before = support.meanColor(still, 480, 0, 480, 0, 300);
        for ([_]f32{ 0.25, 0.5 }) |share| {
            studio.system.flash = share;
            const some = try studio.picture(480, 300);
            defer allocator.free(some);
            const part = support.meanColor(some, 480, 0, 480, 0, 300);
            errdefer std.debug.print("graded {}: {d} of a flash: {any} between {any} and {any}\n", .{ graded, share, part, before, mean });
            for (before, part, mean) |was, is, all| try testing.expectApproxEqAbs(share, (is - was) / (all - was), 0.15);
        }
        // Who cannot bear flashes turns them off.
        studio.system.flash = 0;
        const spared = try studio.picture(480, 300);
        defer allocator.free(spared);
        try reference_picture.expectSame(still, spared);
        studio.system.flash = 1;
        studio.run(20);
        const hurt = try studio.picture(480, 300);
        defer allocator.free(hurt);
        const corner = support.meanColor(hurt, 480, 0, 20, 0, 20);
        const corner_before = support.meanColor(still, 480, 0, 20, 0, 20);
        errdefer std.debug.print("corner {any} before {any}\n", .{ corner, corner_before });
        try testing.expect(corner[0] > 2 * corner[1] and corner[1] < 0.5 * corner_before[1]);
        const middle = support.meanColor(hurt, 480, 220, 260, 130, 170);
        const middle_before = support.meanColor(still, 480, 220, 260, 130, 170);
        for (middle, middle_before) |is, was| try testing.expectApproxEqAbs(was, is, 2);
        studio.run(30);
        const over = try studio.picture(480, 300);
        defer allocator.free(over);
        try reference_picture.expectSame(still, over);
        _ = try studio.play(&.{ .name = "daze" });
        try studio.strip(if (graded) "daze" else "daze-plain", 1, 6, 480, 300);
    }
}

test "effects: whoever takes no flashes sees neither the white star of a blast nor its light on the walls" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const still = try studio.picture(320, 200);
    defer allocator.free(still);
    try studio.put("blast",
        \\{"length": 0.3, "emitters": [{"name": "star", "burst": 1, "life": 0.2, "size": 2, "offset": [0, 1, 0], "speed": 0, "sprite": "flare", "glow": 8, "blend": "additive"}],
        \\ "lights": [{"name": "light", "strength": 60, "range": 9, "lasts": 0.2, "offset": [0, 1, 1]}]}
    );
    _ = try studio.play(&.{ .name = "blast" });
    studio.run(6);
    const before = support.meanColor(still, 320, 0, 320, 0, 200);
    var brighter: [3]f64 = undefined;
    for ([_]f32{ 1, 0.5, 0 }, &brighter) |flash, *much| {
        studio.world.viewer.flash = flash;
        const pixels = try studio.picture(320, 200);
        defer allocator.free(pixels);
        much.* = support.meanColor(pixels, 320, 0, 320, 0, 200)[1] - before[1];
    }
    errdefer std.debug.print("brighter by {any}\n", .{brighter});
    try testing.expect(brighter[0] > 30 and brighter[1] < brighter[0]);
    try testing.expect(brighter[2] < 0.12 * brighter[0]);
}

test "effects: what bends the picture or lies over it is drawn again after the graphics card refused a frame" {
    defer gpu_errors.resetForTest();
    for ([_][]const u8{
        \\{"length": 0.8, "emitters": [{"name": "front", "burst": 1, "life": 0.8, "offset": [0, 1.2, 0], "sprite": "wave", "size": 3, "speed": 0, "distort": 1}]}
        ,
        \\{"length": 1, "screens": [{"name": "hurt", "over_time": 1, "lasts": 1, "edge": 1, "color": "#900000"}]}
    }) |text| {
        var studio = try Studio.init(.day);
        defer studio.deinit();
        try posts(&studio);
        try studio.put("one", text);
        _ = try studio.play(&.{ .name = "one", .seed = 2 });
        studio.run(12);
        const good = try studio.picture(160, 100);
        defer allocator.free(good);
        // They give back all they had on the card.
        gpu_errors.refuseForTest(0, std.math.maxInt(u32));
        try studio.frame(160, 100);
        gpu_errors.refuseForTest(0, 0);
        const again = try studio.picture(160, 100);
        defer allocator.free(again);
        try reference_picture.expectSame(good, again);
    }
}

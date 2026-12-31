//! **A still the graphics card refuses** (docs/RENDERING.md → "GPU errors"): somebody
//! asked for it and nothing draws after it, so what a GPU error took out of it is not
//! made good by the next frame as in a window. It is drawn once more, and refused
//! again it is an error, never a black picture that counts as one.
const std = @import("std");
const components = @import("../components/mod.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const yard_scene = @import("yard_scene.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const width = 160;
const height = 90;

/// The yard with a reflection probe, which takes its pictures before the first still.
fn yardWithProbe() !yard_scene.Yard {
    var yard = try yard_scene.Yard.init(.{});
    errdefer yard.deinit();
    const probe = try yard.world.createNamedEntity("Probe");
    try yard.world.setComponent(probe, Transform, .{ .position = math.vec3(0, 1, 1) });
    try yard.world.setComponent(probe, components.ReflectionProbe, .{});
    return yard;
}

/// A renderer whose pictures are each of their moment alone, as somebody asks for one.
fn photographer(yard: *const yard_scene.Yard, device: *headless.HeadlessDevice) WorldRenderer {
    var renderer = yard.renderer(device);
    renderer.film = false;
    return renderer;
}

test "still_refused: whichever piece of a still's work is refused, the picture is the same" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    defer gpu_errors.resetForTest();
    var yard = try yardWithProbe();
    defer yard.deinit();
    var renderer = photographer(&yard, device);
    defer renderer.deinit();
    var good: ?[]u8 = null;
    defer if (good) |pixels| allocator.free(pixels);
    // Of a renderer that has everything to make first, and of one that has drawn before.
    for ([_]bool{ true, false }) |first| {
        gpu_errors.refuseForTest(0, 0);
        const pixels = try yard.draw(&renderer, device, width, height, .{});
        if (good) |before| {
            defer allocator.free(pixels);
            try reference_picture.expectSame(before, pixels);
        } else good = pixels;
        const count = gpu_errors.submitsForTest();
        try expect(count > 2);
        for (0..count) |submit| {
            errdefer std.debug.print("\nrefused: {d} of {d}, the renderer's first: {}\n", .{ submit, count, first });
            var other = photographer(&yard, device);
            defer other.deinit();
            const dropped = gpu_errors.droppedSubmits();
            gpu_errors.refuseForTest(@intCast(submit), 1);
            const again = try yard.draw(if (first) &other else &renderer, device, width, height, .{});
            defer allocator.free(again);
            try expectEqual(dropped + 1, gpu_errors.droppedSubmits());
            try reference_picture.expectSame(good.?, again);
        }
    }
}

test "still_refused: refused twice it is an error, and the next one is right" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    defer gpu_errors.resetForTest();
    var yard = try yard_scene.Yard.init(.{});
    defer yard.deinit();
    var renderer = photographer(&yard, device);
    defer renderer.deinit();
    const good = try yard.draw(&renderer, device, width, height, .{});
    defer allocator.free(good);
    gpu_errors.refuseForTest(0, std.math.maxInt(u32));
    try std.testing.expectError(error.CardRefused, yard.draw(&renderer, device, width, height, .{}));
    gpu_errors.refuseForTest(0, 0);
    const next = try yard.draw(&renderer, device, width, height, .{});
    defer allocator.free(next);
    try reference_picture.expectSame(good, next);
}

test "still_refused: a picture of a film that is drawn again is of its moment alone" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    defer gpu_errors.resetForTest();
    for ([_]rendering_settings.Settings{ .{}, .{ .resolution = .{ .scale = 0.5 } } }) |settings| {
        var pictures: [3][]u8 = undefined;
        // The film's as it is, the one whose work was refused, and one nothing came before.
        for (&pictures, 0..) |*picture, which| {
            errdefer for (pictures[0..which]) |pixels| allocator.free(pixels);
            var yard = try yard_scene.Yard.init(.{ .view = .walk, .pace = 4, .post = .{ .motion_blur = 1, .taa = true } });
            defer yard.deinit();
            var renderer = yard.renderer(device);
            defer renderer.deinit();
            for (0..3) |_| {
                if (which != 2) allocator.free(try yard.draw(&renderer, device, width, height, settings));
                yard.step();
            }
            gpu_errors.refuseForTest(0, @intFromBool(which == 1));
            picture.* = try yard.draw(&renderer, device, width, height, settings);
        }
        defer for (pictures) |pixels| allocator.free(pixels);
        try reference_picture.expectNotSame(pictures[0], pictures[2]);
        try reference_picture.expectSame(pictures[2], pictures[1]);
    }
}

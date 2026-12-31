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
const world_renderer = @import("world_renderer.zig");
const ColorTarget = world_renderer.ColorTarget;
const WorldRenderer = world_renderer.WorldRenderer;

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

/// A walk past the yard in a window that has just been opened, with all that measures
/// itself against the frame before.
const Walk = struct {
    yard: yard_scene.Yard,
    renderer: WorldRenderer,
    device: *headless.HeadlessDevice,
    settings: rendering_settings.Settings = .{},

    /// In place: the renderer finds its files by a path the yard holds.
    fn open(self: *Walk, device: *headless.HeadlessDevice, steps: usize) !void {
        self.yard = try .init(.{ .view = .walk, .pace = 4, .post = .{ .motion_blur = 1, .taa = true } });
        for (0..steps) |_| self.yard.step();
        self.renderer = self.yard.renderer(device);
        self.device = device;
        self.settings = .{};
    }

    fn deinit(self: *Walk) void {
        self.renderer.deinit();
        self.yard.deinit();
    }

    fn windowFrame(self: *Walk) !void {
        var target = try ColorTarget.create(self.device.device, width, height);
        defer target.deinit();
        try self.frameOnto(&target);
    }

    fn frameOnto(self: *Walk, target: *const ColorTarget) !void {
        try self.renderer.renderWithSettings(&self.yard.world, self.yard.camera().camera(), target, self.yard.seconds(), self.settings);
        self.yard.step();
    }

    /// What the window's next frame shows.
    fn shown(self: *Walk) ![]u8 {
        var target = try ColorTarget.create(self.device.device, width, height);
        defer target.deinit();
        try self.frameOnto(&target);
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &target);
    }

    fn still(self: *Walk) ![]u8 {
        return self.yard.draw(&self.renderer, self.device, width, height, .{});
    }
};

/// A window that has been open a while and starts afresh is not one just opened to the last
/// bit, though nothing was refused: 35 pixels here differ, by 5 at most.
fn expectAsOpened(good: []const u8, pixels: []const u8) !void {
    try reference_picture.expectClose(.{ .width = width, .height = height, .pixels = good }, .{ .width = width, .height = height, .pixels = pixels });
}

test "still_refused: nothing goes on from a window's frame that lacks a piece, not a frame later either" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    defer gpu_errors.resetForTest();
    for ([_]usize{ 0, 1 }) |frames_between| {
        // As if the window had been opened after that frame.
        var opened: Walk = undefined;
        try opened.open(device, 3);
        defer opened.deinit();
        for (0..frames_between) |_| try opened.windowFrame();
        const good = try opened.still();
        defer allocator.free(good);
        var submits: u32 = 1;
        var submit: u32 = 0;
        while (submit < submits) : (submit += 1) {
            errdefer std.debug.print("\nrefused: {d} of {d}, whole frames after it: {d}\n", .{ submit, submits, frames_between });
            var window: Walk = undefined;
            try window.open(device, 0);
            defer window.deinit();
            for (0..2) |_| try window.windowFrame();
            gpu_errors.refuseForTest(submit, 1);
            try window.windowFrame();
            submits = gpu_errors.submitsForTest();
            gpu_errors.refuseForTest(0, 0);
            for (0..frames_between) |_| try window.windowFrame();
            const pixels = try window.still();
            defer allocator.free(pixels);
            try expectAsOpened(good, pixels);
        }
        try expect(submits > 1);
    }
}

test "still_refused: after a frame that lacks a piece a window goes on as one just opened" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    defer gpu_errors.resetForTest();
    for ([_]rendering_settings.Settings{ .{}, .{ .resolution = .{ .scale = 0.5 } } }) |settings| {
        var opened: Walk = undefined;
        try opened.open(device, 3);
        defer opened.deinit();
        opened.settings = settings;
        const good = try opened.shown();
        defer allocator.free(good);
        var submits: u32 = 1;
        var submit: u32 = 0;
        while (submit < submits) : (submit += 1) {
            errdefer std.debug.print("\nrefused: {d} of {d}, rebuilt over time: {}\n", .{ submit, submits, settings.resolution != null });
            var window: Walk = undefined;
            try window.open(device, 0);
            defer window.deinit();
            window.settings = settings;
            for (0..2) |_| try window.windowFrame();
            gpu_errors.refuseForTest(submit, 1);
            try window.windowFrame();
            submits = gpu_errors.submitsForTest();
            gpu_errors.refuseForTest(0, 0);
            const pixels = try window.shown();
            defer allocator.free(pixels);
            try expectAsOpened(good, pixels);
        }
        try expect(submits > 1);
    }
}

test "still_refused: nor do the fog and the light of what is far away go on from a frame that lacks a piece" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    defer gpu_errors.resetForTest();
    var window: Walk = undefined;
    try window.open(device, 0);
    defer window.deinit();
    for (window.yard.world.entitiesWith(components.Environment)) |entity| {
        window.yard.world.getComponentMut(entity, components.Environment).?.* = .{ .air = true, .air_density = 0.05, .bounced_light = .low };
    }
    for (0..4) |_| try window.windowFrame();
    const fog = &window.renderer.air.?.air;
    const light = &window.renderer.light_picture.?;
    const fresh = fog.fresh;
    try expect(light.known[0].before != null);
    gpu_errors.refuseForTest(0, 1);
    try window.windowFrame();
    gpu_errors.refuseForTest(0, 0);
    try expectEqual(fresh, fog.fresh);
    try expectEqual(null, light.known[0].before);
    // The next one begins them anew, and those after it go on from it.
    for (0..2) |_| {
        try window.windowFrame();
        try expectEqual(fresh + 1, fog.fresh);
        try expect(light.known[0].before != null);
    }
}

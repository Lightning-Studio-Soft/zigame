//! **The window's corners, read out of rendered pixels** (docs/RENDERING.md →
//! "The window's corners"). A borderless window's frame is drawn by the app,
//! with round corners; what is left of the window outside their arcs is
//! either nothing (a transparent surface: the desktop shows through) or the
//! corners are square. A round frame on an opaque surface is the bug these
//! tests keep away: the arc of the frame inside a square of the window's fill.
//!
//! Each test draws `title_bar.windowRoot` alone, at 175 %, over the clear the
//! editor uses for that window (`title_bar.pageColor`), and reads the pixels
//! back. A machine with no headless GPU adapter skips, like every pane test.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");

const wgpu = @import("wgpu");

const title_bar = @import("title_bar.zig");
const window_corners = @import("../gpu/window_corners.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");

const allocator = std.testing.allocator;

const width: u32 = 160;
const height: u32 = 120;

const Root = struct {
    edge: title_bar.Edge,
    pub fn draw(self: @This()) void {
        var root = title_bar.windowRoot(@src(), true, self.edge);
        root.deinit();
    }
};

const Pixel = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    fn of(color: dvui.Color) Pixel {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
    }

    fn near(self: Pixel, other: Pixel) bool {
        const channels = [_][2]u8{ .{ self.r, other.r }, .{ self.g, other.g }, .{ self.b, other.b }, .{ self.a, other.a } };
        for (channels) |pair| if (@abs(@as(i16, pair[0]) - @as(i16, pair[1])) > 2) return false;
        return true;
    }
};

const Picture = struct {
    pixels: []u8,

    fn at(self: Picture, x: u32, y: u32) Pixel {
        const i = (y * width + x) * 4;
        return .{ .r = self.pixels[i], .g = self.pixels[i + 1], .b = self.pixels[i + 2], .a = self.pixels[i + 3] };
    }
};

/// The frame `edge` draws over the clear a window that is `transparent` or
/// not gets, at 175 %.
fn render(edge: title_bar.Edge, transparent: bool) !Picture {
    var harness = try harness_mod.openShared(allocator, width, height);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.clear = title_bar.pageColor(transparent);
    try harness.settle(Root{ .edge = edge }, 3);
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    return .{ .pixels = pixels };
}

fn outerRing() Pixel {
    return Pixel.of(ds.tokens.current.border_outer orelse .black);
}

fn premultiplied(color: [4]f32) Pixel {
    var channels: [4]u8 = undefined;
    for (color, &channels) |value, *channel| channel.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
    return .{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] };
}

test "a round-cornered window is transparent outside its frame's arcs, and premultiplied along them" {
    const picture = try render(title_bar.edgeFor(.linux, true, false), true);
    defer allocator.free(picture.pixels);

    // The left edge, halfway down: the frame's outer ring, opaque.
    try std.testing.expect(picture.at(0, height / 2).near(outerRing()));
    // Every corner of the window: nothing, so the desktop shows.
    for ([_][2]u32{ .{ 0, 0 }, .{ width - 1, 0 }, .{ 0, height - 1 }, .{ width - 1, height - 1 }, .{ 3, 3 } }) |point| {
        const pixel = picture.at(point[0], point[1]);
        if (pixel.a != 0) {
            std.debug.print("corner ({d}, {d}) is {any}, not transparent\n", .{ point[0], point[1], pixel });
            return error.TestUnexpectedResult;
        }
    }
    // The arc's soft edge is premultiplied (no channel above its alpha), or a
    // compositor would draw a bright fringe around the corner.
    for (0..24) |y| for (0..24) |x| {
        const pixel = picture.at(@intCast(x), @intCast(y));
        try std.testing.expect(pixel.r <= pixel.a and pixel.g <= pixel.a and pixel.b <= pixel.a);
    };
}

test "a window that cannot be transparent has square corners in its frame's outer ring" {
    const picture = try render(title_bar.edgeFor(.linux, false, false), false);
    defer allocator.free(picture.pixels);

    const ring = outerRing();
    try std.testing.expect(picture.at(0, height / 2).near(ring));
    for ([_][2]u32{ .{ 0, 0 }, .{ width - 1, 0 }, .{ 0, height - 1 }, .{ width - 1, height - 1 } }) |point| {
        const pixel = picture.at(point[0], point[1]);
        if (!pixel.near(ring)) {
            std.debug.print("corner ({d}, {d}) is {any}, not the outer ring {any}\n", .{ point[0], point[1], pixel, ring });
            return error.TestUnexpectedResult;
        }
    }
}

test "a maximized or full-screen window has no frame and square corners" {
    for ([_]bool{ true, false }) |transparent| {
        const picture = try render(title_bar.edgeFor(.linux, transparent, true), transparent);
        defer allocator.free(picture.pixels);

        const page = Pixel.of(ds.tokens.current.surface_0);
        for ([_][2]u32{ .{ 0, 0 }, .{ 0, height / 2 }, .{ width - 1, height - 1 } }) |point| {
            const pixel = picture.at(point[0], point[1]);
            if (!pixel.near(page)) {
                std.debug.print("({d}, {d}) is {any}, not the page {any}\n", .{ point[0], point[1], pixel, page });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "the window's edge: the OS's on a Mac, none when it fills the screen, round where the surface is transparent or on Windows" {
    try std.testing.expectEqual(title_bar.Edge.none, title_bar.edgeFor(.macos, false, false));
    try std.testing.expectEqual(title_bar.Edge.none, title_bar.edgeFor(.linux, true, true));
    try std.testing.expectEqual(title_bar.Edge.none, title_bar.edgeFor(.windows, false, true));
    try std.testing.expectEqual(title_bar.Edge.round, title_bar.edgeFor(.linux, true, false));
    try std.testing.expectEqual(title_bar.Edge.square, title_bar.edgeFor(.linux, false, false));
    try std.testing.expectEqual(title_bar.Edge.round, title_bar.edgeFor(.windows, false, false));
}

/// What the shell puts in the frame: content that reaches into its corners,
/// as the title bar does at the top, the panes at the bottom and the picture
/// in photo mode.
const Filled = struct {
    pub fn draw(_: @This()) void {
        var root = title_bar.windowRoot(@src(), true, .round);
        defer root.deinit();
        var content = dvui.box(@src(), .{}, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = ds.tokens.current.surface_1 },
        });
        content.deinit();
    }
};

test "content in the frame's corners is cut to the window's arcs, inside one unbroken outer ring" {
    var harness = try harness_mod.openShared(allocator, width, height);
    defer harness.deinit();
    const scale: f32 = 1.75;
    harness.scale = scale;
    harness.clear = title_bar.pageColor(true);
    try harness.settle(Filled{}, 3);

    // The pass the editor runs after the frame (`game.zig`).
    var corners = window_corners.Corners.init(harness.device.device, harness.device.queue, world_renderer.target_format);
    defer corners.deinit();
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(harness.device.device, &wgpu.WGPUCommandEncoderDescriptor{
        .nextInChain = null,
        .label = .{ .data = "corners", .length = 7 },
    });
    const shape = title_bar.cornerShape(width, height, scale, true);
    corners.encode(encoder, harness.target.view, shape);
    const commands = wgpu.wgpuCommandEncoderFinish(encoder, null);
    wgpu.wgpuQueueSubmit(harness.device.queue, 1, &commands);
    wgpu.wgpuCommandBufferRelease(commands);
    wgpu.wgpuCommandEncoderRelease(encoder);

    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    const picture: Picture = .{ .pixels = pixels };
    const content = Pixel.of(ds.tokens.current.surface_1);
    const ring = outerRing();
    const inner = premultiplied(shape.inner);
    const radius = shape.radius;
    try std.testing.expectEqual(@as(f32, 21), radius);

    // Each corner square, folded onto the top-left one: `d` is how far a
    // pixel's centre is inside the window's rounded outline. Every band is
    // checked and the first wrong pixel of each printed.
    const bands = [_][]const u8{ "outside the outline", "the outer ring", "the inner ring", "the content", "an edge between them" };
    var wrong: [bands.len]u32 = @splat(0);
    const size: u32 = @intFromFloat(radius);
    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true }, .{ true, true } }) |flip| {
        for (0..size) |j| for (0..size) |i| {
            const fx: f32 = @as(f32, @floatFromInt(i)) + 0.5;
            const fy: f32 = @as(f32, @floatFromInt(j)) + 0.5;
            const dx = @max(0, radius - fx);
            const dy = @max(0, radius - fy);
            const d = radius - @sqrt(dx * dx + dy * dy);
            const x: u32 = if (flip[0]) width - 1 - @as(u32, @intCast(i)) else @intCast(i);
            const y: u32 = if (flip[1]) height - 1 - @as(u32, @intCast(j)) else @intCast(j);
            const pixel = picture.at(x, y);
            const band: usize, const ok = if (d < -1)
                .{ 0, pixel.a == 0 }
            else if (d > 0.75 and d < shape.band - 0.75)
                .{ 1, pixel.near(ring) }
            else if (d > shape.band + 0.75 and d < 2 * shape.band - 0.75)
                .{ 2, pixel.near(inner) }
            else if (d > 2 * shape.band + 1)
                .{ 3, pixel.near(content) }
            else
                .{ 4, pixel.r <= pixel.a and pixel.g <= pixel.a and pixel.b <= pixel.a };
            if (ok) continue;
            if (wrong[band] == 0) std.debug.print("{s}: ({d}, {d}), {d:.2} px inside the outline, is {any}\n", .{ bands[band], x, y, d, pixel });
            wrong[band] += 1;
        };
    }
    try std.testing.expectEqual(@as([bands.len]u32, @splat(0)), wrong);
}

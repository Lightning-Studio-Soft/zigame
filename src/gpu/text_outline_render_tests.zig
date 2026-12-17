//! **A thick outline is round, and never cut** (docs/HUD.md -> "Weight,
//! outline and shadow"): the thickest outline a game may set, around a HUD
//! `Label` and a screen's `Text`, at 1080p and at 1.75 times that, reaches the
//! same distance from the letters in every direction. Every pixel well inside
//! that distance is the outline's colour (no gap between the letters and their
//! outline, none cut off by the words' box) and every pixel past it is left
//! alone (round corners, not the square ones eight stamped copies make).
//!
//! The distance is measured from the rendered letters themselves (an exact
//! distance transform of the white pixels), so the test holds for any font
//! rasteriser and GPU: it asks for a band, never an exact picture.
//!
//! `ZIGAME_OUTLINE_PNG_DIR=<folder>` writes each render there to look at.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const project_fonts = @import("../project/fonts.zig");
const layout_mod = @import("../ui/layout.zig");
const theme_mod = @import("../ui/theme.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;

/// Wide enough for the line at 1.75 times 1080p with its outline.
const frame_width: u32 = 960;

/// The thickest outline `Label.outline` and `Text.outline` accept, in pixels
/// at 1080p.
const thickest: f32 = 16;

/// The person's kind of line: round letters, slanted strokes, square corners,
/// stems thinner than the outline and dots smaller than it.
const sample = "CHAIN 0 WASD i.";

/// The two frame heights: 1080p, and 1.75 times it (a 175 % display).
const heights = [_]u32{ 1080, 1890 };

fn overlayOn(device: *headless.HeadlessDevice) !*hud_dvui.HudOverlay {
    return hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
}

/// White pixels: the letters (and the inner half of their soft edge).
fn isFill(pixel: []const u8) bool {
    return pixel[1] > 128;
}

/// The outline's pure red.
fn isOutline(pixel: []const u8) bool {
    return pixel[0] > 128 and pixel[1] < 100;
}

/// Untouched: the black the frame was cleared to.
fn isBare(pixel: []const u8) bool {
    return pixel[0] < 64 and pixel[1] < 64;
}

/// What a render shows about its outline of `radius` pixels.
const Verdict = struct {
    /// Pixels from 1.5 px out of the letters to `radius` - 1.5: all must be
    /// the outline's colour.
    near: usize = 0,
    near_missing: usize = 0,
    /// Pixels from `radius` + 2.5 out to `radius` * 1.5 (a square corner
    /// reaches `radius` * 1.41): all must be untouched.
    far: usize = 0,
    far_inked: usize = 0,
    fill: usize = 0,

    fn holds(self: Verdict) bool {
        return self.fill > 0 and self.near > 0 and self.far > 0 and
            self.near_missing * 400 <= self.near and self.far_inked * 400 <= self.far;
    }
};

/// Squared distance of every pixel to the nearest `isFill` pixel: the exact
/// Euclidean distance transform (two passes of the 1-D lower envelope of
/// parabolas). Caller frees.
fn squaredDistances(rgba: []const u8, width: u32, height: u32) ![]f32 {
    const far: f32 = 1e20;
    const count: usize = @as(usize, width) * height;
    const field = try allocator.alloc(f32, count);
    errdefer allocator.free(field);
    for (0..count) |index| field[index] = if (isFill(rgba[index * 4 ..][0..4])) 0 else far;

    const longest: usize = @max(width, height);
    const line = try allocator.alloc(f32, longest);
    defer allocator.free(line);
    const result = try allocator.alloc(f32, longest);
    defer allocator.free(result);
    const sites = try allocator.alloc(usize, longest);
    defer allocator.free(sites);
    const bounds = try allocator.alloc(f32, longest + 1);
    defer allocator.free(bounds);

    for (0..width) |column| {
        for (0..height) |row| line[row] = field[row * width + column];
        lowerEnvelope(line[0..height], result[0..height], sites, bounds);
        for (0..height) |row| field[row * width + column] = result[row];
    }
    for (0..height) |row| {
        const start = row * width;
        @memcpy(line[0..width], field[start..][0..width]);
        lowerEnvelope(line[0..width], result[0..width], sites, bounds);
        @memcpy(field[start..][0..width], result[0..width]);
    }
    return field;
}

/// One line of `squaredDistances`: `out[q] = min_p (q - p)^2 + values[p]`.
fn lowerEnvelope(values: []const f32, out: []f32, sites: []usize, bounds: []f32) void {
    const length = values.len;
    if (length == 0) return;
    var top: usize = 0;
    sites[0] = 0;
    bounds[0] = -std.math.inf(f32);
    bounds[1] = std.math.inf(f32);
    for (1..length) |q| {
        // Finite values make every crossing finite, so `bounds[0]` (minus
        // infinity) stops this before `top` could go below zero.
        var crossing = crossingOf(values, sites[top], q);
        while (crossing <= bounds[top]) {
            top -= 1;
            crossing = crossingOf(values, sites[top], q);
        }
        top += 1;
        sites[top] = q;
        bounds[top] = crossing;
        bounds[top + 1] = std.math.inf(f32);
    }
    var at: usize = 0;
    for (0..length) |q| {
        const qf: f32 = @floatFromInt(q);
        while (bounds[at + 1] < qf) at += 1;
        const sf: f32 = @floatFromInt(sites[at]);
        out[q] = (qf - sf) * (qf - sf) + values[sites[at]];
    }
}

/// Where the parabolas rooted at `site` and at `q` (with `site` < `q`) cross.
fn crossingOf(values: []const f32, site: usize, q: usize) f32 {
    const sf: f32 = @floatFromInt(site);
    const qf: f32 = @floatFromInt(q);
    return ((values[q] + qf * qf) - (values[site] + sf * sf)) / (2 * qf - 2 * sf);
}

fn judge(rgba: []const u8, width: u32, height: u32, radius: f32) !Verdict {
    const distances = try squaredDistances(rgba, width, height);
    defer allocator.free(distances);
    var verdict: Verdict = .{};
    for (distances, 0..) |squared, index| {
        const pixel = rgba[index * 4 ..][0..4];
        if (squared == 0) {
            verdict.fill += 1;
            continue;
        }
        const distance = @sqrt(squared);
        if (distance >= 1.5 and distance <= radius - 1.5) {
            verdict.near += 1;
            if (!isOutline(pixel)) verdict.near_missing += 1;
        } else if (distance >= radius + 2.5 and distance <= radius * 1.5) {
            verdict.far += 1;
            if (!isBare(pixel)) verdict.far_inked += 1;
        }
    }
    return verdict;
}

/// With `ZIGAME_OUTLINE_PNG_DIR` set, the frame is written there as
/// `<name>.png` to be looked at, on black (the frame's clear is transparent).
fn keep(name: []const u8, rgba: []const u8, width: u32, height: u32) void {
    const folder = std.c.getenv("ZIGAME_OUTLINE_PNG_DIR") orelse return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{ std.mem.span(folder), name }) catch return;
    const opaque_copy = allocator.dupe(u8, rgba) catch return;
    defer allocator.free(opaque_copy);
    for (0..opaque_copy.len / 4) |pixel| opaque_copy[pixel * 4 + 3] = 255;
    const encoded = png.encodeRgba(allocator, width, height, opaque_copy) catch return;
    defer allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded }) catch return;
    std.debug.print("wrote {s}\n", .{path});
}

/// A world holding one bold white `Label` with the thickest red outline,
/// near the top-left corner.
fn labelWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Chain");
    var label = components.Label{
        .size = 48,
        .anchor = .top_left,
        .offset = .{ 40, 40, 0, 0 },
        .color = .{ 1, 1, 1, 1 },
        .weight = .bold,
        .outline = thickest,
        .outline_color = .{ 1, 0, 0, 1 },
    };
    label.setText(sample);
    try world.setComponent(entity, components.Label, label);
    return world;
}

/// A screen holding one bold white `Text` with the thickest red outline, in a
/// box only a little taller than its line: the outline reaches past the box.
fn textWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const root = try world.createEntity();
    try world.setName(root, "Screen");
    var screen = components.Screen{};
    screen.setName("hint");
    try world.setComponent(root, components.Screen, screen);

    const text_entity = try world.createEntity();
    try world.setName(text_entity, "Hint");
    try world.setParent(text_entity, root);
    var text = components.Text{
        .text_size = 48,
        .size = .{ 500, 64, 0, 0 },
        .width_mode = .pixels,
        .height_mode = .pixels,
        .wrap = false,
        .weight = .bold,
        .outline = thickest,
    };
    text.setText(sample);
    components.ui_common.setString(&text.color, &text.color_len, "#ffffffff");
    components.ui_common.setString(&text.outline_color, &text.outline_color_len, "#ff0000ff");
    try world.setComponent(text_entity, components.Text, text);
    return world;
}

test "a thick outline round a HUD Label reaches as far in every direction, with no gap and no square corner" {
    const device = try headless.sharedDevice();
    const overlay = try overlayOn(device);
    defer overlay.destroy();
    project_fonts.reset();

    var world = try labelWorld();
    defer world.deinit();
    for (heights) |height| {
        var target = try world_renderer.ColorTarget.create(device.device, frame_width, height);
        defer target.deinit();
        // Twice: an outline may be made on one frame and drawn from what was
        // kept on the next, and both must be right.
        for (0..2) |_| overlay.drawWorld(&world, target.view, frame_width, height);
        const rgba = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(rgba);
        var name_buffer: [64]u8 = undefined;
        keep(try std.fmt.bufPrint(&name_buffer, "label-{d}", .{height}), rgba, frame_width, height);

        const radius = layout_mod.strokePixels(thickest, layout_mod.scaleFor(height));
        const verdict = try judge(rgba, frame_width, height, radius);
        std.debug.print("thick outline: Label at {d} px tall, radius {d}: near {d} missing {d}, far {d} inked {d}, fill {d}\n", .{ height, radius, verdict.near, verdict.near_missing, verdict.far, verdict.far_inked, verdict.fill });
        try std.testing.expect(verdict.holds());
    }
}

test "a thick outline round a screen Text is round and is not cut off by the words' box" {
    const device = try headless.sharedDevice();
    const overlay = try overlayOn(device);
    defer overlay.destroy();
    project_fonts.reset();
    const theme = theme_mod.default();

    var world = try textWorld();
    defer world.deinit();
    for (heights) |height| {
        var nodes: std.ArrayList(layout_mod.Node) = .empty;
        defer nodes.deinit(allocator);
        try layout_mod.layout(allocator, &world, .{ .width = frame_width, .height = height, .theme = &theme }, &nodes);
        var target = try world_renderer.ColorTarget.create(device.device, frame_width, height);
        defer target.deinit();
        for (0..2) |_| overlay.drawScreens(nodes.items, target.view, frame_width, height);
        const rgba = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(rgba);
        var name_buffer: [64]u8 = undefined;
        keep(try std.fmt.bufPrint(&name_buffer, "text-{d}", .{height}), rgba, frame_width, height);

        const radius = layout_mod.strokePixels(thickest, layout_mod.scaleFor(height));
        const verdict = try judge(rgba, frame_width, height, radius);
        std.debug.print("thick outline: Text at {d} px tall, radius {d}: near {d} missing {d}, far {d} inked {d}, fill {d}\n", .{ height, radius, verdict.near, verdict.near_missing, verdict.far, verdict.far_inked, verdict.fill });
        try std.testing.expect(verdict.holds());
    }
}

/// A crowd of short lines, each a little longer than the last, so the
/// pictures their outlines are grown in all differ in size.
const crowd_columns: usize = 5;
const crowd_rows: usize = 14;

/// A world holding `crowd_columns` x `crowd_rows` bold white `Label`s of one
/// to eight letters with the thickest red outline, far enough apart that no
/// two outlines meet.
fn crowdWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    for (0..crowd_columns * crowd_rows) |index| {
        const entity = try world.createEntity();
        const column = index % crowd_columns;
        const row = index / crowd_columns;
        var label = components.Label{
            .size = 20,
            .anchor = .top_left,
            .offset = .{ @floatFromInt(20 + column * 190), @floatFromInt(20 + row * 76), 0, 0 },
            .color = .{ 1, 1, 1, 1 },
            .weight = .bold,
            .outline = thickest,
            .outline_color = .{ 1, 0, 0, 1 },
        };
        label.setText("WASDWASD"[0 .. 1 + index % 8]);
        try world.setComponent(entity, components.Label, label);
    }
    return world;
}

test "seventy thick outlines made in the same frame all come out round within a few frames" {
    // Every line's outline is new on the first frame. More pictures than the
    // backend can place in one frame must not come out the wrong size and be
    // kept that way: a line past what a frame can take waits for the next.
    const device = try headless.sharedDevice();
    const overlay = try overlayOn(device);
    defer overlay.destroy();
    project_fonts.reset();

    var world = try crowdWorld();
    defer world.deinit();
    const height: u32 = 1080;
    {
        // The HUD draws over what the frame holds, so the frames that make
        // the outlines go to a frame of their own, and the one judged starts
        // clear, like each frame of a game.
        var making = try world_renderer.ColorTarget.create(device.device, frame_width, height);
        defer making.deinit();
        for (0..3) |_| overlay.drawWorld(&world, making.view, frame_width, height);
    }
    var target = try world_renderer.ColorTarget.create(device.device, frame_width, height);
    defer target.deinit();
    overlay.drawWorld(&world, target.view, frame_width, height);
    const rgba = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(rgba);
    keep("crowd-1080", rgba, frame_width, height);

    const radius = layout_mod.strokePixels(thickest, layout_mod.scaleFor(height));
    const verdict = try judge(rgba, frame_width, height, radius);
    std.debug.print("thick outline: {d} Labels at {d} px tall, radius {d}: near {d} missing {d}, far {d} inked {d}, fill {d}\n", .{ crowd_columns * crowd_rows, height, radius, verdict.near, verdict.near_missing, verdict.far, verdict.far_inked, verdict.fill });
    try std.testing.expect(verdict.holds());
}

test "the thick outline test measures distance to the letters exactly" {
    // A 9 x 7 frame with two white pixels: every squared distance must match
    // the nearest of the two, counted by hand.
    const width: u32 = 9;
    const height: u32 = 7;
    var rgba: [width * height * 4]u8 = @splat(0);
    const whites = [_][2]u32{ .{ 2, 1 }, .{ 7, 5 } };
    for (whites) |at| rgba[(at[1] * width + at[0]) * 4 + 1] = 255;
    const distances = try squaredDistances(&rgba, width, height);
    defer allocator.free(distances);
    for (0..height) |row| {
        for (0..width) |column| {
            var nearest: f32 = std.math.inf(f32);
            for (whites) |at| {
                const dx = @as(f32, @floatFromInt(column)) - @as(f32, @floatFromInt(at[0]));
                const dy = @as(f32, @floatFromInt(row)) - @as(f32, @floatFromInt(at[1]));
                nearest = @min(nearest, dx * dx + dy * dy);
            }
            try std.testing.expectEqual(nearest, distances[row * width + column]);
        }
    }
}

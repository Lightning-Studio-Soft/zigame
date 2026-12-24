//! **A widget on its way, as it is seen** (docs/UI.md -> "Movement"): what slides is the
//! picture that was there at rest, what grows is that picture bigger with its letters and
//! its glow, and what fades is that much weaker.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const png = @import("../image/png.zig");
const world_renderer = @import("world_renderer.zig");
const layout = @import("../ui/layout.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Node = layout.Node;
const Rect = layout.Rect;
const width: u32 = 640;
const height: u32 = 360;
const white = [4]f32{ 1, 1, 1, 1 };
const red = [4]f32{ 1, 0, 0, 1 };
const picture_side = 48;

const panel_at = Rect{ .x = 60, .y = 60, .w = 120, .h = 80 };
const words_at = Rect{ .x = 230, .y = 60, .w = 150, .h = 48 };
const image_at = Rect{ .x = 440, .y = 60, .w = picture_side, .h = picture_side };
const button_at = Rect{ .x = 60, .y = 200, .w = 160, .h = 60 };
const bar_at = Rect{ .x = 270, .y = 210, .w = 140, .h = 24 };
const ring_at = Rect{ .x = 440, .y = 180, .w = 64, .h = 64 };

/// One of everything that is painted another way: a box with an edge, a picture in it and a
/// light behind it; words with an edge and a shadow; a picture; a button; a bar; a ring.
const still = [_]Node{
    .{ .kind = .panel, .rect = panel_at, .color = .{ 0, 0.4, 0, 1 }, .border_color = white, .border = 3, .radius = 12, .glow = 10, .glow_color = red, .glow_strength = 1.5 },
    .{ .kind = .text, .rect = words_at, .text = "Sword", .text_size = 32, .text_color = white, .outline = 3, .outline_color = red, .shadow = 3 },
    .{ .kind = .image, .rect = image_at, .color = white, .texture = "dots.png", .fit = .stretch },
    .{ .kind = .button, .rect = button_at, .color = .{ 0, 0, 0.6, 1 }, .border_color = white, .border = 2, .radius = 8, .text = "Take it", .text_size = 24, .text_color = white, .texture = "dots.png" },
    .{ .kind = .bar, .rect = bar_at, .color = .{ 0.2, 0.2, 0.2, 1 }, .border_color = red, .radius = 6, .fill_rect = .{ .x = bar_at.x, .y = bar_at.y, .w = 90, .h = bar_at.h } },
    .{ .kind = .bar, .rect = ring_at, .content = ring_at, .shape = .ring, .turns = .{ 0, 0.7 }, .thickness = 8, .color = white },
};
/// How far a light or a shadow reaches past its widget.
const reach = 30;

/// What draws, with the picture the widgets show.
const Stage = struct {
    tmp: std.testing.TmpDir,
    root: [std.Io.Dir.max_path_bytes]u8 = undefined,
    device: *headless.HeadlessDevice,
    overlay: *hud_dvui.HudOverlay,

    fn init() !Stage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var pixels: [picture_side * picture_side * 4]u8 = undefined;
        for (0..picture_side) |y| for (0..picture_side) |x| {
            const is_dot = (x / 12 + y / 12) % 2 == 0;
            pixels[(y * picture_side + x) * 4 ..][0..4].* = if (is_dot) .{ 255, 200, 0, 255 } else .{ 0, 90, 200, 255 };
        };
        const encoded = try png.encodeRgba(allocator, picture_side, picture_side, &pixels);
        defer allocator.free(encoded);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dots.png", .data = encoded });
        const device = try headless.sharedDevice();
        const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
        return .{ .tmp = tmp, .device = device, .overlay = overlay };
    }

    fn deinit(self: *Stage) void {
        self.overlay.destroy();
        self.tmp.cleanup();
    }

    /// `nodes` over nothing at all, all of them on their way like this.
    fn shot(self: *Stage, nodes: []const Node, way: layout.Drawn) !Shot {
        const length = try self.tmp.dir.realPath(std.testing.io, &self.root);
        self.overlay.asset_root = self.root[0..length];
        const moved = try allocator.dupe(Node, nodes);
        defer allocator.free(moved);
        for (moved) |*node| node.drawn = way;
        var target = try world_renderer.ColorTarget.create(self.device.device, width, height);
        defer target.deinit();
        self.overlay.drawScreens(moved, target.view, width, height);
        return .{ .pixels = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &target) };
    }
};

const Shot = struct {
    pixels: []u8,

    fn deinit(self: *Shot) void {
        allocator.free(self.pixels);
    }

    fn at(self: *const Shot, x: usize, y: usize) [4]u8 {
        return self.pixels[(y * width + x) * 4 ..][0..4].*;
    }

    fn isEmpty(self: *const Shot) bool {
        return std.mem.allEqual(u8, self.pixels, 0);
    }

    /// How much is painted in `box` and `margin` round it: 1 for each pixel that lets
    /// nothing through.
    fn ink(self: *const Shot, box: Rect, margin: f32) f64 {
        var sum: f64 = 0;
        for (from(box.y - margin)..to(box.bottom() + margin, height)) |y| {
            for (from(box.x - margin)..to(box.right() + margin, width)) |x| sum += @floatFromInt(self.at(x, y)[3]);
        }
        return sum / 255;
    }

    /// The rows and columns at the edge of what is painted, far enough to be seen.
    fn bounds(self: *const Shot, box: Rect, margin: f32) [4]f32 {
        var out: [4]f32 = .{ width, height, 0, 0 };
        for (from(box.y - margin)..to(box.bottom() + margin, height)) |y| {
            for (from(box.x - margin)..to(box.right() + margin, width)) |x| {
                if (self.at(x, y)[3] < 128) continue;
                const across: f32 = @floatFromInt(x);
                const down: f32 = @floatFromInt(y);
                out = .{ @min(out[0], across), @min(out[1], down), @max(out[2], across + 1), @max(out[3], down + 1) };
            }
        }
        return .{ out[0], out[1], out[2] - out[0], out[3] - out[1] };
    }

    fn from(edge: f32) usize {
        return @intFromFloat(@max(edge, 0));
    }

    fn to(edge: f32, most: usize) usize {
        return @min(@as(usize, @intFromFloat(@max(edge, 0))), most);
    }
};

test "gpu.hud_motion: what has slid is the picture that was there at rest, somewhere else" {
    var stage = try Stage.init();
    defer stage.deinit();
    var rest = try stage.shot(&still, .{});
    defer rest.deinit();
    for (still) |node| try expect(rest.ink(node.rect, 0) > 200);

    const by = [2]usize{ 41, 23 };
    var slid = try stage.shot(&still, .{ .by = .{ by[0], by[1] } });
    defer slid.deinit();
    // A card blends an edge from where it lies, so elsewhere the last bit may be another.
    var most: u8 = 0;
    for (0..height - by[1]) |y| for (0..width - by[0]) |x| {
        for (rest.at(x, y), slid.at(x + by[0], y + by[1])) |before, after| most = @max(most, @max(before, after) - @min(before, after));
    };
    if (most > 2) {
        std.debug.print("one pixel is {d} off\n", .{most});
        return error.AnotherPicture;
    }
    // Nothing is left where it was.
    try expect(slid.ink(.{ .x = 0, .y = 0, .w = by[0], .h = height }, 0) == 0);

    // And at the end of its way it is that picture again.
    var back = try stage.shot(&still, .{});
    defer back.deinit();
    try std.testing.expectEqualSlices(u8, rest.pixels, back.pixels);
}

test "gpu.hud_motion: what grows is that picture bigger, about its own middle, with its letters, its edge and its light" {
    var stage = try Stage.init();
    defer stage.deinit();
    // Letters with nothing round them are drawn by themselves.
    const letters = [_]Node{.{ .kind = .text, .rect = words_at, .text = "Take", .text_size = 36, .text_color = white }};
    for (still ++ letters) |node| {
        // Each by itself in the middle, where there is room to grow.
        var alone = node;
        const to_middle = [2]f32{ @round(width / 2 - node.rect.w / 2) - node.rect.x, @round(height / 2 - node.rect.h / 2) - node.rect.y };
        for ([_]*Rect{ &alone.rect, &alone.content, &alone.fill_rect }) |rect| {
            rect.x += to_middle[0];
            rect.y += to_middle[1];
        }
        const middle = [2]f32{ alone.rect.x + alone.rect.w / 2, alone.rect.y + alone.rect.h / 2 };
        var rest = try stage.shot(&.{alone}, .{});
        defer rest.deinit();
        const zoom = 1.75;
        var grown = try stage.shot(&.{alone}, .{ .zoom = zoom, .by = .{ middle[0] * (1 - zoom), middle[1] * (1 - zoom) } });
        defer grown.deinit();

        const before = rest.bounds(alone.rect, reach);
        const after = grown.bounds(alone.rect, 200);
        for (0..2) |axis| {
            try std.testing.expectApproxEqAbs(before[axis + 2] * zoom, after[axis + 2], 3.5);
            const from_middle = (before[axis] - middle[axis]) * zoom + middle[axis];
            try std.testing.expectApproxEqAbs(from_middle, after[axis], 2.5);
        }
        const whole = Rect{ .x = 0, .y = 0, .w = width, .h = height };
        const more = grown.ink(whole, 0) / rest.ink(whole, 0);
        std.testing.expectApproxEqAbs(@as(f64, zoom * zoom), more, 0.12) catch |err| {
            std.debug.print("{t} \"{s}\"\n", .{ node.kind, node.text });
            return err;
        };
    }
}

test "gpu.hud_motion: what is half seen is half as strong, whatever it is made of, and what nobody sees is not painted" {
    var stage = try Stage.init();
    defer stage.deinit();
    var rest = try stage.shot(&still, .{});
    defer rest.deinit();
    var faint = try stage.shot(&still, .{ .seen = 0.5 });
    defer faint.deinit();
    // Where one thing alone is painted: the panel's fill, a picture, the bar's end, the ring.
    for ([_]Rect{
        .{ .x = panel_at.x + 20, .y = panel_at.y + 20, .w = 60, .h = 40 },
        image_at,
        .{ .x = bar_at.x + 100, .y = bar_at.y + 4, .w = 20, .h = 16 },
        ring_at,
    }) |box| {
        const share = faint.ink(box, 0) / rest.ink(box, 0);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), share, 0.02);
    }
    // Words over their own edge and shadow let less through than one of them does.
    const words = faint.ink(words_at, 0) / rest.ink(words_at, 0);
    try expect(words > 0.5 and words < 0.9);
    // The light behind the panel, outside it.
    const under = Rect{ .x = panel_at.x + 20, .y = panel_at.bottom() + 1, .w = 80, .h = 8 };
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), faint.ink(under, 0) / rest.ink(under, 0), 0.06);

    for ([_]layout.Drawn{ .{ .seen = 0 }, .{ .zoom = 0 } }) |way| {
        var none = try stage.shot(&still, way);
        defer none.deinit();
        try expect(none.isEmpty());
    }
}

test "gpu.hud_motion: the one on its way does not take the next one along" {
    var stage = try Stage.init();
    defer stage.deinit();
    const beside = [_]Node{ still[0], still[4] };
    var alone = try stage.shot(beside[1..], .{});
    defer alone.deinit();
    var nodes = beside;
    // Grown it stands above and to the left of the bar, its light too.
    nodes[0].drawn = .{ .zoom = 1.5, .by = .{ -60, -70 }, .seen = 0.4 };
    var target = try world_renderer.ColorTarget.create(stage.device.device, width, height);
    defer target.deinit();
    stage.overlay.drawScreens(&nodes, target.view, width, height);
    var both = Shot{ .pixels = try headless.readback(allocator, stage.device.instance, stage.device.device, stage.device.queue, &target) };
    defer both.deinit();
    for (Shot.from(bar_at.y)..Shot.from(bar_at.bottom())) |y| for (Shot.from(bar_at.x)..Shot.from(bar_at.right())) |x| {
        try std.testing.expectEqual(alone.at(x, y), both.at(x, y));
    };
}

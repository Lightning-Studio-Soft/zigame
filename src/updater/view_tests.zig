//! **Every state of the updater window, drawn** (`view.zig`), at 1.0 and
//! 1.75, with no GPU and no display: each picture is checked by its numbers
//! (it fits its window, its words are drawn, the bar fills with the steps,
//! a click lands on the button under it) and written to
//! `.zig-cache/ui-review/updater-<state>@<scale>.png` to look at.
const std = @import("std");
const model = @import("model.zig");
const raster = @import("raster.zig");
const text = @import("text.zig");
const view = @import("view.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const theme_dvui = @import("../editor/theme_dvui.zig");

const State = model.State;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const scales = [_]f32{ 1.0, 1.75 };

/// One state worth a picture.
const Shot = struct {
    name: []const u8,
    state: State,
};

fn updating(kind: @import("../package/update_engine.zig").Kind, step: ?model.Step) State {
    var state: State = .init(.{ .job = .update, .kind = kind, .from = .of("1.1.0"), .to = .of("1.1.1") });
    if (step) |reached| state.reach(reached);
    return state;
}

fn failed(step: model.Step, failure: @import("../package/update_engine_window.zig").Failure, kept: []const u8) State {
    var state = updating(.windows_folder, step);
    state.fail(failure, .of(kept));
    return state;
}

fn shots() [12]Shot {
    var back: State = .init(.{ .job = .go_back, .kind = .macos_app, .from = .of("1.1.1"), .to = .of("1.1.0") });
    back.reach(.check);
    var kept_refused = back;
    kept_refused.fail(.{ .swap = .kept_refused }, .{});
    var by_itself: State = .init(.{ .job = .went_back_by_itself, .kind = .linux_folder, .from = .of("1.1.1"), .to = .of("1.1.0") });
    by_itself.reach(.place);
    var msi: State = .init(.{ .job = .msi_update, .kind = .windows_msi, .from = .of("1.1.0"), .to = .of("1.1.1") });
    msi.reach(.msi_install);
    return .{
        .{ .name = "starting", .state = updating(.linux_appimage, null) },
        .{ .name = "verifying", .state = updating(.windows_folder, .verify) },
        .{ .name = "checking-app", .state = updating(.macos_app, .check) },
        .{ .name = "starting-new", .state = updating(.linux_folder, .start) },
        .{ .name = "msi", .state = msi },
        .{ .name = "go-back", .state = back },
        .{ .name = "went-back-by-itself", .state = by_itself },
        .{ .name = "closed-at-start", .state = failed(.start, .exited, "1.1.0") },
        .{ .name = "not-opened-yet", .state = failed(.start, .too_long, "1.1.0") },
        .{ .name = "refused", .state = failed(.verify, .{ .swap = .refused }, "") },
        .{ .name = "damaged", .state = failed(.place, .{ .swap = .damaged }, "") },
        .{ .name = "kept-refused", .state = kept_refused },
    };
}

/// `state` drawn at `scale` into a canvas the height its layout asks for.
fn render(fonts: *text.Fonts, state: *const State, scale: f32, hover: ?view.Target) !struct { canvas: raster.Canvas, layout: view.Layout } {
    const paint: view.Paint = .{ .state = state, .scale = scale, .hover = hover };
    const measured = view.lay(fonts, paint);
    var canvas = try raster.Canvas.init(allocator, @intFromFloat(@ceil(view.width * scale)), @intFromFloat(@ceil(measured.height * scale)));
    errdefer canvas.deinit(allocator);
    const layout = view.draw(&canvas, fonts, paint);
    try expectEqual(measured.height, layout.height);
    return .{ .canvas = canvas, .layout = layout };
}

fn write(canvas: *const raster.Canvas, name: []const u8, scale: f32) !void {
    const bytes = try png.encodeRgba(allocator, canvas.width, canvas.height, canvas.pixels);
    defer allocator.free(bytes);
    const folder = ".zig-cache/ui-review";
    std.Io.Dir.cwd().createDirPath(blocking_io.io(), folder) catch {};
    var path: [160]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = try std.fmt.bufPrint(&path, "{s}/updater-{s}@{d:.2}.png", .{ folder, name, scale }), .data = bytes });
}

/// How many pixels in rows `top`..`bottom` differ from the background.
fn inked(canvas: *const raster.Canvas, top: u32, bottom: u32) usize {
    const background = canvas.at(0, 0);
    var count: usize = 0;
    var y = top;
    while (y < @min(bottom, canvas.height)) : (y += 1) {
        var x: u32 = 0;
        while (x < canvas.width) : (x += 1) {
            if (!std.meta.eql(canvas.at(x, y), background)) count += 1;
        }
    }
    return count;
}

test "every state of the updater window draws inside its window at 1.0 and 1.75, its words and buttons in it" {
    var fonts = try text.Fonts.init();
    defer fonts.deinit();
    for (shots()) |shot| for (scales) |scale| {
        var drawn = try render(&fonts, &shot.state, scale, null);
        defer drawn.canvas.deinit(allocator);
        try write(&drawn.canvas, shot.name, scale);
        // Small: a window about its work, not a page.
        try expect(drawn.layout.height >= 150 and drawn.layout.height <= 400);
        // The background is the editor's panel colour.
        const panel = theme_dvui.tokens.surface_1;
        try expectEqual(raster.Rgba{ .r = panel.r, .g = panel.g, .b = panel.b }, drawn.canvas.at(0, 0));
        // The headline is drawn in its place.
        try expect(inked(&drawn.canvas, @intFromFloat(20 * scale), @intFromFloat(40 * scale)) > 40);
        // Every button and the link sit inside the window, clear of its edges.
        for (drawn.layout.hits[0..drawn.layout.hit_count]) |hit| {
            try expect(hit.box.x >= 20 * scale - 0.5 and hit.box.x + hit.box.w <= (view.width - 20) * scale + 0.5);
            try expect(hit.box.y + hit.box.h <= (drawn.layout.height - 20) * scale + 0.5);
        }
        var list: [3]model.Button = undefined;
        const buttons = shot.state.buttons(&list);
        try expectEqual(buttons.len + @intFromBool(shot.state.failure == null), drawn.layout.hit_count);
    };
}

test "the window is the same size in logical pixels at every scale" {
    var fonts = try text.Fonts.init();
    defer fonts.deinit();
    for (shots()) |shot| {
        const small = view.lay(&fonts, .{ .state = &shot.state, .scale = 1 });
        const large = view.lay(&fonts, .{ .state = &shot.state, .scale = 1.75 });
        try expectEqual(small.height, large.height);
    }
}

test "the bar fills with the steps behind it" {
    var fonts = try text.Fonts.init();
    defer fonts.deinit();
    var reached: [2]usize = undefined;
    for ([_]model.Step{ .verify, .place }, 0..) |step, index| {
        const state = updating(.linux_folder, step);
        var drawn = try render(&fonts, &state, 1, null);
        defer drawn.canvas.deinit(allocator);
        // Along the bar's middle row, from past its round end: how far the
        // accent reaches.
        const bar = drawn.layout.bar orelse return error.NoBar;
        const row: u32 = @intFromFloat(bar.y + bar.h / 2);
        const accent = theme_dvui.tokens.accent;
        var x: u32 = @intFromFloat(bar.x + bar.h);
        while (x < drawn.canvas.width and near(drawn.canvas.at(x, row), accent)) x += 1;
        reached[index] = x - @as(u32, @intFromFloat(bar.x));
    }
    // Half of the first of five steps is 10 % of the 400-pixel bar; half of
    // the fourth, 70 %.
    try expect(reached[0] > 30 and reached[0] < 60);
    try expect(reached[1] > 250);
}

fn near(pixel: raster.Rgba, color: anytype) bool {
    const channels = [_][2]u8{ .{ pixel.r, color.r }, .{ pixel.g, color.g }, .{ pixel.b, color.b } };
    for (channels) |pair| if (@abs(@as(i16, pair[0]) - @as(i16, pair[1])) > 8) return false;
    return true;
}

test "a click lands on the button under it, and on the notes link while it works" {
    var fonts = try text.Fonts.init();
    defer fonts.deinit();
    const state = failed(.start, .exited, "1.1.0");
    for (scales) |scale| {
        const layout = view.lay(&fonts, .{ .state = &state, .scale = scale });
        for (layout.hits[0..layout.hit_count]) |hit| {
            const box = hit.box;
            try expect(std.meta.eql(hit.target, layout.at(box.x + box.w / 2, box.y + box.h / 2).?));
        }
        try expect(layout.at(1, 1) == null);
        // Go back first, the primary one.
        try expect(std.meta.eql(view.Target{ .button = .go_back }, layout.hits[0].target));
    }
    const working = updating(.linux_folder, .unpack);
    const layout = view.lay(&fonts, .{ .state = &working, .scale = 1 });
    try expectEqual(@as(usize, 1), layout.hit_count);
    try expect(layout.hits[0].target == .notes);
}

test "a button under the pointer is drawn in its hover colour" {
    var fonts = try text.Fonts.init();
    defer fonts.deinit();
    const state = failed(.start, .exited, "1.1.0");
    var rest = try render(&fonts, &state, 1, null);
    defer rest.canvas.deinit(allocator);
    var hover = try render(&fonts, &state, 1, .{ .button = .close });
    defer hover.canvas.deinit(allocator);
    const close = rest.layout.hits[2].box;
    const x: u32 = @intFromFloat(close.x + 4);
    const y: u32 = @intFromFloat(close.y + close.h / 2);
    try expect(!std.meta.eql(rest.canvas.at(x, y), hover.canvas.at(x, y)));
}

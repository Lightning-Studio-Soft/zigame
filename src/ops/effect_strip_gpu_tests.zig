//! A strip of pictures of an effect on a real device (docs/EFFECTS.md ->
//! "Looking at one"). Named from `engine.zig`'s test block: it needs
//! `gpu/headless.zig`, which the core tier cannot compile. Without a graphics
//! card every test here skips.
const std = @import("std");
const api = @import("api.zig");
const gpu_errors = @import("../gpu/gpu_errors.zig");
const headless = @import("../gpu/headless.zig");
const png = @import("../image/png.zig");
const Fixture = @import("effect_file_ops_tests.zig").Fixture;

const testing = std.testing;
const allocator = testing.allocator;

const Rig = struct {
    fixture: Fixture,
    renderer: headless.SessionRenderer,

    /// Fills `self` in place: the session keeps a pointer to the renderer.
    fn init(self: *Rig) !void {
        const device = headless.sharedDevice() catch return error.SkipZigTest;
        self.fixture = try Fixture.init();
        errdefer self.fixture.deinit();
        self.renderer = headless.SessionRenderer.initOn(allocator, device, self.fixture.root) catch return error.SkipZigTest;
        self.fixture.session.setRenderer(self.renderer.renderer());
    }

    fn deinit(self: *Rig) void {
        self.renderer.deinit();
        self.fixture.deinit();
    }

    fn picture(self: *Rig, path: []const u8) !png.Image {
        const full = try std.fs.path.join(allocator, &.{ self.fixture.root, path });
        defer allocator.free(full);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, full, allocator, .limited(16 << 20));
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }
};

/// A blue fire in a box that a green dot stands in for.
const fire =
    \\{"length": 1, "loop": true,
    \\ "emitters": [{"name": "green", "burst": 1, "life": 1, "size": 1.2, "shape": {"kind": "point"}, "speed": 0,
    \\   "offset": [0, 0.8, 0], "color": "#00ff20", "lit": 0, "sprite": "soft"}],
    \\ "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 48, "instead": "green",
    \\   "pours": [{"radius": 0.3, "fuel": 14}], "lift": 14, "cooling": 5}]}
;

fn greens(image: *const png.Image) usize {
    var count: usize = 0;
    for (0..image.rgba.len / 4) |at| {
        const pixel = image.rgba[at * 4 ..][0..4];
        if (@as(u32, pixel[1]) > @as(u32, pixel[0]) + 60 and @as(u32, pixel[1]) > @as(u32, pixel[2]) + 60) count += 1;
    }
    return count;
}

test "effects: a strip shows an effect from its start to its end, and the simple way as a browser draws it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.fixture.write("effects/burn.effect.json", fire);
    const ops = rig.fixture.session.ops();
    var seen: [2]usize = undefined;
    for ([_]bool{ false, true }, [_][]const u8{ ".zigame/captures/effects/burn.png", ".zigame/captures/effects/burn-simple.png" }, &seen) |simple, path, *green| {
        const strip = try ops.effectStrip(allocator, .{ .name = "burn", .frames = 3, .width = 160, .height = 120, .light = "night", .simple = simple });
        defer strip.deinit();
        try testing.expectEqualStrings("", strip.refused);
        try testing.expectEqualStrings(path, strip.path);
        try testing.expectEqual(@as(usize, 3), strip.frames.len);
        for (strip.frames[0..2], strip.frames[1..]) |before, after| try testing.expect(before.seconds < after.seconds);
        var image = try rig.picture(path);
        defer image.deinit(allocator);
        try testing.expectEqual([2]u32{ strip.width, strip.height }, .{ image.width, image.height });
        green.* = greens(&image);
    }
    errdefer std.debug.print("{d} green pixels, and {d} the simple way\n", .{ seen[0], seen[1] });
    try testing.expect(seen[0] < 60 and seen[1] > 600);
}

test "effects: a strip finds what is small and quick, however far it may fly" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.fixture.write("effects/chips.effect.json",
        \\{"length": 0.2, "emitters": [{"name": "chips", "burst": 12, "life": [1, 2], "speed": [6, 12], "spread": 50, "gravity": 1,
        \\  "sprite": "dust", "size": [0.02, 0.04], "color": "#8a8078"}]}
    );
    const ops = rig.fixture.session.ops();
    const strip = try ops.effectStrip(allocator, .{ .name = "chips", .frames = 4, .width = 160, .height = 120, .seconds = 1 });
    defer strip.deinit();
    try testing.expectEqualStrings("", strip.refused);
    errdefer for (strip.notes) |note| std.debug.print("note: {s}\n", .{note});
    var seen: usize = 0;
    for (strip.frames) |*frame| seen += @intFromBool(frame.covered > 0);
    try testing.expect(seen >= 2);
}

test "effects: a strip follows what the particles of an effect play to its end, and looks past what lies over the picture" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.fixture.write("effects/bloom.effect.json",
        \\{"length": 0.5, "emitters": [{"name": "green", "burst": 1, "life": 1.5, "size": 1, "color": "#00ff20"}],
        \\ "screens": [{"name": "white", "flash": 1, "lasts": 2}], "shakes": [{"name": "shake", "strength": 2, "lasts": 2}]}
    );
    try rig.fixture.write("effects/seed.effect.json",
        \\{"length": 0.1, "emitters": [{"name": "seed", "burst": 1, "life": 0.5, "speed": 4, "size": 0.1, "plays": {"effect": "bloom", "on": "death"}}]}
    );
    const ops = rig.fixture.session.ops();
    const strip = try ops.effectStrip(allocator, .{ .name = "seed", .frames = 5, .width = 160, .height = 120, .light = "night" });
    defer strip.deinit();
    try testing.expectEqualStrings("", strip.refused);
    errdefer for (strip.frames) |*frame| std.debug.print("{d:.2} s: {d:.4} covered\n", .{ frame.seconds, frame.covered });
    // Half a second of the seed, and what blooms from it for two more.
    try testing.expect(strip.frames[4].seconds > 2.5 and strip.frames[4].seconds < 2.8);
    try testing.expect(strip.frames[3].covered > 0.01);
    // The flash that covers everything is not taken for its size.
    for (strip.frames) |*frame| try testing.expect(frame.covered < 0.7);
}

test "effects: a strip ends where nothing shows any more, and stands outside of what only its parts show" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // What is not seen goes on for eight seconds.
    try rig.fixture.write("effects/puff.effect.json",
        \\{"length": 0.1, "emitters": [{"name": "green", "burst": 1, "life": 0.6, "size": 1, "color": "#00ff20"},
        \\ {"name": "unseen", "burst": 1, "life": 8, "size": 0}]}
    );
    try rig.fixture.write("effects/dot.effect.json",
        \\{"length": 0.1, "emitters": [{"name": "green", "burst": 1, "life": 0.6, "size": 1, "color": "#00ff20"}]}
    );
    try rig.fixture.write("effects/dots.effect.json",
        \\{"length": 2, "loop": true, "emitters": [{"name": "sky", "rate": 8, "life": 0.05, "size": 0, "shape": {"kind": "disc", "radius": 9},
        \\ "plays": {"effect": "dot", "on": "birth"}}]}
    );
    const ops = rig.fixture.session.ops();
    const strip = try ops.effectStrip(allocator, .{ .name = "puff", .frames = 6, .width = 160, .height = 120, .light = "night" });
    defer strip.deinit();
    try testing.expectEqualStrings("", strip.refused);
    errdefer for (strip.frames) |*frame| std.debug.print("{d:.2} s: {d:.4} covered\n", .{ frame.seconds, frame.covered });
    try testing.expect(strip.frames[5].seconds < 2.5);
    try testing.expect(strip.frames[2].covered > 0.01);
    for (strip.notes) |note| try testing.expect(std.mem.find(u8, note, "still going") == null);
    // Asked for more, it shows more.
    const long = try ops.effectStrip(allocator, .{ .name = "puff", .frames = 3, .seconds = 6, .width = 160, .height = 120, .light = "night" });
    defer long.deinit();
    try testing.expectApproxEqAbs(@as(f32, 6), long.frames[2].seconds, 0.02);
    // All over eighteen metres: every picture has some, from outside.
    const many = try ops.effectStrip(allocator, .{ .name = "dots", .frames = 4, .width = 160, .height = 120, .light = "night" });
    defer many.deinit();
    try testing.expectEqualStrings("", many.refused);
    errdefer for (many.frames) |*frame| std.debug.print("many, {d:.2} s: {d:.4} covered\n", .{ frame.seconds, frame.covered });
    for (many.frames[1..]) |*frame| try testing.expect(frame.covered > 0.0004);
    try testing.expectEqual(@as(usize, 0), many.notes.len);
}

test "effects: what is larger than its strip expects is looked at from farther, whole" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // Six times as large as written, its upper half is above the first look.
    const lamp =
        \\"emitters": [
        \\ {"name": "low", "burst": 1, "life": 0.6, "size": 0.4, "color": "#ff2010", "lit": 0},
        \\ {"name": "high", "burst": 1, "life": 0.6, "size": 0.6, "offset": [0, 3, 0], "color": "#00ff20", "lit": 0}]}
    ;
    try rig.fixture.write("effects/lamp.effect.json", "{\"length\": 0.1, " ++ lamp);
    try rig.fixture.write("effects/large.effect.json", "{\"length\": 0.1, \"size\": 6, " ++ lamp);
    const ops = rig.fixture.session.ops();
    var green: [3]usize = undefined;
    for ([_][]const u8{ "lamp", "large", "lamp" }, [_][]const u8{ "", "", "size=6" }, &green) |name, set, *count| {
        const strip = try ops.effectStrip(allocator, .{ .name = name, .frames = 2, .width = 160, .height = 120, .light = "night", .settings = set });
        defer strip.deinit();
        try testing.expectEqualStrings("", strip.refused);
        var image = try rig.picture(strip.path);
        defer image.deinit(allocator);
        count.* = greens(&image);
    }
    errdefer std.debug.print("{d} green pixels, {d} when the file is six times as large, {d} when a setting is\n", .{ green[0], green[1], green[2] });
    try testing.expect(green[0] > 60 and green[1] > 60 and green[2] > 60);
}

test "effects: a strip with a setting the effect does not have is refused, with those it has" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ops = rig.fixture.session.ops();
    const wrong = try ops.effectStrip(allocator, .{ .name = "fire", .frames = 1, .width = 64, .height = 48, .settings = "colour=#00ff00" });
    defer wrong.deinit();
    try testing.expect(std.mem.startsWith(u8, wrong.refused, "fire: it has no setting called `colour`; it has size speed seed weather_wind color"));
    try testing.expectEqualStrings("", wrong.path);
    const right = try ops.effectStrip(allocator, .{ .name = "fire", .frames = 1, .width = 64, .height = 48, .settings = "color=#00ff00 seed=4" });
    defer right.deinit();
    try testing.expectEqualStrings("", right.refused);
}

test "effects: a strip that would be written over a file of the project is refused" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ops = rig.fixture.session.ops();
    for ([_][]const u8{ "assets/x.png", ".zigame/../project.png", ".zigame/x.json" }) |out| {
        const strip = try ops.effectStrip(allocator, .{ .name = "fire", .frames = 1, .width = 64, .height = 48, .out = out });
        defer strip.deinit();
        try testing.expect(strip.refused.len > 0 and strip.path.len == 0);
    }
}

test "effects: a baked fire is as wide and as bright as the live one it was made from" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ops = rig.fixture.session.ops();
    try rig.fixture.write("effects/burn.effect.json",
        \\{"length": 2, "loop": true, "warm": 2,
        \\ "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 40, "lift": 14, "cooling": 5, "color": "#444444",
        \\   "pours": [{"radius": 0.3, "fuel": 14, "ragged": 1.2, "rags": 0.2, "flicker": 6}]}]}
    );
    const baked = try ops.bakeEffect(allocator, .{ .name = "burn", .side = 64, .checkpoint = false });
    defer baked.deinit();
    try testing.expectEqualStrings("", baked.refused);
    const text = try std.fmt.allocPrint(allocator, "{{\"length\": 2, \"loop\": true, \"warm\": 2, \"emitters\": [{s}]}}", .{baked.emitter});
    defer allocator.free(text);
    try rig.fixture.write("effects/again.effect.json", text);
    var wide: [2]f32 = @splat(0);
    var bright: [2]f32 = @splat(0);
    for ([_][]const u8{ "burn", "again" }, &wide, &bright) |name, *covered, *light| {
        const strip = try ops.effectStrip(allocator, .{ .name = name, .frames = 5, .width = 160, .height = 120, .light = "night" });
        defer strip.deinit();
        try testing.expectEqualStrings("", strip.refused);
        for (strip.frames) |*frame| {
            covered.* += frame.covered / 5;
            light.* += frame.covered * frame.strong / 5;
        }
    }
    errdefer std.debug.print("covered: {d:.4} live, {d:.4} baked; light: {d:.4} live, {d:.4} baked\n{s}\n", .{ wide[0], wide[1], bright[0], bright[1], baked.emitter });
    try testing.expect(wide[0] > 0.02);
    try testing.expectApproxEqRel(wide[0], wide[1], 0.15);
    try testing.expectApproxEqRel(bright[0], bright[1], 0.15);
}

test "effects: a sheet that the graphics card refused a step of is an answer that says so, and no file" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    defer gpu_errors.resetForTest();
    const ops = rig.fixture.session.ops();
    try rig.fixture.write("effects/burn.effect.json",
        \\{"length": 0.2, "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 16, "pours": [{"radius": 0.3, "fuel": 14}]}]}
    );
    const request: api.BakeEffectRequest = .{ .name = "burn", .columns = 2, .rows = 1, .side = 16, .out = "assets/textures/burn.six.png", .checkpoint = false };
    // A step of the air, and what is read back of it.
    for (0..2) |piece| {
        gpu_errors.refuseForTest(@intCast(piece), 1);
        const refused = try ops.bakeEffect(allocator, request);
        defer refused.deinit();
        try testing.expect(std.mem.indexOf(u8, refused.refused, "the graphics card refused") != null);
        try testing.expect(!rig.fixture.session.project.exists(request.out));
    }
    gpu_errors.refuseForTest(0, 0);
    const baked = try ops.bakeEffect(allocator, request);
    defer baked.deinit();
    try testing.expectEqualStrings("", baked.refused);
}

test "effects: no frame of a sheet shows the one beside it, however large or small it is drawn" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // Frames of eight pixels, red and green like a chessboard; the first one is
    // green, and nothing gets as far as the second.
    const side = 64;
    var board: [side * side * 4]u8 = undefined;
    for (0..side) |row| for (0..side) |column| {
        const red = (row / 8 + column / 8) % 2 == 1;
        board[(row * side + column) * 4 ..][0..4].* = if (red) .{ 255, 0, 0, 255 } else .{ 0, 255, 0, 255 };
    };
    const file = try png.encodeRgba(allocator, side, side, &board);
    defer allocator.free(file);
    try rig.fixture.write("assets/textures/board.png", file);
    try rig.fixture.write("effects/board.effect.json",
        \\{"length": 0.5, "emitters": [
        \\ {"name": "large", "burst": 1, "life": 100, "size": 1.6, "offset": [0, 1, 0], "sprite": "textures/board.png", "sheet": {"columns": 8, "rows": 8, "blend": false}},
        \\ {"name": "middle", "burst": 1, "life": 100, "size": 0.4, "offset": [1.1, 1, 0], "sprite": "textures/board.png", "sheet": {"columns": 8, "rows": 8, "blend": false}},
        \\ {"name": "small", "burst": 1, "life": 100, "size": 0.12, "offset": [-1, 1, 0], "sprite": "textures/board.png", "sheet": {"columns": 8, "rows": 8, "blend": false}}]}
    );
    const strip = try rig.fixture.session.ops().effectStrip(allocator, .{ .name = "board", .frames = 1, .width = 320, .height = 240, .light = "night" });
    defer strip.deinit();
    try testing.expectEqualStrings("", strip.refused);
    var image = try rig.picture(strip.path);
    defer image.deinit(allocator);
    var reds: usize = 0;
    for (0..image.rgba.len / 4) |at| {
        const pixel = image.rgba[at * 4 ..][0..4];
        // (The words on the picture are as blue as they are red.)
        reds += @intFromBool(@as(u32, pixel[0]) > @as(u32, pixel[2]) + 24 and 2 * @as(u32, pixel[0]) > pixel[1]);
    }
    errdefer std.debug.print("{d} pixels green, {d} with some red\n", .{ greens(&image), reds });
    try testing.expect(greens(&image) > 2000);
    try testing.expectEqual(@as(usize, 0), reds);
}

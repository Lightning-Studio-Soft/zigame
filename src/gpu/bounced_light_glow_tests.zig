//! What glows, and how much of that the other things in a room have of it at each quality
//! (`gpu/glow_share.zig`; docs/RENDERING.md → "What glows").
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const path_tracer = @import("path_tracer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const World = @import("../ecs/world.zig").World;
const png = @import("../image/png.zig");
const support = @import("trace_test_support.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const Quality = components.EnvironmentBouncedLight;
const width: u32 = 320;
const height: u32 = 180;

/// A room without a window, 6 m wide and 8 m deep, and what glows in it.
const Room = struct {
    renderer: WorldRenderer,
    world: World,
    sky: Entity,
    glowing: Entity,
    /// How high it is inside.
    high: f32,
    /// Where its picture is, when something glows by one.
    files: ?testing.TmpDir = null,

    const Kind = enum { living_low, living_high, kitchen, panel, floor, tiles, crystals, lines, windows, eyes };

    fn init(room: *Room, kind: Kind) !void {
        const device = try headless.sharedDevice();
        room.* = .{ .renderer = .init(allocator, device.device, device.queue), .world = .init(allocator), .sky = undefined, .glowing = undefined, .high = if (kind == .living_high) 2.75 else 2.6 };
        errdefer room.deinit();
        switch (kind) {
            .lines, .windows, .eyes => try room.draw(kind),
            else => {},
        }
        room.sky = try room.world.createEntity();
        try room.world.setComponent(room.sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 } });
        const white = paint(.{ 0.82, 0.8, 0.76 });
        const wood = paint(.{ 0.42, 0.4, 0.34 });
        _ = try room.build(.{ -3, -0.3, -5 }, .{ 3, 0, 3 }, paint(.{ 0.5, 0.42, 0.34 }));
        _ = try room.build(.{ -3.2, 0, -5.2 }, .{ -3, room.high, 3.2 }, white);
        _ = try room.build(.{ 3, 0, -5.2 }, .{ 3.2, room.high, 3.2 }, white);
        _ = try room.build(.{ -3, 0, -5.2 }, .{ 3, room.high, -5 }, white);
        _ = try room.build(.{ -3, 0, 3 }, .{ 3, room.high, 3.2 }, white);
        _ = try room.build(.{ -3.2, room.high, -5.2 }, .{ 3.2, room.high + 0.2, 3.2 }, white);
        _ = try room.build(.{ -0.6, 0.38, -3 }, .{ 0.6, 0.42, -2.4 }, wood);
        switch (kind) {
            // A strip 2 cm wide in a trough under the ceiling.
            .living_low, .living_high => {
                const top = room.high - 0.31;
                _ = try room.build(.{ -3, top - 0.04, -5 }, .{ 3, top, -4.75 }, white);
                _ = try room.build(.{ -3, top, -4.77 }, .{ 3, top + 0.06, -4.75 }, white);
                room.glowing = try room.build(.{ -2.9, top, -4.97 }, .{ 2.9, top + 0.02, -4.95 }, lit(.{ 1, 0.72, 0.43 }, 28));
            },
            // One under the cupboards, seen from the whole room.
            .kitchen => {
                _ = try room.build(.{ -1.8, 0, -5 }, .{ 1.8, 0.9, -4.4 }, wood);
                _ = try room.build(.{ -1.8, 1.45, -5 }, .{ 1.8, 2.15, -4.65 }, wood);
                room.glowing = try room.build(.{ -1.7, 1.43, -4.72 }, .{ 1.7, 1.45, -4.7 }, lit(.{ 1, 0.85, 0.62 }, 28));
            },
            // A flat lamp on the ceiling, 60 cm wide and 1 cm thick.
            .panel => room.glowing = try room.build(.{ -0.3, room.high - 0.03, -2.3 }, .{ 0.3, room.high - 0.02, -1.7 }, lit(.{ 1, 0.9, 0.75 }, 12)),
            // A floor that glows, in one plate.
            .floor => room.glowing = try room.build(.{ -1.6, 0, -4.2 }, .{ 1.6, 0.02, -1 }, lit(.{ 0.4, 0.8, 1 }, 1.5)),
            // And in 256 tiles, each too small by itself.
            .tiles => for (0..256) |number| {
                const at = [2]f32{ -1.6 + @as(f32, @floatFromInt(number % 16)) * 0.2, -4.2 + @as(f32, @floatFromInt(number / 16)) * 0.2 };
                room.glowing = try room.build(.{ at[0], 0, at[1] }, .{ at[0] + 0.2, 0.02, at[1] + 0.2 }, lit(.{ 0.4, 0.8, 1 }, 1.5));
            },
            // Twenty crystals 6 cm wide around one place.
            .crystals => for (0..20) |number| {
                const turn: f32 = @floatFromInt(number);
                const out = 0.12 * @sqrt(turn);
                const at = [2]f32{ out * @cos(turn * 2.4), -2.6 + out * @sin(turn * 2.4) };
                room.glowing = try room.build(.{ at[0] - 0.03, 0, at[1] - 0.03 }, .{ at[0] + 0.03, 0.3 + 0.01 * turn, at[1] + 0.03 }, lit(.{ 0.3, 1, 0.7 }, 8));
            },
            // A panel on the wall, 2 m wide and 1 m high, with two lines of 1 cm along it.
            .lines => room.glowing = try room.build(.{ -1, 0.9, -5 }, .{ 1, 1.9, -4.95 }, shining(.{ 1, 0.85, 0.62 }, 28)),
            // The front of a house, with eight windows of which two are dark.
            .windows => room.glowing = try room.build(.{ -3, 0, -5 }, .{ 3, room.high, -4.9 }, shining(.{ 1, 0.8, 0.5 }, 3)),
            // A statue whose eyes glow, each 3 cm wide.
            .eyes => room.glowing = try room.build(.{ -0.3, 0, -4 }, .{ 0.3, 2, -3.6 }, shining(.{ 1, 0.2, 0.1 }, 28)),
        }
    }

    fn deinit(room: *Room) void {
        room.world.deinit();
        room.renderer.deinit();
        if (room.files) |*files| files.cleanup();
    }

    /// The picture by which `kind` glows, white on black.
    fn draw(room: *Room, kind: Kind) !void {
        const side = 256;
        const pixels = try allocator.alloc([4]u8, side * side);
        defer allocator.free(pixels);
        for (pixels, 0..) |*pixel, index| {
            const at = [2]usize{ index % side, index / side };
            const shines = switch (kind) {
                .lines => (at[1] >= 80 and at[1] < 83) or (at[1] >= 172 and at[1] < 175),
                .windows => at[0] % 64 >= 16 and at[0] % 64 < 48 and at[1] % 128 >= 40 and at[1] % 128 < 96 and index / side / 128 * 4 + at[0] / 64 != 2 and index / side / 128 * 4 + at[0] / 64 != 5,
                .eyes => at[1] >= 30 and at[1] < 34 and ((at[0] >= 90 and at[0] < 103) or (at[0] >= 153 and at[0] < 166)),
                else => false,
            };
            pixel.* = if (shines) @splat(255) else .{ 0, 0, 0, 255 };
        }
        room.files = testing.tmpDir(.{});
        const files = &room.files.?;
        try files.dir.createDirPath(testing.io, "assets");
        const bytes = try png.encodeRgba(allocator, side, side, std.mem.sliceAsBytes(pixels));
        defer allocator.free(bytes);
        try files.dir.writeFile(testing.io, .{ .sub_path = "assets/glow.png", .data = bytes });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        room.renderer.setAssetRoot(buffer[0..try files.dir.realPath(testing.io, &buffer)]);
    }

    /// `lit`, by the picture `draw` made.
    fn shining(colour: [3]f32, strength: f32) components.MaterialComponent {
        var material = lit(colour, strength);
        material.setEmissiveTexture("assets/glow.png");
        return material;
    }

    fn paint(colour: [3]f32) components.MaterialComponent {
        return .{ .base_color = .{ colour[0], colour[1], colour[2], 1 }, .roughness = 0.95 };
    }

    fn lit(colour: [3]f32, strength: f32) components.MaterialComponent {
        var material = paint(.{ 0.8, 0.8, 0.8 });
        material.emissive = .{ colour[0], colour[1], colour[2], 1 };
        material.emissive_strength = strength;
        return material;
    }

    fn build(room: *Room, low: [3]f32, high: [3]f32, material: components.MaterialComponent) !Entity {
        const entity = try room.world.createEntity();
        try room.world.setComponent(entity, Transform, .{
            .position = math.vec3((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2),
            .rotation = Transform.ident.rotation,
            .scale = math.vec3(high[0] - low[0], high[1] - low[1], high[2] - low[2]),
        });
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        try room.world.setComponent(entity, components.MeshRenderer, renderer);
        try room.world.setComponent(entity, components.MaterialComponent, material);
        return entity;
    }

    /// Five lamps along the trough's strip.
    fn hangLamps(room: *Room) !void {
        for ([_]f32{ -2.4, -1.2, 0, 1.2, 2.4 }) |along| {
            const lamp = try room.world.createEntity();
            try room.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(along, room.high - 0.19, -4.86)));
            try room.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.72, 0.43, 1 }, .intensity = 1.6, .range = 9 });
        }
    }

    /// How brightly the thing glows, all else as it is.
    fn glow(room: *Room, strength: f32) void {
        room.world.getComponentMut(room.glowing, components.MaterialComponent).?.emissive_strength = strength;
    }

    /// What a player sees who stands in it.
    fn picture(room: *Room, quality: Quality, options: ?path_tracer.Options) ![]u8 {
        room.world.getComponentMut(room.sky, components.Environment).?.bounced_light = quality;
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(-0.9, 1.65, 1.6), math.vec3(0.2, 1.35, -5));
        view.fov_y = math.toRadians(65);
        const device = try headless.sharedDevice();
        room.renderer.path_traced = options;
        defer room.renderer.path_traced = null;
        return headless.renderToPixels(allocator, &room.renderer, device.instance, &room.world, view.camera(), width, height, 0, null);
    }
};

/// How uneven the wall to the left is, as a share of its light: how far small places of it are
/// from what is around them.
fn blotchesOf(picture: []const u8) f64 {
    var squares: f64 = 0;
    var light: f64 = 0;
    var places: f64 = 0;
    var row: usize = 60;
    while (row < 120) : (row += 3) {
        var column: usize = 16;
        while (column < 60) : (column += 3) {
            const here = lightAround(picture, column, row, 2);
            const off = here - lightAround(picture, column, row, 10);
            squares += off * off;
            light += here;
            places += 1;
        }
    }
    return @sqrt(squares / places) / @max(light / places, 0.01);
}

/// The mean of the green around a pixel, `far` to every side.
fn lightAround(picture: []const u8, column: usize, row: usize, far: usize) f64 {
    var sum: f64 = 0;
    for (row - far..row + far + 1) |down| {
        for (column - far..column + far + 1) |across| sum += @floatFromInt(picture[(down * width + across) * 4 + 1]);
    }
    return sum / @as(f64, @floatFromInt((2 * far + 1) * (2 * far + 1)));
}

/// The mean over every channel, of 255.
fn meanOf(picture: []const u8) f64 {
    var sum: f64 = 0;
    for (picture, 0..) |value, index| sum += if (index % 4 == 3) 0 else @floatFromInt(value);
    return sum / @as(f64, @floatFromInt(picture.len / 4 * 3));
}

/// Shares of the pixels that are lighter or darker by more than a hair, and the most of 255
/// a pixel is whiter in the first.
fn apart(first: []const u8, second: []const u8) struct { f64, u8 } {
    var other: usize = 0;
    var most: u8 = 0;
    for (0..first.len / 4) |pixel| {
        var off: u8 = 0;
        for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |one, two| {
            off = @max(off, @max(one, two) - @min(one, two));
            most = @max(most, one -| two);
        }
        other += @intFromBool(off > 1);
    }
    return .{ @as(f64, @floatFromInt(other)) / @as(f64, @floatFromInt(first.len / 4)), most };
}

test "bounced_light: a strip two centimetres wide leaves no blotch on a wall at any quality, and still glows itself" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for ([_]Room.Kind{ .kitchen, .living_low, .living_high }) |kind| {
        var room: Room = undefined;
        try room.init(kind);
        defer room.deinit();
        try room.hangLamps();
        for ([_]Quality{ .low, .medium, .high }) |quality| {
            room.glow(28);
            const drawn = try room.picture(quality, null);
            defer allocator.free(drawn);
            // The same room with a strip that is out: only the strip is another.
            room.glow(0);
            const out = try room.picture(quality, null);
            defer allocator.free(out);
            var name: [64]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "strip {s} {s}", .{ @tagName(kind), @tagName(quality) }), width, height, &.{ drawn, out });
            const share, const most = apart(drawn, out);
            lab.say("strip {s} {s}: {d:.4} of the pixels are others with it, {d} lighter at most\n", .{ @tagName(kind), @tagName(quality), share, most });
            errdefer std.debug.print("{s}, {s}: {d:.4} of the pixels are others with the strip, {d} lighter at most\n", .{ @tagName(kind), @tagName(quality), share, most });
            // The strip is some three pixels high at most, and a third of the picture wide.
            try testing.expect(share < 0.012);
            if (kind == .kitchen) try testing.expect(most > 100);
        }
    }
}

test "bounced_light: lamps in a row along a strip light a room alike at every quality, wherever its ceiling is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var least: f64 = 255;
    var most: f64 = 0;
    for ([_]Room.Kind{ .living_low, .living_high }) |kind| {
        var room: Room = undefined;
        try room.init(kind);
        defer room.deinit();
        try room.hangLamps();
        for ([_]Quality{ .low, .medium, .high }) |quality| {
            const drawn = try room.picture(quality, null);
            defer allocator.free(drawn);
            var name: [64]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "strip and lamps {s} {s}", .{ @tagName(kind), @tagName(quality) }), width, height, &.{drawn});
            const light = meanOf(drawn);
            lab.say("strip and lamps {s} {s}: {d:.1} of 255\n", .{ @tagName(kind), @tagName(quality), light });
            least = @min(least, light);
            most = @max(most, light);
        }
    }
    errdefer std.debug.print("rooms with lamps along a strip are {d:.1} to {d:.1} of 255 light\n", .{ least, most });
    // Black it was at one ceiling and lit at the other, by the strip alone.
    try testing.expect(least > 25);
    try testing.expect(most < least * 1.15);
}

test "bounced_light: a panel sixty centimetres wide and one thick lights its room as it does in a traced picture" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var room: Room = undefined;
    try room.init(.panel);
    defer room.deinit();
    const traced = try room.picture(.high, .{ .samples = 1024 });
    defer allocator.free(traced);
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const drawn = try room.picture(quality, null);
        defer allocator.free(drawn);
        var name: [64]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "panel {s}", .{@tagName(quality)}), width, height, &.{ drawn, traced });
        lab.say("panel {s}: {d:.1} of 255, traced {d:.1}\n", .{ @tagName(quality), meanOf(drawn), meanOf(traced) });
        errdefer std.debug.print("a panel at {s}: {d:.1} of 255, traced {d:.1}\n", .{ @tagName(quality), meanOf(drawn), meanOf(traced) });
        try testing.expect(@abs(meanOf(drawn) - meanOf(traced)) < 0.12 * meanOf(traced));
    }
}

test "bounced_light: small glowing things light a room together as one large thing does" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // How light a room is with a floor in one plate, at each quality.
    var plate: [3]f64 = undefined;
    for ([_]Room.Kind{ .floor, .tiles, .crystals }) |kind| {
        var room: Room = undefined;
        try room.init(kind);
        defer room.deinit();
        const traced = try room.picture(.high, .{ .samples = 1024 });
        defer allocator.free(traced);
        const right = meanOf(traced);
        for ([_]Quality{ .low, .medium, .high }, &plate) |quality, *whole| {
            const drawn = try room.picture(quality, null);
            defer allocator.free(drawn);
            var name: [64]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "together {s} {s}", .{ @tagName(kind), @tagName(quality) }), width, height, &.{ drawn, traced });
            const light = meanOf(drawn);
            lab.say("together {s} {s}: {d:.1} of 255, traced {d:.1}\n", .{ @tagName(kind), @tagName(quality), light, right });
            errdefer std.debug.print("together {s} {s}: {d:.1} of 255, traced {d:.1}\n", .{ @tagName(kind), @tagName(quality), light, right });
            // Thin things that stand in the way of each other are lit softer than they should.
            try testing.expectApproxEqRel(right, light, @as(f64, if (kind == .crystals) 0.25 else 0.12));
            if (kind == .floor) whole.* = light;
            if (kind == .tiles) try testing.expectApproxEqAbs(whole.*, light, 1);
        }
    }
}

test "bounced_light: lines painted on a panel light its room no more than a strip does, at every quality" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var room: Room = undefined;
    try room.init(.lines);
    defer room.deinit();
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const drawn = try room.picture(quality, null);
        defer allocator.free(drawn);
        var name: [64]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "painted lines {s}", .{@tagName(quality)}), width, height, &.{drawn});
        const light = meanOf(drawn);
        lab.say("painted lines {s}: {d:.2} of 255\n", .{ @tagName(quality), light });
        errdefer std.debug.print("painted lines {s}: {d:.2} of 255\n", .{ @tagName(quality), light });
        // Counted as large as their panel they gave 27, with blotches at high.
        try testing.expect(light < 2.5);
    }
}

test "bounced_light: the lit windows painted on a house light what is before it as they do in a traced picture" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var room: Room = undefined;
    try room.init(.windows);
    defer room.deinit();
    const traced = try room.picture(.high, .{ .samples = 1024 });
    defer allocator.free(traced);
    const right = meanOf(traced);
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const drawn = try room.picture(quality, null);
        defer allocator.free(drawn);
        var name: [64]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "painted windows {s}", .{@tagName(quality)}), width, height, &.{ drawn, traced });
        const light = meanOf(drawn);
        lab.say("painted windows {s}: {d:.2} of 255, traced {d:.2}, a wall uneven by {d:.4}\n", .{ @tagName(quality), light, right, blotchesOf(drawn) });
        errdefer std.debug.print("painted windows {s}: {d:.2} of 255, traced {d:.2}\n", .{ @tagName(quality), light, right });
        try testing.expectApproxEqRel(right, light, 0.12);
    }
}

test "bounced_light: eyes painted on a statue glow and light nothing" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var room: Room = undefined;
    try room.init(.eyes);
    defer room.deinit();
    try room.hangLamps();
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        room.glow(28);
        const drawn = try room.picture(quality, null);
        defer allocator.free(drawn);
        room.glow(0);
        const out = try room.picture(quality, null);
        defer allocator.free(out);
        var name: [64]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "painted eyes {s}", .{@tagName(quality)}), width, height, &.{ drawn, out });
        const share, const most = apart(drawn, out);
        lab.say("painted eyes {s}: {d:.4} of the pixels are others with them, {d} lighter at most\n", .{ @tagName(quality), share, most });
        errdefer std.debug.print("painted eyes {s}: {d:.4} of the pixels are others with them, {d} lighter at most\n", .{ @tagName(quality), share, most });
        // The eyes themselves are 120 pixels.
        try testing.expect(share < 0.003);
        try testing.expect(most > 100);
    }
}

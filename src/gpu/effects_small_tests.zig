//! Small sparks of an effect on a picture whose scene is drawn smaller: as
//! bright and as many as when every pixel is drawn, hidden by what stands
//! before them and by the smoke they lie in, none lost and none drawn twice
//! while it comes nearer, and nothing of one left once it has gone.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const effects_draw = @import("effects_draw.zig");
const reference_picture = @import("reference_picture.zig");
const picture_error = @import("picture_error.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;
const Settings = rendering_settings.Settings;
const wide = 320;
const high = 180;
const pixels_of = wide * high;

const smaller = [_]Settings{
    .{ .resolution = .{ .scale = 0.5 } },
    .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } },
    .{ .resolution = .{ .scale = 0.4 } },
};

const sparks =
    \\{"length": 9, "emitters": [{"name": "sparks", "burst": 260, "life": 9, "speed": 0.2, "shape": {"kind": "box", "size": [6, 3, 1]},
    \\  "size": 0.09, "sprite": "soft", "color": "#ffd080", "glow": 4, "lit": 0, "blend": "additive"}]}
;

/// Before the sparks, seen from the camera: large soft puffs.
const smoke =
    \\{"length": 9, "emitters": [{"name": "smoke", "burst": 90, "life": 9, "speed": 0, "shape": {"kind": "sphere", "radius": 0.7},
    \\  "size": 1.4, "sprite": "soft", "color": "#606060", "lit": 1}]}
;

/// Which parts of the stage play.
const Plays = struct { sparks: bool = true, smoke: bool = false, post: bool = false };

/// The tenth picture of a film of it; the caller frees it.
fn film(plays: Plays, as_light: bool, settings: Settings) ![]u8 {
    var studio = try stageOf(plays, as_light);
    defer studio.deinit();
    studio.settings = settings;
    return pictures(&studio, 10);
}

fn stageOf(plays: Plays, as_light: bool) !Studio {
    var studio = try Studio.init(.none);
    errdefer studio.deinit();
    studio.renderer.film = true;
    const world = &studio.world;
    const sun = studio.sun;
    world.getComponentMut(sun, components.Environment).?.* = .{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.02, 1 } };
    const camera = studio.camera;
    if (as_light) world.getComponentMut(camera, components.PostProcess).?.bloom = 0 else world.removeComponent(camera, components.PostProcess);
    if (plays.post) try Studio.block(world, "Post", .{ 0, 0, 2 }, .{ 0.7, 8, 0.1 });
    studio.eye = .lookingAt(math.vec3(0, 0, 6), math.vec3(0, 0, 0));
    try studio.put("sparks", sparks);
    try studio.put("smoke", smoke);
    if (plays.sparks) _ = try studio.play(&.{ .name = "sparks", .seed = 5 });
    if (plays.smoke) _ = try studio.play(&.{ .name = "smoke", .seed = 5, .place = .{ .position = .{ 0, 0, 2 } } });
    return studio;
}

fn pictures(studio: *Studio, count: usize) ![]u8 {
    for (1..count) |_| {
        studio.run(1);
        allocator.free(try studio.picture(wide, high));
    }
    studio.run(1);
    return studio.picture(wide, high);
}

/// How far `pixel` is over `dark`, as light: 1 is white over black.
fn over(pixels: []const u8, dark: []const u8, pixel: usize) f64 {
    var sum: f64 = 0;
    for (0..3) |channel| {
        const one = @as(f64, @floatFromInt(pixels[pixel * 4 + channel])) / 255;
        const other = @as(f64, @floatFromInt(dark[pixel * 4 + channel])) / 255;
        sum += std.math.pow(f64, one, 2.2) - std.math.pow(f64, other, 2.2);
    }
    return sum / 3;
}

/// How bright the pixels `mask` holds are over `dark`, on average.
fn meanOver(pixels: []const u8, dark: []const u8, mask: []const bool) f64 {
    var sum: f64 = 0;
    var count: f64 = 0;
    for (mask, 0..) |is, pixel| if (is) {
        sum += over(pixels, dark, pixel);
        count += 1;
    };
    return if (count > 0) sum / count else 0;
}

test "effects: small sparks are as bright and as many on a smaller scene as when every pixel is drawn" {
    for ([_]bool{ false, true }) |as_light| {
        const every = try film(.{}, as_light, .{});
        defer allocator.free(every);
        const dark = try film(.{ .sparks = false }, as_light, .{});
        defer allocator.free(dark);
        const mask = try allocator.alloc(bool, pixels_of);
        defer allocator.free(mask);
        var count: usize = 0;
        for (mask, 0..) |*is, pixel| {
            is.* = over(every, dark, pixel) > 0.12;
            count += @intFromBool(is.*);
        }
        try testing.expect(count > 150);
        const whole = meanOver(every, dark, mask);
        for (smaller, 0..) |settings, number| {
            const shown = try film(.{}, as_light, settings);
            defer allocator.free(shown);
            try picture_error.dump(if (as_light) "effects-small-light" else "effects-small-shown", shown, wide, high);
            const now = meanOver(shown, dark, mask);
            var alight: usize = 0;
            for (0..pixels_of) |pixel| alight += @intFromBool(over(shown, dark, pixel) > 0.12);
            errdefer std.debug.print("smaller {d}, {s}: {d:.3} where a spark is, {d:.3} when all is drawn; {d} pixels alight, {d}\n", .{ number, if (as_light) "as light" else "as shown", now, whole, alight, count });
            try testing.expect(now > 0.85 * whole and now < 1.15 * whole);
            try testing.expect(alight * 100 > count * 85 and alight * 100 < count * 115);
        }
    }
}

test "effects: on a smaller scene small sparks are hidden by a post, and by the smoke before them, as on a whole one" {
    const Case = struct { plays: Plays, columns: [2]usize, rows: [2]usize };
    const cases = [_]Case{
        // The post is 0.7 m wide, four metres off.
        .{ .plays = .{ .post = true }, .columns = .{ wide / 2 - 10, wide / 2 + 10 }, .rows = .{ 20, high - 20 } },
        .{ .plays = .{ .smoke = true }, .columns = .{ wide / 2 - 16, wide / 2 + 16 }, .rows = .{ high / 2 - 16, high / 2 + 16 } },
    };
    for (cases, 0..) |case, number| {
        const mask = try allocator.alloc(bool, pixels_of);
        defer allocator.free(mask);
        for (mask, 0..) |*is, pixel| {
            const column = pixel % wide;
            const row = pixel / wide;
            is.* = column >= case.columns[0] and column < case.columns[1] and row >= case.rows[0] and row < case.rows[1];
        }
        var bare = case.plays;
        bare.sparks = false;
        for ([_]Settings{ .{}, smaller[0], smaller[1] }, 0..) |settings, scale| {
            const with = try film(case.plays, true, settings);
            defer allocator.free(with);
            const without = try film(bare, true, settings);
            defer allocator.free(without);
            const open = try film(.{}, true, settings);
            defer allocator.free(open);
            const empty = try film(.{ .sparks = false }, true, settings);
            defer allocator.free(empty);
            const shine = meanOver(with, without, mask);
            const free = meanOver(open, empty, mask);
            errdefer std.debug.print("case {d}, scale {d}: {d:.4} through it, {d:.4} without it\n", .{ number, scale, shine, free });
            try testing.expect(free > 0.004);
            try testing.expect(shine < 0.12 * free);
        }
    }
}

test "effects: a spark that comes nearer is whole on every size of scene, half small and half large too" {
    // One soft light in the middle, from three pixels of a halved scene to
    // fifteen.
    const one =
        \\{"length": 9, "emitters": [{"name": "spark", "burst": 1, "life": 9, "speed": 0, "size": 0.2, "sprite": "soft", "color": "#ffffff", "glow": 1, "lit": 0, "blend": "BLEND"}]}
    ;
    for ([_][]const u8{ "additive", "alpha" }) |blend| {
        const text = try std.mem.replaceOwned(u8, allocator, one, "BLEND", blend);
        defer allocator.free(text);
        for ([_]f32{ 7, 4, 3, 2.4, 1.9, 1.4 }) |far| {
            var sums: [2]f64 = undefined;
            for (&sums, [_]Settings{ .{}, smaller[1] }) |*sum, settings| {
                var studio = try stageOf(.{ .sparks = false }, true);
                defer studio.deinit();
                studio.settings = settings;
                studio.eye = .lookingAt(math.vec3(0, 0, far), math.vec3(0, 0, 0));
                const empty = try pictures(&studio, 2);
                defer allocator.free(empty);
                try studio.put("one", text);
                _ = try studio.play(&.{ .name = "one" });
                const lit = try pictures(&studio, 2);
                defer allocator.free(lit);
                sum.* = 0;
                for (0..pixels_of) |pixel| sum.* += over(lit, empty, pixel);
            }
            errdefer std.debug.print("{s}, {d} m off: {d:.2} pixels of light when all is drawn, {d:.2} on half\n", .{ blend, far, sums[0], sums[1] });
            try testing.expect(sums[0] > 1);
            try testing.expectApproxEqRel(sums[0], sums[1], 0.12);
        }
    }
}

test "effects: a scene as large as its window makes nothing for small sparks" {
    var studio = try stageOf(.{}, true);
    defer studio.deinit();
    allocator.free(try pictures(&studio, 2));
    const small = &studio.renderer.effect_draw.small;
    for ([_]*const effects_draw.TwoPipelines{ &small.small, &small.large }) |kind| try testing.expect(kind.made[0] == null);
    studio.settings = smaller[0];
    allocator.free(try pictures(&studio, 2));
    for ([_]*const effects_draw.TwoPipelines{ &small.small, &small.large }) |kind| try testing.expect(kind.made[0] != null);
}

test "effects: what has gone leaves nothing in a picture that is rebuilt over time" {
    var studio = try stageOf(.{ .sparks = false }, true);
    defer studio.deinit();
    studio.settings = smaller[0];
    const empty = try pictures(&studio, 12);
    defer allocator.free(empty);
    try studio.put("ball",
        \\{"length": 9, "emitters": [{"name": "ball", "burst": 12, "life": 9, "speed": 0, "size": 1.6, "sprite": "soft", "color": "#ff8030", "glow": 6, "lit": 0, "blend": "additive"}]}
    );
    const handle = try studio.play(&.{ .name = "ball" });
    const lit = try pictures(&studio, 8);
    defer allocator.free(lit);
    try reference_picture.expectNotSame(empty, lit);
    _ = studio.system.stop(handle, .now);
    const after = try pictures(&studio, 1);
    defer allocator.free(after);
    var most: f64 = 0;
    for (0..pixels_of) |pixel| most = @max(most, @abs(over(after, empty, pixel)));
    errdefer std.debug.print("{d:.4} of it is left on the next picture\n", .{most});
    try testing.expect(most < 0.01);
}

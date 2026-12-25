//! Where a glow, a puff or a beam stands in the floor or in a wall, no line
//! shows that it is a flat picture; and what lies along a wall is not lost to
//! that. And what lies on the floor is not smeared where it is seen almost edge
//! on.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const look_at = @import("../effects/look_at.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const components = @import("../components/mod.zig");

const testing = std.testing;
const allocator = testing.allocator;

const wide = 480;
const high = 300;

/// How light the pixel at `column` and `row` is.
fn lightAt(pixels: []const u8, column: usize, row: usize) i32 {
    const at = (row * wide + column) * 4;
    return @divTrunc(@as(i32, pixels[at]) + pixels[at + 1] + pixels[at + 2], 3);
}

/// The largest step in what is new in `pixels`, from one row to the next, of
/// 255: the line something is cut along. One pixel alone is no line, so it is
/// the step a fortieth of the picture's columns have at least.
fn edgeIn(pixels: []const u8, empty: []const u8) i32 {
    var worst: [wide]i32 = @splat(0);
    for (&worst, 0..) |*most, column| {
        var before = lightAt(pixels, column, 0) - lightAt(empty, column, 0);
        for (1..high) |row| {
            const now = lightAt(pixels, column, row) - lightAt(empty, column, row);
            most.* = @max(most.*, @as(i32, @intCast(@abs(now - before))));
            before = now;
        }
    }
    std.mem.sort(i32, &worst, {}, std.sort.desc(i32));
    return worst[wide / 40];
}

/// How much lighter `pixels` is than `empty`, all together.
fn lightIn(pixels: []const u8, empty: []const u8) f64 {
    var sum: f64 = 0;
    for (0..high) |row| for (0..wide) |column| {
        sum += @floatFromInt(@max(lightAt(pixels, column, row) - lightAt(empty, column, row), 0));
    };
    return sum;
}

/// How much the light in `pixels` is apart from that in `other`, each over its
/// own empty picture, as a share of it: 0 is the same light in the same places.
fn apartIn(pixels: []const u8, empty: []const u8, other: []const u8, other_empty: []const u8) f64 {
    var apart: f64 = 0;
    var whole: f64 = 0;
    for (0..high) |row| for (0..wide) |column| {
        const here: f64 = @floatFromInt(@max(lightAt(pixels, column, row) - lightAt(empty, column, row), 0));
        const there: f64 = @floatFromInt(@max(lightAt(other, column, row) - lightAt(other_empty, column, row), 0));
        apart += @abs(here - there);
        whole += there;
    };
    return apart / whole;
}

/// Take the block called `name` out of the picture, or put it back.
fn sink(studio: *Studio, name: []const u8, down: bool) void {
    for (studio.world.entitiesWith(components.MeshRenderer)) |entity| {
        const own = studio.world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, own, name)) continue;
        const transform = studio.world.getComponentMut(entity, Transform).?;
        transform.position[1] += if (down) -60 else 60;
    }
}

/// `round`: it turns to the camera, so it is a ball or a rod with its foot in
/// the floor (`effects_ball_tests.zig` holds it against one).
const Shown = struct { name: []const u8, part: []const u8, soft: []const u8 = "", round: bool = false };

/// All of them low over the floor, so that it cuts them where they are
/// brightest or thickest.
const standing = [_]Shown{
    // Its middle is on the floor, as that of a laser held at one's feet is.
    .{ .name = "mouth", .round = true, .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"sprite\": \"glow\", \"size\": 0.5, \"color\": \"#ff9088\", \"glow\": 5, \"blend\": \"additive\"" },
    .{ .name = "glow", .round = true, .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.15, 0], \"sprite\": \"glow\", \"size\": 1.4, \"color\": \"#ff8040\", \"glow\": 6, \"blend\": \"additive\"" },
    .{ .name = "flash", .round = true, .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.3, 0], \"sprite\": \"glow\", \"size\": 3, \"color\": \"#fff0d0\", \"glow\": 14, \"blend\": \"additive\"" },
    .{ .name = "named", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.5, 0], \"sprite\": \"glow\", \"size\": 3, \"color\": \"#fff0d0\", \"glow\": 14, \"blend\": \"additive\"", .soft = ", \"soft\": 0.4" },
    .{ .name = "puff", .round = true, .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 2, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.1, 0], \"sprite\": \"soft\", \"size\": 1.6, \"color\": \"#ffffff\"" },
    .{ .name = "door", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.2, 0], \"facing\": \"front\", \"sprite\": \"glow\", \"size\": 1.6, \"color\": \"#40a0ff\", \"glow\": 5, \"blend\": \"additive\"" },
    .{ .name = "beam", .round = true, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-1.2, 0.04, 0], \"to\": [1.2, 0.04, 0], \"color\": \"#40ff60\", \"glow\": 6, \"width\": 0.7" },
    // A streak, long along the floor: a ball drawn out, not one in its middle.
    .{ .name = "streak", .round = true, .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"direction\": [1, 0, 0], \"speed\": 0.2, \"stretch\": 9, \"offset\": [0, 0.08, 0], \"sprite\": \"soft\", \"size\": 0.7, \"color\": \"#ffffff\"" },
    .{ .name = "band", .part = "\"ribbons\": [{\"name\": \"one\", \"from\": [0, -0.5, 0], \"to\": [0, 0.8, 0], \"seconds\": 0.5, \"sprite\": \"soft\", \"color\": \"#ffffff\", \"glow\": 1" },
};

/// `shown` as its file says it, or cut hard.
fn put(studio: *Studio, shown: *const Shown, hard: bool) !void {
    var text: [512]u8 = undefined;
    try studio.put(shown.name, try std.fmt.bufPrint(&text, "{{\"length\": 9, {s}{s}}}]}}", .{ shown.part, if (hard) ", \"soft\": 0" else shown.soft }));
}

const Way = enum { whole, half, simple };

fn drawn(studio: *Studio, shown: *const Shown, hard: bool, way: Way) ![]u8 {
    try put(studio, shown, hard);
    studio.system.simple = way == .simple;
    studio.renderer.effect_draw.halving = if (way == .half) .always else .never;
    // (A band stays a while where the blade went, whoever stopped it.)
    studio.system.clear();
    const handle = try studio.play(&.{ .name = shown.name, .seed = 3 });
    // (A blade that rests leaves no band.)
    for (0..12) |tick| {
        if (std.mem.eql(u8, shown.name, "band")) _ = studio.system.move(handle, .{ .position = .{ @as(f32, @floatFromInt(tick)) / 9 - 0.6, 0, 0 } });
        studio.run(1);
    }
    return studio.picture(wide, high);
}

test "effects: what stands in the floor shows no line where the floor cuts it, whole, at half the resolution and the simple way" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0.9, 3.2), math.vec3(0, 0.35, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    var bad: usize = 0;
    for (&standing) |*shown| for (std.enums.values(Way)) |way| {
        const cut = try drawn(&studio, shown, true, way);
        defer allocator.free(cut);
        const pixels = try drawn(&studio, shown, false, way);
        defer allocator.free(pixels);
        var name: [64]u8 = undefined;
        look_at.save(allocator, try std.fmt.bufPrint(&name, "soft-{s}-{t}-cut", .{ shown.name, way }), cut, wide, high);
        look_at.save(allocator, try std.fmt.bufPrint(&name, "soft-{s}-{t}", .{ shown.name, way }), pixels, wide, high);
        const hard = edgeIn(cut, empty);
        const own = edgeIn(pixels, empty);
        const light = lightIn(pixels, empty) / lightIn(cut, empty);
        // The line is there to be seen, and gone; what is above it is not, and
        // what is round has its foot besides. (Half the resolution blurs the
        // cut too.)
        const most = @min(40, if (way == .half) @divTrunc(2 * hard, 3) else @divTrunc(hard, 2));
        if (hard < 40 or own > most or light < @as(f64, if (shown.round) 1.02 else 0.8) or light > 1.4) {
            std.debug.print("{s}, {t}: a step of {d} where it is cut hard, {d} as it is; {d:.2} of its light\n", .{ shown.name, way, hard, own, light });
            bad += 1;
        }
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "effects: a flash on a wall and a door of light along one are as bright as if there were no wall" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    // The wall's face is 3.8 metres back.
    const on_wall = [_]struct { name: []const u8, eye: [3]f32, part: []const u8 }{
        .{ .name = "flash", .eye = .{ 0, 1.4, 0.5 }, .part = "\"offset\": [0, 1.4, -3.78], \"sprite\": \"flare\", \"size\": 1.5" },
        .{ .name = "door", .eye = .{ 3.4, 1.4, -2.2 }, .part = "\"offset\": [0, 1.4, -3.75], \"facing\": \"front\", \"sprite\": \"circle\", \"size\": 2" },
        // It lies on the ground, which is not flat everywhere.
        .{ .name = "ring", .eye = .{ 0, 1.2, 3 }, .part = "\"offset\": [0, 0.05, 0], \"facing\": \"up\", \"sprite\": \"ring\", \"size\": 2" },
    };
    for (&on_wall) |*one| {
        studio.eye = .lookingAt(math.vec3(one.eye[0], one.eye[1], one.eye[2]), if (std.mem.eql(u8, one.name, "ring")) math.vec3(0, 0, 0) else math.vec3(0, 1.4, -3.8));
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        var light: [2]f64 = undefined;
        for (&light, [_][]const u8{ ", \"soft\": 0", "" }) |*much, soft| {
            var text: [512]u8 = undefined;
            try studio.put(one.name, try std.fmt.bufPrint(&text, "{{\"length\": 9, \"emitters\": [{{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"color\": \"#ffc080\", \"glow\": 2, \"blend\": \"additive\", {s}{s}}}]}}", .{ one.part, soft }));
            const handle = try studio.play(&.{ .name = one.name });
            defer _ = studio.system.stop(handle, .now);
            studio.run(6);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            var name: [64]u8 = undefined;
            look_at.save(allocator, try std.fmt.bufPrint(&name, "along-{s}{s}", .{ one.name, if (soft.len > 0) "-cut" else "" }), pixels, wide, high);
            much.* = lightIn(pixels, empty);
        }
        errdefer std.debug.print("{s}: {d:.0} of light where it is cut hard, {d:.0} as it is\n", .{ one.name, light[0], light[1] });
        try testing.expect(light[0] > 10_000);
        try testing.expect(light[1] > 0.95 * light[0]);
    }
}

test "effects: a circle on the floor is not smeared sideways where it is seen almost edge on" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0.6, 5), math.vec3(0, 0, 0));
    for ([_]struct { name: []const u8, part: []const u8 }{
        .{ .name = "mark", .part = "\"decals\": [{\"name\": \"one\", \"stays\": 9, \"fade_in\": 0, \"depth\": 1, \"glow\": 1, " },
        .{ .name = "sprite", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.02, 0], \"facing\": \"up\", " },
    }) |lying| {
        var text: [512]u8 = undefined;
        try studio.put(lying.name, try std.fmt.bufPrint(&text, "{{\"length\": 9, {s}\"sprite\": \"circle\", \"size\": 3, \"color\": \"#ffffff\"}}]}}", .{lying.part}));
        const handle = try studio.play(&.{ .name = lying.name });
        defer _ = studio.system.stop(handle, .now);
        studio.run(6);
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        look_at.save(allocator, lying.name, pixels, wide, high);
        // All the way from dark to light and back along the rows it is in: its
        // lines are there one by one, or a grey disc is.
        var steps: u32 = 0;
        for (100..180) |row| for (120..360) |column| {
            steps += @abs(lightAt(pixels, column, row) - lightAt(pixels, column - 1, row));
        };
        errdefer std.debug.print("the {s}: {d} from dark to light and back\n", .{ lying.name, steps });
        // (20,000 with a sampler that reads the same way in both directions, 40,000 with one that follows the slant.)
        try testing.expect(steps > 30_000);
    }
}

test "effects: a glow a little in a wall is seen, and one behind a wall or a post is behind it" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const Case = struct { name: []const u8, place: [3]f32, eye: [3]f32, toward: [3]f32, least: f64, most: f64 };
    // The wall's face is 3.8 metres back; the pillar's side is at 2.25, its
    // face at 1.15 and its back at 1.85.
    const cases = [_]Case{
        .{ .name = "struck", .place = .{ 0, 1.4, -3.82 }, .eye = .{ 0, 1.4, 0.5 }, .toward = .{ 0, 1.4, -3.8 }, .least = 0.9, .most = 1.1 },
        // (The side of the ball that is farther off is in the wall.)
        .{ .name = "struck-aside", .place = .{ 0, 1.4, -3.82 }, .eye = .{ 3, 1.4, -1.5 }, .toward = .{ 0, 1.4, -3.8 }, .least = 0.75, .most = 1.1 },
        .{ .name = "behind", .place = .{ 0, 1.4, -3.95 }, .eye = .{ 0, 1.4, 0.5 }, .toward = .{ 0, 1.4, -3.8 }, .least = 0, .most = 0.01 },
        // (Nearer to it, the half of it that is turned to the eye looks out.)
        .{ .name = "behind-aside", .place = .{ 0, 1.4, -4.5 }, .eye = .{ 3, 1.4, -1.5 }, .toward = .{ 0, 1.4, -3.8 }, .least = 0, .most = 0.01 },
        // Half of it looks out past the post.
        .{ .name = "post", .place = .{ 2.25, 1, -2.2 }, .eye = .{ 2.25, 1, 2 }, .toward = .{ 2.25, 1, -2 }, .least = 0.35, .most = 0.65 },
    };
    for (&cases) |*case| {
        studio.eye = .lookingAt(math.vec3(case.eye[0], case.eye[1], case.eye[2]), math.vec3(case.toward[0], case.toward[1], case.toward[2]));
        var light: [2]f64 = undefined;
        // With nothing there but the glow, and among it all.
        for (&light, [_]bool{ true, false }) |*much, alone| {
            for ([_][]const u8{ "Wall", "Pillar" }) |name| if (alone) sink(&studio, name, true);
            defer for ([_][]const u8{ "Wall", "Pillar" }) |name| if (alone) sink(&studio, name, false);
            studio.system.clear();
            const empty = try studio.picture(wide, high);
            defer allocator.free(empty);
            var text: [512]u8 = undefined;
            try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, \"emitters\": [{{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"sprite\": \"glow\", \"size\": 1.2, \"color\": \"#ffc080\", \"glow\": 3, \"blend\": \"additive\"}}]}}", .{}));
            _ = try studio.play(&.{ .name = "one", .place = .{ .position = case.place } });
            studio.run(6);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            var name: [64]u8 = undefined;
            look_at.save(allocator, try std.fmt.bufPrint(&name, "hides-{s}{s}", .{ case.name, if (alone) "-alone" else "" }), pixels, wide, high);
            much.* = lightIn(pixels, empty);
        }
        errdefer std.debug.print("{s}: {d:.0} of light alone, {d:.0} here\n", .{ case.name, light[0], light[1] });
        try testing.expect(light[0] > 10_000);
        try testing.expect(light[1] >= case.least * light[0] and light[1] <= case.most * light[0]);
    }
}

test "effects: a glow a long way behind a post is not seen over its side or its top" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    // One sees the post's left side, or its top, almost edge on, and the glow
    // is on the side they look to: 1.35 metres behind them and 0.6 before the
    // wall.
    for ([_]struct { name: []const u8, eye: [3]f32, place: [3]f32 }{
        .{ .name = "side", .eye = .{ 1.95, 1, 1 }, .place = .{ 2.15, 1, -3.2 } },
        .{ .name = "top", .eye = .{ 2.6, 2.3, 1 }, .place = .{ 2.6, 2.1, -3.2 } },
    }) |case| {
        studio.eye = .lookingAt(math.vec3(case.eye[0], case.eye[1], case.eye[2]), math.vec3(case.place[0], case.place[1], case.place[2]));
        studio.system.clear();
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        var pictures: [2][]u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made]) |pixels| allocator.free(pixels);
        for ([_][]const u8{ ", \"soft\": 0", "" }) |soft| {
            var text: [512]u8 = undefined;
            try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, \"emitters\": [{{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"sprite\": \"circle\", \"size\": 1, \"color\": \"#ffc080\", \"glow\": 1, \"blend\": \"additive\"{s}}}]}}", .{soft}));
            studio.system.clear();
            _ = try studio.play(&.{ .name = "one", .place = .{ .position = case.place } });
            studio.run(6);
            pictures[made] = try studio.picture(wide, high);
            made += 1;
            var name: [64]u8 = undefined;
            look_at.save(allocator, try std.fmt.bufPrint(&name, "beside-{s}{s}", .{ case.name, if (soft.len > 0) "-cut" else "" }), pictures[made - 1], wide, high);
        }
        const apart = apartIn(pictures[1], empty, pictures[0], empty);
        errdefer std.debug.print("{s}: {d:.0} of light where the post cuts it hard, {d:.3} of it is elsewhere as it is\n", .{ case.name, lightIn(pictures[0], empty), apart });
        try testing.expect(lightIn(pictures[0], empty) > 10_000);
        try testing.expect(apart < 0.02);
    }
}

test "effects: a glow on the floor has a soft foot a long way off too, and to a camera without perspective" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("one", "{\"length\": 9, \"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 0.05, 0], \"sprite\": \"glow\", \"size\": 1, \"color\": \"#ffc080\", \"glow\": 5, \"blend\": \"additive\"}]}");
    for ([_][]const u8{ "far", "flat" }) |name| {
        // Sixteen metres off, as a person sees it through a scope: less than
        // six degrees above the floor.
        studio.eye = .lookingAt(math.vec3(0, 1.6, 13), math.vec3(0, 0.1, -3));
        studio.eye.fov_y = math.toRadians(8.0);
        if (std.mem.eql(u8, name, "flat")) {
            studio.eye = .lookingAt(math.vec3(0, 0.9, 0.2), math.vec3(0, 0.1, -3));
            studio.eye.mode = .orthographic;
            studio.eye.ortho_size = 1.1;
        }
        // On its floor, and with none there.
        var pictures: [2][]u8 = undefined;
        var empties: [2][]u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made], empties[0..made]) |pixels, empty| {
            allocator.free(pixels);
            allocator.free(empty);
        };
        for ([_]bool{ false, true }) |bare| {
            if (bare) sink(&studio, "Floor", true);
            defer if (bare) sink(&studio, "Floor", false);
            studio.system.clear();
            empties[made] = try studio.picture(wide, high);
            errdefer allocator.free(empties[made]);
            _ = try studio.play(&.{ .name = "one", .place = .{ .position = .{ 0, 0, -3 } } });
            studio.run(6);
            pictures[made] = try studio.picture(wide, high);
            made += 1;
        }
        look_at.save(allocator, name, pictures[0], wide, high);
        const light = lightIn(pictures[0], empties[0]) / lightIn(pictures[1], empties[1]);
        const step = edgeIn(pictures[0], empties[0]);
        errdefer std.debug.print("{s}: {d:.2} of the light it has with no floor there, a step of {d}\n", .{ name, light, step });
        try testing.expect(lightIn(pictures[1], empties[1]) > 10_000);
        try testing.expect(light > 0.5 and light < 1 and step < 40);
    }
}

test "effects: a puff that sinks into the floor goes little by little" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0.9, 3.2), math.vec3(0, 0.35, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    try studio.put("puff", "{\"length\": 9, \"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"sprite\": \"soft\", \"size\": 1.6, \"color\": \"#ffffff\"}]}");
    var first: f64 = 0;
    var before: f64 = 0;
    var most: f64 = 0;
    // A centimetre at a time, as slow smoke sinks.
    for (0..28) |step| {
        studio.system.clear();
        _ = try studio.play(&.{ .name = "puff", .seed = 3, .place = .{ .position = .{ 0, 0.08 - 0.01 * @as(f32, @floatFromInt(step)), 0 } } });
        studio.run(6);
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        const light = lightIn(pixels, empty);
        if (step == 0) first = light else most = @max(most, @abs(before - light) / first);
        before = light;
    }
    errdefer std.debug.print("{d:.3} of it went at once, {d:.2} of it is left\n", .{ most, before / first });
    // (What is above the floor of it is still there.)
    try testing.expect(before > 0.1 * first and before < 0.7 * first);
    try testing.expect(most < 0.2);
}

/// What plays behind the wall, large and low, so that a good deal of it lies
/// over the floor before the wall too.
const hidden = [_]Shown{
    .{ .name = "glow", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"offset\": [0, 1, 0], \"sprite\": \"glow\", \"size\": 4, \"color\": \"#ff8040\", \"glow\": 14, \"blend\": \"additive\"" },
    .{ .name = "puff", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 3, \"life\": 9, \"speed\": 0, \"offset\": [0, 1, 0], \"sprite\": \"soft\", \"size\": 4, \"color\": \"#ffffff\"" },
    .{ .name = "sparks", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 200, \"life\": 9, \"speed\": 0, \"shape\": {\"kind\": \"box\", \"size\": [4, 0.6, 0.1]}, \"offset\": [0, 0.3, 0], \"sprite\": \"glow\", \"size\": 0.03, \"color\": \"#ffffff\", \"glow\": 20, \"blend\": \"additive\"" },
    .{ .name = "beam", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-2, 0.3, 0], \"to\": [2, 0.3, 0], \"color\": \"#40ff60\", \"glow\": 6, \"width\": 1.6" },
    .{ .name = "trail", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"offset\": [-1.5, 0.3, 0], \"direction\": [1, 0, 0], \"speed\": 14, \"sprite\": \"glow\", \"size\": 1.6, \"color\": \"#ffffff\", \"draw\": \"trail\", \"trail\": 0.4" },
};

test "effects: nothing that plays behind a wall is seen, on the wall or on the floor before it" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    // The wall's back is 4.2 metres off.
    const eyes = [_][2][3]f32{ .{ .{ 0, 1.6, 3 }, .{ 0, 0.8, -4 } }, .{ .{ 0, 3, -1 }, .{ 0, 0, -3.8 } }, .{ .{ 3, 1.4, -1 }, .{ 0, 0.4, -3.8 } } };
    var bad: usize = 0;
    for (eyes, 0..) |eye, view| {
        studio.eye = .lookingAt(math.vec3(eye[0][0], eye[0][1], eye[0][2]), math.vec3(eye[1][0], eye[1][1], eye[1][2]));
        studio.system.clear();
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        for (&hidden) |*shown| for (std.enums.values(Way)) |way| for ([_]f32{ 0.3, 1.5, 6 }) |behind| {
            studio.system.simple = way == .simple;
            studio.renderer.effect_draw.halving = if (way == .half) .always else .never;
            var pictures: [2][]u8 = undefined;
            var made: usize = 0;
            defer for (pictures[0..made]) |one| allocator.free(one);
            for (&pictures, [_]bool{ false, true }) |*picture, hard| {
                try put(&studio, shown, hard);
                studio.system.clear();
                _ = try studio.play(&.{ .name = shown.name, .seed = 3, .place = .{ .position = .{ 0, 0, -4.2 - behind } } });
                studio.run(12);
                picture.* = try studio.picture(wide, high);
                made += 1;
            }
            const pixels = pictures[0];
            const cut = pictures[1];
            var most: i32 = 0;
            var other: usize = 0;
            for (0..wide * high) |pixel| {
                // (Seen from above, a card so near the wall leans out of it.)
                if (!std.mem.eql(u8, cut[pixel * 4 ..][0..3], empty[pixel * 4 ..][0..3])) continue;
                var apart: i32 = 0;
                for (pixels[pixel * 4 ..][0..3], empty[pixel * 4 ..][0..3]) |one, was| apart = @max(apart, @as(i32, @intCast(@abs(@as(i32, one) - was))));
                most = @max(most, apart);
                other += @intFromBool(apart > 0);
            }
            if (other == 0) continue;
            var name: [64]u8 = undefined;
            look_at.save(allocator, try std.fmt.bufPrint(&name, "hidden-{s}-{t}-{d}-{d}", .{ shown.name, way, view, behind }), pixels, wide, high);
            std.debug.print("{s}, {t}, seen from {d}, {d:.1} m behind the wall: {d} pixels are other than without it, by up to {d}\n", .{ shown.name, way, view, behind, other, most });
            bad += 1;
        };
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

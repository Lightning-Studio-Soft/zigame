//! What a picture takes over of the light of the one before it (`light_keep.zig`), seen: beside every picture stands the
//! one of a second renderer that asks for every texel anew (`BouncedLight.kept_pictures` = 1) and has drawn all the same
//! pictures before. The probes of both learn the same, so whatever differs comes from what was taken over.
//!
//! An empty file `.zig-cache/light_lab/keep` asks for all films, and `keep-qualities` for `medium` and `high` as well.
const std = @import("std");
const wgpu = @import("wgpu");
const bounced_light = @import("bounced_light.zig");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const light_picture = @import("light_picture.zig");
const support = @import("trace_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Quality = components.EnvironmentBouncedLight;
const EntityCamera = world_renderer.EntityCamera;
/// How large the pictures are, and on a card that is slow.
const screen = [2]u32{ 640, 360 };
const small_screen = [2]u32{ 160, 90 };
const square = 8;
const beige = components.MaterialComponent{ .base_color = .{ 0.75, 0.7, 0.6, 1 }, .roughness = 0.9 };
const red = components.MaterialComponent{ .base_color = .{ 0.8, 0.15, 0.1, 1 }, .roughness = 0.9 };

/// How far two pictures are apart, of 255.
const Off = struct {
    /// The farthest square of 8 by 8 pixels, in the farthest of its three colours, and where it is.
    square: f32 = 0,
    at: [2]usize = .{ 0, 0 },
    /// The farthest pixel, and the mean of all.
    pixel: u8 = 0,
    mean: f32 = 0,

    fn of(one: []const u8, other: []const u8, sides: [2]u32) Off {
        const width: usize = sides[0];
        const height: usize = sides[1];
        var out = Off{};
        var sum: f64 = 0;
        var y: usize = 0;
        while (y + square <= height) : (y += square) {
            var x: usize = 0;
            while (x + square <= width) : (x += square) {
                var sums: [3]i32 = @splat(0);
                for (0..square) |row| for (0..square) |column| for (&sums, 0..) |*total, lane| {
                    const at = ((y + row) * width + x + column) * 4 + lane;
                    const off = @as(i32, one[at]) - other[at];
                    total.* += off;
                    out.pixel = @max(out.pixel, @as(u8, @intCast(@abs(off))));
                    sum += @floatFromInt(@abs(off));
                };
                for (sums) |total| {
                    const off = @as(f32, @floatFromInt(@abs(total))) / (square * square);
                    if (off > out.square) out = .{ .square = off, .at = .{ x, y }, .pixel = out.pixel };
                }
            }
        }
        out.mean = @floatCast(sum / @as(f64, @floatFromInt(width * height * 3)));
        return out;
    }

    /// How far one square is, in the farthest of its three colours.
    fn ofSquare(one: []const u8, other: []const u8, width: usize, from: [2]usize) f32 {
        var sums: [3]i32 = @splat(0);
        for (0..square) |row| for (0..square) |column| for (&sums, 0..) |*total, lane| {
            const at = ((from[1] + row) * width + from[0] + column) * 4 + lane;
            total.* += @as(i32, one[at]) - other[at];
        };
        var farthest: u32 = 0;
        for (sums) |total| farthest = @max(farthest, @abs(total));
        return @as(f32, @floatFromInt(farthest)) / (square * square);
    }

    /// The farthest square again, each held against the nearest of several pictures.
    fn ofNearest(one: []const u8, others: []const []const u8, sides: [2]u32) Off {
        const width: usize = sides[0];
        var out = Off{};
        var y: usize = 0;
        while (y + square <= sides[1]) : (y += square) {
            var x: usize = 0;
            while (x + square <= width) : (x += square) {
                var nearest = std.math.inf(f32);
                for (others) |other| nearest = @min(nearest, ofSquare(one, other, width, .{ x, y }));
                if (nearest > out.square) out = .{ .square = nearest, .at = .{ x, y } };
            }
        }
        return out;
    }

    fn worst(self: Off, other: Off) Off {
        var out = if (self.square >= other.square) self else other;
        out.pixel = @max(self.pixel, other.pixel);
        out.mean = @max(self.mean, other.mean);
        return out;
    }
};

/// So many pictures of a light that rests are looked at, and so many are drawn from one to the next: seven and a half seconds.
const moments = 16;
const moment_pictures = 30;

/// How the pictures of a light that rests differ. What is far away has light from a few rays of every picture, so two pictures
/// are never quite the same there.
const Long = struct {
    /// The one that takes over from the one that asks for all, at the same moment.
    apart: Off = .{},
    /// The means of all moments of the two: what is left is no chance.
    means: Off = .{},
    /// And each from its own first picture, as the light flickers.
    itself: [2]Off = .{ .{}, .{} },
};

/// A world and a renderer that draws one picture of it after another, as a window's.
const Side = struct {
    world: World,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    counted: wgpu.WGPUBuffer,

    fn init(self: *Side, kept_pictures: u32, sides: [2]u32) !void {
        const device = try headless.sharedDevice();
        self.* = .{
            .world = .init(allocator),
            .renderer = .init(allocator, device.device, device.queue),
            .target = try .create(device.device, sides[0], sides[1]),
            .counted = compute.createStorageBuffer(device.device, "light_counted", light_picture.counted_bytes) orelse return error.OutOfMemory,
        };
        self.renderer.bounced.kept_pictures = kept_pictures;
    }

    fn deinit(self: *Side) void {
        wgpu.wgpuBufferRelease(self.counted);
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
    }

    fn draw(self: *Side, from: EntityCamera) !void {
        const device = try headless.sharedDevice();
        try self.renderer.render(&self.world, from.camera(), &self.target, 0);
        _ = wgpu.wgpuDevicePoll(device.device, 1, null);
        self.renderer.light_picture.?.counted = self.counted;
    }

    /// A sun that has just come is a light that leapt, and for a second and a half every texel asks: not for this one.
    fn calm(self: *Side) void {
        self.renderer.bounced.live.?.leaps = .{};
    }

    fn shown(self: *Side) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.readback(allocator, device.instance, device.device, device.queue, &self.target);
    }

    /// How many of them it asked for with all looks, since the plain ones can't tell.
    fn askedWhole(self: *Side) !u32 {
        const lists = try support.readBuffer(allocator, u32, try headless.sharedDevice(), self.counted, 2);
        defer allocator.free(lists);
        return lists[1];
    }

    /// How many texels the last picture asked for: those that share what they find, and with something narrow.
    fn asked(self: *Side) ![2]u32 {
        const lists = try support.readBuffer(allocator, u32, try headless.sharedDevice(), self.counted, 4);
        defer allocator.free(lists);
        return .{ lists[3] + lists[1], lists[0] };
    }

    /// The most of them in so many pictures one after the other.
    fn mostAsked(self: *Side, pictures: usize) ![2]u32 {
        var most: [2]u32 = @splat(0);
        for (0..pictures) |_| {
            try self.draw(in_street);
            for (&most, try self.asked()) |*highest, now| highest.* = @max(highest.*, now);
        }
        return most;
    }
};

/// The two beside each other: the first takes over what it can, and the second asks for all of it.
const Two = struct {
    sides: [2]Side,
    size: [2]u32,

    fn init(size: [2]u32) !*Two {
        const self = try allocator.create(Two);
        errdefer allocator.destroy(self);
        try self.sides[0].init((bounced_light.BouncedLight{}).kept_pictures, size);
        try self.sides[1].init(1, size);
        self.size = size;
        return self;
    }

    fn deinit(self: *Two) void {
        for (&self.sides) |*side| side.deinit();
        allocator.destroy(self);
    }

    fn stand(self: *Two, mesh: []const u8, position: [3]f32, scale: [3]f32, material: components.MaterialComponent) !Entity {
        var made: [2]Entity = undefined;
        for (&self.sides, &made) |*side, *entity| {
            entity.* = try side.world.createEntity();
            var transform = Transform.ident;
            transform.position = math.vec3(position[0], position[1], position[2]);
            transform.scale = math.vec3(scale[0], scale[1], scale[2]);
            try side.world.setComponent(entity.*, Transform, transform);
            var renderer = components.MeshRenderer{};
            renderer.setMesh(mesh);
            try side.world.setComponent(entity.*, components.MeshRenderer, renderer);
            try side.world.setComponent(entity.*, components.MaterialComponent, material);
        }
        try testing.expectEqual(made[0], made[1]);
        return made[0];
    }

    fn set(self: *Two, entity: Entity, comptime Component: type, value: Component) !void {
        for (&self.sides) |*side| try side.world.setComponent(entity, Component, value);
    }

    fn move(self: *Two, entity: Entity, position: [3]f32) !void {
        for (&self.sides) |*side| {
            var transform = side.world.getComponent(entity, Transform).?.*;
            transform.position = math.vec3(position[0], position[1], position[2]);
            try side.world.setComponent(entity, Transform, transform);
        }
    }

    fn make(self: *Two) !Entity {
        var made: [2]Entity = undefined;
        for (&self.sides, &made) |*side, *entity| entity.* = try side.world.createEntity();
        return made[0];
    }

    /// A street of houses with a bright sky, low sun and red wall ends, and slim posts before them. Its sun.
    fn street(self: *Two, quality: Quality) !Entity {
        _ = try self.stand("cube", .{ 0, -0.5, 0 }, .{ 60, 1, 60 }, beige);
        for (0..5) |number| {
            const along = @as(f32, @floatFromInt(number)) * 8 - 18;
            _ = try self.stand("cube", .{ -6, 3, along }, .{ 4, 6, 6 }, if (number % 2 == 0) beige else red);
            _ = try self.stand("cube", .{ 6, 3, along + 3 }, .{ 4, 6, 6 }, beige);
            _ = try self.stand("cube", .{ -3, 1.5, along + 2 }, .{ 0.1, 3, 0.1 }, red);
        }
        const sun = try self.make();
        var towards = Transform.ident;
        towards.rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), -0.9);
        try self.set(sun, Transform, towards);
        try self.set(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.8, 1 }, .intensity = 6 });
        try self.set(try self.make(), components.Environment, .{ .sky = .gradient, .bounced_light = quality });
        return sun;
    }

    /// From where to where a box goes, and what it is of.
    const Box = struct { [3]f32, [3]f32, components.MaterialComponent };

    fn build(self: *Two, box: Box, x: f32) !void {
        const least, const most, const material = box;
        var middle: [3]f32 = undefined;
        var sides: [3]f32 = undefined;
        for (&middle, &sides, least, most) |*at, *side, from, to| {
            at.* = (from + to) / 2;
            side.* = to - from;
        }
        middle[0] += x;
        _ = try self.stand("cube", middle, sides, material);
    }

    /// A house at night between two rows of street lamps, ninety of them.
    fn lamps(self: *Two, quality: Quality) !void {
        const wall = components.MaterialComponent{ .base_color = .{ 0.75, 0.7, 0.62, 1 }, .roughness = 0.95 };
        const stone = components.MaterialComponent{ .base_color = .{ 0.4, 0.39, 0.37, 1 }, .roughness = 0.95 };
        const iron = components.MaterialComponent{ .base_color = .{ 0.2, 0.2, 0.2, 1 }, .roughness = 0.95 };
        const head = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.85, 0.6, 1 }, .emissive_strength = 20 };
        for ([_]Box{ .{ .{ -40, -0.3, -60 }, .{ 40, 0, 40 }, stone }, .{ .{ -9, 0, -9 }, .{ 7, 7, -5 }, wall }, .{ .{ -20, 0, 14 }, .{ 20, 8, 18 }, wall } }) |box| try self.build(box, 0);
        for (0..90) |number| {
            const x = @as(f32, @floatFromInt(number / 2)) * 3 - 66;
            const z: f32 = if (number % 2 == 1) 9 else -1;
            try self.build(.{ .{ -0.05, 0, z - 0.05 }, .{ 0.05, 4.4, z + 0.05 }, iron }, x);
            try self.build(.{ .{ -0.2, 4.4, z - 0.2 }, .{ 0.2, 4.5, z + 0.2 }, head }, x);
        }
        try self.night(quality);
    }

    /// No sun, and next to nothing from the sky.
    fn night(self: *Two, quality: Quality) !void {
        try self.set(try self.make(), components.LightComponent, .{ .kind = .directional, .intensity = 0 });
        try self.set(try self.make(), components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.0022, 0.0034, 0.0068, 1 }, .horizon_color = .{ 0.006, 0.0068, 0.008, 1 }, .ground_color = .{ 0.0018, 0.00168, 0.00144, 1 }, .bounced_light = quality });
    }

    /// A lawn at night and a garage on it that is open in front, with a lamp panel under its ceiling, and three metres from it a barn.
    fn garage(self: *Two, quality: Quality, x: f32) !void {
        const white = components.MaterialComponent{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 };
        const barn = components.MaterialComponent{ .base_color = .{ 0.55, 0.22, 0.16, 1 }, .roughness = 0.95 };
        const lawn = components.MaterialComponent{ .base_color = .{ 0.3, 0.42, 0.2, 1 }, .roughness = 0.95 };
        const panel = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.9, .emissive = .{ 1, 0.93, 0.82, 1 }, .emissive_strength = 100 };
        for ([_]Box{
            .{ .{ -150, -0.3, -150 }, .{ 150, 0, 150 }, lawn },
            .{ .{ -1.8, 0, -6.2 }, .{ -1.6, 2.4, 0 }, white },
            .{ .{ 1.6, 0, -6.2 }, .{ 1.8, 2.4, 0 }, white },
            .{ .{ -1.6, 0, -6.2 }, .{ 1.6, 2.4, -6 }, white },
            .{ .{ -1.8, 2.4, -6.2 }, .{ 1.8, 2.6, 0 }, white },
            .{ .{ 4.85, 0, -12.2 }, .{ 5.1, 5, 0 }, barn },
            .{ .{ 5.1, 0, -0.2 }, .{ 7.9, 5, 0 }, barn },
            .{ .{ -0.3, 2.35, -3.3 }, .{ 0.3, 2.39, -2.7 }, panel },
        }) |box| try self.build(box, x);
        try self.night(quality);
    }

    /// A floor, a wall and a sun: the least there is to draw.
    fn corner(self: *Two) !void {
        _ = try self.stand("cube", .{ 0, -0.5, 0 }, .{ 20, 1, 20 }, beige);
        _ = try self.stand("cube", .{ 0, 1.5, -2 }, .{ 6, 3, 0.3 }, red);
        const sun = try self.make();
        var towards = Transform.ident;
        towards.rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), -0.9);
        try self.set(sun, Transform, towards);
        try self.set(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.8, 1 }, .intensity = 6 });
        try self.set(try self.make(), components.Environment, .{ .sky = .gradient, .bounced_light = .low });
    }

    /// A picture with each of the two.
    fn drawBoth(self: *Two, from: EntityCamera) ![2][]u8 {
        for (&self.sides) |*side| try side.draw(from);
        const one = try self.sides[0].shown();
        errdefer allocator.free(one);
        return .{ one, try self.sides[1].shown() };
    }

    /// And how far apart they are.
    fn draw(self: *Two, from: EntityCamera) !Off {
        const pictures = try self.drawBoth(from);
        defer for (pictures) |picture| allocator.free(picture);
        return .of(pictures[0], pictures[1], self.size);
    }

    /// How its light looks over some seconds in which nothing changes.
    fn overTime(self: *Two, from: EntityCamera, name: []const u8) !Long {
        const bytes = @as(usize, self.size[0]) * self.size[1] * 4;
        const sums = try allocator.alloc(u32, 2 * bytes);
        defer allocator.free(sums);
        @memset(sums, 0);
        const kept = try allocator.alloc(u8, 5 * bytes);
        defer allocator.free(kept);
        const firsts = [2][]u8{ kept[0..bytes], kept[bytes..][0..bytes] };
        const means = [2][]u8{ kept[2 * bytes ..][0..bytes], kept[3 * bytes ..][0..bytes] };
        var out = Long{};
        for (0..moments) |moment| {
            for (0..if (moment == 0) 1 else moment_pictures) |_| for (&self.sides) |*side| try side.draw(from);
            const pictures = [2][]u8{ try self.sides[0].shown(), try self.sides[1].shown() };
            defer for (pictures) |picture| allocator.free(picture);
            out.apart = out.apart.worst(.of(pictures[0], pictures[1], self.size));
            for (pictures, firsts, &out.itself, 0..) |picture, first, *itself, side| {
                if (moment == 0) @memcpy(first, picture);
                itself.* = itself.worst(.of(first, picture, self.size));
                for (sums[side * bytes ..][0..bytes], picture) |*sum, value| sum.* += value;
            }
        }
        for (means, 0..) |mean, side| for (mean, sums[side * bytes ..][0..bytes]) |*value, sum| {
            value.* = @intCast((sum + moments / 2) / moments);
        };
        out.means = .of(means[0], means[1], self.size);
        const apart = kept[4 * bytes ..];
        for (apart, means[0], means[1]) |*value, one, other| value.* = @intCast(std.math.clamp(128 + 16 * (@as(i32, one) - other), 0, 255));
        try lab.showPictures(name, self.size[0], self.size[1], &.{ means[0], means[1], apart });
        return out;
    }

    fn resize(self: *Two, size: [2]u32) !void {
        for (&self.sides) |*side| {
            side.target.deinit();
            side.target = try .create((try headless.sharedDevice()).device, size[0], size[1]);
        }
        self.size = size;
    }

    fn rest(self: *Two, from: EntityCamera) !void {
        for (&self.sides) |*side| {
            for (0..4000) |number| {
                try side.draw(from);
                const field = side.renderer.bounced.live.?;
                if (number > 4 and field.probes.atRest() and !field.collector.behind and field.collector.scene.whole()) break;
            } else return error.NeverAtRest;
        }
    }
};

fn qualities() []const Quality {
    return if (lab.wants("keep-qualities")) &.{ .low, .medium, .high } else &.{.low};
}

const in_street = EntityCamera.lookingAt(math.vec3(0.5, 1.7, 14), math.vec3(-1, 1.6, 0));

test "light_keep: on any card the pictures after the first take over what that one found" {
    const two = try Two.init(small_screen);
    defer two.deinit();
    // The probes learn nothing, which spares a software card their rays: all there is is the light of the sky and the sun.
    for (&two.sides) |*side| side.renderer.bounced.rounds = 0;
    try two.corner();
    const from = EntityCamera.lookingAt(math.vec3(2, 1.7, 5), math.vec3(0, 1, -1));
    _ = try two.draw(from);
    for (&two.sides) |*side| side.calm();
    var most = Off{};
    for (0..2) |_| most = most.worst(try two.draw(from));
    const pictures = [2][]u8{ try two.sides[0].shown(), try two.sides[1].shown() };
    defer for (pictures) |picture| allocator.free(picture);
    try lab.showPictures("keep, a corner", two.size[0], two.size[1], &.{ pictures[0], pictures[1] });
    const asked = [2][2]u32{ try two.sides[0].asked(), try two.sides[1].asked() };
    lab.say("keep, no rounds: a square by {d:.2} of 255, a pixel by {d}; {d} and {d} texels asked of {d} and {d}\n", .{ most.square, most.pixel, asked[0][0], asked[0][1], asked[1][0], asked[1][1] });
    try testing.expect(asked[1][0] > 500);
    try testing.expect(asked[0][0] * 100 <= asked[1][0] * 30);
    try testing.expect(most.square < 0.5 and most.pixel <= 2);
}

fn rested(quality: Quality, which: Filmed) !Long {
    const two = try Two.init(screen);
    defer two.deinit();
    if (which == .by_chance) two.sides[0].renderer.bounced.kept_pictures = 1;
    _ = try two.street(quality);
    try two.rest(in_street);
    if (which == .by_chance) for (0..7) |_| try two.sides[0].draw(in_street);
    const long = try two.overTime(in_street, if (which == .by_chance) "keep, at rest, by chance" else "keep, at rest");
    lab.say("keep, at rest, {t}, {t}: a square by {d:.2} of 255 at {d},{d}, a pixel by {d}; the means of {d} moments by {d:.2} at {d},{d}, a pixel by {d}, all by {d:.4}; from its own first picture by {d:.2} and by {d:.2}\n", .{ quality, which, long.apart.square, long.apart.at[0], long.apart.at[1], long.apart.pixel, moments, long.means.square, long.means.at[0], long.means.at[1], long.means.pixel, long.means.mean, long.itself[0].square, long.itself[1].square });
    return long;
}

test "light_keep: at rest what is taken over is what every texel finds that asks" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (qualities()) |quality| {
        const chance = try rested(quality, .by_chance);
        const long = try rested(quality, .taken_over);
        // It flickers no more than where all ask, and is as light on average as far as chance goes.
        try testing.expect(long.itself[0].square <= chance.itself[1].square * 1.25 + 0.5);
        try testing.expect(long.means.square <= chance.means.square * 1.25 + 0.5);
    }
}

test "light_keep: a quarter of the texels ask, all of them in the first picture and in no other, and what few rays have lit once more" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const two = try Two.init(screen);
    defer two.deinit();
    for (&two.sides) |*side| side.renderer.bounced.rounds = 40;
    _ = try two.street(.low);
    try two.sides[1].draw(in_street);
    try two.sides[1].draw(in_street);
    const all = try two.sides[1].asked();
    // The pictures are counted from the second on: the buffer is there after the first. In that one asks again what has its light
    // from rays. And while the probes learn, the light goes on changing here and there, and those ask in every picture.
    try two.sides[0].draw(in_street);
    two.sides[0].calm();
    const again = try two.sides[0].mostAsked(1);
    const began = try two.sides[0].mostAsked(12);
    try two.rest(in_street);
    // What was far from sure a moment ago gets surer for a while yet.
    for (0..60) |_| try two.sides[0].draw(in_street);
    const most = try two.sides[0].mostAsked(12);
    // A turn of a hundred degrees a second.
    var turned: [2]u32 = @splat(0);
    for (1..20) |number| {
        const angle = @as(f32, @floatFromInt(number)) * (100.0 / 60.0) * std.math.rad_per_deg;
        const eye = math.vec3(0.5, 1.7, 14);
        try two.sides[0].draw(EntityCamera.lookingAt(eye, math.vec3(0.5 + 10 * @sin(angle), 1.6, 14 - 10 * @cos(angle))));
        for (&turned, try two.sides[0].asked()) |*highest, now| highest.* = @max(highest.*, now);
    }
    lab.say("keep, asked of {d} and {d}: {d} and {d} at rest, {d} and {d} in a turn, {d} and {d} in the second picture, {d} and {d} after it\n", .{ all[0], all[1], most[0], most[1], turned[0], turned[1], again[0], again[1], began[0], began[1] });
    try testing.expect(all[0] > 1000);
    try testing.expect(again[0] * 100 <= all[0] * 90);
    try testing.expect(began[0] * 100 <= all[0] * 45);
    try testing.expect(most[0] * 100 <= all[0] * 27);
    try testing.expect(turned[0] * 100 <= all[0] * 45);
}

/// What changes before a camera, in a street with a shed that is open on one side.
const Film = enum {
    /// The camera goes on by a metre and a half, and turns on the spot by sixty degrees.
    walk,
    turn,
    /// Something large and fast goes by, and somebody steps in from between two houses and leaves again.
    car,
    person,
    lamp_out,
    /// The sun goes on by ten degrees.
    sun,
    door_closes,
    taken_away,
    resized,
    cut,

    /// The first picture that has changed, and the last one that has.
    fn changes(film: Film) [2]usize {
        return switch (film) {
            .walk, .sun => .{ 2, 61 },
            .turn => .{ 2, 37 },
            .car => .{ 2, 140 },
            .person => .{ 2, 151 },
            .door_closes => .{ 2, 31 },
            .lamp_out, .taken_away, .resized, .cut => .{ 2, 2 },
        };
    }
};

/// Dark dots: some pixels that are more than fifty of 255 darker than all of the other picture within two pixels of them. A post
/// some pixels wide that goes black changes no square by much, and is seen at once.
const Dots = struct {
    dots: usize = 0,
    /// Of the largest, and where that begins.
    pixels: usize = 0,
    at: [2]usize = .{ 0, 0 },

    fn of(one: []const u8, other: []const u8, sides: [2]u32) !Dots {
        const width: usize = sides[0];
        const height: usize = sides[1];
        const grey = [2][]i16{ try allocator.alloc(i16, width * height), try allocator.alloc(i16, width * height) };
        defer for (grey) |plane| allocator.free(plane);
        for (grey, [_][]const u8{ one, other }) |plane, picture| for (plane, 0..) |*light, at| {
            light.* = @intCast((77 * @as(u32, picture[at * 4]) + 150 * @as(u32, picture[at * 4 + 1]) + 29 * @as(u32, picture[at * 4 + 2])) >> 8);
        };
        const dark = try allocator.alloc(bool, width * height);
        defer allocator.free(dark);
        @memset(dark, false);
        for (2..height - 2) |row| for (2..width - 2) |column| {
            const at = row * width + column;
            if (grey[1][at] - grey[0][at] <= 50) continue;
            var least: i16 = 255;
            for (row - 2..row + 3) |by| least = @min(least, std.mem.min(i16, grey[1][by * width + column - 2 ..][0..5]));
            dark[at] = least - grey[0][at] > 50;
        };
        var out = Dots{};
        var open: std.ArrayList(usize) = .empty;
        defer open.deinit(allocator);
        for (0..dark.len) |begins| {
            if (!dark[begins]) continue;
            dark[begins] = false;
            try open.append(allocator, begins);
            var pixels: usize = 0;
            while (open.pop()) |at| {
                pixels += 1;
                for ([_]usize{ at - 1, at + 1, at - width, at + width }) |beside| if (dark[beside]) {
                    dark[beside] = false;
                    try open.append(allocator, beside);
                };
            }
            out.dots += 1;
            if (pixels > out.pixels) {
                out.pixels = pixels;
                out.at = .{ begins % width, begins / width };
            }
        }
        return out;
    }
};

test "light_keep: a dot is darker than all there is around it, not an edge that has moved" {
    const sides = [2]u32{ 16, 12 };
    var plain: [16 * 12 * 4]u8 = undefined;
    for (0..plain.len / 4) |at| @memset(plain[at * 4 ..][0..4], if (at % 16 < 8) 200 else 60);
    var other = plain;
    // The edge goes one pixel to the left, and beside it two pixels, one above the other, go dark.
    for (0..12) |row| @memset(other[(row * 16 + 7) * 4 ..][0..4], 60);
    try testing.expectEqual(@as(usize, 0), (try Dots.of(&other, &plain, sides)).dots);
    for ([_]usize{ 5, 6 }) |row| @memset(other[(row * 16 + 3) * 4 ..][0..4], 100);
    try testing.expectEqual(Dots{ .dots = 1, .pixels = 2, .at = .{ 3, 5 } }, try Dots.of(&other, &plain, sides));
    // The other way round they are light, and that is none.
    try testing.expectEqual(@as(usize, 0), (try Dots.of(&plain, &other, sides)).dots);
}

/// For how many pictures in a row one spot has been off by more than `least`. It goes along with what it shows, which in the
/// fastest film goes nineteen pixels sideways in a picture: one off right beside where another was is taken for the same.
/// Two spots that have nothing to do with each other are no trail, though one is off after the other.
const Trail = struct {
    least: f32,
    rows: [most_squares]u16 = @splat(0),
    across: usize = 0,
    most: u16 = 0,
    /// Where the longest ended, and in which picture.
    at: [2]usize = .{ 0, 0 },
    ends: usize = 0,

    const most_squares = 100 * 45;
    const beside = [2]usize{ 3, 1 };

    fn follow(self: *Trail, one: []const u8, other: []const u8, sides: [2]u32, number: usize) void {
        const across: usize = sides[0] / square;
        const down: usize = sides[1] / square;
        if (across != self.across) self.rows = @splat(0);
        self.across = across;
        var rows: [most_squares]u16 = @splat(0);
        for (0..down) |y| for (0..across) |x| {
            const from = [2]usize{ x * square, y * square };
            if (Off.ofSquare(one, other, sides[0], from) <= self.least) continue;
            var before: u16 = 0;
            for (y -| beside[1]..@min(y + beside[1] + 1, down)) |row| {
                for (x -| beside[0]..@min(x + beside[0] + 1, across)) |column| before = @max(before, self.rows[row * across + column]);
            }
            rows[y * across + x] = before + 1;
            if (before < self.most) continue;
            self.most = before + 1;
            self.at = from;
            self.ends = number;
        };
        self.rows = rows;
    }
};

test "light_keep: a trail is one spot that stays off, and goes along with what it shows" {
    const sides = [2]u32{ 64, 32 };
    const dark: [64 * 32 * 4]u8 = @splat(0);
    var shown = dark;
    var trail = Trail{ .least = 4 };
    const Spot = struct {
        fn set(picture: []u8, from: [2]usize, light: u8) void {
            for (0..square) |row| for (0..square) |column| {
                picture[((from[1] + row) * sides[0] + from[0] + column) * 4] = light;
            };
        }
    };
    // Three pictures of one that goes twenty pixels a picture, and then one at the other end.
    for ([_][2]usize{ .{ 0, 8 }, .{ 16, 8 }, .{ 40, 8 }, .{ 0, 8 } }, 0..) |from, number| {
        shown = dark;
        Spot.set(&shown, from, 5);
        trail.follow(&shown, &dark, sides, number);
    }
    try testing.expectEqual(3, trail.most);
    try testing.expectEqual([2]usize{ 40, 8 }, trail.at);
    try testing.expectEqual(2, trail.ends);
    // One that is off by just so much ends the row.
    trail = .{ .least = 4 };
    for ([_]u8{ 9, 9, 4, 9, 9, 9, 9 }, 0..) |light, number| {
        shown = dark;
        Spot.set(&shown, .{ 0, 8 }, light);
        trail.follow(&shown, &dark, sides, number);
    }
    try testing.expectEqual(4, trail.most);
    try testing.expectEqual(6, trail.ends);
}

/// How far the picture of one that takes over is from that of one that asks for all of it.
const Late = struct {
    /// In the first picture that has changed, and at most.
    first: Off = .{},
    most: Off = .{},
    most_at: usize = 0,
    /// And from the nearest of the last `lasts` pictures of the other one: what is left when a thing may be so late.
    late: Off = .{},
    late_at: usize = 0,
    /// Before anything has changed, and once it is long over.
    rest: Off = .{},
    after: Off = .{},
    /// The farthest square of every picture, and how long one spot stays off.
    all: [most_pictures]f32 = @splat(0),
    pictures: usize = 0,
    trail: Trail,

    const most_pictures = 220;
    const lasts = 4;
};

/// Which two are filmed: one that takes over beside one that asks for all of it, or two that do that. The second of those has drawn
/// a few pictures more, so the light of what is far away is of other rays: as far apart as those two are any two may be by chance.
const Filmed = enum { taken_over, by_chance };

/// After the last change so many pictures are looked at.
const looked_after = 60;
/// So much of 255 has to be missing for a trail, if two that ask for everything aren't farther apart.
const least_off = 4;

/// `least` is by how much a spot has to be off to leave a trail. Before it begins `waits` more pictures are drawn, so others of the texels
/// have their turn in its first one.
fn filmed(quality: Quality, film: Film, which: Filmed, least: f32, waits: usize) !Late {
    const two = try Two.init(screen);
    defer two.deinit();
    if (which == .by_chance) two.sides[0].renderer.bounced.kept_pictures = 1;
    // As many as light needs to be there: what those after them even out nobody waits for.
    for (&two.sides) |*side| side.renderer.bounced.rounds = 40;
    const sun = try two.street(quality);
    // The shed, and the door that slides before it out of the house beside it.
    _ = try two.stand("cube", .{ 2.5, 1.5, 3 }, .{ 3, 3, 0.1 }, beige);
    for ([_]f32{ 1, 4 }) |aside| _ = try two.stand("cube", .{ aside, 1.5, 5 }, .{ 0.1, 3, 4 }, beige);
    _ = try two.stand("cube", .{ 2.5, 3.05, 5 }, .{ 3.2, 0.1, 4 }, beige);
    const door = try two.stand("cube", .{ 5.6, 1.5, 7.1 }, .{ 3, 3, 0.1 }, red);
    const crate = try two.stand("cube", .{ -1.5, 0.8, 8 }, .{ 1.6, 1.6, 1.6 }, red);
    const car = try two.stand("cube", .{ -0.9, 0.9, -40 }, .{ 1.8, 1.4, 4.4 }, red);
    const person = try two.stand("cube", .{ -5.2, 0.9, 10 }, .{ 0.4, 1.8, 0.4 }, red);
    const lamp = try two.make();
    var at = Transform.ident;
    at.position = math.vec3(-3, 2, 6);
    try two.set(lamp, Transform, at);
    var bulb = components.LightComponent{ .kind = .point, .color = .{ 0.4, 0.6, 1, 1 }, .intensity = if (film == .lamp_out) 60 else 0, .range = 12, .cast_shadows = false };
    try two.set(lamp, components.LightComponent, bulb);
    try two.rest(in_street);
    if (which == .by_chance) for (0..7) |_| try two.sides[0].draw(in_street);
    for (0..waits) |_| for (&two.sides) |*side| try side.draw(in_street);
    var late = Late{ .trail = .{ .least = least } };
    // The last pictures of the one that asks for all, the newest first.
    var last: [Late.lasts][]u8 = undefined;
    var known: usize = 0;
    defer for (last[0..known]) |picture| allocator.free(picture);
    const changes = film.changes();
    late.pictures = changes[1] + looked_after;
    for (0..late.pictures) |number| {
        const done: f32 = @floatFromInt(@min(number, changes[1]) -| (changes[0] - 1));
        const seconds = done / 60.0;
        var from = in_street;
        const begins = number == changes[0];
        switch (film) {
            .walk => from = EntityCamera.lookingAt(math.vec3(0.5, 1.7, 14 - seconds * 1.4), math.vec3(-1, 1.6, -seconds * 1.4)),
            .turn => {
                const angle = seconds * 100 * std.math.rad_per_deg;
                from = EntityCamera.lookingAt(math.vec3(0.5, 1.7, 14), math.vec3(0.5 + 10 * @sin(angle), 1.6, 14 - 10 * @cos(angle)));
            },
            .car => if (number >= changes[0]) try two.move(car, .{ -0.9, 0.9, -12 + seconds * 14 }),
            .person => {
                const way = @min(seconds, 2.5 - @min(seconds, 2.5));
                try two.move(person, .{ -5.2 + way * 3, 0.9, 10 });
            },
            .lamp_out => if (begins) {
                bulb.intensity = 0;
                try two.set(lamp, components.LightComponent, bulb);
            },
            .sun => {
                var towards = Transform.ident;
                towards.rotation = math.quatFromAxisAngle(math.vec3(1, 0, 0), -0.9 - seconds * 10 * std.math.rad_per_deg);
                try two.set(sun, Transform, towards);
            },
            .door_closes => try two.move(door, .{ 5.6 - seconds * 6.2, 1.5, 7.1 }),
            .taken_away => if (begins) for (&two.sides) |*side| side.world.destroyEntity(crate),
            .resized => if (begins) try two.resize(.{ 800, 360 }),
            .cut => if (number >= changes[0]) {
                from = EntityCamera.lookingAt(math.vec3(-3, 1.7, -14), math.vec3(3, 1.6, 0));
            },
        }
        const pictures = try two.drawBoth(from);
        defer allocator.free(pictures[0]);
        const off = Off.of(pictures[0], pictures[1], two.size);
        var name: [64]u8 = undefined;
        if (off.square > late.most.square) try lab.showPictures(try std.fmt.bufPrint(&name, "keep, {t}, {t}", .{ film, which }), two.size[0], two.size[1], &pictures);
        if (known > 0 and last[0].len != pictures[1].len) {
            for (last[0..known]) |picture| allocator.free(picture);
            known = 0;
        }
        if (known == last.len) allocator.free(last[known - 1]) else known += 1;
        std.mem.copyBackwards([]u8, last[1..known], last[0 .. known - 1]);
        last[0] = pictures[1];
        late.trail.follow(pictures[0], pictures[1], two.size, number);
        const nearest = Off.ofNearest(pictures[0], last[0..known], two.size);
        if (nearest.square > late.late.square) late.late_at = number;
        late.late = late.late.worst(nearest);
        if (number < changes[0]) late.rest = late.rest.worst(off);
        if (begins) late.first = off;
        if (off.square > late.most.square) late.most_at = number;
        late.most = late.most.worst(off);
        late.all[number] = off.square;
        if (number >= changes[1] + looked_after / 2) late.after = late.after.worst(off);
    }
    lab.say("keep, {t}, {t}, {t}: before {d:.2}, long after {d:.2}; first {d:.2} of 255 at {d},{d}, a pixel by {d}; most {d:.2} at {d},{d} in picture {d}, a pixel by {d}; from the nearest of the last {d} by {d:.2} at {d},{d} in picture {d}; from the last change on", .{ film, quality, which, late.rest.square, late.after.square, late.first.square, late.first.at[0], late.first.at[1], late.first.pixel, late.most.square, late.most.at[0], late.most.at[1], late.most_at, late.most.pixel, Late.lasts, late.late.square, late.late.at[0], late.late.at[1], late.late_at });
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 8, 12, 20, 40 }) |later| lab.say(" {d:.1}", .{late.all[changes[1] + later]});
    lab.say("\n{t}, {t}, {t}: one spot off by more than {d:.1} for {d} pictures, to {d},{d} in picture {d}", .{ film, quality, which, least, late.trail.most, late.trail.at[0], late.trail.at[1], late.trail.ends });
    lab.say("\nevery picture, {t}, {t}, {t}:", .{ film, quality, which });
    for (late.all[0..late.pictures]) |square_off| lab.say(" {d:.1}", .{square_off});
    lab.say("\n", .{});
    return late;
}

test "light_keep: what changes before a camera shows what asking for all of it shows, and is late by a few pictures" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var missed: usize = 0;
    for ([_]Quality{ .low, .medium, .high }) |quality| for (std.enums.values(Film)) |film| {
        if (!wanted(quality, film)) continue;
        const missed_before = missed;
        const chance = try filmed(quality, film, .by_chance, least_off, 0);
        const late = try filmed(quality, film, .taken_over, @max(chance.most.square, least_off), 0);
        // A turn begins with a leap, and right after it a post's edge is off by three or by nine, as it has its turn at once or not:
        // that is chance, so it is the mean of a start in each of the four pictures. So is how far apart two are long after a cut: by three
        // or by six from one start to the next, also where both ask for all of it. And so is the first picture after it: by one or by seven,
        // as the rays of a start happen to fall.
        var most = late.most.square;
        var after = [2]f32{ late.after.square, chance.after.square };
        var first = [2]f32{ late.first.square, chance.first.square };
        var farthest = first[0];
        if (film == .turn or film == .cut) for (1..4) |later| {
            const again = try filmed(quality, film, .taken_over, @max(chance.most.square, least_off), later);
            most += again.most.square;
            if (film == .turn) continue;
            const other = try filmed(quality, film, .by_chance, least_off, later);
            after[0] += again.after.square;
            after[1] += other.after.square;
            first[0] += again.first.square;
            first[1] += other.first.square;
            farthest = @max(farthest, again.first.square);
        };
        if (film == .turn or film == .cut) most /= 4;
        if (film == .cut) for (&after, &first) |*mean, *mean_first| {
            mean.* /= 4;
            mean_first.* /= 4;
        };
        lab.say("keep, {t}, {t}: at most {d:.2}, after {d:.2}, by chance {d:.2}, from as many starts as it takes\n", .{ film, quality, most, after[0], after[1] });
        if (film == .cut) lab.say("keep, cut, {t}: the first picture after it {d:.2}, by chance {d:.2}, and {d:.2} from the start that is farthest off\n", .{ quality, first[0], first[1], farthest });
        // As steady as it is where all ask, and in no picture far from that, though the light leaps from one to the next where a
        // door leaves a probe free. Nor is one spot off for longer than a tenth of a second.
        if (after[0] > after[1] * 1.25 + 1) missed += 1;
        if (most > 10) missed += 1;
        if (late.trail.most > 6) missed += 1;
        // After a cut nothing is taken over that isn't there: it is the same picture, but for the rays it still has of what both show.
        if (film == .cut and (first[0] >= @max(2, first[1] / 4) or farthest >= @max(4, first[1] / 2))) missed += 1;
        if (missed > missed_before) lab.say("keep, {t}, {t}: over {d} of the limits\n", .{ film, quality, missed - missed_before });
    };
    try testing.expectEqual(0, missed);
}

/// All of them take minutes. Where one turns at `medium` posts come into view a few texels wide, with few rays until then.
fn wanted(quality: Quality, film: Film) bool {
    if (lab.wants("keep")) return quality == .low or lab.wants("keep-qualities");
    return switch (film) {
        .walk, .lamp_out, .cut => quality == .low,
        .turn, .door_closes => quality == .medium,
        else => false,
    };
}

test "light_keep: slim things far away don't go dark while one zooms in on them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const sides = [2]u32{ 960, 540 };
    for ([_]Quality{ .low, .medium }) |quality| {
        const two = try Two.init(sides);
        defer two.deinit();
        for (&two.sides) |*side| side.renderer.bounced.rounds = 40;
        const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.78, 0.74, 1 }, .roughness = 0.9 };
        _ = try two.stand("cube", .{ 0, -0.5, -50 }, .{ 400, 1, 300 }, beige);
        // A street with arcades: houses that stand on pillars 0.6 m thick, their ground floor three metres behind those.
        for (0..7) |number| for ([_]f32{ -1, 1 }) |hand| {
            const away = -21 - 28 * @as(f32, @floatFromInt(number));
            const paint = if ((number + @as(usize, @intFromBool(hand > 0))) % 2 == 0) beige else white;
            _ = try two.stand("cube", .{ 19 * hand, 9, away }, .{ 16, 10, 26 }, paint);
            _ = try two.stand("cube", .{ 20.5 * hand, 2, away }, .{ 13, 4, 26 }, paint);
            for (0..5) |pillar| {
                const along = away - 12.7 + 6.35 * @as(f32, @floatFromInt(pillar));
                _ = try two.stand("cube", .{ 11.3 * hand, 2, along }, .{ 0.6, 4, 0.6 }, paint);
            }
        };
        const sun = try two.make();
        var towards = Transform.ident;
        towards.rotation = .{ -0.3929, 0.2364, 0.1053, 0.8824 };
        try two.set(sun, Transform, towards);
        try two.set(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 5 });
        try two.set(try two.make(), components.Environment, .{ .sky = .gradient, .bounced_light = quality });
        const pictures_made = 45;
        var dotted: usize = 0;
        var in_a_row: usize = 0;
        var longest: usize = 0;
        var most = Dots{};
        for (0..pictures_made) |number| {
            var from = EntityCamera.lookingAt(math.vec3(1, 1.7, 12), math.vec3(0, 4, -60));
            // In twelve pictures, and then it stays.
            from.fov_y = std.math.degreesToRadians(65 - 50 * @min(@as(f32, @floatFromInt(number)) / 12, 1));
            if (number == 0) try two.rest(from);
            const pictures = try two.drawBoth(from);
            defer for (pictures) |picture| allocator.free(picture);
            const dots = try Dots.of(pictures[0], pictures[1], sides);
            dotted += @intFromBool(dots.dots > 0);
            in_a_row = if (dots.dots > 0) in_a_row + 1 else 0;
            longest = @max(longest, in_a_row);
            if (dots.pixels > most.pixels) {
                most = dots;
                try lab.showPictures("keep, slim things", sides[0], sides[1], &.{ pictures[0], pictures[1] });
            }
        }
        lab.say("keep, slim things far away, {t}: dark dots in {d} of {d} pictures, {d} in a row, the largest of {d} pixels at {d},{d}\n", .{ quality, dotted, pictures_made, longest, most.pixels, most.at[0], most.at[1] });
        // At `low` a pixel or two are dark by chance until their next turn, in two pictures to five and never in more than two in a row. When a
        // texel sent the same ray again each time it asked, and counted it as another, one stayed dark for nine.
        try testing.expect(longest <= 4);
        try testing.expect(dotted <= 8);
    }
}

test "light_keep: a trunk that a walk brings out to the wide grids has the light there within a few pictures" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const large = [2]u32{ 1280, 720 };
    const two = try Two.init(large);
    defer two.deinit();
    for (&two.sides) |*side| side.renderer.bounced.rounds = 40;
    _ = try two.stand("cube", .{ 0, -0.5, -50 }, .{ 400, 1, 300 }, .{ .base_color = .{ 0.3, 0.42, 0.2, 1 }, .roughness = 0.95 });
    const bark = components.MaterialComponent{ .base_color = .{ 0.4, 0.28, 0.18, 1 }, .roughness = 0.95 };
    const leaves = components.MaterialComponent{ .base_color = .{ 0.2, 0.36, 0.24, 1 }, .roughness = 0.95 };
    // Firs of three balls around the first of them, which is the one that is looked at: where they are, and how high each ball is.
    const trunk = [3]f32{ -8.54, -45.94, 4.68 };
    for ([_][3]f32{ trunk, .{ -6.96, -42.47, 4.7 }, .{ -12, -44.88, 4 }, .{ -0.97, -45.66, 4.46 }, .{ 0.82, -44.03, 3.6 }, .{ -15.86, -47.99, 4.46 } }) |fir| {
        _ = try two.stand("cube", .{ fir[0], fir[2] * 1.25, fir[1] }, .{ 0.3, fir[2] * 2.5, 0.3 }, bark);
        for ([_]f32{ 4.4, 3.2, 2 }, 0..) |wide, ball| {
            _ = try two.stand("sphere", .{ fir[0], fir[2] * (0.875 + 0.625 * @as(f32, @floatFromInt(ball))), fir[1] }, .{ wide, fir[2], wide }, leaves);
        }
    }
    // And trees of one ball, with how high it begins.
    for ([_][3]f32{ .{ -12.14, -40.7, 5.04 }, .{ -15.73, -45, 7.48 }, .{ -0.14, -41.89, 6.31 } }) |tree| {
        _ = try two.stand("cube", .{ tree[0], tree[2] / 2, tree[1] }, .{ 0.4, tree[2], 0.4 }, bark);
        _ = try two.stand("sphere", .{ tree[0], tree[2] + 1.6, tree[1] }, .{ 3.8, 4.8, 3.8 }, leaves);
    }
    const sun = try two.make();
    var towards = Transform.ident;
    towards.rotation = .{ -0.26669, 0.54233, 0.18674, 0.77452 };
    try two.set(sun, Transform, towards);
    try two.set(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 5 });
    try two.set(try two.make(), components.Environment, .{ .sky = .gradient, .bounced_light = .low });
    // A slow walk to the side, which has the trunk where only the wide grids are from its thirty-seventh picture on. Held against
    // what is there three seconds after one has stopped: one that asks for every texel isn't right at once either.
    const side = &two.sides[0];
    const stops = [_]usize{ 39, 40, 41 };
    var too_light: f32 = 0;
    for (stops, 0..) |stop, walk| {
        var from: EntityCamera = undefined;
        for (0..stop + 1) |number| {
            const aside = -3 + 0.0233 * @as(f32, @floatFromInt(number));
            from = EntityCamera.lookingAt(math.vec3(aside, 1.7, -34), math.vec3(aside, 1.7, -60));
            from.fov_y = math.toRadians(65.0);
            if (number == 0) if (walk == 0) try two.rest(from) else for (0..100) |_| try side.draw(from);
            try side.draw(from);
        }
        const walking = try side.shown();
        defer allocator.free(walking);
        for (0..200) |_| try side.draw(from);
        const settled = try side.shown();
        defer allocator.free(settled);
        // Its side from the eyes' height to a hand above the ground, twelve pixels wide.
        const scale = 360 / (@tan(from.fov_y / 2) * (-34 - trunk[1] - 0.15));
        const left: usize = @intFromFloat(640 + (trunk[0] - from.pos[0]) * scale - 6);
        const rows = 80;
        var sum: i64 = 0;
        for (364..364 + rows) |y| {
            const at = (y * large[0] + left) * 4;
            for (walking[at..][0 .. 12 * 4], settled[at..][0 .. 12 * 4]) |one, other| sum += @as(i64, one) - other;
        }
        const off = @as(f32, @floatFromInt(sum)) / (rows * 12 * 3);
        lab.say("keep, a trunk that comes to the wide grids, picture {d}: {d:.2} of 255 lighter than once it is still\n", .{ stop, off });
        if (stop == 40) try lab.showPictures("keep, a trunk and the wide grids", large[0], large[1], &.{ walking, settled });
        too_light += off / stops.len;
    }
    // As new it sends its rays all at once. With one at a time, as what is known has, it was lighter by 1.7.
    try testing.expect(@abs(too_light) <= 1.2);
}

test "light_keep: what is known of a crown far away goes along with it while one walks past" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for ([_]Quality{ .low, .medium }) |quality| {
        const two = try Two.init(screen);
        defer two.deinit();
        for (&two.sides) |*side| side.renderer.bounced.rounds = 40;
        _ = try two.stand("cube", .{ 0, -0.5, -50 }, .{ 400, 1, 300 }, .{ .base_color = .{ 0.3, 0.42, 0.2, 1 }, .roughness = 0.95 });
        const leaves = components.MaterialComponent{ .base_color = .{ 0.2, 0.36, 0.24, 1 }, .roughness = 0.95 };
        // Firs of three balls, one behind the other: where they are, how high the lowest hangs and how high each is.
        for ([_][4]f32{ .{ 0.8, -44, 3.2, 3.6 }, .{ -1, -45.7, 3.9, 4.5 }, .{ -0.3, -53.6, 3.3, 3.8 } }) |fir| {
            for ([_]f32{ 4.4, 3.2, 2 }, 0..) |wide, ball| {
                _ = try two.stand("sphere", .{ fir[0], fir[2] + @as(f32, @floatFromInt(ball)) * 0.63 * fir[3], fir[1] }, .{ wide, fir[3], wide }, leaves);
            }
        }
        const sun = try two.make();
        var towards = Transform.ident;
        towards.rotation = .{ -0.2667, 0.5423, 0.1867, 0.7745 };
        try two.set(sun, Transform, towards);
        try two.set(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 5 });
        try two.set(try two.make(), components.Environment, .{ .sky = .gradient, .bounced_light = quality });
        var most = Off{};
        for (0..100) |number| {
            // A slow walk to the side: a fifth of a texel in each picture.
            const aside = -3 + 0.0233 * @as(f32, @floatFromInt(number));
            const from = EntityCamera.lookingAt(math.vec3(aside, 1.7, -34), math.vec3(aside, 1.7, -60));
            if (number == 0) try two.rest(from);
            most = most.worst(try two.draw(from));
        }
        lab.say("keep, a crown far away, {t}: a square by {d:.2} of 255 at {d},{d}, a pixel by {d}\n", .{ quality, most.square, most.at[0], most.at[1], most.pixel });
        try testing.expect(most.square <= 8);
    }
}

test "light_keep: two that have drawn the same pictures show the very same one" {
    const fast = try support.tracesFast();
    const two = try Two.init(if (fast) screen else small_screen);
    defer two.deinit();
    two.sides[1].renderer.bounced.kept_pictures = two.sides[0].renderer.bounced.kept_pictures;
    for (&two.sides) |*side| side.renderer.bounced.rounds = if (fast) 40 else 0;
    if (fast) _ = try two.street(.low) else try two.corner();
    // Some that stand still, and then a turn of a hundred degrees a second.
    for (0..if (fast) 40 else 8) |number| {
        const angle = @as(f32, @floatFromInt(number -| 4)) * (100.0 / 60.0) * std.math.rad_per_deg;
        const eye = if (fast) math.vec3(0.5, 1.7, 14) else math.vec3(2, 1.7, 5);
        const pictures = try two.drawBoth(EntityCamera.lookingAt(eye, eye + math.vec3(10 * @sin(angle), -0.1, -10 * @cos(angle))));
        defer for (pictures) |picture| allocator.free(picture);
        try testing.expectEqualSlices(u8, pictures[1], pictures[0]);
    }
}

test "light_keep: two cameras that a renderer draws in turn each show what asking for all of it shows, or are nearer to it at rest" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const two = try Two.init(screen);
    defer two.deinit();
    _ = try two.street(.low);
    const across = EntityCamera.lookingAt(math.vec3(-3, 1.7, -14), math.vec3(3, 1.6, 0));
    try two.rest(in_street);
    for (0..100) |_| for (&two.sides) |*side| try side.draw(in_street);
    const settled = try two.drawBoth(in_street);
    defer for (settled) |picture| allocator.free(picture);
    var most = Off{};
    var farther: f32 = -255;
    // Each finds the picture of the other one before it, and nothing of its own street in that but what both see. Of that it still has the
    // rays of the last pictures, which one that asks for all has not: the edge of a post is off by 35 of 255 there, and by 41 where all ask.
    for (0..16) |number| {
        const pictures = try two.drawBoth(if (number % 2 == 0) in_street else across);
        defer for (pictures) |picture| allocator.free(picture);
        if (number >= 8) most = most.worst(.of(pictures[0], pictures[1], two.size));
        if (number % 2 == 0) farther = @max(farther, Off.of(pictures[0], settled[1], two.size).square - Off.of(pictures[1], settled[1], two.size).square);
    }
    lab.say("keep, two cameras: farther from the one at rest by {d:.2} of 255, then a square by {d:.2} at {d},{d}, a pixel by {d}\n", .{ farther, most.square, most.at[0], most.at[1], most.pixel });
    try testing.expect(farther < 1);
    // No farther than any film may be from one that asks for all.
    try testing.expect(most.square < 10);
}

test "light_keep: the glow before a lit garage is as even as where all ask while one walks past" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One that asks in every fourth picture has the rays of several turns at once. Where that counted as being surer of them, what was known
    // went whenever a few of them missed the garage. With the number of the texel that shows the place now, not of the one that did at the
    // ray's turn, some rays went out twice and others never. And where a block of texels has its turn in one of four pictures each counted some
    // of the others' rays with the turn before: who walks forgets too soon for that to even out. The near edge of the glow was up to 14 of 255
    // darker, and mottled.
    const Part = struct { quality: Quality, from: usize, to: usize, may: usize };
    for ([_]Part{ .{ .quality = .high, .from = 120, .to = 132, .may = 1000 }, .{ .quality = .medium, .from = 176, .to = 192, .may = 1000 } }) |part| {
        const two = try Two.init(.{ 1280, 720 });
        defer two.deinit();
        try two.garage(part.quality, -3.6);
        var off: usize = 0;
        var most: f64 = 0;
        for (0..part.to) |number| {
            const time = @as(f32, @floatFromInt(number)) / 60;
            const eye = math.vec3(-9 + 1.2 * time, 1.65, 24 - 2 * time);
            const yaw = math.toRadians(20 * @sin(time * std.math.pi / 2.0));
            var from: EntityCamera = .lookingAt(eye, eye + math.vec3(400 * @sin(yaw), 0, -400 * @cos(yaw)));
            from.fov_y = math.toRadians(55.0);
            if (number == 0) try two.rest(from);
            if (number < part.from) {
                for (&two.sides) |*side| try side.draw(from);
                continue;
            }
            const pictures = try two.drawBoth(from);
            defer for (pictures) |picture| allocator.free(picture);
            const by = offBy(pictures[0], pictures[1], two.size, 5);
            off += by.squares;
            if (by.most > most) try lab.showPictures("keep, a glow", two.size[0], two.size[1], &pictures);
            most = @max(most, by.most);
        }
        const said = "keep, a glow, {t}: {d} squares in {d} pictures are off by more than 5 of 255, at most by {d:.1}\n";
        lab.say(said, .{ part.quality, off, part.to - part.from, most });
        errdefer std.debug.print(said, .{ part.quality, off, part.to - part.from, most });
        try testing.expect(off < part.may);
    }
}

/// Whether a pixel shows the barn's long side (`Two.garage`, 3.6 metres to the left), for who stands 12 metres before it and looks ten
/// degrees to the left.
fn onBarn(size: [2]u32, aside: f32, x: usize, y: usize) bool {
    const high = @tan(math.toRadians(25.0));
    const across = (2 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(size[0])) - 1) * high * @as(f32, @floatFromInt(size[0])) / @as(f32, @floatFromInt(size[1]));
    const up = (1 - 2 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(size[1]))) * high;
    const way = [3]f32{ 0.98481 * across - 0.17365, up, -0.17365 * across - 0.98481 };
    const far = (4.85 - 3.6 - aside) / way[0];
    const at = [2]f32{ 1.65 + far * way[1], 12 + far * way[2] };
    return far > 0 and at[0] > 0.1 and at[0] < 4.9 and at[1] > -12.1 and at[1] < -0.1;
}

test "light_keep: a dark wall that comes into view beside a lit garage has no streak on it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The barn's long side comes into view a few pixels wide, mostly as the second surface of its texels. What such a one finds first is a
    // guess, and handed on as if it were known it stayed: twenty bright pixels on a nearly black wall, in ten pictures of these. Two more
    // faults showed the light of the garage behind that wall: a texel that nobody had looked around for yet had no rays, and one that doesn't
    // ask took what was found seven metres farther along the wall, also where every texel asks.
    const two = try Two.init(.{ 1280, 720 });
    defer two.deinit();
    try two.garage(.low, -3.6);
    const across = two.size[0];
    // How many bright pixels each side has in all of its pictures, the most in one, and how many pictures have any.
    var streaks: [2]usize = @splat(0);
    var most: [2]usize = @splat(0);
    var marred: [2]usize = @splat(0);
    // And how many are on the barn's long side itself, which is nearly black, whatever the other side of the two has there.
    var on_wall: [2]usize = @splat(0);
    // The same steps again with other rays.
    for (0..4) |walk| for (70..111) |step| {
        const aside = 3.2 - 0.0233 * @as(f32, @floatFromInt(step));
        var from: EntityCamera = .lookingAt(math.vec3(aside, 1.65, 12), math.vec3(aside - 1.7365, 1.65, 2.1519));
        from.fov_y = math.toRadians(50.0);
        if (walk == 0 and step == 70) try two.rest(from);
        if (step < 80) {
            for (&two.sides) |*side| try side.draw(from);
            continue;
        }
        const pictures = try two.drawBoth(from);
        defer for (pictures) |picture| allocator.free(picture);
        for (0..2) |side| {
            var pixels: usize = 0;
            for (2..two.size[1] - 2) |y| for (2..across - 2) |x| {
                const is = pictures[side][(y * across + x) * 4];
                if (is < 60) continue;
                // Brighter than all there is around it on the other side, by so much that one sees it in the dark.
                var around: u8 = 0;
                for (y - 2..y + 3) |row| for (x - 2..x + 3) |column| {
                    around = @max(around, pictures[1 - side][(row * across + column) * 4]);
                };
                on_wall[side] += @intFromBool(onBarn(two.size, aside, x, y));
                pixels += @intFromBool(is > @as(u16, around) + 50);
            };
            if (side == 0 and pixels > most[0]) try lab.showPictures("keep, a streak", two.size[0], two.size[1], &pictures);
            most[side] = @max(most[side], pixels);
            streaks[side] += pixels;
            marred[side] += @intFromBool(pixels > 0);
            if (pixels > 0) lab.say("keep, a streak: walk {d}, step {d}, side {d}: {d} pixels\n", .{ walk, step, side, pixels });
        }
    };
    const said = "keep, a streak: {d} pictures of 124 with {d} bright pixels, {d} at most in one, and {d} with {d}, {d} at most, where every texel asks; on the wall itself {d} and {d}\n";
    lab.say(said, .{ marred[0], streaks[0], most[0], marred[1], streaks[1], most[1], on_wall[0], on_wall[1] });
    errdefer std.debug.print(said, .{ marred[0], streaks[0], most[0], marred[1], streaks[1], most[1], on_wall[0], on_wall[1] });
    // With the guess handed on it was 10 pictures, or 13, and with a texel left without rays one, of 15 pixels. On the wall itself it was 144 and
    // 140. Now there is none, in three times as many walks either. With only one of the two mended it is 134 or more on the wall, or the 15 again,
    // so a few that another card may round to the bright side are no fault.
    try testing.expect(streaks[0] <= 5);
    try testing.expect(on_wall[0] <= 5 and on_wall[1] <= 5);
}

test "light_keep: a wall beside street lamps is as light at rest as where all ask" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The ground under the lamps has its light from the probes and asks for no rays, but leaves a note of it for the places beside it that do. One
    // that was taken over was counted among those that want rays for that note: everybody had them half as often, and the wall beside the lamps
    // was darker for good and flickered more: 194 squares. Some are left at the edge between what rays light and what the probes do, where asking for
    // all of it is too light itself.
    const size = [2]u32{ 1280, 720 };
    const two = try Two.init(size);
    defer two.deinit();
    try two.lamps(.low);
    var from: EntityCamera = .lookingAt(math.vec3(3.2, 1.65, 4.5), math.vec3(-0.4, 2.2, -5));
    from.fov_y = math.toRadians(50.0);
    try two.rest(from);
    for (0..300) |_| for (&two.sides) |*side| try side.draw(from);
    // How much lighter each square of the first is than the other's, over some seconds.
    const across = size[0] / square;
    const lighter = try allocator.alloc(f64, across * (size[1] / square));
    defer allocator.free(lighter);
    @memset(lighter, 0);
    for (0..moments) |_| {
        for (1..moment_pictures) |_| for (&two.sides) |*side| try side.draw(from);
        const pictures = try two.drawBoth(from);
        defer for (pictures) |picture| allocator.free(picture);
        for (pictures[0], pictures[1], 0..) |is, should, at| {
            if (at % 4 == 3) continue;
            const pixel = at / 4;
            lighter[pixel / size[0] / square * across + pixel % size[0] / square] += @as(f64, @floatFromInt(@as(i32, is) - should)) / (3 * square * square * moments);
        }
    }
    var dark: usize = 0;
    var most: f64 = 0;
    var where: usize = 0;
    var mean: f64 = 0;
    for (lighter, 0..) |by, at| {
        dark += @intFromBool(by < -4);
        mean += by / @as(f64, @floatFromInt(lighter.len));
        if (by >= most) continue;
        most = by;
        where = at;
    }
    const may = 60;
    const said = "keep, beside lamps: {d} squares are more than 4 of 255 too dark ({d} may), most of all {d:.1} at {d},{d}; {d:.2} on the whole\n";
    const told = .{ dark, may, -most, where % across * square, where / across * square, mean };
    lab.say(said, told);
    errdefer std.debug.print(said, told);
    try testing.expect(dark <= may);
}

/// How many squares of a picture are farther than `least` from another one, on average over their pixels and colours, and how far at most.
fn offBy(one: []const u8, other: []const u8, size: [2]u32, least: f64) struct { squares: usize, most: f64 } {
    var squares: usize = 0;
    var most: f64 = 0;
    for (0..size[1] / square) |row| for (0..size[0] / square) |column| {
        var sum: i64 = 0;
        for (0..square) |y| for (0..square) |x| for (0..3) |colour| {
            const at = ((row * square + y) * size[0] + column * square + x) * 4 + colour;
            sum += @as(i64, other[at]) - one[at];
        };
        const by = @abs(@as(f64, @floatFromInt(sum)) / (3 * square * square));
        squares += @intFromBool(by > least);
        most = @max(most, by);
    };
    return .{ .squares = squares, .most = most };
}

test "light_keep: a picture of another size asks for all of it, and shows it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const two = try Two.init(screen);
    defer two.deinit();
    _ = try two.street(.low);
    try two.rest(in_street);
    try two.resize(.{ 800, 360 });
    const first = try two.draw(in_street);
    const asked = [2][2]u32{ try two.sides[0].asked(), try two.sides[1].asked() };
    lab.say("keep, another size: a square by {d:.2} of 255, {d} and {d} texels asked\n", .{ first.square, asked[0][0], asked[1][0] });
    try testing.expectEqual(asked[1], asked[0]);
    try testing.expect(first.square < 2);
}

test "light_keep: level ground in the open past the last grid has the sky without a question" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const two = try Two.init(screen);
    defer two.deinit();
    _ = try two.stand("cube", .{ 0, -0.5, 0 }, .{ 3000, 1, 3000 }, beige);
    // A roof far out: what is under it is asked about.
    _ = try two.stand("cube", .{ 0, 4, -120 }, .{ 40, 0.3, 30 }, red);
    for ([_]f32{ -19, 19 }) |aside| _ = try two.stand("cube", .{ aside, 2, -120 }, .{ 0.6, 4, 30 }, red);
    try two.set(try two.make(), components.Environment, .{ .sky = .gradient, .bounced_light = .low });
    const from = EntityCamera.lookingAt(math.vec3(0, 9, 10), math.vec3(0, 0, -90));
    try two.rest(from);
    for (0..60) |_| _ = try two.draw(from);
    var most = Off{};
    var whole: [2]u32 = @splat(0);
    for (0..6) |_| {
        most = most.worst(try two.draw(from));
        for (&whole, &two.sides) |*highest, *side| highest.* = @max(highest.*, try side.askedWhole());
    }
    lab.say("keep, open ground: a square by {d:.2} of 255 at {d},{d}, a pixel by {d}; {d} and {d} texels asked with all looks\n", .{ most.square, most.at[0], most.at[1], most.pixel, whole[0], whole[1] });
    try testing.expect(whole[1] > 1000 and whole[0] * 10 < whole[1]);
    try testing.expect(whole[0] > 0);
    try testing.expect(most.square < 1 and most.pixel <= 3);
}

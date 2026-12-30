//! The motion vectors on a device (docs/RENDERING.md → "Motion vectors"): one
//! thing that moves by itself, drawn on two frames (`motion_scenes.zig`). The
//! first picture carried along by the vectors has to give the second, every
//! pixel of the thing has to have a vector, and nothing that stood still any.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const velocity_pass = @import("velocity_pass.zig");
const scenes = @import("motion_scenes.zig");
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const support = @import("render_test_support.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const width = scenes.width;
const height = scenes.height;
const pixel_count = width * height;

/// The motion vectors of `renderer`'s last frame in uv, one a pixel it drew the
/// scene at: none at all when nothing moved by itself. Caller frees.
pub fn readVectors(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice) ![][2]f32 {
    const pass = if (renderer.velocity) |*made| made else return allocator.alloc([2]f32, 0);
    if (!pass.drew) return allocator.alloc([2]f32, 0);
    const target = world_renderer.ColorTarget{ .texture = pass.texture.?, .view = pass.view.?, .width = pass.width, .height = pass.height };
    const bytes = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(bytes);
    const vectors = try allocator.alloc([2]f32, bytes.len / 4);
    for (vectors, 0..) |*vector, index| {
        for (vector, 0..) |*axis, lane| {
            const bits = std.mem.readInt(u16, bytes[index * 4 + lane * 2 ..][0..2], .little);
            axis.* = @as(f16, @bitCast(bits));
        }
    }
    return vectors;
}

/// Whether a pixel has a vector of its own, or moves as the camera does.
pub fn isOwn(vector: [2]f32) bool {
    return vector[0] < 8;
}

/// A frame's motion vectors in uv; `none` where nothing moved by itself.
const Vectors = struct {
    values: [pixel_count][2]f32,

    const none = [2]f32{ velocity_pass.no_own_motion, velocity_pass.no_own_motion };

    /// What `renderer`'s last frame drew: `none` everywhere when it drew no
    /// vectors at all.
    fn read(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice) !*Vectors {
        const vectors = try allocator.create(Vectors);
        errdefer allocator.destroy(vectors);
        @memset(&vectors.values, none);
        const drawn = try readVectors(renderer, device);
        defer allocator.free(drawn);
        if (drawn.len > 0) @memcpy(&vectors.values, drawn);
        return vectors;
    }

    fn owned(self: *const Vectors, index: usize) bool {
        return isOwn(self.values[index]);
    }

    /// Whether a sprite shows another part of its picture here than it did.
    fn turned(self: *const Vectors, index: usize) bool {
        return @as(u16, @bitCast(@as(f16, @floatCast(self.values[index][0])))) & 1 == 1;
    }

    fn count(self: *const Vectors) usize {
        var total: usize = 0;
        for (0..pixel_count) |index| total += @intFromBool(self.owned(index));
        return total;
    }

    /// Fail unless `other` says the same, from the same things drawn another way: to
    /// the last bit on a GPU that repeats itself (`headless.HeadlessDevice.repeats`),
    /// but for two pixels in a thousand on one that does not.
    fn expectSame(self: *const Vectors, other: *const Vectors, repeats: bool) !void {
        if (repeats) return std.testing.expectEqualSlices(u8, std.mem.asBytes(&self.values), std.mem.asBytes(&other.values));
        var apart: usize = 0;
        for (&self.values, &other.values) |here, there| {
            apart += @intFromBool(isOwn(here) != isOwn(there) or @abs(here[0] - there[0]) + @abs(here[1] - there[1]) > 0.001);
        }
        try std.testing.expect(apart <= pixel_count / 500);
    }
};

/// `pixels` between texels, at `x`, `y` in pixels, a channel.
fn between(pixels: []const u8, x: f32, y: f32, channel: usize) f32 {
    const left = std.math.clamp(x - 0.5, 0, @as(f32, width - 1));
    const top = std.math.clamp(y - 0.5, 0, @as(f32, height - 1));
    const column: usize = @intFromFloat(left);
    const row: usize = @intFromFloat(top);
    const next_column = @min(column + 1, width - 1);
    const next_row = @min(row + 1, height - 1);
    const across = left - @floor(left);
    const down = top - @floor(top);
    const at = struct {
        fn at(all: []const u8, px: usize, py: usize, lane: usize) f32 {
            return @floatFromInt(all[(py * width + px) * 4 + lane]);
        }
    }.at;
    const upper = std.math.lerp(at(pixels, column, row, channel), at(pixels, next_column, row, channel), across);
    const lower = std.math.lerp(at(pixels, column, next_row, channel), at(pixels, next_column, next_row, channel), across);
    return std.math.lerp(upper, lower, down);
}

const Reading = struct {
    /// Pixels with a vector of their own.
    covered: usize,
    /// Pixels of the thing without one.
    missed: usize,
    /// Mean change from the last frame's picture to this one's over the
    /// covered pixels: as it is, and carried along by the vectors.
    still: f32,
    carried: f32,

    fn print(self: Reading, mover: scenes.Mover) void {
        std.debug.print("motion vectors, {s}: {d} pixels, {d} missed, change {d:.2} -> {d:.2} carried along\n", .{ @tagName(mover), self.covered, self.missed, self.still, self.carried });
    }
};

/// Whether something was drawn at `index`: not the cleared picture.
fn isDrawn(pixels: []const u8, index: usize) bool {
    for (0..3) |channel| {
        const cleared: f32 = @floatCast(@round(world_renderer.clear_color[channel] * 255));
        if (@abs(@as(f32, @floatFromInt(pixels[index * 4 + channel])) - cleared) > 3) return true;
    }
    return false;
}

fn measure(before: []const u8, after: []const u8, vectors: *const Vectors) Reading {
    var reading = Reading{ .covered = 0, .missed = 0, .still = 0, .carried = 0 };
    for (0..pixel_count) |index| {
        if (!vectors.owned(index)) {
            reading.missed += @intFromBool(isDrawn(after, index));
            continue;
        }
        reading.covered += 1;
        const x = @as(f32, @floatFromInt(index % width)) + 0.5;
        const y = @as(f32, @floatFromInt(index / width)) + 0.5;
        const moved = vectors.values[index];
        for (0..3) |channel| {
            const now: f32 = @floatFromInt(after[index * 4 + channel]);
            reading.still += @abs(now - between(before, x, y, channel));
            reading.carried += @abs(now - between(before, x - moved[0] * width, y - moved[1] * height, channel));
        }
    }
    const samples: f32 = @floatFromInt(@max(reading.covered, 1) * 3);
    reading.still /= samples;
    reading.carried /= samples;
    return reading;
}

const Setup = struct {
    /// The camera moves too, by this much to the right.
    camera_step: f32 = 0,
    /// A reflection probe draws the world before each frame does.
    probe: bool = false,
    /// A morph that has no weight yet on the first of the frames.
    from_rest: bool = false,
    /// Units that die between the frames, the first rows.
    deaths: u32 = 0,
    /// How the draws are laid out.
    way: kept_tests.Way = .here,
    /// How far off from the middle of the world all of it is.
    off: math.Vec = math.vec3(0, 0, 0),
    /// The thing wears a coat of fur.
    coat: bool = false,
};

/// Draw `mover` on two frames, the pictures and the vectors apart.
fn follow(mover: scenes.Mover, setup: Setup) !Reading {
    const device = try headless.sharedDevice();
    var pictures = try scenes.Scene.init(mover, .{ .enabled = false });
    defer pictures.deinit();
    var motion = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
    defer motion.deinit();
    if (setup.probe) for ([_]*scenes.Scene{ &pictures, &motion }) |scene| {
        try addProbe(scene);
    };
    if (setup.from_rest) for ([_]*scenes.Scene{ &pictures, &motion }) |scene| {
        scene.world.getComponentMut(scene.thing, components.Morph).?.weights[0] = 0;
    };
    for ([_]*scenes.Scene{ &pictures, &motion }) |scene| {
        if (setup.coat) try scene.world.setComponent(scene.thing, components.Fur, .{ .length = 0.1 });
        scene.carryOff(setup.off);
    }
    var plain = pictures.renderer(device);
    defer plain.deinit();
    var renderer = motion.renderer(device);
    defer renderer.deinit();
    setup.way.take(&renderer);
    var second = pictures.camera();
    second.pos += setup.off;
    var first = second;
    first.pos[0] -= setup.camera_step;
    const before = try pictures.draw(&plain, device, first);
    defer allocator.free(before);
    allocator.free(try motion.draw(&renderer, device, first));
    for ([_]*scenes.Scene{ &pictures, &motion }) |scene| {
        try scene.step();
        if (setup.deaths > 0) {
            const units = &scene.crowds.?.instanceOf(scene.thing).?.sim.units;
            for (0..setup.deaths) |row| units.state[row] = @backingInt(@import("../crowd/units.zig").State.dead);
            _ = units.compact({}, null);
        }
    }
    const after = try pictures.draw(&plain, device, second);
    defer allocator.free(after);
    allocator.free(try motion.draw(&renderer, device, second));
    const vectors = try Vectors.read(&renderer, device);
    defer allocator.destroy(vectors);
    const reading = measure(before, after, vectors);
    if (support.printMode()) reading.print(mover);
    try dump(mover, before, after, vectors);
    return reading;
}

/// `ZIGAME_MOTION_DUMP=<folder>`: the two pictures and the vectors (red right,
/// green down, grey still) of each mover, side by side.
fn dump(mover: scenes.Mover, before: []const u8, after: []const u8, vectors: *const Vectors) !void {
    const folder = std.c.getenv("ZIGAME_MOTION_DUMP") orelse return;
    const sheet = try allocator.alloc(u8, pixel_count * 3 * 4);
    defer allocator.free(sheet);
    for (0..height) |row| {
        for (0..width) |column| {
            const index = row * width + column;
            for ([_][]const u8{ before, after }, 0..) |picture, place| {
                sheet[(row * 3 * width + place * width + column) * 4 ..][0..4].* = picture[index * 4 ..][0..4].*;
            }
            var color = [4]u8{ 40, 40, 40, 255 };
            if (vectors.owned(index)) {
                for (0..2) |axis| color[axis] = @intFromFloat(std.math.clamp(128 + vectors.values[index][axis] * 2000, 0, 255));
                color[2] = 128;
            }
            sheet[(row * 3 * width + 2 * width + column) * 4 ..][0..4].* = color;
        }
    }
    const bytes = try png.encodeRgba(allocator, width * 3, height, sheet);
    defer allocator.free(bytes);
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ std.mem.sliceTo(folder, 0), @tagName(mover) });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

/// The thing has a vector on (nearly) every pixel, and they carry the last
/// frame's picture most of the way to this one's. What is left is what came out
/// from behind an edge, the light that changed, and the edges themselves: the
/// pictures have no anti-aliasing.
fn isFollowed(reading: Reading) bool {
    return reading.covered > 400 and reading.missed * 50 < reading.covered and
        reading.still > 1.5 and reading.carried < reading.still * 0.6;
}

/// Every one of `movers` is followed; the ones that are not are all named.
fn expectFollowed(movers: []const scenes.Mover, setup: Setup) !void {
    var lost: usize = 0;
    for (movers) |mover| {
        const reading = try follow(mover, setup);
        if (isFollowed(reading)) continue;
        lost += 1;
        std.debug.print("\nnot followed: ", .{});
        reading.print(mover);
    }
    try std.testing.expectEqual(@as(usize, 0), lost);
}

/// A reflection probe that draws the world before every frame does.
fn addProbe(scene: *scenes.Scene) !void {
    const probe = try scene.world.createNamedEntity("Probe");
    try scene.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 1, 2)));
    try scene.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 16, .realtime = true });
}

test "motion vectors carry the last frame's picture along, for everything that moves by itself" {
    // Water has its own below: light runs over a wave as over nothing else.
    try expectFollowed(&.{ .body, .limb, .morph, .face, .cloth, .crowd, .crowd_walk, .crowd_card, .particles, .outline, .sprite, .tiles }, .{});
}

test "motion vectors carry it along when the GPU lays the draws out, and leaves out what is hidden" {
    for ([_]kept_tests.Way{ .gpu, .hiding }) |way| {
        try expectFollowed(&.{ .body, .limb, .morph, .face, .cloth, .crowd, .crowd_walk, .crowd_card, .particles, .outline, .sprite, .tiles }, .{ .way = way });
    }
}

test "motion vectors of a crowd are the same where a wall hides some of it, and as they come out" {
    const device = try headless.sharedDevice();
    for ([_]scenes.Mover{ .crowd, .crowd_walk, .crowd_card }) |mover| {
        var scene = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
        defer scene.deinit();
        // Higher than the eye, and wide enough for a fox from head to tail.
        const wall = try addBox(&scene, "Wall", math.vec3(-1.4, 1.4, 2.6), math.vec3(2.6, 3.4, 0.1), "#2020ff");
        var renderers = [_]world_renderer.WorldRenderer{ scene.renderer(device), scene.renderer(device) };
        defer for (&renderers) |*renderer| renderer.deinit();
        kept_tests.Way.here.take(&renderers[0]);
        renderers[0].crowd_hiz = false;
        kept_tests.Way.hiding.take(&renderers[1]);
        var most_hidden: usize = 0;
        for (0..7) |frame| {
            var vectors: [2]*Vectors = undefined;
            for (&renderers, &vectors) |*renderer, *read| {
                allocator.free(try scene.draw(renderer, device, scene.camera()));
                read.* = try Vectors.read(renderer, device);
            }
            defer for (vectors) |read| allocator.destroy(read);
            errdefer std.debug.print("\n[{t} behind a wall] frame {d}: {d} pixels have a vector, {d} with what is hidden left out\n", .{ mover, frame, vectors[0].count(), vectors[1].count() });
            if (frame > 0) try std.testing.expect(vectors[0].count() > 400);
            try vectors[0].expectSame(vectors[1], device.repeats);
            most_hidden = @max(most_hidden, (try renderers[1].crowd_draw.readCountsNow(device.instance, scene.thing)).occluded);
            try scene.step();
            // Off to the side, away from who stood behind it.
            scene.world.getComponentMut(wall, Transform).?.position[0] += 0.3;
        }
        errdefer std.debug.print("\n[{t} behind a wall] none of it is hidden: it proves nothing\n", .{mover});
        try std.testing.expect(most_hidden > 0);
    }
}

test "motion vectors far out in a world are of every pixel too" {
    // A place has no digits left there for less than a millimetre, so the two passes have to round it the same way.
    var lost: usize = 0;
    for ([_]scenes.Mover{ .body, .limb, .crowd, .crowd_walk, .crowd_card, .outline, .body }, [_]bool{ false, false, false, false, false, false, true }) |mover, coat| {
        const reading = try follow(mover, .{ .off = math.vec3(9000, 0, 9000), .coat = coat });
        if (reading.covered > 400 and reading.missed * 50 < reading.covered) continue;
        lost += 1;
        std.debug.print("\nnot followed far out, a coat {}: ", .{coat});
        reading.print(mover);
    }
    try std.testing.expectEqual(@as(usize, 0), lost);
}

test "motion vectors hold under a moving camera, and with a reflection probe drawing in between" {
    try expectFollowed(&.{ .limb, .crowd_walk, .sprite, .tiles }, .{ .camera_step = -0.1 });
    // A probe draws this frame's shapes before the frame does: they must not
    // pass for the last frame's, nor its places take the last frame's away.
    try expectFollowed(&.{ .body, .outline, .limb, .morph, .face, .cloth, .crowd_walk }, .{ .probe = true });
}

test "a shape that leaves its rest is followed from its first frame on" {
    // At rest it is drawn with the mesh of all its like, and gets one of its own
    // when it moves: there is none of the last frame's to look at, but that mesh.
    try expectFollowed(&.{.morph}, .{ .from_rest = true });
    // A probe draws it first, and makes the mesh the frame then finds.
    try expectFollowed(&.{.morph}, .{ .from_rest = true, .probe = true });
}

/// How many pixels have a vector after `change` to a scene of `mover` that two
/// frames have drawn, and how many when it is drawn once more as it then is.
fn afterChange(mover: scenes.Mover, change: *const fn (scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) anyerror!void) ![2]usize {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
    defer scene.deinit();
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    const eye = scene.camera();
    for (0..2) |_| allocator.free(try scene.draw(&renderer, device, eye));
    try change(&scene, &renderer);
    var counts: [2]usize = undefined;
    for (&counts) |*count| {
        allocator.free(try scene.draw(&renderer, device, eye));
        const vectors = try Vectors.read(&renderer, device);
        defer allocator.destroy(vectors);
        count.* = vectors.count();
        try scene.step();
    }
    return counts;
}

test "what was not on the last frame comes from nowhere: a thing that was hidden, and one with the id of another, made or brought back" {
    const Change = struct {
        /// Hidden while it is put somewhere else, and shown again.
        fn hidden(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            const world = &scene.world;
            world.getComponentMut(scene.thing, components.MeshRenderer).?.visible = false;
            world.getComponentMut(scene.thing, Transform).?.position[0] -= 0.7;
            allocator.free(try scene.draw(renderer, try headless.sharedDevice(), scene.camera()));
            world.getComponentMut(scene.thing, components.MeshRenderer).?.visible = true;
        }

        /// One is gone, and a new one like it stands elsewhere under its id.
        fn another(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            _ = renderer;
            const world = &scene.world;
            const mesh = world.getComponent(scene.thing, components.MeshRenderer).?.*;
            var place = world.getComponent(scene.thing, Transform).?.*;
            const animator = world.getComponent(scene.thing, components.Animator);
            const pose = if (animator) |playing| playing.* else null;
            world.destroyEntity(scene.thing);
            const other = try world.createNamedEntity("Another");
            try std.testing.expectEqual(scene.thing, other);
            place.position[0] -= 0.7;
            try world.setComponent(other, Transform, place);
            try world.setComponent(other, components.MeshRenderer, mesh);
            if (pose) |playing| try world.setComponent(other, components.Animator, playing);
        }

        /// The world goes back to before that, once a frame has shown the other
        /// one: the first is there again, under the id the other had.
        fn broughtBack(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            var saved = try WorldSnapshot.capture(allocator, &scene.world);
            defer saved.deinit(allocator);
            try another(scene, renderer);
            allocator.free(try scene.draw(renderer, try headless.sharedDevice(), scene.camera()));
            try saved.restore(&scene.world);
        }
    };
    var wrong: usize = 0;
    for ([_]scenes.Mover{ .body, .limb }) |mover| {
        for ([_][]const u8{ "hidden", "another", "brought back" }, [_]*const fn (*scenes.Scene, *world_renderer.WorldRenderer) anyerror!void{ Change.hidden, Change.another, Change.broughtBack }) |name, change| {
            const counts = try afterChange(mover, change);
            // On the first frame it is new, on the next it has moved by itself.
            if (counts[0] == 0 and counts[1] > 400) continue;
            wrong += 1;
            std.debug.print("\n[{s} {t}] {d} pixels with a vector on its first frame, {d} on the next\n", .{ name, mover, counts[0], counts[1] });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "a crowd that comes on the id of another stands still on its first frame" {
    // Its units are numbered as that one's were, and stand somewhere else.
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(.crowd, .{ .motion_blur = 1 });
    defer scene.deinit();
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    const eye = scene.camera();
    for (0..2) |_| {
        try scene.step();
        allocator.free(try scene.draw(&renderer, device, eye));
    }
    const world = &scene.world;
    var settings = world.getComponent(scene.thing, components.Crowd).?.*;
    settings.seed += 1;
    world.destroyEntity(scene.thing);
    try std.testing.expectEqual(scene.thing, try world.createNamedEntity("Another"));
    try world.setComponent(scene.thing, Transform, .{});
    try world.setComponent(scene.thing, components.Crowd, settings);
    try scene.crowds.?.sync(world);

    var moved: [2]f32 = undefined;
    for (&moved) |*furthest| {
        allocator.free(try scene.draw(&renderer, device, eye));
        const vectors = try Vectors.read(&renderer, device);
        defer allocator.destroy(vectors);
        try std.testing.expect(vectors.count() > 400);
        furthest.* = 0;
        for (&vectors.values) |vector| if (isOwn(vector)) {
            furthest.* = @max(furthest.*, @abs(vector[0]) * width, @abs(vector[1]) * height);
        };
        try scene.step();
    }
    errdefer std.debug.print("\n[another crowd] its units come from up to {d:.1} pixels away on its first frame, {d:.1} on the next\n", .{ moved[0], moved[1] });
    try std.testing.expect(moved[0] < 0.05 and moved[1] > 1);
}

test "a shape nobody saw change comes from nowhere when it is seen again" {
    // It is not made while nobody sees it (docs/RENDERING.md → "Unseen
    // characters"), so nobody knows what it looked like on the last frame.
    const Change = struct {
        fn looksAway(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            var away = scene.camera();
            away.forward = -away.forward;
            for (0..3) |_| {
                allocator.free(try scene.draw(renderer, try headless.sharedDevice(), away));
                try scene.step();
            }
        }
    };
    var wrong: usize = 0;
    for ([_]scenes.Mover{ .morph, .face, .cloth }) |mover| {
        const counts = try afterChange(mover, Change.looksAway);
        if (counts[0] == 0 and counts[1] > 400) continue;
        wrong += 1;
        std.debug.print("\n[unseen {t}] {d} pixels with a vector on the frame it is seen again, {d} on the next\n", .{ mover, counts[0], counts[1] });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "a character that becomes another model has none of the first one's pose or shape behind it" {
    const Change = struct {
        /// The same file under another name: the same place, bones and shape, so
        /// whatever has a vector has it from the other model's pose.
        fn model(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            _ = renderer;
            const from: []const u8 = if (scene.mover == .limb) "assets/fox.glb" else "assets/morph.glb";
            const bytes = try scene.tmp.dir.readFileAlloc(std.testing.io, from, allocator, .unlimited);
            defer allocator.free(bytes);
            try wear(scene, bytes);
        }

        /// One with more corners: the mesh made for the first one's shape is too
        /// small for it, and a new one is made.
        fn larger(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            _ = renderer;
            try wear(scene, @embedFile("../assets/fixtures/blender-sparse-shape-key.glb"));
        }

        /// The same, of something that had no shape to begin with.
        fn fromCube(scene: *scenes.Scene, renderer: *world_renderer.WorldRenderer) !void {
            scene.world.getComponentMut(scene.thing, components.MeshRenderer).?.setMesh("cube");
            allocator.free(try scene.draw(renderer, try headless.sharedDevice(), scene.camera()));
            try larger(scene, renderer);
        }

        fn wear(scene: *scenes.Scene, bytes: []const u8) !void {
            try scene.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/other.glb", .data = bytes });
            scene.world.getComponentMut(scene.thing, components.MeshRenderer).?.setMesh("assets/other.glb");
            try scene.step();
        }
    };
    const Case = struct {
        mover: scenes.Mover,
        becomes: []const u8,
        change: *const fn (*scenes.Scene, *world_renderer.WorldRenderer) anyerror!void,
    };
    var wrong: usize = 0;
    for ([_]Case{
        .{ .mover = .limb, .becomes = "another", .change = Change.model },
        .{ .mover = .morph, .becomes = "another", .change = Change.model },
        .{ .mover = .morph, .becomes = "a larger one", .change = Change.larger },
        .{ .mover = .morph, .becomes = "a cube and then a larger one", .change = Change.fromCube },
    }) |case| {
        const counts = try afterChange(case.mover, case.change);
        if (counts[0] == 0 and counts[1] > 400) continue;
        wrong += 1;
        std.debug.print("\n[{t} becomes {s}] {d} pixels with a vector on the other model's first frame, {d} on the next\n", .{ case.mover, case.becomes, counts[0], counts[1] });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "a sprite that turns a page says so where the two differ, and where it was all the same" {
    try expectPagesTold(false);
    // What a reflection probe sees before the frame is not what the last frame showed.
    try expectPagesTold(true);
}

fn expectPagesTold(probe: bool) !void {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(.sprite, .{ .motion_blur = 1 });
    defer scene.deinit();
    if (probe) try addProbe(&scene);
    scene.world.getComponentMut(scene.thing, components.Sprite).?.frames = math.vec2(2, 1);
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    allocator.free(try scene.draw(&renderer, device, scene.camera()));
    var pages: [2]struct { followed: usize = 0, turned: usize = 0, across: f32 = 0 } = .{ .{}, .{} };
    for (&pages, 0..) |*page, frame| {
        try scene.step();
        scene.world.getComponentMut(scene.thing, components.Sprite).?.frame = @intCast(frame);
        allocator.free(try scene.draw(&renderer, device, scene.camera()));
        const vectors = try Vectors.read(&renderer, device);
        defer allocator.destroy(vectors);
        for (0..pixel_count) |index| {
            if (!vectors.owned(index)) continue;
            page.followed += 1;
            page.turned += @intFromBool(vectors.turned(index));
            page.across += vectors.values[index][0];
        }
        page.across *= width / @as(f32, @floatFromInt(@max(page.followed, 1)));
    }
    errdefer std.debug.print("\n[sprite] on the same page {d} of {d} pixels turned, on another {d} of {d}; they went {d:.2} and {d:.2} pixels\n", .{ pages[0].turned, pages[0].followed, pages[1].turned, pages[1].followed, pages[0].across, pages[1].across });
    // 0.12 m, seen from 3 m away.
    const went = 0.12 * @as(f32, @floatFromInt(height)) / (2 * 3 * @tan(scene.camera().fov_y * 0.5));
    for (pages) |page| {
        try std.testing.expect(page.followed > 400);
        try std.testing.expectApproxEqAbs(went, page.across, 0.05);
    }
    try std.testing.expectEqual(@as(usize, 0), pages[0].turned);
    // Two pages of blocks of grey: some of them are about the same.
    try std.testing.expect(pages[1].turned * 2 > pages[1].followed);
    // One that stands still and turns a page has a motion too small to see.
    scene.world.getComponentMut(scene.thing, components.Sprite).?.frame = 0;
    allocator.free(try scene.draw(&renderer, device, scene.camera()));
    const stands = try Vectors.read(&renderer, device);
    defer allocator.destroy(stands);
    var turned: usize = 0;
    for (0..pixel_count) |index| {
        if (!stands.turned(index)) continue;
        turned += 1;
        for (stands.values[index]) |axis| try std.testing.expect(@abs(axis) * width < 0.05);
    }
    try std.testing.expectEqual(pages[1].turned, turned);
}

test "motion vectors of a crowd stay each unit's own when units die and the rows move up" {
    try expectFollowed(&.{.crowd}, .{ .deaths = 7 });
}

test "motion vectors of water are its surface's, up and down" {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(.wave, .{ .motion_blur = 1 });
    defer scene.deinit();
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    const eye = scene.camera();
    allocator.free(try scene.draw(&renderer, device, eye));
    const time_before = scene.seconds;
    try scene.step();
    allocator.free(try scene.draw(&renderer, device, eye));
    const vectors = try Vectors.read(&renderer, device);
    defer allocator.destroy(vectors);

    const water = scene.world.getComponent(scene.thing, components.Water).?;
    const waves = components.water_mod.waves(.library, water);
    const view_proj = math.mul(eye.viewMatrix(), eye.projectionMatrix(@as(f32, width) / @as(f32, height)));
    var agree: usize = 0;
    var looked: usize = 0;
    var furthest: f32 = 0;
    for (0..40) |row| {
        for (0..40) |column| {
            const x = (@as(f32, @floatFromInt(column)) / 40.0 - 0.5) * 4;
            const z = (@as(f32, @floatFromInt(row)) / 40.0 - 0.5) * 4;
            const now = onPicture(view_proj, math.vec3(x, components.water_mod.surfaceAt(.library, &waves, x, z, scene.seconds).height, z));
            const before = onPicture(view_proj, math.vec3(x, components.water_mod.surfaceAt(.library, &waves, x, z, time_before).height, z));
            if (now[0] < 0 or now[0] >= 1 or now[1] < 0 or now[1] >= 1) continue;
            const index = @as(usize, @intFromFloat(now[1] * height)) * width + @as(usize, @intFromFloat(now[0] * width));
            looked += 1;
            const seen = vectors.values[index];
            const off = @max(@abs(seen[0] - (now[0] - before[0])) * width, @abs(seen[1] - (now[1] - before[1])) * height);
            furthest = @max(furthest, @abs(now[1] - before[1]) * height);
            // Half a pixel: the grid's straight edges under the round waves.
            agree += @intFromBool(off < 0.5);
        }
    }
    errdefer std.debug.print("\n[water] {d} of {d} points agree; the furthest moved {d:.2} px\n", .{ agree, looked, furthest });
    if (support.printMode()) std.debug.print("motion vectors, wave: {d} of {d} points agree; the furthest moved {d:.2} px\n", .{ agree, looked, furthest });
    try std.testing.expect(looked > 800);
    try std.testing.expect(furthest > 1.5);
    try std.testing.expect(agree * 10 > looked * 9);
}

/// Where a point is on the picture, in uv.
pub fn onPicture(view_proj: math.Mat, point: math.Vec) [2]f32 {
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    return .{ clip[0] / clip[3] * 0.5 + 0.5, 0.5 - clip[1] / clip[3] * 0.5 };
}

test "what stands still draws no motion vectors, however much of it there is" {
    const device = try headless.sharedDevice();
    for ([_]scenes.Mover{ .body, .limb, .morph, .face, .cloth, .particles, .outline }) |mover| {
        var scene = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
        defer scene.deinit();
        var renderer = scene.renderer(device);
        defer renderer.deinit();
        const eye = scene.camera();
        for (0..3) |frame| {
            // The camera moves; the things do not.
            var moved = eye;
            moved.pos[0] -= 0.05 * @as(f32, @floatFromInt(2 - frame));
            allocator.free(try scene.draw(&renderer, device, moved));
        }
        errdefer std.debug.print("\n[still {s}] {d} draws in the motion vectors\n", .{ @tagName(mover), renderer.velocity.?.items.items.len });
        try std.testing.expect(renderer.velocity_frame);
        try std.testing.expectEqual(@as(usize, 0), renderer.velocity.?.items.items.len);
        // And moving once more brings them back.
        try scene.step();
        allocator.free(try scene.draw(&renderer, device, eye));
        const vectors = try Vectors.read(&renderer, device);
        defer allocator.destroy(vectors);
        try std.testing.expect(vectors.count() > 400);
    }
}

test "motion vectors belong to what is seen: not behind a wall, nor through a cutout's holes" {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(.body, .{ .motion_blur = 1 });
    defer scene.deinit();
    // The cube's faces keep only the lighter blocks of their texture.
    const body = scene.world.getComponentMut(scene.thing, components.MeshRenderer).?;
    body.setMaterial("assets/leaf.png");
    const leaf = try leafPng();
    defer allocator.free(leaf);
    try scene.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/leaf.png", .data = leaf });
    try scene.world.setComponent(scene.thing, components.MaterialComponent, .{ .alpha_mode = .cutout, .alpha_cutoff = 0.5, .unlit = true, .base_color = .{ 1, 1, 1, 1 } });
    // A blue wall behind it, and a red post in front.
    _ = try addBox(&scene, "Wall", math.vec3(0, 0, -2), math.vec3(8, 8, 0.1), "#2020ff");
    _ = try addBox(&scene, "Post", math.vec3(0.1, 0, 1), math.vec3(0.15, 4, 0.1), "#ff2020");
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    const eye = scene.camera();
    allocator.free(try scene.draw(&renderer, device, eye));
    try scene.step();
    scene.world.getComponentMut(eyeOf(&scene), components.PostProcess).?.motion_blur = 0.0001;
    const picture = try scene.draw(&renderer, device, eye);
    defer allocator.free(picture);
    const vectors = try Vectors.read(&renderer, device);
    defer allocator.destroy(vectors);
    var on_body: usize = 0;
    var elsewhere: usize = 0;
    for (0..pixel_count) |index| {
        if (!vectors.owned(index)) continue;
        const red = picture[index * 4];
        const blue = picture[index * 4 + 2];
        // White is the cube; the wall is blue and the post red.
        if (@abs(@as(i32, red) - @as(i32, blue)) < 60) on_body += 1 else elsewhere += 1;
    }
    errdefer std.debug.print("\n[cutout] {d} vectors on the cube, {d} on the wall or the post\n", .{ on_body, elsewhere });
    if (support.printMode()) std.debug.print("motion vectors, cutout: {d} on the cube, {d} on what it does not cover\n", .{ on_body, elsewhere });
    try std.testing.expect(on_body > 2000);
    try std.testing.expect(elsewhere * 100 < on_body);
}

fn eyeOf(scene: *scenes.Scene) @TypeOf(scene.thing) {
    return scene.world.entitiesWith(components.PostProcess)[0];
}

fn addBox(scene: *scenes.Scene, name: []const u8, position: math.Vec, scale: math.Vec, color: []const u8) !@TypeOf(scene.thing) {
    const box = try scene.world.createNamedEntity(name);
    try scene.world.setComponent(box, Transform, .{ .position = position, .scale = scale });
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial(color);
    try scene.world.setComponent(box, components.MeshRenderer, mesh);
    try scene.world.setComponent(box, components.MaterialComponent, .{ .unlit = true });
    return box;
}

/// White blocks with holes between them. Caller frees.
fn leafPng() ![]u8 {
    const side = 32;
    var pixels: [side * side * 4]u8 = undefined;
    for (0..side) |row| {
        for (0..side) |column| {
            const solid = (row / 8 + column / 8) % 2 == 0;
            pixels[(row * side + column) * 4 ..][0..4].* = .{ 255, 255, 255, if (solid) 255 else 0 };
        }
    }
    return png.encodeRgba(allocator, side, side, &pixels);
}

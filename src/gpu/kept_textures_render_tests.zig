//! **Textures whose levels come and go, on draws that are kept** (docs/ASSETS.md
//! → "Streamed textures", docs/RENDERING.md → "Kept draws"). Two renderers draw
//! one world: one keeps its draws, which say by turns which levels they need,
//! and the other collects every draw every frame, which then says so itself.
//! What the first asks for is what the second does: at once where the picture
//! shows more of a texture than before, and in the end everywhere. When levels
//! come or go nothing is made again, and nothing is drawn with what is gone.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const png_fixture = @import("../image/png_fixture.zig");
const reference_picture = @import("reference_picture.zig");
const temporal_upscaler = @import("temporal_upscaler.zig");
const texture_stream = @import("texture_stream.zig");
const world_renderer = @import("world_renderer.zig");
const world_surface = @import("world_surface.zig");
const streamed_tests = @import("texture_stream_render_tests.zig");
const Resolution = @import("../project/rendering_settings.zig").Resolution;
const gltf = @import("../assets/gltf.zig");
const texture_need = @import("../assets/texture_need.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const WorldRenderer = world_renderer.WorldRenderer;
const Yard = streamed_tests.Yard;

/// Blocks of two metres on both sides of a lane, each with a picture of its own,
/// more of them than there is room for.
const Lane = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    world: World,
    /// `[0]` keeps its draws.
    renderers: [2]WorldRenderer,
    target: world_renderer.ColorTarget,
    blocks: [count]Entity = undefined,
    budget_mb: u32 = 1,
    resolution: ?Resolution = null,
    /// The next frames are pictures somebody asks for.
    asked: bool = false,
    /// Only the one that keeps its draws draws.
    alone: bool = false,
    camera: world_renderer.EntityCamera = .{ .pos = .{ 0, 1, 6, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 1, .near = 0.05, .far = 500 },

    const count = 12;
    const side = 256;

    fn create() !*Lane {
        return createOf(side, true);
    }

    /// With pictures of `across` texels a side.
    fn createOf(across: u32, compressed: bool) !*Lane {
        const shared = try headless.sharedDevice();
        const lane = try allocator.create(Lane);
        errdefer allocator.destroy(lane);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "assets");
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(root);
        lane.* = .{ .tmp = tmp, .root = root, .world = World.init(allocator), .renderers = undefined, .target = try .create(shared.device, 160, 120) };
        for (&lane.blocks, 0..) |*block, index| {
            try paintOf(tmp.dir, index, across);
            if (!compressed) {
                var sidecar: [64]u8 = undefined;
                try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&sidecar, "assets/{d}.png.import.json", .{index}), .data = "{\"compress\": false}" });
            }
            block.* = try lane.world.createEntity();
            const row: f32 = @floatFromInt(index / 2);
            try lane.world.setComponent(block.*, Transform, .{ .position = math.vec3(if (index % 2 == 0) -3 else 3, 1, -4 * row), .scale = math.vec3(2, 2, 2) });
            try lane.hang(index, index);
        }
        for (&lane.renderers) |*renderer| {
            renderer.* = WorldRenderer.init(allocator, shared.device, shared.queue);
            renderer.setInstance(shared.instance);
            renderer.setAssetRoot(root);
        }
        lane.renderers[1].keep_draws = false;
        // Until both have everything, and too little room for it.
        for (0..3) |_| try lane.frame();
        for (&lane.renderers) |*renderer| {
            const stream = renderer.assets.stream orelse return error.NothingStreamed;
            try expect(stream.asking and stream.records.items.len == count);
        }
        return lane;
    }

    fn destroy(self: *Lane) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        self.target.deinit();
        self.world.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn frame(self: *Lane) !void {
        const drawing: usize = if (self.alone) 1 else 2;
        for (self.renderers[0..drawing]) |*renderer| {
            renderer.readback = self.asked;
            try renderer.renderWithSettings(&self.world, self.camera.camera(), &self.target, 0, .{ .resolution = self.resolution, .textures = .{ .budget_mb = self.budget_mb } });
            try expectEqual(renderer.keep_draws, renderer.kept.ready);
        }
        // Few of these tests read a picture back, and nothing else waits for the
        // card. One that draws on the processor falls behind, and until it has
        // drawn a frame it keeps all of it: five gigabytes after six tests.
        _ = wgpu.wgpuDevicePoll(self.renderers[0].device, @intFromBool(true), null);
    }

    /// Frames with room for every level, until all of them are there.
    fn fill(self: *Lane) !void {
        self.budget_mb = 64;
        for (0..4000) |_| {
            try self.frame();
            const asking = for (&self.renderers) |*renderer| {
                if (renderer.assets.stream.?.asking) break true;
            } else false;
            if (!asking) return;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        return error.NeverWhole;
    }

    /// `assets/<picture>.png`, in `folder`.
    fn paint(folder: std.Io.Dir, picture: usize) !void {
        return paintOf(folder, picture, side);
    }

    /// And of `across` texels a side.
    fn paintOf(folder: std.Io.Dir, picture: usize, across: u32) !void {
        const texels = try allocator.alloc(u8, @as(usize, across) * across * 4);
        defer allocator.free(texels);
        for (texels, 0..) |*texel, index| texel.* = @truncate(index *% 2654435761 >> 13);
        const bytes = try png_fixture.encodeStored(allocator, across, across, texels);
        defer allocator.free(bytes);
        var name: [64]u8 = undefined;
        try folder.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "assets/{d}.png", .{picture}), .data = bytes });
    }

    /// `block` shows `picture` from now on.
    fn hang(self: *Lane, block: usize, picture: usize) !void {
        var name: [64]u8 = undefined;
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial(try std.fmt.bufPrint(&name, "assets/{d}.png", .{picture}));
        try self.world.setComponent(self.blocks[block], components.MeshRenderer, mesh);
    }

    fn at(self: *Lane, block: usize) *Transform {
        return self.world.getComponentMut(self.blocks[block], Transform).?;
    }

    /// What `renderer`'s last frame needs of the picture of `block`.
    fn needs(self: *Lane, renderer: usize, block: usize) struct { level: f32, cover: f32, planned: u32 } {
        var name: [64]u8 = undefined;
        const picture = std.fmt.bufPrint(&name, "assets/{d}.png", .{block}) catch unreachable;
        const stream = self.renderers[renderer].assets.stream.?;
        for (stream.records.items, stream.items.items) |record, *item| {
            if (!std.mem.endsWith(u8, record.key, picture)) continue;
            const needed = record.needed();
            return .{ .level = needed.level, .cover = needed.cover, .planned = item.need };
        }
        unreachable;
    }

    /// Of every picture they ask for the same.
    fn expectAlike(self: *Lane) !void {
        for (0..count) |block| {
            const kept = self.needs(0, block);
            const every = self.needs(1, block);
            errdefer std.debug.print("\n[kept textures] of block {d}, kept draws ask for level {d:.3} with {d:.4} of the picture, all of them for {d:.3} with {d:.4}\n", .{ block, kept.level, kept.cover, every.level, every.cover });
            try std.testing.expectApproxEqAbs(every.level, kept.level, 0.001);
            try std.testing.expectApproxEqAbs(every.cover, kept.cover, 0.001);
        }
    }

    /// Of no picture that the last frame shows the kept draws ask for less than
    /// all of them do, but for `late` of a level where `far` says so. How much of
    /// the frame it fills is as of their last turn.
    fn expectNoLess(self: *Lane, what: []const u8, late: f32, far: ?*const fn (*Lane, usize) bool) !void {
        for (0..count) |block| {
            const every = self.needs(1, block);
            if (every.cover == 0) continue;
            const kept = self.needs(0, block);
            const least = every.level + 0.001 + if (far) |is_far| (if (is_far(self, block)) late else 0) else late;
            if (kept.level <= least and kept.cover > 0) continue;
            std.debug.print("\n[kept textures] {s}: of block {d}, kept draws ask for level {d:.3} with {d:.4} of the picture, all of them for {d:.3} with {d:.4}\n", .{ what, block, kept.level, kept.cover, every.level, every.cover });
            return error.AsksForLess;
        }
    }
};

/// `assets/near.png` with holes all over it, of the size of its texels.
fn writeHoles(folder: std.Io.Dir, seed: u64) !void {
    const across = 512;
    const texels = try allocator.alloc(u8, across * across * 4);
    defer allocator.free(texels);
    var random = std.Random.DefaultPrng.init(seed);
    for (std.mem.bytesAsSlice([4]u8, texels)) |*texel| {
        const value = random.random().int(u8);
        texel.* = .{ value, value / 2 + 60, 255 - value, random.random().int(u8) };
    }
    const bytes = try png_fixture.encodeStored(allocator, across, across, texels);
    defer allocator.free(bytes);
    try folder.writeFile(io, .{ .sub_path = "assets/near.png", .data = bytes });
}

test "kept textures: by turns each draw asks for what it would ask for in every frame" {
    const lane = try Lane.create();
    defer lane.destroy();
    const places = [_]struct { eye: [3]f32, forward: [3]f32 }{
        .{ .eye = .{ 0, 1, 6 }, .forward = .{ 0, 0, -1 } },
        .{ .eye = .{ 0, 1.5, -26 }, .forward = .{ 0, 0, 1 } },
        .{ .eye = .{ -9, 4, -9 }, .forward = .{ 0.93, -0.35, 0.1 } },
        // Back and forth, with all of them in view from both.
        .{ .eye = .{ 0, 1, 6 }, .forward = .{ 0, 0, -1 } },
        .{ .eye = .{ 0, 1, 30 }, .forward = .{ 0, 0, -1 } },
        .{ .eye = .{ 0, 1, 6 }, .forward = .{ 0, 0, -1 } },
    };
    for (places) |place| {
        lane.camera.pos = .{ place.eye[0], place.eye[1], place.eye[2], 0 };
        lane.camera.forward = .{ place.forward[0], place.forward[1], place.forward[2], 0 };
        // Another picture: at once.
        try lane.frame();
        try lane.expectNoLess("after a jump", 0, null);
        // And what they needed elsewhere is over after two rounds.
        for (0..2 * texture_stream.patience) |_| try lane.frame();
        try lane.expectAlike();
    }
}

test "kept textures: what was asked for is over once everything is whole, and once there are no kept draws" {
    const lane = try Lane.create();
    defer lane.destroy();
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    try lane.fill();
    // From so far off that each needs less than it did.
    lane.camera.pos = .{ 0, 1, 60, 0 };
    lane.budget_mb = 1;
    try lane.frame();
    try lane.expectAlike();
    lane.camera.pos = .{ 0, 1, 6, 0 };
    try lane.frame();
    lane.renderers[0].keep_draws = false;
    lane.camera.pos = .{ 0, 1, 60, 0 };
    try lane.frame();
    try lane.expectAlike();
}

test "kept textures: nothing is given up before the picture has said what it shows, though a probe is drawn first" {
    const lane = try Lane.create();
    defer lane.destroy();
    const probe = try lane.world.createEntity();
    try lane.world.setComponent(probe, Transform, .{ .position = math.vec3(0, 1, 40) });
    try lane.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 16, .realtime = true });
    try lane.fill();
    const stream = lane.renderers[0].assets.stream.?;
    const lowered = stream.lowered;
    lane.budget_mb = 1;
    try lane.frame();
    try expectEqual(lowered, stream.lowered);
    // And once it has, what it shows least of goes.
    for (0..texture_stream.patience) |_| try lane.frame();
    try expect(stream.lowered > lowered);
}

test "kept textures: what a probe shows as pictures come changes nothing of what the window's own draws said" {
    const lane = try Lane.create();
    defer lane.destroy();
    // From so far off that each block shows less than it does here, and where
    // it sees them with its first side: that is the one that waits.
    const probe = try lane.world.createEntity();
    try lane.world.setComponent(probe, Transform, .{ .position = math.vec3(-200, 1, -10) });
    try lane.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 16, .realtime = true });
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    // One after the other, so that the probe is drawn waiting for each.
    for (0..3) |index| {
        try Lane.paint(lane.tmp.dir, Lane.count + index);
        try lane.hang(index, Lane.count + index);
        try lane.frame();
        try lane.expectNoLess("as a picture comes", 0, null);
    }
}

test "kept textures: what the eye moves past, zooms in on or turns to is asked for in that frame" {
    const lane = try Lane.create();
    defer lane.destroy();
    // Down the lane at 8 metres a second.
    const step = 8.0 / 60.0;
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    for (0..130) |_| {
        lane.camera.pos[2] -= step;
        try lane.frame();
        // By the time it is asked again it is no eighth nearer.
        try lane.expectNoLess("running", 0.2, struct {
            fn far(self: *Lane, block: usize) bool {
                return math.length3(self.at(block).position - self.camera.pos)[0] > 12;
            }
        }.far);
    }
    // Right about: what is behind it was asked where it would come in, and
    // covers nothing until it does.
    lane.camera.forward = .{ 0, 0, 1, 0 };
    try lane.frame();
    try lane.expectNoLess("turned about", 0, null);
    // Through a glass that enlarges a little more every frame.
    for (0..40) |_| {
        lane.camera.fov_y *= 0.96;
        try lane.frame();
        try lane.expectNoLess("zooming in", 0, null);
    }
}

test "kept textures: what came near while another picture was drawn is asked where it is once the first one is back" {
    const lane = try Lane.create();
    defer lane.destroy();
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    // For a few frames the lens is a wide one, and two of them come near.
    const lens = lane.camera.fov_y;
    lane.camera.fov_y = 2.4;
    for (0..3) |_| try lane.frame();
    for ([_]f32{ -1, 1 }, Lane.count - 2..) |x, block| lane.at(block).position = math.vec3(x, 1, 2);
    for (0..3) |_| try lane.frame();
    try lane.expectNoLess("through the wide lens", 0.002, null);
    lane.camera.fov_y = lens;
    try lane.frame();
    try lane.expectNoLess("through the first lens again", 0, null);
}

test "kept textures: a scene drawn smaller asks for what the whole one did, and one made of several frames for a level more, at once" {
    const lane = try Lane.create();
    defer lane.destroy();
    // On one side of the lane they lie larger far off.
    for (lane.blocks, 0..) |entity, block| if (block % 2 == 1) {
        var material = try worn(block, 1, 0.5);
        material.far_scale = 4;
        try lane.world.setComponent(entity, components.MaterialComponent, material);
    };
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    var whole: [Lane.count]f32 = undefined;
    for (&whole, 0..) |*level, block| level.* = lane.needs(0, block).level;
    // Which has a limit of its own, and that is what the last two ask for.
    try expect(whole[Lane.count - 1] < whole[Lane.count - 2] - 1);
    // The player sees the same from one frame to the next: nothing is asked anew.
    lane.resolution = .{ .scale = 0.5, .upscaler = .spatial };
    try lane.frame();
    try expect(!lane.renderers[0].kept.turns.all);
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    try lane.expectAlike();
    for (whole, 0..) |level, block| try std.testing.expectApproxEqAbs(level, lane.needs(0, block).level, 0.01);
    // The first frame of a picture rebuilt over time is one like any other.
    lane.resolution = .{ .scale = 0.5 };
    for (0..2) |_| try lane.frame();
    try lane.expectNoLess("once the picture is made of several frames", 0, null);
    for (whole, 0..) |level, block| try std.testing.expectApproxEqAbs(level + temporal_upscaler.texture_bias, lane.needs(0, block).level, 0.01);
}

test "kept textures: a thing that comes nearer by itself is asked where it is" {
    const lane = try Lane.create();
    defer lane.destroy();
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    lane.at(11).position = math.vec3(1.2, 1, -60);
    for (0..100) |_| {
        lane.at(11).position[2] += 0.6;
        try lane.frame();
        try lane.expectNoLess("a block that flies at the eye", 0, null);
    }
    // One whose material is written every frame is made again every frame.
    lane.at(11).position[2] = -60;
    for (0..100) |index| {
        lane.at(11).position[2] += 0.6;
        var material = components.MaterialComponent{ .roughness = 0.5 + 0.001 * @as(f32, @floatFromInt(index)) };
        material.setBaseColorTexture("assets/11.png");
        try lane.world.setComponent(lane.blocks[11], components.MaterialComponent, material);
        try lane.frame();
        try lane.expectNoLess("a block that changes as it flies", 0, null);
    }
}

test "kept textures: a thing with another picture in every frame counts for about what it covers, and one that changes its picture once for no less" {
    const lane = try Lane.create();
    defer lane.destroy();
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    var most = [2]f32{ 0, 0 };
    for (0..40) |index| {
        try lane.hang(0, index % 2);
        try lane.frame();
        // From here on what is remembered is all of such frames.
        if (index < 26) continue;
        for (&most, 0..) |*cover, renderer| cover.* = @max(cover.*, lane.needs(renderer, 0).cover);
    }
    errdefer std.debug.print("\n[kept textures] it covers {d:.4} of the picture, and counts for {d:.4} of it\n", .{ most[1], most[0] });
    try expect(most[1] > 0);
    // As of its last turn, and as of this frame.
    try expect(most[0] <= 2 * most[1] + 0.001);
    try lane.hang(0, 1);
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    try lane.hang(0, 0);
    for (0..2 * texture_stream.patience) |frames| {
        try lane.frame();
        errdefer std.debug.print("\n[kept textures] {d} frames after it was hung up again\n", .{frames});
        try expect(lane.needs(0, 0).cover >= lane.needs(1, 0).cover - 0.001);
    }
}

test "kept textures: what moved while the eye looked away is asked where it is once it is seen" {
    const lane = try Lane.create();
    defer lane.destroy();
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    const ahead = lane.camera.forward;
    lane.camera.forward = -ahead;
    try lane.frame();
    for (0..Lane.count) |block| {
        const column: f32 = @floatFromInt(block % 4);
        const row: f32 = @floatFromInt(block / 4);
        lane.at(block).position = math.vec3(column * 2.2 - 3.3, row * 2.2 - 1.2, 1.5);
    }
    try lane.frame();
    lane.camera.forward = ahead;
    try lane.frame();
    try lane.expectNoLess("looked back at", 0, null);
}

test "kept textures: what the eye came near to while it looked away is asked where it is once it is seen" {
    const lane = try Lane.create();
    defer lane.destroy();
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    const ahead = lane.camera.forward;
    lane.camera.forward = -ahead;
    // Backwards down the lane, no further than what is still the same picture.
    for (0..3) |_| {
        lane.camera.pos[2] -= 2.5;
        try lane.frame();
    }
    // It stands still as it looks back.
    lane.camera.forward = ahead;
    try lane.frame();
    try lane.expectNoLess("looked back at", 0, null);
    // What it covered from further off it had said already: it counts for no
    // more than twice what it covers.
    for (0..Lane.count) |block| {
        const covers = lane.needs(1, block).cover;
        if (covers > 0) try expect(lane.needs(0, block).cover <= 2 * covers);
    }
}

test "kept textures: a picture somebody asks for says what it shows for itself, and the window goes on with what it said" {
    const lane = try Lane.create();
    defer lane.destroy();
    const here = lane.camera.pos;
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    for ([_]usize{ 1, 3, 8, 3 * texture_stream.patience }) |pictures| {
        errdefer std.debug.print("\n[kept textures] after {d} pictures\n", .{pictures});
        // From so far off that each block shows less than it does here.
        lane.camera.pos = .{ 0, 1, 90, 0 };
        lane.asked = true;
        for (0..pictures) |_| try lane.frame();
        lane.asked = false;
        lane.camera.pos = here;
        try lane.frame();
        // Nothing was forgotten, but over a film, and then all of them are asked.
        try expectEqual(pictures > texture_stream.patience, lane.renderers[0].kept.turns.all);
        try lane.expectNoLess("after pictures from elsewhere", 0, null);
        for (0..2 * texture_stream.patience) |_| try lane.frame();
        try lane.expectAlike();
    }
}

test "kept textures: a mask of what wears a thing has a claim on the room only where it is seen, and only while there is too little" {
    const lane = try Lane.create();
    defer lane.destroy();
    const painted = "assets/11.png";
    var wear = components.SurfaceWear{ .dirt = 1 };
    wear.setMaskTexture(painted);
    try lane.world.setComponent(lane.blocks[0], components.SurfaceWear, wear);
    const ahead = lane.camera.forward;
    for ([_]bool{ true, false }) |seen| {
        lane.camera.forward = if (seen) ahead else -ahead;
        for (0..2 * texture_stream.patience) |_| try lane.frame();
        for (&lane.renderers) |*renderer| {
            const mask = renderer.assets.materialTexture(painted, .numbers) orelse return error.NoMask;
            const needed = (mask.stream orelse return error.NotStreamed).needed();
            errdefer std.debug.print("\n[kept textures] {s}, kept draws {}: level {d} with {d:.4} of the picture\n", .{ if (seen) "seen" else "behind the eye", renderer.keep_draws, needed.level, needed.cover });
            // All of it either way: nobody knows where it is painted.
            try expectEqual(0, needed.level);
            try expectEqual(seen, needed.cover > 0);
        }
    }
    // While all of them are whole nobody asks, and nothing adds up.
    lane.camera.forward = ahead;
    try lane.fill();
    for (0..texture_stream.patience) |_| try lane.frame();
    const mask = lane.renderers[1].assets.materialTexture(painted, .numbers).?;
    try expectEqual(0, mask.stream.?.needed().cover);
}

test "kept textures: a probe that captures every frame has the levels it shows" {
    const lane = try Lane.create();
    defer lane.destroy();
    // The eye is far from the first block, and the probe right before it.
    lane.camera.pos = .{ 0, 1, 60, 0 };
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    try expectEqual(1, lane.needs(0, 0).planned);
    const probe = try lane.world.createEntity();
    try lane.world.setComponent(probe, Transform, .{ .position = math.vec3(-1, 1, 0) });
    try lane.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 256, .realtime = true });
    for (0..texture_stream.patience) |_| try lane.frame();
    try expectEqual(0, lane.needs(1, 0).planned);
    try expectEqual(0, lane.needs(0, 0).planned);
    // It is over when the probe is.
    lane.world.destroyEntity(probe);
    for (0..4 * texture_stream.patience) |_| try lane.frame();
    try expectEqual(1, lane.needs(0, 0).planned);
}

test "kept textures: a picture that is loaded again on the spot has all that was made of it made again" {
    var yard = try Yard.init();
    defer yard.deinit();
    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, yard.size[0], yard.size[1]);
    defer target.deinit();
    yard.streamIn(4);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    try yard.frame(&target);
    const made = yard.renderer.kept.made;
    // What was kept of it is spoiled, and no thread can take it.
    const assets = &yard.renderer.assets;
    const loader = assets.loader;
    assets.loader = null;
    defer assets.loader = loader;
    try assets.stream.?.again.append(allocator, .{ .key = try allocator.dupe(u8, "assets/near.png"), .spoiled = null });
    try yard.frame(&target);
    try expect(yard.renderer.kept.made > made);
}

test "kept textures: when levels come and go nothing is made again, and the picture is the one with all of them" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer streamed_tests.say(&yard.renderer.assets);
    // What lies on the wall is painted, and the wall throws the shadow of what
    // its picture leaves.
    const texels = try allocator.alloc(u8, Lane.side * Lane.side * 4);
    defer allocator.free(texels);
    for (texels, 0..) |*texel, index| texel.* = @truncate(index / 40);
    const paint = try png_fixture.encodeStored(allocator, Lane.side, Lane.side, texels);
    defer allocator.free(paint);
    try yard.tmp.dir.writeFile(io, .{ .sub_path = "assets/paint.png", .data = paint });
    const wall = yard.named("Near");
    var wear = components.SurfaceWear{ .snow = 0.8 };
    wear.setMaskTexture("assets/paint.png");
    try yard.world.setComponent(wall, components.SurfaceWear, wear);
    const material = yard.world.getComponentMut(wall, components.MaterialComponent).?;
    material.alpha_mode = .cutout;
    material.setNormalTexture("");
    // Right before the wall, and right before the block far away: there is no
    // room for both of their pictures.
    const eyes = [_][3]f32{ .{ -0.4, 1.6, -1.4 }, .{ 8, 3, -24.5 } };
    var exact: [eyes.len][]u8 = undefined;
    for (eyes, &exact) |eye, *picture| {
        yard.stand(eye, .{ 0, 0, -1 });
        picture.* = try yard.exact();
    }
    defer for (exact) |picture| allocator.free(picture);

    const shared = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(shared.device, yard.size[0], yard.size[1]);
    defer target.deinit();
    yard.streamIn(4);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    yard.renderer.assets.setTextures(.kept);
    yard.renderer.assets.clear();
    try yard.frames(&target);
    const kept = &yard.renderer.kept;
    const made = kept.made;
    for (0..4) |turn| {
        errdefer std.debug.print("\n[kept textures] in turn {d}\n", .{turn});
        const eye = eyes[turn % 2];
        const near = yard.color("near").stream.?;
        const far = yard.color("far").stream.?;
        const changes = [2]u32{ near.changed, far.changed };
        const mark = yard.renderer.casterMark();
        yard.stand(eye, .{ 0, 0, -1 });
        try yard.frames(&target);
        const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
        defer allocator.free(live);
        try reference_picture.expectSame(exact[turn % 2], live);
        // One came whole, and the other went for it.
        try expectEqual(0, (if (turn % 2 == 0) near else far).texture.?.top);
        if (turn > 0) try expect(near.changed != changes[0] and far.changed != changes[1]);
        // Where the snow is painted, nobody measured: all of it is wanted.
        for (yard.renderer.assets.stream.?.records.items, yard.renderer.assets.stream.?.items.items) |record, *item| {
            if (std.mem.endsWith(u8, record.key, "paint.png")) try expectEqual(0, item.need);
        }
        // The wall is the only one whose picture its shadow is cut out by.
        const casters = yard.renderer.castersChangedSince(mark);
        try expect(!casters.all);
        try expectEqual(near.changed != changes[0], casters.count() > 0);
    }
    try expectEqual(made, kept.made);
    // Where nobody knows which are gone, all of it is.
    yard.renderer.assets.stream.?.gone_unknown = true;
    try yard.frame(&target);
    try expect(kept.made > made);
}

test "kept textures: the shadow a cut-out throws is that of its picture now, whatever became of it" {
    const Step = enum { first, less_room, room_again, worn, bare, broken, mended };
    const shared = try headless.sharedDevice();
    // The spot has a map of its own, or its place in the one all lamps share.
    for ([_]u32{ 0, 8 }) |shadow_lights| {
        var yard = try Yard.init();
        defer yard.deinit();
        errdefer streamed_tests.say(&yard.renderer.assets);
        try writeHoles(yard.tmp.dir, 1);
        yard.size = .{ 1000, 600 };
        var target = try world_renderer.ColorTarget.create(shared.device, yard.size[0], yard.size[1]);
        defer target.deinit();
        // Behind the wall, over the foot of its shadow: every texel is seen of
        // the wall, and on the floor of the light that comes through it.
        yard.stand(.{ -0.8, 1.7, -4.6 }, .{ 0.05, -0.62, 0.78 });
        const wall = yard.named("Near");
        const material = yard.world.getComponentMut(wall, components.MaterialComponent).?;
        material.alpha_mode = .cutout;
        material.setNormalTexture("");
        const spot = try yard.world.createEntity();
        var before_it = Transform.ident.withRotation(math.vec3(1, 0, 0), -0.58);
        before_it.position = math.vec3(-0.6, 2.2, 0);
        try yard.world.setComponent(spot, Transform, before_it);
        try yard.world.setComponent(spot, components.LightComponent, .{ .kind = .spot, .intensity = 60, .range = 12, .inner_cone = 20, .outer_cone = 25 });
        const scene = try yard.world.createEntity();
        try yard.world.setComponent(scene, components.Environment, .{ .shadow_lights = shadow_lights });
        const maps = &yard.renderer.shadow_maps;
        maps.budget = std.math.maxInt(u64);
        yard.streamIn(4);
        yard.renderer.setAssetLoading(.background);
        const assets = &yard.renderer.assets;
        for (std.enums.values(Step)) |step| {
            errdefer std.debug.print("\n[kept textures] the wall's shadow is not the one of its picture: {t}, {d} lamps in one map\n", .{ step, shadow_lights });
            switch (step) {
                .first => {},
                .less_room => yard.settings.textures = .{ .budget_mb = 1 },
                .room_again => yard.settings.textures = .{ .budget_mb = 4 },
                .worn => try yard.world.setComponent(wall, components.SurfaceWear, .{ .snow = 0.7 }),
                .bare => yard.world.removeComponent(wall, components.SurfaceWear),
                .broken => {
                    try yard.tmp.dir.writeFile(io, .{ .sub_path = "assets/near.png", .data = "no picture" });
                    yard.renderer.invalidateAsset("assets/near.png");
                },
                .mended => {
                    try writeHoles(yard.tmp.dir, 2);
                    yard.renderer.invalidateAsset("assets/near.png");
                },
            }
            const isThere = struct {
                fn isThere(renderer: *const WorldRenderer, now: Step) bool {
                    if (renderer.pipeline.builder.busy() or renderer.assets.pendingCount() > 0) return false;
                    const stream = renderer.assets.stream orelse return false;
                    if (stream.flying.items.len > 0) return false;
                    const slot = renderer.assets.color_maps.get("assets/near.png") orelse return false;
                    const picture = slot orelse return now == .broken;
                    return now != .broken and (picture.stream.?.texture.?.top > 0) == (now == .less_room);
                }
            }.isThere;
            for (0..4000) |_| {
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
                const was_there = isThere(&yard.renderer, step);
                try yard.frame(&target);
                if (!was_there or !isThere(&yard.renderer, step)) continue;
                const moved = assets.stream.?.raised + assets.stream.?.lowered;
                const live = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
                defer allocator.free(live);
                // The same maps, but every one of them drawn anew.
                maps.whole = true;
                defer maps.whole = false;
                try yard.frame(&target);
                if (moved != assets.stream.?.raised + assets.stream.?.lowered) continue;
                const whole = try headless.readback(allocator, shared.instance, shared.device, shared.queue, &target);
                defer allocator.free(whole);
                try reference_picture.expectSame(whole, live);
                break;
            } else return error.NeverThere;
            // And none is drawn with a picture that is gone.
            var cut_out: usize = 0;
            for (maps.drawer.?.lots.items) |*lot| {
                if (!(lot.draw.alpha_cutoff > 0)) continue;
                cut_out += 1;
                for (yard.renderer.kept.table.batches.items) |*batch| {
                    if (batch.rows > 0 and batch.draw.material_bind_group == lot.draw.material_bind_group) break;
                } else return error.DrawnWithWhatIsGone;
            }
            try expectEqual(1, cut_out);
        }
    }
}

/// What the kept draws in the picture show of their pictures in one frame,
/// against what the stream goes by in the next: by then it has heard whatever
/// was asked for, and it remembers that a while. For pictures that are read one
/// way each: it knows them by their files.
const Watch = struct {
    wants: std.ArrayList(Want) = .empty,

    const Want = struct { key: u64, size_log: f32, level: f32, least: u8 };

    /// The texture it is furthest behind with.
    const Short = struct {
        /// Whole levels it goes by less than what was shown.
        levels: u8 = 0,
        shown: f32 = 0,
        need: u8 = 0,
        eased: u8 = 0,
        name: [40]u8 = @splat(' '),
    };

    fn deinit(self: *Watch) void {
        self.wants.deinit(allocator);
    }

    fn keyOf(record: *const texture_stream.Streamed) u64 {
        return std.hash.Wyhash.hash(0, record.key);
    }

    /// After a frame: how far what the stream goes by in it is behind what the
    /// frame before it showed.
    fn check(self: *Watch, renderer: *WorldRenderer) Short {
        var most = Short{};
        defer self.wants.clearRetainingCapacity();
        const stream = renderer.assets.stream orelse return most;
        for (self.wants.items) |want| for (stream.records.items, stream.items.items) |record, *item| {
            if (keyOf(record) != want.key or record.size_log != want.size_log) continue;
            const behind = item.need -| want.least;
            if (behind <= most.levels) continue;
            most = .{ .levels = behind, .shown = want.level, .need = item.need, .eased = record.eased };
            const tail = record.key[record.key.len -| most.name.len..];
            @memcpy(most.name[0..tail.len], tail);
        };
        return most;
    }

    /// Then: what this one shows, `late` of a level forgiven. How many of its
    /// pictures it was drawn with too few levels of.
    fn note(self: *Watch, renderer: *WorldRenderer, late: f32) !usize {
        self.wants.clearRetainingCapacity();
        const stream = renderer.assets.stream orelse return 0;
        if (!renderer.kept.ready or !renderer.kept.turns.begun) return 0;
        const levels = try allocator.alloc(f32, stream.records.items.len);
        defer allocator.free(levels);
        @memset(levels, std.math.inf(f32));
        levelsShown(renderer, levels);
        var blurred: usize = 0;
        for (levels, stream.records.items, stream.items.items) |level, record, *item| {
            if (level == std.math.inf(f32)) continue;
            const last: f32 = @floatFromInt(item.last);
            const least: u8 = @intFromFloat(std.math.clamp(level + late, 0, last));
            try self.wants.append(allocator, .{ .key = keyOf(record), .size_log = record.size_log, .level = level, .least = least });
            const held = record.texture orelse continue;
            blurred += @intFromBool(held.top > @as(u8, @intFromFloat(std.math.clamp(level, 0, last))));
        }
        return blurred;
    }
};

/// The first level a kept draw in the picture reads of each texture of the
/// stream, as `world_textures.askFor` works it out, in `levels`.
fn levelsShown(renderer: *WorldRenderer, levels: []f32) void {
    const table = &renderer.kept.table;
    const rows = table.rows.slice();
    const view = &renderer.texture_view;
    for (rows.items(.flags), rows.items(.seen), 0..) |flags, seen, row| {
        if (!flags.used or !seen.drawn) continue;
        const pictures = &table.batches.items[rows.items(.batch)[row]].pictures;
        if (!pictures.streamed) continue;
        if (pictures.mask) |mask| if (mask.stream) |record| {
            levels[record.index] = 0;
        };
        const making = &rows.items(.making)[row];
        const need = &making.need;
        const box = making.bounds orelse pictures.box;
        const sight: texture_need.Sight = if (box) |there| texture_need.sightOf(view, there, rows.items(.instance)[row].modelMatrix(), true) else .{ .pixel = 0, .cover = 0 };
        const detail = 5;
        const read_as = [_]?gltf.Map{ .base_color, .metallic_roughness, .normal, .emissive, null, null, .occlusion };
        for (pictures.maps.slots(), read_as, 0..) |slot, map, index| {
            const record = (slot orelse continue).stream orelse continue;
            const finest = &levels[record.index];
            const layout = map orelse if (need.surfaced) gltf.Map.base_color else {
                finest.* = 0;
                continue;
            };
            const second = need.second_uv.contains(layout);
            const density = if (second) need.second else if (need.in_metres) need.first * sight.wider else need.first;
            const often = if (index == detail) need.detail else 1;
            const level = sight.levelOf(density * often, record.size_log, view.bias);
            finest.* = @min(finest.*, if (second or index == detail or !need.far) level else world_surface.farLevel(level, record.size_log, view));
        }
    }
}

const Doing = enum { near, far, grow, hide, show, tile, paint, plain, hang, drop, jump, walk, zoom, size, look, wait };

/// A lane where anything is done, one thing a frame; with `looks` the eye turns
/// on the spot too. In no frame the stream goes by less than the one before it
/// showed, beyond what a kept draw may be late.
fn doAnything(seed: u64, looks: bool, count: usize) !void {
    const lane = try Lane.createOf(512, false);
    defer lane.destroy();
    lane.alone = true;
    var watch = Watch{};
    defer watch.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    // Laid so wide that each of the three levels is asked for from some way off.
    for (lane.blocks, 0..) |entity, block| try lane.world.setComponent(entity, components.MaterialComponent, try worn(block, 0.06, 0.5));
    for (0..2 * texture_stream.patience) |_| try lane.frame();
    var done: [6]Doing = @splat(.wait);
    var walked: usize = 100;
    var turned: usize = 100;
    var tall: u32 = 120;
    for (0..count) |index| {
        const block = random.uintLessThan(usize, Lane.count);
        const entity = lane.blocks[block];
        var what = random.enumValue(Doing);
        if (what == .look and !looks) what = .wait;
        walked += 1;
        turned += 1;
        const eye = lane.camera.pos;
        const forward = lane.camera.forward;
        switch (what) {
            .near => {
                lane.world.clearParent(entity);
                const way: math.Vec = @splat(1.5 + 5 * random.float(f32));
                lane.at(block).position = eye + forward * way + math.vec3(random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32) - 0.5);
            },
            .far => {
                lane.world.clearParent(entity);
                lane.at(block).position = math.vec3(60 * random.float(f32) - 30, 4 * random.float(f32), 90 * random.float(f32) - 60);
            },
            .grow => lane.at(block).scale = math.vec3(0.3 + 5 * random.float(f32), 0.3 + 5 * random.float(f32), 0.3 + 5 * random.float(f32)),
            .hide => lane.world.getComponentMut(entity, components.MeshRenderer).?.visible = false,
            .show => lane.world.getComponentMut(entity, components.MeshRenderer).?.visible = true,
            .tile => try lane.world.setComponent(entity, components.MaterialComponent, try worn(block, @exp2(-1 - 4 * random.float(f32)), random.float(f32))),
            .paint => try lane.world.setComponent(entity, components.MaterialComponent, try worn(random.uintLessThan(usize, Lane.count), 0.06, random.float(f32))),
            .plain => lane.world.removeComponent(entity, components.MaterialComponent),
            .hang => lane.world.setParent(entity, lane.blocks[random.uintLessThan(usize, Lane.count)]) catch {},
            .drop => lane.world.clearParent(entity),
            .jump => {
                const angle = std.math.tau * random.float(f32);
                lane.camera.pos = .{ 40 * random.float(f32) - 20, 1 + 2 * random.float(f32), 80 * random.float(f32) - 50, 0 };
                lane.camera.forward = .{ @sin(angle), 0, -@cos(angle), 0 };
                // To somewhere near by it is a step and a turn.
                if (math.length3(lane.camera.pos - eye)[0] <= 8) {
                    walked = 0;
                    turned = 0;
                }
            },
            .walk => {
                lane.camera.pos = eye + forward * @as(math.Vec, @splat(0.13));
                walked = 0;
            },
            .zoom => {
                const before = @tan(lane.camera.fov_y / 2);
                lane.camera.fov_y = 0.2 + 1.4 * random.float(f32);
                const wider = @tan(lane.camera.fov_y / 2) / before;
                // A little nearer is as a step is; a little wider shows more
                // of what was cut off at the corners, as a turn does.
                if (wider > 0.98 and wider <= 1) walked = 0;
                if (wider > 1 and wider < 1.51) turned = 0;
            },
            .size => {
                const sizes = [_][2]u32{ .{ 160, 120 }, .{ 320, 240 }, .{ 80, 60 }, .{ 240, 90 }, .{ 90, 160 } };
                const size = sizes[random.uintLessThan(usize, sizes.len)];
                lane.target.deinit();
                lane.target = try .create(lane.renderers[0].device, size[0], size[1]);
                // Another shape has other corners.
                if (size[1] * 3 > tall * 2 and tall * 3 > size[1] * 2) turned = 0;
                tall = size[1];
            },
            .look => {
                const angle = std.math.tau * random.float(f32);
                lane.camera.forward = .{ @sin(angle), 0, -@cos(angle), 0 };
                turned = 0;
            },
            .wait => {},
        }
        std.mem.copyBackwards(Doing, done[1..], done[0 .. done.len - 1]);
        done[0] = what;
        try lane.frame();
        const short = watch.check(&lane.renderers[0]);
        if (short.levels > 0) {
            std.debug.print("\n[kept textures] seed {d}, frame {d}: {s} is planned from level {d} on ({d} frames eased), the frame before showed {d:.2}; after {any}\n", .{ seed, index, &short.name, short.need, short.eased, short.shown, done });
            return error.GoesByLess;
        }
        // By steps a thing comes an eighth nearer at most before it is asked
        // again. How far a turn on the spot takes it is up to the lens.
        const corner = lane.renderers[0].texture_view.corner;
        const late: f32 = 0.002 + @as(f32, if (walked <= 13) 0.2 else 0) + if (turned <= 13) -1.5 * @log2(corner) else 0;
        _ = try watch.note(&lane.renderers[0], late);
    }
}

fn worn(picture: usize, tiles: f32, roughness: f32) !components.MaterialComponent {
    var material = components.MaterialComponent{ .roughness = roughness, .uv_scale = .{ tiles, tiles, 0, 0 } };
    var name: [64]u8 = undefined;
    material.setBaseColorTexture(try std.fmt.bufPrint(&name, "assets/{d}.png", .{picture}));
    return material;
}

test "kept textures: whatever is done, no kept draw goes with less than the picture shows" {
    for (0..4) |seed| try doAnything(seed, false, 300);
}

test "kept textures: and the eye turning on the spot too, with no less than that explains" {
    for (20..24) |seed| try doAnything(seed, true, 300);
}

/// Twelve pictures of three levels, on things of any size anywhere before the
/// eye, half of them collected in every frame, with room for some of it.
fn crowded(seed: u64) !*Lane {
    const lane = try Lane.createOf(512, false);
    errdefer lane.destroy();
    lane.alone = true;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    for (lane.blocks, 0..) |entity, block| {
        lane.at(block).* = .{
            .position = math.vec3(8 * random.float(f32) - 4, 3 * random.float(f32) - 0.5, 3 - 14 * random.float(f32)),
            .scale = @splat(0.5 + 3 * random.float(f32)),
        };
        if (random.boolean()) try lane.world.setComponent(entity, components.Outline, .{});
        if (random.boolean()) try lane.world.setComponent(entity, components.MaterialComponent, try worn(block, @exp2(-4 * random.float(f32)), 0.5));
    }
    lane.budget_mb = @intCast(2 + seed % 3);
    return lane;
}

/// How often a level came or went.
fn swapsOf(lane: *const Lane) !u64 {
    const stream = lane.renderers[0].assets.stream orelse return error.NothingStreamed;
    return stream.raised + stream.lowered;
}

test "kept textures: with too little room for what is seen, levels come to rest as the picture does" {
    var moved: [6]u64 = undefined;
    var short: usize = 0;
    for (&moved, 0..) |*count, seed| {
        const lane = try crowded(seed);
        defer lane.destroy();
        for (0..12 * texture_stream.patience) |_| {
            try lane.frame();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const before = try swapsOf(lane);
        for (0..200) |_| {
            try lane.frame();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        count.* = try swapsOf(lane) - before;
        short += @intFromBool(lane.renderers[0].assets.stream.?.numbers().short > 0);
    }
    try expect(short > 0);
    try std.testing.expectEqualSlices(u64, &.{ 0, 0, 0, 0, 0, 0 }, &moved);
}

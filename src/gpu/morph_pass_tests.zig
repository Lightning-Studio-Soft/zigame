//! Tests for `morph_pass.zig`: a face the graphics card moves is the face the
//! processor moves, in its picture, its shadow, its outline and its motion
//! vectors. Needs a GPU.
const std = @import("std");
const wgpu = @import("wgpu");
const bench = @import("../harness/bench.zig");
const components = @import("../components/mod.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const headless = @import("headless.zig");
const math = @import("../math/vec.zig");
const morph_pass = @import("morph_pass.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const reference_picture = @import("reference_picture.zig");
const velocity = @import("velocity_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const width = 256;
const height = 192;
const shape_count = 200;

/// A head on a floor in the sun, and a renderer that films it.
const Stage = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    world: World,
    head: Entity = undefined,
    renderer: world_renderer.WorldRenderer,
    seconds: f32 = 0,

    fn init(self: *Stage, way: morph_pass.Way, memory: std.mem.Allocator) !void {
        const device = try headless.sharedDevice();
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .world = World.init(allocator), .renderer = .init(memory, device.device, device.queue) };
        errdefer self.deinit();
        self.root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try face_fixture.glb(allocator, .{ .shapes = shape_count, .band = true });
        defer allocator.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
        self.renderer.setAssetRoot(self.root_buffer[0..self.root_len]);
        self.renderer.film = true;
        self.renderer.morphs.way = way;

        const world = &self.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.9) });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .cast_shadows = true });
        const floor = try world.createNamedEntity("Floor");
        try world.setComponent(floor, Transform, .{ .position = math.vec3(0, 0.3, 0), .scale = math.splat3(6) });
        var plane = components.MeshRenderer{};
        plane.setMesh("plane");
        try world.setComponent(floor, components.MeshRenderer, plane);
        self.head = try world.createNamedEntity("Head");
        try world.setComponent(self.head, Transform, .{});
        var mesh = components.MeshRenderer{};
        mesh.setMesh("assets/face.glb");
        try world.setComponent(self.head, components.MeshRenderer, mesh);
        try world.setComponent(self.head, components.Outline, .{ .width = 12, .color = .{ 0.1, 1, 0.2, 1 } });
        var turn = components.Animator{ .time = 0.2, .playing = false };
        turn.setClip("Turn");
        try world.setComponent(self.head, components.Animator, turn);
        try world.setComponent(self.head, components.BlendShapes, .{});
    }

    fn deinit(self: *Stage) void {
        self.renderer.deinit();
        self.world.deinit();
        self.tmp.cleanup();
    }

    /// Forty shapes on their way, all over the head and past the 64th, and the
    /// neck turning under them.
    fn pose(self: *Stage, moment: usize) !void {
        const at: f32 = @floatFromInt(moment);
        self.seconds = at / 30;
        self.world.getComponentMut(self.head, components.Animator).?.time = 0.2 + at * 0.03;
        const worn = self.world.getComponentMut(self.head, components.BlendShapes).?;
        var buffer: [16]u8 = undefined;
        for (0..40) |index| {
            const shape = index * 5 + 4;
            try worn.set(face_fixture.nameOf(&buffer, shape), 0.6 + 0.4 * @sin(at * 0.7 + @as(f32, @floatFromInt(shape))));
        }
    }

    fn draw(self: *Stage) ![]u8 {
        const device = try headless.sharedDevice();
        const view = world_renderer.EntityCamera.lookingAt(math.vec3(0.6, 1.5, 2.1), math.vec3(0, 0.95, 0));
        return headless.renderToPixelsWithSettings(allocator, &self.renderer, device.instance, &self.world, view.camera(), width, height, self.seconds, null, .{ .resolution = .{ .upscaler = .spatial } });
    }
};

test "a face is the same whichever of the two moves it: its picture, its outline, its shadow and its motion" {
    var stages: [2]Stage = undefined;
    try stages[0].init(.processor, allocator);
    defer stages[0].deinit();
    try stages[1].init(.card, allocator);
    defer stages[1].deinit();
    var last: ?[]u8 = null;
    defer if (last) |pixels| allocator.free(pixels);
    for (0..4) |moment| {
        errdefer std.debug.print("\n[morph pass] frame {d}\n", .{moment});
        var pictures: [2][]u8 = undefined;
        for (&stages, &pictures) |*stage, *picture| {
            try stage.pose(moment);
            picture.* = try stage.draw();
        }
        defer allocator.free(pictures[1]);
        // Each went its way, and with what it was told to: the head and its band have a copy.
        try expectEqual(@as(usize, 0), stages[0].renderer.morphs.dispatched);
        try expectEqual(@as(usize, 1), stages[1].renderer.morphs.dispatched);
        for (&stages) |*stage| try expect(stage.renderer.morph_buffers.count() >= 1);
        // One step of a colour is the most a rounding of the last digit makes, and few
        // pixels on an edge fall to its other side.
        var other: usize = 0;
        for (0..width * height) |index| {
            const left = pictures[0][index * 4 ..][0..4];
            const right = pictures[1][index * 4 ..][0..4];
            const apart = @max(@max(@abs(@as(i32, left[0]) - right[0]), @abs(@as(i32, left[1]) - right[1])), @abs(@as(i32, left[2]) - right[2]));
            if (apart > 2) other += 1;
        }
        errdefer std.debug.print("{d} pixels apart\n", .{other});
        try expect(other <= 4);
        // Its motion as well, from the second frame on.
        const own = try expectSameMotion(&stages);
        if (moment > 0) try expect(own > 2000);
        // And it does move: the frames are no still picture of one face.
        if (last) |pixels| {
            try expect(!std.mem.eql(u8, pixels, pictures[0]));
            allocator.free(pixels);
        }
        last = pictures[0];
    }
}

/// Fails unless the last frames of both had the motion vectors of one face;
/// answers how many pixels move by themselves.
fn expectSameMotion(stages: *[2]Stage) !usize {
    const device = try headless.sharedDevice();
    const left = try velocity.readVectors(&stages[0].renderer, device);
    defer allocator.free(left);
    const right = try velocity.readVectors(&stages[1].renderer, device);
    defer allocator.free(right);
    try expectEqual(left.len, right.len);
    var own: usize = 0;
    var astray: usize = 0;
    for (left, right) |first, second| {
        if (velocity.isOwn(first)) own += 1;
        if (velocity.isOwn(first) != velocity.isOwn(second)) {
            astray += 1;
        } else if (velocity.isOwn(first) and @max(@abs(first[0] - second[0]), @abs(first[1] - second[1])) > 0.25 / @as(f32, width)) astray += 1;
    }
    errdefer std.debug.print("{d} of {d} vectors astray\n", .{ astray, own });
    try expect(astray <= 8);
    return own;
}

test "a face whose shapes stand still is not moved again" {
    var stage: Stage = undefined;
    try stage.init(.card, allocator);
    defer stage.deinit();
    try stage.pose(1);
    allocator.free(try stage.draw());
    try expectEqual(@as(usize, 1), stage.renderer.morphs.dispatched);
    // It comes to rest: the frame after the last change still has its past.
    allocator.free(try stage.draw());
    for (0..3) |_| {
        stage.renderer.morphs.dispatched = 0;
        allocator.free(try stage.draw());
        try expectEqual(@as(usize, 0), stage.renderer.morphs.dispatched);
    }
    try stage.pose(2);
    allocator.free(try stage.draw());
    try expectEqual(@as(usize, 1), stage.renderer.morphs.dispatched);
}

test "a face that changes every frame takes no memory from one frame to the next" {
    for ([_]morph_pass.Way{ .processor, .card }) |way| {
        errdefer std.debug.print("\n[morph pass] by the {t}\n", .{way});
        var counting = bench.CountingAllocator{ .child = allocator };
        var stage: Stage = undefined;
        try stage.init(way, counting.allocator());
        defer stage.deinit();
        for (0..8) |moment| {
            try stage.pose(moment);
            allocator.free(try stage.draw());
        }
        const before = counting.count;
        const held = counting.live_bytes;
        for (8..14) |moment| {
            try stage.pose(moment);
            allocator.free(try stage.draw());
        }
        errdefer std.debug.print("{d} allocations in six frames, {d} bytes more\n", .{ counting.count - before, counting.live_bytes - held });
        try expectEqual(before, counting.count);
        try expectEqual(held, counting.live_bytes);
    }
}

test "a live window goes on with the processor until the pipeline is there, and no picture waits for it" {
    const device = try headless.sharedDevice();
    var builder = pipeline_builder.Builder{};
    var pass = morph_pass.MorphPass{};
    defer pass.deinit(allocator);
    defer builder.deinit();
    builder.begin(allocator, true);
    try expect(!pass.ready(allocator, device.device, &builder));
    // It has not begun a frame since, so it does not know, done or not.
    try expect(!pass.ready(allocator, device.device, &builder));
    // A picture that has to be whole, in the middle of it.
    builder.beside = false;
    try expect(!pass.ready(allocator, device.device, &builder) and pass.pipeline == null);
    while (!pass.ready(allocator, device.device, &builder)) {
        std.Thread.yield() catch {};
        builder.begin(allocator, true);
    }
    try expect(pass.pipeline != null and pass.order == null);

    // The renderer goes while a worker has the order, or before one had it.
    var ending = pipeline_builder.Builder{};
    var left = morph_pass.MorphPass{};
    ending.begin(allocator, true);
    try expect(!left.ready(allocator, device.device, &ending));
    ending.deinit();
    left.deinit(allocator);

    // Without a window it is made as it is asked for.
    var alone = pipeline_builder.Builder{};
    defer alone.deinit();
    var at_once = morph_pass.MorphPass{};
    defer at_once.deinit(allocator);
    alone.begin(allocator, false);
    try expect(at_once.ready(allocator, device.device, &alone));
}

test "a GPU error on the way has the face moved on the next frame" {
    const gpu_errors = @import("gpu_errors.zig");
    gpu_errors.test_expects_errors = true;
    defer gpu_errors.test_expects_errors = false;
    var plain: Stage = undefined;
    try plain.init(.card, allocator);
    defer plain.deinit();
    var failing: Stage = undefined;
    try failing.init(.card, allocator);
    defer failing.deinit();
    for ([_]*Stage{ &plain, &failing }) |stage| {
        try stage.pose(3);
        if (stage == &failing) gpu_errors.report("validation", "one a test makes");
        allocator.free(try stage.draw());
        allocator.free(try stage.draw());
    }
    const wanted = try plain.draw();
    defer allocator.free(wanted);
    const got = try failing.draw();
    defer allocator.free(got);
    var other: usize = 0;
    for (wanted, got) |left, right| other += @intFromBool(@abs(@as(i32, left) - right) > 2);
    try expect(other <= 8);
}

/// Pixels of two pictures more than two steps of a colour apart.
fn pixelsApart(first: []const u8, second: []const u8) usize {
    var other: usize = 0;
    for (0..width * height) |index| {
        const left = first[index * 4 ..][0..4];
        const right = second[index * 4 ..][0..4];
        const apart = @max(@max(@abs(@as(i32, left[0]) - right[0]), @abs(@as(i32, left[1]) - right[1])), @abs(@as(i32, left[2]) - right[2]));
        if (apart > 2) other += 1;
    }
    return other;
}

/// Turns the rest normals of every part of `glb` the other way: another model of
/// exactly the same sizes.
fn turnNormals(glb: []u8) !void {
    const json_len = std.mem.readInt(u32, glb[12..16], .little);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, glb[20..][0..json_len], .{});
    defer parsed.deinit();
    const bin = glb[20 + json_len + 8 ..];
    const root = parsed.value.object;
    for (root.get("meshes").?.array.items) |mesh| for (mesh.object.get("primitives").?.array.items) |part| {
        const at: usize = @intCast(part.object.get("attributes").?.object.get("NORMAL").?.integer);
        const accessor = root.get("accessors").?.array.items[at].object;
        const view = root.get("bufferViews").?.array.items[@intCast(accessor.get("bufferView").?.integer)].object;
        const from: usize = if (view.get("byteOffset")) |offset| @intCast(offset.integer) else 0;
        const count: usize = @intCast(accessor.get("count").?.integer);
        for (0..count * 3) |index| bin[from + index * 4 + 3] ^= 0x80;
    };
}

/// Gives a block that came back out again for the next one of its size, as any
/// allocator may.
const Recycler = struct {
    held: std.atomic.Value(bool) = .init(false),
    blocks: [4096]Block = undefined,
    count: usize = 0,

    const Block = struct { memory: []u8, alignment: std.mem.Alignment };
    const under = std.heap.smp_allocator;

    fn it(self: *Recycler) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn deinit(self: *Recycler) void {
        for (self.blocks[0..self.count]) |block| under.rawFree(block.memory, block.alignment, @returnAddress());
    }

    fn lock(self: *Recycler) void {
        while (self.held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, from: usize) ?[*]u8 {
        const self: *Recycler = @ptrCast(@alignCast(context));
        self.lock();
        defer self.held.store(false, .release);
        var index = self.count;
        while (index > 0) {
            index -= 1;
            const block = self.blocks[index];
            if (block.memory.len != len or block.alignment != alignment) continue;
            std.mem.copyForwards(Block, self.blocks[index .. self.count - 1], self.blocks[index + 1 .. self.count]);
            self.count -= 1;
            return block.memory.ptr;
        }
        return under.rawAlloc(len, alignment, from);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, from: usize) void {
        const self: *Recycler = @ptrCast(@alignCast(context));
        self.lock();
        defer self.held.store(false, .release);
        if (self.count == self.blocks.len) return under.rawFree(memory, alignment, from);
        self.blocks[self.count] = .{ .memory = memory, .alignment = alignment };
        self.count += 1;
    }
};

test "a model that loads again where the last one lay is drawn as it is now" {
    for ([_]morph_pass.Way{ .processor, .card }) |way| {
        var recycler: Recycler = .{};
        defer recycler.deinit();
        var stage: Stage = undefined;
        try stage.init(way, recycler.it());
        defer stage.deinit();
        try stage.pose(1);
        allocator.free(try stage.draw());
        const old = try stage.draw();
        defer allocator.free(old);
        const lay = stage.renderer.assets.mesh("assets/face.glb").?.model.primitives.ptr;

        const bytes = try face_fixture.glb(allocator, .{ .shapes = shape_count, .band = true });
        defer allocator.free(bytes);
        try turnNormals(bytes);
        try stage.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
        stage.renderer.assets.invalidate("assets/face.glb");
        const got = try stage.draw();
        defer allocator.free(got);
        try expectEqual(lay, stage.renderer.assets.mesh("assets/face.glb").?.model.primitives.ptr);

        var fresh: Stage = undefined;
        try fresh.init(way, allocator);
        defer fresh.deinit();
        try fresh.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
        fresh.renderer.assets.invalidate("assets/face.glb");
        try fresh.pose(1);
        allocator.free(try fresh.draw());
        const wanted = try fresh.draw();
        defer allocator.free(wanted);
        try expect(pixelsApart(old, wanted) > 1000);
        try expect(pixelsApart(got, wanted) <= 4);
    }
}

test "both ways give one picture for faces of every kind and weights past their ends" {
    const Kind = struct { skinned: bool, normals: bool, scale: f32, replace: bool };
    for ([_]Kind{
        .{ .skinned = true, .normals = true, .scale = -1, .replace = false },
        .{ .skinned = true, .normals = false, .scale = 2.5, .replace = false },
        .{ .skinned = false, .normals = true, .scale = 1.5, .replace = true },
        .{ .skinned = false, .normals = false, .scale = -0.7, .replace = false },
    }) |kind| {
        var stages: [2]Stage = undefined;
        try stages[0].init(.processor, allocator);
        defer stages[0].deinit();
        try stages[1].init(.card, allocator);
        defer stages[1].deinit();
        const bytes = try face_fixture.glb(allocator, .{ .shapes = shape_count, .band = true, .skinned = kind.skinned, .normals = kind.normals, .worn = 77 });
        defer allocator.free(bytes);
        for (&stages) |*stage| {
            try stage.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
            stage.renderer.assets.invalidate("assets/face.glb");
            if (!kind.skinned) stage.world.removeComponent(stage.head, components.Animator);
            for (0..3) |moment| {
                if (kind.skinned) try stage.pose(moment);
                const worn = stage.world.getComponentMut(stage.head, components.BlendShapes).?;
                worn.replace = kind.replace;
                var buffer: [16]u8 = undefined;
                for (0..shape_count) |shape| try worn.set(face_fixture.nameOf(&buffer, shape), kind.scale * @sin(@as(f32, @floatFromInt(shape * (moment + 1)))));
                allocator.free(try stage.draw());
            }
        }
        _ = try expectSameMotion(&stages);
        // The picture without its blur, which spreads the vector of one pixel on an
        // edge over a dozen of them.
        var pictures: [2][]u8 = undefined;
        for (&stages, &pictures) |*stage, *picture| {
            var eyes = stage.world.entityIterator();
            while (eyes.next()) |entity| if (stage.world.getComponentMut(entity, components.PostProcess)) |post| {
                post.motion_blur = 0;
            };
            picture.* = try stage.draw();
        }
        defer for (pictures) |picture| allocator.free(picture);
        errdefer std.debug.print("\n[morph pass] {any}: {d} pixels apart\n", .{ kind, pixelsApart(pictures[0], pictures[1]) });
        try expect(pixelsApart(pictures[0], pictures[1]) <= 4);
    }
}

test "a copy's group holds what it goes by, so no other buffer comes to lie where one of them was" {
    const device = try headless.sharedDevice();
    var pipeline = morph_pass.MorphPass.make(device.device);
    defer pipeline.deinit();
    var rest: [3]wgpu.WGPUBuffer = undefined;
    for (&rest) |*buffer| buffer.* = storageBuffer(device.device);
    defer for (rest) |buffer| wgpu.wgpuBufferRelease(buffer);
    var named: [3]wgpu.WGPUBuffer = undefined;
    for (&named) |*buffer| buffer.* = storageBuffer(device.device);
    var groups: morph_pass.Groups = .{};
    defer groups.release();
    const moves = morph_pass.Moves{ .first = rest[1], .shapes = rest[2], .moves = named[0], .turns = true };
    _ = groups.of(&pipeline, rest[0], &moves, named[1], storage_size, named[2]);
    for (named) |buffer| wgpu.wgpuBufferRelease(buffer);
    // An allocator gives a block that came back out again first.
    var others: [64]wgpu.WGPUBuffer = undefined;
    for (&others) |*buffer| buffer.* = storageBuffer(device.device);
    defer for (others) |buffer| wgpu.wgpuBufferRelease(buffer);
    for (others) |other| for (named) |buffer| try expect(other != buffer);
}

const storage_size = 256;

fn storageBuffer(device: wgpu.WGPUDevice) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = .{ .data = "named", .length = 5 },
        .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst,
        .size = storage_size,
        .mappedAtCreation = @intFromBool(false),
    });
}

test "a face goes on moving when others come in beside it, and when it stood still for long" {
    var stages: [2]Stage = undefined;
    try stages[0].init(.processor, allocator);
    defer stages[0].deinit();
    try stages[1].init(.card, allocator);
    defer stages[1].deinit();
    var others: [2][3]Entity = undefined;
    for (0..10) |moment| {
        var pictures: [2][]u8 = undefined;
        for (&stages, &others, &pictures) |*stage, *heads, *picture| {
            const world = &stage.world;
            // One more at a time: the weights of all of them need a larger buffer.
            if (moment >= 2 and moment < 5) {
                const head = try world.createNamedEntity("Another");
                heads[moment - 2] = head;
                try world.setComponent(head, Transform, .{ .position = math.vec3(@as(f32, @floatFromInt(moment)) * 0.8 - 2.4, 0, -1.2) });
                const mesh = world.getComponent(stage.head, components.MeshRenderer).?.*;
                try world.setComponent(head, components.MeshRenderer, mesh);
            }
            // Longer than the shape a frame leaves for the next is kept (`world_motion.zig`).
            if (moment == 7) for (0..64) |_| allocator.free(try stage.draw());
            try stage.pose(moment);
            const worn = world.getComponent(stage.head, components.BlendShapes).?.*;
            for (heads[0..@min(3, moment -| 1)]) |head| try world.setComponent(head, components.BlendShapes, worn);
            picture.* = try stage.draw();
        }
        defer for (pictures) |picture| allocator.free(picture);
        errdefer std.debug.print("[morph pass] frame {d}\n", .{moment});
        try reference_picture.expectClose(.{ .width = width, .height = height, .pixels = pictures[0] }, .{ .width = width, .height = height, .pixels = pictures[1] });
    }
}

test "a face that stands still lets go of what it moved with, and of the model it had before" {
    const device = try headless.sharedDevice();
    var stage: Stage = undefined;
    try stage.init(.card, allocator);
    defer stage.deinit();
    // Longer than the motion vectors keep the shape of a frame before.
    const long = 70;
    try stage.pose(1);
    for (0..long) |_| allocator.free(try stage.draw());
    const once = headless.census(device.instance);
    for (0..6) |moment| {
        try stage.pose(moment);
        allocator.free(try stage.draw());
    }
    stage.renderer.assets.invalidate("assets/face.glb");
    for (0..long) |_| allocator.free(try stage.draw());
    const again = headless.census(device.instance);
    errdefer std.debug.print("\n[morph pass] buffers {d} and {d}, bind groups {d} and {d}\n", .{ once.buffers, again.buffers, once.bind_groups, again.bind_groups });
    // A group holds the buffers of the model it was made for, all of them.
    try expect(again.bind_groups <= once.bind_groups);
}

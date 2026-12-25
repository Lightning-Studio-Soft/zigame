//! **What faces cost** (docs/RENDERING.md → "Animation" → "Morph targets"): one
//! head and ten, of 20,301 vertices and 130 shapes that each move half of them,
//! with 1, 4, 40 and 130 shapes changing every frame. For each: a script that sets
//! the weights by name; the loop of zigame 1.0, which went over every vertex for
//! every shape and sent them to the card; the processor's way today; and the
//! graphics card's, with the card's own clock.
//!
//! A frame's cost is told as what it takes over the same frame with the faces
//! held still. Ten heads with forty shapes each, set by a script and drawn, are held
//! to a millisecond of the processor, on a ReleaseFast build where
//! `bench.clockVerdict` trusts the clock (`-Dtest-jobs=1` on an idle machine).
//! The row with one shape comes first in its group. On a Mac it reads higher than
//! the one with four, though it runs fewer instructions: it is not a shape's price.
//! A Debug build draws a small head twice, to know that the bench still runs.
//! Needs a GPU.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const bench = @import("../harness/bench.zig");
const components = @import("../components/mod.zig");
const core = @import("../core.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const gltf = @import("../assets/gltf.zig");
const headless = @import("headless.zig");
const math = @import("../math/vec.zig");
const mesh = @import("../scene/mesh/mesh.zig");
const morph_pass = @import("morph_pass.zig");
const submit = @import("submit.zig");
const support = @import("../scripting/test_support.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;

const measures = builtin.mode == .fast;
const shape_count = 130;
const detail: u32 = if (measures) 100 else 16;
const frames: usize = if (measures) 120 else 2;
const most_heads = 10;
const budget_ms: f64 = 1;

/// Milliseconds of one frame, the middle one of many.
const Samples = struct {
    taken: [frames]u64 = @splat(0),
    count: usize = 0,

    fn add(self: *Samples, nanoseconds: u64) void {
        self.taken[self.count] = nanoseconds;
        self.count += 1;
    }

    fn middle(self: *Samples) f64 {
        if (self.count == 0) return 0;
        std.mem.sort(u64, self.taken[0..self.count], {}, std.sort.asc(u64));
        return @as(f64, @floatFromInt(self.taken[self.count / 2])) / std.time.ns_per_ms;
    }
};

const Measured = struct {
    /// To make and send a frame.
    frame: f64,
    /// On the card, for the shapes alone. Null: this card tells no time.
    card: ?f64,
};

/// How many frames are measured. A card that is none, but the processor playing one,
/// draws a frame in a tenth of a second and has no time of its own to tell.
fn rounds() !usize {
    return if ((try headless.sharedDevice()).software) @min(frames, 6) else frames;
}

const Stage = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    world: World,
    heads: [most_heads]Entity = undefined,
    count: usize,
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,

    fn init(self: *Stage, bytes: []const u8, heads: usize, way: morph_pass.Way) !void {
        const device = try headless.sharedDevice();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .world = World.init(allocator),
            .count = heads,
            .renderer = .init(std.heap.c_allocator, device.device, device.queue),
            .target = try .create(device.device, 1280, 720),
        };
        errdefer self.deinit();
        const root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
        self.renderer.setAssetRoot(self.root_buffer[0..root_len]);
        self.renderer.morphs.way = way;
        const sun = try self.world.createNamedEntity("Sun");
        try self.world.setComponent(sun, Transform, .{ .position = math.vec3(0, 10, 0), .rotation = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), -0.9) });
        try self.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .cast_shadows = true });
        for (self.heads[0..heads], 0..) |*head, index| {
            head.* = try self.world.createEntity();
            const column: f32 = @floatFromInt(index % 5);
            const row: f32 = @floatFromInt(index / 5);
            try self.world.setComponent(head.*, Transform, .{ .position = math.vec3((column - 2) * 1.3, 0, -row * 1.5) });
            var looks = components.MeshRenderer{};
            looks.setMesh("assets/face.glb");
            try self.world.setComponent(head.*, components.MeshRenderer, looks);
            try self.world.setComponent(head.*, components.BlendShapes, .{});
        }
    }

    fn deinit(self: *Stage) void {
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
        self.tmp.cleanup();
    }

    /// `shapes` weights of every head, each on a way of its own.
    fn wear(self: *Stage, shapes: usize, moment: usize) !void {
        for (self.heads[0..self.count], 0..) |head, which| {
            const worn = self.world.getComponentMut(head, components.BlendShapes).?;
            worn.tidy();
            for (0..shapes) |shape| {
                var buffer: [16]u8 = undefined;
                const at: f32 = @floatFromInt(moment * 3 + shape * 7 + which);
                try worn.setTidy(face_fixture.nameOf(&buffer, shape), 0.3 + 0.2 * @sin(at * 0.21));
            }
        }
    }

    fn draw(self: *Stage, timed: bool) !void {
        const view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 5.5), math.vec3(0, 0.9, 0));
        const clock = &self.renderer.frame_clock;
        if (timed) clock.beginTimes(allocator, self.renderer.device, self.renderer.queue);
        try self.renderer.render(&self.world, view.camera(), &self.target, 0);
        if (timed) clock.end();
    }

    fn wait(self: *Stage) void {
        _ = wgpu.wgpuDevicePoll(self.renderer.device, @intFromBool(true), null);
    }

    fn measure(self: *Stage, shapes: usize, changing: bool) !Measured {
        // Everything is loaded, made and as large as it gets.
        for (0..4) |moment| {
            try self.wear(shapes, moment);
            try self.draw(false);
            self.wait();
        }
        var frame = Samples{};
        var card = Samples{};
        for (0..try rounds()) |moment| {
            if (changing) try self.wear(shapes, moment + 4);
            var clock = bench.Stopwatch.start(std.testing.io);
            try self.draw(false);
            frame.add(clock.lap());
            self.wait();
        }
        // The card's clock in frames of their own: asking it costs a little too.
        for (0..try rounds()) |moment| {
            if (changing) try self.wear(shapes, moment + 4 + frames);
            try self.draw(true);
            self.wait();
            self.renderer.frame_clock.finish();
            const times = self.renderer.frame_clock.latest() orelse break;
            for (times.slice()) |*pass| if (std.mem.eql(u8, pass.name.slice(), "morph") and pass.untimed == 0) card.add(pass.ns);
        }
        return .{ .frame = frame.middle(), .card = if (card.count > 0) card.middle() else null };
    }
};

/// What `heads` scripts take that each give a face of its own `shapes` weights by
/// name, in one call.
fn scripted(heads: usize, shapes: usize) !f64 {
    // How fine the head is makes no difference to a script.
    const bytes = try face_fixture.glb(allocator, .{ .shapes = shape_count, .detail = 8 });
    defer allocator.free(bytes);
    const script = try std.fmt.allocPrint(allocator,
        \\local names, weights, moment = nil, {{}}, 0
        \\function on_update(self)
        \\  names = names or zigame.animation.shapes(self)
        \\  moment = moment + 1
        \\  for shape = 1, {d} do
        \\    weights[names[shape]] = 0.3 + 0.2 * math.sin((moment * 3 + shape * 7) * 0.21)
        \\  end
        \\  zigame.animation.set_shapes(self, weights)
        \\end
    , .{shapes});
    defer allocator.free(script);
    var game: support.Harness = .{};
    try game.startOn(std.heap.c_allocator, .{});
    defer game.deinit();
    try game.tmp.dir.createDirPath(std.testing.io, "assets");
    try game.write("assets/face.glb", bytes);
    try game.write("scripts/face.lua", script);
    var library = core.animation.Library.init(allocator);
    defer library.deinit();
    library.setRoot(game.root());
    game.runtime.animation_library = &library;
    for (0..heads) |_| {
        const head = try game.spawnScript("Head", "scripts/face.lua");
        var looks = components.MeshRenderer{};
        looks.setMesh("assets/face.glb");
        try game.world.setComponent(head, components.MeshRenderer, looks);
    }
    for (0..4) |_| game.runtime.update(1.0 / 60.0);
    var samples = Samples{};
    for (0..frames) |_| {
        var clock = bench.Stopwatch.start(std.testing.io);
        game.runtime.update(1.0 / 60.0);
        samples.add(clock.lap());
    }
    try game.expectNoErrors();
    return samples.middle();
}

/// zigame 1.0's face: a move and a turn for every vertex in every shape, and a
/// copy of the mesh for every head, sent to the card.
const Old = struct {
    base: []const mesh.Vertex,
    positions: [][3]f32,
    normals: [][3]f32,
    out: []mesh.Vertex,

    fn init(arena: std.mem.Allocator, primitive: *const gltf.Primitive) !Old {
        const count = primitive.mesh.vertices.len;
        const self = Old{
            .base = primitive.mesh.vertices,
            .positions = try arena.alloc([3]f32, count * shape_count),
            .normals = try arena.alloc([3]f32, count * shape_count),
            .out = try arena.alloc(mesh.Vertex, count),
        };
        @memset(self.positions, @splat(0));
        @memset(self.normals, @splat(0));
        for (primitive.morph.?.targets, 0..) |*target, shape| for (target.positions, target.normals.?, 0..) |move, turn, index| {
            const vertex = if (target.vertices) |vertices| vertices[index] else index;
            self.positions[shape * count + vertex] = move;
            self.normals[shape * count + vertex] = turn;
        };
        return self;
    }

    fn apply(self: *const Old, shapes: usize, weight: f32) void {
        const count = self.base.len;
        @memcpy(self.out, self.base);
        for (0..shapes) |shape| {
            for (self.out, self.positions[shape * count ..][0..count]) |*vertex, delta| {
                vertex.px += weight * delta[0];
                vertex.py += weight * delta[1];
                vertex.pz += weight * delta[2];
            }
            for (self.out, self.normals[shape * count ..][0..count]) |*vertex, delta| {
                vertex.nx += weight * delta[0];
                vertex.ny += weight * delta[1];
                vertex.nz += weight * delta[2];
            }
        }
        for (self.out) |*vertex| {
            const length = @sqrt(vertex.nx * vertex.nx + vertex.ny * vertex.ny + vertex.nz * vertex.nz);
            if (!(length > 1e-9)) continue;
            vertex.nx /= length;
            vertex.ny /= length;
            vertex.nz /= length;
        }
    }

    fn measure(self: *const Old, heads: usize, shapes: usize) !f64 {
        const device = try headless.sharedDevice();
        const bytes = std.mem.sliceAsBytes(self.out);
        var copies: [most_heads]wgpu.WGPUBuffer = undefined;
        for (copies[0..heads]) |*copy| copy.* = wgpu.wgpuDeviceCreateBuffer(device.device, &.{
            .nextInChain = null,
            .usage = wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst,
            .size = bytes.len,
        });
        defer for (copies[0..heads]) |copy| wgpu.wgpuBufferRelease(copy);
        var samples = Samples{};
        for (0..try rounds()) |moment| {
            var clock = bench.Stopwatch.start(std.testing.io);
            for (copies[0..heads], 0..) |copy, head| {
                self.apply(shapes, 0.01 * @as(f32, @floatFromInt(moment + head + 1)));
                wgpu.wgpuQueueWriteBuffer(device.queue, copy, 0, bytes.ptr, bytes.len);
            }
            samples.add(clock.lap());
            // What was written goes to the card before more is.
            submit.submitEncoder(device.queue, wgpu.wgpuDeviceCreateCommandEncoder(device.device, null), "bench");
            _ = wgpu.wgpuDevicePoll(device.device, @intFromBool(true), null);
        }
        return samples.middle();
    }
};

test "morph bench: ten heads with forty shapes each on their way cost the processor less than a millisecond a frame" {
    const device = try headless.sharedDevice();
    const bytes = try face_fixture.glb(allocator, .{ .shapes = shape_count, .detail = detail, .narrow = 0 });
    defer allocator.free(bytes);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    const old = try Old.init(arena_state.allocator(), &model.primitives[0]);

    if (measures) std.debug.print(
        \\
        \\morph bench: a head of {d} vertices, {d} shapes, {d} moves of a vertex; milliseconds of a frame, the middle of {d}{s}
        \\  heads shapes | a script sets them | the loop of 1.0 | processor's way | card's way: processor + card
        \\
    , .{ old.base.len, shape_count, @import("../assets/morph_lists.zig").movesOf(&model.primitives[0].morph.?), try rounds(), if (device.software) "; the card is a software one, and says nothing of a real card" else "" });

    var worst: f64 = 0;
    for ([_]usize{ 1, most_heads }) |heads| {
        var slow: Stage = undefined;
        try slow.init(bytes, heads, .processor);
        defer slow.deinit();
        var fast: Stage = undefined;
        try fast.init(bytes, heads, .card);
        defer fast.deinit();
        for ([_]usize{ 1, 4, 40, 130 }) |shapes| {
            const slow_still = try slow.measure(shapes, false);
            const slow_moving = try slow.measure(shapes, true);
            try std.testing.expectEqual(@as(usize, 0), slow.renderer.morphs.dispatched);
            const fast_still = try fast.measure(shapes, false);
            const fast_moving = try fast.measure(shapes, true);
            try std.testing.expectEqual(heads, fast.renderer.morphs.dispatched);
            const cost = fast_moving.frame - fast_still.frame;
            const set = try scripted(heads, shapes);
            const before = try old.measure(heads, shapes);
            if (heads == most_heads and shapes == 40) worst = set + cost;
            if (!measures) continue;
            std.debug.print("  {d: >5} {d: >6} | {d: >18.3} | {d: >15.2} | {d: >15.2} | {d: >21.3} + ", .{ heads, shapes, set, before, slow_moving.frame - slow_still.frame, cost });
            if (fast_moving.card) |card| std.debug.print("{d:.3}\n", .{card}) else std.debug.print("not told\n", .{});
        }
        if (measures) std.debug.print("  {d: >5} heads held still: {d:.3} ms a frame\n", .{ heads, (try fast.measure(40, false)).frame });
    }
    if (!measures) return;
    const verdict = bench.clockVerdict();
    if (verdict.trusted and !device.software) try std.testing.expect(worst < budget_ms) else std.debug.print("morph bench: the budget of {d} ms is not asserted ({s})\n", .{ budget_ms, if (device.software) "a software card" else verdict.reason });
}

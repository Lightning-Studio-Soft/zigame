//! Light that changes, changes evenly: the bounced light alone, on every surface a camera
//! sees, frame by frame between the light before and the light at rest. How far a square of
//! a wall has come, from 0 to 1, is nearly what the squares beside it have.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const gpu_types = @import("gpu_types.zig");
const headless = @import("headless.zig");
const light_probes = @import("light_probes.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const support = @import("trace_test_support.zig");
const trace_pass = @import("trace_pass.zig");
const world_renderer = @import("world_renderer.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const zm = @import("zmath");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const DugCave = @import("light_follow_tests.zig").Cave;
const Visit = @import("light_gate_tests.zig").Visit;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Quality = components.EnvironmentBouncedLight;

/// Pixels along a look, and along one of its squares.
const side = 128;
const square = 8;
const across = side / square;

const looking_source = light_probes.shader ++
    \\
    \\struct Looking { to_world: mat4x4<f32>, eye: vec3<f32>, side: u32 };
    \\@group(0) @binding(20) var<uniform> looking: Looking;
    \\@group(0) @binding(21) var<storage, read_write> looked: array<vec4<f32>>;
    \\@compute @workgroup_size(8, 8)
    \\fn cs_even(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    if (any(id.xy >= vec2<u32>(looking.side))) { return; }
    \\    let across = (vec2<f32>(id.xy) + 0.5) / f32(looking.side) * 2.0 - 1.0;
    \\    let near = looking.to_world * vec4<f32>(across.x, -across.y, 0.0, 1.0);
    \\    let far = looking.to_world * vec4<f32>(across.x, -across.y, 1.0, 1.0);
    \\    let start = looking.eye + near.xyz / near.w;
    \\    let along = normalize(far.xyz / far.w - near.xyz / near.w);
    \\    let hit = trace_seen(start, along, 1000.0);
    \\    var light = vec4<f32>(0.0, 0.0, 0.0, -1.0);
    \\    if (hit.instance != TRACE_NOTHING) {
    \\        let surface = trace_surface(hit, start, along);
    \\        let way = abs(surface.face);
    \\        let axis = select(select(2u, 1u, way.y > way.z), 0u, way.x > max(way.y, way.z)) * 2u + select(0u, 1u, dot(surface.face, vec3<f32>(1.0)) > 0.0);
    \\        let moves = (trace_world[hit.instance * TRACE_INSTANCE_WORDS + 3u].w & TRACE_MOVES) != 0u;
    \\        light = vec4<f32>(probe_around(surface, start - surface.position), select(f32(hit.instance * 8u + axis), -1.0, moves));
    \\    }
    \\    looked[id.y * looking.side + id.x] = light;
    \\}
;

/// What the probes of a window light, as they are after its last picture: of a white
/// surface at every pixel, and in the fourth lane which side of which thing it is.
/// `asks` says who: a ray that ends there believes nobody who isn't sure, for there is no
/// pixel beside it. A picture has them bit by bit.
fn look(live: *world_renderer.WorldRenderer, eye: [3]f32, target: [3]f32, asks: enum { ray, picture }) ![][4]f32 {
    const device = try headless.sharedDevice();
    const field = live.bounced.live orelse live.bounced.measured.?;
    const pipeline = &live.pipeline;
    const layout = trace_pass.bindGroupLayout(device.device, "even_look", &.{
        compute.uniformBufferEntry(0),
        compute.uniformBufferEntry(8),
        trace_pass.textureEntry(11, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
        trace_pass.samplerEntry(12),
        compute.uniformBufferEntry(20),
        compute.storageBufferEntry(21, false),
    });
    defer pipeline_share.releaseBindGroupLayout(layout);
    const scene = &field.collector.scene;
    const looker = trace_pass.pipeline(device.device, "even_look", looking_source, "cs_even", &.{ layout, scene.layout }, &.{
        .{ .name = "PROBE_PICTURE", .value = if (asks == .picture) 1 else 0 },
        .{ .name = "PROBE_APART", .value = if (asks == .picture and field.probes.shape.asks.apart) 1 else 0 },
    });
    defer pipeline_share.releaseComputePipeline(looker);
    const Looking = extern struct { to_world: [16]f32, eye: [3]f32, side: u32 };
    const looking = Looking{ .to_world = @bitCast(support.Stage.toWorld(eye, target, 1.4)), .eye = eye, .side = side };
    const looking_buffer = compute.createUniformBuffer(device.device, "even_look", std.mem.asBytes(&looking));
    defer trace_pass.dropBuffer(looking_buffer);
    const bytes = side * side * 16;
    const looked = compute.createStorageBuffer(device.device, "even_look", bytes);
    defer trace_pass.dropBuffer(looked);
    const group = trace_pass.bindGroup(device.device, "even_look", layout, &.{
        trace_pass.bufferEntry(0, pipeline.uniform_buffer, 0, @sizeOf(gpu_types.SceneUniforms)),
        trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(env_uniforms.EnvUniforms)),
        trace_pass.viewEntry(11, field.probes.view),
        trace_pass.samplerBinding(12, pipeline.env_sampler),
        trace_pass.bufferEntry(20, looking_buffer, 0, @sizeOf(Looking)),
        trace_pass.bufferEntry(21, looked, 0, bytes),
    });
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("even_look") });
    const pass = trace_pass.begin(encoder, "even_look");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, looker);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, try scene.bindGroup(), 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, side / 8, side / 8, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "even_look");
    return support.readBuffer(allocator, [4]f32, device, looked, side * side);
}

/// Where the room's camera stands, and a point it looks at.
const eye_of_room = [3]f32{ 6.55, 1.5, 5.15 };
const seen_in_room = [3]f32{ 5.8, 1.43, 4.49 };

/// What changes the light of the room at once.
const Event = enum {
    /// Its shutter flies open, or shut.
    opens,
    shuts,
    /// A lamp in the middle of it goes on, or off.
    lit,
    unlit,
    /// A flash that lasts for six pictures.
    flash,
    /// The sun is somewhere else, twenty degrees on.
    sun,
    /// The shutter goes up in a quarter of a second, or in a whole one.
    swings,
    creeps,
    /// The shutter flies open while a candle flickers beside the camera.
    candle,
    /// And while a torch does in its middle, which is most of its light before.
    torch,
    /// And while a platform goes to and fro above the roof, and stops at both ends.
    lift,
    /// The platform stands in the room, with the shutter open, and goes up.
    rides,
    /// It flies open while somebody walks in.
    walks,
    /// A hole is dug into a cave, up to the sky, or filled again.
    dug,
    filled,

    const flash_length = 6;
};

/// The light of the squares of a look, and whose side each is: below 0 where it is not
/// one side of one thing that stands still.
const Squares = struct {
    light: [across * across][3]f32,
    whose: [across * across]f32,

    fn of(pixels: []const [4]f32) Squares {
        var squares: Squares = undefined;
        for (0..across) |row| for (0..across) |column| {
            var sum = [3]f32{ 0, 0, 0 };
            const whose = pixels[(row * side + column) * square][3];
            var one = whose >= 0;
            for (0..square) |down| for (pixels[(row * square + down) * side + column * square ..][0..square]) |pixel| {
                one = one and pixel[3] == whose;
                for (&sum, pixel[0..3]) |*lane, value| lane.* += value / (square * square);
            };
            squares.light[row * across + column] = sum;
            squares.whose[row * across + column] = if (one) whose else -1;
        };
        return squares;
    }
};

fn dot(one: [3]f32, other: [3]f32) f32 {
    return one[0] * other[0] + one[1] * other[1] + one[2] * other[2];
}

/// What makes the brighter of two lights a medium grey, over the squares both have.
fn brightness(before: *const Squares, goal: *const Squares) f32 {
    var mean = [2]f32{ 0, 0 };
    var count: f32 = 0;
    for (before.light, goal.light, before.whose, goal.whose) |old, new, whose, later| {
        if (whose < 0 or later != whose) continue;
        count += 1;
        mean[0] += dot(old, luminance);
        mean[1] += dot(new, luminance);
    }
    return 0.3 * count / @max(mean[0], mean[1], 1.0e-6);
}

const luminance = [3]f32{ 0.2126, 0.7152, 0.0722 };

/// How even the way from one light to another is at one moment of it.
const Evenness = struct {
    /// How far the light has come on average, from 0 to 1.
    come: f32,
    /// How far apart squares side by side are in that: 95 of 100 at most, and the worst.
    beside: f32,
    beside_most: f32,
    /// From the tenth to the ninetieth of 100 squares of one side of a thing, for the
    /// side where that is most.
    wall: f32,
    /// How far a square is from its place on an even way against the square beside it, in
    /// steps of a picture's 255: 95 of 100, and the worst.
    steps: f32,
    steps_most: f32,

    /// The light as a picture has it whose brighter state is a medium grey.
    fn step(light: [3]f32, bright: f32) f32 {
        return 255 * std.math.pow(f32, std.math.clamp(dot(light, luminance) * bright, 0, 1), 1.0 / 2.2);
    }

    fn of(light: *const [across * across][3]f32, before: *const Squares, goal: *const Squares) Evenness {
        var progress: [across * across]f32 = @splat(std.math.nan(f32));
        var off: [across * across]f32 = @splat(std.math.nan(f32));
        var most: f32 = 0;
        for (before.light, goal.light, before.whose, goal.whose) |old, new, whose, later| {
            if (whose < 0 or later != whose) continue;
            const way = [3]f32{ new[0] - old[0], new[1] - old[1], new[2] - old[2] };
            most = @max(most, dot(way, way));
        }
        var come: f32 = 0;
        for (before.light, goal.light, before.whose, goal.whose, light, 0..) |old, new, whose, later, now, place| {
            if (whose < 0 or later != whose) continue;
            const way = [3]f32{ new[0] - old[0], new[1] - old[1], new[2] - old[2] };
            // Where nearly nothing changes, nothing can be uneven.
            if (dot(way, way) < 0.02 * most) continue;
            progress[place] = dot(.{ now[0] - old[0], now[1] - old[1], now[2] - old[2] }, way) / dot(way, way);
        }
        const bright = brightness(before, goal);
        var known: usize = 0;
        for (progress) |value| if (value == value) {
            come += value;
            known += 1;
        };
        come /= @floatFromInt(@max(known, 1));
        var wall: f32 = 0;
        for (before.whose, 0..) |whose, first| {
            if (progress[first] != progress[first] or std.mem.indexOfScalar(f32, before.whose[0..first], whose) != null) continue;
            var values: [across * across]f32 = undefined;
            var length: usize = 0;
            for (before.whose, progress) |other, value| if (other == whose and value == value) {
                values[length] = value;
                length += 1;
            };
            if (length < 8) continue;
            std.mem.sort(f32, values[0..length], {}, std.sort.asc(f32));
            wall = @max(wall, values[length * 9 / 10] - values[length / 10]);
            var sum: f32 = 0;
            for (values[0..length]) |value| sum += value;
            const even = sum / @as(f32, @floatFromInt(length));
            for (before.whose, 0..) |other, place| if (other == whose and progress[place] == progress[place]) {
                const old = before.light[place];
                const new = goal.light[place];
                var smooth: [3]f32 = undefined;
                for (&smooth, old, new) |*lane, one, two| lane.* = one + (two - one) * even;
                off[place] = step(light[place], bright) - step(smooth, bright);
            };
        }
        var apart: [2 * across * across]f32 = undefined;
        var apart_steps: [2 * across * across]f32 = undefined;
        var pairs: usize = 0;
        var pairs_steps: usize = 0;
        for (0..across) |row| for (0..across) |column| for ([2][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |way| {
            if (row + way[0] >= across or column + way[1] >= across) continue;
            const here = row * across + column;
            const there = (row + way[0]) * across + column + way[1];
            if (before.whose[here] != before.whose[there]) continue;
            const between = @abs(progress[here] - progress[there]);
            if (between == between) {
                apart[pairs] = between;
                pairs += 1;
            }
            const between_steps = @abs(off[here] - off[there]);
            if (between_steps == between_steps) {
                apart_steps[pairs_steps] = between_steps;
                pairs_steps += 1;
            }
        };
        if (pairs == 0 or pairs_steps == 0) return .{ .come = come, .beside = 9, .beside_most = 9, .wall = 9, .steps = 99, .steps_most = 99 };
        std.mem.sort(f32, apart[0..pairs], {}, std.sort.asc(f32));
        std.mem.sort(f32, apart_steps[0..pairs_steps], {}, std.sort.asc(f32));
        return .{
            .come = come,
            .beside = apart[pairs * 95 / 100],
            .beside_most = apart[pairs - 1],
            .wall = wall,
            .steps = apart_steps[pairs_steps * 95 / 100],
            .steps_most = apart_steps[pairs_steps - 1],
        };
    }
};

/// Pictures of `width` x `height` in rows of `columns`, as one.
fn sheet(name: []const u8, width: usize, height: usize, columns: usize, pictures: []const []const u8) !void {
    const rows = pictures.len / columns;
    const whole = try allocator.alloc(u8, width * columns * height * rows * 4);
    defer allocator.free(whole);
    for (pictures[0 .. rows * columns], 0..) |picture, place| for (0..height) |row| {
        const start = ((place / columns * height + row) * columns + place % columns) * width * 4;
        @memcpy(whole[start..][0 .. width * 4], picture[row * width * 4 ..][0 .. width * 4]);
    };
    try lab.showPictures(name, @intCast(width * columns), @intCast(height * rows), &.{whole});
}

/// Looks after a change: a second of a game.
const watched = 120;

/// The room of `tests/light/`, with a shutter before its window and a lamp in its middle.
const Room = struct {
    visit: Visit,
    shutter: Entity,
    lamp: Entity,
    sun: Entity,
    noon: Transform,
    candle: Entity,
    platform: Entity,
    camera: Entity,
    stands: zm.Vec,
    ticks: u32 = 0,

    const width = 320;
    const height = 176;

    fn open(quality: Quality) !Room {
        var visit = try Visit.open("room", "scenes/main.json");
        errdefer visit.close();
        visit.setQuality(quality);
        const world = &visit.session.world;
        const sun = for (world.entitiesWith(components.LightComponent)) |entity| {
            if (world.getComponent(entity, components.LightComponent).?.kind == .directional) break entity;
        } else return error.NoSun;
        const shutter = try world.createEntity();
        try world.setComponent(shutter, Transform, .{ .position = .{ -0.4, 1.5, 2.7, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 0.1, 2.4, 3.4, 0 } });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try world.setComponent(shutter, components.MeshRenderer, mesh);
        const lamp = try world.createEntity();
        try world.setComponent(lamp, Transform, .{ .position = .{ 3, 1.4, 2.4, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 1, 1, 1, 0 } });
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.7, 0.4, 1 }, .intensity = 0, .range = 10 });
        const candle = try world.createEntity();
        try world.setComponent(candle, Transform, .{ .position = .{ 5.6, 1.2, 4.2, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 1, 1, 1, 0 } });
        try world.setComponent(candle, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.7, 0.4, 1 }, .intensity = 0, .range = 8 });
        const platform = try world.createEntity();
        try world.setComponent(platform, Transform, .{ .position = .{ 3, 4.2, 1.5, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 2, 0.2, 2, 0 } });
        try world.setComponent(platform, components.MeshRenderer, mesh);
        const camera = world.entitiesWith(components.CameraComponent)[0];
        return .{
            .visit = visit,
            .shutter = shutter,
            .lamp = lamp,
            .sun = sun,
            .noon = world.getComponent(sun, Transform).?.*,
            .candle = candle,
            .platform = platform,
            .camera = camera,
            .stands = world.getComponent(camera, Transform).?.position,
        };
    }

    fn close(self: *Room) void {
        self.visit.close();
    }

    fn shown(self: *Room) ![]u8 {
        return self.visit.shown();
    }

    /// The room before `event`, `at` null, or `at` pictures after it.
    fn set(self: *Room, event: Event, at: ?usize) !void {
        const world = &self.visit.session.world;
        const after = at != null;
        const wide = switch (event) {
            .opens, .swings, .creeps, .candle, .torch, .lift, .walks => after,
            .shuts => !after,
            .sun, .rides => true,
            .lit, .unlit, .flash, .dug, .filled => false,
        };
        const takes: f32 = switch (event) {
            .swings => 15,
            .creeps => 60,
            else => 1,
        };
        const height_now: f32 = if (after and wide) 1.5 + 2.4 * @min(@as(f32, @floatFromInt(at.? + 1)) / takes, 1) else if (wide) 3.9 else 1.5;
        world.getComponentMut(self.shutter, Transform).?.position[1] = height_now;
        self.ticks += 1;
        world.getComponentMut(self.candle, components.LightComponent).?.intensity = if (event == .candle) 0.02 + 0.015 * @sin(@as(f32, @floatFromInt(self.ticks)) * 1.7) else 0;
        const platform = world.getComponentMut(self.platform, Transform).?;
        if (event == .lift) {
            // Two thirds of a second on its way, and one third at an end.
            const way = @min(@as(f32, @floatFromInt(self.ticks % 60)) / 40, 1);
            platform.position[2] = 1.5 + 2 * if (self.ticks / 60 % 2 == 0) way else 1 - way;
        }
        if (event == .rides) platform.position = .{ 3.2, 0.5 + 1.2 * if (at) |now| @min(@as(f32, @floatFromInt(now + 1)) / 40, 1) else 0, 3, 1 };
        const camera = world.getComponentMut(self.camera, Transform).?;
        camera.position = self.stands;
        if (event == .walks) {
            const way: f32 = if (at) |now| @max(1 - @as(f32, @floatFromInt(now)) / 30, 0) else 1;
            camera.position[0] += 1.2 * way;
            camera.position[2] += 1.05 * way;
        }
        world.getComponentMut(self.lamp, components.LightComponent).?.intensity = switch (event) {
            .lit => if (after) 12 else 0,
            .unlit => if (after) 0 else 12,
            .flash => if (after and at.? < Event.flash_length) 40 else 0,
            .opens, .shuts, .sun, .swings, .creeps, .candle, .lift, .rides, .walks, .dug, .filled => 0,
            .torch => flame: {
                const turn = @as(f32, @floatFromInt(self.ticks % 64)) / 64 * std.math.tau;
                break :flame 2 + 0.75 * @sin(turn * 5) + 0.5 * @sin(turn * 13 + 1);
            },
        };
        const aimed = world.getComponentMut(self.sun, Transform).?;
        aimed.* = self.noon;
        if (event == .sun and after) aimed.rotation = zm.qmul(self.noon.rotation, Transform.ident.withRotation(math.vec3_up, 0.35).rotation);
    }

    fn renderer(self: *Room) *world_renderer.WorldRenderer {
        return &self.visit.renderer.world;
    }

    fn frame(self: *Room) !void {
        const device = try headless.sharedDevice();
        _ = try self.visit.frame(width, height);
        _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    }

    /// Goes on until the probes trace nothing any more.
    fn rest(self: *Room) !void {
        for (0..3) |_| try self.frame();
        for (0..3000) |_| {
            if (self.renderer().bounced.measured.?.probes.atRest()) return;
            try self.frame();
        }
        return error.NeverAtRest;
    }

    fn light(self: *Room) ![][4]f32 {
        return look(self.renderer(), eye_of_room, seen_in_room, .ray);
    }

    fn squares(self: *Room) !Squares {
        const pixels = try self.light();
        defer allocator.free(pixels);
        return .of(pixels);
    }
};

/// A cave, and a small lamp in it: as dark as it is without one, every surface would have
/// come all the way at once.
const Cave = struct {
    cave: DugCave,
    holed: bool = false,

    const width = 192;
    const height = 128;

    fn open(quality: Quality) !Cave {
        const cave = try DugCave.init(quality);
        errdefer cave.deinit();
        _ = try cave.live.lampAt(.{ 5.2, 2.6, 0.6 }, .{ 1, 0.6, 0.3 }, 0.4);
        return .{ .cave = cave };
    }

    fn close(self: *Cave) void {
        self.cave.deinit();
    }

    fn set(self: *Cave, event: Event, at: ?usize) !void {
        const holed = (event == .dug) == (at != null);
        if (holed == self.holed) return;
        self.holed = holed;
        try if (holed) self.cave.open() else self.cave.shut();
    }

    fn renderer(self: *Cave) *world_renderer.WorldRenderer {
        return &self.cave.live.renderer;
    }

    fn frame(self: *Cave) !void {
        try self.cave.live.frames(1);
    }

    fn rest(self: *Cave) !void {
        try self.cave.live.rest();
    }

    fn shown(self: *Cave) ![]u8 {
        return self.cave.live.shown();
    }

    fn light(self: *Cave) ![][4]f32 {
        const pixels = try look(self.renderer(), .{ 5.4, 1.7, 4.4 }, .{ 0.8, 1.0, 0.6 }, .ray);
        // Digging makes the ground's pieces anew: only which way a wall looks stays.
        for (pixels) |*pixel| if (pixel[3] >= 0) {
            pixel[3] = @mod(pixel[3], 8);
        };
        return pixels;
    }

    fn squares(self: *Cave) !Squares {
        const pixels = try self.light();
        defer allocator.free(pixels);
        return .of(pixels);
    }
};

/// A look as a picture of 255 steps, as bright as `Evenness.step` has it.
fn shownLook(pixels: []const [4]f32, bright: f32) ![]u8 {
    const picture = try allocator.alloc(u8, pixels.len * 4);
    for (pixels, 0..) |pixel, place| {
        for (pixel[0..3], picture[place * 4 ..][0..3]) |value, *lane| lane.* = @intFromFloat(255 * std.math.pow(f32, std.math.clamp(value * bright, 0, 1), 1.0 / 2.2));
        picture[place * 4 + 3] = 255;
    }
    return picture;
}

/// What a change looks like on its way: the worst of each over all its pictures.
const Seen = struct {
    /// Pictures until nine tenths of the light are there.
    arrives: f32 = 0,
    /// How much of it is there at most: for a flash.
    shown: f32 = 0,
    beside: f32 = 0,
    wall: f32 = 0,
    steps: f32 = 0,
    steps_most: f32 = 0,
};

/// And what it may look like.
const Limits = struct {
    arrives: f32 = watched,
    shown: f32 = 2,
    beside: f32,
    wall: f32,
    steps: f32,
    /// Null for light that goes: `fallStep` of the pictures it took, so no square is as much as
    /// a picture ahead of the one beside it, or behind.
    steps_most: ?f32,
    /// The rounds the probes' rays go on from as it changes. By which of them meet the new light first, one
    /// square of thousands is 10 to 22 steps ahead: the mean of several says more than any of them, and the
    /// worst of eight are among them.
    turned: []const u16 = &.{0},
};

/// With `lab.wants("eight")`, by hand: eight of them for every change, to find the worst.
const eight = [_]u16{ 0, 331, 662, 993, 1324, 1655, 1986, 2317 };

/// What an even fall to a tenth within `pictures` changes in the first of them, where it
/// changes most, in steps of a picture's 255 whose brighter state is a medium grey.
fn fallStep(pictures: f32) f32 {
    const left = std.math.pow(f32, 0.1, 1 / @max(pictures, 1));
    return Evenness.step(@splat(1), 0.3) - Evenness.step(@splat(left), 0.3);
}

/// Whether the pictures of a change stay within `limits`, all of them.
fn watch(comptime Place: type, event: Event, quality: Quality, limits: Limits) !bool {
    const turned = if (lab.wants("eight")) &eight else limits.turned;
    var mean: Seen = .{};
    for (turned) |rounds| {
        const seen = try watchFrom(Place, event, quality, rounds);
        inline for (@typeInfo(Seen).@"struct".field_names) |name| @field(mean, name) += @field(seen, name) / @as(f32, @floatFromInt(turned.len));
    }
    if (mean.arrives <= limits.arrives and mean.shown <= limits.shown and mean.beside < limits.beside and mean.wall < limits.wall and mean.steps < limits.steps and mean.steps_most < limits.steps_most orelse fallStep(mean.arrives)) return true;
    std.debug.print("{s} at {s}: 0.9 at {d:.1}, {d:.3} at most; beside {d:.3}, a wall {d:.3}, steps {d:.2} {d:.2}\n", .{ @tagName(event), @tagName(quality), mean.arrives, mean.shown, mean.beside, mean.wall, mean.steps, mean.steps_most });
    return false;
}

fn watchFrom(comptime Place: type, event: Event, quality: Quality, turned: u16) !Seen {
    var place = try Place.open(quality);
    defer place.close();
    // Everything it needs is made before anything is measured.
    if (event == .flash) {
        try place.set(.lit, 0);
        try place.rest();
    }
    try place.set(event, null);
    try place.rest();
    const light = &place.renderer().bounced;
    for ((light.measured orelse light.live.?).probes.pairs) |*pair| pair.turn +%= turned;
    // What goes on all the time has done so for a while.
    const usual: usize = switch (event) {
        .candle, .torch => 64,
        .lift => 299,
        else => 0,
    };
    for (0..usual) |_| {
        try place.set(event, null);
        try place.frame();
    }
    const before = try place.squares();
    // What a flash comes nearer to is the light as it would be with it.
    var goal: Squares = undefined;
    if (Place == Room and event == .flash) {
        place.visit.session.world.getComponentMut(place.lamp, components.LightComponent).?.intensity = 40;
        try place.rest();
        goal = try place.squares();
        try place.set(event, null);
        try place.rest();
    }
    var looks: std.ArrayList([][4]f32) = .empty;
    defer {
        for (looks.items) |pixels| allocator.free(pixels);
        looks.deinit(allocator);
    }
    var pictures: std.ArrayList([]const u8) = .empty;
    defer {
        for (pictures.items) |picture| allocator.free(picture);
        pictures.deinit(allocator);
    }
    const shows = lab.wants("even");
    for (0..watched) |at| {
        try place.set(event, at);
        try place.frame();
        {
            const pixels = try place.light();
            errdefer allocator.free(pixels);
            try looks.append(allocator, pixels);
        }
        if (!shows or (at >= 30 and at % 10 != 9)) continue;
        const picture = try place.shown();
        errdefer allocator.free(picture);
        try pictures.append(allocator, picture);
    }
    if (event != .flash) {
        if (Place == Room and event == .torch) {
            // As bright as it was before.
            place.ticks = 63;
            try place.set(event, watched);
        }
        try place.rest();
        goal = try place.squares();
    }

    var worst = Evenness{ .come = 0, .beside = 0, .beside_most = 0, .wall = 0, .steps = 0, .steps_most = 0 };
    var arrives: usize = watched;
    var strongest: f32 = 0;
    for (looks.items, 0..) |pixels, at| {
        const now = Squares.of(pixels);
        const even = Evenness.of(&now.light, &before, &goal);
        inline for (.{ "beside", "beside_most", "wall", "steps", "steps_most" }) |name| @field(worst, name) = @max(@field(worst, name), @field(even, name));
        if (even.come >= 0.9) arrives = @min(arrives, at);
        strongest = @max(strongest, even.come);
        if (shows) lab.say("  {d:2}: come {d:.3}, beside {d:.3} {d:.3}, wall {d:.3}, steps {d:.2} {d:.2}\n", .{ at, even.come, even.beside, even.beside_most, even.wall, even.steps, even.steps_most });
    }
    lab.say("even {s} {s} from {d}: 0.9 at {d}, most {d:.3}; beside {d:.3} {d:.3}, wall {d:.3}, steps {d:.2} {d:.2}\n", .{ @tagName(event), @tagName(quality), turned, arrives, strongest, worst.beside, worst.beside_most, worst.wall, worst.steps, worst.steps_most });
    if (shows) {
        var name: [96]u8 = undefined;
        try sheet(try std.fmt.bufPrint(&name, "even {s} {s} game", .{ @tagName(event), @tagName(quality) }), Place.width, Place.height, 5, pictures.items);
        const bright = brightness(&before, &goal);
        var seen: [30][]const u8 = undefined;
        var length: usize = 0;
        defer for (seen[0..length]) |picture| allocator.free(picture);
        while (length < seen.len) : (length += 1) seen[length] = try shownLook(looks.items[length], bright);
        try sheet(try std.fmt.bufPrint(&name, "even {s} {s} light", .{ @tagName(event), @tagName(quality) }), side, side, 10, &seen);
    }
    return .{ .arrives = @floatFromInt(arrives), .shown = strongest, .beside = worst.beside, .wall = worst.wall, .steps = worst.steps, .steps_most = worst.steps_most };
}

/// A lift that starts in a lit room makes its light wait, and leaves it there: no wall gets
/// less than it has before or after.
fn ride(quality: Quality) !void {
    var room = try Room.open(quality);
    defer room.close();
    try room.set(.rides, null);
    try room.rest();
    const before = try room.squares();
    var looks: [64]Squares = undefined;
    for (&looks, 0..) |*look_now, at| {
        // Before it starts, and so many pictures after.
        if (lab.wants("even") and std.mem.indexOfScalar(usize, &.{ 0, 5, 10, 18, 26 }, at) != null) {
            const picture = try room.shown();
            defer allocator.free(picture);
            var name: [96]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "even rides {s} {d}", .{ @tagName(quality), at }), Room.width, Room.height, &.{picture});
        }
        try room.set(.rides, at);
        try room.frame();
        look_now.* = try room.squares();
    }
    try room.rest();
    const goal = try room.squares();
    var least: f32 = 2;
    for (&looks) |*now| {
        var sums = [2]f32{ 0, 0 };
        for (now.light, before.light, goal.light, now.whose, before.whose, goal.whose) |light, old, new, whose, was, later| {
            if (whose < 0 or whose != was or whose != later) continue;
            sums[0] += dot(light, luminance);
            sums[1] += @min(dot(old, luminance), dot(new, luminance));
        }
        least = @min(least, sums[0] / sums[1]);
    }
    lab.say("even rides {s}: the room keeps {d:.3} of its light\n", .{ @tagName(quality), least });
    try testing.expect(least > 0.95);
}

test "light_even: a lift that starts in a lit room leaves its light there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (qualities(.medium)) |quality| try ride(quality);
}

/// Somebody who walks past a narrow slot between two crates and stops.
const Passing = struct {
    room: Room,
    walker: Entity,
    slot: f32,
    /// Where they set off.
    starts: f32,

    /// Where the slot is, and where they stop.
    const Case = enum {
        /// Halfway between the probes, so that none of them stands in it. They stop far from it.
        between,
        /// A probe stands right in it.
        over_probe,
        /// They stop beside it as well, at `medium` and `high` right on two others, and later go on.
        beside,
        /// The same, but they move to and fro a little while they stand, as a figure does that breathes.
        sways,

        /// So many steps there are to their way.
        fn steps(case: Case) usize {
            return if (case == .beside or case == .sways) stops + goes_on else stops;
        }

        /// How many of them they have made in picture `at`.
        fn made(case: Case, at: usize) usize {
            return if (at <= stops + rests) @min(at, stops) else @min(at - rests, case.steps());
        }
    };
    /// At 1.2 m a second from one end of the room to the other, in so many pictures.
    const stops = 240;
    /// So many they stand.
    const rests = 180;
    /// And for so many they walk on.
    const goes_on = 60;
    /// Pictures from one that is path traced to the next.
    const stride = 4;
    const Light = [across * across]f32;

    fn open(quality: Quality, case: Case) !Passing {
        var room = try Room.open(quality);
        errdefer room.close();
        const world = &room.visit.session.world;
        const probe_step: f32 = switch (quality) {
            .low => 1,
            .medium => 0.75,
            else => 0.5,
        };
        const slot = (@floor(3 / probe_step) + @as(f32, if (case == .between) 0.5 else 0) + light_probes.shift[0]) * probe_step;
        const starts: f32 = if (case == .beside or case == .sways) slot + 0.2 - 0.02 * stops else 0.8;
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        for ([_]f32{ -0.57, 0.57 }) |aside| {
            const crate = try world.createEntity();
            try world.setComponent(crate, Transform, .{ .position = .{ slot + aside, 0.6, 5.1, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 0.9, 1.2, 1, 0 } });
            try world.setComponent(crate, components.MeshRenderer, mesh);
        }
        const walker = try world.createEntity();
        try world.setComponent(walker, Transform, .{ .position = .{ starts, 0.85, 4.1, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 0.45, 1.7, 0.35, 0 } });
        try world.setComponent(walker, components.MeshRenderer, mesh);
        try room.set(.opens, 0);
        return .{ .room = room, .walker = walker, .slot = slot, .starts = starts };
    }

    fn walk(self: *Passing, steps: usize) void {
        self.room.visit.session.world.getComponentMut(self.walker, Transform).?.position[0] = self.starts + 0.02 * @as(f32, @floatFromInt(steps));
    }

    fn eye(self: *const Passing) [3]f32 {
        return .{ self.slot, 0.9, 4.45 };
    }

    fn target(self: *const Passing) [3]f32 {
        return .{ self.slot, 0.55, 5.5 };
    }

    /// The light the slot's squares have at every fourth step, path traced. Freed by the caller.
    fn trueLight(quality: Quality, case: Case) ![]Light {
        var passing = try Passing.open(quality, case);
        defer passing.room.close();
        const world = &passing.room.visit.session.world;
        for (world.entitiesWith(components.PostProcess)) |entity| world.getComponentMut(entity, components.PostProcess).?.* = .{};
        const device = try headless.sharedDevice();
        const renderer = passing.room.renderer();
        const from = passing.eye();
        const to = passing.target();
        var view = world_renderer.EntityCamera.lookingAt(.{ from[0], from[1], from[2], 1 }, .{ to[0], to[1], to[2], 1 });
        view.fov_y = 1.4;
        const known = try allocator.alloc(Light, case.steps() / stride + 1);
        errdefer allocator.free(known);
        for (known, 0..) |*light, turn| {
            passing.walk(turn * stride);
            renderer.path_traced = .{ .samples = 256, .jitter = false };
            defer renderer.path_traced = null;
            const picture = try headless.renderToPixels(allocator, renderer, device.instance, world, view.camera(), side, side, 0, null);
            defer allocator.free(picture);
            for (light, 0..) |*sum, place| {
                sum.* = 0;
                for (0..square) |down| for (0..square) |beside| {
                    const pixel = picture[((place / across * square + down) * side + place % across * square + beside) * 4 ..][0..3];
                    var colour: [3]f32 = undefined;
                    for (&colour, pixel) |*lane, value| lane.* = lightShown(std.math.pow(f32, @as(f32, @floatFromInt(value)) / 255, 2.2));
                    sum.* += dot(colour, luminance) / (square * square);
                };
            }
        }
        return known;
    }

    /// The light that tone mapping (`tonemap.wgsl`) makes `shown` of.
    fn lightShown(shown: f32) f32 {
        const squared = 2.51 - 2.43 * shown;
        const linear = 0.03 - 0.59 * shown;
        return (@sqrt(linear * linear + 4 * squared * 0.14 * shown) - linear) / (2 * squared);
    }
};

/// How much a square of the slot's walls changes from one picture to the next, in steps of a
/// picture's 255: while they walk, that and how far it is over what the light there really
/// does in a path traced picture; and once they stand, at most and what 95 of 100 stay under.
const Passed = struct { walks: f32 = 0, over: f32 = 0, stands: f32 = 0, most: f32 = 0 };

fn passBy(quality: Quality, case: Passing.Case, right: []const Passing.Light, turned: u16) !Passed {
    var passing = try Passing.open(quality, case);
    const room = &passing.room;
    defer room.close();
    room.renderer().bounced.turned = turned;
    try room.rest();
    const whole = try room.squares();
    const bright = brightness(&whole, &whole);
    const shows = lab.wants("even");
    var last: Squares = undefined;
    var passed = Passed{};
    for (0..Passing.stops + Passing.rests + (case.steps() - Passing.stops) + 61) |at| {
        const step = case.made(at);
        const walks = at == 0 or step != case.made(at - 1);
        if (at > 0) {
            passing.walk(step);
            if (case == .sways and at > Passing.stops and at <= Passing.stops + Passing.rests)
                room.visit.session.world.getComponentMut(passing.walker, Transform).?.position[0] += 0.004 * @sin(0.05 * @as(f32, @floatFromInt(at - Passing.stops)));
            try room.frame();
        }
        const pixels = try look(room.renderer(), passing.eye(), passing.target(), .picture);
        defer allocator.free(pixels);
        const now = Squares.of(pixels);
        if (at == 0) last = now;
        const before = right[(@max(step, 1) - 1) / Passing.stride];
        const after = right[(@max(step, 1) - 1) / Passing.stride + 1];
        var changes: Passing.Light = undefined;
        var count: usize = 0;
        var worst = [3]f32{ 0, 0, 0 };
        for (now.light, last.light, now.whose, last.whose, before, after) |light, old, whose, was, true_old, true_new| {
            if (whose < 0 or whose != was) continue;
            const stood = Evenness.step(old, bright);
            const change = @abs(Evenness.step(light, bright) - stood);
            changes[count] = change;
            count += 1;
            if (!walks) continue;
            const goes = stood * @abs(std.math.pow(f32, @max(true_new, 1.0e-6) / @max(true_old, 1.0e-6), 1.0 / (2.2 * Passing.stride)) - 1);
            if (change - goes > worst[0]) worst = .{ change - goes, change, goes };
        }
        last = now;
        std.mem.sort(f32, changes[0..count], {}, std.sort.asc(f32));
        const change = changes[count - 1];
        if (shows and change > 3) lab.say("  passes {t} {s} {d}: {d:.2} at most; worst {d:.2} where {d:.2} is right\n", .{ case, @tagName(quality), at, change, worst[1], worst[2] });
        if (walks) {
            passed.walks = @max(passed.walks, change);
            passed.over = @max(passed.over, worst[0]);
        } else {
            passed.stands = @max(passed.stands, change);
            passed.most = @max(passed.most, changes[count * 95 / 100]);
        }
    }
    lab.say("even passes {t}, slot {t}, from {d}: walks {d:.2}, {d:.2} over the true light; stands {d:.2}, 95 of 100 by {d:.2}\n", .{ quality, case, turned, passed.walks, passed.over, passed.stands, passed.most });
    return passed;
}

test "light_even: somebody who walks past a slot between two crates makes no jump in its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Right in front of it they take a third of its light, in a fraction of a second. Once
    // they stand it only settles, wherever a probe is. At `low` most squares changed too much, not one of them.
    const turns = [_]u16{ 0, 83, 166, 249, 332 };
    // Which ray decides about a crate's rim is luck of the first ones too. From these the light jumped most, walking and
    // standing: from the first on a GeForce, from the others on a Radeon.
    const worst = [_]u16{ 83, 415, 581 };
    var even = true;
    for ([_]Quality{ .medium, .low, .high }) |quality| for (std.enums.values(Passing.Case)) |case| {
        if (quality == .high and case != .beside and case != .sways and !lab.wants("even")) continue;
        const right = try Passing.trueLight(quality, case);
        defer allocator.free(right);
        // Where they stop beside it at `low`, how much still settles is luck of where the first rays went.
        const several: []const u16 = if (quality == .medium and case == .between) &worst else turns[0..if (quality == .low and (case == .beside or case == .sways)) turns.len else 1];
        var most: f32 = 0;
        for (several) |turned| {
            const passed = try passBy(quality, case, right, turned);
            most += passed.most / @as(f32, @floatFromInt(several.len));
            // On a Mac (M5) one square at a crate's upper rim steps once by 11.00 as they stand, and by 8.65 too much as they walk; a Radeon has 5.21.
            const limit: f32 = if (builtin.os.tag == .macos and quality == .medium and case == .between) 12 else 6;
            if (passed.over < limit and passed.stands < limit and passed.most < 3) continue;
            std.debug.print("{t}, slot {t}, from {d}: walks {d:.2} over the true light, stands {d:.2}, 95 of 100 by {d:.2}\n", .{ quality, case, turned, passed.over, passed.stands, passed.most });
            even = false;
        }
        if (most < @as(f32, if (quality == .low) 2 else 3)) continue;
        std.debug.print("{t}, slot {t}: 95 of 100 by {d:.2} on average\n", .{ quality, case, most });
        even = false;
    };
    try testing.expect(even);
}

/// The three of them, or where that says as much, one.
fn qualities(one: ?Quality) []const Quality {
    return if (one == null or lab.wants("even")) &.{ .medium, .low, .high } else switch (one.?) {
        inline else => |only| &.{only},
    };
}

test "light_even: the light of a shutter that flies open or shut comes and goes evenly" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var even = true;
    for (qualities(null)) |quality| even = try watch(Room, .opens, quality, .{ .arrives = 26, .beside = 0.15, .wall = 0.4, .steps = 11, .steps_most = 20, .turned = if (quality == .high) &.{ 0, 331, 1324 } else &.{0} }) and even;
    for (qualities(.medium)) |quality| even = try watch(Room, .shuts, quality, .{ .arrives = 26, .beside = 0.05, .wall = 0.1, .steps = 3, .steps_most = null }) and even;
    try testing.expect(even);
}

test "light_even: the light of a lamp comes and goes evenly, and a flash leaves none" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var even = true;
    for (qualities(.medium)) |quality| {
        even = try watch(Room, .lit, quality, .{ .arrives = 24, .beside = 0.06, .wall = 0.15, .steps = 4, .steps_most = 7 }) and even;
        even = try watch(Room, .unlit, quality, .{ .arrives = 24, .beside = 0.05, .wall = 0.1, .steps = 3, .steps_most = 7 }) and even;
        even = try watch(Room, .flash, quality, .{ .shown = 0.1, .beside = 0.05, .wall = 0.1, .steps = 4, .steps_most = 7 }) and even;
    }
    try testing.expect(even);
}

test "light_even: the light of a sun that jumps comes evenly" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var even = true;
    for (qualities(.medium)) |quality| even = try watch(Room, .sun, quality, .{ .arrives = 50, .beside = 0.4, .wall = 1, .steps = 8.5, .steps_most = 20, .turned = &.{ 0, 1655 } }) and even;
    try testing.expect(even);
}

test "light_even: the light of a hole dug into a cave comes evenly, and goes once it is filled" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var even = true;
    for (qualities(.medium)) |quality| even = try watch(Cave, .dug, quality, .{ .arrives = 35, .beside = 0.15, .wall = 0.4, .steps = 8, .steps_most = 16 }) and even;
    for (qualities(.medium)) |quality| even = try watch(Cave, .filled, quality, .{ .arrives = 30, .beside = 0.15, .wall = 0.4, .steps = 6, .steps_most = 11 }) and even;
    try testing.expect(even);
}

test "light_even: so does the light of a door that swings, or that opens beside a flame, a lift or somebody who walks in" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var even = true;
    // The light waits for something large that still moves, but not for ever (`LightProbes.followSwing`). Each of the next two finds one half of that, by the mean of three starts.
    // `swings` at `medium`: without the wait one square goes 19 to 24 of 255 ahead of the one beside it, with it 9 (7 to 13 by the start).
    // `creeps`, longer than the light may wait: if that had no end, its light would be there after 80 pictures, and it is after 74 (72 to 75 by the start).
    // All this is the light the probes have, looked up a square at a time, not the picture, in which such a step is hardly seen. Which square goes ahead, and how far, is luck of where
    // the rays go on from. At `low` the light of `swings` is there after 37 to 40 pictures, by the start too: so every other one of `eight`.
    for (qualities(null)) |quality| even = try watch(Room, .swings, quality, .{ .arrives = 40, .beside = 0.15, .wall = 0.4, .steps = 11, .steps_most = if (quality == .medium) 14 else 20, .turned = switch (quality) {
        .low => &.{ 0, 662, 1324, 1986 },
        .high => &.{ 0, 993, 1655 },
        else => &.{ 0, 662, 1324 },
    } }) and even;
    for (qualities(.medium)) |quality| even = try watch(Room, .creeps, quality, .{ .arrives = 77, .beside = 0.15, .wall = 0.4, .steps = 11, .steps_most = 20, .turned = &.{ 0, 662, 1324 } }) and even;
    for (qualities(.medium)) |quality| {
        even = try watch(Room, .candle, quality, .{ .arrives = 28, .beside = 0.15, .wall = 0.4, .steps = 10, .steps_most = 18 }) and even;
        even = try watch(Room, .torch, quality, .{ .arrives = 28, .beside = 0.17, .wall = 0.45, .steps = 9, .steps_most = 21 }) and even;
        even = try watch(Room, .lift, quality, .{ .arrives = 26, .beside = 0.15, .wall = 0.4, .steps = 11, .steps_most = 20 }) and even;
        even = try watch(Room, .walks, quality, .{ .arrives = 28, .beside = 0.12, .wall = 0.35, .steps = 10, .steps_most = 17, .turned = &.{ 0, 331, 1986 } }) and even;
    }
    try testing.expect(even);
}

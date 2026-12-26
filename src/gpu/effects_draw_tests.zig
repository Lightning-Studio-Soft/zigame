//! What is gathered to be drawn: every particle that lives, once, the farthest
//! first, and nothing the camera does not see.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const submit = @import("submit.zig");
const buffers = @import("effects_buffers.zig");
const effects_sim = @import("effects_sim.zig");
const effects_draw = @import("effects_draw.zig");
const params = @import("../effects/params.zig");
const system_mod = @import("../effects/system.zig");
const format = @import("../effects/format.zig");

const testing = std.testing;
const allocator = testing.allocator;
const Look = effects_draw.Look;

/// A camera ten metres off, looking at the middle.
fn lookFrom(eye: [3]f32) Look {
    const view = zm.lookAtRh(zm.f32x4(eye[0], eye[1], eye[2], 1), zm.f32x4(0, 0, 0, 1), zm.f32x4(0, 1, 0, 0));
    const proj = zm.perspectiveFovRh(1.0, 16.0 / 9.0, 0.1, 200);
    return .of(proj, zm.mul(view, proj), eye, 1280, 720, true);
}

test "effects: a camera knows its own axes, and what is in its picture" {
    const look = lookFrom(.{ 0, 0, 10 });
    try testing.expectApproxEqAbs(@as(f32, 1), look.right[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), look.up[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1), look.forward[2], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.1), look.reach[2], 1e-3);
    try testing.expectApproxEqRel(@as(f32, 200), look.reach[3], 1e-2);
    try testing.expectApproxEqAbs(@as(f32, 10), look.depthOf(.{ 3, 2, 0 }), 1e-3);
    // Ten metres off, the picture is 2 * 10 * tan(0.5) metres high.
    try testing.expectApproxEqRel(@as(f32, 2 * 0.5463 / 720.0), look.right[3], 1e-3);
    try testing.expect(look.sees(.{ 0, 0, 0 }, 0.1));
    try testing.expect(!look.sees(.{ 0, 0, 12 }, 1));
    try testing.expect(look.sees(.{ 0, 0, 12 }, 3));
    try testing.expect(!look.sees(.{ 0, 7, 0 }, 1));
    try testing.expect(look.sees(.{ 0, 7, 0 }, 2));
    try testing.expect(!look.sees(.{ 0, 0, -400 }, 1));
}

test "effects: every shader that draws them compiles" {
    const device = try headless.sharedDevice();
    const scope = compute.ErrorScope.push(device.device, device.instance);
    var drawing = effects_draw.EffectsDraw.init(allocator, device.device, device.queue);
    defer drawing.deinit();
    var strips = @import("effects_strips.zig").Strips.init(allocator, device.device, device.queue);
    defer strips.deinit();
    var small: @import("effects_small.zig").Small = .{};
    defer small.deinit();
    for ([_]wgpu.WGPUTextureFormat{ wgpu.WGPUTextureFormat_BGRA8Unorm, wgpu.WGPUTextureFormat_RGBA16Float }) |picture| {
        try testing.expect(drawing.pipelineFor(picture) != null);
        try testing.expect(strips.pipelineFor(picture) != null);
        try testing.expect(small.largeFor(&drawing, picture) != null and small.smallFor(device.device, picture) != null and small.withinFor(device.device, picture) != null);
    }
    try testing.expectEqual(@as(usize, 0), scope.pop());
}

/// A scene with no light in it: what the light pass reads, all of it nothing.
const DarkScene = struct {
    all: buffers.Growing,
    maps: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    cubes: wgpu.WGPUTextureView,
    compare: wgpu.WGPUSampler,
    air: wgpu.WGPUTexture,
    air_view: wgpu.WGPUTextureView,
    smooth: wgpu.WGPUSampler,

    fn init(device: wgpu.WGPUDevice) DarkScene {
        var all: buffers.Growing = .{ .label = "no light", .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Uniform, .least = 1 << 16 };
        _ = all.ensure(device, 0, null);
        const maps = small(device, wgpu.WGPUTextureFormat_Depth32Float, 6);
        const air = small(device, wgpu.WGPUTextureFormat_RGBA16Float, 1);
        var view = std.mem.zeroes(wgpu.WGPUTextureViewDescriptor);
        view.dimension = wgpu.WGPUTextureViewDimension_2DArray;
        view.mipLevelCount = 1;
        view.arrayLayerCount = 1;
        var cubes = view;
        cubes.dimension = wgpu.WGPUTextureViewDimension_CubeArray;
        cubes.arrayLayerCount = 6;
        var sampler = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
        sampler.maxAnisotropy = 1;
        const smooth = wgpu.wgpuDeviceCreateSampler(device, &sampler);
        sampler.compare = wgpu.WGPUCompareFunction_LessEqual;
        return .{
            .all = all,
            .maps = maps,
            .view = wgpu.wgpuTextureCreateView(maps, &view),
            .cubes = wgpu.wgpuTextureCreateView(maps, &cubes),
            .compare = wgpu.wgpuDeviceCreateSampler(device, &sampler),
            .air = air,
            .air_view = wgpu.wgpuTextureCreateView(air, null),
            .smooth = smooth,
        };
    }

    fn small(device: wgpu.WGPUDevice, holds: wgpu.WGPUTextureFormat, layers: u32) wgpu.WGPUTexture {
        return wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = buffers.view("nothing"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_RenderAttachment,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = 1, .height = 1, .depthOrArrayLayers = layers },
            .format = holds,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
    }

    fn deinit(self: *DarkScene) void {
        for ([_]wgpu.WGPUSampler{ self.compare, self.smooth }) |sampler| wgpu.wgpuSamplerRelease(sampler);
        for ([_]wgpu.WGPUTextureView{ self.view, self.cubes, self.air_view }) |view| wgpu.wgpuTextureViewRelease(view);
        for ([_]wgpu.WGPUTexture{ self.maps, self.air }) |texture| wgpu.wgpuTextureRelease(texture);
        self.all.deinit();
    }

    fn light(self: *const DarkScene) effects_draw.SceneLight {
        const size = self.all.size;
        const handle = self.all.handle;
        return .{ .scene = handle, .scene_size = size, .lights = handle, .lights_size = size, .indices = handle, .indices_size = size, .offsets = handle, .offsets_size = size, .shadow = handle, .shadow_size = size, .environment = handle, .environment_size = size, .sun_map = self.view, .lamp_maps = self.cubes, .spot_maps = self.view, .atlas = handle, .atlas_size = size, .air = self.air_view, .table = self.air_view, .compare = self.compare, .compare_round = self.compare, .smooth = self.smooth };
    }
};

fn readBack(device: *headless.HeadlessDevice, comptime Record: type, from: wgpu.WGPUBuffer, first: usize, count: usize) ![]Record {
    const out = try allocator.alloc(Record, count);
    errdefer allocator.free(out);
    const size = count * @sizeOf(Record);
    const back = compute.createReadbackBuffer(device.device, "effects read back", size);
    defer wgpu.wgpuBufferRelease(back);
    const encoder = buffers.newEncoder(device.device, "effects read back");
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, from, first * @sizeOf(Record), back, 0, size);
    submit.submitEncoder(device.queue, encoder, "effects read back");
    const bytes = compute.mapBufferSync(device.instance, back, size) orelse return error.NoAnswer;
    defer wgpu.wgpuBufferUnmap(back);
    @memcpy(std.mem.sliceAsBytes(out), bytes[0..size]);
    return out;
}

/// `Drawn` of effects_common.wgsl: what the draw reads of one particle.
const Drawn = extern struct {
    middle: [3]f32,
    soft: f32,
    right: [3]f32,
    picture: u32,
    up: [3]f32,
    frame: f32,
    color: [4]f32,
    light: [3][4]u32,
    veil: [4]f32,
};

/// What one picture gathers of a playing effect: its particles, what the draw
/// reads of each, the call that draws them and the order they go in.
const Gathered = struct {
    places: []params.Particle,
    drawn: []Drawn,
    arguments: []u32,
    order: []u32,

    fn of(device: *headless.HeadlessDevice, system: *system_mod.System, look: *const Look) !Gathered {
        const instance = system.instances.items[0];
        var simulation = effects_sim.Simulation.init(allocator, device.device, device.queue);
        defer simulation.deinit();
        var drawing = effects_draw.EffectsDraw.init(allocator, device.device, device.queue);
        defer drawing.deinit();
        var dark = DarkScene.init(device.device);
        defer dark.deinit();
        const scope = compute.ErrorScope.push(device.device, device.instance);
        const encoder = buffers.newEncoder(device.device, "effects test");
        try simulation.run(encoder, &.{.{ .system = system.id, .instance = instance }}, &.none, null);
        const held = simulation.find(.{ .system = system.id, .instance = instance }).?;
        var items: [4]effects_draw.Item = undefined;
        const count = instance.variant.compiled.emitters.len;
        var blocks: usize = 0;
        for (items[0..count], 0..) |*item, index| {
            item.* = .{
                .show = .{ .place = .{ 0, 0, 0, instance.scale() }, .turned = .{ 0, 0, 0, 1 }, .more = .{ 0, 1, 1, 1 }, .ids = .{ held.slots[index].emitter, 0, @bitCast(@as(f32, 1)), 0 } },
                .slot = held.slots[index],
                .stretch = instance.stretchOf(index, instance.steps - 1, instance.steps),
                .places = instance.emitters[index].places,
                .lit = false,
                .bends = false,
            };
            blocks += held.slots[index].blocks;
        }
        drawing.setLook(look);
        try drawing.gather(encoder, &simulation, items[0..count], &dark.light());
        submit.submitEncoder(device.queue, encoder, "effects test");
        try testing.expectEqual(@as(usize, 0), scope.pop());
        // The emitters' blocks, one after the other from the buffer's start.
        const places = try readBack(device, params.Particle, simulation.particles.handle, 0, blocks * params.block_size);
        errdefer allocator.free(places);
        const drawn = try readBack(device, Drawn, drawing.drawn.handle, 0, places.len);
        errdefer allocator.free(drawn);
        const arguments = try readBack(device, u32, drawing.arguments.handle, 0, 4);
        errdefer allocator.free(arguments);
        return .{ .places = places, .drawn = drawn, .arguments = arguments, .order = try readBack(device, u32, drawing.entries.handle, 0, arguments[1]) };
    }

    fn deinit(self: *Gathered) void {
        allocator.free(self.places);
        allocator.free(self.drawn);
        allocator.free(self.arguments);
        allocator.free(self.order);
    }
};

/// A system in which `text` has played for half a second, `size` times as large.
fn playing(text: []const u8, size: f32) !system_mod.System {
    var system = system_mod.System.init(allocator, "");
    errdefer system.deinit();
    var why: format.Diag = .{};
    _ = system.library.put("it", text, &why) catch |err| {
        std.debug.print("refused: {s}\n", .{why.message()});
        return err;
    };
    _ = system.play(&.{ .name = "it", .seed = 9, .size = size }).?;
    for (0..30) |frame| {
        system.enter(frame, false);
        system.tick(&.{}, 1.0 / 60.0);
    }
    return system;
}

test "effects: what is drawn is every particle that lives, once, the farthest first" {
    const device = try headless.sharedDevice();
    var system = try playing(
        \\{ "length": 6, "emitters": [
        \\  { "name": "cloud", "burst": 1500, "life": [0.1, 8], "size": 0.1,
        \\    "shape": { "kind": "box", "size": [8, 6, 8] } },
        \\  { "name": "ring", "burst": 900, "life": 9, "size": 0.1,
        \\    "shape": { "kind": "ring", "radius": 4 } } ] }
    , 1);
    defer system.deinit();
    const look = lookFrom(.{ 1, 2, 14 });
    var made = try Gathered.of(device, &system, &look);
    defer made.deinit();
    const places = made.places;
    const arguments = made.arguments;
    var alive: u32 = 0;
    var seen: u32 = 0;
    for (places) |*one| {
        if (one.life == 0) continue;
        alive += 1;
        seen += @intFromBool(look.sees(one.position, 0.2));
    }
    errdefer std.debug.print("alive {d}, seen {d}, drawn {any}\n", .{ alive, seen, arguments });
    try testing.expect(alive > 2000);
    try testing.expectEqual(@as(u32, 4), arguments[0]);
    try testing.expect(arguments[1] <= alive and arguments[1] >= seen * 9 / 10);
    var met: [1 << 12]bool = @splat(false);
    var last_depth = std.math.inf(f32);
    var last_place: u32 = 0;
    var last_key: u32 = std.math.maxInt(u32);
    for (made.order) |entry| {
        const place = entry & ((1 << 18) - 1);
        try testing.expect(!met[place]);
        met[place] = true;
        try testing.expect(places[place].life > 0);
        const depth = look.depthOf(places[place].position);
        // Fourteen bits of depth: a thousandth of the way, more or less.
        try testing.expect(depth < last_depth * 1.002 + 0.002);
        const key = entry >> 18;
        if (key == last_key) try testing.expect(place > last_place);
        last_key = key;
        last_place = place;
        last_depth = depth;
    }
}

test "effects: on the card a thing looks as fast as it is, as the processor works it out" {
    const device = try headless.sharedDevice();
    // Twice as large, so everything goes twice as fast and must look the same.
    var system = try playing(
        \\{ "length": 3, "emitters": [{ "name": "sparks", "burst": 700, "life": [1, 3], "speed": [0, 12], "spread": 180, "drag": 0.5,
        \\  "size": 0.2, "size_over_life": [1, 0.5], "color": [[1, 0.5, 0.25, 1], [0.5, 0.5, 0.5, 0.5]], "glow": 2, "glow_over_life": [1, 3], "blend": "additive",
        \\  "by_speed": { "speed": [2, 9], "size": [0.3, 1], "color": [[1, 0, 0.5, 0.5], [1, 1, 1, 1]], "glow": [0.25, 1] } }] }
    , 2);
    defer system.deinit();
    const look = lookFrom(.{ 0, 3, 24 });
    var made = try Gathered.of(device, &system, &look);
    defer made.deinit();
    const compiled = &system.instances.items[0].variant.compiled.emitters[0];
    var slow: u32 = 0;
    var fast: u32 = 0;
    for (made.order) |entry| {
        const slot = entry & ((1 << 18) - 1);
        const one = &made.places[slot];
        const drawn = &made.drawn[slot];
        const speed = one.speed() / 2;
        slow += @intFromBool(speed < 3);
        fast += @intFromBool(speed > 7);
        const wanted = params.lookAt(&compiled.params, &compiled.table, one.age / one.life, speed);
        errdefer std.debug.print("at {d} m/s: wanted {any}, drawn {any}\n", .{ speed, wanted, drawn.* });
        const height = 2 * @sqrt(drawn.up[0] * drawn.up[0] + drawn.up[1] * drawn.up[1] + drawn.up[2] * drawn.up[2]);
        try testing.expectApproxEqRel(one.size * wanted.scale[0], height, 2e-3);
        for (wanted.color[0..3], drawn.color[0..3]) |lane, other| try testing.expectApproxEqAbs(lane * 2 * wanted.scale[1], other, 5e-3);
        try testing.expectApproxEqAbs(wanted.color[3], drawn.color[3], 2e-3);
    }
    try testing.expect(slow > 60 and fast > 30);
}

//! Light follows what gives it (docs/RENDERING.md → "Bounced light"), picture
//! after picture as a window has them: a lamp goes out or takes another colour, a
//! thing that glowed is gone, a roof closes, the hours pass. A few seconds later a
//! room shows what a renderer that never saw anything else shows of it, whatever
//! colour its walls are.
//!
//! An empty file `.zig-cache/light_lab/follow` asks for every wall and quality,
//! and for the pictures.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const light_probes = @import("light_probes.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("trace_test_support.zig");
const trace_scene = @import("trace_scene.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const planet = @import("../procgen/planet.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Quality = components.EnvironmentBouncedLight;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 192;
const height: u32 = 128;

/// A world and a renderer that draws one picture of it after another.
pub const Live = struct {
    world: World,
    renderer: WorldRenderer,
    target: world_renderer.ColorTarget,
    from: world_renderer.EntityCamera,

    pub fn init() !*Live {
        const device = try headless.sharedDevice();
        const self = try allocator.create(Live);
        errdefer allocator.destroy(self);
        self.* = .{
            .world = .init(allocator),
            .renderer = .init(allocator, device.device, device.queue),
            .target = try .create(device.device, width, height),
            .from = .lookingAt(math.vec3(5.4, 1.7, 4.4), math.vec3(0.8, 1.0, 0.6)),
        };
        return self;
    }

    pub fn deinit(self: *Live) void {
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    pub fn frames(self: *Live, count: usize) !void {
        const device = try headless.sharedDevice();
        for (0..count) |_| {
            try self.renderer.render(&self.world, self.from.camera(), &self.target, 0);
            _ = wgpu.wgpuDevicePoll(device.device, 1, null);
        }
    }

    /// Goes on until rays meet all there is and the probes trace nothing any more.
    pub fn rest(self: *Live) !void {
        // What was just changed is heard of by the first.
        try self.frames(2);
        for (0..3000) |_| {
            const field = self.renderer.bounced.live.?;
            if (field.probes.atRest() and !field.collector.behind and field.collector.scene.whole()) return;
            try self.frames(1);
        }
        return error.NeverAtRest;
    }

    pub fn shown(self: *Live) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.readback(allocator, device.instance, device.device, device.queue, &self.target);
    }

    /// What a still picture shows of the world as it is: it knows nothing of what was.
    pub fn right(self: *Live) ![]u8 {
        return self.still(self.from);
    }

    fn still(self: *Live, from: world_renderer.EntityCamera) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.renderToPixels(allocator, &self.renderer, device.instance, &self.world, from.camera(), width, height, 0, null);
    }

    fn stand(self: *Live, mesh: []const u8, transform: Transform, material: components.MaterialComponent) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, transform);
        var renderer = components.MeshRenderer{};
        renderer.setMesh(mesh);
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        try self.world.setComponent(entity, components.MaterialComponent, material);
        return entity;
    }

    fn build(self: *Live, low: [3]f32, high: [3]f32, material: components.MaterialComponent) !Entity {
        return self.stand("cube", .{
            .position = math.vec3((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2),
            .rotation = Transform.ident.rotation,
            .scale = math.vec3(high[0] - low[0], high[1] - low[1], high[2] - low[2]),
        }, material);
    }

    pub fn lampAt(self: *Live, position: [3]f32, colour: [3]f32, intensity: f32) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(position[0], position[1], position[2])));
        try self.world.setComponent(entity, components.LightComponent, .{ .kind = .point, .color = .{ colour[0], colour[1], colour[2], 1 }, .intensity = intensity, .range = 12, .cast_shadows = false });
        return entity;
    }

    /// A sun that comes in from beyond +z, and a sky.
    fn daylight(self: *Live, quality: Quality) !void {
        const sun = try self.world.createEntity();
        try self.world.setComponent(sun, Transform, sunAt(200));
        try self.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.8, 1 }, .intensity = 8, .range = 14 });
        const sky = try self.world.createEntity();
        try self.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.3, 0.5, 1, 1 }, .horizon_color = .{ 0.8, 0.85, 0.9, 1 }, .ground_color = .{ 0.3, 0.28, 0.25, 1 }, .bounced_light = quality });
    }

    /// Four walls of 6 x 5 metres, a floor and, where wanted, a ceiling; no window.
    /// The ceiling, or null.
    fn cellar(self: *Live, wall: components.MaterialComponent, floor: components.MaterialComponent, roofed: bool) !?Entity {
        _ = try self.build(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, floor);
        _ = try self.build(.{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, wall);
        _ = try self.build(.{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, wall);
        _ = try self.build(.{ 0, 0, -0.2 }, .{ 6, 3, 0 }, wall);
        _ = try self.build(.{ 0, 0, 5 }, .{ 6, 3, 5.2 }, wall);
        return if (roofed) try self.build(.{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, wall) else null;
    }

    /// Six blocks: a closed room around the view, or a courtyard a little smaller and
    /// one block outside it. Not one of them is in the other where it is in this.
    fn level(self: *Live, closed: bool) !void {
        const wall = painted(.{ 0.8, 0.8, 0.8 }, 0.9);
        const out: f32 = if (closed) 0.8 else 0;
        const under: f32 = if (closed) -0.2 else 0;
        _ = try self.build(.{ -0.2 - out, under - 0.2, -0.2 - out }, .{ 6.2 + out, under, 5.2 + out }, wall);
        _ = try self.build(.{ -0.2 - out, under, -0.2 - out }, .{ -out, 3, 5.2 + out }, wall);
        _ = try self.build(.{ 6 + out, under, -0.2 - out }, .{ 6.2 + out, 3, 5.2 + out }, wall);
        _ = try self.build(.{ -out, under, -0.2 - out }, .{ 6 + out, 3, -out }, wall);
        _ = try self.build(.{ -out, under, 5 + out }, .{ 6 + out, 3, 5.2 + out }, wall);
        const roof: [2][3]f32 = if (closed) .{ .{ -0.2 - out, 3, -0.2 - out }, .{ 6.2 + out, 3.2, 5.2 + out } } else .{ .{ 20, 0, 0 }, .{ 26, 0.2, 5 } };
        _ = try self.build(roof[0], roof[1], wall);
    }

    /// A white room with a red floor, and a wide window to the east.
    fn morning(self: *Live) !void {
        const plaster = painted(.{ 0.85, 0.85, 0.83 }, 0.9);
        _ = try self.build(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, painted(.{ 0.75, 0.08, 0.05 }, 0.7));
        _ = try self.build(.{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, plaster);
        _ = try self.build(.{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, plaster);
        _ = try self.build(.{ 0, 0, -0.2 }, .{ 6, 3, 0 }, plaster);
        _ = try self.build(.{ 0, 0, 5 }, .{ 6, 3, 5.2 }, plaster);
        _ = try self.build(.{ 6, 0, -0.2 }, .{ 6.2, 0.9, 5.2 }, plaster);
        _ = try self.build(.{ 6, 2.4, -0.2 }, .{ 6.2, 3, 5.2 }, plaster);
        _ = try self.build(.{ 6, 0.9, -0.2 }, .{ 6.2, 2.4, 1.1 }, plaster);
        _ = try self.build(.{ 6, 0.9, 3.8 }, .{ 6.2, 2.4, 5.2 }, plaster);
        _ = try self.build(.{ -60, -0.4, -60 }, .{ 60, -0.2, 60 }, painted(.{ 0.35, 0.4, 0.25 }, 0.9));
    }

    /// A furnished room with one window, a red wall and a tiled yard outside.
    fn furnished(self: *Live) !void {
        const plaster = painted(.{ 0.8, 0.8, 0.8 }, 0.9);
        _ = try self.build(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, painted(.{ 0.5, 0.4, 0.3 }, 0.7));
        _ = try self.build(.{ -0.2, 3, -0.2 }, .{ 6.2, 3.2, 5.2 }, plaster);
        _ = try self.build(.{ -0.2, 0, -0.2 }, .{ 0, 3, 5.2 }, painted(.{ 0.75, 0.08, 0.06 }, 0.9));
        _ = try self.build(.{ 6, 0, -0.2 }, .{ 6.2, 3, 5.2 }, plaster);
        _ = try self.build(.{ 0, 0, -0.2 }, .{ 6, 3, 0 }, plaster);
        _ = try self.build(.{ 0, 0, 5 }, .{ 2, 3, 5.2 }, plaster);
        _ = try self.build(.{ 4, 0, 5 }, .{ 6, 3, 5.2 }, plaster);
        _ = try self.build(.{ 2, 0, 5 }, .{ 4, 0.9, 5.2 }, plaster);
        _ = try self.build(.{ 2, 2.3, 5 }, .{ 4, 3, 5.2 }, plaster);
        _ = try self.build(.{ -40, -0.4, -40 }, .{ 40, -0.2, 40 }, painted(.{ 0.4, 0.4, 0.4 }, 0.9));
        _ = try self.build(.{ 3.6, 0, 1 }, .{ 4.8, 0.8, 2.2 }, painted(.{ 0.3, 0.5, 0.7 }, 0.6));
        _ = try self.stand("cylinder", Transform.ident.translate(math.vec3(2.2, 0.5, 0.9)), painted(.{ 0.15, 0.5, 0.25 }, 0.25));
    }

    /// A hut of boards 12 cm thick in a field, 4 metres wide and closed all around.
    fn hut(self: *Live) !void {
        const boards = painted(.{ 0.42, 0.25, 0.12 }, 0.8);
        _ = try self.build(.{ -60, -0.5, -60 }, .{ 60, 0, 60 }, painted(.{ 0.24, 0.27, 0.1 }, 1));
        _ = try self.build(.{ -0.12, 0, -0.12 }, .{ 4.12, 0.08, 4.12 }, painted(.{ 0.5, 0.33, 0.17 }, 0.6));
        _ = try self.build(.{ -0.4, 2.5, -0.4 }, .{ 4.4, 2.62, 4.4 }, boards);
        _ = try self.build(.{ -0.12, 0.08, -0.12 }, .{ 4.12, 2.5, 0 }, boards);
        _ = try self.build(.{ -0.12, 0.08, 4 }, .{ 4.12, 2.5, 4.12 }, boards);
        _ = try self.build(.{ -0.12, 0.08, 0 }, .{ 0, 2.5, 4 }, boards);
        _ = try self.build(.{ 4, 0.08, 0 }, .{ 4.12, 2.5, 4 }, boards);
        _ = try self.build(.{ 0.05, 0.08, 1.9 }, .{ 1, 0.5, 3.95 }, painted(.{ 0.8, 0.8, 0.75 }, 0.9));
    }

    /// A ball of metal in the furnished room, and a reflection probe for what it mirrors.
    fn mirror(self: *Live) !void {
        var metal = painted(.{ 0.9, 0.75, 0.5 }, 0.1);
        metal.metallic = 1;
        _ = try self.stand("sphere", .{ .position = math.vec3(1.6, 1, 2.2), .rotation = Transform.ident.rotation, .scale = math.vec3(1.6, 1.6, 1.6) }, metal);
        const probe = try self.world.createEntity();
        try self.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(3, 1.5, 2.5)));
        try self.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 6.4, 3.4, 5.4, 0 }, .resolution = 64 });
    }
};

/// Flat ground at a height of 8 with a cave of 6 x 3 x 5 metres in it, and no window.
pub const Cave = struct {
    live: *Live,
    registry: *planet.Registry,
    ground: *planet.Instance,

    pub fn init(quality: Quality) !Cave {
        const registry = try allocator.create(planet.Registry);
        registry.* = .init(allocator);
        errdefer {
            registry.deinit();
            allocator.destroy(registry);
        }
        const live = try Live.init();
        errdefer live.deinit();
        live.renderer.chunk_source = registry;
        live.renderer.chunk_stream_on_render = true;
        const entity = try live.world.createEntity();
        try live.world.setComponent(entity, Transform, .{ .position = math.vec3(0, 8, 0) });
        const graph = try planet.Graph.parse(allocator, "{\"surface\": \"level\", \"nodes\": [{\"name\": \"level\", \"kind\": \"constant\", \"value\": 0}]}");
        const ground = try registry.create(entity, graph, .{ .kind = .volume, .size = .{ 40, 24, 40 }, .max_height = 4, .detail = 3, .seamless = true }, .{}, 1);
        ground.setFallbackMaterial("#b0a898");
        const self = Cave{ .live = live, .registry = registry, .ground = ground };
        try self.change(.dig, .{ 0, 0, 0 }, .{ 6, 3, 5 });
        try live.daylight(quality);
        return self;
    }

    pub fn deinit(self: Cave) void {
        self.live.deinit();
        self.registry.deinit();
        allocator.destroy(self.registry);
    }

    const Op = @FieldType(planet.Edit, "op");

    /// Dig a box out of the ground, or fill it with ground.
    pub fn change(self: Cave, op: Op, low: [3]f32, high: [3]f32) !void {
        var edit = planet.Edit{ .op = op, .shape = .box, .center = undefined, .half_extents = undefined };
        for (&edit.center, &edit.half_extents, low, high) |*middle, *half, least, most| {
            middle.* = (least + most) / 2;
            half.* = (most - least) / 2;
        }
        edit.center[1] -= 8;
        _ = try self.ground.world.edit(edit);
    }

    /// A shaft from the cave up to the sky.
    pub fn open(self: Cave) !void {
        try self.change(.dig, .{ 1, 2, 0.5 }, .{ 4, 10, 3.5 });
    }

    /// The shaft filled again, down to the cave's ceiling.
    pub fn shut(self: Cave) !void {
        try self.change(.fill, .{ 0.9, 3, 0.4 }, .{ 4.1, 8, 3.6 });
    }
};

/// A sun 42 degrees above the ground, `turned` degrees around.
fn sunAt(turned: f32) Transform {
    var aimed = Transform.ident.withRotation(math.vec3_right, math.toRadians(-42));
    aimed.rotation = zm.qmul(aimed.rotation, Transform.ident.withRotation(math.vec3_up, math.toRadians(turned)).rotation);
    return aimed;
}

fn painted(colour: [3]f32, roughness: f32) components.MaterialComponent {
    return .{ .base_color = .{ colour[0], colour[1], colour[2], 1 }, .roughness = roughness };
}

fn grey(share: f32) components.MaterialComponent {
    return painted(.{ share, share, share }, 1);
}

const brown = painted(.{ 0.5, 0.4, 0.3 }, 0.8);

/// How far two pictures are apart, the mean over every channel, of 255.
fn apart(first: []const u8, second: []const u8) f64 {
    var sum: f64 = 0;
    for (0..first.len / 4) |pixel| for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |one, other| {
        sum += @floatFromInt(@abs(@as(i32, one) - other));
    };
    return sum / @as(f64, @floatFromInt(first.len / 4 * 3));
}

/// How much lighter the first picture is than the second, on average.
fn lighter(first: []const u8, second: []const u8) f64 {
    var sum: f64 = 0;
    for (0..first.len / 4) |pixel| for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |one, other| {
        sum += @floatFromInt(@as(i32, one) - other);
    };
    return sum / @as(f64, @floatFromInt(first.len / 4 * 3));
}

/// How far off the square of 16 x 16 pixels is that differs most, in its worst colour.
fn worstSquare(first: []const u8, second: []const u8) f64 {
    const square = 16;
    var most: f64 = 0;
    for (0..height / square) |row| for (0..width / square) |column| {
        var off: [3]f64 = @splat(0);
        for (0..square) |down| for (0..square) |across| {
            const at = ((row * square + down) * width + column * square + across) * 4;
            for (&off, first[at..][0..3], second[at..][0..3]) |*lane, one, other| lane.* += @as(f64, @floatFromInt(one)) - @as(f64, @floatFromInt(other));
        };
        for (off) |lane| most = @max(most, @abs(lane) / (square * square));
    };
    return most;
}

/// What was changed, as it is followed: how far the picture is from the right
/// one `soon` pictures later, and once the probes are at rest.
fn followed(live: *Live, name: []const u8, soon: usize) ![2]f64 {
    const right = try live.right();
    defer allocator.free(right);
    try live.frames(soon);
    const then = try live.shown();
    defer allocator.free(then);
    try live.rest();
    const end = try live.shown();
    defer allocator.free(end);
    const off = [2]f64{ apart(then, right), apart(end, right) };
    lab.say("follow {s}: {d} pictures later {d:.2} off, at rest {d:.2}\n", .{ name, soon, off[0], off[1] });
    if (lab.wants("follow")) try lab.showPictures(name, width, height, &.{ then, end, right });
    return off;
}

const both = [_]Quality{ .medium, .high };

test "light_follow: a lamp that goes off in a closed room leaves it dark, whatever its walls" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both, [_]f32{ 0.9, 0.85 }) |quality, tried| for ([_]f32{ 0.8, 0.85, 0.9 }) |share| {
        if (share != tried and !lab.wants("follow")) continue;
        const live = try Live.init();
        defer live.deinit();
        try live.daylight(quality);
        _ = try live.cellar(grey(share), brown, true);
        const lamp = try live.lampAt(.{ 3, 2.4, 2.5 }, .{ 1, 0.9, 0.7 }, 8);
        try live.rest();
        live.world.getComponentMut(lamp, components.LightComponent).?.intensity = 0;
        var name: [64]u8 = undefined;
        const off = try followed(live, try std.fmt.bufPrint(&name, "lamp off, walls {d}, {s}", .{ share, @tagName(quality) }), 60);
        try testing.expect(off[0] < 15);
        try testing.expect(off[1] < 3);
    };
}

test "light_follow: a lamp that goes off leaves a room dark while something turns in it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try live.daylight(quality);
        _ = try live.cellar(grey(0.85), brown, true);
        const lamp = try live.lampAt(.{ 3, 2.4, 2.5 }, .{ 1, 0.9, 0.7 }, 8);
        const fan = try live.build(.{ 2.2, 2.75, 2.4 }, .{ 3.8, 2.8, 2.6 }, brown);
        try live.rest();
        live.world.getComponentMut(lamp, components.LightComponent).?.intensity = 0;
        var off: [3]f64 = undefined;
        var turned: f32 = 0;
        for (&off, [_]usize{ 60, 60, 120 }) |*amount, pictures| {
            for (0..pictures) |_| {
                turned += 0.15;
                const blade = live.world.getComponentMut(fan, Transform).?;
                blade.* = blade.withRotation(math.vec3_up, turned);
                try live.frames(1);
            }
            const shown = try live.shown();
            defer allocator.free(shown);
            const right = try live.right();
            defer allocator.free(right);
            amount.* = apart(shown, right);
        }
        lab.say("follow lamp off, a fan turns, {s}: 60 pictures later {d:.2} off, at rest {d:.2}\n", .{ @tagName(quality), off[0], off[2] });
        lab.say("(a fan turns, {s}: {d:.2} off 120 pictures later)\n", .{ @tagName(quality), off[1] });
        try testing.expect(off[0] < 15);
        try testing.expect(off[2] < 3);
    }
}

/// Lamps of the same brightness, each of another colour.
const Hue = struct { name: []const u8, colour: [3]f32, intensity: f32 };
const red: Hue = .{ .name = "red", .colour = .{ 1, 0.02, 0.02 }, .intensity = 15.8 };
const green: Hue = .{ .name = "green", .colour = .{ 0.02, 1, 0.02 }, .intensity = 5 };
const blue: Hue = .{ .name = "blue", .colour = .{ 0.02, 0.02, 1 }, .intensity = 39.7 };
const white: Hue = .{ .name = "white", .colour = .{ 1, 1, 1 }, .intensity = 3.6 };
const warm: Hue = .{ .name = "warm", .colour = .{ 1, 0.6, 0.3 }, .intensity = 5.43 };

test "light_follow: a lamp that takes another colour leaves nothing of the old one" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try live.daylight(quality);
        _ = try live.cellar(grey(0.85), brown, true);
        const lamp = try live.lampAt(.{ 3, 2.4, 2.5 }, red.colour, red.intensity);
        try live.rest();
        var before = red;
        for ([_]Hue{ green, blue, red, white, warm }) |hue| {
            const light = live.world.getComponentMut(lamp, components.LightComponent).?;
            light.color = .{ hue.colour[0], hue.colour[1], hue.colour[2], 1 };
            light.intensity = hue.intensity;
            var name: [64]u8 = undefined;
            const off = try followed(live, try std.fmt.bufPrint(&name, "lamp {s} to {s}, {s}", .{ before.name, hue.name, @tagName(quality) }), 60);
            try testing.expect(off[1] < 2);
            before = hue;
        }
    }
}

test "light_follow: a small thing that glowed is gone with its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try live.furnished();
        try live.daylight(quality);
        var glow = painted(.{ 0.1, 0.1, 0.1 }, 1);
        glow.emissive = .{ 1, 0.4, 0.2, 1 };
        glow.emissive_strength = 60;
        const cube = try live.build(.{ 1, 1.4, 1 }, .{ 1.2, 1.6, 1.2 }, glow);
        glow.emissive_strength = 6;
        const ring = try live.stand("torus", .{ .position = math.vec3(1.25, 1.85, 0.3), .rotation = Transform.ident.rotation, .scale = math.vec3(1.5, 0.7, 1) }, glow);
        try live.rest();
        for ([_]Entity{ cube, ring }, [_][]const u8{ "cube", "ring" }) |thing, what| {
            live.world.destroyEntity(thing);
            var name: [64]u8 = undefined;
            const off = try followed(live, try std.fmt.bufPrint(&name, "glowing {s} gone, {s}", .{ what, @tagName(quality) }), 60);
            // Its light reached much farther than it is large (`carries`).
            try testing.expect(off[1] < 1.5);
        }
    }
}

test "light_follow: a lamp carried in its glass lights the walls as evenly as without one" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const steps = 160;
    const every = 10;
    var shown: [2][steps / every][]u8 = undefined;
    var taken: usize = 0;
    defer for (0..taken) |index| allocator.free(shown[index / (steps / every)][index % (steps / every)]);
    for (&shown, [_]bool{ false, true }) |*pictures, glazed| {
        const live = try Live.init();
        defer live.deinit();
        // It goes by behind the camera, so the pictures show its light alone.
        live.from = .lookingAt(math.vec3(3, 1.5, 3), math.vec3(0.3, 1.2, 1));
        _ = try live.cellar(grey(0.8), brown, true);
        try live.daylight(.medium);
        const lamp = try live.lampAt(.{ 5.2, 1.4, 1 }, .{ 1, 0.62, 0.28 }, 5);
        var glass: ?Entity = null;
        if (glazed) {
            var glow = painted(.{ 1, 0.7, 0.4 }, 0.9);
            glow.emissive = .{ 1, 0.62, 0.28, 1 };
            glow.emissive_strength = 18;
            glass = try live.stand("sphere", .{ .position = math.vec3(5.2, 1.4, 1), .rotation = Transform.ident.rotation, .scale = math.vec3(0.12, 0.12, 0.12) }, glow);
            live.world.getComponentMut(glass.?, components.MeshRenderer).?.cast_shadows = false;
        }
        try live.rest();
        for (0..steps) |step| {
            const along = 1 + 3 * @as(f32, @floatFromInt(step + 1)) / steps;
            live.world.getComponentMut(lamp, Transform).?.position[2] = along;
            if (glass) |thing| live.world.getComponentMut(thing, Transform).?.position[2] = along;
            try live.frames(1);
            if ((step + 1) % every != 0) continue;
            pictures[step / every] = try live.shown();
            taken += 1;
        }
    }
    var most: f64 = 0;
    for (shown[0], shown[1]) |bare, glazed| most = @max(most, worstSquare(bare, glazed));
    lab.say("follow a carried lamp: with its glass the worst square is {d:.2} off\n", .{most});
    if (lab.wants("follow")) for (shown[0], shown[1], 0..) |bare, glazed, index| {
        var name: [64]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "carried lamp {d}", .{index}), width, height, &.{ bare, glazed });
    };
    try testing.expect(most < 12);
}

test "light_follow: a sun that fades, or from now on shines through everything, is noticed" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        if (quality != .medium and !lab.wants("follow")) continue;
        const live = try Live.init();
        defer live.deinit();
        try live.furnished();
        try live.daylight(quality);
        try live.rest();
        const sun = live.world.entitiesWith(components.LightComponent)[0];
        var name: [64]u8 = undefined;
        live.world.getComponentMut(sun, components.LightComponent).?.intensity = 1;
        const faded = try followed(live, try std.fmt.bufPrint(&name, "sun fades, {s}", .{@tagName(quality)}), 60);
        try testing.expect(faded[1] < 3);
        live.world.getComponentMut(sun, components.LightComponent).?.cast_shadows = false;
        const everywhere = try followed(live, try std.fmt.bufPrint(&name, "sun without shadows, {s}", .{@tagName(quality)}), 60);
        try testing.expect(everywhere[1] < 3);
    }
}

test "light_follow: a sun that creeps is followed while a lamp flickers far away" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        if (quality != .medium and !lab.wants("follow")) continue;
        const live = try Live.init();
        defer live.deinit();
        try live.furnished();
        try live.daylight(quality);
        const sun = live.world.entitiesWith(components.LightComponent)[0];
        const lamp = try live.lampAt(.{ 1000, 1, 0 }, .{ 1, 0.6, 0.3 }, 5);
        try live.rest();
        // Ninety degrees in steps that are too small to tell, one a picture. While the
        // lamp is dark there is one light less.
        for (0..450) |step| {
            live.world.getComponentMut(sun, Transform).?.* = sunAt(200 + 0.2 * @as(f32, @floatFromInt(step + 1)));
            live.world.getComponentMut(lamp, components.LightComponent).?.intensity = @floatFromInt(step % 4);
            try live.frames(1);
        }
        var name: [64]u8 = undefined;
        const off = try followed(live, try std.fmt.bufPrint(&name, "sun creeps beside a flicker, {s}", .{@tagName(quality)}), 60);
        try testing.expect(off[1] < 3);
    }
}

test "light_follow: light that is no number for a moment leaves nothing behind" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try live.furnished();
    try live.daylight(.medium);
    _ = try live.lampAt(.{ 3, 2, 3 }, .{ 1, 0.6, 0.3 }, 1);
    try live.rest();
    const sun = live.world.entitiesWith(components.LightComponent)[0];
    const right = live.world.getComponent(sun, components.LightComponent).?.*;
    for ([_][]const u8{ "a sun of strength nan", "a sun of strength inf", "a sun with nan for green" }, 0..) |name, case| {
        const light = live.world.getComponentMut(sun, components.LightComponent).?;
        switch (case) {
            0 => light.intensity = std.math.nan(f32),
            1 => light.intensity = std.math.inf(f32),
            else => light.color[1] = std.math.nan(f32),
        }
        try live.frames(3);
        live.world.getComponentMut(sun, components.LightComponent).?.* = right;
        const off = try followed(live, name, 60);
        try testing.expect(off[1] < 3);
    }
}

test "light_follow: a light that is no number reaches no ray" {
    const live = try Live.init();
    defer live.deinit();
    // To hear of the lights one round is enough.
    live.renderer.bounced.rounds = 1;
    _ = try live.build(.{ -2, -0.2, -2 }, .{ 2, 0, 2 }, grey(0.5));
    try live.daylight(.low);
    const sun = live.world.entitiesWith(components.LightComponent)[0];
    const right = live.world.getComponent(sun, components.LightComponent).?.*;
    try live.frames(1);
    const scene = &live.renderer.bounced.live.?.collector.scene;
    try testing.expectEqual(@as(u32, 1), scene.sun_count);
    for (0..4) |case| {
        const light = live.world.getComponentMut(sun, components.LightComponent).?;
        switch (case) {
            0 => light.intensity = std.math.nan(f32),
            1 => light.intensity = std.math.inf(f32),
            2 => light.color[1] = std.math.nan(f32),
            else => light.color[2] = std.math.inf(f32),
        }
        try live.frames(1);
        try testing.expectEqual(@as(u32, 0), scene.sun_count);
        live.world.getComponentMut(sun, components.LightComponent).?.* = right;
        try live.frames(1);
        try testing.expectEqual(@as(u32, 1), scene.sun_count);
    }
}

test "light_follow: a roof that closes over a white courtyard takes the daylight away" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try live.daylight(quality);
        const wall = painted(.{ 0.8, 0.8, 0.8 }, 0.9);
        _ = try live.cellar(wall, wall, false);
        const roof = try live.build(.{ -0.2, 30, -0.2 }, .{ 6.2, 30.2, 5.2 }, wall);
        try live.rest();
        live.world.getComponentMut(roof, Transform).?.position[1] = 3.1;
        var name: [64]u8 = undefined;
        const off = try followed(live, try std.fmt.bufPrint(&name, "roof closed, {s}", .{@tagName(quality)}), 120);
        try testing.expect(off[0] < 4);
    }
}

test "light_follow: a cut from a field at noon into a dark hut shows no light that isn't there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for ([_]Quality{ .medium, .low, .high }) |quality| {
        if (quality != .medium and !lab.wants("follow")) continue;
        const live = try Live.init();
        defer live.deinit();
        try live.hut();
        try live.daylight(quality);
        // So near that some of the finest probes are the same before and after.
        live.from = .lookingAt(math.vec3(2, 1.6, 11), math.vec3(2, 1.4, 2));
        try live.rest();
        live.from = .lookingAt(math.vec3(3.5, 1.6, 0.5), math.vec3(1.4, 1.1, 3.8));
        const right = try live.right();
        defer allocator.free(right);
        var picture: usize = 0;
        for ([_]usize{ 1, 2, 6, 9 }) |more| {
            try live.frames(more);
            picture += more;
            // One picture hasn't the rays for all of them.
            if (picture > 3) try testing.expect(live.renderer.bounced.live.?.probes.hasLearned(8));
            const then = try live.shown();
            defer allocator.free(then);
            var name: [64]u8 = undefined;
            const file = try std.fmt.bufPrint(&name, "into the dark, {s}, picture {d}", .{ @tagName(quality), picture });
            lab.say("follow {s}: {d:.2} off, {d:.1} in the worst square\n", .{ file, apart(then, right), worstSquare(then, right) });
            if (lab.wants("follow")) try lab.showPictures(file, width, height, &.{ then, right });
            // A metre between two probes is much for walls of 12 cm: at low a trace of
            // daylight stays that a still hasn't, too dark to be seen.
            try testing.expect(apart(then, right) < @as(f64, if (quality == .low) 3.5 else 2));
        }
    }
}

test "light_follow: another level of the same shapes shows nothing of the last one's light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| for ([_]bool{ false, true }) |other_sky| {
        if (quality != .medium and !lab.wants("follow")) continue;
        const live = try Live.init();
        defer live.deinit();
        try live.level(false);
        try live.daylight(quality);
        try live.rest();
        // A session reads a level into a new world, and its things have the old numbers.
        live.world.deinit();
        live.world = .init(allocator);
        try live.level(true);
        try live.daylight(quality);
        const sky = live.world.entitiesWith(components.Environment)[0];
        if (other_sky) live.world.getComponentMut(sky, components.Environment).?.zenith_color = .{ 0.6, 0.5, 0.2, 1 };
        const right = try live.right();
        defer allocator.free(right);
        try live.frames(1);
        const first = try live.shown();
        defer allocator.free(first);
        lab.say("follow another level, {s} sky, {s}: the first picture {d:.2} off\n", .{ if (other_sky) "another" else "the same", @tagName(quality), apart(first, right) });
        if (lab.wants("follow")) try lab.showPictures(if (other_sky) "another level and sky" else "another level", width, height, &.{ first, right });
        try testing.expect(apart(first, right) < 6);
    };
}

test "light_follow: a still from somewhere else changes nothing of what a window shows, nor of its reflections" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try live.furnished();
    try live.daylight(.low);
    try live.mirror();
    try live.rest();
    try live.frames(4);
    const before = try live.shown();
    defer allocator.free(before);
    // As the agent takes them, of anything, while a person looks at the window.
    const afar = try live.still(.lookingAt(math.vec3(300, 20, 300), math.vec3(280, 0, 280)));
    defer allocator.free(afar);
    const taken = live.renderer.probe_captures_total;
    try live.frames(40);
    const after = try live.shown();
    defer allocator.free(after);
    lab.say("follow a still from afar: the window {d:.3} off\n", .{apart(before, after)});
    if (lab.wants("follow")) try lab.showPictures("a still from afar", width, height, &.{ before, after, afar });
    try testing.expectEqual(taken, live.renderer.probe_captures_total);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, before, after);
}

test "light_follow: light that is turned off is gone from what a window shows, mirrors and all" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try live.furnished();
    try live.daylight(.off);
    try live.mirror();
    try live.frames(3);
    const before = try live.shown();
    defer allocator.free(before);
    const sky = live.world.entitiesWith(components.Environment)[0];
    live.world.getComponentMut(sky, components.Environment).?.bounced_light = .low;
    try live.rest();
    try live.frames(4);
    const lit = try live.shown();
    defer allocator.free(lit);
    const taken = live.renderer.probe_captures_total;
    live.world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
    try live.frames(2);
    const after = try live.shown();
    defer allocator.free(after);
    lab.say("follow light turned off: {d:.2} from what it was with it, {d:.3} from before it\n", .{ apart(after, lit), apart(after, before) });
    if (lab.wants("follow")) try lab.showPictures("turned off", width, height, &.{ before, lit, after });
    try testing.expect(apart(before, lit) > 20);
    // Once, and it is what it was.
    try testing.expectEqual(taken + 1, live.renderer.probe_captures_total);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, before, after);
}

test "light_follow: a reflection is captured in the room's light once, wherever a lamp flickers" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Out of reach, near enough to light something else, and right beside the ball.
    for ([_][3]f32{ .{ 1000, 1, 0 }, .{ 30, 1, 0 }, .{ 1.2, 1.8, 4 } }, [_][]const u8{ "far away", "in the yard", "in the room" }) |place, name| {
        const live = try Live.init();
        defer live.deinit();
        try live.furnished();
        try live.daylight(.low);
        try live.mirror();
        const lamp = try live.lampAt(place, .{ 1, 0.6, 0.3 }, 1);
        // The first picture's knows of no light, and the next one of what there is.
        var step: usize = 0;
        var after: usize = 0;
        while (step < 3000 and after < 200) : (step += 1) {
            live.world.getComponentMut(lamp, components.LightComponent).?.intensity = 1 + 0.2 * @sin(@as(f32, @floatFromInt(step)));
            try live.frames(1);
            if (live.renderer.probe_captures_total >= 2) after += 1;
        }
        const taken = live.renderer.probe_captures_total;
        const then = try live.shown();
        defer allocator.free(then);
        const right = try live.right();
        defer allocator.free(right);
        lab.say("follow a reflection, a flicker {s}: {d} captures in {d} pictures, {d:.2} off\n", .{ name, taken, step, apart(then, right) });
        if (lab.wants("follow")) try lab.showPictures(name, width, height, &.{ then, right });
        try testing.expectEqual(@as(u32, 2), taken);
        try testing.expect(apart(then, right) < 3);
    }
}

test "light_follow: a door that opened is open in what mirrors the room" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try live.furnished();
    try live.daylight(.low);
    try live.mirror();
    // It closes the one window.
    const door = try live.build(.{ 1.9, 0.8, 5.2 }, .{ 4.1, 2.4, 5.3 }, brown);
    try live.rest();
    try live.frames(4);
    const closed = try live.shown();
    defer allocator.free(closed);
    const before = live.renderer.probe_captures_total;
    // Up, in a second. Nobody waits for six pictures more while something moves.
    for (0..60) |_| {
        live.world.getComponentMut(door, Transform).?.position[1] += 0.05;
        try live.frames(1);
    }
    try testing.expectEqual(before, live.renderer.probe_captures_total);
    try live.rest();
    try live.frames(4);
    const taken = live.renderer.probe_captures_total - before;
    const open = try live.shown();
    defer allocator.free(open);
    const right = try live.right();
    defer allocator.free(right);
    lab.say("follow a door: {d} captures after it, {d:.2} off, {d:.2} from where it was closed\n", .{ taken, apart(open, right), apart(open, closed) });
    if (lab.wants("follow")) try lab.showPictures("a door in a mirror", width, height, &.{ closed, open, right });
    try testing.expect(taken >= 1 and taken <= 2);
    try testing.expect(apart(open, right) < 3);
}

test "light_follow: a hole dug into a cave lets the daylight in, and filled again it is dark in there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const cave = try Cave.init(.medium);
    defer cave.deinit();
    const live = cave.live;
    try live.rest();
    const closed = try live.shown();
    defer allocator.free(closed);

    try cave.open();
    const dug = try followed(live, "a hole dug into a cave", 60);
    const open = try live.shown();
    defer allocator.free(open);
    try cave.shut();
    const filled = try followed(live, "the hole filled again", 60);
    const end = try live.shown();
    defer allocator.free(end);

    var bright: [3]f64 = undefined;
    for ([_][]const u8{ closed, open, end }, &bright) |picture, *mean| {
        var sum: f64 = 0;
        for (0..picture.len / 4) |pixel| sum += @floatFromInt(std.mem.max(u8, picture[pixel * 4 ..][0..3]));
        mean.* = sum / @as(f64, @floatFromInt(picture.len / 4));
    }
    lab.say("follow a cave: {d:.2} bright, {d:.2} with a hole, {d:.2} once it is filled\n", .{ bright[0], bright[1], bright[2] });
    try testing.expect(bright[0] < 2 and bright[2] < 2);
    try testing.expect(bright[1] > 30);
    // The finest probes stay around the camera while the ground there is made anew, and what
    // the rock pushed aside stands in its own place once it is gone.
    try testing.expect(dug[1] < 3 and filled[1] < 2);
}

/// How far what a window at rest shows is from a still, and from `another` picture.
fn fromStill(live: *Live, name: []const u8, another: ?[]const u8) !f64 {
    try live.rest();
    const end = try live.shown();
    defer allocator.free(end);
    const right = try live.right();
    defer allocator.free(right);
    const other = another orelse right;
    lab.say("follow {s}: at rest {d:.2} off, {d:.1} in the worst square, and {d:.2} from the other\n", .{ name, apart(end, right), worstSquare(end, right), apart(end, other) });
    if (lab.wants("follow")) try lab.showPictures(name, width, height, &.{ end, right, other });
    return @max(apart(end, right), apart(end, other));
}

test "light_follow: a tunnel dug bit by bit, and ground that comes and goes, look as if they had always been so" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const cave = try Cave.init(.medium);
    defer cave.deinit();
    const live = cave.live;
    // From the back of the cave towards where somebody digs.
    live.from = .lookingAt(math.vec3(5.4, 1.7, 4.4), math.vec3(-2, 1.2, 1.8));
    try cave.open();
    try live.rest();
    const Tunnel = struct {
        const pieces = 7;

        fn dig(of: Cave, piece: usize) !void {
            const near = -@as(f32, @floatFromInt(piece)) * 0.8;
            try of.change(.dig, .{ near - 0.9, 0, 0.9 }, .{ near + 0.1, 2.4, 2.7 });
        }
    };
    for (0..Tunnel.pieces) |piece| {
        try Tunnel.dig(cave, piece);
        try live.frames(9);
    }
    const tunnel = try fromStill(live, "a tunnel dug bit by bit", null);
    const dug = try live.shown();
    defer allocator.free(dug);

    // What a match that rolls back does: the shaft is shut and open again, picture by picture.
    for (0..6) |turn| {
        try if (turn % 2 == 0) cave.shut() else cave.open();
        try live.frames(1 + turn % 3);
    }
    const back = try fromStill(live, "ground that came and went", dug);

    // The same ground from a save.
    const loaded = try Cave.init(.medium);
    defer loaded.deinit();
    try loaded.open();
    for (0..Tunnel.pieces) |piece| try Tunnel.dig(loaded, piece);
    loaded.live.from = live.from;
    const saved = try fromStill(loaded.live, "a tunnel from a save", dug);
    try testing.expect(tunnel < 3 and back < 3 and saved < 3);
}

test "light_follow: a block that was pushed through a room leaves its light as it was" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        const live = try Live.init();
        defer live.deinit();
        try live.furnished();
        try live.daylight(quality);
        try live.rest();
        const before = try live.shown();
        defer allocator.free(before);
        // Two probes high and wide, from one end of the room to where it stays a while.
        const block = try live.stand("cube", .{ .position = math.vec3(0.7, 0.75, 3.8), .rotation = Transform.ident.rotation, .scale = math.vec3(1.2, 1.5, 1.2) }, grey(0.6));
        for (0..20) |step| {
            live.world.getComponentMut(block, Transform).?.position[0] = 0.7 + 0.1 * @as(f32, @floatFromInt(step));
            try live.frames(2);
        }
        var name: [64]u8 = undefined;
        const there = try fromStill(live, try std.fmt.bufPrint(&name, "a block that came, {s}", .{@tagName(quality)}), null);
        live.world.destroyEntity(block);
        const gone = try fromStill(live, try std.fmt.bufPrint(&name, "a block that went, {s}", .{@tagName(quality)}), before);
        try testing.expect(there < 3 and gone < 2);
    }
}

/// How far off a room is at eleven o'clock, when three hours went by in a few seconds: 60 pictures later
/// and at rest. The probes' rays go on from their round number `turned` as the day begins.
fn fastDay(quality: Quality, turned: u16) ![2]f64 {
    const live = try Live.init();
    defer live.deinit();
    try live.morning();
    try live.daylight(quality);
    const sun = live.world.entitiesWith(components.LightComponent)[0];
    live.world.getComponentMut(sun, components.LightComponent).?.intensity = 12;
    const sky = live.world.entitiesWith(components.Environment)[0];
    live.world.getComponentMut(sky, components.Environment).?.sky = .atmosphere;
    live.world.getComponentMut(sky, components.Environment).?.sun_tilt = 25;
    live.world.getComponentMut(sky, components.Environment).?.time_of_day = 8;
    try live.rest();
    for (live.renderer.bounced.live.?.probes.pairs) |*pair| pair.turn +%= turned;
    for (0..450) |step| {
        live.world.getComponentMut(sky, components.Environment).?.time_of_day = 8 + 3 * @as(f32, @floatFromInt(step + 1)) / 450;
        try live.frames(1);
    }
    var name: [64]u8 = undefined;
    return followed(live, try std.fmt.bufPrint(&name, "from 8 to 11, {s}, from round {d} on", .{ @tagName(quality), turned }), 60);
}

test "light_follow: three hours that pass in a few seconds leave a room as it is at their end" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (both) |quality| {
        if (quality != .medium and !lab.wants("follow")) continue;
        // One day is up to 0.4 better or worse than the next, by which rays it had: the mean of six.
        const days = 6;
        var off: f64 = 0;
        for (0..days) |start| off += (try fastDay(quality, @intCast(start * 331)))[1] / days;
        lab.say("follow from 8 to 11, {s}: at rest {d:.2} off on average\n", .{ @tagName(quality), off });
        errdefer std.debug.print("from 8 to 11, {s}: {d:.2} off on average\n", .{ @tagName(quality), off });
        // 4.5 while what the probes knew of eight o'clock still counted, and 2.5 while what
        // they knew of ten did.
        try testing.expect(off < 2);
    }
}

/// A small closed room with a lamp, at the lowest quality and with few rounds: what a card made of
/// software does in seconds.
fn small(live: *Live) !Entity {
    live.renderer.bounced.rounds = 12;
    try live.daylight(.low);
    _ = try live.cellar(grey(0.8), brown, true);
    return live.lampAt(.{ 3, 2.4, 2.5 }, .{ 1, 0.9, 0.7 }, 8);
}

test "light_follow: a level without an Environment after one with bounced light goes on being drawn" {
    const live = try Live.init();
    defer live.deinit();
    _ = try small(live);
    try live.frames(3);
    const errors = gpu_errors.count();
    const dropped = gpu_errors.droppedSubmits();
    const sky = live.world.entitiesWith(components.Environment)[0];
    live.world.destroyEntity(sky);
    try live.frames(3);
    const soon = try live.shown();
    defer allocator.free(soon);
    try testing.expectEqual(errors, gpu_errors.count());
    // Until its memory is given back, and a little on.
    for (0..320) |_| {
        try live.frames(1);
        if (gpu_errors.count() != errors) break;
    }
    try testing.expect(live.renderer.bounced.live == null);
    const late = try live.shown();
    defer allocator.free(late);
    try testing.expectEqual(errors, gpu_errors.count());
    try testing.expectEqual(dropped, gpu_errors.droppedSubmits());
    try testing.expect(apart(soon, late) < 0.5);
}

test "light_follow: a window without an Environment goes on after a picture that was measured with bounced light" {
    const live = try Live.init();
    defer live.deinit();
    const measured = try Live.init();
    defer measured.deinit();
    _ = try small(measured);
    _ = try live.cellar(grey(0.8), brown, true);
    _ = try live.lampAt(.{ 3, 2.4, 2.5 }, .{ 1, 0.9, 0.7 }, 8);
    live.renderer.bounced.rounds = 12;
    try live.frames(2);
    const before = try live.shown();
    defer allocator.free(before);
    const errors = gpu_errors.count();
    live.renderer.measured = true;
    for (0..2) |_| try live.renderer.render(&measured.world, measured.from.camera(), &live.target, 0);
    live.renderer.measured = false;
    live.renderer.bounced.endMeasuring(&live.renderer.pipeline);
    try live.frames(2);
    const after = try live.shown();
    defer allocator.free(after);
    try testing.expectEqual(errors, gpu_errors.count());
    try testing.expect(apart(before, after) < 0.5);
}

test "light_follow: twenty flashes a second light a dark room, and leave it as dark as it was" {
    const live = try Live.init();
    defer live.deinit();
    try live.daylight(.low);
    _ = try live.cellar(grey(0.8), brown, true);
    const lamp = try live.lampAt(.{ 3, 1.4, 2.5 }, .{ 1, 0.7, 0.4 }, 0);
    // A little light of its own: in a black room all is right.
    _ = try live.lampAt(.{ 5.2, 2.6, 0.6 }, .{ 1, 0.6, 0.3 }, 0.4);
    try live.rest();
    const dark = try live.shown();
    defer allocator.free(dark);
    live.world.getComponentMut(lamp, components.LightComponent).?.intensity = 20;
    const lit = try live.right();
    defer allocator.free(lit);
    var least: f64 = 1000;
    var most: f64 = 0;
    // One picture of light and two without, as a gun does at 60 pictures a second.
    for (0..45) |picture| {
        live.world.getComponentMut(lamp, components.LightComponent).?.intensity = if (picture % 3 == 0) 20 else 0;
        try live.frames(1);
        if (picture < 24 or picture % 3 == 0) continue;
        const now = try live.shown();
        defer allocator.free(now);
        const off = apart(now, dark);
        least = @min(least, off);
        most = @max(most, off);
    }
    live.world.getComponentMut(lamp, components.LightComponent).?.intensity = 0;
    try live.frames(30);
    const soon = try live.shown();
    defer allocator.free(soon);
    try live.rest();
    const end = try live.shown();
    defer allocator.free(end);
    lab.say("follow flashes: all of it is {d:.2}; between two shots {d:.2} to {d:.2}; half a second after the last {d:.2}, at rest {d:.2}\n", .{ apart(lit, dark), least, most, apart(soon, dark), apart(end, dark) });
    try testing.expect(most < apart(lit, dark));
    // Half a second later hardly any of it is left, and at rest none.
    try testing.expect(apart(soon, dark) < 0.1 * apart(lit, dark));
    try testing.expect(apart(end, dark) < 1);
}

const Kind = enum { paint, hides, shows, spawns, goes, lamp_reaches, lamp_is_spot, spot_opens, sky, sky_strength, parent_moves, mesh, panel_glows };

test "light_follow: whatever changes, the light hears of it and ends where a still picture has it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try live.daylight(.low);
    const roof = (try live.cellar(grey(0.7), brown, true)).?;
    const lamp = try live.lampAt(.{ 3, 2.4, 2.5 }, .{ 1, 0.9, 0.7 }, 6);
    const crate = try live.build(.{ 1, 0, 1 }, .{ 2.4, 1.4, 2.4 }, painted(.{ 0.1, 0.2, 0.8 }, 0.8));
    const parent = try live.world.createEntity();
    try live.world.setComponent(parent, Transform, Transform.ident);
    const child = try live.build(.{ 4.2, 0, 0.4 }, .{ 5.6, 1.8, 1.8 }, painted(.{ 0.8, 0.1, 0.1 }, 0.8));
    try live.world.setParent(child, parent);
    var spawned: ?Entity = null;
    try live.rest();
    var failed: usize = 0;
    for (std.enums.values(Kind)) |kind| {
        const before = try live.shown();
        defer allocator.free(before);
        const light = live.world.getComponentMut(lamp, components.LightComponent).?;
        switch (kind) {
            .paint => live.world.getComponentMut(crate, components.MaterialComponent).?.base_color = .{ 0.9, 0.9, 0.1, 1 },
            .hides => live.world.getComponentMut(crate, components.MeshRenderer).?.visible = false,
            .shows => live.world.getComponentMut(crate, components.MeshRenderer).?.visible = true,
            .spawns => spawned = try live.build(.{ 2.6, 0.5, 3.2 }, .{ 4.2, 1.6, 4.6 }, painted(.{ 0.1, 0.8, 0.1 }, 0.8)),
            .goes => live.world.destroyEntity(spawned.?),
            .lamp_reaches => light.range = 4,
            .lamp_is_spot => light.kind = .spot,
            .spot_opens => light.outer_cone = light.outer_cone * 0.6,
            .sky => {
                light.kind = .point;
                light.range = 12;
                live.world.destroyEntity(roof);
            },
            .sky_strength => live.world.getComponentMut(live.world.entitiesWith(components.Environment)[0], components.Environment).?.ambient_intensity = 2,
            .parent_moves => live.world.getComponentMut(parent, Transform).?.position = math.vec3(-1.6, 0, 1.4),
            .mesh => live.world.getComponentMut(child, components.MeshRenderer).?.setMesh("sphere"),
            .panel_glows => live.world.getComponentMut(crate, components.MaterialComponent).?.emissive = .{ 4, 1, 0.2, 1 },
        }
        // A mesh is built beside the frames.
        var woke = false;
        for (0..30) |_| {
            try live.frames(1);
            woke = !live.renderer.bounced.live.?.probes.atRest();
            if (woke) break;
        }
        try live.rest();
        const end = try live.shown();
        defer allocator.free(end);
        const right = try live.right();
        defer allocator.free(right);
        lab.say("follow {t}: woke {}, changed the picture by {d:.2}, ends {d:.2} off, its worst square {d:.2}\n", .{ kind, woke, apart(before, end), apart(end, right), worstSquare(end, right) });
        if (!woke or apart(end, right) > 2) failed += 1;
    }
    try testing.expectEqual(0, failed);
}

test "light_follow: what changed while there was no memory to say what is looked at again by every probe" {
    const live = try Live.init();
    defer live.deinit();
    live.renderer.bounced.rounds = 12;
    try live.daylight(.low);
    _ = try live.cellar(grey(0.7), brown, true);
    try live.rest();
    const field = live.renderer.bounced.live.?;
    const Looks = struct {
        /// The most rounds a probe has looked at what is around it without news of another shape.
        fn most(probes: *const light_probes.LightProbes) u32 {
            var out: u32 = 0;
            for (probes.pairs) |*pair| out = @max(out, pair.sights);
            return out;
        }
    };
    try testing.expect(Looks.most(&field.probes) >= 12);
    // As the scene leaves it when its list of changes can't grow.
    field.collector.scene.changed_all = true;
    try live.frames(1);
    try testing.expect(Looks.most(&field.probes) <= 1);
}

test "light_follow: a window rests once its probes have had as many rays as a still's" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try live.daylight(.low);
    _ = try live.cellar(grey(0.7), brown, true);
    try live.rest();
    const probes = &live.renderer.bounced.live.?.probes;
    var learned: usize = 0;
    for (probes.pairs) |*pair| {
        if (pair.needed == 0 or pair.needed < probes.updates) continue;
        learned += 1;
        try testing.expectEqual(light_probes.all_rounds, pair.rounds);
        try testing.expect(pair.late >= light_probes.late_groups);
    }
    lab.say("follow: {d} pairs rest after {d} updates\n", .{ learned, probes.updates });
    try testing.expect(learned > 100);
}

test "light_follow: the light waits for a lamp, for a glow that is gone and for a door, and not for somebody who walks" {
    const live = try Live.init();
    defer live.deinit();
    // More than news leaves of what a probe knows.
    live.renderer.bounced.rounds = 24;
    try live.daylight(.low);
    _ = try live.cellar(grey(0.7), brown, true);
    const lamp = try live.lampAt(.{ 1.5, 2, 1.5 }, .{ 1, 0.8, 0.6 }, 4);
    var glows = grey(0.2);
    glows.emissive = .{ 1, 0.5, 0.2, 1 };
    glows.emissive_strength = 6;
    const ember = try live.build(.{ 4.4, 0.4, 0.4 }, .{ 5.2, 1.2, 1.2 }, glows);
    const door = try live.build(.{ 2.2, 0, 2.4 }, .{ 3.6, 2, 2.5 }, brown);
    try live.rest();
    const probes = &live.renderer.bounced.live.?.probes;
    const Waits = struct {
        /// Until the light waits for nothing, and has forgotten that it did.
        fn over(it: *Live) !void {
            const known = &it.renderer.bounced.live.?.probes;
            for (0..200) |_| {
                if (known.held == 0 and known.waited == 0 and known.swing == null and known.busy < 0.05) return;
                try it.frames(1);
            }
            return error.WaitsForever;
        }
    };
    try Waits.over(live);

    // A lamp somebody turns up, and a coal that goes out. (Light that only goes is known after a round.)
    live.world.getComponentMut(lamp, components.LightComponent).?.intensity = 12;
    try live.frames(1);
    try testing.expect(probes.held > 0);
    try Waits.over(live);
    live.world.getComponentMut(ember, components.MaterialComponent).?.emissive_strength = 0;
    try live.frames(1);
    try testing.expect(probes.held > 0);
    try Waits.over(live);

    // A door: from its first step on, and until it stands.
    for (0..6) |step| {
        live.world.getComponentMut(door, Transform).?.position[0] += 0.1;
        try live.frames(1);
        try testing.expect(probes.held > 0 and probes.swing != null);
        if (step > 0) try testing.expect(probes.swing.?.moved);
    }
    try Waits.over(live);

    // Once it has begun four times it is no door, but somebody who walks to and fro.
    for (0..6) |walk| {
        for (0..3) |_| {
            live.world.getComponentMut(door, Transform).?.position[0] += if (walk % 2 == 0) -0.1 else 0.1;
            try live.frames(1);
            if (walk >= 4) try testing.expectEqual(@as(u32, 0), probes.held);
        }
        try live.frames(trace_scene.stop_commits + 2);
        try Waits.over(live);
    }
}

test "light_follow: another level and a leap begin with what stands there, and a moved origin is no news" {
    const live = try Live.init();
    defer live.deinit();
    // More than news leaves of what a probe knows.
    const all = 24;
    live.renderer.bounced.rounds = all;
    try live.level(false);
    try live.daylight(.low);
    try live.rest();
    const Now = struct {
        /// The fewest and the most rounds a probe that learned anything has.
        fn rounds(probes: *const light_probes.LightProbes) [2]u16 {
            var out = [2]u16{ std.math.maxInt(u16), 0 };
            for (probes.pairs) |*pair| {
                if (pair.rounds > 0) out[0] = @min(out[0], pair.rounds);
                out[1] = @max(out[1], pair.rounds);
            }
            return out;
        }

        /// How many things rays hear move.
        fn moving(scene: *const trace_scene.TraceScene) usize {
            var count: usize = 0;
            for (scene.instances.items) |*instance| count += @intFromBool(instance.place != .free and instance.moves);
            return count;
        }
    };
    const field = live.renderer.bounced.live.?;
    const scene = &field.collector.scene;
    try testing.expectEqual(@as(u16, all), Now.rounds(&field.probes)[1]);

    // A level read into a new world has the numbers of the last one for its things. One of
    // them has a shape that nobody has built yet.
    live.world.deinit();
    live.world = .init(allocator);
    try live.level(true);
    try live.daylight(.low);
    _ = try live.stand("torus", Transform.ident.translate(math.vec3(3, 1, 2)), brown);
    const lamp = try live.lampAt(.{ 1.5, 2, 1.5 }, .{ 1, 0.8, 0.6 }, 4);
    const carrier = try live.world.createEntity();
    try live.world.setComponent(carrier, components.FloatingOrigin, .{});
    try live.frames(1);
    // All of it is forgotten: what is only news leaves most of what a probe knew.
    try testing.expect(Now.rounds(&field.probes)[1] < all / 2);
    try testing.expectEqual(@as(usize, 0), Now.moving(scene));
    try testing.expectEqual(@as(usize, 0), scene.building());

    // All of it goes along with the origin, the lamp too.
    try live.rest();
    const learned = Now.rounds(&field.probes);
    floating_origin.applyShift(&live.world, .{ 1, 0, 0 }, 512);
    live.world.getComponentMut(carrier, components.FloatingOrigin).?.origin_x += 1;
    live.from.pos[0] -= 512;
    try testing.expectApproxEqAbs(-510.5, live.world.getComponent(lamp, Transform).?.position[0], 0.01);
    try live.frames(1);
    try testing.expectEqual(learned, Now.rounds(&field.probes));
    try testing.expectEqual(@as(u32, 0), field.probes.held);

    // Somebody who takes a crate along to the other end of the world.
    const crate = try live.build(.{ -508, 0.2, 2 }, .{ -507, 1.2, 3 }, brown);
    try live.rest();
    live.world.getComponentMut(crate, Transform).?.position[2] += 200;
    live.from.pos[2] += 200;
    try live.frames(1);
    try testing.expectEqual(@as(usize, 0), Now.moving(scene));
}

/// A shed 5 metres wide, 2.6 high and 10 deep, open in front, on open ground. The sun is on the outside of its
/// back wall.
fn shedAlone(live: *Live) !void {
    const paint = painted(.{ 0.42, 0.4, 0.34 }, 0.95);
    _ = try live.build(.{ -14, -0.3, -16 }, .{ 14, 0, 30 }, painted(.{ 0.45, 0.44, 0.42 }, 0.95));
    _ = try live.build(.{ -2.7, 0, -10.2 }, .{ -2.5, 2.6, 0.2 }, paint);
    _ = try live.build(.{ 2.5, 0, -10.2 }, .{ 2.7, 2.6, 0.2 }, paint);
    _ = try live.build(.{ -2.5, 0, -10.2 }, .{ 2.5, 2.6, -10 }, paint);
    _ = try live.build(.{ -2.7, 2.6, -10.2 }, .{ 2.7, 2.8, 0.2 }, paint);
}

/// Its back wall from so many metres off, always as large in the picture.
fn towardsShed(far: f32) world_renderer.EntityCamera {
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.5, far - 10), math.vec3(0, 1.3, -10));
    view.fov_y = 2 * std.math.atan(1.9 / far);
    view.far = 200;
    return view;
}

/// How light the middle of that wall is, of 255.
fn wallMiddle(pixels: []const u8) f64 {
    var sum: f64 = 0;
    for (48..80) |y| for (60..132) |x| for (pixels[(y * width + x) * 4 ..][0..3]) |channel| {
        sum += @floatFromInt(channel);
    };
    return sum / (32 * 72 * 3);
}

test "light_follow: who walks up to a shed finds its back wall as dark as who stands there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const live = try Live.init();
    defer live.deinit();
    try shedAlone(live);
    try live.daylight(.low);
    const sun = live.world.entitiesWith(components.LightComponent)[0];
    live.world.getComponentMut(sun, Transform).?.* = sunAt(20);
    live.world.getComponentMut(sun, components.LightComponent).?.intensity = 20;
    live.from = towardsShed(34);
    try live.rest();
    var walls: std.ArrayList(f64) = .empty;
    defer walls.deinit(allocator);
    var good = true;
    // At 1.4 metres a second and 60 pictures.
    for (1..1072) |picture| {
        const far = 34 - @as(f32, @floatFromInt(picture)) * 1.4 / 60.0;
        live.from = towardsShed(far);
        try live.frames(1);
        const seen = try live.shown();
        defer allocator.free(seen);
        try walls.append(allocator, wallMiddle(seen));
        if (picture % 171 != 0) continue;
        const right = try live.right();
        defer allocator.free(right);
        const stands = wallMiddle(right);
        const said = "from {d:.0} m the shed's back wall is {d:.1} for who walks, {d:.1} for who stands there\n";
        const told = .{ far, wallMiddle(seen), stands };
        lab.say(said, told);
        // Who walks is a little behind: at 14 metres the level with steps of two metres has just begun to take over.
        if (far < 22 and @abs(wallMiddle(seen) - stands) > 18) {
            std.debug.print(said, told);
            good = false;
        }
    }
    // Nearer than where the level with steps of four metres takes over nothing falls at once, in a third of a second.
    var falls: f64 = 0;
    for (walls.items[600..], walls.items[580 .. walls.items.len - 20]) |now, before| falls = @max(falls, @abs(now - before));
    lab.say("the most it changes in a third of a second: {d:.1}\n", .{falls});
    try testing.expect(good);
    try testing.expect(falls < 15);
}

test "light_follow: a window comes to rest on the light of a still" {
    const Place = enum {
        /// Lit by three tubes alone, which few of a probe's rays meet, each much brighter than all else.
        corridor,
        /// Shut and dark, with walls of 12 cm in the sun.
        hut,
        /// A lamp swings in a closed room for a second and then hangs still.
        swing,
    };
    const View = struct { place: Place, quality: Quality, eye: [3]f32, at: [3]f32 };
    var off: [3]f64 = @splat(0);
    var lean: [3]f64 = @splat(0);
    var views: [3]f64 = @splat(0);
    var last: ?Place = null;
    var live: ?*Live = null;
    defer if (live) |held| held.deinit();
    for ([_]View{
        .{ .place = .corridor, .quality = .high, .eye = .{ 1.1, 1.5, 15.5 }, .at = .{ 1.1, 1, 4 } },
        .{ .place = .corridor, .quality = .high, .eye = .{ 1.8, 1.6, 9 }, .at = .{ 0.2, 0.2, 4 } },
        .{ .place = .corridor, .quality = .high, .eye = .{ 0.4, 1.2, 1 }, .at = .{ 1.8, 1, 8 } },
        .{ .place = .hut, .quality = .low, .eye = .{ 3.5, 1.6, 0.5 }, .at = .{ 1.4, 1.1, 3.8 } },
        .{ .place = .swing, .quality = .medium, .eye = .{ 5.4, 1.7, 4.4 }, .at = .{ 0.8, 1, 0.6 } },
        .{ .place = .swing, .quality = .medium, .eye = .{ 0.6, 1.2, 0.8 }, .at = .{ 5, 0.4, 4.5 } },
    }) |view| {
        if (last != view.place) {
            if (live) |held| held.deinit();
            live = null;
            live = try Live.init();
            last = view.place;
        }
        const now = live.?;
        const fresh = now.world.entitiesWith(components.Environment).len == 0;
        now.from = .lookingAt(math.vec3(view.eye[0], view.eye[1], view.eye[2]), math.vec3(view.at[0], view.at[1], view.at[2]));
        if (fresh) switch (view.place) {
            .corridor => {
                const plaster = painted(.{ 0.75, 0.78, 0.75 }, 0.9);
                _ = try now.build(.{ -0.25, -0.25, -0.25 }, .{ 2.45, 0, 16.25 }, painted(.{ 0.25, 0.26, 0.28 }, 0.6));
                _ = try now.build(.{ -0.25, 2.5, -0.25 }, .{ 2.45, 2.75, 16.25 }, plaster);
                _ = try now.build(.{ -0.25, 0, -0.25 }, .{ 0, 2.5, 16.25 }, plaster);
                _ = try now.build(.{ 2.2, 0, -0.25 }, .{ 2.45, 2.5, 16.25 }, plaster);
                _ = try now.build(.{ 0, 0, -0.25 }, .{ 2.2, 2.5, 0 }, plaster);
                _ = try now.build(.{ 0, 0, 16 }, .{ 2.2, 2.5, 16.25 }, plaster);
                for ([_]f32{ 4.3, 9.3, 14.3 }) |along| {
                    var glows = painted(.{ 1, 1, 1 }, 0.5);
                    glows.emissive = .{ 1, 1, 1, 1 };
                    glows.emissive_strength = 12;
                    _ = try now.build(.{ 1.04, 2.435, along - 0.6 }, .{ 1.16, 2.485, along + 0.6 }, glows);
                }
                try now.daylight(view.quality);
            },
            .hut => {
                try now.hut();
                try now.daylight(view.quality);
            },
            .swing => {
                _ = try now.cellar(grey(0.8), brown, true);
                try now.daylight(view.quality);
                const lamp = try now.lampAt(.{ 3, 2.2, 2.5 }, .{ 1, 0.85, 0.6 }, 6);
                try now.frames(30);
                for (0..60) |frame| {
                    const turned = @as(f32, @floatFromInt(frame)) * 0.2;
                    now.world.getComponentMut(lamp, Transform).?.position = math.vec4(3 + 0.8 * @sin(turned), 2.4 - 0.3 * @abs(@cos(turned)), 2.5, 1);
                    try now.frames(1);
                }
            },
        };
        try now.rest();
        const shown = try now.shown();
        defer allocator.free(shown);
        const right = try now.right();
        defer allocator.free(right);
        const worst = worstSquare(shown, right);
        const more = lighter(shown, right);
        lab.say("window at rest: {t} {t} {d:.2} off a still, {d:.2} lighter, {d:.1} in the worst square\n", .{ view.place, view.quality, apart(shown, right), more, worst });
        lean[@backingInt(view.place)] += more;
        views[@backingInt(view.place)] += 1;
        off[@backingInt(view.place)] = @max(off[@backingInt(view.place)], worst);
    }
    // Light that takes many small steps loses nothing on its way: no scene is darker than its still.
    for (lean, views) |sum, count| try testing.expect(@abs(sum / count) < 1);
    // By chance two stills of the corridor are up to 15 apart in a square, by which of their rays met the tubes.
    try testing.expect(off[@backingInt(Place.corridor)] < 16);
    try testing.expect(off[@backingInt(Place.hut)] < 6 and off[@backingInt(Place.swing)] < 6);
}

/// How bright the picture is so many metres to both sides of its middle and 10 cm up and down, on a
/// wall that lies `away` from the camera.
fn brightBeside(picture: []const u8, away: f32, fov_y: f32, beside: [2]f32) f64 {
    const scale = height / 2 / @tan(fov_y / 2) / away;
    var sum: f64 = 0;
    var count: f64 = 0;
    for (0..height) |down| for (0..width) |along| {
        const x = @abs(@as(f32, @floatFromInt(along)) + 0.5 - width / 2) / scale;
        const y = @abs(@as(f32, @floatFromInt(down)) + 0.5 - height / 2) / scale;
        if (y > 0.1 or x < beside[0] or x > beside[1]) continue;
        for (picture[(down * width + along) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
        count += 3;
    };
    return sum / count;
}

/// What becomes of the brightness of a place while the camera comes nearer.
const Approach = struct {
    first: f64 = 0,
    last: f64 = 0,
    /// The largest change from one picture to the next, as a part of what it was, and how far away.
    most: f64 = 0,
    where: f32 = 0,

    /// Straight up to `place` at 1.4 metres a second, from a rest at `starts` metres.
    fn walk(now: *Live, place: math.Vec, starts: f32, ends: f32, bright: *const fn ([]const u8, f32, f32) f64) !Approach {
        var seen: Approach = .{};
        now.from = .lookingAt(place + math.vec3(0, 0, starts), place);
        now.from.fov_y = math.toRadians(24.0);
        try now.rest();
        const pictures: usize = @trunc((starts - ends) * 60.0 / 1.4);
        for (0..pictures + 1) |at| {
            const away = starts - @as(f32, @floatFromInt(at)) * 1.4 / 60.0;
            now.from.pos = place + math.vec3(0, 0, away);
            if (at > 0) try now.frames(1);
            const picture = try now.shown();
            defer allocator.free(picture);
            const is = bright(picture, away, now.from.fov_y);
            if (at == 0) seen.first = is else if (@abs(is / seen.last - 1) > seen.most) {
                seen.most = @abs(is / seen.last - 1);
                seen.where = away;
            }
            seen.last = is;
        }
        return seen;
    }
};

test "light_follow: a recess in a wall grows dark bit by bit as one walks up to it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Only the finest probes know of what is as small as that. Theirs surely see it and those of the
    // next level don't: with all of them in one sum its back was dark from one picture to the next.
    const deep = 0.4;
    const beside = struct {
        /// The back of the recess against the wall it is in.
        fn share(picture: []const u8, away: f32, fov_y: f32) f64 {
            return brightBeside(picture, away + deep, fov_y, .{ 0, 0.1 }) / brightBeside(picture, away, fov_y, .{ 0.35, 0.55 });
        }
    };
    var evenly = true;
    for ([_]Quality{ .medium, .high }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        const plaster = painted(.{ 0.82, 0.8, 0.76 }, 0.95);
        // A wall with the sun behind it, and a recess of 40 cm on every side in it.
        _ = try now.build(.{ -16, -0.3, -18 }, .{ 16, 0, 28 }, painted(.{ 0.45, 0.44, 0.42 }, 0.95));
        _ = try now.build(.{ -5, 0, -11 }, .{ 5, 4, -10 - deep }, plaster);
        _ = try now.build(.{ -5, 0, -10 - deep }, .{ -3.4, 4, -10 }, plaster);
        _ = try now.build(.{ -3, 0, -10 - deep }, .{ 5, 4, -10 }, plaster);
        _ = try now.build(.{ -3.4, 0, -10 - deep }, .{ -3, 0.8, -10 }, plaster);
        _ = try now.build(.{ -3.4, 1.2, -10 - deep }, .{ -3, 4, -10 }, plaster);
        try now.daylight(quality);
        const seen = try Approach.walk(now, math.vec3(-3.2, 1, -10), 8, 3, beside.share);
        lab.say("recess {t}: {d:.3} of the wall beside it from 8 m, {d:.3} from 3 m; {d:.3} of that at most in a picture, {d:.2} m away\n", .{ quality, seen.first, seen.last, seen.most, seen.where });
        // It does grow dark, or this would say nothing.
        evenly = evenly and seen.last < seen.first - 0.04 and seen.most < 0.04;
    }
    try testing.expect(evenly);
}

test "light_follow: the back wall of a shed grows dark bit by bit as one comes from afar" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The coarsest probes stand eight metres apart, none of them in the shed. They have less to say than
    // those of the next level, which know of the shed, and yet it isn't gone in a single picture.
    const now = try Live.init();
    defer now.deinit();
    const boards = painted(.{ 0.42, 0.4, 0.34 }, 0.95);
    _ = try now.build(.{ -14, -0.3, -16 }, .{ 14, 0, 28 }, painted(.{ 0.45, 0.44, 0.42 }, 0.95));
    _ = try now.build(.{ -2.7, 0, -10.2 }, .{ -2.5, 2.6, 0.2 }, boards);
    _ = try now.build(.{ 2.5, 0, -10.2 }, .{ 2.7, 2.6, 0.2 }, boards);
    _ = try now.build(.{ -2.5, 0, -10.2 }, .{ 2.5, 2.6, -10 }, boards);
    _ = try now.build(.{ -2.7, 2.6, -10.2 }, .{ 2.7, 2.8, 0.2 }, boards);
    try now.daylight(.low);
    const back = struct {
        fn bright(picture: []const u8, away: f32, fov_y: f32) f64 {
            return brightBeside(picture, away, fov_y, .{ 0, 1.2 });
        }
    };
    const seen = try Approach.walk(now, math.vec3(0, 1.3, -10), 28.5, 22.5, back.bright);
    lab.say("shed low: {d:.1} from 28.5 m, {d:.1} from 22.5 m; {d:.3} of that at most in a picture, {d:.2} m away\n", .{ seen.first, seen.last, seen.most, seen.where });
    try testing.expect(seen.last < 0.8 * seen.first and seen.most < 0.05);
}

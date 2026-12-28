//! **Air that light shines through, drawn** (docs/RENDERING.md), measured in
//! pixels on the headless renderer: a window's light hangs in the air, off
//! costs and changes nothing, one picture is what a window settles at, two
//! views never touch each other's history, nothing trails, everything drawn
//! stands in the same fog, and what a scene or a card can do wrong does not
//! break the frame.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const compare = @import("../image/compare.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const numbers = @import("../environment/air.zig");
const gpu_errors = @import("gpu_errors.zig");
const particles = @import("../particles/particles.zig");
const crowd = @import("../crowd/crowd.zig");
const height_map = @import("../terrain/height_map.zig");

const allocator = std.testing.allocator;
const width: u32 = 192;
const height: u32 = 108;
const Environment = components.Environment;
const EntityCamera = world_renderer.EntityCamera;

/// A black scene, so that all the light in a picture is the air's.
const black_air = Environment{
    .sky = .color,
    .sky_color = .{ 0, 0, 0, 1 },
    .ambient_intensity = 0,
    .reflection_intensity = 0,
    .air = true,
    .air_density = 0.05,
    .air_distance = 40,
};

/// A world, a renderer and a window's target, drawn frame after frame.
const Stage = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,
    world: World,
    target: world_renderer.ColorTarget,
    view: EntityCamera,
    sky: Entity,
    /// `auto` is `high` on a card of its own and `low` elsewhere: a test of what only one of the two does says which.
    quality: numbers.Quality = .auto,
    time: f32 = 0,

    fn init(described: Environment) !Stage {
        const device = headless.sharedDevice() catch |err| {
            std.debug.print("no GPU ({s}); skipping an air render test\n", .{@errorName(err)});
            return error.SkipZigTest;
        };
        var world = World.init(allocator);
        errdefer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, Environment, described);
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        errdefer renderer.deinit();
        var view = EntityCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, 2, 0));
        view.far = 200;
        return .{
            .device = device,
            .renderer = renderer,
            .world = world,
            .target = try .create(device.device, width, height),
            .view = view,
            .sky = sky,
        };
    }

    fn deinit(self: *Stage) void {
        self.target.deinit();
        self.renderer.deinit();
        self.world.deinit();
    }

    fn settings(self: *Stage) *Environment {
        return self.world.getComponentMut(self.sky, Environment).?;
    }

    fn block(self: *Stage, at: [3]f32, size: [3]f32, material: []const u8) !Entity {
        const entity = try self.world.createNamedEntity("Block");
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        renderer.setMaterial(material);
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withScaleVec(math.vec3(size[0], size[1], size[2])));
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    fn light(self: *Stage, at: [3]f32, component: components.LightComponent) !Entity {
        const entity = try self.world.createNamedEntity("Light");
        // Straight down, for the kinds that point somewhere.
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])).withRotation(math.vec3(1, 0, 0), math.toRadians(-90)));
        try self.world.setComponent(entity, components.LightComponent, component);
        return entity;
    }

    fn volume(self: *Stage, at: [3]f32, component: components.FogVolume) !Entity {
        const entity = try self.world.createNamedEntity("Fog");
        try self.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(at[0], at[1], at[2])));
        try self.world.setComponent(entity, components.FogVolume, component);
        return entity;
    }

    /// `count` frames of the window, a sixtieth of a second each.
    fn frames(self: *Stage, count: u32) !void {
        for (0..count) |_| {
            try self.renderer.renderWithSettings(&self.world, self.view.camera(), &self.target, self.time, .{ .air_quality = self.quality });
            self.time += 1.0 / 60.0;
        }
    }

    /// What the window shows. Caller frees.
    fn shown(self: *Stage) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    /// One picture taken by itself. Caller frees.
    fn picture(self: *Stage) ![]u8 {
        return headless.renderToPixels(allocator, &self.renderer, self.device.instance, &self.world, self.view.camera(), width, height, self.time, null);
    }

    fn air(self: *Stage) ?*@import("air.zig").Air {
        return if (self.renderer.air) |*state| &state.air else null;
    }

    /// `door` goes from before the light: which share of what that changes is missing a third of a second later.
    fn opens(self: *Stage, door: Entity) !f64 {
        const shut = try self.shown();
        defer allocator.free(shut);
        self.world.getComponentMut(door, Transform).?.position = math.vec3(0, 0, 300);
        try self.frames(20);
        const opened = try self.shown();
        defer allocator.free(opened);
        try self.frames(200);
        const rest = try self.shown();
        defer allocator.free(rest);
        const change = difference(shut, rest);
        const missing = difference(opened, rest) / change;
        std.debug.print("air behind a door: {d:.1} of 255 when it opened, {d:.1} % missing a third of a second later\n", .{ change, missing * 100 });
        try std.testing.expect(change > 1);
        return missing;
    }

    /// How much the picture changes from frame to frame between two columns, for each pair of `columns`, while
    /// `what` stands turned by `turn` upright and trembles a little about `axis`, or doesn't.
    fn grain(self: *Stage, what: Entity, axis: ?[3]f32, turn: f32, comptime columns: []const [2]u32) ![columns.len]f64 {
        var out: [columns.len]f64 = @splat(0);
        const upright = math.quatFromAxisAngle(math.vec3(0, 1, 0), turn);
        self.world.getComponentMut(what, Transform).?.rotation = upright;
        // At `high` this air keeps nothing from one frame to the next, so there is nothing to wait for.
        const settles = self.quality != .high;
        try self.frames(if (settles) 260 else 10);
        var before: ?[]u8 = null;
        defer if (before) |pixels| allocator.free(pixels);
        // The air knows it for a second before it lets go of what moves nowhere.
        const count: usize = if (settles) 50 else 19;
        for (0..count) |index| {
            if (axis) |about| {
                const by: f32 = if (index % 2 == 0) 0.0005 else 0;
                self.world.getComponentMut(what, Transform).?.rotation = math.qmul(upright, math.quatFromAxisAngle(math.vec3(about[0], about[1], about[2]), by));
            }
            try self.frames(1);
            if (index + 9 < count) continue;
            const now = try self.shown();
            if (before) |pixels| {
                for (&out, columns) |*sum, between| sum.* += differenceIn(pixels, now, between[0], between[1]) / 8;
                allocator.free(pixels);
            }
            before = now;
        }
        return out;
    }

    /// A closed black room whose roof has a slit on the right, under a sun
    /// that stands straight above.
    fn slitRoom(self: *Stage) !void {
        _ = try self.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 6, .shadow_distance = 40, .shadow_cascades = 2 });
        _ = try self.block(.{ -14, 6, 0 }, .{ 32, 0.5, 40 }, "#000000");
        _ = try self.block(.{ 19.5, 6, 0 }, .{ 32, 0.5, 40 }, "#000000");
        _ = try self.block(.{ 0, 0, -12 }, .{ 60, 14, 1 }, "#000000");
        _ = try self.block(.{ 0, 0, 12 }, .{ 60, 14, 1 }, "#000000");
        _ = try self.block(.{ 14, 0, 0 }, .{ 1, 14, 40 }, "#000000");
        _ = try self.block(.{ -14, 0, 0 }, .{ 1, 14, 40 }, "#000000");
        _ = try self.block(.{ 0, -0.5, 0 }, .{ 60, 1, 60 }, "#000000");
    }
};

/// The mean of a rectangle's three channels, 0 to 255.
fn brightness(pixels: []const u8, x0: u32, y0: u32, w: u32, h: u32) f64 {
    const color = mean(pixels, x0, y0, w, h);
    return (color[0] + color[1] + color[2]) / 3;
}

fn mean(pixels: []const u8, x0: u32, y0: u32, w: u32, h: u32) [3]f64 {
    var sum: [3]f64 = @splat(0);
    for (y0..y0 + h) |y| for (x0..x0 + w) |x| {
        for (0..3) |channel| sum[channel] += @floatFromInt(pixels[(y * width + x) * 4 + channel]);
    };
    const count: f64 = @floatFromInt(w * h);
    return .{ sum[0] / count, sum[1] / count, sum[2] / count };
}

fn whole(pixels: []const u8) f64 {
    return brightness(pixels, 0, 0, width, height);
}

/// The brightest channel of a picture.
fn brightest(pixels: []const u8) u8 {
    var most: u8 = 0;
    for (pixels, 0..) |value, index| if (index % 4 != 3) {
        most = @max(most, value);
    };
    return most;
}

/// The widest step between the picture's top left pixel and any other.
fn unevenness(pixels: []const u8) u8 {
    var most: u8 = 0;
    for (pixels, 0..) |value, index| {
        const first = pixels[index % 4];
        most = @max(most, @max(value, first) - @min(value, first));
    }
    return most;
}

/// The mean step between two pictures' channels, 0 to 255.
fn difference(one: []const u8, other: []const u8) f64 {
    var sum: f64 = 0;
    for (one, other) |a, b| sum += @floatFromInt(@max(a, b) - @min(a, b));
    return sum / @as(f64, @floatFromInt(one.len / 4 * 3));
}

/// The same in the columns `from` up to `to` alone.
fn differenceIn(one: []const u8, other: []const u8, from: u32, to: u32) f64 {
    var sum: f64 = 0;
    for (0..height) |y| for (from..to) |x| for (0..3) |channel| {
        const at = (y * width + x) * 4 + channel;
        sum += @floatFromInt(@max(one[at], other[at]) - @min(one[at], other[at]));
    };
    return sum / @as(f64, @floatFromInt((to - from) * height * 3));
}

test "light through a slit hangs in the air, and the roof's shadow stays dark" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    const shaft = try stage.picture();
    defer allocator.free(shaft);
    // The slit is 2 to 3.5 metres to the right of the camera.
    const lit = brightness(shaft, 128, 40, 14, 30);
    const shaded = brightness(shaft, 20, 40, 40, 30);
    std.debug.print("air shaft: lit {d:.1}, shaded {d:.1}\n", .{ lit, shaded });
    try std.testing.expect(lit > 25);
    try std.testing.expect(lit > shaded * 5);
}

test "walking on, light hangs in the air under its slit while the sun's kept map goes round" {
    var stages = [_]Stage{ try .init(black_air), undefined };
    defer stages[0].deinit();
    stages[1] = try .init(black_air);
    defer stages[1].deinit();
    // The other one draws the sun's maps anew, fitted to each frame's camera.
    stages[1].renderer.keep_shadow_maps = false;
    var pictures: [2][]u8 = undefined;
    for (&stages, &pictures) |*stage, *picture| {
        try stage.slitRoom();
        for (0..40) |step| {
            const along = @as(f32, @floatFromInt(@min(step, 30))) * 0.15;
            stage.view = .lookingAt(math.vec3(along - 3, 2, 8), math.vec3(along - 3, 2, 0));
            stage.view.far = 200;
            try stage.frames(1);
        }
        picture.* = try stage.shown();
    }
    defer for (pictures) |picture| allocator.free(picture);
    // Its window has moved: the first corner is no longer the layer's.
    const window = stages[0].renderer.shadow_maps.windows[0];
    try std.testing.expect(window.x0 != 0 or window.y0 != 0);
    const apart = difference(pictures[0], pictures[1]);
    std.debug.print("air under a kept map: {d:.2} from maps drawn anew, the air itself {d:.1}\n", .{ apart, whole(pictures[1]) });
    try std.testing.expect(whole(pictures[1]) > 2);
    try std.testing.expect(apart < 0.5);
}

test "even fog holds no bright speck, however far from the middle of the world the camera stands" {
    var described = black_air;
    described.air_height = 5000;
    var stage = try Stage.init(described);
    defer stage.deinit();
    _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
    for ([_]f32{ 200, 1000, 60_000 }) |far| {
        stage.view.far = far;
        stage.view.pos = math.vec3(0, 2, 8);
        const near_zero = try stage.picture();
        defer allocator.free(near_zero);
        try std.testing.expect(whole(near_zero) > 10);
        // At the first two the point a cell looks at falls on the camera itself
        // in one of about a thousand samples, in 32 bits.
        for ([_][3]f32{ .{ -512, 1030, 1044 }, .{ 2100, 1100, 2100 }, .{ 100, 2, 100 } }) |eye| {
            stage.view.pos = math.vec3(eye[0], eye[1], eye[2]);
            const away = try stage.picture();
            defer allocator.free(away);
            var most: u8 = 0;
            var specks: u32 = 0;
            for (near_zero, away) |one, other| {
                const step = @max(one, other) - @min(one, other);
                most = @max(most, step);
                specks += @intFromBool(step > 12);
            }
            std.debug.print("even fog {any}, far {d}: at most {d} apart, {d} bytes of specks\n", .{ eye, far, most, specks });
            try std.testing.expectEqual(@as(u32, 0), specks);
        }
    }
}

test "a lamp makes a cone in the air, and its own shadow in it" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    _ = try stage.light(.{ 0, 5, 0 }, .{ .kind = .spot, .intensity = 60, .range = 8, .inner_cone = 15, .outer_cone = 25 });
    const open = try stage.picture();
    defer allocator.free(open);
    // A plate right under the lamp: no light below it.
    _ = try stage.block(.{ 0, 4, 0 }, .{ 3, 0.1, 3 }, "#000000");
    const closed = try stage.picture();
    defer allocator.free(closed);
    const cone = brightness(open, 90, 60, 12, 12);
    const beside = brightness(open, 10, 60, 12, 12);
    const under = brightness(closed, 90, 60, 12, 12);
    std.debug.print("air cone: in {d:.1}, beside {d:.1}, under a plate {d:.1}\n", .{ cone, beside, under });
    try std.testing.expect(cone > 15);
    try std.testing.expect(beside < cone * 0.1);
    try std.testing.expect(under < cone * 0.15);
}

test "lamps whose maps lie in one atlas shade the air as those with maps of their own do" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    // Each over a plate that hides all of its light below.
    var lamps: [3]Entity = undefined;
    for ([_]components.LightKind{ .point, .spot, .point }, &lamps, 0..) |kind, *lamp, index| {
        const x = @as(f32, @floatFromInt(index)) * 4 - 4;
        lamp.* = try stage.light(.{ x, 4, 0 }, .{ .kind = kind, .intensity = 40, .range = 7, .inner_cone = 25, .outer_cone = 35 });
        _ = try stage.block(.{ x, 3, 0 }, .{ 1.7, 0.1, 1.7 }, "#000000");
    }
    const own = try stage.picture();
    defer allocator.free(own);
    stage.settings().shadow_lights = 64;
    const shared = try stage.picture();
    defer allocator.free(shared);
    try std.testing.expect(stage.renderer.shadow_maps.atlas_active);
    for (lamps) |lamp| stage.world.getComponentMut(lamp, components.LightComponent).?.cast_shadows = false;
    const open = try stage.picture();
    defer allocator.free(open);
    const taken = difference(open, own);
    const apart = difference(own, shared);
    std.debug.print("air under lamps: their shadows take {d:.2}, by the atlas {d:.2} apart\n", .{ taken, apart });
    try std.testing.expect(taken > 1);
    try std.testing.expect(apart < taken * 0.15);
}

test "without air a renderer holds nothing for it, and turned off it gives everything back" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    stage.settings().* = .{ .fog = .exponential };
    const before = try stage.picture();
    defer allocator.free(before);
    try std.testing.expect(stage.air() == null);

    stage.settings().air = true;
    try stage.frames(3);
    const during = try stage.shown();
    defer allocator.free(during);
    try std.testing.expect(stage.air().?.holdsMemory());
    try reference_picture.expectNotSame(before, during);

    stage.settings().air = false;
    try stage.frames(1);
    try std.testing.expect(!stage.air().?.holdsMemory());
    const after = try stage.shown();
    defer allocator.free(after);
    try reference_picture.expectSame(before, after);
}

test "one picture by itself is what a window settles at" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    _ = try stage.light(.{ -5, 4, 0 }, .{ .kind = .point, .color = .{ 1, 0.5, 0.2, 1 }, .intensity = 12, .range = 6 });
    const alone = try stage.picture();
    defer allocator.free(alone);
    try stage.frames(48);
    const settled = try stage.shown();
    defer allocator.free(settled);
    try stage.frames(1);
    const next = try stage.shown();
    defer allocator.free(next);
    const apart = difference(alone, settled);
    const flicker = difference(settled, next);
    std.debug.print("air settled: one picture {d:.2} apart, one frame to the next {d:.2}, brightness {d:.1}\n", .{ apart, flicker, whole(settled) });
    try std.testing.expect(whole(settled) > 5);
    try std.testing.expect(apart < 1.5);
    try std.testing.expect(flicker < 0.5);
}

test "a screenshot, a measured picture and a second view between two frames change nothing in the window" {
    var results: [2][]u8 = undefined;
    for (&results, 0..) |*result, disturbed| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        try stage.slitRoom();
        try stage.frames(6);
        if (disturbed == 1) {
            const window = stage.view;
            stage.view = EntityCamera.lookingAt(math.vec3(-6, 3, 4), math.vec3(3, 1, -5));
            allocator.free(try stage.picture());
            var second = try world_renderer.ColorTarget.create(stage.device.device, 96, 96);
            defer second.deinit();
            stage.renderer.measured = true;
            for (0..2) |_| try stage.renderer.render(&stage.world, stage.view.camera(), &second, stage.time);
            stage.renderer.measured = false;
            stage.renderer.air_view = 1;
            try stage.renderer.render(&stage.world, stage.view.camera(), &second, stage.time);
            stage.renderer.air_view = 0;
            stage.view = window;
        }
        try stage.frames(2);
        // The window's history went on: six frames of it are still there. And
        // what is measured second had what was measured first.
        try std.testing.expectEqual(@as(u32, 7) + @intFromBool(disturbed == 1), stage.air().?.steadied);
        result.* = try stage.shown();
    }
    defer for (results) |result| allocator.free(result);
    // The sun's maps were drawn for another camera in between and stand a little elsewhere: here and
    // there a cell that remembers nothing rounds to the next step.
    const redraw = compare.compareRedraw(results[0], results[1]);
    errdefer std.debug.print("undisturbed and disturbed: {f}\n", .{redraw});
    try std.testing.expect(redraw.worst <= 1 and redraw.differing <= redraw.total / 200);
}

test "a screenshot holds no history, and is the same picture byte for byte" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    _ = try stage.light(.{ -4, 4, 0 }, .{ .kind = .point, .intensity = 6, .range = 12 });
    _ = try stage.volume(.{ 0, 2, 0 }, .{ .density = 0.3 });
    try stage.frames(2);
    // The second of each, so that a history there is has light in it.
    var pictures: [2][]u8 = undefined;
    var taken: usize = 0;
    defer for (pictures[0..taken]) |picture| allocator.free(picture);
    for ([_]bool{ true, false }) |keeps| {
        const air = stage.air().?;
        air.pictures_keep = keeps;
        air.release();
        try stage.frames(1);
        stage.time = 1;
        allocator.free(try stage.picture());
        pictures[taken] = try stage.picture();
        taken += 1;
        var window: u32 = 0;
        var screenshot: u32 = 0;
        for (&air.views) |*slot| {
            const view = if (slot.*) |*one| one else continue;
            const wide = wgpu.wgpuTextureGetWidth(view.kept[0].texture);
            if (view.name == .live) window = wide else screenshot = wide;
        }
        try std.testing.expect(window > 1);
        try std.testing.expectEqual(if (keeps) window else 1, screenshot);
    }
    try std.testing.expect(whole(pictures[1]) > 2);
    try reference_picture.expectExact(stage.device.repeats, pictures[0], pictures[1]);
}

test "a window whose texture is another one every frame keeps its history" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    for (0..48) |_| {
        // What a swapchain hands out.
        const next = try world_renderer.ColorTarget.create(stage.device.device, width, height);
        stage.target.deinit();
        stage.target = next;
        try stage.frames(1);
    }
    const air = stage.air().?;
    std.debug.print("air of 48 textures: {d} views made, history in {d} frames\n", .{ air.generations, air.steadied });
    try std.testing.expectEqual(@as(u32, 1), air.generations);
    try std.testing.expectEqual(@as(u32, 47), air.steadied);
}

test "realtime probes take their pictures without touching the window's history" {
    // Under the full sky, whose haze a capture shows.
    var stage = try Stage.init(.{ .sky = .atmosphere, .atmosphere_model = .full, .air = true });
    defer stage.deinit();
    try stage.slitRoom();
    for ([_]f32{ -8, 0, 8 }) |x| {
        const probe = try stage.world.createNamedEntity("Probe");
        try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(x, 2, 0)));
        try stage.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 32, .realtime = true });
    }
    try stage.frames(24);
    const air = stage.air().?;
    std.debug.print("air beside three realtime probes: {d} views made, history in {d} frames\n", .{ air.generations, air.steadied });
    // The window's, and the one all captures share.
    try std.testing.expectEqual(@as(u32, 2), air.generations);
    try std.testing.expectEqual(@as(u32, 23), air.steadied);
}

test "a lamp behind a wall lights nothing in front of it, however thin the wall" {
    // Still, and walking up to the wall: a history must not carry it through.
    for ([_]bool{ false, true }) |walking| for ([_]f32{ 0.1, 0.3, 1 }) |thick| for ([_]f32{ 8, 15, 30 }) |away| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        stage.settings().air_distance = 100;
        stage.settings().air_density = 0.03;
        stage.view = EntityCamera.lookingAt(math.vec3(0, 2, 0), math.vec3(0, 2, -1));
        _ = try stage.light(.{ 0, 2, -away - thick - 1.5 }, .{ .kind = .point, .intensity = 40, .range = 12 });
        _ = try stage.block(.{ 0, 2, -away - thick / 2 }, .{ 400, 400, thick }, "#000000");
        for (0..12) |index| {
            if (walking) stage.view.pos[2] = (@as(f32, @floatFromInt(index)) - 11) * 0.05;
            try stage.renderer.renderWithSettings(&stage.world, stage.view.camera(), &stage.target, stage.time, .{ .air_quality = .high });
            stage.time += 1.0 / 60.0;
        }
        const seen = try stage.shown();
        defer allocator.free(seen);
        const through = brightest(seen);
        if (through > 0) std.debug.print("air through a wall of {d} m, {d} m away{s}: {d}\n", .{ thick, away, if (walking) ", walking" else "", through });
        try std.testing.expect(through <= 2);
    };
}

test "the air under a thin roof is dark however high the lamp hangs over it" {
    // 1.0's margin was a step of the map's own depth: metres, twelve metres from the lamp.
    for ([_]components.LightKind{ .point, .spot }) |kind| {
        var under: [2]u8 = undefined;
        for (&under, [_]bool{ true, false }) |*one, meets| {
            var stage = try Stage.init(black_air);
            defer stage.deinit();
            stage.world.shadows_meet_casters = meets;
            _ = try stage.light(.{ 0, 15, 0 }, .{ .kind = kind, .intensity = 1500, .range = 40, .inner_cone = 50, .outer_cone = 60 });
            _ = try stage.block(.{ 0, 3.1, 0 }, .{ 200, 0.2, 200 }, "#000000");
            try stage.frames(12);
            const picture = try stage.shown();
            defer allocator.free(picture);
            one.* = brightest(picture);
        }
        errdefer std.debug.print("under a roof 12 m below a {t} lamp: {d}, and {d} with 1.0's bias\n", .{ kind, under[0], under[1] });
        // A cell of the air is thicker than the roof, so a little comes through between two of them.
        try std.testing.expect(under[0] <= 12);
        // A spot's margin was small before.
        if (kind == .point) try std.testing.expect(under[1] > 100);
    }
}

test "a closed room of thin walls stays dark under a strong sun" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    stage.settings().air_density = 0.03;
    stage.settings().air_distance = 60;
    const sun = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 20, .shadow_distance = 60, .shadow_cascades = 4 });
    stage.world.getComponentMut(sun, Transform).?.* = Transform.ident.withRotation(math.vec3(1, 0.4, 0), math.toRadians(-50));
    stage.view = EntityCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, 2, 0));
    const walls = [_][2][3]f32{
        .{ .{ 0, 4, 0 }, .{ 20, 0.1, 20 } },    .{ .{ 0, 0, 0 }, .{ 20, 0.1, 20 } },
        .{ .{ -10, 2, 0 }, .{ 0.1, 4.2, 20 } }, .{ .{ 10, 2, 0 }, .{ 0.1, 4.2, 20 } },
        .{ .{ 0, 2, -10 }, .{ 20, 4.2, 0.1 } }, .{ .{ 0, 2, 10 }, .{ 20, 4.2, 0.1 } },
    };
    for (walls) |wall| _ = try stage.block(wall[0], wall[1], "#000000");
    // Each grid by its name, not the one this card would pick: a cell of the low
    // one is wider, and more of them reach through the far wall.
    for ([_]numbers.Quality{ .low, .medium, .high }, [_]f64{ 0.4, 0.3, 0.1 }) |quality, most| {
        const seen = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), width, height, stage.time, null, .{ .air_quality = quality });
        defer allocator.free(seen);
        std.debug.print("air in a closed room, {s}: mean {d:.2}, most {d}\n", .{ @tagName(quality), whole(seen), brightest(seen) });
        try std.testing.expect(whole(seen) < most);
    }
}

test "the edge of a light shaft stands still while the camera does" {
    for ([_]numbers.Quality{ .low, .high }) |quality| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        try stage.slitRoom();
        stage.settings().air_light = 4;
        var before: ?[]u8 = null;
        defer if (before) |pixels| allocator.free(pixels);
        var moved: f64 = 0;
        var most: u8 = 0;
        for (0..68) |index| {
            try stage.renderer.renderWithSettings(&stage.world, stage.view.camera(), &stage.target, stage.time, .{ .air_quality = quality });
            stage.time += 1.0 / 60.0;
            if (index < 59) continue;
            const now = try stage.shown();
            if (before) |pixels| {
                moved += difference(pixels, now) / 8;
                for (pixels, now) |a, b| most = @max(most, @max(a, b) - @min(a, b));
                allocator.free(pixels);
            }
            before = now;
        }
        std.debug.print("air at rest, {s}: {d:.3} a frame, at most {d}, brightness {d:.1}\n", .{ @tagName(quality), moved, most, whole(before.?) });
        try std.testing.expect(whole(before.?) > 5);
        try std.testing.expect(moved < 0.2);
        try std.testing.expect(most <= 8);
    }
}

test "the wind carries the fog's noise" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    const settings = stage.settings();
    settings.air_height_falloff = 0;
    settings.air_anisotropy = 0;
    settings.air_noise = 1;
    settings.air_noise_size = 4;
    settings.air_wind = .{ 2, 0, 0, 0 };
    _ = try stage.block(.{ 0, 0, -4 }, .{ 400, 400, 1 }, "#000000");
    _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 4, .cast_shadows = false });
    const start = try stage.picture();
    defer allocator.free(start);
    stage.time = 3;
    const later = try stage.picture();
    defer allocator.free(later);
    // Six metres on, the fog of the start is in view again.
    stage.view.pos[0] += 6;
    const followed = try stage.picture();
    defer allocator.free(followed);
    std.debug.print("air in the wind: {d:.2} apart after three seconds, {d:.2} for a camera that went along\n", .{ difference(start, later), difference(start, followed) });
    try std.testing.expect(difference(start, later) > 2);
    try std.testing.expect(difference(start, followed) < 0.2);
}

test "a lamp that jumps leaves no light behind, and a camera that jumps starts anew" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    const lamp = try stage.light(.{ -4, 2, 0 }, .{ .kind = .point, .intensity = 25, .range = 3, .cast_shadows = false });
    try stage.frames(30);
    const before = try stage.shown();
    defer allocator.free(before);
    stage.world.getComponentMut(lamp, Transform).?.position = math.vec3(4, 2, 0);
    try stage.frames(3);
    const after = try stage.shown();
    defer allocator.free(after);
    const was = brightness(before, 40, 44, 20, 20);
    const left = brightness(after, 40, 44, 20, 20);
    std.debug.print("air trail: {d:.1} where the lamp was, {d:.1} three frames after it left\n", .{ was, left });
    try std.testing.expect(was > 15);
    try std.testing.expect(left < was * 0.05);

    const fresh = stage.air().?.fresh;
    stage.view.pos = math.vec3(0, 2, 60);
    try stage.frames(1);
    try std.testing.expectEqual(fresh + 1, stage.air().?.fresh);
    // Turned right round.
    stage.view.forward = math.vec3(0, 0, 1);
    try stage.frames(1);
    try std.testing.expectEqual(fresh + 2, stage.air().?.fresh);
    // The scene's clock ran back: a level that starts again.
    stage.time = 0;
    try stage.frames(1);
    try std.testing.expectEqual(fresh + 3, stage.air().?.fresh);
    // Standing still in a pause is no cut.
    const steady = stage.air().?.steadied;
    stage.time -= 1.0 / 60.0;
    try stage.frames(1);
    try std.testing.expectEqual(steady + 1, stage.air().?.steadied);
}

test "a shutter that opens lets its light into the air at once, however long the window rested" {
    // One wider than the slit, over it, and one that fills it: cells that lie half beside its shadow have to let go too.
    for ([_][3]f32{ .{ 2.75, 6.6, 0 }, .{ 2.75, 6, 0 } }, [_][3]f32{ .{ 3, 0.3, 40 }, .{ 1.5, 0.5, 40 } }) |at, size| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        try stage.slitRoom();
        const shutter = try stage.block(at, size, "#000000");
        // Long enough that the air remembers all the frames it ever does.
        try stage.frames(60);
        const missing = try stage.opens(shutter);
        try std.testing.expect(missing < 0.03);
    }
}

/// How much the air changes from frame to frame behind a thin pole and beside its shadow, in 255, while the pole rests and
/// while it trembles.
fn airRoundPole(quality: numbers.Quality) !struct { behind: [2]f64, beside: [2]f64 } {
    var behind: [2]f64 = undefined;
    var beside: [2]f64 = undefined;
    var lit: [2]f64 = undefined;
    for (&behind, &beside, &lit, [_]bool{ false, true }) |*far, *near, *bright, moves| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        stage.quality = quality;
        try stage.slitRoom();
        stage.settings().air_light = 4;
        // A thin pole that lies askew over the far end of the slit: its shadow is a line, its box all of that end.
        const pole = try stage.block(.{ 2.75, 6.6, -8 }, .{ 0.1, 0.1, 8.2 }, "#000000");
        const grain = try stage.grain(pole, if (moves) .{ 0, 1, 0 } else null, math.toRadians(10.6), &.{ .{ 106, 117 }, .{ 136, 190 } });
        far.* = grain[0];
        near.* = grain[1];
        const pixels = try stage.shown();
        defer allocator.free(pixels);
        bright.* = brightness(pixels, 128, 40, 14, 30);
    }
    std.debug.print("air from frame to frame, {s}: behind a pole {d:.3} of 255, {d:.3} while it moves; beside it {d:.3} and {d:.3}; the shaft {d:.1} and {d:.1}\n", .{ @tagName(quality), behind[0], behind[1], beside[0], beside[1], lit[0], lit[1] });
    // Light that is missing stands still too.
    for (lit) |bright| try std.testing.expect(bright > 25);
    return .{ .behind = behind, .beside = beside };
}

test "behind what moves the air is no grainier than for a camera that moves, and beside its shadow as still as ever" {
    const air = try airRoundPole(.low);
    try std.testing.expect(air.behind[1] > air.behind[0] * 1.5);
    try std.testing.expect(air.behind[1] < air.behind[0] * 8);
    try std.testing.expect(air.beside[1] < air.beside[0] * 1.1);
}

test "at `high` the air under a sun has no grain at all, also behind what moves" {
    const air = try airRoundPole(.high);
    for ([_]f64{ air.behind[0], air.beside[0], air.beside[1] }) |grain| try std.testing.expect(grain < 0.005);
    // The shadow itself goes to and fro there.
    try std.testing.expect(air.behind[1] < 0.02);
}

test "a door before a lamp lets its light into the air at once, and what moves behind the lamp changes none of it" {
    var grain: [2]f64 = undefined;
    for (&grain, [_]bool{ false, true }) |*still, moves| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        // On the left of the middle, and its light goes further left: where the lamp is isn't the way to it.
        _ = try stage.light(.{ -1, 3, -2 }, .{ .kind = .point, .intensity = 40, .range = 14 });
        stage.settings().air_light = 4;
        _ = try stage.block(.{ 0, 0, -8 }, .{ 60, 14, 1 }, "#000000");
        const crate = try stage.block(.{ 0.5, 3, -2 }, .{ 0.3, 1.5, 1.5 }, "#000000");
        const door = try stage.block(.{ -1.5, 3, -2 }, .{ 0.1, 5, 5 }, "#000000");
        try stage.frames(60);
        const missing = try stage.opens(door);
        try std.testing.expect(missing < 0.03);
        still.* = (try stage.grain(crate, if (moves) .{ 1, 0, 0 } else null, 0, &.{.{ 10, 78 }}))[0];
    }
    std.debug.print("air before a lamp from frame to frame: {d:.3} of 255, {d:.3} while something moves behind the lamp\n", .{ grain[0], grain[1] });
    try std.testing.expect(grain[1] < grain[0] * 1.1);
}

test "a door that shakes for long is let go of over a cut of the camera, and one made in its place begins anew" {
    for ([_]bool{ false, true }) |rolls_back| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        try stage.slitRoom();
        var door = try stage.block(.{ 2.75, 6.6, 0 }, .{ 3, 0.3, 4 }, "#000000");
        try stage.frames(5);
        const moves = &stage.renderer.kept.table.throwers.moves;
        for (0..200) |index| {
            stage.world.getComponentMut(door, Transform).?.position = math.vec3(2.75, if (index % 2 == 0) 6.65 else 6.6, 0);
            try stage.frames(1);
        }
        try std.testing.expectEqual(1, moves.places.items.len);
        try std.testing.expect(moves.places.items[0].rests());
        // The camera is somewhere else at once, and the air knows nothing of what it saw there; this it still knows.
        stage.view = .lookingAt(math.vec3(-9, 2, -8), math.vec3(3, 2, 0));
        stage.view.far = 200;
        try stage.frames(1);
        try std.testing.expectEqual(1, stage.air().?.views[0].?.frames);
        try std.testing.expectEqual(1, moves.places.items.len);
        try std.testing.expect(moves.places.items[0].rests());
        const number = door;
        stage.world.destroyEntity(door);
        door = try stage.block(.{ 2.75, 6.6, 0 }, .{ 3, 0.3, 4 }, "#000000");
        try std.testing.expectEqual(number, door);
        if (rolls_back) {
            var snapshot = try WorldSnapshot.capture(allocator, &stage.world);
            defer snapshot.deinit(allocator);
            try snapshot.restore(&stage.world);
        }
        try stage.frames(1);
        stage.world.getComponentMut(door, Transform).?.position = math.vec3(2.75, 6.65, 0);
        try stage.frames(1);
        // Where the one was, and the other, which has only just begun to move.
        try std.testing.expectEqual(2, moves.places.items.len);
        try std.testing.expect(moves.places.items[0].rests() != moves.places.items[1].rests());
    }
}

test "a crane is let go of as soon in a game that rolls back, or beside a mirror, as in any other" {
    // A window draws the frame after a rollback without its table, a test makes it anew at once. A mirror draws
    // six pictures of its own in every frame.
    const Drawn = enum { at_once, as_a_window, beside_a_mirror };
    for ([_]Drawn{ .at_once, .as_a_window, .beside_a_mirror }) |drawn| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        stage.renderer.kept.patient = drawn == .as_a_window;
        try stage.slitRoom();
        if (drawn == .beside_a_mirror) {
            const probe = try stage.world.createNamedEntity("Mirror");
            try stage.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(0, 2, 0)));
            try stage.world.setComponent(probe, components.ReflectionProbe, .{ .resolution = 32, .realtime = true });
        }
        const arm = try stage.block(.{ 2.75, 6.6, 0 }, .{ 3, 0.3, 4 }, "#000000");
        try stage.frames(5);
        const moves = &stage.renderer.kept.table.throwers.moves;
        var let_go: ?usize = null;
        for (0..150) |index| {
            stage.world.getComponentMut(arm, Transform).?.position = math.vec3(2.75, if (index % 2 == 0) 6.65 else 6.6, 0);
            if (index % 3 == 2) {
                var snapshot = try WorldSnapshot.capture(allocator, &stage.world);
                defer snapshot.deinit(allocator);
                try snapshot.restore(&stage.world);
            }
            try stage.frames(1);
            try std.testing.expectEqual(1, moves.places.items.len);
            const rests = moves.places.items[0].rests();
            if (let_go == null and rests) let_go = index;
            try std.testing.expectEqual(let_go != null, rests);
        }
        std.debug.print("a crane in a game that rolls back, drawn {t}, is let go of after {?} frames\n", .{ drawn, let_go });
        try std.testing.expect(let_go.? > 55 and let_go.? < 70);
    }
}

/// How much the air changes from frame to frame, in 255, with nothing that moves, with a mill out of sight, and with a
/// sun that turns.
fn airOfLongDay(quality: numbers.Quality) ![3]f64 {
    const Turning = enum { nothing, mill, sun };
    var stillness: [3]f64 = undefined;
    var pictures: [3][]u8 = undefined;
    for (&stillness, &pictures, [_]Turning{ .nothing, .mill, .sun }) |*still, *last, turning| {
        var stage = try Stage.init(black_air);
        defer stage.deinit();
        stage.quality = quality;
        try stage.slitRoom();
        stage.settings().air_light = 4;
        const mill = try stage.block(.{ 0, 3, 40 }, .{ 6, 0.4, 0.2 }, "#000000");
        const sun = stage.world.entitiesWith(components.LightComponent)[0];
        const high = stage.world.getComponent(sun, Transform).?.rotation;
        var before: ?[]u8 = null;
        still.* = 0;
        // At `high` there is nothing to wait for (`grain`).
        const count: usize = if (quality == .high) 17 else 80;
        for (0..count) |index| {
            const seconds = @as(f32, @floatFromInt(index)) / 60;
            switch (turning) {
                .nothing => {},
                .mill => stage.world.getComponentMut(mill, Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), seconds * 3),
                // A day of twenty minutes.
                .sun => stage.world.getComponentMut(sun, Transform).?.rotation = math.qmul(high, math.quatFromAxisAngle(math.vec3(0, 1, 0), seconds * std.math.tau / 1200)),
            }
            try stage.frames(1);
            if (index + 9 < count) continue;
            const now = try stage.shown();
            if (before) |pixels| {
                still.* += difference(pixels, now) / 8;
                allocator.free(pixels);
            }
            before = now;
        }
        last.* = before.?;
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    std.debug.print("air from frame to frame, {s}: {d:.3} of 255, with a mill {d:.3}, with a sun that turns {d:.3}; brightness {d:.1}\n", .{ @tagName(quality), stillness[0], stillness[1], stillness[2], whole(pictures[0]) });
    // Light that is missing stands still too.
    try std.testing.expect(whole(pictures[0]) > 20);
    try reference_picture.expectSame(pictures[0], pictures[1]);
    return stillness;
}

test "a mill out of sight and the sun of a long day leave the air as still as it was" {
    const low = try airOfLongDay(.low);
    try std.testing.expect(low[2] < low[0] * 1.3);
    // At `high` nothing is left to chance, and so little of a turn shows in no frame.
    for (try airOfLongDay(.high)) |still| try std.testing.expect(still < 0.005);
}

test "solid, glass, sprite and sky all vanish into the same fog" {
    var stage = try Stage.init(.{
        .sky = .color,
        .sky_color = .{ 0.4, 0.4, 0.4, 1 },
        .air = true,
        .air_density = 0.2,
        .air_height_falloff = 0,
        .air_distance = 30,
    });
    defer stage.deinit();
    _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
    _ = try stage.block(.{ -24, 2, -40 }, .{ 12, 12, 1 }, "#ff0000");
    const glass = try stage.block(.{ -8, 2, -40 }, .{ 12, 12, 1 }, "#00ff00");
    try stage.world.setComponent(glass, components.MaterialComponent, .{ .alpha = 0.7 });
    const sprite = try stage.world.createNamedEntity("Sprite");
    try stage.world.setComponent(sprite, Transform, Transform.ident.translate(math.vec3(8, 2, -40)));
    try stage.world.setComponent(sprite, components.Sprite, .{ .size = .{ 12, 12, 0, 0 }, .color = .{ 0, 0, 1, 1 } });
    const shown = try stage.picture();
    defer allocator.free(shown);
    const sky = mean(shown, 150, 50, 8, 8);
    for ([_]u32{ 46, 76, 110 }, [_][]const u8{ "solid", "glass", "sprite" }) |x, name| {
        const seen = mean(shown, x, 50, 6, 6);
        std.debug.print("air far away: {s} {d:.1} {d:.1} {d:.1}, sky {d:.1} {d:.1} {d:.1}\n", .{ name, seen[0], seen[1], seen[2], sky[0], sky[1], sky[2] });
        for (seen, sky) |one, other| try std.testing.expect(@abs(one - other) < 3);
    }
    try std.testing.expect(sky[0] > 20);
}

test "particles, a decal, a landscape, a crowd, custom and layered materials and an outline vanish into it too" {
    var shaders = std.testing.tmpDir(.{});
    defer shaders.cleanup();
    try shaders.dir.createDirPath(std.testing.io, "assets");
    try shaders.dir.writeFile(std.testing.io, .{ .sub_path = "assets/lit.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n" });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try shaders.dir.realPath(std.testing.io, &root);

    const samples = try allocator.alloc(u16, 33 * 33);
    @memset(samples, 30000);
    var map = try height_map.HeightMap.init(allocator, 33, samples);
    defer map.deinit();

    var shining: u32 = 0;
    const Kind = enum { particles, decal, landscape, crowd, custom, layered, outline };
    for (std.enums.values(Kind)) |kind| {
        var stage = try Stage.init(.{
            .sky = .color,
            .sky_color = .{ 0.4, 0.4, 0.4, 1 },
            .air_density = 0.2,
            .air_height_falloff = 0,
            .air_anisotropy = 0,
            .air_distance = 30,
        });
        defer stage.deinit();
        stage.renderer.setAssetRoot(root[0..root_len]);
        _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 2, .cast_shadows = false });
        var crowds = crowd.Crowds.init(allocator, std.testing.io);
        defer crowds.deinit();
        // Forty metres and more away, past the grid.
        const far = Transform.ident.translate(math.vec3(0, 2, -40));
        switch (kind) {
            .particles => {
                const cloud = try stage.world.createNamedEntity("Cloud");
                try stage.world.setComponent(cloud, Transform, far);
                try stage.world.setComponent(cloud, components.ParticleEmitter, .{ .burst = 40, .rate = 0, .speed = 0, .gravity = math.splat3(0), .lifetime = 10, .size_start = 8, .size_end = 8, .color_start = .{ 1, 0, 0, 1 }, .color_end = .{ 1, 0, 0, 1 }, .seed = 3 });
                for (0..5) |_| particles.tick(&stage.world, 1.0 / 60.0);
            },
            .decal => {
                _ = try stage.block(.{ 0, 2, -40 }, .{ 12, 12, 1 }, "white");
                const poster = try stage.world.createNamedEntity("Poster");
                try stage.world.setComponent(poster, Transform, far.withRotation(math.vec3(1, 0, 0), math.toRadians(90)));
                try stage.world.setComponent(poster, components.Decal, .{ .color = .{ 1, 0, 0, 1 }, .size = .{ 10, 10, 10, 0 }, .normal_fade = 0 });
            },
            .landscape => {
                const land = try stage.world.createNamedEntity("Land");
                try stage.world.setComponent(land, Transform, Transform.ident.translate(math.vec3(0, -60, 0)));
                var terrain = components.Terrain{ .size = 256, .height = 20 };
                terrain.setHeightmap("flat.r16");
                terrain.setMaterial("#ff0000");
                try stage.world.setComponent(land, components.Terrain, terrain);
                try stage.world.setComponent(land, height_map.Handle, .{ .map = &map, .id = 1 });
                var rows = components.TerrainMaterials{};
                var ground = components.GroundMaterial{};
                ground.setMaterial("#ff0000");
                _ = rows.add(ground);
                try stage.world.setComponent(land, components.TerrainMaterials, rows);
                stage.view = EntityCamera.lookingAt(math.vec3(0, 2, 8), math.vec3(0, -50, -20));
            },
            .crowd => {
                const swarm = try stage.world.createNamedEntity("Swarm");
                try stage.world.setComponent(swarm, Transform, far);
                var units = components.Crowd{ .capacity = 64, .spawn_at_start = 64, .spawn_radius = 8, .region_size = 64, .radius = 0.4, .unit_height = 6, .impostor_distance = 10 };
                const material = "#ff0000";
                @memcpy(units.material[0..material.len], material);
                units.material_len = material.len;
                try stage.world.setComponent(swarm, components.Crowd, units);
                try crowds.sync(&stage.world);
            },
            .custom, .layered => {
                const wall = try stage.block(.{ 0, 2, -40 }, .{ 12, 12, 1 }, "#ff0000");
                var material = components.MaterialComponent{};
                if (kind == .custom) material.setShader("assets/lit.wgsl") else material.clearcoat = 1;
                try stage.world.setComponent(wall, components.MaterialComponent, material);
            },
            .outline => {
                const wall = try stage.block(.{ 0, 2, -40 }, .{ 12, 12, 1 }, "#ff0000");
                try stage.world.setComponent(wall, components.Outline, .{ .width = 32, .color = .{ 0, 0, 1, 1 } });
            },
        }
        const clear = try stage.picture();
        defer allocator.free(clear);
        stage.settings().air = true;
        const shown = try stage.picture();
        defer allocator.free(shown);
        std.debug.print("air far away: {s} {d} from the sky, {d} without air\n", .{ @tagName(kind), unevenness(shown), unevenness(clear) });
        // It is there to be seen, and the fog leaves nothing of it.
        try std.testing.expect(unevenness(clear) > 40);
        if (unevenness(shown) > 3) shining += 1;
    }
    try std.testing.expectEqual(@as(u32, 0), shining);
}

test "a fog volume fills its shape, can clear the air, and leaves with its entity" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    stage.settings().air_density = 0;
    _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 5, .cast_shadows = false });
    const clear = try stage.picture();
    defer allocator.free(clear);
    try std.testing.expect(whole(clear) < 0.5);

    const ball = try stage.volume(.{ 0, 2, 0 }, .{ .shape = .sphere, .size = .{ 4, 4, 4, 0 }, .density = 0.6, .color = .{ 1, 0, 0, 1 } });
    try stage.frames(2);
    const filled = try stage.shown();
    defer allocator.free(filled);
    const inside = mean(filled, 88, 46, 16, 16);
    std.debug.print("fog ball: {d:.1} {d:.1} {d:.1} in it, {d:.2} beside it\n", .{ inside[0], inside[1], inside[2], brightness(filled, 4, 46, 16, 16) });
    try std.testing.expect(inside[0] > 25 and inside[1] < 3);
    try std.testing.expect(brightness(filled, 4, 46, 16, 16) < 0.5);

    // The camera in the middle of it.
    const window = stage.view;
    stage.view.pos = math.vec3(0, 2, 0);
    const within = try stage.picture();
    defer allocator.free(within);
    try std.testing.expect(mean(within, 88, 46, 16, 16)[0] > 15);
    stage.view = window;

    stage.world.destroyEntity(ball);
    try stage.frames(2);
    const gone = try stage.shown();
    defer allocator.free(gone);
    try std.testing.expect(whole(gone) < 0.5);

    // Eight metres of fog to a black wall, seven of them cleared.
    stage.settings().air_density = 0.1;
    _ = try stage.block(.{ 0, 2, 0 }, .{ 30, 30, 0.5 }, "#000000");
    const foggy = try stage.picture();
    defer allocator.free(foggy);
    _ = try stage.volume(.{ 0, 2, 4 }, .{ .size = .{ 3, 6, 7, 0 }, .density = -1, .softness = 0.1 });
    const pocket = try stage.picture();
    defer allocator.free(pocket);
    try std.testing.expect(brightness(pocket, 92, 50, 8, 8) < brightness(foggy, 92, 50, 8, 8) * 0.6);
}

test "a hundred and fifty volumes, broken numbers and lights that go halfway draw a whole frame" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    const nan = std.math.nan(f32);
    const sun = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 3, .cast_shadows = false });
    // A scene without any light gets the engine's own sun.
    _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .point, .intensity = 0 });
    for (0..150) |index| {
        const along: f32 = @floatFromInt(index % 15);
        const row: f32 = @floatFromInt(index / 15);
        _ = try stage.volume(.{ along - 7, 2, -row * 2 }, .{ .size = .{ 1, 1, 1, 0 }, .density = 0.2 });
    }
    _ = try stage.volume(.{ nan, 2, 0 }, .{ .density = 5 });
    _ = try stage.volume(.{ 0, 2, 0 }, .{ .size = .{ nan, std.math.inf(f32), -4, 0 }, .density = nan, .softness = nan });
    _ = try stage.volume(.{ 1e30, 2, 0 }, .{ .size = .{ 1e30, 1e30, 1e30, 0 }, .density = 1e30 });
    try stage.frames(3);
    const many = try stage.shown();
    defer allocator.free(many);
    std.debug.print("150 volumes: brightness {d:.1}\n", .{whole(many)});
    try std.testing.expect(whole(many) > 2 and whole(many) < 250);

    stage.world.destroyEntity(sun);
    try stage.frames(2);
    const dark = try stage.shown();
    defer allocator.free(dark);
    try std.testing.expect(whole(dark) < 1);

    // A number that is none falls back to its default, for every field.
    const sky = stage.settings();
    sky.air_density = nan;
    sky.air_height = nan;
    sky.air_height_falloff = nan;
    sky.air_anisotropy = nan;
    sky.air_distance = nan;
    sky.air_ambient = nan;
    sky.air_light = nan;
    sky.air_noise = nan;
    sky.air_noise_size = nan;
    sky.air_wind = .{ nan, nan, nan, 0 };
    sky.air_color = .{ nan, 1, 1, 1 };
    _ = try stage.light(.{ 0, 30, 0 }, .{ .kind = .directional, .intensity = 3, .cast_shadows = false });
    try stage.frames(3);
    const broken = try stage.shown();
    defer allocator.free(broken);
    std.debug.print("numbers that are none: brightness {d:.1}\n", .{whole(broken)});
    try std.testing.expect(whole(broken) > 2 and whole(broken) < 250);
}

test "a card that refuses the air draws the scene without it" {
    var stage = try Stage.init(.{ .air = true });
    defer stage.deinit();
    try stage.slitRoom();
    try stage.frames(1);
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    // An atlas wider than any card's largest texture.
    stage.air().?.grid_asked = .{ .width = 16000, .height = 9000, .slices = 64, .columns = 8, .fresh_samples = 1 };
    try stage.frames(1);
    try std.testing.expect(!stage.air().?.holdsMemory());
    const errors = gpu_errors.count();
    try stage.frames(2);
    try std.testing.expectEqual(errors, gpu_errors.count());
    const refused = try stage.shown();
    defer allocator.free(refused);
    try std.testing.expect(!stage.air().?.holdsMemory());
    stage.settings().air = false;
    const off = try stage.picture();
    defer allocator.free(off);
    try reference_picture.expectSame(off, refused);
}

test "a window of another size, and every quality, starts a new history and draws" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    try stage.frames(4);
    var other = try world_renderer.ColorTarget.create(stage.device.device, 61, 200);
    defer other.deinit();
    const fresh = stage.air().?.fresh;
    try stage.renderer.render(&stage.world, stage.view.camera(), &other, stage.time);
    try std.testing.expectEqual(fresh + 1, stage.air().?.fresh);
    var means: [3]f64 = undefined;
    for ([_]numbers.Quality{ .low, .medium, .high }, &means) |quality, *result| {
        const shown = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), width, height, 0, null, .{ .air_quality = quality });
        defer allocator.free(shown);
        result.* = whole(shown);
    }
    std.debug.print("air by quality: {d:.2} {d:.2} {d:.2}\n", .{ means[0], means[1], means[2] });
    for (means[0..2]) |result| try std.testing.expect(@abs(result - means[2]) < means[2] * 0.1);
}

test "of two scenes at once the first one's air is drawn, and the other's when it has gone" {
    var stage = try Stage.init(black_air);
    defer stage.deinit();
    try stage.slitRoom();
    const first = try stage.picture();
    defer allocator.free(first);
    // A streamed level brings an Environment of its own, with clear air.
    const other = try stage.world.createNamedEntity("Level sky");
    try stage.world.setComponent(other, Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 } });
    const both = try stage.picture();
    defer allocator.free(both);
    try reference_picture.expectSame(first, both);
    stage.world.destroyEntity(stage.sky);
    const left = try stage.picture();
    defer allocator.free(left);
    try std.testing.expect(!stage.air().?.holdsMemory());
    try reference_picture.expectNotSame(first, left);
}

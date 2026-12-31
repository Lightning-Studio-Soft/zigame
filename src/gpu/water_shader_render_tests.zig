//! **Water of a project's own, on a real device** (docs/RENDERING.md → "Water of
//! your own"): its file says how high it is and how it looks, the engine finds where
//! the eye meets it, and one that does not compile leaves the engine's water.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixture = @import("water_look_fixture.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const reference_picture = @import("reference_picture.zig");
const log = @import("../util/log.zig");
const first_use = @import("first_use_render_tests.zig");
const Slow = @import("slow_compiler_fixture.zig").Slow;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;
const width = fixture.width;
const height = fixture.height;
const path = "assets/shaders/sea.wgsl";

const still = components.Water{ .size = .{ 4000, 4000, 0, 0 }, .resolution = 2, .wave_height = 0, .shader_reach = .{ 1, 3, 0, 0 }, .clarity = 3, .foam = 0, .chop = 0, .caustics = 0, .wetness = 0 };

const Rig = struct {
    stage: fixture.Stage,
    folder: testing.TmpDir,

    fn init(self: *Rig) !void {
        self.stage = try fixture.day();
        self.folder = testing.tmpDir(.{});
        errdefer self.deinit();
        try self.folder.dir.createDirPath(testing.io, "assets/shaders");
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.folder.dir.realPath(testing.io, &buffer);
        self.stage.renderer.setAssetRoot(buffer[0..length]);
        self.stage.renderer.setInstance(self.stage.device.instance);
        // A driver that has much else to do compiles for longer than a picture waits: a picture without the water would be compared.
        self.stage.renderer.water_shaders.whole_picture_ms = 300_000;
    }

    fn deinit(self: *Rig) void {
        self.stage.deinit();
        self.folder.cleanup();
    }

    fn write(self: *Rig, source: []const u8) !void {
        try self.folder.dir.writeFile(testing.io, .{ .sub_path = path, .data = source });
        self.stage.renderer.invalidateAsset(path);
    }

    fn color(self: *Rig, x: u32, y: u32) ![3]f64 {
        const pixels = try self.stage.picture();
        defer allocator.free(pixels);
        return stage_fixture.mean(pixels, width, x, y, 4, 4);
    }
};

test "water of your own: the file says how high it is, and is told where the eye meets it and what is behind" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // A floor three metres down, and a wall of water two metres high for x over 1.
    try rig.stage.thing("cube", .{ 0, -3.5, 0 }, .{ 400, 1, 400 }, fixture.chalk);
    const lake = try fixture.water(&rig.stage, 0, still);
    const water = rig.stage.world.getComponentMut(lake, components.Water).?;
    water.setShader(path);
    water.shader_value_count = 2;
    water.shader_values[1].value = 2;
    // Green where all it is told is true, red where not.
    try rig.write(
        \\fn water_height(at: vec2<f32>) -> f32 { return select(0.0, water_value(1u), at.x > 1.0); }
        \\fn water(in: Water) -> vec4<f32> {
        \\    if (!in.met) { return vec4<f32>(0.0); }
        \\    let high = select(0.0, 2.0, in.world_position.x > 1.0);
        \\    let there = abs(in.world_position.y - high) < 0.03 || abs(in.world_position.x - 1.0) < 0.03;
        \\    let far = abs(distance(in.world_position, in.camera_position) - in.distance) < 0.01;
        \\    let floor = !in.sky && abs(in.behind_position.y + 3.0) < 0.05 && in.behind_distance > in.distance;
        \\    let right = there && far && floor && !in.below && in.eye_depth < 0.0 && in.normal.y > 0.0;
        \\    return vec4<f32>(select(4.0, 0.0, right), select(0.0, 4.0, right), 0.0, 1.0);
        \\}
    );
    rig.stage.view = fixture.lookingFrom(.{ 0, 6, 4 }, .{ 0, 0, -1 });
    const pixels = try rig.stage.picture();
    defer allocator.free(pixels);
    try testing.expectEqual(0, rig.stage.renderer.custom_failures);
    var wrong: usize = 0;
    for (height / 2..height - 2) |y| for (2..width - 2) |x| {
        const pixel = pixels[(y * width + x) * 4 ..][0..3];
        if (pixel[1] < 200 or pixel[0] > 60) wrong += 1;
    };
    errdefer std.debug.print("\n[own water] {d} pixels are told something wrong\n", .{wrong});
    // The wall's upper edge is a step no search can stand on.
    try testing.expect(wrong < width);
}

test "water of your own: half a file is enough, and the engine has the other half" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.stage.thing("cube", .{ 0, -3.5, 0 }, .{ 400, 1, 400 }, fixture.chalk);
    var lively = still;
    lively.wave_height = 1;
    lively.wave_length = 7;
    const lake = try fixture.water(&rig.stage, 0, lively);
    rig.stage.view = fixture.lookingFrom(.{ 0, 3, 8 }, .{ 0, 0, 0 });
    const engines = try rig.stage.picture();
    defer allocator.free(engines);
    const water = rig.stage.world.getComponentMut(lake, components.Water).?;
    water.setShader(path);
    // The engine's look on the engine's waves, asked for by name.
    try rig.write("fn water(in: Water) -> vec4<f32> { return water_shaded(in); }");
    const same = try rig.stage.picture();
    defer allocator.free(same);
    const off = stage_fixture.apart(engines, same);
    errdefer std.debug.print("\n[own water] {d:.3} apart\n", .{off});
    try testing.expect(off < 0.2);
    // Its own surface, flat and a metre and a half up, with the engine's look.
    try rig.write("fn water_height(at: vec2<f32>) -> f32 { return 1.5; }");
    const own = try rig.stage.picture();
    defer allocator.free(own);
    water.shader_len = 0;
    water.wave_height = 0;
    rig.stage.world.getComponentMut(lake, Transform).?.position[1] = 1.5;
    const flat = try rig.stage.picture();
    defer allocator.free(flat);
    const apart = stage_fixture.apart(own, flat);
    errdefer std.debug.print("\n[own water] a flat one {d:.3} apart\n", .{apart});
    try testing.expect(apart < 0.6);
    try testing.expectEqual(0, rig.stage.renderer.custom_failures);
}

test "water of your own: a place its file has lower than it may be has no water, and the eye finds what lies past it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.stage.thing("cube", .{ 0, -3.5, 0 }, .{ 400, 1, 400 }, fixture.rock);
    const lake = try fixture.water(&rig.stage, 0, still);
    rig.stage.world.getComponentMut(lake, components.Water).?.setShader(path);
    // Dry for the first six metres before the eye.
    try rig.write(
        \\fn water_height(at: vec2<f32>) -> f32 { return select(-100.0, 0.5, at.y < -2.0); }
        \\fn water(in: Water) -> vec4<f32> { return vec4<f32>(0.0, 4.0, 0.0, select(0.0, 1.0, in.met)); }
    );
    rig.stage.view = fixture.lookingFrom(.{ 0, 3, 4 }, .{ 0, 0, -4 });
    const far = try rig.color(width / 2, height / 3);
    const near = try rig.color(width / 2, height - 8);
    errdefer std.debug.print("\n[own water] far {any}, near {any}\n", .{ far, near });
    try testing.expect(far[1] > 200 and far[0] < 60);
    try testing.expect(near[0] > 60);
}

test "water of your own: the dry land is the file's to paint too, and keeps its depth" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.stage.thing("cube", .{ 0, -0.5, 0 }, .{ 400, 1, 400 }, fixture.chalk);
    const lake = try fixture.water(&rig.stage, -5, still);
    rig.stage.world.getComponentMut(lake, components.Water).?.setShader(path);
    rig.stage.view = fixture.lookingFrom(.{ 0, 3, 6 }, .{ 0, 0, 0 });
    const dry = try rig.color(width / 2, height * 3 / 4);
    try rig.write("fn water(in: Water) -> vec4<f32> { return vec4<f32>(in.color * vec3<f32>(0.0, 1.0, 0.0), select(0.5, 1.0, in.uv.x > 0.5)); }");
    const half = try rig.color(width / 4, height * 3 / 4);
    const whole = try rig.color(width * 3 / 4, height * 3 / 4);
    try testing.expect(whole[0] < 2 and whole[2] < 2 and @abs(whole[1] - dry[1]) < 3);
    try testing.expect(half[0] > 60 and half[0] < dry[0] - 15);
}

test "water of your own: a file that does not compile says where once, and the engine's water stands in" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.stage.thing("cube", .{ 0, -3.5, 0 }, .{ 400, 1, 400 }, fixture.chalk);
    const lake = try fixture.water(&rig.stage, 0, still);
    rig.stage.view = fixture.lookingFrom(.{ 0, 3, 6 }, .{ 0, 0, 0 });
    const engines = try rig.stage.picture();
    defer allocator.free(engines);
    const water = rig.stage.world.getComponentMut(lake, components.Water).?;
    water.setShader(path);
    for ([_][]const u8{
        "fn water(in: Water) -> vec4<f32> {\n    return vec4<f32>(in.nowhere, 1.0);\n}",
        "fn water(in: Water) -> vec3<f32> { return in.color; }",
    }, 1..) |broken, count| {
        try rig.write(broken);
        var buffer: [1024]u8 = undefined;
        _ = log.last.take(&buffer);
        for (0..2) |frame| {
            const stands = try rig.stage.picture();
            defer allocator.free(stands);
            try reference_picture.expectSame(engines, stands);
            const line = log.last.take(&buffer);
            if (frame == 0) {
                try testing.expect(std.mem.startsWith(u8, line, if (count == 1) path ++ ":2: " else path ++ ":1: "));
            } else try testing.expectEqual(0, line.len);
        }
        try testing.expectEqual(count, rig.stage.renderer.custom_failures);
    }
    try rig.write("fn water(in: Water) -> vec4<f32> { return vec4<f32>(4.0, 0.0, 0.0, 1.0); }");
    const mended = try rig.color(width / 2, height * 3 / 4);
    try testing.expect(mended[0] > 200 and mended[1] < 40);
}

test "water of your own: loops that would never end give a picture" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const lake = try fixture.water(&rig.stage, 0, still);
    rig.stage.world.getComponentMut(lake, components.Water).?.setShader(path);
    rig.stage.view = fixture.lookingFrom(.{ 0, 3, 6 }, .{ 0, 0, 0 });
    // Its steps come to nothing, where the surface is looked for and where it is drawn.
    try rig.write(
        \\fn water_height(at: vec2<f32>) -> f32 {
        \\    var high = 0.0;
        \\    while (high < 1.0) { high += at.x * 0.0; }
        \\    return high;
        \\}
        \\fn water(in: Water) -> vec4<f32> {
        \\    var along = 0.0;
        \\    loop { along += 0.0; }
        \\    return vec4<f32>(along, 4.0, 0.0, select(0.0, 1.0, in.met));
        \\}
    );
    const near = try rig.color(width / 2, height - 8);
    try testing.expect(near[1] > 200 and near[0] < 60);
    try testing.expectEqual(0, rig.stage.renderer.custom_failures);
}

const sea_path = "assets/red.wgsl";

/// A window over a gray floor under a sea that a file paints red.
fn flood(window: *first_use.Window) !void {
    try window.slab.tmp.dir.writeFile(testing.io, .{ .sub_path = sea_path, .data = "fn water(in: Water) -> vec4<f32> { return vec4<f32>(4.0, 0.0, 0.0, 1.0); }" });
    const sea = try window.slab.world.createNamedEntity("Sea");
    try window.slab.world.setComponent(sea, Transform, Transform.ident.translate(math.vec3(0, 0.05, 0)));
    var water = still;
    water.setShader(sea_path);
    try window.slab.world.setComponent(sea, components.Water, water);
}

/// The same world with flat water in the place of the file's.
fn flatStill(window: *first_use.Window) !first_use.Shot {
    const world = &window.slab.world;
    const water = world.getComponentMut(world.entitiesWith(components.Water)[0], components.Water).?;
    const own = water.*;
    defer water.* = own;
    water.setShader("");
    water.clarity = 0;
    water.color[3] = @min(water.color[3], @import("world_water.zig").most_opaque);
    return window.still();
}

fn isFlooded(window: *first_use.Window) !bool {
    const shot = try window.shown();
    defer shot.deinit();
    return shot.pixels[0] > 200 and shot.pixels[1] < 60;
}

fn floodsInTime(window: *first_use.Window) !bool {
    return for (0..4000) |_| {
        try window.frame();
        if (try isFlooded(window)) break true;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else false;
}

test "a window goes on without water of its own that a slow driver compiles, and has it when it is there" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    try window.settle();
    Slow.begin();
    defer Slow.end();
    // A script puts it there in the middle of the game.
    try flood(&window);
    for (0..3) |_| try window.frame();
    try testing.expect(!try isFlooded(&window));
    try testing.expect(!Slow.on_the_window.load(.monotonic));
    // Whoever can take a picture later is told to.
    try testing.expect(renderer.water_shaders.isMaking(&window.slab.world));
    try testing.expect(try Slow.hasBegun());
    // And the engine's own water, which nobody sees, is not made before it.
    for (&renderer.pipeline.water.sides.values) |*side| {
        const slots: []const @import("pipeline_builder.zig").Slot = @ptrCast(side);
        for (slots) |*slot| try testing.expect(slot.order == null and slot.pipeline == null);
    }
    Slow.end();
    try testing.expect(try floodsInTime(&window));
    try testing.expect(!renderer.water_shaders.isMaking(&window.slab.world));
    // Just the one that is shown was made.
    try testing.expectEqual(1, Slow.begun.load(.monotonic));
    try testing.expectEqual(0, renderer.custom_failures);
}

test "a scene's first frame has its water, and with a compiler that never ends flat water, and neither the scene nor its end waits" {
    for ([_]bool{ false, true }) |ends_never| {
        var window: first_use.Window = undefined;
        try window.initOn(false);
        var is_there = true;
        defer if (is_there) window.deinit();
        try flood(&window);
        if (ends_never) Slow.begin();
        defer if (ends_never) Slow.end();
        window.slab.renderer.water_shaders.first_frame_ms = if (ends_never) 20 else 60_000;
        try window.frame();
        try testing.expectEqual(!ends_never, try isFlooded(&window));
        if (ends_never) {
            const shown = try window.shown();
            defer shown.deinit();
            const flat = try flatStill(&window);
            defer flat.deinit();
            try testing.expectEqual(0, shown.furthest(flat));
        }
        // The renderer goes, and the compiler is at work still.
        window.deinit();
        is_there = false;
    }
}

test "when the sun turns soft in play, water of its own is drawn on while the one for that sun is made" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try fixture.needsAll(&window.slab.renderer.pipeline);
    try flood(&window);
    try window.settle();
    try testing.expect(try isFlooded(&window));
    Slow.begin();
    defer Slow.end();
    window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?.shadow_softness = 2;
    for (0..3) |_| {
        try window.frame();
        try testing.expect(window.slab.renderer.pipeline.soft_sun);
        try testing.expect(try isFlooded(&window));
    }
    // It was asked for.
    try testing.expect(try Slow.hasBegun());
}

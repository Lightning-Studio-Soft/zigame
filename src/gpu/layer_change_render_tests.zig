//! TAA and what has no surface to follow, on a device (docs/RENDERING.md →
//! "Motion vectors", `layer_change.zig`): sparks keep their light and leave
//! none behind them, sprites on the move stay sharp, a window that stands
//! still goes on being smoothed, and a frame without any pays nothing.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const particles = @import("../particles/particles.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const picture_error = @import("picture_error.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;

const width: u32 = 160;
const height: u32 = 120;
/// Metres per pixel under the orthographic camera below (4 m across 120 px).
const metres_per_pixel: f32 = 4.0 / @as(f32, @floatFromInt(height));
const frames = 24;

fn camera() world_renderer.EntityCamera {
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    view.mode = .orthographic;
    view.ortho_size = 2;
    return view;
}

/// What is drawn over the wall.
const Layer = enum {
    none,
    /// Small additive dots flying three pixels a frame.
    sparks,
    /// Smaller ones, no brighter than the wall they fly over: what they add to
    /// the light around them is next to nothing.
    embers,
    /// The wall embers fly over.
    bright_wall,
    /// A row of thin upright sprites moving two pixels a frame sideways.
    comb,
    /// The same row standing still.
    still_comb,
    /// A tinted window that stands still, over an edge that creeps.
    window,
    /// A white picture that fades away and is as good as gone on the last frame.
    fade,
    /// A white picture over everything, there for three frames of the last twelve.
    flash,
    /// A picture of blocks that is another one every fourth frame.
    flipbook,
    /// Soft puffs of smoke that rise.
    smoke,
    /// Bars of tinted glass moving three pixels a frame sideways.
    glass_bars,
    /// The same bars standing still, a pattern of light running over them.
    running_light,

    /// The ones that change without a surface to say so.
    const changing = [_]Layer{ .fade, .flash, .flipbook, .smoke, .glass_bars, .running_light };
};

/// What smooths the picture.
const Smoothing = enum {
    none,
    taa,
    /// Drawn at half the side and enlarged, frame by frame.
    enlarged,
    /// Drawn at half the side and rebuilt over time (`temporal_upscaler.zig`).
    rebuilt,

    fn settings(self: Smoothing) rendering_settings.Settings {
        return switch (self) {
            .none => .{},
            .taa => .{ .resolution = .{ .upscaler = .spatial } },
            .enlarged => .{ .resolution = .{ .scale = 0.5, .upscaler = .spatial } },
            .rebuilt => .{ .resolution = .{ .scale = 0.5 } },
        };
    }

    /// How many pixels of the screen one drawn pixel is wide: the comb is made
    /// that much coarser, the same in drawn pixels.
    fn side(self: Smoothing) f32 {
        return switch (self) {
            .none, .taa => 1,
            .enlarged, .rebuilt => 2,
        };
    }
};

const teeth = 12;
const blocks_across = 12;
const blocks_down = 8;

const Stage = struct {
    world: World,
    layer: Layer,
    comb: [teeth]Entity = undefined,
    blocks: [blocks_across * blocks_down]Entity = undefined,
    coarse: f32,
    panel: Entity = undefined,

    fn init(layer: Layer, taa: bool, coarse: f32) !Stage {
        var stage = Stage{ .world = World.init(allocator), .layer = layer, .coarse = coarse };
        errdefer stage.world.deinit();
        const world = &stage.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try world.setComponent(eye, components.PostProcess, .{ .taa = taa });
        const bright = layer == .embers or layer == .bright_wall;
        _ = try addBox(world, "Wall", math.vec3(0, 0, -1), math.vec3(20, 20, 0.1), if (bright) "#a0a0a0" else "#303038", 1);
        switch (layer) {
            .none, .bright_wall => {},
            .sparks, .embers => {
                const fountain = try world.createNamedEntity("Sparks");
                try world.setComponent(fountain, Transform, .{ .position = math.vec3(-1.2, 0, 0) });
                try world.setComponent(fountain, components.ParticleEmitter, .{
                    .burst = 40,
                    .rate = 0,
                    .seed = 5,
                    .lifetime = 10,
                    .speed = 5.5,
                    .speed_jitter = 0.5,
                    .direction = math.vec3(1, 0, 0),
                    .spread_deg = 24,
                    .gravity = math.vec3(0, 0, 0),
                    .size_start = if (bright) 0.08 else 0.12,
                    .size_end = if (bright) 0.08 else 0.12,
                    .color_start = .{ 1, 1, 1, 1 },
                    .color_end = .{ 1, 1, 1, 1 },
                    .blend = .additive,
                });
            },
            .comb, .still_comb => for (&stage.comb, 0..) |*tooth, index| {
                var name: [16]u8 = undefined;
                tooth.* = try world.createNamedEntity(try std.fmt.bufPrint(&name, "Tooth {d}", .{index}));
                try world.setComponent(tooth.*, Transform, .{ .position = toothPosition(index, 0, coarse) });
                try world.setComponent(tooth.*, components.Sprite, .{ .size = .{ 2 * coarse * metres_per_pixel, 1.6, 0, 0 } });
            },
            .window => {
                stage.panel = try addBox(world, "Panel", math.vec3(0, 0, -0.5), math.vec3(2, 3, 0.1), "#ffffff", 1);
                world.getComponentMut(stage.panel, Transform).?.rotation = math.quatFromNormAxisAngle(math.vec3(0, 0, 1), math.toRadians(4));
                _ = try addBox(world, "Window", math.vec3(0, 0, 1), math.vec3(3.5, 3.5, 0.02), "#80c0ff", 0.4);
            },
            .fade, .flash => {
                stage.panel = try world.createNamedEntity("Picture");
                try world.setComponent(stage.panel, Transform, .{});
                try world.setComponent(stage.panel, components.Sprite, .{ .size = if (layer == .fade) .{ 2.4, 2.4, 0, 0 } else .{ 8, 8, 0, 0 } });
            },
            .flipbook => for (&stage.blocks, 0..) |*block, index| {
                var name: [16]u8 = undefined;
                block.* = try world.createNamedEntity(try std.fmt.bufPrint(&name, "Block {d}", .{index}));
                const column: f32 = @floatFromInt(index % blocks_across);
                const row: f32 = @floatFromInt(index / blocks_across);
                try world.setComponent(block.*, Transform, .{ .position = math.vec3((column - 5.5) * 0.3, (row - 3.5) * 0.3, 0) });
                try world.setComponent(block.*, components.Sprite, .{ .size = .{ 0.3, 0.3, 0, 0 } });
            },
            .smoke => {
                const chimney = try world.createNamedEntity("Smoke");
                try world.setComponent(chimney, Transform, .{ .position = math.vec3(0, -1.2, 0) });
                try world.setComponent(chimney, components.ParticleEmitter, .{
                    .rate = 30,
                    .seed = 7,
                    .lifetime = 1.6,
                    .speed = 1.4,
                    .speed_jitter = 0.3,
                    .direction = math.vec3(0, 1, 0),
                    .spread_deg = 25,
                    .gravity = math.vec3(0, 0, 0),
                    .size_start = 0.3,
                    .size_end = 1.1,
                    .color_start = .{ 0.9, 0.9, 0.95, 0.6 },
                    .color_end = .{ 0.6, 0.6, 0.65, 0 },
                    .blend = .alpha,
                });
                // A column of it is there on the first picture.
                for (0..90) |_| particles.tick(world, 1.0 / 60.0);
            },
            .glass_bars, .running_light => for (&stage.comb, 0..) |*bar, index| {
                var name: [16]u8 = undefined;
                bar.* = try addBox(world, try std.fmt.bufPrint(&name, "Bar {d}", .{index}), barPosition(index, 0), math.vec3(0.16, 2.4, 0.02), "#80c0ff", 0.5);
            },
        }
        return stage;
    }

    fn step(self: *Stage, frame: usize) void {
        switch (self.layer) {
            .none, .bright_wall, .still_comb => {},
            .sparks, .embers => particles.tick(&self.world, 1.0 / 60.0),
            .comb => for (self.comb, 0..) |tooth, index| {
                self.world.getComponentMut(tooth, Transform).?.position = toothPosition(index, frame, self.coarse);
            },
            .window => self.world.getComponentMut(self.panel, Transform).?.position[0] = @as(f32, @floatFromInt(frame)) * 0.1 * metres_per_pixel,
            .fade => self.world.getComponentMut(self.panel, components.Sprite).?.color[3] = 1 - @as(f32, @floatFromInt(frame)) / frames,
            .flash => self.world.getComponentMut(self.panel, components.Sprite).?.color[3] = if (frame + 6 >= frames and frame + 3 < frames) 0.9 else 0,
            .flipbook => {
                var random = std.Random.DefaultPrng.init(frame / 4);
                for (self.blocks) |block| self.world.getComponentMut(block, components.Sprite).?.color[3] = if (random.random().boolean()) 0.8 else 0.05;
            },
            .smoke => particles.tick(&self.world, 1.0 / 60.0),
            .glass_bars => for (self.comb, 0..) |bar, index| {
                self.world.getComponentMut(bar, Transform).?.position = barPosition(index, frame);
            },
            .running_light => for (self.comb, 0..) |bar, index| {
                self.world.getComponentMut(bar, components.MaterialComponent).?.alpha = if ((index + teeth * 8 - frame / 2) % 4 == 0) 0.9 else 0.2;
            },
        }
    }
};

fn barPosition(index: usize, frame: usize) math.Vec {
    const pixels = @as(f32, @floatFromInt(index)) * 9.3 + @as(f32, @floatFromInt(frame * 3)) - 84;
    return math.vec3(pixels * metres_per_pixel, 0, 0);
}

fn toothPosition(index: usize, frame: usize, coarse: f32) math.Vec {
    // Between pixels, each a little differently.
    const pixels = @as(f32, @floatFromInt(index)) * 5.3 + @as(f32, @floatFromInt(frame * 2)) - 54.7;
    return math.vec3(pixels * coarse * metres_per_pixel, 0, 0);
}

fn addBox(world: *World, name: []const u8, position: math.Vec, scale: math.Vec, color: []const u8, alpha: f32) !Entity {
    const box = try world.createNamedEntity(name);
    try world.setComponent(box, Transform, .{ .position = position, .scale = scale });
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial(color);
    try world.setComponent(box, components.MeshRenderer, mesh);
    try world.setComponent(box, components.MaterialComponent, .{ .unlit = true, .alpha_mode = if (alpha < 1) .blend else .@"opaque", .alpha = alpha });
    return box;
}

/// `frames` frames through one renderer.
const Film = struct {
    /// The last of them, in order.
    pictures: [kept][]u8 = @splat(&.{}),
    /// Sum of squared frame-to-frame luma changes (0..1) from frame 12 on
    /// (`taa_render_tests.zig`): over the band the window's edge crosses, and
    /// over the comb.
    flicker: f64 = 0,
    comb_flicker: f64 = 0,

    const kept = 8;

    fn deinit(self: Film) void {
        for (self.pictures) |picture| allocator.free(picture);
    }

    fn last(self: *const Film) []const u8 {
        return self.pictures[kept - 1];
    }

    fn shoot(layer: Layer, smoothing: Smoothing) !Film {
        const device = try headless.sharedDevice();
        var stage = try Stage.init(layer, smoothing == .taa, smoothing.side());
        defer stage.world.deinit();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.film = true;
        var film = Film{};
        errdefer film.deinit();
        for (0..frames) |frame| {
            stage.step(frame);
            const pixels = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &stage.world, camera().camera(), width, height, @as(f32, @floatFromInt(frame)) / 60.0, null, smoothing.settings());
            if (frame >= 12) {
                film.flicker += change(film.last(), pixels, width / 2 + 24, width / 2 + 40);
                film.comb_flicker += change(film.last(), pixels, 20, 90);
            }
            allocator.free(film.pictures[0]);
            std.mem.copyForwards([]u8, film.pictures[0 .. kept - 1], film.pictures[1..]);
            film.pictures[kept - 1] = pixels;
        }
        return film;
    }

    fn change(before: []const u8, after: []const u8, left: usize, right: usize) f64 {
        var total: f64 = 0;
        for (20..height - 20) |row| {
            for (left..right) |column| {
                const step = luma(after, row, column) - luma(before, row, column);
                total += step * step;
            }
        }
        return total;
    }
};

fn luma(pixels: []const u8, row: usize, column: usize) f64 {
    return @as(f64, @floatFromInt(pixels[(row * width + column) * 4 + 1])) / 255.0;
}

/// The light of a pixel, not the number a screen shows it with: a dot spread
/// over more pixels has no more of it.
fn lit(pixels: []const u8, row: usize, column: usize) f64 {
    return std.math.pow(f64, luma(pixels, row, column), 2.2);
}

/// The light a picture has over the wall's own.
const Light = struct {
    whole: f64 = 0,
    /// The part of it further than three pixels from any of the sharp picture's.
    astray: f64 = 0,

    fn of(pixels: []const u8, wall: []const u8, sharp: []const u8) Light {
        var light = Light{};
        for (0..height) |row| {
            for (0..width) |column| {
                const over = @max(lit(pixels, row, column) - lit(wall, row, column), 0);
                light.whole += over;
                if (!isNear(sharp, wall, row, column)) light.astray += over;
            }
        }
        return light;
    }

    /// On the mean of the films' last frames: where the samples of one frame fall on
    /// something no wider than they are apart is luck.
    fn ofFilms(film: *const Film, wall: *const Film, sharp: *const Film) Light {
        var light = Light{};
        for (film.pictures, wall.pictures, sharp.pictures) |picture, plain, clear| {
            const one = of(picture, plain, clear);
            light.whole += one.whole / Film.kept;
            light.astray += one.astray / Film.kept;
        }
        return light;
    }

    fn isNear(sharp: []const u8, wall: []const u8, row: usize, column: usize) bool {
        for (row -| 3..@min(row + 4, height)) |near_row| {
            for (column -| 3..@min(column + 4, width)) |near_column| {
                if (luma(sharp, near_row, near_column) - luma(wall, near_row, near_column) > 0.02) return true;
            }
        }
        return false;
    }
};

test "sparks keep their light through TAA and in a rebuilt picture, and leave none behind them" {
    for ([_]Layer{ .sparks, .embers }, [_]Layer{ .none, .bright_wall }) |layer, behind| {
        const sharp = try Film.shoot(layer, .none);
        defer sharp.deinit();
        for ([_]Smoothing{ .taa, .rebuilt }, [_]Smoothing{ .none, .enlarged }) |smoothing, one_frame| {
            const wall = try Film.shoot(behind, smoothing);
            defer wall.deinit();
            const smooth = try Film.shoot(layer, smoothing);
            defer smooth.deinit();
            // Drawn at half the side a spark is wider, in one frame alone too.
            const alone = try Film.shoot(layer, one_frame);
            defer alone.deinit();
            const without = Light.ofFilms(&alone, &wall, &sharp);
            const with = Light.ofFilms(&smooth, &wall, &sharp);
            errdefer std.debug.print("\n[{t}, {t}] light {d:.1}, then {d:.1}, {d:.2} of it astray\n", .{ layer, smoothing, without.whole, with.whole, with.astray });
            if (support.printMode()) std.debug.print("{t}, {t}: light {d:.1}, then {d:.1}, {d:.2} of it astray\n", .{ layer, smoothing, without.whole, with.whole, with.astray });
            try std.testing.expect(without.whole > 15);
            try std.testing.expect(with.whole > without.whole * 0.85);
            try std.testing.expect(with.whole < without.whole * 1.2);
            try std.testing.expect(with.astray < with.whole * 0.03);
        }
    }
}

/// How far the picture's columns differ from their neighbours over the comb.
fn contrast(pixels: []const u8) f64 {
    var total: f64 = 0;
    for (45..75) |row| {
        for (40..120) |column| total += @abs(luma(pixels, row, column + 1) - luma(pixels, row, column));
    }
    return total;
}

/// How far the last frames of two films are apart, of 255.
fn apart(one: *const Film, two: *const Film) f64 {
    var sum: f64 = 0;
    for (one.pictures, two.pictures) |left, right| sum += picture_error.rms(left, right) / Film.kept;
    return sum;
}

test "what fades, flashes, turns a page or slides over glass is seen as it is, with nothing of what it was" {
    var stale: usize = 0;
    for (Layer.changing) |layer| {
        const sharp = try Film.shoot(layer, .none);
        defer sharp.deinit();
        const alone = try Film.shoot(layer, .enlarged);
        defer alone.deinit();
        for ([_]Smoothing{ .taa, .rebuilt }) |smoothing| {
            const smooth = try Film.shoot(layer, smoothing);
            defer smooth.deinit();
            const off = [2]f64{ apart(&sharp, &alone), apart(&sharp, &smooth) };
            if (support.printMode()) std.debug.print("{t}, {t}: {d:.2} of 255 off, {d:.2} from one frame at half the side\n", .{ layer, smoothing, off[1], off[0] });
            var buffer: [64]u8 = undefined;
            for (smooth.pictures[4..], 4..) |picture, which| try picture_error.dump(try std.fmt.bufPrint(&buffer, "layers-{t}-{t}-{d}", .{ layer, smoothing, which }), picture, width, height);
            for (sharp.pictures[4..], 4..) |picture, which| try picture_error.dump(try std.fmt.bufPrint(&buffer, "layers-{t}-every-pixel-{d}", .{ layer, which }), picture, width, height);
            if (off[1] < @max(off[0] * 1.15, 4)) continue;
            stale += 1;
            std.debug.print("\n[{t}, {t}] {d:.2} of 255 off, {d:.2} from one frame at half the side\n", .{ layer, smoothing, off[1], off[0] });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), stale);
}

test "sprites on the move stay sharp through TAA" {
    const sharp = try Film.shoot(.comb, .none);
    defer sharp.deinit();
    const smooth = try Film.shoot(.comb, .taa);
    defer smooth.deinit();
    const without = contrast(sharp.last());
    const with = contrast(smooth.last());
    errdefer std.debug.print("\n[comb] contrast {d:.1}, {d:.1} through TAA\n", .{ without, with });
    if (support.printMode()) std.debug.print("moving sprites: contrast {d:.1}, {d:.1} through TAA\n", .{ without, with });
    try std.testing.expect(without > 100);
    try std.testing.expect(with > without * 0.8);
}

test "a rebuilt picture shows sprites on the move as sharp as one frame can, and still ones calmly" {
    const enlarged = try Film.shoot(.comb, .enlarged);
    defer enlarged.deinit();
    const rebuilt = try Film.shoot(.comb, .rebuilt);
    defer rebuilt.deinit();
    const still = try Film.shoot(.still_comb, .rebuilt);
    defer still.deinit();
    const sharp = [2]f64{ contrast(enlarged.last()), contrast(rebuilt.last()) };
    errdefer std.debug.print("\n[comb, rebuilt] contrast {d:.1} from one frame, {d:.1} over time; flicker energy {d:.2} standing still, {d:.2} moving\n", .{ sharp[0], sharp[1], still.comb_flicker, rebuilt.comb_flicker });
    if (support.printMode()) std.debug.print("sprites, rebuilt: contrast {d:.1} from one frame, {d:.1} over time; flicker energy {d:.2} standing still, {d:.2} moving\n", .{ sharp[0], sharp[1], still.comb_flicker, rebuilt.comb_flicker });
    try std.testing.expect(sharp[1] > sharp[0] * 0.9);
    try std.testing.expect(still.comb_flicker < rebuilt.comb_flicker * 0.02);
}

test "TAA goes on smoothing sprites that stand still" {
    const smooth = try Film.shoot(.still_comb, .taa);
    defer smooth.deinit();
    // What the jitter alone does to them: every frame sharp, none like the last.
    const moving = try Film.shoot(.comb, .taa);
    defer moving.deinit();
    errdefer std.debug.print("\n[still comb] flicker energy {d:.2}, {d:.2} moving\n", .{ smooth.comb_flicker, moving.comb_flicker });
    if (support.printMode()) std.debug.print("still sprites: flicker energy {d:.2}, {d:.2} moving\n", .{ smooth.comb_flicker, moving.comb_flicker });
    try std.testing.expect(smooth.comb_flicker < moving.comb_flicker * 0.02);
}

test "TAA goes on smoothing what a still window shows" {
    const rough = try Film.shoot(.window, .none);
    defer rough.deinit();
    const smooth = try Film.shoot(.window, .taa);
    defer smooth.deinit();
    errdefer std.debug.print("\n[window] flicker energy {d:.2} -> {d:.2}\n", .{ rough.flicker, smooth.flicker });
    if (support.printMode()) std.debug.print("behind a window: flicker energy {d:.2} -> {d:.2}\n", .{ rough.flicker, smooth.flicker });
    try std.testing.expect(rough.flicker > 1);
    try std.testing.expect(smooth.flicker < rough.flicker * 0.4);
}

test "a frame without layers compares none, and the last one's are looked for once" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.film = true;
    var stage = try Stage.init(.none, true, 1);
    defer stage.world.deinit();
    const Draw = struct {
        fn draw(world: *World, through: *world_renderer.WorldRenderer, from: *headless.HeadlessDevice) !void {
            allocator.free(try headless.renderToPixelsWithSettings(allocator, through, from.instance, world, camera().camera(), width, height, 0, null, Smoothing.settings(.taa)));
        }
    };
    for (0..3) |_| try Draw.draw(&stage.world, &renderer, device);
    try std.testing.expect(renderer.layer_change == null);
    // A sprite is followed by its own vectors, and is no layer.
    const sprite = try stage.world.createNamedEntity("Sprite");
    try stage.world.setComponent(sprite, Transform, .{});
    try stage.world.setComponent(sprite, components.Sprite, .{});
    try Draw.draw(&stage.world, &renderer, device);
    try std.testing.expect(renderer.layer_change == null);
    const pane = try stage.world.createNamedEntity("Pane");
    try stage.world.setComponent(pane, Transform, .{});
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try stage.world.setComponent(pane, components.MeshRenderer, mesh);
    try stage.world.setComponent(pane, components.MaterialComponent, .{ .unlit = true, .alpha_mode = .blend, .alpha = 0.5 });
    try Draw.draw(&stage.world, &renderer, device);
    const with = renderer.layer_change.?.last.?;
    try std.testing.expect(with.any);
    stage.world.destroyEntity(pane);
    for (0..3) |_| try Draw.draw(&stage.world, &renderer, device);
    // One frame saw it gone; the two after it had nothing to look for.
    try std.testing.expectEqual(with.frame + 1, renderer.layer_change.?.last.?.frame);
    try std.testing.expect(!renderer.layer_change.?.last.?.any);
}

//! **A soft sun with and without the blocks of its map**, on a device
//! (docs/RENDERING.md → "Soft shadows"): the same picture, byte for byte, and
//! most of its pixels never read the map. `Stage` draws each frame with two
//! renderers; the second reads the map for every pixel.
//!
//! Its pixels share their rays by fours, but on the one renderer that cannot (`Adapter.readsForDrawnPixelsOnly`: Linux in software):
//! a graphics card, and Windows in software, draw the shared form here.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const presets = @import("../environment/presets.zig");
const reference_picture = @import("reference_picture.zig");
const shadow_changes = @import("shadow_changes_render_tests.zig");
const compute = @import("compute.zig");
const adapter_class = @import("adapter_class.zig");
const constants = @import("constants.zig");
const headless = @import("headless.zig");
const shadow_keep = @import("shadow_keep.zig");
const sun_blocks = @import("sun_blocks.zig");
const submit = @import("submit.zig");
const forward = @import("forward_pipeline.zig");
const world_renderer = @import("world_renderer.zig");
const WorldRenderer = world_renderer.WorldRenderer;

const allocator = std.testing.allocator;
const Stage = shadow_changes.Stage;

fn twoWays(name: []const u8, width: u32, height: u32) !*Stage {
    const stage = try Stage.create(name, .{ .against = .fresh, .width = width, .height = height });
    // Also where so small a picture does without them.
    stage.renderers[0].pipeline.sun_blocks.worth = std.math.maxInt(u64);
    stage.renderers[1].pipeline.sun_blocks.on = false;
    return stage;
}

/// One frame drawn both ways: not a byte of difference.
fn frame(stage: *Stage, what: []const u8) !void {
    stage.time += 1.0 / 60.0;
    stage.frames += 1;
    const with = try stage.picture(0);
    defer allocator.free(with);
    const without = try stage.picture(1);
    defer allocator.free(without);
    reference_picture.expectExact(stage.device.repeats, with, without) catch |err| {
        std.debug.print("[sun blocks] {s}, frame {d}: {s}\n", .{ stage.name, stage.frames, what });
        try stage.save("with", with);
        try stage.save("without", without);
        return err;
    };
    try std.testing.expect(stage.renderers[0].pipeline.sun_blocks.asked);
    try std.testing.expect(!stage.renderers[1].pipeline.sun_blocks.asked);
}

/// For whoever wants to look at what the tests draw.
fn keep(stage: *Stage, what: []const u8) !void {
    const picture = try stage.picture(0);
    defer allocator.free(picture);
    try stage.save(what, picture);
}

/// A room with a window in the wall the sun shines on: a floor, four walls, a
/// ceiling with beams, a table, shelves and a chair. Seen from inside.
fn furnish(stage: *Stage) !void {
    _ = try stage.thing("cube", .{ 0, -0.1, 0 }, .{ 8.4, 0.2, 6.4 });
    _ = try stage.thing("cube", .{ 0, 2.9, 0 }, .{ 8.4, 0.2, 6.4 });
    _ = try stage.thing("cube", .{ 0, 1.4, -3.1 }, .{ 8.4, 2.8, 0.2 });
    _ = try stage.thing("cube", .{ 0, 1.4, 3.1 }, .{ 8.4, 2.8, 0.2 });
    _ = try stage.thing("cube", .{ 4.1, 1.4, 0 }, .{ 0.2, 2.8, 6.4 });
    // The wall with the window: beside, under and over it, and its bars.
    _ = try stage.thing("cube", .{ -4.1, 1.4, -2.2 }, .{ 0.2, 2.8, 2 });
    _ = try stage.thing("cube", .{ -4.1, 1.4, 2.2 }, .{ 0.2, 2.8, 2 });
    _ = try stage.thing("cube", .{ -4.1, 0.35, 0 }, .{ 0.2, 0.7, 2.4 });
    _ = try stage.thing("cube", .{ -4.1, 2.5, 0 }, .{ 0.2, 0.6, 2.4 });
    for ([_]f32{ -0.6, 0, 0.6 }) |along| _ = try stage.thing("cube", .{ -4.1, 1.45, along }, .{ 0.04, 1.5, 0.04 });
    for (0..5) |beam| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(beam)) * 1.6 - 3.2, 2.7, 0 }, .{ 0.16, 0.2, 6 });
    // A table, a chair, and shelves with things on them.
    _ = try stage.thing("cube", .{ -1.6, 0.7, 0.2 }, .{ 1.2, 0.05, 0.8 });
    for ([_][2]f32{ .{ -2.1, -0.1 }, .{ -1.1, -0.1 }, .{ -2.1, 0.5 }, .{ -1.1, 0.5 } }) |leg| _ = try stage.thing("cylinder", .{ leg[0], 0.35, leg[1] }, .{ 0.05, 0.7, 0.05 });
    _ = try stage.thing("sphere", .{ -1.6, 0.85, 0.2 }, .{ 0.25, 0.25, 0.25 });
    _ = try stage.thing("cube", .{ -0.4, 0.4, 1.2 }, .{ 0.7, 0.4, 0.7 });
    _ = try stage.thing("cube", .{ -0.1, 0.8, 1.2 }, .{ 0.12, 0.8, 0.7 });
    for (0..4) |shelf| {
        const height = @as(f32, @floatFromInt(shelf)) * 0.5 + 0.3;
        _ = try stage.thing("cube", .{ 3.8, height, -1 }, .{ 0.35, 0.04, 2.4 });
        for (0..9) |book| _ = try stage.thing("cube", .{ 3.8, height + 0.17, @as(f32, @floatFromInt(book)) * 0.25 - 2 }, .{ 0.22, 0.3, 0.12 });
    }
    stage.look(.{ 2.6, 1.7, 2.2 }, .{ -2.2, 0.8, -0.6 });
}

test "a room under a soft sun is the same picture with the blocks of its map" {
    for ([_]u32{ 1, 3 }) |cascades| {
        var buffer: [64]u8 = undefined;
        const stage = try twoWays(try std.fmt.bufPrint(&buffer, "a room, {d} cascades", .{cascades}), 320, 200);
        defer stage.destroy();
        _ = try stage.environment(.{ .shadow_quality = .medium });
        try furnish(stage);
        const sun = try stage.sunlight(.{ 1, -0.55, 0.12 }, cascades);
        for ([_]f32{ 0.1, 0.6, 3 }) |softness| {
            stage.light(sun).shadow_softness = softness;
            for (0..3) |step| {
                const along = @as(f32, @floatFromInt(step)) * 0.4;
                stage.look(.{ 2.6 - along, 1.7, 2.2 }, .{ -2.2, 0.8, -0.6 });
                try frame(stage, "inside");
            }
            if (cascades == 3) try keep(stage, if (softness == 3) "inside, very soft" else if (softness == 0.6) "inside" else "inside, hardly soft");
        }
        // From outside the light falls on the walls aslant.
        stage.look(.{ -9, 5, 6 }, .{ 0, 1, 0 });
        try frame(stage, "outside");
        if (cascades == 3) try keep(stage, "outside");
    }
}

test "a fence and a thin wire keep every pixel of their soft shadows, also where the map goes round" {
    for ([_]struct { cascades: u32, softness: f32, blend: f32 }{
        .{ .cascades = 1, .softness = 0.6, .blend = 0.1 },
        .{ .cascades = 2, .softness = 0.1, .blend = 0.4 },
        .{ .cascades = 3, .softness = 3, .blend = 0.1 },
        .{ .cascades = 4, .softness = 0.6, .blend = 0.5 },
    }) |kind| {
        var buffer: [64]u8 = undefined;
        const stage = try twoWays(try std.fmt.bufPrint(&buffer, "a fence, {d} cascades", .{kind.cascades}), 320, 200);
        defer stage.destroy();
        _ = try stage.environment(.{ .shadow_quality = .low });
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 60, 0.5, 60 });
        for (0..80) |post| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(post)) * 0.35 - 7, 0.6, 0 }, .{ 0.05, 1.2, 0.05 });
        for ([_]f32{ 0.4, 1 }) |height| _ = try stage.thing("cube", .{ 7, height, 0 }, .{ 28, 0.05, 0.03 });
        // A wire four millimetres thick, high over the ground.
        _ = try stage.thing("cube", .{ 7, 3, 1.5 }, .{ 40, 0.004, 0.004 });
        const sun = try stage.sunlight(.{ 0.3, -1, 0.5 }, kind.cascades);
        stage.light(sun).shadow_softness = kind.softness;
        stage.light(sun).cascade_blend = kind.blend;
        // Along the fence in strides of metres: the near map's window goes round its edges in a few of them.
        for (0..9) |step| {
            const along = @as(f32, @floatFromInt(step)) * 1.7;
            stage.look(.{ along - 5, 2.2, 4 }, .{ along - 3.5, 0.2, 0.4 });
            try frame(stage, "the camera walks");
        }
        try keep(stage, "at the end");
    }
}

test "the blocks follow what moves through a kept map" {
    const stage = try twoWays("what moves", 320, 200);
    defer stage.destroy();
    _ = try stage.environment(.{ .shadow_quality = .medium });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 40, 0.5, 40 });
    for (0..6) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index)) * 2 - 5, 1, -2 }, .{ 0.4, 2, 0.4 });
    const ball = try stage.thing("sphere", .{ -4, 1.5, 1 }, .{ 0.8, 0.8, 0.8 });
    const post = try stage.thing("cube", .{ 3, 1, 1.5 }, .{ 0.3, 2, 0.3 });
    const sun = try stage.sunlight(.{ 0.4, -1, -0.3 }, 2);
    stage.light(sun).shadow_softness = 1.5;
    stage.look(.{ 0, 6, 8 }, .{ 0, 0, 0 });
    // Until all that stands still is in the maps.
    for (0..shadow_changes.at_rest) |_| {
        stage.time += 1.0 / 60.0;
        try stage.drawOnly(0);
        try stage.drawOnly(1);
    }
    const blocks = &stage.renderers[0].pipeline.sun_blocks;
    const at_rest = blocks.made_passes;
    try frame(stage, "all stands still");
    try std.testing.expectEqual(at_rest, blocks.made_passes);
    const before = blocks.made_blocks;
    for (0..8) |step| {
        stage.place(ball).position[0] = @as(f32, @floatFromInt(step)) * 0.9 - 4;
        if (step == 4) stage.place(post).position[2] = -3;
        if (step == 6) stage.drawn(post).visible = false;
        try frame(stage, "a ball flies by");
    }
    try std.testing.expect(blocks.made_passes > at_rest);
    // Only around what moved: two whole maps of 2048 are 655,360 blocks.
    try std.testing.expect(blocks.made_blocks - before < 8 * 200_000);
    // The camera walks off and comes back, the sun turns and the map changes its size.
    for ([_]f32{ 3, 9, 30, 9, 0 }) |along| {
        stage.look(.{ along, 6, 8 }, .{ along, 0, 0 });
        try frame(stage, "the camera goes and comes");
    }
    stage.light(sun).shadow_cascades = 3;
    try frame(stage, "another cascade");
    stage.light(sun).shadow_softness = 0;
    stage.time += 1.0 / 60.0;
    try stage.drawOnly(0);
    try stage.drawOnly(1);
    // A hard sun holds no room for them.
    try std.testing.expectEqual(@as(u64, 0), blocks.bytes());
    stage.light(sun).shadow_softness = 0.6;
    try frame(stage, "soft again over a map that was kept");
    try keep(stage, "at the end");
}

/// Fill the sun's map of `renderer` with one depth behind its back: a kept map
/// is not drawn again while nothing changes, so whoever reads it reads this.
fn overwrite(stage: *Stage, renderer: *WorldRenderer, depth: f32) !void {
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(stage.device.device, null);
    for (0..renderer.pipeline.sun_shadow_layers) |layer| {
        const view = forward.createArrayLayerView(renderer.pipeline.csm_texture, @intCast(layer), "sun_layer");
        defer wgpu.wgpuTextureViewRelease(view);
        var attachment = std.mem.zeroes(wgpu.WGPURenderPassDepthStencilAttachment);
        attachment.view = view;
        attachment.depthLoadOp = wgpu.WGPULoadOp_Clear;
        attachment.depthStoreOp = wgpu.WGPUStoreOp_Store;
        attachment.depthClearValue = depth;
        attachment.stencilReadOnly = @intFromBool(true);
        var pass = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
        pass.depthStencilAttachment = &attachment;
        const drawn = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass);
        wgpu.wgpuRenderPassEncoderEnd(drawn);
        wgpu.wgpuRenderPassEncoderRelease(drawn);
    }
    submit.submitEncoder(stage.device.queue, encoder, "overwrite");
}

/// How many pixels of `which` another map under them changes: one that is all
/// lit, and one that is all dark.
fn readers(stage: *Stage, which: usize) ![2]usize {
    const renderer = &stage.renderers[which];
    const true_picture = try stage.picture(which);
    defer allocator.free(true_picture);
    const drawn = renderer.shadow_maps.drawnPasses();
    var changed: [2]usize = @splat(0);
    for (&changed, [_]f32{ 1, 0 }) |*count, depth| {
        try overwrite(stage, renderer, depth);
        const picture = try stage.picture(which);
        defer allocator.free(picture);
        for (0..picture.len / 4) |pixel| {
            if (!std.mem.eql(u8, true_picture[pixel * 4 ..][0..4], picture[pixel * 4 ..][0..4])) count.* += 1;
        }
    }
    // Nothing drew the map again meanwhile.
    try std.testing.expectEqual(drawn, renderer.shadow_maps.drawnPasses());
    return changed;
}

test "most pixels under a soft sun never read its map, and few of them all 48 times" {
    const stage = try twoWays("who reads the map", 320, 200);
    defer stage.destroy();
    _ = try stage.environment(.{ .shadow_quality = .medium });
    try furnish(stage);
    const sun = try stage.sunlight(.{ 1, -0.55, 0.12 }, 3);
    stage.light(sun).shadow_softness = 0.6;
    for (0..shadow_changes.at_rest) |_| {
        stage.time += 1.0 / 60.0;
        try stage.drawOnly(0);
        try stage.drawOnly(1);
    }
    const with = try readers(stage, 0);
    const without = try readers(stage, 1);
    std.debug.print("\n[sun blocks] pixels that an all lit map changes: {d} with the blocks, {d} without; that an all dark one changes: {d} and {d}\n", .{ with[0], without[0], with[1], without[1] });
    try std.testing.expect(without[0] > 320 * 200 / 4);
    // In the deep of a shadow nothing is read.
    try std.testing.expect(with[0] * 2 < without[0]);
    // What is dark after one read stays so on a dark map: this is an edge, or nearly one.
    try std.testing.expect(with[1] * 5 < without[0]);
}

test "ground that a low sun shines on aslant is known without its map read 48 times" {
    // Within a block such ground is before itself by more than the bias allows for.
    const stage = try twoWays("a low sun", 320, 200);
    defer stage.destroy();
    _ = try stage.environment(.{ .shadow_quality = .medium });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 60, 0.5, 60 });
    for (0..5) |post| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(post)) * 2.5 - 5, 0.5, 0 }, .{ 0.4, 1, 0.4 });
    const sun = try stage.sunlight(.{ 0.8, -0.6, 0.3 }, 1);
    stage.look(.{ 0, 5, 9 }, .{ 0, 0, 0 });
    for ([_]f32{ 0.3, 0.6, 1.2, 3 }) |softness| {
        stage.light(sun).shadow_softness = softness;
        for (0..shadow_changes.at_rest) |_| try frame(stage, "it stands");
        if (softness == 0.6) try keep(stage, "a low sun");
        // Under a wider one the search tells how wide the filter is, so its reads count here.
        if (softness > 1) continue;
        const with = try readers(stage, 0);
        const without = try readers(stage, 1);
        std.debug.print("\n[sun blocks] a low sun, {d} degrees wide: an all dark map changes {d} pixels, and {d} without the blocks\n", .{ softness, with[1], without[1] });
        try std.testing.expect(without[1] > 320 * 200 / 3);
        try std.testing.expect(with[1] * 5 < without[1]);
        for (&stage.renderers) |*renderer| renderer.shadow_maps.forget();
    }
}

test "lamps keep their light in the frame in which the sun gets its size, and in the one in which it loses it" {
    // The blocks lie in the buffer that says which lamps reach which part of the picture, and it is made anew for them.
    const stage = try twoWays("lamps beside a soft sun", 320, 180);
    defer stage.destroy();
    const surroundings = try stage.environment(.{ .shadow_quality = .medium });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 16, 0.5, 16 });
    _ = try stage.thing("cube", .{ 1, 0.5, 0 }, .{ 1, 1, 1 });
    const sun = try stage.sunlight(.{ 0.4, -1, -0.3 }, 2);
    stage.light(sun).intensity = 0.4;
    const lamp = try stage.lamp(.point, .{ -2, 1.5, 1 }, 6, 8);
    try stage.rest(3);
    const steps = [_]struct { softness: f32, quality: @TypeOf(stage.settings(surroundings).shadow_quality) }{
        .{ .softness = 1, .quality = .medium },
        .{ .softness = 1, .quality = .high },
        .{ .softness = 0, .quality = .high },
    };
    for (steps) |step| {
        stage.light(sun).shadow_softness = step.softness;
        stage.settings(surroundings).shadow_quality = step.quality;
        const bytes = stage.renderers[0].pipeline.sun_blocks.bytes();
        const first = try stage.picture(0);
        defer allocator.free(first);
        try std.testing.expect(stage.renderers[0].pipeline.sun_blocks.bytes() != bytes);
        const next = try stage.picture(0);
        defer allocator.free(next);
        try reference_picture.expectExact(stage.device.repeats, first, next);
    }
    const lit = try stage.picture(0);
    defer allocator.free(lit);
    stage.light(lamp).intensity = 0;
    const dark = try stage.picture(0);
    defer allocator.free(dark);
    try std.testing.expect(!std.mem.eql(u8, lit, dark));
}

test "a sun that turns does without the blocks where they cost more than they save, and has them once it stands" {
    const stage = try twoWays("a sun that turns", 320, 200);
    defer stage.destroy();
    const blocks = &stage.renderers[0].pipeline.sun_blocks;
    blocks.worth = sun_blocks.blocks_a_pixel;
    _ = try stage.environment(.{ .shadow_quality = .medium });
    try furnish(stage);
    const sun = try stage.sunlight(.{ 1, -0.55, 0.12 }, 3);
    stage.light(sun).shadow_softness = 0.6;
    try frame(stage, "the first");
    // The first frame is not worth them. It stands, and before long all have them, once.
    try std.testing.expectEqualSlices(bool, &.{ false, false, false }, blocks.used[0..3]);
    const all = 3 * 256 * 256 * sun_blocks.reaches.len;
    for (0..40) |_| try frame(stage, "it stands");
    try std.testing.expectEqualSlices(bool, &.{ true, true, true }, blocks.used[0..3]);
    try std.testing.expectEqual(@as(u64, all), blocks.made_blocks);
    // The first turn after a long rest may be the only one. From the second on they are left out.
    for (0..8) |step| {
        stage.place(sun).rotation = presets.rotationToward(math.vec3(1, -0.55, 0.14 + 0.02 * @as(f32, @floatFromInt(step))));
        try frame(stage, "it turns");
        if (step > 0) try std.testing.expectEqualSlices(bool, &.{ false, false, false }, blocks.used[0..3]);
    }
    try std.testing.expect(blocks.made_blocks <= 2 * all);
    const turned = blocks.made_blocks;
    for (0..40) |_| try frame(stage, "it stands again");
    try std.testing.expectEqualSlices(bool, &.{ true, true, true }, blocks.used[0..3]);
    try std.testing.expectEqual(turned + all, blocks.made_blocks);
}

test "a pixel past the edge of its triangle reads a texture for the pixels beside it, but on the one renderer known for that" {
    // The four pixels of a quad share the rays of a soft sun (`sun_see`), also where some lie past the edge of the triangle and are there for the
    // others alone. No adapter says whether it runs such pixels to their end, so this asks: they alone read a white texture, and
    // tell the drawn ones. Where that comes out black, `sunConstants` has every pixel follow all the rays, and the tests here draw that.
    const source =
        \\struct Corner { @builtin(position) at: vec4<f32>, @location(0) inside: f32 };
        \\@group(0) @binding(0) var white: texture_2d<f32>;
        \\@vertex fn vs(@builtin(vertex_index) corner: u32) -> Corner {
        \\    var places = array<vec2<f32>, 3>(vec2<f32>(-0.9, -0.8), vec2<f32>(0.9, -0.5), vec2<f32>(-0.4, 0.9));
        \\    return Corner(vec4<f32>(places[corner], 0.0, 1.0), select(0.0, 1.0, corner == 0u));
        \\}
        \\@fragment fn fs(in: Corner) -> @location(0) vec4<f32> {
        \\    var own: f32 = 1.0;
        \\    if (in.inside < 0.0) {
        \\        own = textureLoad(white, vec2<i32>(in.at.xy), 0).x;
        \\    }
        \\    let to = 1.0 - 2.0 * vec2<f32>(vec2<i32>(in.at.xy) & vec2<i32>(1));
        \\    let told = min(own + to.x * dpdxFine(own), own + to.y * dpdyFine(own));
        \\    return vec4<f32>(told, told, told, 1.0);
        \\}
    ;
    const side = 64;
    const device = try headless.sharedDevice();
    var white = try world_renderer.ColorTarget.create(device.device, side, side);
    defer white.deinit();
    var target = try world_renderer.ColorTarget.create(device.device, side, side);
    defer target.deinit();

    const module = forward.createShaderModule(device.device, "past the edge", source);
    defer wgpu.wgpuShaderModuleRelease(module);
    const color = wgpu.WGPUColorTargetState{ .format = world_renderer.target_format, .writeMask = wgpu.WGPUColorWriteMask_All };
    var fragment = std.mem.zeroes(wgpu.WGPUFragmentState);
    fragment.module = module;
    fragment.entryPoint = .{ .data = "fs", .length = 2 };
    fragment.targetCount = 1;
    fragment.targets = &color;
    var wanted = std.mem.zeroes(wgpu.WGPURenderPipelineDescriptor);
    wanted.vertex.module = module;
    wanted.vertex.entryPoint = .{ .data = "vs", .length = 2 };
    wanted.primitive.topology = wgpu.WGPUPrimitiveTopology_TriangleList;
    wanted.primitive.frontFace = wgpu.WGPUFrontFace_CCW;
    wanted.primitive.cullMode = wgpu.WGPUCullMode_None;
    wanted.multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = 0 };
    wanted.fragment = &fragment;
    const pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device.device, &wanted);
    defer wgpu.wgpuRenderPipelineRelease(pipeline);
    const layout = wgpu.wgpuRenderPipelineGetBindGroupLayout(pipeline, 0);
    defer wgpu.wgpuBindGroupLayoutRelease(layout);
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupEntry);
    entry.textureView = white.view;
    const group = wgpu.wgpuDeviceCreateBindGroup(device.device, &.{ .nextInChain = null, .label = .{ .data = "white", .length = 5 }, .layout = layout, .entryCount = 1, .entries = &entry });
    defer wgpu.wgpuBindGroupRelease(group);

    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
    for ([_]wgpu.WGPUTextureView{ white.view, target.view }) |view| {
        var attachment = std.mem.zeroes(wgpu.WGPURenderPassColorAttachment);
        attachment.view = view;
        attachment.depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED;
        attachment.loadOp = wgpu.WGPULoadOp_Clear;
        attachment.storeOp = wgpu.WGPUStoreOp_Store;
        attachment.clearValue = .{ .r = 1, .g = 1, .b = 1, .a = 1 };
        var described = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
        described.colorAttachmentCount = 1;
        described.colorAttachments = &attachment;
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &described);
        if (view == target.view) {
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        }
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
    }
    submit.submitEncoder(device.queue, encoder, "past the edge");
    const picture = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(picture);
    var missed: u32 = 0;
    for (0..side * side) |pixel| missed += @intFromBool(picture[pixel * 4] < 128);
    std.debug.print("past the edge of a triangle: {d} drawn pixels were told nothing\n", .{missed});
    try std.testing.expectEqual(adapter_class.current().readsForDrawnPixelsOnly(), missed > 0);
}

/// A map of the sun's kind that a fragment shader writes.
pub const DepthMap = struct {
    device: *headless.HeadlessDevice,
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    pipeline: wgpu.WGPURenderPipeline,

    /// `source` has a `vs` that covers the map and hands on its instance, and a `fs` for the depth.
    pub fn init(device: *headless.HeadlessDevice, source: []const u8, side: u32, layers: u32) DepthMap {
        const texture = wgpu.wgpuDeviceCreateTexture(device.device, &.{
            .nextInChain = null,
            .label = .{ .data = "noise", .length = 5 },
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = side, .height = side, .depthOrArrayLayers = layers },
            .format = wgpu.WGPUTextureFormat_Depth32Float,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        const module = forward.createShaderModule(device.device, "noise", source);
        defer wgpu.wgpuShaderModuleRelease(module);
        const face = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
        var state = std.mem.zeroes(wgpu.WGPUDepthStencilState);
        state.format = wgpu.WGPUTextureFormat_Depth32Float;
        state.depthWriteEnabled = @intFromBool(true);
        state.depthCompare = wgpu.WGPUCompareFunction_Always;
        state.stencilFront = face;
        state.stencilBack = face;
        var fragment = std.mem.zeroes(wgpu.WGPUFragmentState);
        fragment.module = module;
        fragment.entryPoint = .{ .data = "fs", .length = 2 };
        var wanted = std.mem.zeroes(wgpu.WGPURenderPipelineDescriptor);
        wanted.vertex.module = module;
        wanted.vertex.entryPoint = .{ .data = "vs", .length = 2 };
        wanted.primitive.topology = wgpu.WGPUPrimitiveTopology_TriangleList;
        wanted.primitive.frontFace = wgpu.WGPUFrontFace_CCW;
        wanted.primitive.cullMode = wgpu.WGPUCullMode_None;
        wanted.multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = 0 };
        wanted.depthStencil = &state;
        wanted.fragment = &fragment;
        return .{
            .device = device,
            .texture = texture,
            .view = wgpu.wgpuTextureCreateView(texture, null),
            .pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device.device, &wanted),
        };
    }

    pub fn deinit(self: *DepthMap) void {
        wgpu.wgpuRenderPipelineRelease(self.pipeline);
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
    }

    /// Write `rect` of a layer anew.
    pub fn draw(self: *const DepthMap, layer: u32, rect: shadow_keep.Rect, seed: u32) void {
        const view = forward.createArrayLayerView(self.texture, layer, "noise");
        defer wgpu.wgpuTextureViewRelease(view);
        var attachment = std.mem.zeroes(wgpu.WGPURenderPassDepthStencilAttachment);
        attachment.view = view;
        attachment.depthLoadOp = wgpu.WGPULoadOp_Load;
        attachment.depthStoreOp = wgpu.WGPUStoreOp_Store;
        attachment.stencilReadOnly = @intFromBool(true);
        var described = std.mem.zeroes(wgpu.WGPURenderPassDescriptor);
        described.depthStencilAttachment = &attachment;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device.device, null);
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &described);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuRenderPassEncoderSetScissorRect(pass, @intCast(rect.x0), @intCast(rect.y0), @intCast(rect.x1 - rect.x0), @intCast(rect.y1 - rect.y0));
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, seed);
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
        submit.submitEncoder(self.device.queue, encoder, "noise");
    }
};

/// One with something else in every texel, that a test can work out too.
const Noise = struct {
    const side = 256;
    const layers = 2;
    const source =
        \\struct Corner { @builtin(position) at: vec4<f32>, @location(0) @interpolate(flat) seed: u32 };
        \\@vertex fn vs(@builtin(vertex_index) corner: u32, @builtin(instance_index) seed: u32) -> Corner {
        \\    return Corner(vec4<f32>(f32(corner & 1u) * 4.0 - 1.0, f32(corner >> 1u) * 4.0 - 1.0, 0.0, 1.0), seed);
        \\}
        \\@fragment fn fs(in: Corner) -> @builtin(frag_depth) f32 {
        \\    let texel = vec2<u32>(in.at.xy);
        \\    return f32((texel.x * 7919u + texel.y * 104729u + texel.x * texel.y * 31u + in.seed) % 65521u) / 65536.0;
        \\}
    ;

    /// What `source` writes.
    fn depth(across: u32, down: u32, seed: u32) f32 {
        return @as(f32, @floatFromInt((across *% 7919 +% down *% 104729 +% across *% down *% 31 +% seed) % 65521)) / 65536.0;
    }

    map: DepthMap,
    /// What is in every texel by now.
    texels: [layers][side * side]f32 = @splat(@splat(0)),

    /// Write `rect` of a layer anew.
    fn draw(self: *Noise, layer: u32, rect: shadow_keep.Rect, seed: u32) void {
        self.map.draw(layer, rect, seed);
        for (@intCast(rect.y0)..@intCast(rect.y1)) |down| for (@intCast(rect.x0)..@intCast(rect.x1)) |across| {
            self.texels[layer][down * side + across] = depth(@intCast(across), @intCast(down), seed);
        };
    }
};

test "every block holds the nearest and the farthest texel as far as its level reaches, also round the map's edge" {
    const device = try headless.sharedDevice();
    var noise = Noise{ .map = .init(device, Noise.source, Noise.side, Noise.layers) };
    defer noise.map.deinit();
    var blocks = sun_blocks.SunBlocks.init(device.device, device.queue);
    defer blocks.deinit();
    try std.testing.expect(blocks.resize(Noise.side, Noise.layers, false));
    blocks.asked = true;
    blocks.worth = std.math.maxInt(u64);
    const before = constants.TOTAL_CLUSTERS * 8;
    const buffer = compute.createStorageBuffer(device.device, "blocks", before + blocks.bytes());
    defer wgpu.wgpuBufferRelease(buffer);

    // Both layers whole; then a part in the middle of one, and one of the other that goes round a corner.
    const across = shadow_keep.Rect{ .x0 = 250, .y0 = 253, .x1 = 261, .y1 = 258 };
    for (0..Noise.layers) |layer| noise.draw(@intCast(layer), .square(Noise.side), @intCast(layer * 977));
    for ([_]?[constants.MAX_SUN_CASCADES]shadow_keep.Region{ null, .{ .of(.{ .x0 = 97, .y0 = 40, .x1 = 131, .y1 = 47 }), .of(across), .none, .none } }) |drawn| {
        if (drawn) |parts| for (parts[0..Noise.layers], 0..) |*region, layer| for (region.slice()) |rect| {
            var tiles: [4]shadow_keep.Tile = undefined;
            for (shadow_keep.tiles(rect, Noise.side, &tiles)) |tile| noise.draw(@intCast(layer), tile.rect, 40_000);
        };
        blocks.plan(if (drawn) |*parts| parts else null, 1);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
        blocks.record(encoder, noise.map.view, buffer);
        const back = compute.createReadbackBuffer(device.device, "blocks", blocks.bytes());
        defer wgpu.wgpuBufferRelease(back);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, buffer, before, back, 0, blocks.bytes());
        submit.submitEncoder(device.queue, encoder, "blocks");
        const bytes = compute.mapBufferSync(device.instance, back, blocks.bytes()) orelse return error.NoAnswer;
        defer wgpu.wgpuBufferUnmap(back);
        const known: []const [2]f32 = @alignCast(std.mem.bytesAsSlice([2]f32, bytes[0..blocks.bytes()]));
        const wide = Noise.side / sun_blocks.block;
        for (0..Noise.layers) |layer| for (sun_blocks.reaches, 0..) |reach, level| for (0..wide * wide) |place| {
            var nearest: f32 = 1;
            var farthest: f32 = 0;
            const long: usize = @intCast(sun_blocks.block + 2 * reach);
            for (0..long) |y| for (0..long) |x| {
                const column = (place % wide * sun_blocks.block + x + Noise.side - @as(usize, @intCast(reach))) % Noise.side;
                const row = (place / wide * sun_blocks.block + y + Noise.side - @as(usize, @intCast(reach))) % Noise.side;
                const texel = noise.texels[layer][row * Noise.side + column];
                nearest = @min(nearest, texel);
                farthest = @max(farthest, texel);
            };
            std.testing.expectEqual([2]f32{ nearest, farthest }, known[(layer * sun_blocks.reaches.len + level) * wide * wide + place]) catch |err| {
                std.debug.print("[sun blocks] layer {d}, level {d}, block {d} {d}\n", .{ layer, level, place % wide, place / wide });
                return err;
            };
        };
    }
}

/// Ground aslant to the light, with a box on it and a pit in it.
const Aslant = struct {
    const slope = [2]f32{ 0.0004, -0.0003 };
    const source =
        \\@vertex fn vs(@builtin(vertex_index) corner: u32) -> @builtin(position) vec4<f32> {
        \\    return vec4<f32>(f32(corner & 1u) * 4.0 - 1.0, f32(corner >> 1u) * 4.0 - 1.0, 0.0, 1.0);
        \\}
        \\@fragment fn fs(@builtin(position) at: vec4<f32>) -> @builtin(frag_depth) f32 {
        \\    let ground = 0.5 + dot(at.xy - 128.0, vec2<f32>(0.0004, -0.0003));
        \\    let box = all(abs(at.xy - vec2<f32>(60.0, 80.0)) < vec2<f32>(9.0));
        \\    let pit = all(abs(at.xy - vec2<f32>(190.0, 180.0)) < vec2<f32>(9.0));
        \\    return ground - select(0.0, 0.05, box) + select(0.0, 0.05, pit);
        \\}
    ;
};

/// What a block knows as a bound (`Bound` in sun_blocks.wgsl).
const Bound = struct {
    before: f32,
    slope: [2]f32,
    farthest: f32,

    fn of(numbers: [3]u32) Bound {
        const halves: [2]f16 = @bitCast(numbers[1]);
        return .{ .before = @bitCast(numbers[0]), .slope = .{ @as(f32, halves[0]) / 65536, @as(f32, halves[1]) / 65536 }, .farthest = @bitCast(numbers[2]) };
    }
};

test "nothing within a block's reach lies before its bound, and on ground aslant that is the ground" {
    const device = try headless.sharedDevice();
    const wide = Noise.side / sun_blocks.block;
    for ([_][]const u8{ Noise.source, Aslant.source }, 0..) |source, case| {
        var map = DepthMap.init(device, source, Noise.side, 2);
        defer map.deinit();
        map.draw(0, .square(Noise.side), 977);
        const texels = try texelsOf(device, &map);
        defer allocator.free(texels);
        var blocks = sun_blocks.SunBlocks.init(device.device, device.queue);
        defer blocks.deinit();
        try std.testing.expect(blocks.resize(Noise.side, 1, true));
        blocks.asked = true;
        blocks.worth = std.math.maxInt(u64);
        const before = constants.TOTAL_CLUSTERS * 8;
        const buffer = compute.createStorageBuffer(device.device, "blocks", before + blocks.bytes());
        defer wgpu.wgpuBufferRelease(buffer);
        blocks.plan(null, 1);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
        blocks.record(encoder, map.view, buffer);
        const back = compute.createReadbackBuffer(device.device, "blocks", blocks.bytes());
        defer wgpu.wgpuBufferRelease(back);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, buffer, before, back, 0, blocks.bytes());
        submit.submitEncoder(device.queue, encoder, "blocks");
        const bytes = compute.mapBufferSync(device.instance, back, blocks.bytes()) orelse return error.NoAnswer;
        defer wgpu.wgpuBufferUnmap(back);
        const known: []const [3]u32 = @alignCast(std.mem.bytesAsSlice([3]u32, bytes[0..blocks.bytes()]));
        for (sun_blocks.reaches, 0..) |reach, level| {
            var flat: usize = 0;
            for (0..wide * wide) |place| {
                const bound = Bound.of(known[level * wide * wide + place]);
                errdefer std.debug.print("[sun blocks] map {d}, level {d}, block {d} {d}: {any}\n", .{ case, level, place % wide, place / wide, bound });
                var farthest: f32 = 0;
                // How far behind the bound the nearest thing lies.
                var least: f32 = 1;
                const long: usize = @intCast(sun_blocks.block + 2 * reach);
                for (0..long) |y| for (0..long) |x| {
                    const column = (place % wide * sun_blocks.block + x + Noise.side - @as(usize, @intCast(reach))) % Noise.side;
                    const row = (place / wide * sun_blocks.block + y + Noise.side - @as(usize, @intCast(reach))) % Noise.side;
                    const texel = texels[row * Noise.side + column];
                    const half = @as(f32, @floatFromInt(long)) / 2 - 0.5;
                    const off = [2]f32{ @as(f32, @floatFromInt(x)) - half, @as(f32, @floatFromInt(y)) - half };
                    least = @min(least, texel - (bound.before + off[0] * bound.slope[0] + off[1] * bound.slope[1]));
                    farthest = @max(farthest, texel);
                };
                // As far as the lit shader trusts it (`SUN_BLOCK_ROUNDING`).
                try std.testing.expect(least > -0.0000005);
                try std.testing.expectEqual(farthest, bound.farthest);
                if (least < 0.000002 and @abs(bound.slope[0] - Aslant.slope[0]) < 0.000001 and @abs(bound.slope[1] - Aslant.slope[1]) < 0.000001) flat += 1;
            }
            // All but what has the box, a pit's edge under its middle or the map's edge within reach.
            if (case == 1 and level < 3) try std.testing.expect(flat * 2 > wide * wide);
        }
    }
}

/// Every texel of a map's first layer.
fn texelsOf(device: *headless.HeadlessDevice, map: *const DepthMap) ![]f32 {
    const size = Noise.side * Noise.side * 4;
    const back = compute.createReadbackBuffer(device.device, "texels", size);
    defer wgpu.wgpuBufferRelease(back);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
    var from = std.mem.zeroes(wgpu.WGPUTexelCopyTextureInfo);
    from.texture = map.texture;
    from.aspect = wgpu.WGPUTextureAspect_DepthOnly;
    var to = std.mem.zeroes(wgpu.WGPUTexelCopyBufferInfo);
    to.buffer = back;
    to.layout.bytesPerRow = Noise.side * 4;
    to.layout.rowsPerImage = Noise.side;
    wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &from, &to, &.{ .width = Noise.side, .height = Noise.side, .depthOrArrayLayers = 1 });
    submit.submitEncoder(device.queue, encoder, "texels");
    const bytes = compute.mapBufferSync(device.instance, back, size) orelse return error.NoAnswer;
    defer wgpu.wgpuBufferUnmap(back);
    return allocator.dupe(f32, @alignCast(std.mem.bytesAsSlice(f32, bytes[0..size])));
}

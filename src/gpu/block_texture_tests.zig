//! **Compressed textures on a real device** (docs/ASSETS.md → "Compressed
//! textures"): the adapter decodes the encoder's blocks to what the encoder
//! said, and a lit, bumpy wall drawn with them is the same wall for a quarter
//! of the memory.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const block_encode = @import("../image/block_encode.zig");
const block_samples = @import("../image/block_encode_tests.zig");
const png = @import("../image/png.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const texture_mod = @import("../assets/texture.zig");
const material_fixture = @import("../assets/material_fixture.zig");
const material_tests = @import("gltf_material_render_tests.zig");
const Entity = @import("../ecs/world.zig").Entity;
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const reference_picture = @import("reference_picture.zig");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

const read_source =
    \\@group(0) @binding(0) var picture: texture_2d<f32>;
    \\@group(0) @binding(1) var<storage, read_write> texels: array<vec4<f32>>;
    \\@compute @workgroup_size(8, 8) fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    let size = textureDimensions(picture);
    \\    if (id.x < size.x && id.y < size.y) {
    \\        texels[id.y * size.x + id.x] = textureLoad(picture, vec2<i32>(id.xy), 0);
    \\    }
    \\}
;

fn device() !*headless.HeadlessDevice {
    const shared = try headless.sharedDevice();
    if (wgpu.wgpuDeviceHasFeature(shared.device, wgpu.WGPUFeatureName_TextureCompressionBC) == 0) return error.SkipZigTest;
    return shared;
}

/// The texels of a one-level chain as a shader reads them, 0 to 255.
fn shown(chain: *const mip_chain.Chain) ![][4]f32 {
    const shared = try device();
    var texture = texture_mod.Texture.fromChain(shared.device, shared.queue, chain, .linear);
    defer texture.deinit();
    const size = @as(u64, chain.width()) * chain.height() * 16;
    var entry = compute.storageBufferEntry(0, true);
    entry.buffer = std.mem.zeroes(@TypeOf(entry.buffer));
    entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = 0 };
    var pipeline = compute.ComputePipeline.init(shared.device, "block_read", read_source, "main", &.{ entry, compute.storageBufferEntry(1, false) });
    defer pipeline.deinit();
    const storage = compute.createStorageBuffer(shared.device, "texels", size);
    defer wgpu.wgpuBufferRelease(storage);
    const readback = compute.createReadbackBuffer(shared.device, "texels_back", size);
    defer wgpu.wgpuBufferRelease(readback);
    var picture = compute.bufferBindGroupEntry(0, null, 0);
    picture.textureView = texture.view;
    const group = pipeline.createBindGroup(&.{ picture, compute.bufferBindGroupEntry(1, storage, size) });
    defer wgpu.wgpuBindGroupRelease(group);
    compute.ComputePass.dispatchAndCopy(shared.device, shared.queue, &pipeline, group, (chain.width() + 7) / 8, (chain.height() + 7) / 8, 1, storage, readback, size);
    const mapped = compute.mapBufferSync(shared.instance, readback, size) orelse return error.NotMapped;
    defer wgpu.wgpuBufferUnmap(readback);
    const out = try allocator.alloc([4]f32, size / 16);
    @memcpy(std.mem.sliceAsBytes(out), mapped[0..@intCast(size)]);
    for (out) |*texel| {
        for (texel) |*value| value.* *= 255;
    }
    return out;
}

const across = 64;

/// `blocks` of 4x4 as a chain of one level, `across` of them in a row.
fn chainOf(slot: *[1]mip_chain.Level, bytes: []u8, coding: mip_chain.Coding) mip_chain.Chain {
    const rows: u32 = @intCast(bytes.len / coding.blockBytes() / across);
    slot[0] = .{ .width = across * 4, .height = rows * 4, .rgba = bytes };
    return .{ .wanted = 1, .slots = slot, .built = 1, .coding = coding };
}

fn texelOf(texels: []const [4]f32, block: usize, pixel: usize) [4]f32 {
    const x = block % across * 4 + pixel % 4;
    const y = block / across * 4 + pixel / 4;
    return texels[y * across * 4 + x];
}

test "block textures: the adapter shows every BC7, BC5 and BC4 block as the encoder said it would" {
    const kinds = std.enums.values(block_samples.Sample.Kind);
    const count = across * kinds.len * 2;
    var sample = block_samples.Sample{};
    var pixels: [count]block_encode.Pixels = undefined;
    var said: [count]f32 = undefined;
    var bytes: [count * block_encode.block_bytes]u8 = undefined;
    for (&pixels, &said, 0..) |*block, *err, index| {
        block.* = sample.next(kinds[index / across % kinds.len]);
        const encoded = block_encode.encodeBc7(block);
        err.* = encoded.err;
        @memcpy(bytes[index * block_encode.block_bytes ..][0..block_encode.block_bytes], &encoded.bytes);
    }
    var slot: [1]mip_chain.Level = undefined;
    var chain = chainOf(&slot, &bytes, .bc7);
    const colors = try shown(&chain);
    defer allocator.free(colors);
    for (pixels, said, 0..) |block, err, index| {
        var total: f32 = 0;
        for (block, 0..) |pixel, at| {
            for (texelOf(colors, index, at), pixel) |value, wanted| {
                const off = @round(value) - @as(f32, @floatFromInt(wanted));
                total += off * off;
            }
        }
        try std.testing.expectEqual(err, total);
    }

    // A software adapter decodes BC5's steps between two ends in 8-bit integers: lavapipe
    // divides by 7 (or 5) and rounds down, up to 6/7 of a level under the step, past what a
    // GPU's rounding gives. BC7 above is exact on it; BC5 is checked on a GPU.
    if ((try device()).software) {
        std.debug.print("a software adapter rounds BC5's steps down to 8 bits; skipping the BC5 half\n", .{});
        return;
    }

    var values: [across * 4][16][2]f32 = undefined;
    var lines: [values.len * block_encode.block_bytes]u8 = undefined;
    for (&values, 0..) |*block, index| {
        for (block, sample.next(.ramp)) |*pair, pixel| pair.* = .{ @floatFromInt(pixel[0]), @floatFromInt(pixel[1]) };
        @memcpy(lines[index * block_encode.block_bytes ..][0..block_encode.block_bytes], &block_encode.encodeBc5(block).bytes);
    }
    chain = chainOf(&slot, &lines, .bc5);
    const normals = try shown(&chain);
    defer allocator.free(normals);
    for (0..values.len) |index| {
        const block = lines[index * block_encode.block_bytes ..][0..block_encode.block_bytes];
        const steps = [2][16]f32{
            block_samples.decodeLine(std.mem.readInt(u64, block[0..8], .little)),
            block_samples.decodeLine(std.mem.readInt(u64, block[8..16], .little)),
        };
        for (0..16) |at| {
            const texel = texelOf(normals, index, at);
            // An adapter may round the steps between two ends its own way.
            for (steps, texel[0..2]) |line, value| try std.testing.expectApproxEqAbs(line[at], value, 0.6);
            // What `texel_normal` (scene_uniforms.wgsl) knows such a map by.
            try std.testing.expectEqual(@as(f32, 0), texel[2]);
        }
    }

    // One number is the first of the two, in a texture of half the bytes.
    var halves: [values.len * 8]u8 = undefined;
    for (0..values.len) |index| halves[index * 8 ..][0..8].* = lines[index * block_encode.block_bytes ..][0..8].*;
    chain = chainOf(&slot, &halves, .bc4);
    const singles = try shown(&chain);
    defer allocator.free(singles);
    for (normals, singles) |two, one| try std.testing.expectEqual([4]f32{ two[0], 0, 0, 255 }, one);
}

// ─── A wall ────────────────────────────────────────────────────────────────

const side = 256;
const wall_camera = world_renderer.EntityCamera{ .pos = .{ 0, 0, 5, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 0.8, .near = 0.1, .far = 100 };

const Wall = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    renderer: world_renderer.WorldRenderer,
    world: World,
    entity: Entity,

    fn init(sidecar: ?[]const u8) !Wall {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "assets");
        inline for (.{ "color", "normal" }) |name| {
            const rgba = try allocator.alloc(u8, side * side * 4);
            defer allocator.free(rgba);
            for (0..side * side) |index| {
                const x: f32 = @floatFromInt(index % side);
                const y: f32 = @floatFromInt(index / side);
                // Bricks: rounded joints over a mottled red.
                const wave = [2]f32{ @sin(x * std.math.tau / 32), @sin(y * std.math.tau / 16) };
                const mottle = @sin(x * 0.31 + @sin(y * 0.17) * 2) * 14;
                const pixel = if (comptime std.mem.eql(u8, name, "color"))
                    [3]f32{ 150 + mottle + wave[1] * 20, 84 + mottle, 62 + mottle * 0.5 }
                else slope: {
                    const bend = [2]f32{ wave[0] * 0.35, wave[1] * 0.35 };
                    break :slope [3]f32{ (bend[0] + 1) * 127.5, (bend[1] + 1) * 127.5, (@sqrt(1 - bend[0] * bend[0] - bend[1] * bend[1]) + 1) * 127.5 };
                };
                for (rgba[index * 4 ..][0..3], pixel) |*out, value| out.* = @intFromFloat(@round(value));
                rgba[index * 4 + 3] = 255;
            }
            const bytes = try png.encodeRgba(allocator, side, side, rgba);
            defer allocator.free(bytes);
            try tmp.dir.writeFile(io, .{ .sub_path = "assets/" ++ name ++ ".png", .data = bytes });
            if (sidecar) |text| try tmp.dir.writeFile(io, .{ .sub_path = "assets/" ++ name ++ ".png.import.json", .data = text });
        }
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(root);
        const shared = try device();
        var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
        errdefer renderer.deinit();
        renderer.setAssetRoot(root);

        var world = World.init(allocator);
        errdefer world.deinit();
        const wall = try world.createNamedEntity("Wall");
        try world.setComponent(wall, Transform, .{ .scale = math.vec3(4, 4, 0.2) });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial("assets/color.png");
        try world.setComponent(wall, components.MeshRenderer, mesh);
        var material = components.MaterialComponent{ .roughness = 0.6 };
        material.setNormalTexture("assets/normal.png");
        try world.setComponent(wall, components.MaterialComponent, material);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, .{ .rotation = .{ -0.3, 0.3, 0.1, 0.9 } });
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional });
        return .{ .tmp = tmp, .root = root, .renderer = renderer, .world = world, .entity = wall };
    }

    fn deinit(self: *Wall) void {
        self.world.deinit();
        self.renderer.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn wear(self: *Wall, occlusion: []const u8, roughness: []const u8) !void {
        var material = self.world.getComponent(self.entity, components.MaterialComponent).?.*;
        material.setOcclusionTexture(occlusion);
        material.setMetallicRoughnessTexture(roughness);
        try self.world.setComponent(self.entity, components.MaterialComponent, material);
    }

    /// The picture with the textures loaded as `mode` has them.
    fn draw(self: *Wall, mode: texture_cook.Mode) ![]u8 {
        self.renderer.assets.clear();
        self.renderer.assets.prepare.textures = mode;
        const shared = try device();
        return headless.renderToPixels(allocator, &self.renderer, shared.instance, &self.world, wall_camera.camera(), 320, 320, 0, null);
    }
};

fn rms(a: []const u8, b: []const u8) f32 {
    var total: f64 = 0;
    for (a, b) |x, y| {
        const off = @as(f64, @floatFromInt(x)) - @as(f64, @floatFromInt(y));
        total += off * off;
    }
    return @floatCast(@sqrt(total / @as(f64, @floatFromInt(a.len))));
}

test "block textures: a lit, bumpy wall is the same wall for a quarter of the memory" {
    var wall = try Wall.init(null);
    defer wall.deinit();
    const exact = try wall.draw(.exact);
    defer allocator.free(exact);
    const before = wall.renderer.gpuMemory().textures;
    // Nothing made yet: the same texels.
    const missing = try wall.draw(.kept);
    defer allocator.free(missing);
    try reference_picture.expectSame(exact, missing);
    const blocks = try wall.draw(.cook);
    defer allocator.free(blocks);
    // The two smallest levels are still a whole block each.
    try std.testing.expectApproxEqAbs(@as(f32, 4), @as(f32, @floatFromInt(before)) / @as(f32, @floatFromInt(wall.renderer.gpuMemory().textures)), 0.01);
    const off = rms(exact, blocks);
    try std.testing.expect(off > 0 and off < 1);
    // And from what was kept, the very same picture.
    const kept = try wall.draw(.kept);
    defer allocator.free(kept);
    try reference_picture.expectSame(blocks, kept);
}

test "block textures: an occlusion of its own takes half of what a colour does; packed with the roughness it is that picture" {
    var wall = try Wall.init(null);
    defer wall.deinit();
    const bytes = try wall.tmp.dir.readFileAlloc(io, "assets/color.png", allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try wall.tmp.dir.writeFile(io, .{ .sub_path = "assets/occlusion.png", .data = bytes });
    try wall.wear("assets/occlusion.png", "");
    const exact = try wall.draw(.exact);
    defer allocator.free(exact);
    const blocks = try wall.draw(.cook);
    defer allocator.free(blocks);
    const off = rms(exact, blocks);
    try std.testing.expect(off > 0 and off < 1);
    const assets = &wall.renderer.assets;
    const occlusion = assets.materialTexture("assets/occlusion.png", .single).?;
    const color = assets.materialTexture("assets/color.png", .color).?;
    try std.testing.expectEqual(mip_chain.Coding.bc4, occlusion.coding);
    try std.testing.expectEqual(color.byteCount(), occlusion.byteCount() * 2);
    try std.testing.expectEqual(@as(usize, 0), assets.number_maps.count());

    try wall.wear("assets/occlusion.png", "assets/occlusion.png");
    const packed_in = try wall.draw(.cook);
    defer allocator.free(packed_in);
    try std.testing.expectEqual(@as(usize, 0), assets.single_maps.count());
    try std.testing.expectEqual(@as(usize, 1), assets.number_maps.count());
}

/// Both halves lean 45 degrees, the left one to the right and the right one
/// up, with a ripple over them.
fn leaning(rgba: []u8) void {
    for (0..side) |y| for (0..side) |x| {
        const ripple = 12 * @sin(@as(f32, @floatFromInt(x + y)) * 0.2);
        const lean: u8 = @intFromFloat(206 + ripple);
        rgba[(y * side + x) * 4 ..][0..4].* = if (x < side / 2) .{ lean, 128, 218, 255 } else .{ 128, lean, 218, 255 };
    };
}

test "block textures: a bump leans the same way in blocks, lit from either side, and so does a clear coat's" {
    _ = try device();
    var stage: material_tests.Stage = undefined;
    try stage.init();
    defer stage.deinit();
    // Every level of both, whatever the picture shows: the memory is compared.
    stage.settings.textures = .{ .streaming = false };
    const bumps = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(bumps);
    leaning(bumps);
    const white = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(white);
    @memset(white, 255);
    const pictures = [_]material_fixture.Picture{
        .{ .width = side, .height = side, .rgba = bumps },
        .{ .width = side, .height = side, .rgba = white },
    };
    const rough = "\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.6,0.6,0.6,1],\"metallicFactor\":0,\"roughnessFactor\":1}";
    const coat = "{\"pbrMetallicRoughness\":{\"baseColorFactor\":[0,0,0,1],\"metallicFactor\":0,\"roughnessFactor\":1},\"extensions\":{\"KHR_materials_clearcoat\":{\"clearcoatFactor\":1,\"clearcoatRoughnessFactor\":0.6,\"clearcoatTexture\":{\"index\":1},\"clearcoatNormalTexture\":{\"index\":0}}}}";
    for ([_][]const u8{ "{" ++ rough ++ ",\"normalTexture\":{\"index\":0}}", coat }, [_]f32{ 40, 10 }) |material, apart| {
        const spec = material_fixture.Spec{ .pictures = &pictures, .materials = material };
        var brightness: [2][4]f32 = undefined;
        var memory: [2]u64 = undefined;
        for ([_]texture_cook.Mode{ .exact, .cook }, &brightness, &memory) |mode, *seen, *held| {
            stage.renderer.assets.clear();
            stage.renderer.assets.prepare.textures = mode;
            for (seen, [_][3]f32{ .{ 4, 0, 1 }, .{ -4, 0, 1 }, .{ 0, 4, 1 }, .{ 0, -4, 1 } }, 0..) |*value, at, index| {
                stage.lamp = at;
                const shot = try stage.draw(spec, null);
                defer shot.deinit();
                value.* = shot.luma(if (index < 2) 0.35 else 0.65, 0.5);
                if (index == 0) held.* = stage.renderer.gpuMemory().textures;
            }
            try std.testing.expect(seen[0] > seen[1] + apart);
            try std.testing.expect(seen[2] > seen[3] + apart);
        }
        for (brightness[0], brightness[1]) |plain, blocks| try std.testing.expectApproxEqAbs(plain, blocks, 1.5);
        try std.testing.expectApproxEqAbs(@as(f32, 4), @as(f32, @floatFromInt(memory[0])) / @as(f32, @floatFromInt(memory[1])), 0.02);
    }
}

test "block textures: a file's own settings keep its texels, and so does a picture sampled texel by texel" {
    for ([_][]const u8{ "{\"compress\": false}", "{\"filter\": \"nearest\"}" }) |sidecar| {
        var wall = try Wall.init(sidecar);
        defer wall.deinit();
        const exact = try wall.draw(.exact);
        defer allocator.free(exact);
        const asked = try wall.draw(.cook);
        defer allocator.free(asked);
        try reference_picture.expectSame(exact, asked);
    }
}

test "block textures: a live host draws at once, and the blocks made beside it take over; a packaged game makes none" {
    for ([_]bool{ true, false }) |cooks| {
        var wall = try Wall.init(null);
        defer wall.deinit();
        const shared = try device();
        const exact = try wall.draw(.exact);
        defer allocator.free(exact);
        wall.renderer.setAssetLoading(.background);
        const assets = &wall.renderer.assets;
        assets.cooks = cooks;
        assets.prepare.textures = .kept;
        assets.clear();
        var target = try world_renderer.ColorTarget.create(shared.device, 320, 320);
        defer target.deinit();
        // The texels as they are first, then each map in its blocks.
        var first: ?mip_chain.Coding = null;
        for (0..4000) |_| {
            try wall.renderer.render(&wall.world, wall_camera.camera(), &target, 0);
            const color = assets.color_maps.get("assets/color.png") orelse continue;
            const normal = assets.normal_maps.get("assets/normal.png") orelse continue;
            const shown_as = .{ (color orelse continue).coding, (normal orelse continue).coding };
            if (first == null) first = shown_as[0];
            if (shown_as[0] == .bc7 and shown_as[1] == .bc5) break;
            if (!cooks and assets.pendingCount() == 0) break;
            try std.Io.sleep(io, .fromMilliseconds(2), .awake);
        } else return error.NeverCompressed;
        try std.testing.expectEqual(mip_chain.Coding.rgba8, first.?);
        try std.testing.expectEqual(cooks, assets.cooker != null);
        const late = try headless.renderToPixels(allocator, &wall.renderer, shared.instance, &wall.world, wall_camera.camera(), 320, 320, 0, null);
        defer allocator.free(late);
        const off = rms(exact, late);
        try std.testing.expect(if (cooks) off > 0 and off < 1 else off == 0);

        // The project's own files are the ones it had.
        var folder = try wall.tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer folder.close(io);
        var walker = try folder.walk(allocator);
        defer folder_walk.end(&walker, io);
        var files: usize = 0;
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file and !std.mem.startsWith(u8, entry.path, ".zigame")) files += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), files);
    }
}

test "block textures: which host uses them, makes them and writes them" {
    const shared = try device();
    var renderer = world_renderer.WorldRenderer.init(allocator, shared.device, shared.queue);
    defer renderer.deinit();
    const made = @import("../assets/cooker.zig").worthwhile;
    for ([_]struct { use: @import("world_detail.zig").Use, textures: texture_cook.Mode, levels: bool, cooks: bool, read_only: bool }{
        .{ .use = .live, .textures = .kept, .levels = true, .cooks = made, .read_only = false },
        .{ .use = .packaged, .textures = .kept, .levels = true, .cooks = false, .read_only = true },
        .{ .use = .measured, .textures = if (made) .cook else .kept, .levels = true, .cooks = false, .read_only = false },
        .{ .use = .still, .textures = .exact, .levels = false, .cooks = false, .read_only = false },
    }) |host| {
        renderer.setAssetUse(host.use);
        const prepare = renderer.assets.prepare;
        try std.testing.expectEqual(host.textures, prepare.textures);
        try std.testing.expectEqual(host.levels, prepare.levels);
        try std.testing.expectEqual(host.cooks, renderer.assets.cooks);
        try std.testing.expectEqual(host.read_only, prepare.read_only);
    }
}

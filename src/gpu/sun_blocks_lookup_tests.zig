//! **What a soft sun's shadow answers from the blocks of its map is what its reads
//! would give**, bit for bit but for the last one of a sum (`sun_known` in `sun_soft.wgsl`,
//! docs/RENDERING.md → "Soft shadows"), also where a picture seldom looks: a search that
//! ends just past what a level of the blocks knows, a pixel on the line between two texels
//! or at the map's edge, a surface a hair before or behind another. A compute pass asks
//! both ways at made-up places and counts the answers that differ.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const constants = @import("constants.zig");
const forward = @import("forward_pipeline.zig");
const headless = @import("headless.zig");
const shadow_system = @import("shadow_system.zig");
const submit = @import("submit.zig");
const sun_blocks = @import("sun_blocks.zig");
const render = @import("sun_blocks_render_tests.zig");

/// The map's side, and how many places a round asks along each side.
const side = 512;
const across = 512;
const layers = constants.MAX_SUN_CASCADES;
/// Four million places in all: enough to see a search looked up two texels too narrow.
const rounds = 16;

/// A layer of each kind: thin bars at the light over far ground, and slits in dark
/// ground, both also so far apart that only the widest search finds one; ground aslant
/// with boxes on it; and depths one step of a float apart, in patches.
const maps =
    \\struct Corner { @builtin(position) at: vec4<f32>, @location(0) @interpolate(flat) seed: u32 };
    \\@vertex fn vs(@builtin(vertex_index) corner: u32, @builtin(instance_index) seed: u32) -> Corner {
    \\    return Corner(vec4<f32>(f32(corner & 1u) * 4.0 - 1.0, f32(corner >> 1u) * 4.0 - 1.0, 0.0, 1.0), seed);
    \\}
    \\fn dealt(cell: vec2<u32>, seed: u32) -> f32 {
    \\    var word = (cell.x * 73856093u) ^ (cell.y * 19349663u) ^ (seed * 83492791u);
    \\    word = word * 747796405u + 2891336453u;
    \\    word = ((word >> ((word >> 28u) + 4u)) ^ word) * 277803737u;
    \\    return f32(((word >> 22u) ^ word) >> 8u) / 16777216.0;
    \\}
    \\@fragment fn fs(in: Corner) -> @builtin(frag_depth) f32 {
    \\    let texel = vec2<u32>(in.at.xy);
    \\    let seed = in.seed / 4u;
    \\    let half = 256u;
    \\    let apart = select(vec2<u32>(167u, 173u), vec2<u32>(29u, 43u), texel.y < half);
    \\    let bar = any((texel + seed * 13u) % apart < vec2<u32>(2u));
    \\    if (in.seed % 4u == 0u) { return select(0.9, 0.0, bar); }
    \\    if (in.seed % 4u == 1u) { return select(0.1, 1.0, bar); }
    \\    if (in.seed % 4u == 2u) {
    \\        let ground = 0.6 + dot(vec2<f32>(texel) - 256.0, vec2<f32>(0.0004, -0.0003));
    \\        let inside = all(texel % 48u < vec2<u32>(u32(dealt(texel / 48u, seed) * 40.0)));
    \\        return select(ground, ground - 0.2 * dealt(texel / 48u, seed + 1u), inside);
    \\    }
    \\    return 0.5 + 6e-8 * floor(dealt(texel / 5u, seed) * 3.0);
    \\}
;

const Found = extern struct {
    wrong: u32 = 0,
    lit: u32 = 0,
    dark: u32 = 0,
    between: u32 = 0,
    /// Those that hang on the last bit of a sum (`lookup_hair`).
    rounded: u32 = 0,
    /// Of the first that is wrong: where it is, in texels, its depth, how wide it searches, and both answers.
    first: [8]f32 = @splat(0),
};

const places =
    \\struct LookupFound { wrong: atomic<u32>, lit: atomic<u32>, dark: atomic<u32>, between: atomic<u32>, rounded: atomic<u32>, first: array<f32, 8> };
    \\@group(1) @binding(0) var<uniform> lookup_seed: vec4<u32>;
    \\@group(1) @binding(1) var<storage, read_write> lookup_found: LookupFound;
    \\fn lookup_next(state: ptr<function, u32>) -> f32 {
    \\    *state = *state * 747796405u + 2891336453u;
    \\    let word = ((*state >> ((*state >> 28u) + 4u)) ^ *state) * 277803737u;
    \\    return f32(((word >> 22u) ^ word) >> 8u) / 16777216.0;
    \\}
    \\// What a point's quad hears of its rays, and what the point makes of them and of the quad's.
    \\var<private> lookup_rays: vec4<f32> = vec4<f32>(0.0);
    \\var<private> lookup_shared: f32 = 0.0;
    \\// By so many times what a sum may be rounded the point lies deeper.
    \\var<private> lookup_hair: f32 = 0.0;
    \\fn lookup_differs(heard: vec4<f32>, known: f32, again: vec4<f32>, read: f32) -> bool {
    \\    return bitcast<u32>(heard.x) != bitcast<u32>(again.x) || !all(abs(heard - again) <= lookup_close * abs(again)) || !(abs(known - read) <= lookup_close);
    \\}
    \\@compute @workgroup_size(16, 16)
    \\fn cs_lookup(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    var state = (id.x * 73856093u) ^ (id.y * 19349663u) ^ (lookup_seed.x * 83492791u);
    \\    _ = lookup_next(&state);
    \\    let side = f32(textureDimensions(sun_shadow_map).x);
    \\    let layer = i32((id.x + id.y) % u32(textureNumLayers(sun_shadow_map)));
    \\    var uv = vec2<f32>(lookup_next(&state), lookup_next(&state));
    \\    let how = lookup_next(&state);
    \\    // By the window's edge, on the line between two texels or a hair beside it, and in a texel's middle.
    \\    if (how < 0.1) { uv.x = uv.x * 70.0 / side; }
    \\    else if (how < 0.2) { uv.y = 1.0 - uv.y * 70.0 / side; }
    \\    else if (how < 0.3) { uv = round(uv * side) / side; }
    \\    else if (how < 0.4) { uv = clamp((round(uv * side) + (lookup_next(&state) - 0.5) * 0.01) / side, vec2<f32>(0.0), vec2<f32>(1.0)); }
    \\    else if (how < 0.5) { uv = (floor(uv * side) + 0.5) / side; }
    \\    // A little before or behind what stands near it, as deep as that, or anywhere.
    \\    let corner = vec2<i32>(round(shadow_data.cascade_offsets[layer].xy * side));
    \\    let beside = vec2<i32>((vec2<f32>(lookup_next(&state), lookup_next(&state)) - 0.5) * 130.0 * lookup_next(&state));
    \\    let texel = clamp(vec2<i32>(uv * side) + beside, vec2<i32>(0), vec2<i32>(i32(side) - 1));
    \\    var depth = textureLoad(sun_shadow_map, (texel + corner) % i32(side), layer, 0);
    \\    let near = lookup_next(&state);
    \\    if (near < 0.4) { depth = depth + (lookup_next(&state) - 0.5) * pow(10.0, -7.0 * lookup_next(&state)); }
    \\    else if (near < 0.7) { depth = lookup_next(&state); }
    \\    // How wide it searches: most often about where a level ends.
    \\    let ends = array<f32, 5>(2.0, 10.0, 18.0, 34.0, 62.0);
    \\    var search = ends[u32(lookup_next(&state) * 5.0)] + lookup_next(&state) * 5.0 - 2.0;
    \\    if (lookup_next(&state) < 0.3) { search = exp2(lookup_next(&state) * 6.0); }
    \\    var params = shadow_data.cascade_params[layer];
    \\    params.y = search * params.z / (max(depth, 0.001) * shadow_data.sun_penumbra * side);
    \\    let turned = lookup_next(&state) * 6.2831853;
    \\    let lookup_tilt = vec4<f32>(lookup_next(&state), lookup_next(&state), lookup_next(&state), lookup_next(&state));
    \\    let known = lookup_ask(layer, uv, depth, params, turned, lookup_tilt);
    \\    let heard = vec4<f32>(lookup_rays.xyz, lookup_shared);
    \\    let read = lookup_ask(layer, uv, depth, vec4<f32>(params.xyz, 0.0), turned, lookup_tilt);
    \\    let again = vec4<f32>(lookup_rays.xyz, lookup_shared);
    \\    var differs = lookup_differs(heard, known, again, read);
    \\    if (differs) {
    \\        // A compiler may round a sum one way where the blocks are asked and another where they aren't, and a comparison may hang on
    \\        // that: of four million answers one on Metal. So what the reads alone say of a point a hair nearer or deeper is right as well.
    \\        for (var hair = -2; hair <= 2 && differs; hair = hair + 1) {
    \\            lookup_hair = 0.5 * f32(hair);
    \\            let beside = lookup_ask(layer, uv, depth, vec4<f32>(params.xyz, 0.0), turned, lookup_tilt);
    \\            differs = lookup_differs(heard, known, vec4<f32>(lookup_rays.xyz, lookup_shared), beside);
    \\        }
    \\        lookup_hair = 0.0;
    \\        if (!differs) { atomicAdd(&lookup_found.rounded, 1u); }
    \\    }
    \\    if (read == 1.0) { atomicAdd(&lookup_found.lit, 1u); } else if (read == 0.0) { atomicAdd(&lookup_found.dark, 1u); } else { atomicAdd(&lookup_found.between, 1u); }
    \\    if (differs && atomicAdd(&lookup_found.wrong, 1u) == 0u) {
    \\        lookup_found.first = array<f32, 8>(uv.x * side, uv.y * side, f32(layer), depth, search, known, read, 0.0);
    \\    }
    \\}
;

/// Against 1.0's bias.
const biased =
    \\const lookup_close: f32 = 0.0;
    \\fn lookup_ask(layer: i32, uv: vec2<f32>, depth: f32, params: vec4<f32>, turned: f32, tilt: vec4<f32>) -> f32 {
    \\    return sun_pcss(layer, uv, depth, params, turned);
    \\}
;

/// Along a surface of any slope, from flat to nearly edge on, or that of the ground the point stands on.
const slopes =
    \\// The view of what lies near is off here, so that nobody asks for these.
    \\const lookup_place = vec3<f32>(0.0);
    \\const lookup_normal = vec3<f32>(0.0, 1.0, 0.0);
    \\// The rays say how near things are in sums of which a compiler may round the last bit one way here and the other way there.
    \\const lookup_close: f32 = 0.00001;
    \\fn lookup_ask(layer: i32, uv: vec2<f32>, depth: f32, params: vec4<f32>, turned: f32, tilt: vec4<f32>) -> f32 {
    \\    let side = f32(textureDimensions(sun_shadow_map).x);
    \\    var slope = (tilt.xy - 0.5) * pow(10.0, -1.0 - 5.0 * tilt.z);
    \\    var stands = depth;
    \\    if (layer == 2 && tilt.z < 0.7) {
    \\        let at = uv * side + round(shadow_data.cascade_offsets[layer].xy * side);
    \\        slope = vec2<f32>(0.0004, -0.0003);
    \\        stands = 0.6 + dot(at - floor(at / side) * side - 256.5, slope) - pow(10.0, -2.0 - 5.0 * tilt.w);
    \\    }
    \\    // The last bits of the depth, and of the place in the map times the slope.
    \\    stands = stands + lookup_hair * (1.2e-7 + 3e-5 * (abs(slope.x) + abs(slope.y)));
    \\    // What throws a shadow may have to lie further before the surface than what is asked about.
    \\    let spare = max(tilt.w - 0.5, 0.0) * pow(10.0, -1.0 - 5.0 * tilt.x);
    \\    // And the surface as much deeper as a point is moved off it.
    \\    let off = tilt.w * pow(10.0, -2.0 - 4.0 * tilt.y);
    \\    var look = sun_meets_soft(SunMeetsAt(true, uv, stands, spare, off, 0.0), layer, slope, params, turned, u32(tilt.x * 4.0), 4u);
    \\    if (look.hard < 0.0) {
    \\        // As narrow as a hard sun's: its reads, and a look at the surface itself that may be as sure as it likes.
    \\        let close = sun_meets_read(uv, layer, stands, SHADOW_TENT_PBR, false);
    \\        let without = sun_meets_read(uv, layer, stands - spare, SHADOW_TENT_PBR, false);
    \\        look.hard = select(0.0, sun_meets_edge(mix(close, max(close, without), tilt.y), SUN_MEETS_EDGE), look.beside > 0.0);
    \\    }
    \\    lookup_rays = look.rays;
    \\    lookup_shared = sun_meets_end(lookup_place, lookup_normal, look, layer, 0.5 * (look.rays + vec4<f32>(tilt.w, tilt.x, tilt.x + tilt.y, 1.0)), turned, 8.0);
    \\    return sun_meets_end(lookup_place, lookup_normal, look, layer, look.rays, turned, 8.0);
    \\}
;

/// How a shadow is found: with 1.0's bias, or along the surface.
const Way = enum { biased, slopes };

/// Ask the lit shader both ways in every round.
fn ask(way: Way) !Found {
    const device = try headless.sharedDevice();
    const zeroes = std.mem.zeroes;
    const module = forward.createShaderModule(device.device, "lookup", switch (way) {
        .biased => forward.main_shader_src ++ places ++ biased,
        .slopes => forward.main_shader_src ++ places ++ slopes,
    });
    defer wgpu.wgpuShaderModuleRelease(module);
    const constant = forward.sunConstants(true);
    const pipeline = wgpu.wgpuDeviceCreateComputePipeline(device.device, &.{
        .nextInChain = null,
        .label = .{ .data = "lookup", .length = 6 },
        .layout = null,
        .compute = .{ .nextInChain = null, .module = module, .entryPoint = .{ .data = "cs_lookup", .length = 9 }, .constantCount = constant.len, .constants = &constant },
    });
    defer wgpu.wgpuComputePipelineRelease(pipeline);
    var described = zeroes(wgpu.WGPUSamplerDescriptor);
    described.addressModeU = wgpu.WGPUAddressMode_Repeat;
    described.addressModeV = wgpu.WGPUAddressMode_Repeat;
    described.addressModeW = wgpu.WGPUAddressMode_ClampToEdge;
    described.magFilter = wgpu.WGPUFilterMode_Linear;
    described.minFilter = described.magFilter;
    described.mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest;
    described.compare = wgpu.WGPUCompareFunction_LessEqual;
    described.maxAnisotropy = 1;
    const sampler = wgpu.wgpuDeviceCreateSampler(device.device, &described);
    defer wgpu.wgpuSamplerRelease(sampler);

    var map = render.DepthMap.init(device, maps, side, layers);
    defer map.deinit();
    var blocks = sun_blocks.SunBlocks.init(device.device, device.queue);
    defer blocks.deinit();
    _ = blocks.resize(side, layers, way == .slopes);
    blocks.asked = true;
    blocks.worth = std.math.maxInt(u64);
    const size = constants.TOTAL_CLUSTERS * 8 + blocks.bytes();
    const buffer = compute.createStorageBuffer(device.device, "lookup_blocks", size);
    defer wgpu.wgpuBufferRelease(buffer);

    var sum = Found{};
    for (0..rounds) |round| {
        const seed: u32 = @intCast(round);
        for (0..layers) |layer| map.draw(@intCast(layer), .square(side), seed * 4 + @as(u32, @intCast(layer)));
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
        blocks.plan(null, 1);
        blocks.record(encoder, map.view, buffer);
        var data = zeroes(shadow_system.GpuShadowData);
        data.sun_enabled = 1;
        data.cascade_count = layers;
        data.camera_forward = .{ 0, 0, 1, shadow_system.soft_filter_taps };
        data.sun_penumbra = 0.02;
        for (0..layers) |layer| {
            // 40 metres wide, and going round somewhere else in every layer.
            data.cascade_params[layer] = .{ 40.0 / @as(f32, side), 100, 40, blocks.firstOf(layer) };
            data.cascade_offsets[layer] = .{ @as(f32, @floatFromInt((layer * 131 + round * 57) % side)) / side, @as(f32, @floatFromInt((layer * 77 + round * 191) % side)) / side, 0, 0 };
        }
        const shadows = compute.createUniformBuffer(device.device, "lookup_shadow", std.mem.asBytes(&data));
        defer wgpu.wgpuBufferRelease(shadows);
        const seeds = compute.createUniformBuffer(device.device, "lookup_seed", std.mem.asBytes(&[4]u32{ seed + 1, 0, 0, 0 }));
        defer wgpu.wgpuBufferRelease(seeds);
        const answers = compute.createStorageBuffer(device.device, "lookup_found", @sizeOf(Found));
        defer wgpu.wgpuBufferRelease(answers);
        var entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(3, buffer, size),
            compute.bufferBindGroupEntry(4, shadows, @sizeOf(shadow_system.GpuShadowData)),
            zeroes(wgpu.WGPUBindGroupEntry),
            zeroes(wgpu.WGPUBindGroupEntry),
            zeroes(wgpu.WGPUBindGroupEntry),
            zeroes(wgpu.WGPUBindGroupEntry),
        };
        entries[2].binding = 5;
        entries[2].textureView = map.view;
        entries[3].binding = 15;
        entries[3].sampler = sampler;
        // The end of a soft sun's shadow may look at the view of what lies near, too. It is off here.
        entries[4].binding = 13;
        entries[4].textureView = map.view;
        entries[5].binding = 7;
        entries[5].sampler = sampler;
        const own = [_]wgpu.WGPUBindGroupEntry{ compute.bufferBindGroupEntry(0, seeds, 16), compute.bufferBindGroupEntry(1, answers, @sizeOf(Found)) };
        const pass = wgpu.wgpuCommandEncoderBeginComputePass(encoder, null);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
        for ([_][]const wgpu.WGPUBindGroupEntry{ entries[0..if (way == .slopes) 6 else 4], &own }, 0..) |given, index| {
            const layout = wgpu.wgpuComputePipelineGetBindGroupLayout(pipeline, @intCast(index));
            defer wgpu.wgpuBindGroupLayoutRelease(layout);
            const group = wgpu.wgpuDeviceCreateBindGroup(device.device, &.{ .nextInChain = null, .label = .{ .data = "lookup", .length = 6 }, .layout = layout, .entryCount = given.len, .entries = given.ptr });
            defer wgpu.wgpuBindGroupRelease(group);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
        }
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, across / 16, across / 16, 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        const back = compute.createReadbackBuffer(device.device, "lookup", @sizeOf(Found));
        defer wgpu.wgpuBufferRelease(back);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, answers, 0, back, 0, @sizeOf(Found));
        submit.submitEncoder(device.queue, encoder, "lookup");
        const bytes = compute.mapBufferSync(device.instance, back, @sizeOf(Found)) orelse return error.NoAnswer;
        defer wgpu.wgpuBufferUnmap(back);
        const found: *const Found = @ptrCast(@alignCast(bytes));
        if (sum.wrong == 0) sum.first = found.first;
        sum.wrong += found.wrong;
        sum.rounded += found.rounded;
        sum.lit += found.lit;
        sum.dark += found.dark;
        sum.between += found.between;
    }
    return sum;
}

test "a soft sun's shadow answers from the blocks what its map's reads would give, bit for bit" {
    for (std.enums.values(Way)) |way| try sameBothWays(way);
}

fn sameBothWays(way: Way) !void {
    const found = try ask(way);
    if (found.wrong > 0) std.debug.print("[sun blocks] {s}: {d} of {d} answers differ and {d} hang on a last bit; the first at texel {d:.4} {d:.4} of layer {d}, depth {d}, a search of {d} texels: {d} from the blocks and {d} from the reads\n", .{ @tagName(way), found.wrong, rounds * across * across, found.rounded, found.first[0], found.first[1], found.first[2], found.first[3], found.first[4], found.first[5], found.first[6] });
    try std.testing.expectEqual(0, found.wrong);
    errdefer std.debug.print("[sun blocks] {s}: {any}\n", .{ @tagName(way), found });
    try std.testing.expect(found.rounded <= 8);
    // It asked in the light, in the dark and in the edge between.
    for ([_]u32{ found.lit, found.dark, found.between }) |count| try std.testing.expect(count > rounds * across * across / 20);
}

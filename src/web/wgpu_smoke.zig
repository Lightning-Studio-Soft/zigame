//! **Test (a) of the WebGPU bridge**: a small wasm32 program against the `wgpu` module, driven
//! by `tools/web/gpu-check/page.js` in headless Chrome (`node tools/web/check.mjs`). Each
//! export does one thing the engine does — clear a target, draw an indexed triangle through a
//! uniform, upload a texture and sample it, dispatch a compute pass, map a buffer back, draw
//! into the `<canvas>` surface — and hands back a handle or a number the page checks in pixels
//! or bytes. Everything goes through the C API exactly as the engine calls it; nothing here
//! knows it is in a browser except the canvas selector.
const std = @import("std");
const wgpu = @import("wgpu");

var instance: wgpu.WGPUInstance = null;
var adapter: wgpu.WGPUAdapter = null;
var device: wgpu.WGPUDevice = null;
var queue: wgpu.WGPUQueue = null;

fn text(comptime value: []const u8) wgpu.WGPUStringView {
    return .{ .data = value.ptr, .length = value.len };
}

/// Instance, adapter, device and queue, the way `gpu/headless.zig` asks for them — but with no
/// ProcessEvents loop: returns 1 only when both callbacks ran before their call returned (the
/// bridge's promise to the engine's synchronous init), 0 otherwise.
export fn smoke_init() u32 {
    instance = wgpu.wgpuCreateInstance(&wgpu.WGPUInstanceDescriptor{}) orelse return 0;
    _ = wgpu.wgpuInstanceRequestAdapter(instance, &wgpu.WGPURequestAdapterOptions{ .powerPreference = wgpu.WGPUPowerPreference_HighPerformance }, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn answer(status: wgpu.WGPURequestAdapterStatus, received: wgpu.WGPUAdapter, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (status == wgpu.WGPURequestAdapterStatus_Success) adapter = received;
            }
        }.answer,
    });
    if (adapter == null) return 0;
    _ = wgpu.wgpuAdapterRequestDevice(adapter, &wgpu.WGPUDeviceDescriptor{ .label = text("smoke") }, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn answer(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (status == wgpu.WGPURequestDeviceStatus_Success) device = received;
            }
        }.answer,
    });
    if (device == null) return 0;
    queue = wgpu.wgpuDeviceGetQueue(device) orelse return 0;
    return 1;
}

var vendor_length: u32 = 0;

/// `wgpuAdapterGetInfo`: the backend type (`WGPUBackendType_WebGPU` in a browser); the vendor
/// string's length is kept for `smoke_vendor_length`. Frees the members as the engine does.
export fn smoke_adapter_backend() u32 {
    var info: wgpu.WGPUAdapterInfo = .{};
    if (wgpu.wgpuAdapterGetInfo(adapter, &info) != wgpu.WGPUStatus_Success) return 0;
    defer wgpu.wgpuAdapterInfoFreeMembers(info);
    // What device.zig logs: the slices must be readable memory.
    const vendor = info.vendor.data[0..info.vendor.length];
    vendor_length = @intCast(vendor.len);
    return info.backendType;
}

/// The vendor string's length from the last `smoke_adapter_backend`.
export fn smoke_vendor_length() u32 {
    return vendor_length;
}

var limits: wgpu.WGPULimits = .{};
/// Every limit's name, in the order of webgpu.h.
const limit_names = @typeInfo(wgpu.WGPULimits).@"struct".field_names[1..];

/// `wgpuDeviceGetLimits`: how many limits there are to ask for (`smoke_limit`), 0 when it failed.
export fn smoke_limits() u32 {
    // Not zeroes: a field that is not written, or only half of it, has to show.
    @memset(std.mem.asBytes(&limits), 0xff);
    limits.nextInChain = null;
    return if (wgpu.wgpuDeviceGetLimits(device, &limits) == wgpu.WGPUStatus_Success) limit_names.len else 0;
}

/// The `index`th limit as the last `smoke_limits` read it.
export fn smoke_limit(index: u32) f64 {
    inline for (limit_names, 0..) |name, place| {
        if (place == index) return @floatFromInt(@field(limits, name));
    }
    return -1;
}

fn target(width: u32, height: u32, usage: wgpu.WGPUTextureUsage) wgpu.WGPUTexture {
    return wgpu.wgpuDeviceCreateTexture(device, &wgpu.WGPUTextureDescriptor{
        .label = text("smoke target"),
        .usage = usage,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
        .mipLevelCount = 1,
        .sampleCount = 1,
    });
}

const target_usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc;

fn clearPass(encoder: wgpu.WGPUCommandEncoder, view: wgpu.WGPUTextureView, color: wgpu.WGPUColor) wgpu.WGPURenderPassEncoder {
    const attachment = wgpu.WGPURenderPassColorAttachment{
        .view = view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = color,
    };
    return wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
        .label = text("smoke pass"),
        .colorAttachmentCount = 1,
        .colorAttachments = &attachment,
    });
}

fn submit(encoder: wgpu.WGPUCommandEncoder) void {
    const commands = wgpu.wgpuCommandEncoderFinish(encoder, &wgpu.WGPUCommandBufferDescriptor{ .label = text("smoke commands") });
    wgpu.wgpuQueueSubmit(queue, 1, &commands);
    wgpu.wgpuCommandBufferRelease(commands);
    wgpu.wgpuCommandEncoderRelease(encoder);
}

fn newEncoder() wgpu.WGPUCommandEncoder {
    return wgpu.wgpuDeviceCreateCommandEncoder(device, &wgpu.WGPUCommandEncoderDescriptor{ .label = text("smoke encoder") });
}

/// A `width`×`height` RGBA8 target cleared to (r, g, b, a). Returns the texture's handle.
export fn smoke_clear(width: u32, height: u32, red: f64, green: f64, blue: f64, alpha: f64) u32 {
    const texture = target(width, height, target_usage);
    const view = wgpu.wgpuTextureCreateView(texture, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const commands = newEncoder();
    const pass = clearPass(commands, view, .{ .r = red, .g = green, .b = blue, .a = alpha });
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
    submit(commands);
    return @intCast(@intFromPtr(texture));
}

fn shader(comptime label: []const u8, comptime source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = text(source),
    };
    return wgpu.wgpuDeviceCreateShaderModule(device, &wgpu.WGPUShaderModuleDescriptor{ .nextInChain = @ptrCast(&wgsl), .label = text(label) });
}

const triangle_wgsl =
    \\struct Tint { color: vec4f }
    \\@group(0) @binding(0) var<uniform> tint: Tint;
    \\struct VertexOut { @builtin(position) position: vec4f, @location(0) color: vec3f }
    \\@vertex fn vs_main(@location(0) position: vec2f, @location(1) color: vec3f) -> VertexOut {
    \\  var out: VertexOut;
    \\  out.position = vec4f(position, 0.0, 1.0);
    \\  out.color = color;
    \\  return out;
    \\}
    \\@fragment fn fs_main(input: VertexOut) -> @location(0) vec4f {
    \\  return vec4f(input.color, 1.0) * tint.color;
    \\}
;

fn buffer(label: []const u8, usage: wgpu.WGPUBufferUsage, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &wgpu.WGPUBufferDescriptor{ .label = .{ .data = label.ptr, .length = label.len }, .usage = usage, .size = size });
}

/// An indexed green triangle, tinted by a uniform to (0, 0.5, 0), over black: the vertex and
/// index buffers, the uniform bind group and the pipeline all go through the bridge. Returns
/// the target's handle; the page expects (0,128,0) at the centre and black in the corners.
export fn smoke_triangle(size: u32) u32 {
    const vertices = [_]f32{
        -0.5, -0.5, 0, 1, 0,
        0.5,  -0.5, 0, 1, 0,
        0.0,  0.5,  0, 1, 0,
    };
    const indices = [_]u16{ 0, 1, 2, 0 };
    const tint = [_]f32{ 1.0, 0.5, 1.0, 1.0 };
    const vertex_buffer = buffer("smoke vertices", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(@TypeOf(vertices)));
    defer wgpu.wgpuBufferRelease(vertex_buffer);
    const index_buffer = buffer("smoke indices", wgpu.WGPUBufferUsage_Index | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(@TypeOf(indices)));
    defer wgpu.wgpuBufferRelease(index_buffer);
    const uniform_buffer = buffer("smoke tint", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(@TypeOf(tint)));
    defer wgpu.wgpuBufferRelease(uniform_buffer);
    wgpu.wgpuQueueWriteBuffer(queue, vertex_buffer, 0, &vertices, @sizeOf(@TypeOf(vertices)));
    wgpu.wgpuQueueWriteBuffer(queue, index_buffer, 0, &indices, @sizeOf(@TypeOf(indices)));
    wgpu.wgpuQueueWriteBuffer(queue, uniform_buffer, 0, &tint, @sizeOf(@TypeOf(tint)));

    const module = shader("smoke triangle", triangle_wgsl);
    defer wgpu.wgpuShaderModuleRelease(module);
    const layout_entry = wgpu.WGPUBindGroupLayoutEntry{
        .binding = 0,
        .visibility = wgpu.WGPUShaderStage_Fragment,
        .buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = 16 },
    };
    const group_layout = wgpu.wgpuDeviceCreateBindGroupLayout(device, &wgpu.WGPUBindGroupLayoutDescriptor{ .label = text("smoke tint layout"), .entryCount = 1, .entries = &layout_entry });
    defer wgpu.wgpuBindGroupLayoutRelease(group_layout);
    const group_entry = wgpu.WGPUBindGroupEntry{ .binding = 0, .buffer = uniform_buffer, .offset = 0, .size = 16 };
    const group = wgpu.wgpuDeviceCreateBindGroup(device, &wgpu.WGPUBindGroupDescriptor{ .label = text("smoke tint group"), .layout = group_layout, .entryCount = 1, .entries = &group_entry });
    defer wgpu.wgpuBindGroupRelease(group);
    const pipeline_layout = wgpu.wgpuDeviceCreatePipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{ .label = text("smoke layout"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer wgpu.wgpuPipelineLayoutRelease(pipeline_layout);

    const attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 8, .shaderLocation = 1 },
    };
    const vertex_layout = wgpu.WGPUVertexBufferLayout{ .stepMode = wgpu.WGPUVertexStepMode_Vertex, .arrayStride = 20, .attributeCount = attributes.len, .attributes = &attributes };
    const color_target = wgpu.WGPUColorTargetState{ .format = wgpu.WGPUTextureFormat_RGBA8Unorm, .writeMask = wgpu.WGPUColorWriteMask_All };
    const pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device, &wgpu.WGPURenderPipelineDescriptor{
        .label = text("smoke triangle"),
        .layout = pipeline_layout,
        .vertex = .{ .module = module, .entryPoint = text("vs_main"), .bufferCount = 1, .buffers = &vertex_layout },
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &wgpu.WGPUFragmentState{ .module = module, .entryPoint = text("fs_main"), .targetCount = 1, .targets = &color_target },
    });
    defer wgpu.wgpuRenderPipelineRelease(pipeline);

    const texture = target(size, size, target_usage);
    const view = wgpu.wgpuTextureCreateView(texture, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const commands = newEncoder();
    const pass = clearPass(commands, view, .{ .r = 0, .g = 0, .b = 0, .a = 1 });
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, vertex_buffer, 0, wgpu.WGPU_WHOLE_SIZE);
    wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint16, 0, wgpu.WGPU_WHOLE_SIZE);
    wgpu.wgpuRenderPassEncoderDrawIndexed(pass, 3, 1, 0, 0, 0);
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
    submit(commands);
    return @intCast(@intFromPtr(texture));
}

const textured_wgsl =
    \\@group(0) @binding(0) var image: texture_2d<f32>;
    \\@group(0) @binding(1) var image_sampler: sampler;
    \\struct VertexOut { @builtin(position) position: vec4f, @location(0) uv: vec2f }
    \\@vertex fn vs_main(@builtin(vertex_index) index: u32) -> VertexOut {
    \\  let uv = vec2f(f32((index << 1u) & 2u), f32(index & 2u));
    \\  var out: VertexOut;
    \\  out.position = vec4f(uv * vec2f(2.0, -2.0) + vec2f(-1.0, 1.0), 0.0, 1.0);
    \\  out.uv = uv;
    \\  return out;
    \\}
    \\@fragment fn fs_main(input: VertexOut) -> @location(0) vec4f {
    \\  return textureSample(image, image_sampler, input.uv);
    \\}
;

/// A 4×4 texture — red, green, blue and white quadrants — uploaded with
/// `wgpuQueueWriteTexture` (16-byte rows, no 256 alignment) and drawn over the whole target
/// through a nearest sampler. The page expects each quadrant's colour at its centre.
export fn smoke_textured(size: u32) u32 {
    var texels: [4 * 4 * 4]u8 = undefined;
    for (0..4) |row| {
        for (0..4) |column| {
            const colour: [4]u8 = if (row < 2)
                (if (column < 2) .{ 255, 0, 0, 255 } else .{ 0, 255, 0, 255 })
            else
                (if (column < 2) .{ 0, 0, 255, 255 } else .{ 255, 255, 255, 255 });
            @memcpy(texels[(row * 4 + column) * 4 ..][0..4], &colour);
        }
    }
    const image = wgpu.wgpuDeviceCreateTexture(device, &wgpu.WGPUTextureDescriptor{
        .label = text("smoke checker"),
        .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = 4, .height = 4, .depthOrArrayLayers = 1 },
        .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
        .mipLevelCount = 1,
        .sampleCount = 1,
    });
    defer {
        wgpu.wgpuTextureDestroy(image);
        wgpu.wgpuTextureRelease(image);
    }
    wgpu.wgpuQueueWriteTexture(
        queue,
        &wgpu.WGPUTexelCopyTextureInfo{ .texture = image, .mipLevel = 0, .origin = .{}, .aspect = wgpu.WGPUTextureAspect_All },
        &texels,
        texels.len,
        &wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = 16, .rowsPerImage = 4 },
        &wgpu.WGPUExtent3D{ .width = 4, .height = 4, .depthOrArrayLayers = 1 },
    );
    const image_view = wgpu.wgpuTextureCreateView(image, &wgpu.WGPUTextureViewDescriptor{
        .label = text("smoke checker view"),
        .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
        .dimension = wgpu.WGPUTextureViewDimension_2D,
        .mipLevelCount = 1,
        .arrayLayerCount = 1,
        .aspect = wgpu.WGPUTextureAspect_All,
    });
    defer wgpu.wgpuTextureViewRelease(image_view);
    const sampler = wgpu.wgpuDeviceCreateSampler(device, &wgpu.WGPUSamplerDescriptor{
        .label = text("smoke nearest"),
        .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
        .magFilter = wgpu.WGPUFilterMode_Nearest,
        .minFilter = wgpu.WGPUFilterMode_Nearest,
        .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
        .lodMinClamp = 0,
        .lodMaxClamp = 1,
        .maxAnisotropy = 1,
    });
    defer wgpu.wgpuSamplerRelease(sampler);

    const module = shader("smoke textured", textured_wgsl);
    defer wgpu.wgpuShaderModuleRelease(module);
    const layout_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
        .{ .binding = 0, .visibility = wgpu.WGPUShaderStage_Fragment, .texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D } },
        .{ .binding = 1, .visibility = wgpu.WGPUShaderStage_Fragment, .sampler = .{ .type = wgpu.WGPUSamplerBindingType_Filtering } },
    };
    const group_layout = wgpu.wgpuDeviceCreateBindGroupLayout(device, &wgpu.WGPUBindGroupLayoutDescriptor{ .label = text("smoke image layout"), .entryCount = layout_entries.len, .entries = &layout_entries });
    defer wgpu.wgpuBindGroupLayoutRelease(group_layout);
    const group_entries = [_]wgpu.WGPUBindGroupEntry{ .{ .binding = 0, .textureView = image_view }, .{ .binding = 1, .sampler = sampler } };
    const group = wgpu.wgpuDeviceCreateBindGroup(device, &wgpu.WGPUBindGroupDescriptor{ .label = text("smoke image group"), .layout = group_layout, .entryCount = group_entries.len, .entries = &group_entries });
    defer wgpu.wgpuBindGroupRelease(group);
    const pipeline_layout = wgpu.wgpuDeviceCreatePipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{ .label = text("smoke image pipeline layout"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer wgpu.wgpuPipelineLayoutRelease(pipeline_layout);
    const color_target = wgpu.WGPUColorTargetState{ .format = wgpu.WGPUTextureFormat_RGBA8Unorm, .writeMask = wgpu.WGPUColorWriteMask_All };
    const pipeline = wgpu.wgpuDeviceCreateRenderPipeline(device, &wgpu.WGPURenderPipelineDescriptor{
        .label = text("smoke textured"),
        .layout = pipeline_layout,
        .vertex = .{ .module = module, .entryPoint = text("vs_main") },
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .cullMode = wgpu.WGPUCullMode_None },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &wgpu.WGPUFragmentState{ .module = module, .entryPoint = text("fs_main"), .targetCount = 1, .targets = &color_target },
    });
    defer wgpu.wgpuRenderPipelineRelease(pipeline);

    const texture = target(size, size, target_usage);
    const view = wgpu.wgpuTextureCreateView(texture, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const commands = newEncoder();
    const pass = clearPass(commands, view, .{ .r = 0, .g = 0, .b = 0, .a = 1 });
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
    submit(commands);
    return @intCast(@intFromPtr(texture));
}

const MapState = enum(u32) { idle, pending, ready, failed };
var map_state: MapState = .idle;
var readback_buffer: wgpu.WGPUBuffer = null;
var readback_size: u32 = 0;

/// Copy `size` bytes of `source` into a MapRead buffer and ask for it mapped. The answer comes
/// from a later task (`smoke_map_state`), never from inside this call — the browser's rule.
fn startReadback(commands: wgpu.WGPUCommandEncoder, source: wgpu.WGPUBuffer, size: u32) void {
    readback_buffer = buffer("smoke readback", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst, size);
    readback_size = size;
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(commands, source, 0, readback_buffer, 0, size);
    submit(commands);
    map_state = .pending;
    _ = wgpu.wgpuBufferMapAsync(readback_buffer, wgpu.WGPUMapMode_Read, 0, size, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn mapped(status: wgpu.WGPUMapAsyncStatus, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                map_state = if (status == wgpu.WGPUMapAsyncStatus_Success) .ready else .failed;
            }
        }.mapped,
    });
}

/// Where the last readback is: 1 pending, 2 mapped, 3 failed.
export fn smoke_map_state() u32 {
    return @backingInt(map_state);
}

/// The sum of the mapped readback as u32 values, then unmapped and released.
export fn smoke_map_finish() u32 {
    if (map_state != .ready) return 0;
    const mapped = wgpu.wgpuBufferGetConstMappedRange(readback_buffer, 0, readback_size) orelse return 0;
    const words: [*]const u32 = @ptrCast(@alignCast(mapped));
    var sum: u32 = 0;
    for (words[0 .. readback_size / 4]) |word| sum +%= word;
    wgpu.wgpuBufferUnmap(readback_buffer);
    wgpu.wgpuBufferRelease(readback_buffer);
    readback_buffer = null;
    map_state = .idle;
    return sum;
}

const compute_wgsl =
    \\@group(0) @binding(0) var<storage, read_write> values: array<u32>;
    \\@compute @workgroup_size(64) fn main(@builtin(global_invocation_id) id: vec3u) {
    \\  if (id.x < arrayLength(&values)) { values[id.x] = values[id.x] * 2u + 1u; }
    \\}
;

/// 0..63 written to a storage buffer, `v * 2 + 1` computed by a compute pass, read back through
/// MapAsync: `smoke_map_finish` then answers 4096.
export fn smoke_compute_start() void {
    var values: [64]u32 = undefined;
    for (&values, 0..) |*value, index| value.* = @intCast(index);
    const storage = buffer("smoke storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopySrc | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(@TypeOf(values)));
    defer wgpu.wgpuBufferRelease(storage);
    wgpu.wgpuQueueWriteBuffer(queue, storage, 0, &values, @sizeOf(@TypeOf(values)));
    const module = shader("smoke compute", compute_wgsl);
    defer wgpu.wgpuShaderModuleRelease(module);
    const layout_entry = wgpu.WGPUBindGroupLayoutEntry{ .binding = 0, .visibility = wgpu.WGPUShaderStage_Compute, .buffer = .{ .type = wgpu.WGPUBufferBindingType_Storage } };
    const group_layout = wgpu.wgpuDeviceCreateBindGroupLayout(device, &wgpu.WGPUBindGroupLayoutDescriptor{ .label = text("smoke storage layout"), .entryCount = 1, .entries = &layout_entry });
    defer wgpu.wgpuBindGroupLayoutRelease(group_layout);
    const group_entry = wgpu.WGPUBindGroupEntry{ .binding = 0, .buffer = storage, .size = wgpu.WGPU_WHOLE_SIZE };
    const group = wgpu.wgpuDeviceCreateBindGroup(device, &wgpu.WGPUBindGroupDescriptor{ .label = text("smoke storage group"), .layout = group_layout, .entryCount = 1, .entries = &group_entry });
    defer wgpu.wgpuBindGroupRelease(group);
    const pipeline_layout = wgpu.wgpuDeviceCreatePipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{ .label = text("smoke compute layout"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer wgpu.wgpuPipelineLayoutRelease(pipeline_layout);
    const pipeline = wgpu.wgpuDeviceCreateComputePipeline(device, &wgpu.WGPUComputePipelineDescriptor{
        .label = text("smoke compute"),
        .layout = pipeline_layout,
        .compute = .{ .module = module, .entryPoint = text("main") },
    });
    defer wgpu.wgpuComputePipelineRelease(pipeline);
    const commands = newEncoder();
    const pass = wgpu.wgpuCommandEncoderBeginComputePass(commands, &wgpu.WGPUComputePassDescriptor{ .label = text("smoke compute pass") });
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 1, 1, 1);
    wgpu.wgpuComputePassEncoderEnd(pass);
    wgpu.wgpuComputePassEncoderRelease(pass);
    startReadback(commands, storage, @sizeOf(@TypeOf(values)));
}

/// A buffer created mapped, written through `wgpuBufferGetMappedRange` (10, 20, 30, 40) and
/// unmapped — the bridge must copy the bytes back into the GPU buffer — then read back:
/// `smoke_map_finish` answers 100.
export fn smoke_mapped_at_creation_start() void {
    const source = wgpu.wgpuDeviceCreateBuffer(device, &wgpu.WGPUBufferDescriptor{
        .label = text("smoke mapped at creation"),
        .usage = wgpu.WGPUBufferUsage_CopySrc,
        .size = 16,
        .mappedAtCreation = 1,
    });
    defer wgpu.wgpuBufferRelease(source);
    const mapped = wgpu.wgpuBufferGetMappedRange(source, 0, 16) orelse return;
    const words: [*]u32 = @ptrCast(@alignCast(mapped));
    words[0..4].* = .{ 10, 20, 30, 40 };
    wgpu.wgpuBufferUnmap(source);
    startReadback(newEncoder(), source, 16);
}

/// The 2×2 block of `texture` at (31, 31) — the corner where `smoke_textured`'s four
/// quadrants meet — copied with `wgpuCommandEncoderCopyTextureToBuffer` into rows 256 bytes
/// apart (`gpu/headless.zig`'s readback), then mapped. `smoke_copy_finish` reads it.
export fn smoke_copy_start(texture: u32) void {
    readback_buffer = buffer("smoke texture copy", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst, 512);
    readback_size = 512;
    const commands = newEncoder();
    wgpu.wgpuCommandEncoderCopyTextureToBuffer(
        commands,
        &wgpu.WGPUTexelCopyTextureInfo{ .texture = @ptrFromInt(texture), .mipLevel = 0, .origin = .{ .x = 31, .y = 31, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
        &wgpu.WGPUTexelCopyBufferInfo{ .layout = .{ .offset = 0, .bytesPerRow = 256, .rowsPerImage = 2 }, .buffer = readback_buffer },
        &wgpu.WGPUExtent3D{ .width = 2, .height = 2, .depthOrArrayLayers = 1 },
    );
    submit(commands);
    map_state = .pending;
    _ = wgpu.wgpuBufferMapAsync(readback_buffer, wgpu.WGPUMapMode_Read, 0, wgpu.WGPU_WHOLE_MAP_SIZE, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn mapped(status: wgpu.WGPUMapAsyncStatus, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                map_state = if (status == wgpu.WGPUMapAsyncStatus_Success) .ready else .failed;
            }
        }.mapped,
    });
}

var copied: [4]u32 = @splat(0);

/// Read the four copied texels (row 0 at byte 0, row 1 at byte 256) and unmap. 1 when mapped.
export fn smoke_copy_finish() u32 {
    if (map_state != .ready) return 0;
    const mapped = wgpu.wgpuBufferGetConstMappedRange(readback_buffer, 0, readback_size) orelse return 0;
    const words: [*]const u32 = @ptrCast(@alignCast(mapped));
    copied = .{ words[0], words[1], words[64], words[65] };
    wgpu.wgpuBufferUnmap(readback_buffer);
    wgpu.wgpuBufferRelease(readback_buffer);
    readback_buffer = null;
    map_state = .idle;
    return 1;
}

/// Texel `index` (0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right) of the last copy, as
/// its four RGBA bytes little-endian.
export fn smoke_copy_word(index: u32) u32 {
    return copied[index];
}

var scope_type: u32 = 0;
var scope_message_length: u32 = 0;

/// An invalid buffer (MapRead with Storage) inside a validation error scope. The scope's answer
/// arrives in a later task: `smoke_scope_type` is then `WGPUErrorType_Validation` and
/// `smoke_scope_message_length` the length of WebGPU's explanation.
export fn smoke_error_scope() void {
    scope_type = 0;
    wgpu.wgpuDevicePushErrorScope(device, wgpu.WGPUErrorFilter_Validation);
    const invalid = buffer("smoke invalid", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_Storage, 16);
    wgpu.wgpuBufferRelease(invalid);
    _ = wgpu.wgpuDevicePopErrorScope(device, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn popped(status: wgpu.WGPUPopErrorScopeStatus, kind: wgpu.WGPUErrorType, message: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (status != wgpu.WGPUPopErrorScopeStatus_Success) return;
                scope_type = kind;
                scope_message_length = @intCast(message.data[0..message.length].len);
            }
        }.popped,
    });
}

/// The error type the last scope popped with (0 while it has not answered).
export fn smoke_scope_type() u32 {
    return scope_type;
}

/// The length of the last popped scope's message.
export fn smoke_scope_message_length() u32 {
    return scope_message_length;
}

var surface: wgpu.WGPUSurface = null;
var surface_formats: u32 = 0;

/// The `<canvas id="zigame">` as a surface (Emscripten's selector chain), configured the way
/// `gpu/device.zig` configures a window — a format the surface OFFERS, Fifo — plus CopySrc so
/// the page can read the frame back, then cleared to (0.9, 0.2, 0.1) and presented. Returns
/// the surface texture's handle; the page reads it in the same task, before the browser
/// presents.
export fn smoke_surface(width: u32, height: u32) u32 {
    if (surface == null) {
        var selector = wgpu.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector },
            .selector = text("#zigame"),
        };
        surface = wgpu.wgpuInstanceCreateSurface(instance, &wgpu.WGPUSurfaceDescriptor{ .nextInChain = @ptrCast(&selector), .label = text("canvas") }) orelse return 0;
    }
    var capabilities: wgpu.WGPUSurfaceCapabilities = .{};
    if (wgpu.wgpuSurfaceGetCapabilities(surface, adapter, &capabilities) != wgpu.WGPUStatus_Success) return 0;
    const format = if (capabilities.formatCount > 0) capabilities.formats[0] else wgpu.WGPUTextureFormat_BGRA8Unorm;
    surface_formats = @intCast(capabilities.formatCount);
    wgpu.wgpuSurfaceCapabilitiesFreeMembers(capabilities);
    wgpu.wgpuSurfaceConfigure(surface, &wgpu.WGPUSurfaceConfiguration{
        .device = device,
        .format = format,
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
        .width = width,
        .height = height,
        .alphaMode = wgpu.WGPUCompositeAlphaMode_Auto,
        .presentMode = wgpu.WGPUPresentMode_Fifo,
    });
    var surface_texture: wgpu.WGPUSurfaceTexture = .{};
    wgpu.wgpuSurfaceGetCurrentTexture(surface, &surface_texture);
    if (surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal) return 0;
    const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const commands = newEncoder();
    const pass = clearPass(commands, view, .{ .r = 0.9, .g = 0.2, .b = 0.1, .a = 1 });
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
    submit(commands);
    _ = wgpu.wgpuSurfacePresent(surface);
    return @intCast(@intFromPtr(surface_texture.texture));
}

/// How many formats the surface offered in the last `smoke_surface`.
export fn smoke_surface_format_count() u32 {
    return surface_formats;
}

/// The surface's configured format, as the C enum (`wgpuTextureGetFormat` of its texture).
export fn smoke_texture_format(texture: u32) u32 {
    return wgpu.wgpuTextureGetFormat(@ptrFromInt(texture));
}

/// Live textures, as `wgpuGenerateReport` counts them (the census `gpu/headless.zig` reads).
export fn smoke_census_textures() u32 {
    var report: wgpu.WGPUGlobalReport = .{};
    wgpu.wgpuGenerateReport(instance, &report);
    return @intCast(report.hub.textures.numAllocated);
}

/// Make and release `count` textures and views: the census must come back to where it was.
export fn smoke_churn(count: u32) void {
    for (0..count) |_| {
        const texture = target(8, 8, target_usage);
        const view = wgpu.wgpuTextureCreateView(texture, null);
        wgpu.wgpuTextureViewRelease(view);
        wgpu.wgpuTextureDestroy(texture);
        wgpu.wgpuTextureRelease(texture);
    }
}

/// Release a texture the page is done reading.
export fn smoke_release_texture(texture: u32) void {
    wgpu.wgpuTextureRelease(@ptrFromInt(texture));
}

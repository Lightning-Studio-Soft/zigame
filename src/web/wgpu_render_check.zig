//! **Test (b) of the WebGPU bridge**: the engine's own `WorldRenderer` — the forward pipeline,
//! the shadow maps, post-processing, every shader in `src/shaders/` — compiled for wasm32-wasi
//! against the `wgpu` module and run in headless Chrome by `node tools/web/check.mjs`, which
//! compares its picture with the native headless render of the same scene and camera
//! (`zigame screenshot`, i.e. `gpu/headless.zig`).
//!
//! The page hands in a scene as JSON (it has no file system here); the world is built exactly
//! as a scene file is read (`serialization.worldFromJson` over the registry) and drawn from its
//! game camera (`world_renderer.gameCamera`) with the project's default rendering settings.
//! Adapter and device are asked for synchronously, as every native host does.
const std = @import("std");
const zigame = @import("zigame");
const wgpu = zigame.gpu.wgpu;
const world_renderer = zigame.gpu.world_renderer;
const rendering_settings = zigame.project.manifest_mod.rendering_settings;

const allocator = std.heap.wasm_allocator;

var instance: wgpu.WGPUInstance = null;
var adapter: wgpu.WGPUAdapter = null;
var device: wgpu.WGPUDevice = null;
var queue: wgpu.WGPUQueue = null;
var registry: ?zigame.ecs.ComponentRegistry = null;
var world: ?zigame.ecs.World = null;
var renderer: ?world_renderer.WorldRenderer = null;
var surface: wgpu.WGPUSurface = null;
/// What `render_check_render` draws with: a project's `rendering` block.
var settings: rendering_settings.Settings = .{};

fn text(comptime value: []const u8) wgpu.WGPUStringView {
    return .{ .data = value.ptr, .length = value.len };
}

/// The `<canvas id="zigame">` as a surface, through Emscripten's selector chain, made once.
fn canvasSurface() bool {
    if (surface != null) return true;
    var selector = wgpu.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector },
        .selector = text("#zigame"),
    };
    surface = wgpu.wgpuInstanceCreateSurface(instance, &wgpu.WGPUSurfaceDescriptor{ .nextInChain = @ptrCast(&selector) });
    return surface != null;
}

/// `len` bytes the page writes the scene JSON into (0 when out of memory).
export fn render_check_alloc(len: usize) usize {
    const bytes = allocator.alloc(u8, len) catch return 0;
    return @intFromPtr(bytes.ptr);
}

/// Instance, adapter, device and queue — synchronous, as `gpu/headless.zig` asks — and the
/// renderer on them. 1 on success.
export fn render_check_init() u32 {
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
    _ = wgpu.wgpuAdapterRequestDevice(adapter, &wgpu.WGPUDeviceDescriptor{ .label = text("zigame") }, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn answer(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (status == wgpu.WGPURequestDeviceStatus_Success) device = received;
            }
        }.answer,
    });
    if (device == null) return 0;
    queue = wgpu.wgpuDeviceGetQueue(device) orelse return 0;
    renderer = world_renderer.WorldRenderer.init(allocator, device, queue);
    return 1;
}

/// Build the world from `len` bytes of scene JSON at `address`. Returns the entity count, or 0
/// when the scene does not load.
export fn render_check_load(address: usize, len: usize) u32 {
    const json: [*]const u8 = @ptrFromInt(address);
    if (registry == null) {
        registry = zigame.ecs.ComponentRegistry.init(allocator);
        zigame.components.registerBuiltins(&registry.?) catch return 0;
    }
    if (world) |*old| old.deinit();
    world = zigame.ecs.World.init(allocator);
    zigame.serialization.worldFromJson(allocator, &world.?, &registry.?, json[0..len]) catch return 0;
    return @intCast(world.?.entityCount());
}

/// `render_check_render` draws at `scale` of the target's side from here on, as in a project
/// with that `rendering.resolution` (docs/RENDERING.md → "Render scale").
export fn render_check_scale(scale: f32) void {
    settings.resolution = .{ .scale = scale };
}

/// The world from its game camera into a fresh `width`×`height` RGBA8 target (`time` 0, and
/// until `render_check_scale` the default rendering settings — what `zigame screenshot` passes
/// for a project without a `rendering` block). Returns the target texture's handle for the page
/// to read back, 0 on failure. The target is the page's to release (`render_check_release`).
export fn render_check_render(width: u32, height: u32) u32 {
    var target = world_renderer.ColorTarget.create(device, width, height) catch return 0;
    var camera = world_renderer.gameCamera(&world.?);
    renderer.?.renderWithSettings(&world.?, camera.camera(), &target, 0, settings) catch {
        target.deinit();
        return 0;
    };
    wgpu.wgpuTextureViewRelease(target.view);
    return @intCast(@intFromPtr(target.texture));
}

/// With `hide`, the frames from now on keep what does not change on the GPU and leave out there
/// what stands behind something, however little that saves (docs/RENDERING.md → "What hides
/// what"); without, nothing is kept and nothing hidden.
export fn render_check_hide(hide: u32) void {
    const drawn = &renderer.?;
    drawn.keep_draws = hide != 0;
    drawn.kept.patient = false;
    drawn.kept.gather_from = 0;
    drawn.hiding.mode = if (hide != 0) .always else .never;
}

/// How many mesh instances the last frame would have drawn with nothing hidden.
export fn render_check_instances() u32 {
    return @intCast(renderer.?.frameStats().instances);
}

/// The buffer the GPU wrote the last frame's draws into, five words each and the second how many
/// instances of it are seen, for the page to read; 0 when that frame hid nothing.
export fn render_check_seen() u32 {
    if (!renderer.?.hiding.testing) return 0;
    const hider = &renderer.?.kept.gather.?.hider.?;
    return @intCast(@intFromPtr(hider.arguments.handle));
}

/// How many draws are in `render_check_seen`'s buffer.
export fn render_check_seen_draws() u32 {
    return @intCast(renderer.?.hiding.runs.len);
}

/// Release a texture the page has read back.
export fn render_check_release(texture: u32) void {
    const handle: wgpu.WGPUTexture = @ptrFromInt(texture);
    wgpu.wgpuTextureDestroy(handle);
    wgpu.wgpuTextureRelease(handle);
}

/// The same frame drawn straight into the `<canvas id="zigame">` surface, configured
/// `RGBA8Unorm` (the world renderer's format; the bridge offers it) with CopySrc so the page
/// can read the canvas back, then presented. Returns the surface texture's handle.
export fn render_check_surface(width: u32, height: u32) u32 {
    if (!canvasSurface()) return 0;
    wgpu.wgpuSurfaceConfigure(surface, &wgpu.WGPUSurfaceConfiguration{
        .device = device,
        .format = world_renderer.target_format,
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
        .width = width,
        .height = height,
        .alphaMode = wgpu.WGPUCompositeAlphaMode_Auto,
        .presentMode = wgpu.WGPUPresentMode_Fifo,
    });
    var surface_texture: wgpu.WGPUSurfaceTexture = .{};
    wgpu.wgpuSurfaceGetCurrentTexture(surface, &surface_texture);
    if (surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal) return 0;
    const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null) orelse return 0;
    defer wgpu.wgpuTextureViewRelease(view);
    // The swapchain image as the target — the texture belongs to the surface, exactly as in
    // `runtime/standalone.zig`'s `renderFrame`.
    const target = world_renderer.ColorTarget{ .texture = surface_texture.texture, .view = view, .width = width, .height = height };
    var camera = world_renderer.gameCamera(&world.?);
    renderer.?.renderWithSettings(&world.?, camera.camera(), &target, 0, .{}) catch return 0;
    _ = wgpu.wgpuSurfacePresent(surface);
    return @intCast(@intFromPtr(surface_texture.texture));
}

var shader: ?zigame.gpu.forward_pipeline.CustomBuild = null;

/// Give the browser's compiler `len` bytes of WGSL at `address` as a project's own shader, as a
/// draw that names one does (`ForwardPipeline.buildCustomPipelines`). 1 when it was given.
export fn render_check_shader(address: usize, len: usize) u32 {
    const source: [*]const u8 = @ptrFromInt(address);
    if (shader) |*old| old.deinit();
    shader = null;
    shader = renderer.?.pipeline.buildCustomPipelines(allocator, source[0..len], false, false, null) catch return 0;
    return 1;
}

/// What the browser has said of that shader: 0 nothing yet, 1 that it takes it, 2 that it does not.
export fn render_check_answer() u32 {
    const answer = shader.?.answer;
    if (!answer.isIn()) return 0;
    return if (answer.problem() == null) 1 else 2;
}

/// Where its words are, `render_check_answer_length` bytes of them.
export fn render_check_answer_words() usize {
    return @intFromPtr(&shader.?.answer.message);
}

export fn render_check_answer_length() usize {
    return shader.?.answer.length;
}

var presenter: ?zigame.gpu.surface_present.Presenter = null;
var presented_route: u32 = 0;

/// The frame the way a game window draws it when the surface offers ONLY its first format —
/// `bgra8unorm`, as Chrome on Windows and macOS and Mesa's Vulkan (Phase 15) offer it; the
/// gpu-check page offers it on Linux too, where Chrome prefers `rgba8unorm`, so the route is
/// tested everywhere (render_check_surface is the direct one): `surface_format.choose` picks the
/// present-pass route, the world is drawn into the Presenter's RGBA8 frame and the engine's
/// own present pass (`gpu/surface_present.zig`, `present.wgsl`) copies it into the canvas.
/// Returns the canvas texture's handle; `render_check_present_route` says which route ran.
export fn render_check_present(width: u32, height: u32) u32 {
    const surface_format = zigame.gpu.surface_format;
    if (!canvasSurface()) return 0;
    var capabilities: wgpu.WGPUSurfaceCapabilities = .{};
    if (wgpu.wgpuSurfaceGetCapabilities(surface, adapter, &capabilities) != wgpu.WGPUStatus_Success) return 0;
    const first_only = if (capabilities.formatCount == 0) &[_]wgpu.WGPUTextureFormat{} else capabilities.formats[0..1];
    const plan = surface_format.choose(first_only, &surface_format.world_direct);
    wgpu.wgpuSurfaceCapabilitiesFreeMembers(capabilities);
    presented_route = @backingInt(plan.route);
    if (presenter) |*old| old.deinit();
    presenter = zigame.gpu.surface_present.Presenter.init(device, queue, plan);
    wgpu.wgpuSurfaceConfigure(surface, &wgpu.WGPUSurfaceConfiguration{
        .device = device,
        .format = plan.surface_format,
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
        .width = width,
        .height = height,
        .alphaMode = wgpu.WGPUCompositeAlphaMode_Auto,
        .presentMode = wgpu.WGPUPresentMode_Fifo,
    });
    var surface_texture: wgpu.WGPUSurfaceTexture = .{};
    wgpu.wgpuSurfaceGetCurrentTexture(surface, &surface_texture);
    if (surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal) return 0;
    const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null) orelse return 0;
    defer wgpu.wgpuTextureViewRelease(view);
    const canvas = world_renderer.ColorTarget{ .texture = surface_texture.texture, .view = view, .width = width, .height = height };
    const frame = presenter.?.target(canvas) catch return 0;
    var camera = world_renderer.gameCamera(&world.?);
    renderer.?.renderWithSettings(&world.?, camera.camera(), &frame, 0, .{}) catch return 0;
    presenter.?.submit(canvas.view);
    _ = wgpu.wgpuSurfacePresent(surface);
    return @intCast(@intFromPtr(surface_texture.texture));
}

/// The same frame taken as a still, the way `zigame screenshot` takes one: bounced light settles
/// before the picture, so nothing in it depends on the frames before (docs/RENDERING.md → "Bounced
/// light").
export fn render_check_still(width: u32, height: u32) u32 {
    renderer.?.readback = true;
    defer renderer.?.readback = false;
    return render_check_render(width, height);
}

/// The route the last `render_check_present` took: 0 direct, 1 present pass.
export fn render_check_present_route() u32 {
    return presented_route;
}

//! **The clouds of the sky, walked** (docs/RENDERING.md → "Clouds"): the
//! textures and the compute passes behind `Clouds`, between a frame's shadow
//! passes and its main pass. `shaders/clouds.wgsl` says what they do,
//! `environment/clouds.zig` and `cloud_cover.zig` hold the numbers, and
//! `world_clouds.zig` lays the picture over the scene.
//!
//! **With none in the scene there is nothing**: no pipeline, no texture, no
//! buffer, and a scene that loses its clouds gives everything back that frame.
//!
//! **A history belongs to one view**, by the name its host gives it, as the
//! air's does (`air.zig`). A frame of a window walks a quarter of the rays and
//! keeps the others; a picture by itself, a reflection probe's capture and the
//! first frame after a cut walk all of them, and since a ray always begins at
//! the same place of its own that is the picture a still window comes to.
//!
//! **An error turns the clouds off**, once and with a line in the log; the
//! scene draws on without them.
const std = @import("std");
const wgpu = @import("wgpu");
const cloud_cover = @import("../environment/cloud_cover.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const gpu_errors = @import("gpu_errors.zig");
const passes = @import("passes.zig");
const adapter_class = @import("adapter_class.zig");
const air = @import("air.zig");
const log = @import("../util/log.zig").scoped(.render);

pub const ViewName = air.ViewName;
pub const Quality = cloud_cover.Quality;
pub const Picture = cloud_cover.Picture;

pub const max_views = air.max_views;
const picture_slot = max_views;
const capture_slot = max_views + 1;
/// A view not drawn for this many renders gives its textures back.
const view_patience = 240;
/// Seconds of scene time between two frames past which the older says nothing.
const longest_step: f32 = 0.25;
/// Metres a camera goes in one frame before its picture is another place's.
const longest_way: f32 = 60;

const light_format = wgpu.WGPUTextureFormat_RGBA16Float;
const distance_format = wgpu.WGPUTextureFormat_R32Float;
const shapes_format = wgpu.WGPUTextureFormat_RGBA8Unorm;
/// Texels along each side of the small shapes (`cloud_noise.wgsl`).
const shapes_side = 64;

/// `CloudFrame` in `shaders/clouds.wgsl`.
pub const Params = extern struct {
    inv_view_proj: [16]f32,
    previous_view_proj: [16]f32 = @splat(0),
    eye: [4]f32,
    up: [4]f32,
    sun: [4]f32,
    /// `.w` is `begin`'s to fill, like the two after it.
    sun_light: [4]f32,
    sky_light: [4]f32,
    ground_light: [4]f32,
    color: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(Params) == 240);
}

/// One frame of one view.
pub const Frame = struct {
    view: ViewName,
    /// The scene picture's size, in pixels.
    size: [2]u32,
    world_identity: u64,
    quality: Quality,
    time: f32,
    forward: [3]f32,
    /// Where a point of the scene is in the picture, without any jitter.
    view_proj: [16]f32,
    params: Params,
};

/// What a frame with clouds draws over its scene.
pub const Begun = struct {
    group: wgpu.WGPUBindGroup,
};

const Texture = struct {
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,

    fn make(device: wgpu.WGPUDevice, name: []const u8, format: wgpu.WGPUTextureFormat, size: [3]u32) Texture {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = air.label(name),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding,
            .dimension = if (size[2] == 1) wgpu.WGPUTextureDimension_2D else wgpu.WGPUTextureDimension_3D,
            .size = .{ .width = size[0], .height = size[1], .depthOrArrayLayers = size[2] },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (texture == null) return .{};
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) };
    }

    /// Destroyed and released: a release alone keeps the memory.
    fn free(self: *Texture) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) {
            wgpu.wgpuTextureDestroy(self.texture);
            wgpu.wgpuTextureRelease(self.texture);
        }
        self.* = .{};
    }
};

const View = struct {
    name: ViewName,
    size: [2]u32,
    picture: Picture,
    /// What the clouds send and let through, and how far they are: this
    /// frame's and the one's before, in turn.
    light: [2]Texture = .{ .{}, .{} },
    distance: [2]Texture = .{ .{}, .{} },
    params: wgpu.WGPUBuffer = null,
    /// Group 1 of the walk, writing `[i]` and reading the other.
    walk_groups: [2]wgpu.WGPUBindGroup = .{ null, null },
    /// Group 1 of the layer over the scene, reading `[i]`.
    over_groups: [2]wgpu.WGPUBindGroup = .{ null, null },
    /// Frames drawn since its history began; 0 has none.
    frames: u32 = 0,
    last_used: u64 = 0,
    world_identity: u64 = 0,
    time: f32 = 0,
    forward: [3]f32 = .{ 0, 0, 1 },
    eye: [4]f32 = @splat(0),
    view_proj: [16]f32 = @splat(0),

    fn free(self: *View) void {
        for (self.walk_groups ++ self.over_groups) |held| if (held != null) wgpu.wgpuBindGroupRelease(held);
        for (&self.light) |*texture| texture.free();
        for (&self.distance) |*texture| texture.free();
        if (self.params != null) wgpu.wgpuBufferRelease(self.params);
        self.* = undefined;
    }

    fn whole(self: *const View) bool {
        for (self.light ++ self.distance) |texture| if (texture.view == null) return false;
        return self.params != null;
    }
};

const Pipelines = struct {
    scene_layout: wgpu.WGPUBindGroupLayout,
    walk_layout: wgpu.WGPUBindGroupLayout,
    shapes_layout: wgpu.WGPUBindGroupLayout,
    over_layout: wgpu.WGPUBindGroupLayout,
    walk: wgpu.WGPUComputePipeline,
    make_shapes: wgpu.WGPUComputePipeline,
    sampler: wgpu.WGPUSampler,
    shapes: Texture,
    shapes_group: wgpu.WGPUBindGroup,
    /// Whether `shapes` has been made: in the first frame that is recorded.
    shaped: bool = false,
    scene_group: wgpu.WGPUBindGroup = null,
    scene_buffer: wgpu.WGPUBuffer = null,

    fn init(device: wgpu.WGPUDevice) Pipelines {
        const flat = wgpu.WGPUTextureViewDimension_2D;
        const deep = wgpu.WGPUTextureViewDimension_3D;
        const float = wgpu.WGPUTextureSampleType_Float;
        const uniform = wgpu.WGPUBufferBindingType_Uniform;
        const scene_layout = air.groupLayout(device, "cloud_scene_bgl", &.{air.bufferEntry(8, uniform)});
        const walk_layout = air.groupLayout(device, "cloud_walk_bgl", &.{
            air.bufferEntry(0, uniform),
            air.textureEntry(1, float, deep),
            air.samplerEntry(2, wgpu.WGPUSamplerBindingType_Filtering),
            air.textureEntry(3, float, flat),
            air.textureEntry(4, wgpu.WGPUTextureSampleType_UnfilterableFloat, flat),
            storageEntry(5, light_format, flat),
            storageEntry(6, distance_format, flat),
        });
        const shapes_layout = air.groupLayout(device, "cloud_noise_bgl", &.{storageEntry(0, shapes_format, deep)});
        var over = [_]wgpu.WGPUBindGroupLayoutEntry{
            air.textureEntry(0, float, flat),
            air.textureEntry(1, wgpu.WGPUTextureSampleType_UnfilterableFloat, flat),
            air.bufferEntry(2, uniform),
        };
        for (&over) |*entry| entry.visibility = wgpu.WGPUShaderStage_Fragment;
        // Around again at every edge: the small shapes go on there. What reads
        // a picture through it keeps half a texel from its edges.
        var sampler = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
        sampler.label = air.label("cloud_shapes");
        sampler.addressModeU = wgpu.WGPUAddressMode_Repeat;
        sampler.addressModeV = wgpu.WGPUAddressMode_Repeat;
        sampler.addressModeW = wgpu.WGPUAddressMode_Repeat;
        sampler.magFilter = wgpu.WGPUFilterMode_Linear;
        sampler.minFilter = wgpu.WGPUFilterMode_Linear;
        sampler.mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest;
        sampler.lodMaxClamp = 32;
        sampler.maxAnisotropy = 1;
        const shapes = Texture.make(device, "cloud_shapes", shapes_format, .{ shapes_side, shapes_side, shapes_side });
        return .{
            .scene_layout = scene_layout,
            .walk_layout = walk_layout,
            .shapes_layout = shapes_layout,
            .over_layout = air.groupLayout(device, "cloud_layer_bgl", &over),
            .walk = air.computePipeline(device, "cloud_march", walk_source, "cs_cloud_march", &.{ scene_layout, walk_layout }),
            .make_shapes = air.computePipeline(device, "cloud_noise", @embedFile("../shaders/cloud_noise.wgsl"), "cs_cloud_noise", &.{shapes_layout}),
            .sampler = wgpu.wgpuDeviceCreateSampler(device, &sampler),
            .shapes = shapes,
            .shapes_group = if (shapes.view == null) null else air.group(device, "cloud_noise_bg", shapes_layout, &.{air.viewBinding(0, shapes.view)}),
        };
    }

    fn deinit(self: *Pipelines) void {
        for ([_]wgpu.WGPUBindGroup{ self.scene_group, self.shapes_group }) |held| if (held != null) wgpu.wgpuBindGroupRelease(held);
        self.shapes.free();
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseComputePipeline(self.walk);
        pipeline_share.releaseComputePipeline(self.make_shapes);
        for ([_]wgpu.WGPUBindGroupLayout{ self.scene_layout, self.walk_layout, self.shapes_layout, self.over_layout }) |layout| {
            pipeline_share.releaseBindGroupLayout(layout);
        }
        self.* = undefined;
    }
};

const walk_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/clouds.wgsl");

pub const Clouds = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipelines: ?Pipelines = null,
    views: [max_views + 2]?View = @splat(null),
    /// The view `begin` readied, until `record` has walked its rays.
    begun: ?usize = null,
    frame: u64 = 0,
    /// Something failed: no more clouds from this renderer.
    broken: bool = false,
    /// Frames begun with a history and without, ever: what a test reads.
    kept: u32 = 0,
    fresh: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Clouds {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *Clouds) void {
        self.release();
    }

    /// The scene has no clouds (any more): give everything back.
    pub fn release(self: *Clouds) void {
        self.begun = null;
        for (&self.views) |*slot| {
            if (slot.*) |*view| view.free();
            slot.* = null;
        }
        if (self.pipelines) |*pipelines| pipelines.deinit();
        self.pipelines = null;
    }

    pub fn holdsMemory(self: *const Clouds) bool {
        return self.pipelines != null;
    }

    /// The layout of a `Begun.group`, once a frame has begun.
    pub fn overLayout(self: *const Clouds) wgpu.WGPUBindGroupLayout {
        return self.pipelines.?.over_layout;
    }

    /// What is on the card (`held_memory.zig`).
    pub const Held = struct {
        shapes: wgpu.WGPUTexture = null,
        pictures: [max_views + 2][4]wgpu.WGPUTexture = @splat(@splat(null)),
        numbers: [max_views + 2]wgpu.WGPUBuffer = @splat(null),
    };

    pub fn held(self: *const Clouds) Held {
        var all: Held = .{};
        if (self.pipelines) |*pipelines| all.shapes = pipelines.shapes.texture;
        for (&self.views, 0..) |*slot, index| {
            const view = if (slot.*) |*view| view else continue;
            all.pictures[index] = .{ view.light[0].texture, view.light[1].texture, view.distance[0].texture, view.distance[1].texture };
            all.numbers[index] = view.params;
        }
        return all;
    }

    /// Ready this frame's clouds for the view they are drawn into, or null
    /// when there are none to draw; `record` comes after the shadows.
    pub fn begin(self: *Clouds, frame: *const Frame) ?Begun {
        self.begun = null;
        if (self.broken) return null;
        self.frame += 1;
        const errors = gpu_errors.count();
        if (self.pipelines == null) self.pipelines = .init(self.device);
        const alone = frame.view != .live;
        // A capture is small and only ever seen in a mirror.
        const quality: Quality = if (frame.view == .capture) .low else frame.quality;
        const index = self.viewFor(frame, quality.picture(!adapter_class.isOwnCard()));
        if (self.views[index] == null or self.pipelines.?.shapes.view == null or gpu_errors.count() != errors) {
            log.warn("the graphics card could not hold the scene's clouds; it draws without them", .{});
            self.release();
            self.broken = true;
            return null;
        }
        const view = &self.views[index].?;
        view.last_used = self.frame;
        const known = !alone and view.frames > 0 and !cut(view, frame);
        if (known) self.kept +%= 1 else self.fresh +%= 1;
        if (!known) view.frames = 0;
        const still = known and std.mem.eql(f32, &view.view_proj, &frame.view_proj);

        var params = frame.params;
        params.previous_view_proj = if (known) view.view_proj else frame.view_proj;
        params.sun_light[3] = @floatFromInt(view.picture.samples);
        params.sky_light[3] = @floatFromInt(view.frames % 4);
        params.ground_light[3] = if (still) 2 else if (known) 1 else 0;
        wgpu.wgpuQueueWriteBuffer(self.queue, view.params, 0, &params, @sizeOf(Params));

        view.world_identity = frame.world_identity;
        view.time = frame.time;
        view.forward = frame.forward;
        view.eye = frame.params.eye;
        view.view_proj = frame.view_proj;
        self.begun = index;
        return .{ .group = view.over_groups[view.frames % 2] };
    }

    /// The passes, into `encoder`: after the shadow passes, before the main one.
    pub fn record(self: *Clouds, encoder: wgpu.WGPUCommandEncoder, scene: *const forward.ForwardPipeline) void {
        const index = self.begun orelse return;
        self.begun = null;
        const view = &self.views[index].?;
        const pipelines = &self.pipelines.?;
        if (!pipelines.shaped) {
            pipelines.shaped = true;
            const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = air.label("cloud_noise"), .timestampWrites = null });
            wgpu.wgpuComputePassEncoderSetPipeline(pass, pipelines.make_shapes);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, pipelines.shapes_group, 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, shapes_side / 4, shapes_side / 4, shapes_side / 4);
            wgpu.wgpuComputePassEncoderEnd(pass);
            wgpu.wgpuComputePassEncoderRelease(pass);
        }
        if (pipelines.scene_group == null or pipelines.scene_buffer != scene.env_uniform_buffer) {
            if (pipelines.scene_group != null) wgpu.wgpuBindGroupRelease(pipelines.scene_group);
            pipelines.scene_group = air.group(self.device, "cloud_scene_bg", pipelines.scene_layout, &.{air.bufferBinding(8, scene.env_uniform_buffer, std.math.maxInt(u64))});
            pipelines.scene_buffer = scene.env_uniform_buffer;
        }
        const size = view.picture.size(view.size);
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = air.label("cloud_march"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipelines.walk);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, pipelines.scene_group, 0, null);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, view.walk_groups[view.frames % 2], 0, null);
        // Eight by eight of them, and each takes two by two rays.
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, air.groups(size[0], 16), air.groups(size[1], 16), 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        if (view.name != .live) return;
        view.frames +%= 1;
        // Four again, past 0: whose turn it is and which was written stay told.
        if (view.frames > 1 << 20) view.frames = 4 + view.frames % 4;
    }

    /// A GPU error dropped the frame, and what was made in it: the shapes, and what a view
    /// goes on from.
    pub fn lost(self: *Clouds) void {
        if (self.pipelines) |*pipelines| pipelines.shaped = false;
        for (&self.views) |*slot| if (slot.*) |*view| {
            view.frames = 0;
        };
    }

    /// The slot of the view the frame is of, made when it is new or another
    /// size. A slot left null could not be made.
    fn viewFor(self: *Clouds, frame: *const Frame, picture: Picture) usize {
        for (&self.views) |*slot| {
            const view = if (slot.*) |*one| one else continue;
            if (self.frame - view.last_used <= view_patience) continue;
            view.free();
            slot.* = null;
        }
        const index = switch (frame.view) {
            .live => self.liveSlot(frame.view),
            .picture => picture_slot,
            .capture => capture_slot,
        };
        if (self.views[index]) |*view| {
            if (std.meta.eql(view.name, frame.view) and std.meta.eql(view.size, frame.size) and std.meta.eql(view.picture, picture)) return index;
            view.free();
        }
        self.views[index] = makeView(self, frame, picture);
        return index;
    }

    /// The live view's own slot, else an empty one, else the one unused for
    /// longest.
    fn liveSlot(self: *const Clouds, name: ViewName) usize {
        var oldest: usize = 0;
        var empty: ?usize = null;
        for (self.views[0..max_views], 0..) |slot, index| {
            const view = slot orelse {
                if (empty == null) empty = index;
                continue;
            };
            if (std.meta.eql(view.name, name)) return index;
            if (self.views[oldest] == null or view.last_used < self.views[oldest].?.last_used) oldest = index;
        }
        return empty orelse oldest;
    }
};

/// Whether the frame before says nothing about this one.
fn cut(view: *const View, frame: *const Frame) bool {
    if (view.world_identity != frame.world_identity) return true;
    const step = frame.time - view.time;
    if (!(step >= 0 and step <= longest_step)) return true;
    var turned: f32 = 0;
    var moved: f32 = 0;
    for (0..3) |axis| {
        turned += view.forward[axis] * frame.forward[axis];
        const way = view.eye[axis] - frame.params.eye[axis];
        moved += way * way;
    }
    return !(turned > 0.7) or !(moved < longest_way * longest_way);
}

fn makeView(clouds: *const Clouds, frame: *const Frame, picture: Picture) ?View {
    const device = clouds.device;
    const pipelines = &clouds.pipelines.?;
    const size = picture.size(frame.size);
    var view = View{ .name = frame.view, .size = frame.size, .picture = picture };
    for (0..2) |index| {
        // Alone it has no frame before it and none after: a texel stands in.
        const side: [3]u32 = if (index == 0 or frame.view == .live) .{ size[0], size[1], 1 } else .{ 1, 1, 1 };
        view.light[index] = .make(device, "cloud_light", light_format, side);
        view.distance[index] = .make(device, "cloud_distance", distance_format, side);
    }
    view.params = air.createBuffer(device, "cloud_frame", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params));
    if (!view.whole() or pipelines.shapes.view == null) {
        view.free();
        return null;
    }
    const alive: usize = if (frame.view == .live) 2 else 1;
    for (0..alive) |writes| {
        view.walk_groups[writes] = air.group(device, "cloud_walk_bg", pipelines.walk_layout, &.{
            air.bufferBinding(0, view.params, @sizeOf(Params)),
            air.viewBinding(1, pipelines.shapes.view),
            air.samplerBinding(2, pipelines.sampler),
            air.viewBinding(3, view.light[1 - writes].view),
            air.viewBinding(4, view.distance[1 - writes].view),
            air.viewBinding(5, view.light[writes].view),
            air.viewBinding(6, view.distance[writes].view),
        });
        view.over_groups[writes] = air.group(device, "cloud_layer_bg", pipelines.over_layout, &.{
            air.viewBinding(0, view.light[writes].view),
            air.viewBinding(1, view.distance[writes].view),
            air.bufferBinding(2, view.params, @sizeOf(Params)),
        });
    }
    return view;
}

fn storageEntry(binding: u32, format: wgpu.WGPUTextureFormat, dimension: wgpu.WGPUTextureViewDimension) wgpu.WGPUBindGroupLayoutEntry {
    var entry = air.emptyEntry(binding);
    entry.storageTexture.access = wgpu.WGPUStorageTextureAccess_WriteOnly;
    entry.storageTexture.format = format;
    entry.storageTexture.viewDimension = dimension;
    return entry;
}

test {
    _ = @import("clouds_render_tests.zig");
}

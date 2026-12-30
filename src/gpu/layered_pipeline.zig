//! Drawing surfaces with layers over their metal and roughness: a clear coat,
//! sheen, glass, brushed metal, a thin film (docs/RENDERING.md → "Surface
//! layers").
//!
//! **Costs nothing unused.** The layers are a second shader file
//! (`shaders/pbr_layers.wgsl`) after `pbr.wgsl` in a module of its own, so the
//! shader every other surface is drawn with does not hold a line of them. Each
//! layer is an `override` of that module, so a material's pipeline holds the
//! layers it has. And the module, the pipelines and everything else here are
//! made the first time a frame draws such a material.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const forward = @import("forward_pipeline.zig");
const texture_mod = @import("../assets/texture.zig");
const surface_layers = @import("../assets/surface_layers.zig");
const gltf_material = @import("../assets/gltf_material.zig");

const LayerMaps = @import("../assets/layer_maps.zig").LayerMaps;

const ForwardPipeline = forward.ForwardPipeline;
const Layer = surface_layers.Layer;
const LayerSet = surface_layers.LayerSet;
const Layers = surface_layers.Layers;
const Map = gltf_material.Map;
const Texture = texture_mod.Texture;

const shaders = "../shaders/";
const layers_src = @embedFile(shaders ++ "pbr_layers.wgsl");
const module_src = [2][]const u8{ forward.main_shader_src ++ layers_src, forward.skin_main_shader_src ++ layers_src };
const behind_src = @embedFile(shaders ++ "scene_behind.wgsl");

/// Combinations of layers and pipeline variants kept; a draw past them is the
/// plain surface.
const max_pipelines = 128;
/// The most levels of the picture behind glass: 4096 pixels down to one.
const max_behind_levels = 13;
/// Entries the parameter buffer starts with.
const initial_params: u32 = 32;

/// The numbers of one material's layers, as the shader reads them:
/// `shaders/pbr_layers.wgsl`'s `Layers`, which says what each lane is.
pub const LayerParams = extern struct {
    coat: [4]f32,
    sheen: [4]f32,
    specular: [4]f32,
    transmission: [4]f32,
    absorption: [4]f32,
    anisotropy: [4]f32,
    iridescence: [4]f32,
    diffuse_transmission: [4]f32,

    /// `layers` with the maps of `textures` (not those of the layers in
    /// `renamed`), of which `second` are laid out by the mesh's second UV
    /// layout; `scale` is how many metres one of the mesh's own is.
    pub fn of(layers: *const Layers, textures: ?*const LayerTextures, renamed: LayerSet, second: gltf_material.MapSet, scale: f32) LayerParams {
        const maps = MapCodes{ .textures = textures, .renamed = renamed, .second = second };
        // The reflectance of that index against air, seen head-on.
        const head_on = std.math.pow(f32, (layers.ior - 1) / (layers.ior + 1), 2);
        var taken = [3]f32{ 0, 0, 0 };
        if (layers.attenuation_distance > 0) {
            for (&taken, layers.attenuation_color) |*lane, left| lane.* = -@log(@max(left, 1e-4)) / layers.attenuation_distance;
        }
        const turn = std.math.degreesToRadians(layers.anisotropy_rotation);
        return .{
            .coat = .{ layers.clearcoat, layers.clearcoat_roughness, layers.clearcoat_normal_scale, maps.lane(.{ .clearcoat, .clearcoat_roughness, .clearcoat_normal, null }) },
            .sheen = layers.sheen_color ++ .{layers.sheen_roughness},
            .specular = .{ head_on * layers.specular_color[0], head_on * layers.specular_color[1], head_on * layers.specular_color[2], layers.specular },
            .transmission = .{ layers.transmission, layers.ior, layers.thickness * scale, maps.lane(.{ .transmission, .thickness, .sheen_color, .sheen_roughness }) },
            .absorption = taken ++ .{maps.lane(.{ .specular, .specular_color, .anisotropy, .iridescence })},
            .anisotropy = .{ layers.anisotropy, @cos(turn), @sin(turn), maps.lane(.{ .iridescence_thickness, .diffuse_transmission, .diffuse_transmission_color, null }) },
            .iridescence = .{ layers.iridescence, layers.iridescence_ior, layers.iridescence_thickness_min, layers.iridescence_thickness },
            .diffuse_transmission = layers.diffuse_transmission_color ++ .{layers.diffuse_transmission},
        };
    }
};

const MapCodes = struct {
    textures: ?*const LayerTextures,
    renamed: LayerSet,
    second: gltf_material.MapSet,

    /// Four maps in one lane, five bits each: 0 is none, else one more than
    /// twice the array layer, plus 1 for the second UV layout.
    fn lane(self: MapCodes, wanted: [4]?Map) f32 {
        const textures = self.textures orelse return 0;
        var bits: u32 = 0;
        for (wanted, 0..) |entry, slot| {
            const map = entry orelse continue;
            if (self.renamed.contains(Layer.of(map).?)) continue;
            const layer: u32 = textures.layer.get(map) orelse continue;
            bits |= (layer * 2 + @intFromBool(self.second.contains(map)) + 1) << @intCast(slot * 5);
        }
        return @floatFromInt(bits);
    }
};

/// The maps of one material's layers on the GPU: the colours in one array
/// texture, the numbers in another.
pub const LayerTextures = struct {
    colors: ?Texture = null,
    numbers: ?Texture = null,
    /// Which layer of its array each map is in.
    layer: std.EnumArray(Map, ?u4) = .initFill(null),
    /// Group 3 over these, made by the first draw and again when what every
    /// such group shares is (`LayeredPipelines.generation`).
    group: wgpu.WGPUBindGroup = null,
    generation: u32 = 0,

    pub fn upload(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, maps: *const LayerMaps) LayerTextures {
        return .{
            .colors = if (maps.colors.len > 0) .fromChains(device, queue, maps.colors, .srgb) else null,
            .numbers = if (maps.numbers.len > 0) .fromChains(device, queue, maps.numbers, .linear) else null,
            .layer = maps.layer,
        };
    }

    pub fn deinit(self: *LayerTextures) void {
        if (self.group) |group| wgpu.wgpuBindGroupRelease(group);
        if (self.colors) |*texture| texture.deinit();
        if (self.numbers) |*texture| texture.deinit();
        self.* = undefined;
    }
};

/// All that one of these pipelines is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    base: forward.PipelineBase,
    layout: wgpu.WGPUBindGroupLayout,
    /// Null has the shader compiled for this pipeline alone.
    module: wgpu.WGPUShaderModule,
    variant: forward.LitVariant,
    layers: LayerSet,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const own = if (self.module == null) createModule(self.base, self.variant) else null;
        defer if (own) |module| pipeline_share.releaseShaderModule(module);
        return self.base.createLayered(own orelse self.module, self.variant, .{
            .layout = self.layout,
            .fragment_entry = if (self.variant.hdr) "fs_layers_hdr" else "fs_layers",
            .constants = &layerConstants(self.layers),
        });
    }
};

fn createModule(base: forward.PipelineBase, variant: forward.LitVariant) wgpu.WGPUShaderModule {
    return forward.createLitShader(base.device, "layered_shader", module_src[@intFromBool(variant.skinned)], base.suns(variant));
}

/// What a frame with layered surfaces needs besides the scene's own.
pub const LayeredPipelines = struct {
    /// What the first such frame makes.
    made: ?Made = null,
    keys: [max_pipelines]Key = undefined,
    pipelines: [max_pipelines]pipeline_builder.Slot = undefined,
    /// How many pipelines there are.
    built: u32 = 0,
    /// With no more than this many, those of another weather stay (`forgetWeather`).
    roomy: u32 = max_pipelines / 2,
    /// Counts what the bind groups share being made anew.
    generation: u32 = 1,

    const Key = struct {
        variant: forward.LitVariant,
        layers: LayerSet,

        fn eql(a: Key, b: Key) bool {
            return a.variant == b.variant and a.layers.eql(b.layers);
        }

        /// The one that can stand in for it.
        fn underOtherSun(self: Key) Key {
            return .{ .variant = self.variant.underOtherSun(), .layers = self.layers };
        }
    };

    const Made = struct {
        layout: wgpu.WGPUBindGroupLayout,
        modules: forward.LitModules = .{},
        /// One white pixel each, for a material with no maps.
        blank: LayerTextures,
        /// What glass shows before the first picture behind it was taken.
        blank_behind: Texture,
        sampler: wgpu.WGPUSampler,
        params: wgpu.WGPUBuffer,
        params_capacity: u32,
        behind: ?Behind = null,
        behind_stage: ?BehindStage = null,
        screen: ?Screen = null,

        fn ensureStage(self: *Made, device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat) *BehindStage {
            if (self.behind_stage == null) self.behind_stage = .create(device, format);
            return &self.behind_stage.?;
        }
    };

    pub fn deinit(self: *LayeredPipelines) void {
        for (self.pipelines[0..self.built]) |*slot| slot.release();
        if (self.made) |*made| {
            if (made.behind) |*behind| behind.deinit();
            if (made.screen) |*screen| screen.deinit();
            if (made.behind_stage) |*stage| stage.deinit();
            made.blank.deinit();
            made.blank_behind.deinit();
            made.modules.deinit();
            wgpu.wgpuSamplerRelease(made.sampler);
            wgpu.wgpuBufferRelease(made.params);
            pipeline_share.releaseBindGroupLayout(made.layout);
        }
        self.* = .{};
    }

    /// The frame's layered materials, entry 0 the plain surface. With none of
    /// them nothing is made and nothing is written.
    pub fn upload(self: *LayeredPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, params: []const LayerParams) void {
        if (params.len <= 1) return;
        const made = self.ensureMade(device, queue);
        if (params.len > made.params_capacity) {
            wgpu.wgpuBufferRelease(made.params);
            made.params_capacity = std.math.ceilPowerOfTwoAssert(u32, @intCast(params.len));
            made.params = createParams(device, made.params_capacity);
            self.generation += 1;
        }
        wgpu.wgpuQueueWriteBuffer(queue, made.params, 0, params.ptr, params.len * @sizeOf(LayerParams));
    }

    /// Every pipeline and bind group `draws` need, before a pass records them.
    pub fn prepare(owner: *ForwardPipeline, draws: []const forward.DrawCommand, hdr: bool) void {
        const self = &owner.layered;
        for (draws) |draw| {
            if (draw.layers.eql(.empty)) continue;
            const made = self.ensureMade(owner.device, owner.queue);
            var key = keyOf(owner, draw, hdr);
            self.ensurePipeline(owner, key);
            // With its twin, as `ensureVariantsFor` does: one that starts to
            // fade must find it there.
            key.variant.holes = true;
            self.ensurePipeline(owner, key);
            const textures = draw.layer_textures orelse &made.blank;
            if (textures.group != null and textures.generation == self.generation) continue;
            if (textures.group) |group| wgpu.wgpuBindGroupRelease(group);
            textures.group = createGroup(owner.device, made, textures);
            textures.generation = self.generation;
        }
    }

    /// The pipeline `draw` goes through with its layers, or null: the plain
    /// surface, for a draw with none and one past `max_pipelines`.
    pub fn pipelineFor(self: *const LayeredPipelines, owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) ?wgpu.WGPURenderPipeline {
        if (draw.layers.eql(.empty)) return null;
        const key = keyOf(owner, draw, hdr);
        return self.ready(key) orelse self.ready(key.underOtherSun());
    }

    /// Group 3 of `draw`; `prepare` made it.
    pub fn groupFor(self: *const LayeredPipelines, draw: forward.DrawCommand) wgpu.WGPUBindGroup {
        return (draw.layer_textures orelse &self.made.?.blank).group;
    }

    /// Where a frame with glass and no post-processing is drawn instead of its
    /// target, which may be a window's and unreadable: the same `format`, so
    /// everything in it draws as it does without glass. `showScreen` ends it.
    pub fn screenView(self: *LayeredPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, format: wgpu.WGPUTextureFormat, width: u32, height: u32) wgpu.WGPUTextureView {
        const made = self.ensureMade(device, queue);
        const stage = made.ensureStage(device, format);
        if (made.screen) |*screen| if (screen.width != width or screen.height != height) {
            screen.deinit();
            made.screen = null;
        };
        if (made.screen == null) made.screen = .create(device, stage, made.sampler, width, height);
        return made.screen.?.view;
    }

    /// Have the pipeline there that a frame with a `screenView` ends with; false when it was.
    pub fn prepareScreen(self: *LayeredPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, format: wgpu.WGPUTextureFormat) bool {
        const stage = self.ensureMade(device, queue).ensureStage(device, format);
        if (stage.made.get(.show) != null) return false;
        _ = stage.pipeline(device, .show);
        return true;
    }

    /// The finished `screenView` onto the frame's own `target`, submitted.
    pub fn showScreen(self: *LayeredPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, target: wgpu.WGPUTextureView) void {
        const made = &self.made.?;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = label("glass_screen") });
        fill(encoder, target, made.behind_stage.?.pipeline(device, .show), made.screen.?.reader);
        submit.submitEncoder(queue, encoder, "glass_screen");
    }

    /// Take the frame so far, `source`, as the picture behind glass: a copy
    /// and its smaller levels, submitted. `encoded`: it is a `screenView`,
    /// tone-mapped already. `over` is drawn after the glass and yet belongs behind
    /// it: laid over the copy while it is sharp (linear, `Behind.format`).
    pub fn takeBehind(self: *LayeredPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, format: wgpu.WGPUTextureFormat, source: wgpu.WGPUTextureView, width: u32, height: u32, encoded: bool, over: ?forward.Over) void {
        const made = self.ensureMade(device, queue);
        const stage = made.ensureStage(device, format);
        if (made.behind) |*behind| if (behind.width != width or behind.height != height) {
            behind.deinit();
            made.behind = null;
        };
        if (made.behind == null) {
            made.behind = .create(device, stage, made.sampler, width, height);
            self.generation += 1;
        }
        made.behind.?.take(device, queue, stage, made.sampler, source, encoded, over);
    }

    fn keyOf(owner: *const ForwardPipeline, draw: forward.DrawCommand, hdr: bool) Key {
        var variant = owner.litVariant(draw, hdr);
        variant.toon = false;
        return .{ .variant = variant, .layers = draw.layers };
    }

    fn find(self: *const LayeredPipelines, key: Key) ?usize {
        for (self.keys[0..self.built], 0..) |known, place| if (known.eql(key)) return place;
        return null;
    }

    /// The pipeline of `key`, if that is there.
    fn ready(self: *const LayeredPipelines, key: Key) ?wgpu.WGPURenderPipeline {
        const place = self.find(key) orelse return null;
        return if (self.pipelines[place].pipeline) |made| made else null;
    }

    /// A scene has one weathering: what solid surfaces were drawn with under
    /// another is given back once the table is half full, or a few changes of it
    /// would fill it. Not before: a picture of something dry between two frames of a
    /// window, as an asset's in the editor, is two changes, and the window draws on.
    pub fn forgetWeather(self: *LayeredPipelines, now: forward.Weathering) void {
        if (self.built > self.roomy) self.giveBack(now, null);
    }

    /// With a `soft_sun`, also those for the other kind of sun that no longer stand in for any.
    fn giveBack(self: *LayeredPipelines, now: forward.Weathering, soft_sun: ?bool) void {
        var kept: u32 = 0;
        for (0..self.built) |index| {
            const key = self.keys[index];
            const slot = &self.pipelines[index];
            const spare = if (soft_sun) |own| key.variant.soft_sun != own and self.ready(key.underOtherSun()) != null else false;
            // One that is being made stays: `release` ends no order.
            if (slot.order == null and (spare or (!key.variant.translucent and key.variant.weather != now))) {
                slot.release();
                continue;
            }
            self.keys[kept] = key;
            self.pipelines[kept] = self.pipelines[index];
            kept += 1;
        }
        self.built = kept;
    }

    fn ensurePipeline(self: *LayeredPipelines, owner: *ForwardPipeline, key: Key) void {
        if (self.ready(key) != null) return;
        const stands = owner.makesDo() and self.ready(key.underOtherSun()) != null;
        if (stands and !owner.misses(key.variant.soft_sun)) return;
        if (self.find(key) == null) {
            // More kinds of surface than half the table has: they come before another weather's.
            if (self.built == max_pipelines) self.giveBack(owner.weathered, owner.soft_sun);
            if (self.built == max_pipelines) return;
            self.keys[self.built] = key;
            self.pipelines[self.built] = .{};
            self.built += 1;
        }
        const made = &self.made.?;
        const base = owner.base();
        const module = made.modules.place(base.suns(key.variant), key.variant.skinned);
        // A thread compiles its own.
        if (module.* == null and !stands) module.* = createModule(base, key.variant);
        const other = if (self.find(key.underOtherSun())) |place| &self.pipelines[place] else null;
        _ = owner.eitherOf(&self.pipelines[self.find(key).?], other, true, .{ .layered = .{ .base = base, .layout = made.layout, .module = module.*, .variant = key.variant, .layers = key.layers } });
    }

    fn ensureMade(self: *LayeredPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) *Made {
        if (self.made == null) {
            const white = [4]u8{ 255, 255, 255, 255 };
            self.made = .{
                .layout = createLayout(device),
                .blank = .{ .colors = .solidArray(device, queue, white, .srgb), .numbers = .solidArray(device, queue, white, .linear) },
                .blank_behind = .solid(device, queue, white, .linear),
                .sampler = createSampler(device),
                .params = createParams(device, initial_params),
                .params_capacity = initial_params,
            };
        }
        return &self.made.?;
    }
};

/// `pbr_layers.wgsl`'s switches for a material wearing `layers`.
pub fn layerConstants(layers: LayerSet) [layer_count]wgpu.WGPUConstantEntry {
    var constants: [layer_count]wgpu.WGPUConstantEntry = undefined;
    inline for (&constants, comptime std.enums.values(Layer)) |*constant, layer| {
        const name = comptime "LAYER_" ++ upper(@tagName(layer));
        constant.* = forward.constantEntry(name, layers.contains(layer));
    }
    return constants;
}

const layer_count = std.enums.values(Layer).len;

fn upper(comptime name: []const u8) *const [name.len]u8 {
    comptime {
        var out: [name.len]u8 = undefined;
        _ = std.ascii.upperString(&out, name);
        const final = out;
        return &final;
    }
}

// ─── The picture behind glass ───────────────────────────────────────────────

/// The shader that fills `Behind`, once for every size.
const BehindStage = struct {
    layout: wgpu.WGPUBindGroupLayout,
    module: wgpu.WGPUShaderModule,
    pipeline_layout: wgpu.WGPUPipelineLayout,
    /// Each made as something first goes through it: water one sees into only needs `show`.
    made: std.EnumArray(Step, wgpu.WGPURenderPipeline) = .initFill(null),
    /// The window's, and `Screen`'s.
    format: wgpu.WGPUTextureFormat,

    const Step = enum { copy, decode, halve, show };

    fn create(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat) BehindStage {
        var entries: [2]wgpu.WGPUBindGroupLayoutEntry = undefined;
        for (&entries, 0..) |*entry, binding| entry.* = layoutEntry(@intCast(binding));
        entries[0].texture = sampled(wgpu.WGPUTextureViewDimension_2D);
        entries[1].sampler = filtering;
        const layout = createBindGroupLayout(device, &entries);
        return .{
            .layout = layout,
            .module = forward.createShaderModule(device, "scene_behind", behind_src),
            .pipeline_layout = pipeline_share.pipelineLayout(device, &.{
                .nextInChain = null,
                .label = label("scene_behind"),
                .bindGroupLayoutCount = 1,
                .bindGroupLayouts = &layout,
            }),
            .format = format,
        };
    }

    fn pipeline(self: *BehindStage, device: wgpu.WGPUDevice, step: Step) wgpu.WGPURenderPipeline {
        const place = self.made.getPtr(step);
        if (place.* == null) place.* = switch (step) {
            .show => createBehindPipeline(device, self.module, self.pipeline_layout, "fs_behind_show", self.format),
            inline else => |other| createBehindPipeline(device, self.module, self.pipeline_layout, "fs_behind_" ++ @tagName(other), Behind.format),
        };
        return place.*;
    }

    fn deinit(self: *BehindStage) void {
        for (self.made.values) |one| if (one) |there| pipeline_share.releaseRenderPipeline(there);
        pipeline_share.releasePipelineLayout(self.pipeline_layout);
        pipeline_share.releaseShaderModule(self.module);
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    fn group(self: *const BehindStage, device: wgpu.WGPUDevice, source: wgpu.WGPUTextureView, sampler: wgpu.WGPUSampler) wgpu.WGPUBindGroup {
        const entries = [_]wgpu.WGPUBindGroupEntry{ textureEntry(0, source), samplerEntry(1, sampler) };
        return createBindGroup(device, self.layout, &entries);
    }
};

/// A frame with glass and no post-processing, in the window's own format.
const Screen = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    reader: wgpu.WGPUBindGroup,
    width: u32,
    height: u32,

    fn create(device: wgpu.WGPUDevice, stage: *const BehindStage, sampler: wgpu.WGPUSampler, width: u32, height: u32) Screen {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label("glass_screen"),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = stage.format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        const view = wgpu.wgpuTextureCreateView(texture, null);
        return .{ .texture = texture, .view = view, .reader = stage.group(device, view, sampler), .width = width, .height = height };
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn deinit(self: *Screen) void {
        wgpu.wgpuBindGroupRelease(self.reader);
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

/// The frame's opaque half at the picture's size, with every level below it.
const Behind = struct {
    texture: wgpu.WGPUTexture,
    whole: wgpu.WGPUTextureView,
    levels: [max_behind_levels]wgpu.WGPUTextureView = @splat(null),
    /// Reading level i, for filling level i + 1.
    readers: [max_behind_levels]wgpu.WGPUBindGroup = @splat(null),
    count: u32,
    width: u32,
    height: u32,

    const format = wgpu.WGPUTextureFormat_RGBA16Float;

    fn create(device: wgpu.WGPUDevice, stage: *const BehindStage, sampler: wgpu.WGPUSampler, width: u32, height: u32) Behind {
        const count = @min(max_behind_levels, texture_mod.mipLevelCount(width, height));
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label("scene_behind"),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = count,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        var out = Behind{ .texture = texture, .whole = wgpu.wgpuTextureCreateView(texture, null), .count = count, .width = width, .height = height };
        for (out.levels[0..count], out.readers[0..count], 0..) |*view, *reader, level| {
            view.* = wgpu.wgpuTextureCreateView(texture, &.{
                .nextInChain = null,
                .label = label("scene_behind"),
                .format = format,
                .dimension = wgpu.WGPUTextureViewDimension_2D,
                .baseMipLevel = @intCast(level),
                .mipLevelCount = 1,
                .baseArrayLayer = 0,
                .arrayLayerCount = 1,
                .aspect = wgpu.WGPUTextureAspect_All,
            });
            reader.* = stage.group(device, view.*, sampler);
        }
        return out;
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn deinit(self: *Behind) void {
        for (self.levels[0..self.count], self.readers[0..self.count]) |view, reader| {
            wgpu.wgpuBindGroupRelease(reader);
            wgpu.wgpuTextureViewRelease(view);
        }
        wgpu.wgpuTextureViewRelease(self.whole);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }

    fn take(self: *const Behind, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, stage: *BehindStage, sampler: wgpu.WGPUSampler, source: wgpu.WGPUTextureView, encoded: bool, over: ?forward.Over) void {
        const first = stage.group(device, source, sampler);
        defer wgpu.wgpuBindGroupRelease(first);
        var encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = label("scene_behind") });
        fill(encoder, self.levels[0], stage.pipeline(device, if (encoded) .decode else .copy), first);
        if (over) |more| {
            submit.submitEncoder(queue, encoder, "scene_behind");
            more.draw(more.context, self.levels[0]);
            encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = label("scene_behind") });
        }
        for (self.levels[1..self.count], self.readers[0 .. self.count - 1]) |target, reader| fill(encoder, target, stage.pipeline(device, .halve), reader);
        submit.submitEncoder(queue, encoder, "scene_behind");
    }
};

/// All of `target` through `pipeline`, reading `source`.
fn fill(encoder: wgpu.WGPUCommandEncoder, target: wgpu.WGPUTextureView, pipeline: wgpu.WGPURenderPipeline, source: wgpu.WGPUBindGroup) void {
    const attachment = wgpu.WGPURenderPassColorAttachment{
        .view = target,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
    const pass = passes.beginRender(encoder, &.{
        .nextInChain = null,
        .label = label("scene_behind"),
        .colorAttachmentCount = 1,
        .colorAttachments = &attachment,
        .depthStencilAttachment = null,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    });
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, source, 0, null);
    wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    passes.endRender(pass);
}

fn createBehindPipeline(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, layout: wgpu.WGPUPipelineLayout, fragment_entry: []const u8, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
    const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("scene_behind"),
        .layout = layout,
        .vertex = .{ .nextInChain = null, .module = module, .entryPoint = label("vs_behind"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = module, .entryPoint = label(fragment_entry), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
    });
}

// ─── Group 3 ────────────────────────────────────────────────────────────────

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var entries: [5]wgpu.WGPUBindGroupLayoutEntry = undefined;
    for (&entries, 0..) |*entry, binding| entry.* = layoutEntry(@intCast(binding));
    entries[0].texture = sampled(wgpu.WGPUTextureViewDimension_2DArray);
    entries[1].texture = sampled(wgpu.WGPUTextureViewDimension_2DArray);
    entries[2].texture = sampled(wgpu.WGPUTextureViewDimension_2D);
    entries[3].sampler = filtering;
    entries[4].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(LayerParams) };
    return createBindGroupLayout(device, &entries);
}

fn createGroup(device: wgpu.WGPUDevice, made: *const LayeredPipelines.Made, textures: *const LayerTextures) wgpu.WGPUBindGroup {
    const entries = [_]wgpu.WGPUBindGroupEntry{
        textureEntry(0, (textures.colors orelse made.blank.colors.?).view),
        textureEntry(1, (textures.numbers orelse made.blank.numbers.?).view),
        textureEntry(2, if (made.behind) |*behind| behind.whole else made.blank_behind.view),
        samplerEntry(3, made.sampler),
        .{ .nextInChain = null, .binding = 4, .buffer = made.params, .offset = 0, .size = @as(u64, made.params_capacity) * @sizeOf(LayerParams), .sampler = null, .textureView = null },
    };
    return createBindGroup(device, made.layout, &entries);
}

fn createParams(device: wgpu.WGPUDevice, capacity: u32) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label("layer_params"),
        .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst,
        .size = @as(u64, capacity) * @sizeOf(LayerParams),
        .mappedAtCreation = @intFromBool(false),
    });
}

/// Smooth, across levels too, and stopping at the picture's edge.
fn createSampler(device: wgpu.WGPUDevice) wgpu.WGPUSampler {
    return wgpu.wgpuDeviceCreateSampler(device, &.{
        .nextInChain = null,
        .label = label("scene_behind"),
        .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
        .magFilter = wgpu.WGPUFilterMode_Linear,
        .minFilter = wgpu.WGPUFilterMode_Linear,
        .mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear,
        .lodMinClamp = 0,
        .lodMaxClamp = max_behind_levels,
        .compare = wgpu.WGPUCompareFunction_Undefined,
        .maxAnisotropy = 1,
    });
}

// ─── wgpu's structs, short ──────────────────────────────────────────────────

const filtering = wgpu.WGPUSamplerBindingLayout{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

/// Unused parts stay all-zero: "not used".
fn layoutEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Fragment;
    return entry;
}

fn sampled(dimension: wgpu.WGPUTextureViewDimension) wgpu.WGPUTextureBindingLayout {
    return .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = dimension, .multisampled = @intFromBool(false) };
}

fn textureEntry(binding: u32, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = view };
}

fn samplerEntry(binding: u32, sampler: wgpu.WGPUSampler) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = sampler, .textureView = null };
}

fn createBindGroupLayout(device: wgpu.WGPUDevice, entries: []const wgpu.WGPUBindGroupLayoutEntry) wgpu.WGPUBindGroupLayout {
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("surface_layers"), .entryCount = entries.len, .entries = entries.ptr });
}

fn createBindGroup(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout, entries: []const wgpu.WGPUBindGroupEntry) wgpu.WGPUBindGroup {
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label("surface_layers"), .layout = layout, .entryCount = entries.len, .entries = entries.ptr });
}

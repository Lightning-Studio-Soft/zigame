//! Drawing water one sees into: a `Water` with `clarity` (docs/RENDERING.md →
//! "Water one sees into").
//!
//! Its surface is no mesh: one triangle over the picture, of which every pixel
//! goes along its own ray to where it meets the waves (`shaders/water_surface.wgsl`).
//! It writes depth, so what is drawn after it is before it or behind it.
//!
//! **Costs nothing unused.** Its shader stands after `pbr.wgsl` in a module of its
//! own, and that module, the pipelines and the copy of the picture it looks through
//! are made the first time a frame draws such water. Any other `Water` is the grid
//! it always was.
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const post_pipeline = @import("post_pipeline.zig");
const screen_pass = @import("screen_pass.zig");
const submit = @import("submit.zig");
const sun_asks = @import("sun_asks.zig");
const ripples = @import("../water/ripples.zig");
const water_below = @import("water_below.zig");
const water_chops = @import("water_chops.zig");
const water_coming = @import("water_coming.zig");
const WaterDetail = @import("../project/rendering_settings.zig").WaterDetail;
const math = @import("../math/vec.zig");
const Plane = @import("../water/plane.zig").Plane;
const Wave = @import("../components/water.zig").Wave;

const ForwardPipeline = forward.ForwardPipeline;
const label = screen_pass.label;

/// Before a project's file, which may ask for the sun wherever it likes, and before
/// the engine's own look.
pub const base_src = forward.asking(forward.main_shader_src, sun_asks.elsewhere) ++ surface_src;
/// The same with nothing of a soft sun in it (`sun_asks.hardOnly`).
pub const base_hard_src = forward.asking(forward.main_shader_src, sun_asks.elsewhere_hard) ++ surface_src;
const surface_src = @embedFile("../shaders/water.wgsl") ++ @embedFile("../shaders/water_surface.wgsl") ++ @embedFile("../shaders/water_look.wgsl") ++ "\n";
/// The large waves of the component, and the look of `water_look.wgsl`.
pub const waves_src = @embedFile("../shaders/water_waves.wgsl");
pub const look_src = @embedFile("../shaders/water_own_look.wgsl");
const module_src = base_src ++ waves_src ++ look_src ++ @embedFile("../shaders/water_below.wgsl");
const behind_src = @embedFile("../shaders/water_behind.wgsl");

const light_format = wgpu.WGPUTextureFormat_RGBA16Float;
const depth_format = wgpu.WGPUTextureFormat_R32Float;
/// Pictures without water after which its copies of them are given back.
pub const kept_pictures = 300;

fn ripplesOf(device: wgpu.WGPUDevice, side: u32) screen_pass.Surface {
    const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
        .nextInChain = null,
        .label = screen_pass.label("water_ripples"),
        .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = side, .height = side, .depthOrArrayLayers = 1 },
        .format = light_format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    });
    return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null), .width = side, .height = side };
}

/// One water's numbers and the frame's, as `water.wgsl` reads them (`WaterData`).
pub const Numbers = extern struct {
    from_clip: [16]f32,
    /// The picture's size, and one over it.
    size: [4]f32,
    /// The colour of deep water, and `clarity`.
    color: [4]f32,
    /// Foam, how deep it reaches, chop, caustics.
    look: [4]f32,
    /// Which way the wind draws the small waves, and how far the current has carried
    /// what drifts.
    wind: [4]f32,
    /// Towards the sun, and its place among the lights; less than 0 without one.
    sun: [4]f32,
    /// The way the camera looks, and 1 where the surface is the engine's own.
    forward: [4]f32,
    /// What the picture's depth is made of (`water_rays.depthOf`).
    deep: [4]f32,
    /// Where a point of the world lies on the square of the ripples (`water.wgsl`).
    ripples_x: [4]f32 = @splat(0),
    ripples_z: [4]f32 = @splat(0),
    ripples: [4]f32 = @splat(0),
    /// Where each pixel looks from and which way (`water_rays.zig`).
    near: [3][4]f32,
    far: [3][4]f32,
    /// Where the water lies.
    over: [4]f32,
    along: [4]f32,
    across: [4]f32,
    waves: [3][4]f32,
    /// One over the side of each square of small waves (`gpu/water_chops.zig`).
    squares: [4]f32,
    /// Half its width and length, how far under and over its rest its surface may be.
    reach: [4]f32,
    /// How the eye's way to it is gone.
    march: [4]f32,
    /// A pixel's width a metre off, and at any distance; roughness; how steep it may be.
    lens: [4]f32,
    values: [32]f32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Numbers) == 608);
    }
};

/// Where a water lies and how its large waves stand, as `Numbers` has them.
pub const Place = struct {
    over: [4]f32,
    along: [4]f32,
    across: [4]f32,
    waves: [3][4]f32,
    /// How steep they are where all of them are steepest at once.
    steepest: f32,

    /// The surface of `plane` with its large `waves` as they are at `time`.
    pub fn of(plane: *const Plane, waves: *const [3]Wave, time: f32) Place {
        var out: Place = .{
            .over = water_below.axisOf(plane, plane.up),
            .along = water_below.axisOf(plane, plane.right),
            .across = water_below.axisOf(plane, plane.ahead),
            .waves = undefined,
            .steepest = 0,
        };
        for (&out.waves, waves) |*to, wave| {
            to.* = .{
                wave.number * wave.direction[0] / plane.scale[0],
                wave.number * wave.direction[1] / plane.scale[2],
                wave.amplitude * plane.scale[1],
                // Whole turns of it say nothing, and take the last digits.
                @mod(wave.frequency * time, 2 * std.math.pi),
            };
            out.steepest += @sqrt(to[0] * to[0] + to[1] * to[1]) * to[2];
        }
        return out;
    }
};

/// What one water has on the card, for as long as it is drawn.
pub const Surface = struct {
    numbers: wgpu.WGPUBuffer = null,
    /// The ripples of whoever wades in it, made when somebody first does, and which
    /// of their states is on it (`water/ripples.zig`).
    ripples: ?screen_pass.Surface = null,
    ripples_version: u32 = 0,
    /// What its current was and where what drifts on it had come to by then, so that
    /// a current that turns moves nothing at once (`Drift`).
    drift: Drift = .{},
    /// How far each side of it has come, where a window went on without.
    coming: std.EnumArray(Side, water_coming.Coming) = .initFill(.{}),

    pub fn deinit(self: *Surface) void {
        if (self.numbers) |buffer| wgpu.wgpuBufferRelease(buffer);
        screen_pass.Surface.drop(&self.ripples);
        self.* = .{};
    }

    /// Put `field` on the card, `staging` being room for it. Nothing when it has not
    /// changed since.
    pub fn putRipples(self: *Surface, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, field: *const ripples.Field, staging: *[ripples.count]ripples.Texel) void {
        if (self.ripples == null) {
            self.ripples = ripplesOf(device, ripples.side);
        } else if (self.ripples_version == field.version) return;
        self.ripples_version = field.version;
        field.write(staging);
        const bytes = std.mem.asBytes(staging);
        wgpu.wgpuQueueWriteTexture(
            queue,
            &.{ .texture = self.ripples.?.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            bytes.ptr,
            bytes.len,
            &.{ .offset = 0, .bytesPerRow = ripples.side * @sizeOf(ripples.Texel), .rowsPerImage = ripples.side },
            &.{ .width = ripples.side, .height = ripples.side, .depthOrArrayLayers = 1 },
        );
    }
};

/// How far a current has carried the foam: its speed times the clock while it is the
/// same, so one moment is one picture, and on from there when it turns.
pub const Drift = struct {
    current: [2]f32 = @splat(0),
    before: [2]f32 = @splat(0),
    known: bool = false,

    pub fn at(self: *Drift, current: [2]f32, time: f32) [2]f32 {
        if (self.known) {
            for (&self.before, self.current, current) |*lane, old, new| lane.* += (old - new) * time;
        }
        self.known = true;
        self.current = current;
        return .{ self.before[0] + current[0] * time, self.before[1] + current[1] * time };
    }
};

/// A rectangle of the picture, in pixels.
pub const Region = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    pub fn all(width: u32, height: u32) Region {
        return .{ .x = 0, .y = 0, .width = width, .height = height };
    }

    /// What holds both.
    pub fn with(self: Region, other: Region) Region {
        const x = @min(self.x, other.x);
        const y = @min(self.y, other.y);
        return .{ .x = x, .y = y, .width = @max(self.x + self.width, other.x + other.width) - x, .height = @max(self.y + self.height, other.y + other.height) - y };
    }

    pub fn meets(self: Region, other: Region) bool {
        return self.x < other.x + other.width and other.x < self.x + self.width and self.y < other.y + other.height and other.y < self.y + self.height;
    }
};

/// The pictures a project's file may read (`Water.shader_texture1` and `2`), and how.
pub const Pictures = struct {
    first: wgpu.WGPUTextureView,
    second: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
};

const details = std.enums.values(WaterDetail).len;

/// The sun, the light around and the detail that water is drawn with in a picture.
pub const Look = struct {
    soft_sun: bool,
    probes: bool,
    detail: WaterDetail,

    /// As the frame asks for it. Windows' software driver is given the least, under a hard sun: with a larger
    /// shader it draws no water, never ends or takes the program along (docs/RENDERING.md → "Traps").
    pub fn of(owner: *const ForwardPipeline) Look {
        if (owner.misreads_rays) return .{ .soft_sun = false, .probes = owner.probes, .detail = .least };
        return .{ .soft_sun = owner.soft_sun, .probes = owner.probes, .detail = owner.water.detail };
    }
};

/// One in every `ForwardPipeline`.
pub const WaterPipelines = struct {
    made: ?Made = null,
    /// The engine's own: `[detail][light probes][hdr][soft sun]` of each side.
    sides: std.EnumArray(Side, [details][2][2][2]pipeline_builder.Slot) = .initFill(@splat(@splat(@splat(@splat(.{}))))),
    /// How much of its look water has at the frame's picture quality (`Look.of`).
    detail: WaterDetail = .full,
    /// The picture of the small waves, from the first frame with less than all of it.
    chops: ?water_chops.Chops = null,
    /// Some water of this frame, or of the last one, has its small waves from that picture:
    /// at full detail one made for less may still stand in.
    reads_chops: bool = false,
    /// How long a scene's first frame waits for it, where the driver is quick.
    first_frame_ms: u32 = 1000,
    /// The wet ground and the picture from below (`water_below.zig`).
    passes: water_below.Passes = .{},
    /// Pictures since something was looked at through water.
    idle: u32 = 0,

    pub const Made = struct {
        layout: wgpu.WGPUBindGroupLayout,
        /// In the place of a material's: what `pbr.wgsl` asks of it for a drawn look
        /// that no water has (`lit_bindings`). All of it would be more textures than
        /// a shader may have.
        lit_layout: wgpu.WGPUBindGroupLayout,
        lit: wgpu.WGPUBindGroup,
        /// In the place of a mesh's bones.
        nothing_layout: wgpu.WGPUBindGroupLayout,
        nothing: wgpu.WGPUBindGroup,
        sampler: wgpu.WGPUSampler,
        /// Of water nobody wades in: one cell, at rest.
        calm: screen_pass.Surface,
        /// Of water at full detail, which works its small waves out.
        no_chops: water_chops.Squares,
        behind_layout: wgpu.WGPUBindGroupLayout,
        /// `[encoded]`: over the light itself, and over a picture as it is shown.
        behind: [2]?wgpu.WGPURenderPipeline = .{ null, null },
        /// The picture behind the water, and how far off it is.
        light: ?screen_pass.Surface = null,
        depth: ?screen_pass.Surface = null,

        fn behindPipeline(self: *Made, device: wgpu.WGPUDevice, encoded: bool) wgpu.WGPURenderPipeline {
            const pipeline = &self.behind[@intFromBool(encoded)];
            if (pipeline.* == null) pipeline.* = screen_pass.createPipeline(device, "water_behind", behind_src, self.behind_layout, "vs_kept", if (encoded) "fs_kept_shown" else "fs_kept", &.{ light_format, depth_format });
            return pipeline.*.?;
        }

        /// The groups every pipeline of water is made over.
        pub fn layouts(self: *const Made, scene: wgpu.WGPUBindGroupLayout) [4]wgpu.WGPUBindGroupLayout {
            return .{ scene, self.lit_layout, self.nothing_layout, self.layout };
        }
    };

    pub fn deinit(self: *WaterPipelines) void {
        self.passes.deinit();
        for (&self.sides.values) |*levels| for (levels) |*lights| for (lights) |*kinds| for (kinds) |*suns| for (suns) |*slot| slot.release();
        if (self.chops) |*chops| chops.deinit();
        if (self.made) |*made| {
            screen_pass.Surface.drop(&made.light);
            screen_pass.Surface.drop(&made.depth);
            for (made.behind) |pipeline| if (pipeline) |there| pipeline_share.releaseRenderPipeline(there);
            wgpu.wgpuSamplerRelease(made.sampler);
            made.calm.deinit();
            made.no_chops.deinit();
            wgpu.wgpuBindGroupRelease(made.nothing);
            wgpu.wgpuBindGroupRelease(made.lit);
            pipeline_share.releaseBindGroupLayout(made.lit_layout);
            pipeline_share.releaseBindGroupLayout(made.nothing_layout);
            pipeline_share.releaseBindGroupLayout(made.behind_layout);
            pipeline_share.releaseBindGroupLayout(made.layout);
        }
        self.* = .{};
    }

    /// A picture went by with no such water in it: after a few seconds of them the
    /// copies it is seen through are given back, 12 bytes a pixel.
    pub fn rest(self: *WaterPipelines) void {
        self.idle +|= 1;
        if (self.idle != kept_pictures) return;
        const made = if (self.made) |*there| there else return;
        screen_pass.Surface.drop(&made.light);
        screen_pass.Surface.drop(&made.depth);
    }

    pub fn ensureMade(self: *WaterPipelines, owner: *const ForwardPipeline) *Made {
        const device = owner.device;
        if (self.made == null) {
            const lit_layout = litLayout(device);
            const nothing_layout = screen_pass.createLayout(device, "water_nothing", &.{});
            self.made = .{
                .layout = screen_pass.createLayout(device, "water", &.{ .uniform, .texture, .exact_texture, .sampler, .texture, .texture, .texture, .sampler, .texture_array }),
                .lit_layout = lit_layout,
                .lit = litGroup(owner, lit_layout),
                .nothing_layout = nothing_layout,
                .nothing = screen_pass.createGroup(device, "water_nothing", nothing_layout, &.{}),
                .sampler = screen_pass.createSampler(device, "water"),
                .calm = ripplesOf(device, 1),
                .no_chops = .create(device, 1, false),
                .behind_layout = screen_pass.createLayout(device, "water_behind", &.{ .texture, .depth }),
            };
        }
        return &self.made.?;
    }

    /// The place of the engine's own water for the scene's sun and the light around it.
    pub fn slotOf(self: *WaterPipelines, owner: *const ForwardPipeline, side: Side, hdr: bool) *pipeline_builder.Slot {
        return self.slotFor(wayOf(owner, side, hdr));
    }

    fn slotFor(self: *WaterPipelines, way: Way) *pipeline_builder.Slot {
        return &self.sides.getPtr(way.side)[@backingInt(way.detail)][@intFromBool(way.probes)][@intFromBool(way.hdr)][@intFromBool(way.soft_sun)];
    }

    fn wayOf(owner: *const ForwardPipeline, side: Side, hdr: bool) Way {
        const look: Look = .of(owner);
        return .{ .side = side, .hdr = hdr, .soft_sun = look.soft_sun, .probes = look.probes, .detail = look.detail };
    }

    /// The one that is there and least unlike `way`, or null: there is none yet.
    fn nearest(self: *WaterPipelines, way: Way) ?Way {
        for ([_]bool{ way.probes, !way.probes }) |probes| for ([_]WaterDetail{ way.detail, .full, .less, .least }) |detail| for ([_]bool{ way.soft_sun, !way.soft_sun }) |soft| {
            const other = Way{ .side = way.side, .hdr = way.hdr, .soft_sun = soft, .probes = probes, .detail = detail };
            if (self.slotFor(other).pipeline != null) return other;
        };
        return null;
    }

    /// Whether a frame has something to draw the engine's own water with, and waits for no
    /// compiler (`own`).
    pub fn has(self: *WaterPipelines, owner: *const ForwardPipeline, side: Side, hdr: bool) bool {
        return self.nearest(wayOf(owner, side, hdr)) != null;
    }

    /// Whether some form of it is being made. One that is ready is taken over.
    pub fn anyOrdered(self: *WaterPipelines, owner: *ForwardPipeline, side: Side, hdr: bool) enum { none, making, made } {
        var is_making = false;
        for (std.enums.values(WaterDetail)) |detail| for ([_]bool{ false, true }) |probes| for ([_]bool{ false, true }) |soft_sun| {
            const slot = self.slotFor(.{ .side = side, .hdr = hdr, .soft_sun = soft_sun, .probes = probes, .detail = detail });
            const order = slot.order orelse continue;
            if (!order.done) {
                is_making = true;
                continue;
            }
            owner.builder.require(slot);
            if (slot.pipeline != null) return .made;
        };
        return if (is_making) .making else .none;
    }

    /// The pipeline of the engine's own water. When the sun turns soft in play, light begins
    /// to bounce or the picture quality is another, the one from before draws until this one
    /// is there. No frame that a person watches waits, a scene's first neither.
    pub fn own(self: *WaterPipelines, owner: *ForwardPipeline, side: Side, hdr: bool) wgpu.WGPURenderPipeline {
        const way = wayOf(owner, side, hdr);
        const slot = self.slotFor(way);
        const recipe = pipeline_builder.Recipe{ .water = self.recipeOf(owner, side, hdr) };
        const other = self.nearest(way) orelse return owner.eitherOf(slot, null, true, recipe);
        const stands_in = self.slotFor(other);
        // One for a wide sun draws a hard one too, and goes on.
        const missed = other.detail != way.detail or other.probes != way.probes or way.soft_sun;
        const drawn = if (owner.watched) drawn: {
            if (slot.pipeline == null and missed) _ = owner.builder.without(slot, recipe, !owner.sparing);
            break :drawn slot.pipeline orelse stands_in.pipeline;
        } else owner.eitherOf(slot, stands_in, missed, recipe);
        if (drawn == stands_in.pipeline and other.detail != .full) self.reads_chops = true;
        return drawn;
    }

    /// Have one more of the small things there that water is drawn with, while flat water
    /// stands in: made together they are a halt of the frame that shows the first of it.
    /// False when there is nothing left.
    pub fn prepareOne(self: *WaterPipelines, owner: *const ForwardPipeline, hdr: bool) bool {
        const made = self.ensureMade(owner);
        if (made.behind[@intFromBool(!hdr)] == null) {
            _ = made.behindPipeline(owner.device, !hdr);
        } else if (!self.passes.hasWet(hdr)) {
            _ = self.passes.wetOne(owner, hdr);
        } else return false;
        return true;
    }

    /// Have the picture of the small waves at `time` there, for a frame whose detail has
    /// them from it.
    pub fn drawChops(self: *WaterPipelines, owner: *const ForwardPipeline, time: f32) void {
        const is_read = Look.of(owner).detail != .full;
        const asked = is_read or self.reads_chops;
        self.reads_chops = is_read;
        if (!asked) return;
        self.warmChops(owner.device);
        self.chops.?.draw(owner.device, owner.queue, time);
    }

    /// Have what draws it there, where a lower quality may come in play: no frame makes it then.
    pub fn warmChops(self: *WaterPipelines, device: wgpu.WGPUDevice) void {
        if (self.chops == null) self.chops = .create(device);
    }

    pub fn recipeOf(self: *WaterPipelines, owner: *const ForwardPipeline, side: Side, hdr: bool) Recipe {
        return .{ .device = owner.device, .suns = if (owner.hardSunOnly()) .hard else .both, .form = self.formOf(owner, wayOf(owner, side, hdr)) };
    }

    pub fn formOf(self: *WaterPipelines, owner: *const ForwardPipeline, way: Way) Form {
        return .{
            .layouts = self.ensureMade(owner).layouts(owner.scene_bind_group_layout),
            .format = if (way.hdr) post_pipeline.hdr_format else owner.surface_format,
            .way = way,
        };
    }

    /// Take the frame so far as what is seen through water: `picture` and the
    /// scene's depth, submitted. `encoded`: it is drawn as the screen shows it.
    pub fn takeBehind(self: *WaterPipelines, owner: *const ForwardPipeline, picture: wgpu.WGPUTextureView, width: u32, height: u32, encoded: bool) void {
        const device = owner.device;
        const depth = owner.depth_view;
        const made = self.ensureMade(owner);
        self.idle = 0;
        const light = screen_pass.Surface.ensure(&made.light, device, width, height, light_format, "water_behind");
        const far = screen_pass.Surface.ensure(&made.depth, device, width, height, depth_format, "water_behind_depth");
        const pipeline = made.behindPipeline(device, encoded);
        const group = screen_pass.createGroup(device, "water_behind", made.behind_layout, &.{ .{ .view = picture }, .{ .view = depth } });
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = screen_pass.label("water_behind") });
        screen_pass.draw(encoder, "water_behind", pipeline, group, &.{ light.view, far.view });
        submit.submitEncoder(owner.queue, encoder, "water_behind");
    }

    /// `surface` with this frame's `numbers`, over the picture `takeBehind` took. The
    /// caller releases it.
    pub fn groupOf(self: *WaterPipelines, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, surface: *Surface, numbers: *const Numbers, pictures: Pictures) wgpu.WGPUBindGroup {
        const made = &self.made.?;
        if (surface.numbers == null) surface.numbers = screen_pass.createUniforms(device, "water", @sizeOf(Numbers));
        wgpu.wgpuQueueWriteBuffer(queue, surface.numbers, 0, numbers, @sizeOf(Numbers));
        return screen_pass.createGroup(device, "water", made.layout, &.{
            .{ .uniform = .{ .buffer = surface.numbers, .size = @sizeOf(Numbers) } },
            .{ .view = made.light.?.view },
            .{ .view = made.depth.?.view },
            .{ .sampler = made.sampler },
            .{ .view = if (surface.ripples) |waded| waded.view else made.calm.view },
            .{ .view = pictures.first },
            .{ .view = pictures.second },
            .{ .sampler = pictures.sampler },
            .{ .view = if (self.chops) |*chops| chops.squares.view else made.no_chops.view },
        });
    }

    /// Draw one water over `region` of `picture`, and its depth over the scene's.
    pub fn draw(self: *const WaterPipelines, owner: *const ForwardPipeline, picture: wgpu.WGPUTextureView, pipeline: wgpu.WGPURenderPipeline, group: wgpu.WGPUBindGroup, region: Region) void {
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(owner.device, &.{ .label = label("water") });
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = picture,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
        };
        const depth = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = owner.depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Load,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{ .label = label("water"), .colorAttachmentCount = 1, .colorAttachments = &attachment, .depthStencilAttachment = &depth });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetScissorRect(pass, region.x, region.y, region.width, region.height);
        self.bind(owner, pass, group);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
        submit.submitEncoder(owner.queue, encoder, "water");
    }

    /// The groups of a pass over `Made.layouts`.
    pub fn bind(self: *const WaterPipelines, owner: *const ForwardPipeline, pass: wgpu.WGPURenderPassEncoder, group: wgpu.WGPUBindGroup) void {
        const made = &self.made.?;
        for ([4]wgpu.WGPUBindGroup{ owner.scene_bind_group, made.lit, made.nothing, group }, 0..) |one, index| wgpu.wgpuRenderPassEncoderSetBindGroup(pass, @intCast(index), one, 0, null);
    }
};

/// Of a material's group: the sampler, a ramp and a face's shadows, by the numbers
/// they have in `pbr.wgsl`.
const lit_bindings = [3]u32{ 1, 5, 6 };

fn litLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var entries: [lit_bindings.len]wgpu.WGPUBindGroupLayoutEntry = undefined;
    for (&entries, lit_bindings, 0..) |*entry, binding, index| {
        entry.* = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        entry.binding = binding;
        entry.visibility = wgpu.WGPUShaderStage_Fragment;
        if (index == 0) {
            entry.sampler = .{ .type = wgpu.WGPUSamplerBindingType_Filtering };
        } else entry.texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
    }
    return pipeline_share.bindGroupLayout(device, &.{ .label = label("water_lit"), .entryCount = entries.len, .entries = &entries });
}

fn litGroup(owner: *const ForwardPipeline, layout: wgpu.WGPUBindGroupLayout) wgpu.WGPUBindGroup {
    var entries: [lit_bindings.len]wgpu.WGPUBindGroupEntry = undefined;
    for (&entries, lit_bindings, 0..) |*entry, binding, index| {
        entry.* = .{ .binding = binding };
        if (index == 0) entry.sampler = owner.material_sampler else entry.textureView = owner.white_texture.view;
    }
    return wgpu.wgpuDeviceCreateBindGroup(owner.device, &.{ .label = label("water_lit"), .layout = layout, .entryCount = entries.len, .entries = &entries });
}

/// From over it, or from in it.
pub const Side = enum { over, under };

/// One way of drawing such water.
pub const Way = struct {
    side: Side,
    /// A picture of light, or one as it is shown.
    hdr: bool,
    soft_sun: bool,
    /// The light from around is what bounces (`ForwardPipeline.probes`).
    probes: bool,
    detail: WaterDetail,
};

/// What a pipeline of such water is made from besides its module.
pub const Form = struct {
    layouts: [4]wgpu.WGPUBindGroupLayout,
    format: wgpu.WGPUTextureFormat,
    way: Way,

    /// The switches of `pbr.wgsl`. The water is before the picture of the light that
    /// bounces, and has what is in the air there, as anything blended.
    fn constants(self: *const Form) [7]wgpu.WGPUConstantEntry {
        // The picture from below asks for the sun its own way, wide or not (`water_sun_at`).
        const soft = self.way.soft_sun and self.way.side == .over;
        const detail = wgpu.WGPUConstantEntry{ .nextInChain = null, .key = label("WATER_DETAIL"), .value = @floatFromInt(@backingInt(self.way.detail)) };
        return forward.litConstants(false, false) ++ forward.probeConstants(self.way.probes, true) ++ forward.sunConstants(soft) ++ [1]wgpu.WGPUConstantEntry{detail};
    }

    pub fn make(self: *const Form, device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule) wgpu.WGPURenderPipeline {
        return switch (self.way.side) {
            .over => self.makeSurface(device, module),
            .under => water_below.createPipeline(device, module, &self.layouts, self.format, self.way.hdr, &self.constants()),
        };
    }

    /// The surface, which writes how far off it is.
    fn makeSurface(self: *const Form, device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule) wgpu.WGPURenderPipeline {
        const layout = pipeline_share.pipelineLayout(device, &.{ .label = label("water"), .bindGroupLayoutCount = self.layouts.len, .bindGroupLayouts = &self.layouts });
        defer pipeline_share.releasePipelineLayout(layout);
        const switches = self.constants();
        const target = wgpu.WGPUColorTargetState{ .format = self.format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
        const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
        return pipeline_share.renderPipeline(device, &.{
            .label = label("water"),
            .layout = layout,
            .vertex = .{ .module = module, .entryPoint = label("vs_water") },
            .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
            .depthStencil = &.{
                .format = wgpu.WGPUTextureFormat_Depth32Float,
                .depthWriteEnabled = @intFromBool(true),
                // Its own march stops at what stands before it, and a file that paints the
                // dry land leaves its depth what it was.
                .depthCompare = wgpu.WGPUCompareFunction_LessEqual,
                .stencilFront = keep,
                .stencilBack = keep,
                .stencilReadMask = 0xFF,
                .stencilWriteMask = 0xFF,
            },
            .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
            .fragment = &.{ .module = module, .entryPoint = label(if (self.way.hdr) "fs_water_hdr" else "fs_water"), .constantCount = switches.len, .constants = &switches, .targetCount = 1, .targets = &target },
        });
    }
};

/// All that one pipeline of the engine's own water is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    device: wgpu.WGPUDevice,
    suns: sun_asks.Suns,
    form: Form,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const module = forward.createLitShader(self.device, "water_shader", module_src, self.suns);
        defer pipeline_share.releaseShaderModule(module);
        return self.form.make(self.device, module);
    }
};

test "water look: a current that turns moves nothing at once, and one that never does is the clock's alone" {
    var drift: Drift = .{};
    try std.testing.expectEqual([2]f32{ 6, -3 }, drift.at(.{ 2, -1 }, 3));
    try std.testing.expectEqual([2]f32{ 8, -4 }, drift.at(.{ 2, -1 }, 4));
    const turned = drift.at(.{ -1, 0 }, 4);
    try std.testing.expectApproxEqAbs(@as(f32, 8), turned[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -4), turned[1], 1e-5);
    const after = drift.at(.{ -1, 0 }, 6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), after[0], 1e-5);
}

test "water look: two rectangles meet where they share a pixel" {
    const one = Region{ .x = 10, .y = 10, .width = 10, .height = 10 };
    try std.testing.expect(one.meets(.{ .x = 19, .y = 19, .width = 5, .height = 5 }));
    try std.testing.expect(!one.meets(.{ .x = 20, .y = 10, .width = 5, .height = 5 }));
    try std.testing.expect(!one.meets(.{ .x = 0, .y = 0, .width = 10, .height = 30 }));
}

test "water, below: the surface the camera is measured against is the one that is drawn" {
    const water_component = @import("../components/water.zig");
    const water = water_component.Water{ .size = .{ 10, 20, 0, 0 }, .wave_height = 0.6, .wave_length = 4 };
    // A quarter turn about Y, twice as long, one and a half times as high, moved.
    const matrix = math.Mat{ .{ 0, 0, -2, 0 }, .{ 0, 1.5, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 3, 4, 5, 1 } };
    const plane = Plane.of(matrix, &water, 0).?;
    const waves = water_component.waves(.steady, &water);
    const time: f32 = 7.3;
    const below = Place.of(&plane, &waves, time);
    for ([_][2]f32{ .{ 0, 0 }, .{ 1.3, -2.1 }, .{ -4, 6 } }) |place| {
        // As the grid has it: in its own frame, then through its matrix.
        const sample = water_component.surfaceAt(.steady, &waves, place[0], place[1], time);
        const point = math.mul(math.vec4(place[0], sample.height, place[1], 1), matrix);
        var high: f32 = 0;
        const x = below.along[0] * point[0] + below.along[1] * point[1] + below.along[2] * point[2] + below.along[3];
        const z = below.across[0] * point[0] + below.across[1] * point[1] + below.across[2] * point[2] + below.across[3];
        for (below.waves) |wave| high += wave[2] * @sin(wave[0] * x + wave[1] * z - wave[3]);
        const over_rest = below.over[0] * point[0] + below.over[1] * point[1] + below.over[2] * point[2] + below.over[3];
        try std.testing.expectApproxEqAbs(over_rest, high, 1e-3);
        // As steep as it says at the most.
        const beside = water_component.surfaceAt(.steady, &waves, place[0] + 0.001, place[1], time);
        try std.testing.expect(@abs(beside.height - sample.height) * plane.scale[1] <= 0.001 * plane.scale[0] * below.steepest + 1e-5);
    }
}

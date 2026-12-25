//! **The light that has bounced as a picture of its own** (docs/RENDERING.md → "Bounced light"),
//! smaller than the scene's (`Room.of`). To ask the light probes costs more than all else a pixel
//! does, so they are asked once for every texel, before the scene is drawn, and the lit shaders take
//! the light from the picture (`shaders/pbr.wgsl`, `probe_light_here`).
//! In the same submit as the scene, right before its main pass:
//!
//! 1. **The depth** of all that is solid (`light_depth.zig`), drawn once more without a surface.
//! 2. **The light** (`cs_probe_picture`): what the probes have for what each texel shows, and
//!    where and which way its surface is; and how much of it what is close by keeps away, which that
//!    depth says (`shaders/light_contact.wgsl`), for the probes stand a step apart.
//! 3. **Evenly along that surface** (`cs_probe_gather`, `cs_probe_show`), less that shade, and into
//!    the probes' texture, whose slot is the only one lit shaders have.
//! 4. **The light in the air before it** (`cs_probe_air`), in cells across the picture and away from
//!    the camera, for what isn't in that depth: glass and the like (`probe_in_air`). Only for a
//!    picture that shows something of the kind.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const forward = @import("forward_pipeline.zig");
const light_depth = @import("light_depth.zig");
const math = @import("../math/vec.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_contact = @import("shadow_contact.zig");
const together = @import("together.zig");
const trace_pass = @import("trace_pass.zig");

const EnvUniforms = env_uniforms.EnvUniforms;
const label = trace_pass.text;

/// The texels' format, which the probes' texture has as well.
pub const format = wgpu.WGPUTextureFormat_RGBA16Float;
/// What a texel tells the ones around it, two halves in each number (`ProbeTexel`).
const packed_format = wgpu.WGPUTextureFormat_RGBA32Uint;
/// What the probes say: that, the light in a narrow cone, and what another normal gets.
const part_formats = [_]wgpu.WGPUTextureFormat{ packed_format, format, format };
const part_count = part_formats.len;

const source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++
    @embedFile("../shaders/contact_view.wgsl") ++ @embedFile("../shaders/light_contact.wgsl") ++ @embedFile("../shaders/light_picture.wgsl");

/// The passes after the depth. `airs` runs first, and only for what has the light in the air.
const Step = enum { asks, gathers, shows, airs };
const step_count = std.enums.values(Step).len;

/// How many pixels of a picture one texel of its light is wide and high at least.
const finest_step = 2;

/// Cells of the light in the air (`PROBE_AIR_CELLS`), four texels each, as they lie in a texture.
const air_steps = 32;
const air_sides = [2]u32{ 64 * 8, 36 * 4 * 4 };
/// How many metres away the nearest are.
const air_begins = 0.25;

/// Where the picture of the light is, below row `top` of the probes' texture.
pub const Room = struct {
    top: u32,
    width: u32,
    height: u32,
    step: u32,

    /// For a picture `width` x `height`: `coarse` pixels to a side of a texel at 1920 x 1080 and in
    /// all that is larger, and fewer in a smaller one, where a pixel shows more. It has to fit into a
    /// texture `longest` high and wide: of the largest ones a texel may be of more.
    pub fn of(top: u32, width: u32, height: u32, coarse: u32, longest: u32) Room {
        const as_large = @sqrt(@as(f32, @floatFromInt(width)) * @as(f32, @floatFromInt(height)) / (1920 * 1080));
        const wanted: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(coarse)) * @min(as_large, 1)));
        var room = Room{ .top = top, .width = width, .height = height, .step = @max(wanted, finest_step) };
        while (room.sides()[0] > longest or top + room.sides()[1] > longest) room.step += 1;
        return room;
    }

    /// What it takes with the light in the air, which is below it.
    pub fn sides(self: Room) [2]u32 {
        const own = self.parts();
        return .{ @max(own[0], air_sides[0]), own[1] + air_sides[1] };
    }

    /// What its parts take together, two by two.
    fn parts(self: Room) [2]u32 {
        const own = self.texels();
        return .{ own[0] * 2, own[1] * 2 };
    }

    /// How large the picture is.
    pub fn texels(self: Room) [2]u32 {
        return .{ std.math.divCeil(u32, self.width, self.step) catch unreachable, std.math.divCeil(u32, self.height, self.step) catch unreachable };
    }

    /// Where the light in the air is for the shaders (`EnvUniforms.probe_air`), as far away as
    /// `farthest` metres; or with `between`, where all rays go one way, from and to there.
    pub fn airTold(self: Room, farthest: f32, between: ?[2]f32) [4]f32 {
        const row: f32 = @floatFromInt(self.airTop());
        const steps: f32 = air_steps - 1;
        if (between) |ends| return .{ row, ends[0], (ends[1] - ends[0]) / steps, 1 };
        return .{ row, air_begins, @log2(farthest / air_begins) / steps, 0 };
    }

    fn airTop(self: Room) u32 {
        return self.top + self.parts()[1];
    }

    /// The same for the shaders (`EnvUniforms.probe_picture`).
    pub fn told(self: Room) [4]f32 {
        return .{ @floatFromInt(self.top), @floatFromInt(self.width), @floatFromInt(self.height), @floatFromInt(self.step) };
    }
};

/// What a frame's picture is made from.
pub const Now = struct {
    view: shadow_contact.ContactPass.View,
    view_proj: math.Mat,
    /// The main pass's.
    draws: []const forward.DrawCommand,
    /// The probes' texture, with room for the picture.
    probes: Texture,
    /// Something is drawn that isn't in the picture, and has the light in the air.
    air: bool,
    /// How far around it a surface is closed in by what is near, in metres.
    reach: f32,
    room: Room,
    /// A reflection probe's faces have textures of their own, or the camera's would change their
    /// size with each of them.
    captured: bool,
};

pub const Texture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
};

/// What a picture is made in; null while the frames have no use for it.
pub const Held = struct {
    room: ?Room = null,
    depth: ?Texture = null,
    /// What the probes say, and the light of the places around each texel.
    parts: ?[part_count]Texture = null,
    gathered: ?Texture = null,
    air: ?Texture = null,

    fn letGo(self: *Held) void {
        if (self.depth) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.parts) |parts| for (parts) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.gathered) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.air) |held| trace_pass.dropTexture(held.texture, held.view);
        self.* = .{};
    }
};

pub const LightPicture = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The camera and the picture (`ContactFrame`).
    camera: wgpu.WGPUBuffer,
    drawer: light_depth.LightDepth,
    /// Group 0 of the pass that asks the probes, and of those after it, and group 1 of each.
    probes_layout: wgpu.WGPUBindGroupLayout,
    told_layout: wgpu.WGPUBindGroupLayout,
    asks_layout: wgpu.WGPUBindGroupLayout,
    gathers_layout: wgpu.WGPUBindGroupLayout,
    shows_layout: wgpu.WGPUBindGroupLayout,
    airs_layout: wgpu.WGPUBindGroupLayout,
    /// Null until `ensure`.
    pipelines: std.EnumArray(Step, ?wgpu.WGPUComputePipeline) = .initFill(null),
    /// The camera's, and that of a reflection probe's faces (`Now.captured`).
    held: [2]Held = @splat(.{}),
    now: ?Now = null,

    pub fn init(pipeline: *const forward.ForwardPipeline) LightPicture {
        const device = pipeline.device;
        const flat = wgpu.WGPUTextureViewDimension_2D;
        const probes_layout = trace_pass.bindGroupLayout(device, "light_picture_probes", &.{
            compute.uniformBufferEntry(8),
            trace_pass.textureEntry(11, flat, wgpu.WGPUTextureSampleType_Float),
            trace_pass.samplerEntry(12),
        });
        const told_layout = trace_pass.bindGroupLayout(device, "light_picture_told", &.{compute.uniformBufferEntry(8)});
        var asks: [2 + part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        asks[0..2].* = .{
            trace_pass.textureEntry(0, flat, wgpu.WGPUTextureSampleType_Depth),
            compute.uniformBufferEntry(1),
        };
        const camera = compute.uniformBufferEntry(1);
        var reads: [part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        for (asks[2..], &reads, part_formats, 0..) |*made, *read, own, part| {
            made.* = trace_pass.storageTextureEntry(@intCast(4 + part), flat, own);
            read.* = trace_pass.textureEntry(@intCast(8 + part), flat, if (own == packed_format) wgpu.WGPUTextureSampleType_Uint else wgpu.WGPUTextureSampleType_UnfilterableFloat);
        }
        const asks_layout = trace_pass.bindGroupLayout(device, "light_picture_asks", &asks);
        const gathers_layout = trace_pass.bindGroupLayout(device, "light_picture_gathers", &.{ camera, reads[0], trace_pass.storageTextureEntry(13, flat, packed_format) });
        const shows_layout = trace_pass.bindGroupLayout(device, "light_picture_shows", &([_]wgpu.WGPUBindGroupLayoutEntry{camera} ++ reads ++ [_]wgpu.WGPUBindGroupLayoutEntry{
            trace_pass.textureEntry(12, flat, wgpu.WGPUTextureSampleType_Uint),
            trace_pass.storageTextureEntry(14, flat, format),
        }));
        return .{
            .device = device,
            .queue = pipeline.queue,
            .camera = compute.createUniformBuffer(device, "light_picture", std.mem.asBytes(&std.mem.zeroes(shadow_contact.Frame))),
            .drawer = .init(pipeline),
            .probes_layout = probes_layout,
            .told_layout = told_layout,
            .asks_layout = asks_layout,
            .gathers_layout = gathers_layout,
            .shows_layout = shows_layout,
            .airs_layout = trace_pass.bindGroupLayout(device, "light_picture_airs", &.{ asks[0], camera, trace_pass.storageTextureEntry(15, flat, format) }),
        };
    }

    pub fn deinit(self: *LightPicture) void {
        self.letGo();
        trace_pass.dropBuffer(self.camera);
        self.drawer.deinit();
        for (self.pipelines.values) |held| if (held) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        for ([_]wgpu.WGPUBindGroupLayout{ self.probes_layout, self.told_layout, self.asks_layout, self.gathers_layout, self.shows_layout, self.airs_layout }) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// How many pipelines it is made through, its depth's among them.
    pub const pipeline_count = step_count + light_depth.LightDepth.pipeline_count;

    /// Whether the one at `place` is there, or none is asked for: a picture without the light
    /// in the air (`air`) does without what makes that.
    pub fn hasPipeline(self: *const LightPicture, air: bool, place: usize) bool {
        if (place >= step_count) return self.drawer.pipelines[place - step_count] != null;
        const step: Step = @fromBackingInt(@intCast(place));
        return self.pipelines.get(step) != null or (step == .airs and !air);
    }

    /// Make the one at `place`, on whatever thread.
    pub fn makePipeline(self: *LightPicture, scene: *const forward.ForwardPipeline, place: usize) void {
        if (place >= step_count) return self.drawer.make(scene, place - step_count);
        const step: Step = @fromBackingInt(@intCast(place));
        const lit = trace_pass.Constant{ .name = "PROBE_LIT", .value = 1 };
        self.pipelines.set(step, switch (step) {
            .asks => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_picture", &.{ self.probes_layout, self.asks_layout }, &.{ lit, .{ .name = "PROBE_PICTURE", .value = 1 } }),
            .gathers => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_gather", &.{ self.told_layout, self.gathers_layout }, &.{}),
            .shows => trace_pass.pipeline(self.device, "light_picture", source, "cs_probe_show", &.{ self.told_layout, self.shows_layout }, &.{}),
            .airs => trace_pass.pipeline(self.device, "light_air", source, "cs_probe_air", &.{ self.probes_layout, self.airs_layout }, &.{lit}),
        });
    }

    /// Have those there that a picture needs, where nobody had them made before
    /// (`bounced_light.warmUp`).
    pub fn ensurePipelines(self: *LightPicture, scene: *const forward.ForwardPipeline, air: bool) void {
        const Work = struct {
            picture: *LightPicture,
            scene: *const forward.ForwardPipeline,
            air: bool,

            pub fn has(work: @This(), place: usize) bool {
                return work.picture.hasPipeline(work.air, place);
            }

            pub fn make(work: @This(), place: usize) void {
                work.picture.makePipeline(work.scene, place);
            }
        };
        together.ensure(pipeline_count, Work{ .picture = self, .scene = scene, .air = air });
    }

    /// Give the pictures' memory back: the frame has no use for them.
    pub fn letGo(self: *LightPicture) void {
        for (&self.held) |*held| held.letGo();
    }

    fn createTexture(self: *const LightPicture, name: []const u8, sides: [2]u32, of: wgpu.WGPUTextureFormat, usage: wgpu.WGPUTextureUsage) !Texture {
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = label(name),
            .usage = usage | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
            .format = of,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.OutOfMemory;
        errdefer trace_pass.dropTexture(texture, null);
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory };
    }

    /// Room for a frame's picture, which `record` then makes. Nothing may fail after it.
    pub fn prepare(self: *LightPicture, scene: *const forward.ForwardPipeline, now: Now) !void {
        self.now = null;
        self.ensurePipelines(scene, now.air);
        const room = now.room;
        const held = &self.held[@intFromBool(now.captured)];
        if (!std.meta.eql(held.room, room)) {
            held.letGo();
            errdefer held.letGo();
            held.depth = try self.createTexture("light_depth", .{ room.width, room.height }, wgpu.WGPUTextureFormat_Depth32Float, wgpu.WGPUTextureUsage_RenderAttachment);
            var parts: [part_count]Texture = undefined;
            var made: usize = 0;
            errdefer for (parts[0..made]) |part| trace_pass.dropTexture(part.texture, part.view);
            while (made < part_count) : (made += 1) parts[made] = try self.createTexture("light_picture", room.texels(), part_formats[made], wgpu.WGPUTextureUsage_StorageBinding);
            held.gathered = try self.createTexture("light_picture", room.texels(), packed_format, wgpu.WGPUTextureUsage_StorageBinding);
            held.parts = parts;
            held.room = room;
        }
        if (now.air and held.air == null) held.air = try self.createTexture("light_air", air_sides, format, wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopySrc);
        self.drawer.prepare(now.view_proj);
        var frame = shadow_contact.Frame.of(&now.view, room.width, room.height);
        frame.depths[2] = @floatFromInt(room.step);
        frame.depths[3] = now.reach;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.camera, 0, &frame, @sizeOf(shadow_contact.Frame));
        self.now = now;
    }

    /// `ForwardPipeline.light_step`.
    pub fn record(context: *anyopaque, encoder: wgpu.WGPUCommandEncoder, pipeline: *const forward.ForwardPipeline) void {
        const self: *LightPicture = @ptrCast(@alignCast(context));
        const now = self.now orelse return;
        self.now = null;
        const held = &self.held[@intFromBool(now.captured)];
        self.drawer.record(encoder, held.depth.?.view, pipeline, now.draws);

        const probes = trace_pass.bindGroup(self.device, "light_picture_probes", self.probes_layout, &.{
            trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(EnvUniforms)),
            trace_pass.viewEntry(11, now.probes.view),
            trace_pass.samplerBinding(12, pipeline.env_sampler),
        });
        defer wgpu.wgpuBindGroupRelease(probes);
        const where = trace_pass.bindGroup(self.device, "light_picture_told", self.told_layout, &.{trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(EnvUniforms))});
        defer wgpu.wgpuBindGroupRelease(where);
        const camera = trace_pass.bufferEntry(1, self.camera, 0, @sizeOf(shadow_contact.Frame));
        var asked: [2 + part_count]wgpu.WGPUBindGroupEntry = undefined;
        asked[0..2].* = .{ trace_pass.viewEntry(0, held.depth.?.view), camera };
        var reads: [part_count]wgpu.WGPUBindGroupEntry = undefined;
        for (held.parts.?, asked[2..], &reads, 0..) |own, *made, *read, part| {
            made.* = trace_pass.viewEntry(@intCast(4 + part), own.view);
            read.* = trace_pass.viewEntry(@intCast(8 + part), own.view);
        }
        const gathered = held.gathered.?.view;
        const asks = trace_pass.bindGroup(self.device, "light_picture_asks", self.asks_layout, &asked);
        defer wgpu.wgpuBindGroupRelease(asks);
        const gathers = trace_pass.bindGroup(self.device, "light_picture_gathers", self.gathers_layout, &.{ camera, reads[0], trace_pass.viewEntry(13, gathered) });
        defer wgpu.wgpuBindGroupRelease(gathers);
        const shows = trace_pass.bindGroup(self.device, "light_picture_shows", self.shows_layout, &([_]wgpu.WGPUBindGroupEntry{camera} ++ reads ++ [_]wgpu.WGPUBindGroupEntry{ trace_pass.viewEntry(12, gathered), trace_pass.viewEntry(14, now.probes.view) }));
        defer wgpu.wgpuBindGroupRelease(shows);

        const sides = now.room.texels();
        if (now.air) self.recordAir(encoder, probes, now, held);
        run(encoder, "light_asks", self.pipelines.get(.asks).?, .{ probes, asks }, sides);
        run(encoder, "light_gathers", self.pipelines.get(.gathers).?, .{ where, gathers }, sides);
        run(encoder, "light_shows", self.pipelines.get(.shows).?, .{ where, shows }, sides);
    }

    /// The light in the air, and below the picture with it.
    fn recordAir(self: *LightPicture, encoder: wgpu.WGPUCommandEncoder, probes: wgpu.WGPUBindGroup, now: Now, held: *const Held) void {
        const air = held.air.?;
        const airs = trace_pass.bindGroup(self.device, "light_picture_airs", self.airs_layout, &.{
            trace_pass.viewEntry(0, held.depth.?.view),
            trace_pass.bufferEntry(1, self.camera, 0, @sizeOf(shadow_contact.Frame)),
            trace_pass.viewEntry(15, air.view),
        });
        defer wgpu.wgpuBindGroupRelease(airs);
        run(encoder, "light_air", self.pipelines.get(.airs).?, .{ probes, airs }, .{ air_sides[0], air_sides[1] / 4 });
        wgpu.wgpuCommandEncoderCopyTextureToTexture(
            encoder,
            &.{ .texture = air.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .texture = now.probes.texture, .mipLevel = 0, .origin = .{ .x = 0, .y = now.room.airTop(), .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
            &.{ .width = air_sides[0], .height = air_sides[1], .depthOrArrayLayers = 1 },
        );
    }

    /// One of the passes, for every texel.
    fn run(encoder: wgpu.WGPUCommandEncoder, name: []const u8, pipeline: wgpu.WGPUComputePipeline, groups: [2]wgpu.WGPUBindGroup, sides: [2]u32) void {
        const pass = trace_pass.begin(encoder, name);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
        for (groups, 0..) |group, index| wgpu.wgpuComputePassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (sides[0] + 7) / 8, (sides[1] + 7) / 8, 1);
        trace_pass.end(pass);
    }
};

test {
    _ = @import("light_picture_tests.zig");
    _ = @import("light_contact_render_tests.zig");
}

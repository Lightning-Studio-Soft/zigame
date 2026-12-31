//! **Water of a project's own** (docs/RENDERING.md → "Water of your own"): the
//! file `Water.shader` names, compiled with the engine's part around it. The file
//! has `fn water`, `fn water_height` or both, and the engine's own where it has
//! none. One that does not compile says so once, with its line, and the engine's
//! water is drawn in its place. While it compiles, a window goes on without that
//! water (`picture_shader.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const shader_check = @import("../project/shader_check.zig");
const components = @import("../components/mod.zig");
const custom_module = @import("custom_module.zig");
const picture_shader = @import("picture_shader.zig");
const sun_asks = @import("sun_asks.zig");
const water_pipeline = @import("water_pipeline.zig");
const World = @import("../ecs/world.zig").World;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const WaterDetail = @import("../project/rendering_settings.zig").WaterDetail;

const own_height = @embedFile("../shaders/water_own_height.wgsl");

/// The engine's part around `file`, which fills in what that leaves out, for such `suns`.
pub fn engineOf(file: []const u8, suns: sun_asks.Suns) custom_module.Engine {
    const has = shader_check.waterParts(file);
    return .{
        .before = switch (suns) {
            .both => water_pipeline.base_src ++ picture_shader.declaration,
            .hard => water_pipeline.base_hard_src ++ picture_shader.declaration,
        },
        .after = if (has.look)
            (if (has.height) own_height else water_pipeline.waves_src)
        else
            (if (has.height) own_height ++ water_pipeline.look_src else water_pipeline.waves_src ++ water_pipeline.look_src),
        .entry = "water",
        .second_entry = "water_height",
    };
}

/// One of `picture_shader.zig`: for a picture of light or one as it is shown, under a
/// hard sun or a wide one, with light that bounces or without, at each picture quality.
const Kind = struct {
    pub const what = "the water's shader";
    pub const label = "water_own";
    pub const slots = 8 * std.enums.values(WaterDetail).len;
    pub const check = shader_check.checkWater;

    pub const Recipe = struct {
        module: wgpu.WGPUShaderModule,
        form: water_pipeline.Form,

        pub fn groups(self: *const Recipe) []const wgpu.WGPUBindGroupLayout {
            return &self.form.layouts;
        }

        pub fn make(self: *const Recipe, device: wgpu.WGPUDevice) wgpu.WGPURenderPipeline {
            return self.form.make(device, self.module);
        }
    };

    /// `slots` of them.
    const Way = packed struct(u5) {
        hdr: bool,
        soft_sun: bool,
        probes: bool,
        detail: WaterDetail,

        /// How the picture at hand is drawn, or with `hdr` the scene's other kind.
        fn of(renderer: *const WorldRenderer, hdr: bool) Way {
            const look: water_pipeline.Look = .of(&renderer.pipeline);
            return .{ .hdr = hdr, .soft_sun = look.soft_sun, .probes = look.probes, .detail = look.detail };
        }

        fn slot(self: Way) usize {
            return @as(u5, @bitCast(self));
        }
    };

    /// The ones for a hard sun hold none of a soft one's rays where the driver compiles
    /// slowly, but for a file that names one of them.
    pub fn engineOf(renderer: *const WorldRenderer, file: []const u8, slot: usize) custom_module.Engine {
        const way: Way = @bitCast(@as(u5, @intCast(slot)));
        const is_hard = renderer.pipeline.sparing and !way.soft_sun and !sun_asks.namesTheRays(file);
        return water_shader.engineOf(file, if (is_hard) .hard else .both);
    }

    pub fn recipeOf(renderer: *WorldRenderer, module: wgpu.WGPUShaderModule, slot: usize) Recipe {
        const way: Way = @bitCast(@as(u5, @intCast(slot)));
        return .{ .module = module, .form = renderer.pipeline.water.formOf(&renderer.pipeline, .{ .side = .over, .hdr = way.hdr, .soft_sun = way.soft_sun, .probes = way.probes, .detail = way.detail }) };
    }
};
const water_shader = @This();

/// Owned by one renderer. Allocates nothing until a `Water` names a file.
pub const Files = struct {
    files: picture_shader.Files(Kind) = .{},
    /// How long a scene's first frame waits for the file of a water in it, counted as
    /// `whole_picture_ms`, where the driver is quick: it has what it kept by then. Flat water
    /// stands in for one that takes longer.
    first_frame_ms: u32 = 1000,
    whole_picture_ms: u32 = picture_shader.whole_picture_ms,

    pub fn deinit(self: *Files, allocator: std.mem.Allocator) void {
        self.files.deinit(allocator);
        self.* = .{};
    }

    /// The file `key` changed on disk: it is read again when it is next drawn.
    pub fn invalidate(self: *Files, allocator: std.mem.Allocator, key: []const u8) void {
        self.files.invalidate(allocator, key);
    }

    /// Before a scene's first frame: have the files of all the waters in `world` made, each
    /// on a thread, for the `kinds` of picture (`[hdr]`) that are drawn first, and with
    /// `wait` go on when they are there, or after `first_frame_ms`. A run that is measured
    /// has them in its first picture.
    pub fn warm(self: *Files, renderer: *WorldRenderer, world: *const World, kinds: [2]bool, wait: bool) void {
        const patience = if (!wait) 0 else if (renderer.measured) self.whole_picture_ms else self.first_frame_ms;
        for (world.entitiesWith(components.Water)) |entity| {
            const water = world.getComponent(entity, components.Water).?;
            if (water.shader_len == 0) continue;
            for (kinds, [_]bool{ false, true }) |asked, hdr| {
                if (asked) _ = self.files.pipelineOf(renderer, water.getShader(), Kind.Way.of(renderer, hdr).slot(), patience);
            }
        }
    }

    /// Have the file that `water` names begun, if it names one.
    pub fn ask(self: *Files, renderer: *WorldRenderer, water: *const components.Water, hdr: bool) void {
        if (water.shader_len > 0) _ = self.files.pipelineOf(renderer, water.getShader(), Kind.Way.of(renderer, hdr).slot(), 0);
    }

    /// Whether a picture of `world` that has to be whole would wait for one of its waters now.
    pub fn isMaking(self: *const Files, world: *const World) bool {
        for (world.entitiesWith(components.Water)) |entity| {
            const water = world.getComponent(entity, components.Water).?;
            if (water.shader_len == 0) continue;
            for (0..Kind.slots) |slot| if (self.files.isMaking(water.getShader(), slot, self.whole_picture_ms)) return true;
        }
        return false;
    }

    /// The pipeline of the file `water` names, or null: it names none, it is still being
    /// made, or the engine's own water is to be drawn for it (`gaveUp`). When the sun turns
    /// soft, light begins to bounce or the picture quality is another, one made for before
    /// draws until its own is there.
    pub fn pipelineFor(self: *Files, renderer: *WorldRenderer, water: *const components.Water, hdr: bool) wgpu.WGPURenderPipeline {
        const named = water.getShader();
        if (named.len == 0) return null;
        const way: Kind.Way = .of(renderer, hdr);
        if (self.files.pipelineOf(renderer, named, way.slot(), picture_shader.patienceOf(renderer, self.whole_picture_ms))) |own| return own;
        for ([_]WaterDetail{ way.detail, .full, .less, .least }) |detail| for ([_]Kind.Way{
            .{ .hdr = hdr, .soft_sun = way.soft_sun, .probes = way.probes, .detail = detail },
            .{ .hdr = hdr, .soft_sun = !way.soft_sun, .probes = way.probes, .detail = detail },
            .{ .hdr = hdr, .soft_sun = way.soft_sun, .probes = !way.probes, .detail = detail },
            .{ .hdr = hdr, .soft_sun = !way.soft_sun, .probes = !way.probes, .detail = detail },
        }) |other| if (self.files.madeOf(named, other.slot())) |made| {
            if (detail != .full) renderer.pipeline.water.reads_chops = true;
            return made;
        };
        return null;
    }

    /// Whether the file `water` names will not be drawn as long as it is what it is.
    pub fn gaveUp(self: *const Files, water: *const components.Water) bool {
        return self.files.gaveUp(water.getShader());
    }

    /// What it may read.
    pub fn picturesOf(renderer: *WorldRenderer, water: *const components.Water) water_pipeline.Pictures {
        return .{
            .first = picture_shader.pictureAt(renderer, water.shader_texture1[0..water.shader_texture1_len]),
            .second = picture_shader.pictureAt(renderer, water.shader_texture2[0..water.shader_texture2_len]),
            .sampler = renderer.pipeline.material_sampler,
        };
    }
};

test {
    _ = @import("water_shader_render_tests.zig");
}

//! The GPU half of the `Environment` (docs/RENDERING.md → "Environment"): the
//! three textures the sky pass and the image-based lighting sample, built on
//! the CPU by `assets/sky_build.zig` (the HDRI decode and `environment/ibl.zig`)
//! and **cached by what they were built from**.
//!
//! - `specular` — the prefiltered panorama, `ibl.level_count` mips of
//!   RGBA16Float (level 0 a mirror, the last roughness 1);
//! - `background` — an HDRI sky at up to `max_background_width`, what the sky
//!   pass shows behind the scene (a colour or gradient sky needs none: the
//!   shader computes it);
//! - `brdf_lut` — the split sum's second half, 32 × 32, the same for every sky
//!   and built once, the first time any scene has an `Environment`.
//!
//! **The cache key is the sky's description, not the component**
//! (`sky_build.Key`). A colour or gradient sky keys on its three colours
//! BEFORE `sky_intensity` (the shader scales), an HDRI on its path plus a
//! counter `invalidate` bumps when the file changes on disk. So dimming the
//! sky, turning the panorama, moving the fog or changing the shadow quality
//! rebuilds nothing; changing a sky colour rebuilds the zonal maps (a few
//! milliseconds, measured in the doc); a new HDRI rebuilds everything once.
//! `builds` counts rebuilds so a test can prove it.
//!
//! **An HDRI builds in the background where assets do** (docs/ASSETS.md →
//! "Loading in the background"): in the editor's preview and `zigame run`'s
//! window the read, the decode and the full convolution run on a worker
//! (`sky_build.Background`), the frame draws the sky's own gradient meanwhile —
//! or keeps the sky it had, when the file on screen is the one reloading — and
//! the maps are uploaded here, on the render thread, by the first `prepare`
//! after they land — never earlier, and the maps they replace live until the
//! next `prepare`, so the pipeline never names a freed view. Everywhere
//! else (tests, `zigame screenshot`, `bench`, replays, the web build, any
//! readback) the same build runs inline, so a synchronous frame is byte for
//! byte what it always was. A colour or gradient sky is always built inline:
//! it reads no file, and its zonal build is a few hundred samples.
//!
//! Everything here is derived from the world being rendered — nothing is a
//! project default kept in the renderer (docs/RENDERING.md → "Post-processing"): a
//! renderer that draws another session's world simply rebuilds for it.
const std = @import("std");
const wgpu = @import("wgpu");
const components = @import("../components/mod.zig");
const environment = @import("../environment/environment.zig");
const sky_model = @import("../environment/sky_model.zig");
const asset_path = @import("../assets/asset_path.zig");
const decode = @import("../assets/decode.zig");
const sky_build = @import("../assets/sky_build.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.render);

const ibl = environment.ibl;
const Environment = components.Environment;
const Key = sky_build.Key;

/// Widest the HDRI background is kept on the GPU. A 60° view at 1280 px wide
/// shows 1/6 of the panorama, so 2048 texels around is near one texel per
/// pixel; a bigger file is box-filtered down while it decodes.
pub const max_background_width: u32 = 2048;
/// Side of the BRDF lookup table.
pub const brdf_lut_size: u32 = 32;
/// Importance samples per texel of the BRDF table.
pub const brdf_lut_samples: u32 = 128;
/// The prefiltered chain's last mip level (`EnvUniforms.rotation.w`).
pub const max_lod: f32 = @floatFromInt(ibl.level_count - 1);
/// Replaced maps one `prepare` can leave for the next: the two it had handed
/// out (the prefiltered sky and the HDRI background).
const max_retired = 2;

/// One sampled texture this file owns.
pub const GpuTexture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,
    mip_levels: u32,

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    pub fn deinit(self: *GpuTexture) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }

    /// Give it up while a bind group names it: it goes with the last that does.
    fn letGo(self: *GpuTexture) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

/// The views to bind and the numbers to pack for one frame.
pub const Prepared = struct {
    specular: wgpu.WGPUTextureView,
    background: ?wgpu.WGPUTextureView,
    brdf_lut: wgpu.WGPUTextureView,
    sh: [9][3]f32,
    /// False when the HDRI could not be loaded (the gradient draws instead,
    /// and `zigame check` names the file) — or has not landed yet.
    hdri_ready: bool,
    /// `EnvironmentMaps.builds` when these maps were made. The pipeline
    /// rebinds on a new generation, not only on a new view pointer: a view
    /// released by a rebuild can come back at the SAME address, and a bind
    /// group still pointing at the destroyed texture is a wgpu panic.
    generation: u32,
    /// The full sky's `Sky.level` when the maps were made; null for any other.
    level: ?[3]f32 = null,
};

/// Where the sky's files are and how they load, for one `prepare`.
pub const Source = struct {
    /// The project the HDRI path is relative to (empty: none loads).
    root: []const u8,
    /// How the file is read: the asset cache's reader (a test's slow disk).
    reader: decode.Reader = .disk,
    /// Build a new HDRI on the worker and draw a fallback until it lands —
    /// the asset cache's `Loading.background`. False resolves everything
    /// before the frame: every synchronous host, and every readback.
    background: bool = false,
    /// Work the graphics card is still to get names the maps of an earlier frame
    /// (`path_job.zig`): what is replaced stays until nothing names it.
    named: bool = false,
    /// The full sky's moment (docs/RENDERING.md → "The full sky"): the maps are
    /// built from it, and from nothing of the component.
    moment: ?sky_model.Moment = null,
    /// The sun of `moment` is not where a day going by would have it: its maps
    /// are built before the frame, on `background` too.
    jumped: bool = false,
};

pub const EnvironmentMaps = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    specular: ?GpuTexture = null,
    background: ?GpuTexture = null,
    brdf_lut: ?GpuTexture = null,
    sh: [9][3]f32 = @splat(.{ 0, 0, 0 }),
    hdri_ready: bool = false,
    level: ?[3]f32 = null,
    /// What the maps on the GPU were built from.
    key: ?Key = null,
    hdri_revision: u32 = 0,
    /// The HDRI build on its way in the background, if any.
    building: sky_build.Background,
    /// A build `pump` took from the worker, uploaded by the next `prepare`.
    arrived: ?sky_build.Finished = null,
    /// Maps a rebuild replaced, freed by the next `prepare`: until the frame
    /// binds the new ones, the pipeline may still name these.
    retired: [max_retired]?GpuTexture = @splat(null),
    /// Whether `prepare` handed the current maps out (the pipeline may name
    /// them); maps made and replaced before that are freed at once.
    handed_out: bool = false,
    /// How many times the sky-dependent maps were rebuilt, ever.
    builds: u32 = 0,
    /// Milliseconds the last rebuild took on the CPU (printed by the cost test).
    last_build_ms: f64 = 0,

    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) EnvironmentMaps {
        return .{ .allocator = allocator, .device = device, .queue = queue, .building = .init(allocator) };
    }

    pub fn deinit(self: *EnvironmentMaps) void {
        self.building.deinit();
        if (self.arrived) |*finished| if (finished.built) |*built| built.deinit(self.allocator);
        self.arrived = null;
        self.freeRetired(false);
        if (self.specular) |*texture| texture.deinit();
        if (self.background) |*texture| texture.deinit();
        self.specular = null;
        self.background = null;
        if (self.brdf_lut) |*lut| lut.deinit();
        self.brdf_lut = null;
    }

    /// The maps for `value`, rebuilt only when the sky it describes changed.
    /// With `source.background`, a new HDRI is queued and this answers the
    /// maps to draw until it lands (`sky_build.whileLoading`); without it,
    /// the HDRI is built — or a build on its way finished — before it returns.
    ///
    /// ⚠ **The only place the maps change**, and the caller binds the answer
    /// before anything else touches the pipeline (`WorldRenderer` →
    /// `bindEnvironmentMaps`, the next line). The maps it replaces stay alive
    /// until the next call: a frame that rebuilds the scene bind group before
    /// that bind (a resized shadow map, grown light buffers) names them.
    pub fn prepare(self: *EnvironmentMaps, value: *const Environment, source: Source) error{OutOfMemory}!Prepared {
        // The pipeline bound the last answer: what it replaced is unused now.
        self.freeRetired(source.named);
        if (self.brdf_lut == null) try self.buildBrdfLut();
        self.pump();
        if (self.arrived) |finished| {
            self.arrived = null;
            self.land(finished) catch {
                log.warn("Environment.hdri \"{s}\": out of memory building its lighting; the sky keeps what it drew", .{finished.key.hdriPath()});
                // Not asked for again every frame.
                self.key = finished.key;
            };
        }
        // A sun that jumped shows no light of where it was.
        const background = source.background and !(source.jumped and source.moment != null);
        const key: Key = if (source.moment) |moment| .fullSky(moment) else .of(value, self.hdri_revision);
        // A build of some other sky is no longer wanted. A sun that never
        // stands still would else throw away every build before it lands.
        if (self.building.pendingKey()) |pending| {
            const follows = background and pending.kind == .full_sky and key.kind == .full_sky;
            if (!pending.eql(key) and !follows) self.building.abandon();
        }
        const current = if (self.key) |built| built.eql(key) else false;
        if (!current) {
            if (self.building.pendingKey() != null) {
                if (background) {
                    try self.showWhileLoading(value, key, source);
                } else {
                    // A readback never shows a fallback: finish it now.
                    const finished = self.building.finishNow(blocking_io.io()).?;
                    try self.land(finished);
                }
            } else if (!(background and try self.submit(value, key, source))) {
                try self.rebuild(value, key, source);
            }
        }
        self.handed_out = true;
        return .{
            .specular = self.specular.?.view,
            .background = if (self.background) |texture| texture.view else null,
            .brdf_lut = self.brdf_lut.?.view,
            .sh = self.sh,
            .hdri_ready = self.hdri_ready,
            .generation = self.builds,
            .level = self.level,
        };
    }

    /// Take the HDRI build that finished since the last call, if any — on
    /// the render thread, first thing every `WorldRenderer.render`. It is
    /// uploaded by the next `prepare`, never here: the pipeline still names
    /// the old maps until the frame binds the new ones, and uploading here
    /// freed them under it (a crash on the frame a new sky landed together
    /// with a shadow change; `environment_land_tests.zig`). A build that ran
    /// out of memory keeps what is drawn (said once).
    pub fn pump(self: *EnvironmentMaps) void {
        if (self.arrived != null) return;
        self.arrived = self.building.takeFinished();
    }

    /// True while an HDRI's maps are being built in the background, or built
    /// and not uploaded yet.
    pub fn isPending(self: *const EnvironmentMaps) bool {
        return self.building.pendingKey() != null or self.arrived != null;
    }

    /// The BRDF table, built the first time anything asks: a reflection probe
    /// needs it in a scene without an `Environment` too (docs/RENDERING.md →
    /// "Reflection probes").
    pub fn brdfLutView(self: *EnvironmentMaps) error{OutOfMemory}!wgpu.WGPUTextureView {
        if (self.brdf_lut == null) try self.buildBrdfLut();
        return self.brdf_lut.?.view;
    }

    /// A file under `assets/` changed on disk: when it is the HDRI the maps
    /// were built from — or the one being built — the next `prepare` builds
    /// it again.
    pub fn invalidate(self: *EnvironmentMaps, path: []const u8) void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const changed = asset_path.normalize(&buffer, path) orelse return;
        const names_current = if (self.key) |current| namesFile(current, changed) else false;
        const names_pending = if (self.building.pendingKey()) |pending| namesFile(pending, changed) else false;
        const names_arrived = if (self.arrived) |finished| namesFile(finished.key, changed) else false;
        if (names_current or names_pending or names_arrived) self.hdri_revision +%= 1;
    }

    /// The project changed: every HDRI path now names another file.
    pub fn forget(self: *EnvironmentMaps) void {
        self.hdri_revision +%= 1;
    }

    fn namesFile(key: Key, changed: []const u8) bool {
        if (key.kind != .hdri) return false;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const own = asset_path.normalize(&buffer, key.hdriPath()) orelse return false;
        return std.mem.eql(u8, changed, own);
    }

    /// Queue `key` (an HDRI) on the worker and put up what the frame shows
    /// meanwhile. Also true for a path that cannot load: there is nothing to
    /// read, so its gradient is built right here (and the path named once).
    /// False when the caller must build it inline: not an HDRI, or no worker.
    fn submit(self: *EnvironmentMaps, value: *const Environment, key: Key, source: Source) error{OutOfMemory}!bool {
        if (key.kind == .full_sky) {
            // The first one is built here: there is nothing to show meanwhile.
            if (self.key == null or self.key.?.kind != .full_sky) return false;
            return self.building.submit(key, requestFor(value, &key, null), source.reader);
        }
        if (key.kind != .hdri) return false;
        const absolute = self.hdriAbsolute(key, source.root) orelse {
            // Nothing to read: the gradient, inline, as it always was.
            try self.rebuildResolved(value, key, source, null);
            return true;
        };
        defer self.allocator.free(absolute);
        if (!self.building.submit(key, requestFor(value, &key, absolute), source.reader)) return false;
        try self.showWhileLoading(value, key, source);
        return true;
    }

    /// Keep the maps on screen, or build the gradient fallback now.
    fn showWhileLoading(self: *EnvironmentMaps, value: *const Environment, key: Key, source: Source) error{OutOfMemory}!void {
        const fallback = sky_build.whileLoading(self.key, key, value) orelse return;
        try self.rebuildResolved(value, fallback, source, null);
    }

    /// Build `key` inline: the HDRI read, decoded and convolved on this
    /// thread — exactly what every synchronous host always did.
    fn rebuild(self: *EnvironmentMaps, value: *const Environment, key: Key, source: Source) error{OutOfMemory}!void {
        const absolute = if (key.kind == .hdri) self.hdriAbsolute(key, source.root) else null;
        defer if (absolute) |path| self.allocator.free(path);
        try self.rebuildResolved(value, key, source, absolute);
    }

    fn rebuildResolved(self: *EnvironmentMaps, value: *const Environment, key: Key, source: Source, absolute: ?[]const u8) error{OutOfMemory}!void {
        const io = blocking_io.io();
        const started: std.Io.Timestamp = .now(io, .awake);
        var built = try sky_build.build(.{ .io = io, .reader = source.reader, .allocator = self.allocator }, requestFor(value, &key, absolute));
        defer built.deinit(self.allocator);
        self.install(&built, key);
        const elapsed = started.durationTo(.now(io, .awake)).toNanoseconds();
        self.last_build_ms = @as(f64, @floatFromInt(elapsed)) / 1e6;
    }

    /// Upload a finished background build (freeing it). Out of memory when
    /// the build itself was.
    fn land(self: *EnvironmentMaps, finished: sky_build.Finished) error{OutOfMemory}!void {
        var built = finished.built orelse return error.OutOfMemory;
        defer built.deinit(self.allocator);
        const io = blocking_io.io();
        const started: std.Io.Timestamp = .now(io, .awake);
        self.install(&built, finished.key);
        const elapsed = started.durationTo(.now(io, .awake)).toNanoseconds();
        self.last_build_ms = finished.cpu_ms + @as(f64, @floatFromInt(elapsed)) / 1e6;
    }

    /// Replace the sky maps on the GPU with `built`, made from `key`.
    fn install(self: *EnvironmentMaps, built: *const sky_build.Built, key: Key) void {
        self.retireSkyMaps();
        self.hdri_ready = false;
        self.specular = self.uploadChain(&built.maps.levels, "env_specular");
        if (built.image) |*image| {
            self.background = self.uploadPanorama(image.width, image.height, image.pixels, "env_background");
            self.hdri_ready = true;
        }
        self.sh = built.maps.sh;
        self.level = built.level;
        self.key = key;
        self.builds +%= 1;
    }

    /// What building `key` reads. By pointer: the request's `hdri_key`
    /// borrows the key's path, so the key must outlive the request.
    fn requestFor(value: *const Environment, key: *const Key, absolute: ?[]const u8) sky_build.Request {
        return .{
            .gradient = environment.uniforms.gradientOf(value),
            .hdri_absolute = if (key.kind == .hdri) absolute else null,
            .hdri_key = key.hdriPath(),
            .max_background_width = max_background_width,
            .moment = key.moment,
        };
    }

    /// The HDRI's absolute path (owned), or null and one warning (the
    /// gradient draws).
    fn hdriAbsolute(self: *EnvironmentMaps, key: Key, root: []const u8) ?[]u8 {
        const name = key.hdriPath();
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const relative = asset_path.normalize(&buffer, name) orelse {
            log.warn("Environment.hdri \"{s}\" is not a valid asset path; drawing the gradient", .{name});
            return null;
        };
        if (root.len == 0 or asset_path.escapesProject(relative)) {
            log.warn("Environment.hdri \"{s}\" cannot load here; drawing the gradient", .{name});
            return null;
        }
        return std.fs.path.join(self.allocator, &.{ root, relative }) catch null;
    }

    /// Take the sky maps off the renderer, but keep them alive until the next
    /// `prepare` (`retired`): the pipeline names them until the frame binds
    /// their replacements.
    fn retireSkyMaps(self: *EnvironmentMaps) void {
        for ([_]?GpuTexture{ self.specular, self.background }) |maybe| {
            var texture = maybe orelse continue;
            // Maps made and replaced inside one `prepare` were never bound.
            if (!self.handed_out) {
                texture.deinit();
                continue;
            }
            for (&self.retired) |*slot| {
                if (slot.* == null) {
                    slot.* = texture;
                    break;
                }
            } else unreachable; // `freeRetired` emptied them at the top of `prepare`.
        }
        self.handed_out = false;
        self.specular = null;
        self.background = null;
        self.key = null;
    }

    fn freeRetired(self: *EnvironmentMaps, named: bool) void {
        for (&self.retired) |*slot| {
            if (slot.*) |*texture| if (named) texture.letGo() else texture.deinit();
            slot.* = null;
        }
    }

    fn buildBrdfLut(self: *EnvironmentMaps) error{OutOfMemory}!void {
        const pairs = try ibl.brdfLut(self.allocator, brdf_lut_size, brdf_lut_samples);
        defer self.allocator.free(pairs);
        const rgb = try self.allocator.alloc(f32, @as(usize, brdf_lut_size) * brdf_lut_size * 3);
        defer self.allocator.free(rgb);
        for (0..pairs.len / 2) |index| {
            rgb[index * 3] = pairs[index * 2];
            rgb[index * 3 + 1] = pairs[index * 2 + 1];
            rgb[index * 3 + 2] = 0;
        }
        self.brdf_lut = self.uploadPanorama(brdf_lut_size, brdf_lut_size, rgb, "env_brdf_lut");
    }

    /// One RGBA16Float texture holding every level of `levels` as its mips.
    fn uploadChain(self: *EnvironmentMaps, levels: []const ibl.Level, label: []const u8) GpuTexture {
        var texture = createTexture(self.device, levels[0].width, levels[0].height, @intCast(levels.len), label);
        for (levels, 0..) |level, index| writeLevel(self.allocator, self.queue, texture.texture, @intCast(index), level.width, level.height, level.rgb);
        texture.mip_levels = @intCast(levels.len);
        return texture;
    }

    fn uploadPanorama(self: *EnvironmentMaps, width: u32, height: u32, rgb: []const f32, label: []const u8) GpuTexture {
        const texture = createTexture(self.device, width, height, 1, label);
        writeLevel(self.allocator, self.queue, texture.texture, 0, width, height, rgb);
        return texture;
    }
};

/// The format every map is stored in: half floats, filterable in core WebGPU.
pub const map_format = wgpu.WGPUTextureFormat_RGBA16Float;

/// A 1×1 black map for a pipeline with no `Environment` yet.
pub fn placeholder(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, label: []const u8) GpuTexture {
    const texture = createTexture(device, 1, 1, 1, label);
    const black = [4]f16{ 0, 0, 0, 1 };
    writeHalfLevel(queue, texture.texture, 0, 1, 1, std.mem.sliceAsBytes(&black));
    return texture;
}

fn createTexture(device: wgpu.WGPUDevice, width: u32, height: u32, mip_levels: u32, label: []const u8) GpuTexture {
    const desc = wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = map_format,
        .mipLevelCount = mip_levels,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    };
    const texture = wgpu.wgpuDeviceCreateTexture(device, &desc);
    const view = wgpu.wgpuTextureCreateView(texture, null);
    return .{ .texture = texture, .view = view, .width = width, .height = height, .mip_levels = mip_levels };
}

/// Largest finite `f16`; a brighter HDRI texel (a sun) is stored at it rather
/// than as an infinity.
const max_half: f32 = 65504;

/// Upload `width × height` RGB floats as RGBA half floats at mip `level`.
fn writeLevel(allocator: std.mem.Allocator, queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, level: u32, width: u32, height: u32, rgb: []const f32) void {
    const count = @as(usize, width) * height;
    const halves = allocator.alloc(f16, count * 4) catch {
        log.warn("out of memory uploading an environment map; it stays black", .{});
        return;
    };
    defer allocator.free(halves);
    for (0..count) |index| {
        for (0..3) |channel| {
            const value = rgb[index * 3 + channel];
            const clean: f32 = if (std.math.isFinite(value)) std.math.clamp(value, 0, max_half) else 0;
            halves[index * 4 + channel] = @floatCast(clean);
        }
        halves[index * 4 + 3] = 1;
    }
    writeHalfLevel(queue, texture, level, width, height, std.mem.sliceAsBytes(halves));
}

fn writeHalfLevel(queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, level: u32, width: u32, height: u32, bytes: []const u8) void {
    const destination = wgpu.WGPUTexelCopyTextureInfo{
        .texture = texture,
        .mipLevel = level,
        .origin = .{ .x = 0, .y = 0, .z = 0 },
        .aspect = wgpu.WGPUTextureAspect_All,
    };
    const layout_info = wgpu.WGPUTexelCopyBufferLayout{
        .offset = 0,
        .bytesPerRow = width * 8,
        .rowsPerImage = height,
    };
    const extent = wgpu.WGPUExtent3D{ .width = width, .height = height, .depthOrArrayLayers = 1 };
    wgpu.wgpuQueueWriteTexture(queue, &destination, bytes.ptr, bytes.len, &layout_info, &extent);
}

test {
    _ = @import("environment_land_tests.zig");
}

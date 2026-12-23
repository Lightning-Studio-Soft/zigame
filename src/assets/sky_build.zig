//! **The CPU half of an `Environment`'s sky** — the HDRI read and decoded,
//! the image-based lighting built from it (or from the gradient) — and the
//! background build that runs it off the render thread (docs/RENDERING.md →
//! "Environment", docs/ASSETS.md → "Loading in the background").
//!
//! `build` is the one implementation. `gpu/environment_maps.zig` calls it
//! inline wherever assets load synchronously (every test, `zigame
//! screenshot`, `bench`, a replay, the web build, any readback) — which is why
//! a synchronous frame is byte for byte the frame from before the sky could
//! load in the background — and through `Background` in the editor's preview
//! and `zigame run`'s window, where a new HDRI is queued and the frame goes on
//! drawing a fallback (`whileLoading`) until it lands. **The GPU upload is
//! never here**: it happens on the render thread, in `EnvironmentMaps.pump`
//! or `prepare`, between frames.
//!
//! A sky gets **its own worker thread** rather than a place in the asset
//! cache's queue (`assets/loader.zig` is one worker): an HDRI's full
//! convolution takes a few hundred milliseconds (seconds for a big file in
//! Debug), and every model and texture queued behind it would wait as long.
//!
//! Core tier (no GPU), but not the browser tier: it reads files through a
//! `decode.Reader`, the seam a test hands a slow disk.
const std = @import("std");
const hdr = @import("../image/hdr.zig");
const sky = @import("../environment/sky.zig");
const ibl = @import("../environment/ibl.zig");
const uniforms = @import("../environment/uniforms.zig");
const sky_model = @import("../environment/sky_model.zig");
const components = @import("../components/mod.zig");
const decode = @import("decode.zig");
const loader_mod = @import("loader.zig");
const log = @import("../util/log.zig").scoped(.render);

const Allocator = std.mem.Allocator;
const Environment = components.Environment;

// ─── What the maps are built from ──────────────────────────────────────────

/// What a set of sky maps was built from — the sky's description, never the
/// whole component, so dimming or turning the sky, the fog and the shadow
/// quality rebuild nothing. `eql` compares two.
pub const Key = struct {
    kind: Kind,
    /// The gradient a colour or gradient sky is built from (its three colours
    /// before `sky_intensity`, which the shader applies). Zero for an HDRI:
    /// its maps do not depend on the colours.
    gradient: sky.Gradient,
    hdri_path: [components.environment_mod.hdri_path_capacity]u8,
    hdri_path_len: usize,
    /// Bumped when the HDRI file changes on disk, or the project does.
    hdri_revision: u32,
    /// The full sky's moment (docs/RENDERING.md → "The full sky"), rounded.
    moment: ?sky_model.Moment = null,

    pub const Kind = enum { gradient, hdri, full_sky };

    /// The key of the full sky at `moment`.
    pub fn fullSky(moment: sky_model.Moment) Key {
        return .{
            .kind = .full_sky,
            .gradient = sky.Gradient.uniform(.{ 0, 0, 0 }),
            .hdri_path = @splat(0),
            .hdri_path_len = 0,
            .hdri_revision = 0,
            .moment = moment,
        };
    }

    /// The key of the maps `value` asks for, at HDRI revision `revision`.
    pub fn of(value: *const Environment, revision: u32) Key {
        var key = Key.gradientOf(value);
        if (value.sky != .hdri) return key;
        const path = value.getHdri();
        key.kind = .hdri;
        @memcpy(key.hdri_path[0..path.len], path);
        key.hdri_path_len = path.len;
        key.hdri_revision = revision;
        // An HDRI sky's maps do not depend on the gradient colours.
        key.gradient = sky.Gradient.uniform(.{ 0, 0, 0 });
        return key;
    }

    /// The key of `value`'s gradient alone: what a sky whose HDRI has not
    /// landed yet — or cannot load — is lit by.
    pub fn gradientOf(value: *const Environment) Key {
        return .{
            .kind = .gradient,
            .gradient = uniforms.gradientOf(value),
            .hdri_path = @splat(0),
            .hdri_path_len = 0,
            .hdri_revision = 0,
        };
    }

    pub fn eql(self: Key, other: Key) bool {
        return std.meta.eql(self, other);
    }

    /// The HDRI's project-relative path, as the component wrote it.
    pub fn hdriPath(self: *const Key) []const u8 {
        return self.hdri_path[0..self.hdri_path_len];
    }

    /// Whether both are the SAME HDRI file, whatever its revision — a hot
    /// reload of the sky on screen.
    pub fn sameFile(self: Key, other: Key) bool {
        return self.kind == .hdri and other.kind == .hdri and
            std.mem.eql(u8, self.hdriPath(), other.hdriPath());
    }
};

/// **What to draw while `wanted` (an HDRI) is still being built**, given the
/// maps on screen (`current`): null keeps them — the sky already shown is
/// the same file (a hot reload keeps the old picture until the new one lands,
/// as a reloaded texture does), or it is already the fallback — else the key
/// to build now: `value`'s own gradient, the sky an HDRI that cannot load
/// draws too. A gradient is a few hundred samples, never a file read.
pub fn whileLoading(current: ?Key, wanted: Key, value: *const Environment) ?Key {
    // A sun that moved on lights the scene as it did a moment ago until then.
    if (wanted.kind == .full_sky and current != null) return null;
    const fallback = Key.gradientOf(value);
    const shown = current orelse return fallback;
    if (shown.sameFile(wanted)) return null;
    if (shown.eql(fallback)) return null;
    return fallback;
}

// ─── The build ─────────────────────────────────────────────────────────────

/// Everything one build reads.
pub const Request = struct {
    /// The gradient: the sky itself for a colour or gradient sky, the
    /// fallback when the HDRI does not load.
    gradient: sky.Gradient,
    /// The panorama's absolute path, or null for a colour or gradient sky.
    hdri_absolute: ?[]const u8 = null,
    /// Its project-relative name, for the log.
    hdri_key: []const u8 = "",
    /// Widest the decoded panorama is kept (box-filtered while it decodes).
    max_background_width: u32,
    /// The full sky's moment, in place of both.
    moment: ?sky_model.Moment = null,
};

/// What one build made. Free with `deinit`.
pub const Built = struct {
    /// The prefiltered chain and the irradiance.
    maps: ibl.Maps,
    /// The decoded panorama the sky pass shows, or null: a colour or
    /// gradient sky, or an HDRI that could not load (logged; the gradient
    /// draws instead).
    image: ?hdr.Image,
    /// The full sky's `Sky.level` when it was built: a frame scales the maps
    /// by how much the sky has brightened since.
    level: ?[3]f32 = null,

    pub fn deinit(self: *Built, allocator: Allocator) void {
        self.maps.deinit(allocator);
        if (self.image) |*image| image.deinit(allocator);
        self.* = undefined;
    }
};

/// Read and decode the HDRI (if any) and build the image-based lighting.
/// Only running out of memory fails it: a file that cannot be read or
/// decoded is logged in the words the renderer always used and answered with
/// the gradient's maps.
pub fn build(source: decode.Source, request: Request) error{OutOfMemory}!Built {
    const allocator = source.allocator;
    if (request.moment) |*moment| return buildFullSky(allocator, moment);
    var image: ?hdr.Image = null;
    if (request.hdri_absolute) |absolute| image = readHdri(source, absolute, request.hdri_key, request.max_background_width);
    errdefer if (image) |*decoded| decoded.deinit(allocator);
    var panorama: sky.Panorama = undefined;
    const lighting: ibl.Source = if (image) |*decoded| blk: {
        panorama = sky.Panorama.fromHdr(decoded);
        break :blk .{ .panorama = &panorama };
    } else .{ .gradient = request.gradient };
    const maps = try ibl.build(allocator, lighting, .{});
    return .{ .maps = maps, .image = image };
}

/// Side by side texels of the picture the full sky is lit from: it has no
/// edges but the horizon, and its sun is the scene's own light.
const full_sky_width = 64;

/// The full sky as a small panorama, and the lighting from it. The tables are
/// made here: this runs on the worker, beside the render thread's own.
fn buildFullSky(allocator: Allocator, moment: *const sky_model.Moment) error{OutOfMemory}!Built {
    const tables = try allocator.create(sky_model.Tables);
    defer allocator.destroy(tables);
    tables.build(.of(&moment.frame));
    const now = moment.sky(tables);
    var rgb: [full_sky_width * full_sky_width / 2 * 3]f32 = undefined;
    const height = full_sky_width / 2;
    for (0..height) |row| for (0..full_sky_width) |column| {
        const u = (@as(f32, @floatFromInt(column)) + 0.5) / full_sky_width;
        const v = (@as(f32, @floatFromInt(row)) + 0.5) / height;
        rgb[(row * full_sky_width + column) * 3 ..][0..3].* = now.lit(sky.directionOfUv(u, v));
    };
    const panorama = sky.Panorama{ .width = full_sky_width, .height = height, .rgb = &rgb };
    return .{
        .maps = try ibl.build(allocator, .{ .panorama = &panorama }, .{ .base_width = full_sky_width * 2, .samples = 32 }),
        .image = null,
        .level = now.level(),
    };
}

/// The decoded panorama at `absolute`, or null (logged as `key`).
fn readHdri(source: decode.Source, absolute: []const u8, key: []const u8, max_width: u32) ?hdr.Image {
    const bytes = source.reader.read(source.io, source.allocator, absolute, hdr.max_file_bytes) catch |err| {
        log.warn("Environment.hdri \"{s}\": {s}; drawing the gradient", .{ key, @errorName(err) });
        return null;
    };
    defer source.allocator.free(bytes);
    return hdr.decode(source.allocator, bytes, .{ .max_output_width = max_width }) catch |err| {
        log.warn("Environment.hdri \"{s}\" is not a Radiance file this engine reads ({s}); drawing the gradient", .{ key, @errorName(err) });
        return null;
    };
}

// ─── Building in the background ────────────────────────────────────────────

/// A background build that finished, for the render thread to upload.
pub const Finished = struct {
    key: Key,
    /// Null when the build ran out of memory (nothing to upload).
    built: ?Built,
    /// Milliseconds the CPU half took on the worker.
    cpu_ms: f64,
};

/// **One sky build at a time, on a worker thread of its own.** `submit`
/// queues it and returns at once; the render thread takes it back with
/// `takeFinished` (every frame) or, when a picture must not show a fallback
/// (a readback), with `finishNow`. A newer request `abandon`s the old one,
/// whose result is thrown away when it comes back — never uploaded.
pub const Background = struct {
    allocator: Allocator,
    loader: ?*loader_mod.Loader = null,
    /// Set when the worker could not be started: every build is inline.
    unavailable: bool = false,
    /// The build the render thread is waiting for, if any.
    pending: ?*Job = null,
    /// Builds that finished and were handed back, ever (tests).
    landed: u32 = 0,

    pub fn init(allocator: Allocator) Background {
        return .{ .allocator = allocator };
    }

    /// Stop the worker (after the build it is running) and free every job.
    pub fn deinit(self: *Background) void {
        self.pending = null;
        const loader = self.loader orelse return;
        loader.stop();
        while (loader.takeQueued()) |node| Job.of(node).destroy();
        while (loader.takeDone()) |node| Job.of(node).destroy();
        loader.destroy();
        self.loader = null;
    }

    /// The key of the build on its way, if any.
    pub fn pendingKey(self: *const Background) ?Key {
        const job = self.pending orelse return null;
        return job.key;
    }

    /// Queue a build of `key` from `request` (every slice copied), read
    /// through `reader`. False when it cannot be queued — a build without
    /// threads (the web game), no worker, no memory — and the caller builds
    /// inline: a failure here costs a stall, never a sky.
    pub fn submit(self: *Background, key: Key, request: Request, reader: decode.Reader) bool {
        if (comptime !loader_mod.available) return false;
        std.debug.assert(self.pending == null);
        const loader = self.loader orelse blk: {
            if (self.unavailable) return false;
            const created = loader_mod.Loader.create(self.allocator) catch |err| {
                self.unavailable = true;
                log.warn("no background loader for the sky ({s}); it builds on the render thread", .{@errorName(err)});
                return false;
            };
            self.loader = created;
            break :blk created;
        };
        const job = Job.create(self.allocator, key, request, reader) catch return false;
        self.pending = job;
        loader.submit(&job.node);
        return true;
    }

    /// Stop waiting for the build on its way: a build not started yet is
    /// freed now, one the worker has is thrown away when it comes back.
    pub fn abandon(self: *Background) void {
        const job = self.pending orelse return;
        self.pending = null;
        if (self.loader.?.cancel(&job.node)) {
            job.destroy();
            return;
        }
        job.superseded = true;
    }

    /// The build that finished since the last call, if it is still wanted;
    /// abandoned ones that came back are freed here. The caller owns
    /// `Finished.built`.
    pub fn takeFinished(self: *Background) ?Finished {
        const loader = self.loader orelse return null;
        while (loader.takeDone()) |node| {
            const job = Job.of(node);
            if (job.superseded or self.pending != job) {
                job.destroy();
                continue;
            }
            self.pending = null;
            return self.hand(job);
        }
        return null;
    }

    /// Make sure the build on its way has run and take it, now — run it
    /// here (with `io`, the caller's) if the worker has not started it, wait
    /// for the worker if it has. Null when nothing is on its way.
    pub fn finishNow(self: *Background, io: std.Io) ?Finished {
        const job = self.pending orelse return null;
        self.pending = null;
        self.loader.?.claim(&job.node, io);
        return self.hand(job);
    }

    /// Block until the build on its way has run on the worker, WITHOUT taking
    /// it: the next `takeFinished` hands it over. A test uses it to land a sky
    /// on the frame it chooses. Returns at once when nothing is on its way.
    pub fn waitBuilt(self: *Background) void {
        const job = self.pending orelse return;
        const loader = self.loader orelse return;
        loader.mutex.lockUncancelable(loader.io);
        defer loader.mutex.unlock(loader.io);
        while (job.node.state == .queued or job.node.state == .running) loader.finished.waitUncancelable(loader.io, &loader.mutex);
    }

    fn hand(self: *Background, job: *Job) Finished {
        const finished = Finished{ .key = job.key, .built = job.result, .cpu_ms = job.cpu_ms };
        job.result = null;
        job.destroy();
        self.landed +%= 1;
        return finished;
    }
};

/// One background build: the loader's node, what to read (owned copies) and,
/// once run, what came out.
const Job = struct {
    node: loader_mod.Job = .{ .run = run },
    allocator: Allocator,
    key: Key,
    gradient: sky.Gradient,
    /// Owned; empty for a colour or gradient sky.
    absolute: []u8 = &.{},
    /// Owned: the name in the log.
    display: []u8 = &.{},
    max_background_width: u32,
    moment: ?sky_model.Moment,
    reader: decode.Reader,
    /// Set on the render thread when a newer request replaced this one.
    superseded: bool = false,
    result: ?Built = null,
    cpu_ms: f64 = 0,

    fn create(allocator: Allocator, key: Key, request: Request, reader: decode.Reader) error{OutOfMemory}!*Job {
        const job = try allocator.create(Job);
        job.* = .{ .allocator = allocator, .key = key, .gradient = request.gradient, .max_background_width = request.max_background_width, .moment = request.moment, .reader = reader };
        errdefer job.destroy();
        if (request.hdri_absolute) |absolute| job.absolute = try allocator.dupe(u8, absolute);
        job.display = try allocator.dupe(u8, request.hdri_key);
        return job;
    }

    fn of(node: *loader_mod.Job) *Job {
        return @alignCast(@fieldParentPtr("node", node));
    }

    /// On the worker (or, claimed, the caller's thread): the whole CPU half.
    fn run(node: *loader_mod.Job, io: std.Io) void {
        const self = Job.of(node);
        const started: std.Io.Timestamp = .now(io, .awake);
        self.result = build(.{ .io = io, .reader = self.reader, .allocator = self.allocator }, .{
            .gradient = self.gradient,
            .hdri_absolute = if (self.absolute.len > 0) self.absolute else null,
            .hdri_key = self.display,
            .max_background_width = self.max_background_width,
            .moment = self.moment,
        }) catch null;
        const elapsed = started.durationTo(.now(io, .awake)).toNanoseconds();
        self.cpu_ms = @as(f64, @floatFromInt(elapsed)) / 1e6;
    }

    fn destroy(self: *Job) void {
        const allocator = self.allocator;
        if (self.result) |*built| built.deinit(allocator);
        allocator.free(self.absolute);
        allocator.free(self.display);
        allocator.destroy(self);
    }
};

test {
    _ = @import("sky_build_tests.zig");
}

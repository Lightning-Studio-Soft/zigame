//! **A path-traced picture made a little at a time** (docs/RENDERING.md → "Path
//! tracing"), for a window that goes on drawing meanwhile. One render gets it ready
//! (`path_tracer.Part.start`), `follow` follows its paths between the window's
//! frames, and one more render shows it (`Part.end`).
//!
//! The picture is of the moment it was started in, whatever happens after that: what
//! its rays meet, its lights and its sky are its own, and so are the world, the camera
//! and the time its last render draws.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const blocking_io = @import("../util/blocking_io.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const cloth_mod = @import("../cloth/cloth.zig");
const crowd_mod = @import("../crowd/crowd.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const height_map = @import("../terrain/height_map.zig");
const light_mod = @import("../scene/light/light.zig");
const viewer_mod = @import("../ecs/viewer.zig");
const world_mod = @import("../ecs/world.zig");
const world_snapshot = @import("../ecs/world_snapshot.zig");
const wading = @import("../water/water.zig");
const compute = @import("compute.zig");
const gpu_errors = @import("gpu_errors.zig");
const gpu_types = @import("gpu_types.zig");
const path_tracer = @import("path_tracer.zig");
const trace_collect = @import("trace_collect.zig");
const trace_pass = @import("trace_pass.zig");

const Allocator = std.mem.Allocator;
const Camera = camera_mod.Camera;
const Collector = trace_collect.Collector;
const Mat = zm.Mat;
const World = world_mod.World;

/// The largest picture made this way: its sums are one buffer, and WebGPU promises
/// 128 MiB of one. 3840 x 2160 fits.
pub const most_pixels: u64 = 8 << 20;

/// The part of a render its path-traced picture is made from.
pub const View = struct {
    world: *const World,
    camera: Camera,
    /// The scene's seconds.
    time: f32,
    eye: [3]f32,
    /// The camera's view-projection.
    view_proj: Mat,
    /// The render's lights, as the lit surfaces get them, and its uniforms.
    lights: []const light_mod.GpuLight,
    scene: *const gpu_types.SceneUniforms,
    environment: *const env_uniforms.EnvUniforms,
    width: u32,
    height: u32,
};

pub const PathJob = struct {
    allocator: Allocator,
    tracer: path_tracer.PathTracer,
    /// What the rays meet: its `scene`.
    collector: Collector,
    /// The first render's uniforms: the next one writes its own over them.
    scene: ?wgpu.WGPUBuffer = null,
    environment: ?wgpu.WGPUBuffer = null,
    picture: path_tracer.Picture = undefined,
    band: ?path_tracer.PathTracer.Band = null,
    moment: ?Moment = null,

    /// A job with nothing in its `collector` yet. Free it with `destroy`.
    pub fn create(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, options: trace_collect.Options) Allocator.Error!*PathJob {
        const self = try allocator.create(PathJob);
        self.* = .{ .allocator = allocator, .tracer = .init(allocator, device, queue), .collector = .init(allocator, device, queue, options) };
        return self;
    }

    pub fn destroy(self: *PathJob) void {
        if (self.band) |*band| band.deinit();
        if (self.moment) |*moment| moment.bytes.deinit(self.allocator);
        trace_pass.dropBuffer(self.scene);
        trace_pass.dropBuffer(self.environment);
        self.tracer.deinit();
        self.collector.deinit();
        self.allocator.destroy(self);
    }

    /// Get the picture of `view` ready, whose scene is in the collector and
    /// committed. Of the renderer only the sky's textures are still named after this.
    pub fn begin(self: *PathJob, view: View, sky: path_tracer.Sky, options: path_tracer.Options) !void {
        if (@as(u64, view.width) * view.height > most_pixels) return error.PictureTooLarge;
        self.moment = try .of(self.allocator, view);
        self.scene = compute.createUniformBuffer(self.tracer.device, "path_scene", std.mem.asBytes(view.scene));
        self.environment = compute.createUniformBuffer(self.tracer.device, "path_environment", std.mem.asBytes(view.environment));
        var own = sky;
        own.scene = self.scene.?;
        own.environment = self.environment.?;
        self.picture = .{
            .scene = &self.collector.scene,
            .sky = own,
            .eye = view.eye,
            .to_world = path_tracer.undone(view.view_proj, view.eye),
            .width = view.width,
            .height = view.height,
            .options = options,
        };
        self.band = try self.tracer.begin(self.picture, 0, view.height);
    }

    /// Follow paths for about `nanoseconds`, one piece of work at least. True once
    /// none are left.
    pub fn follow(self: *PathJob, nanoseconds: u64) !bool {
        const io = blocking_io.io();
        const band = &self.band.?;
        if (gpu_errors.deviceLost()) return error.DeviceLost;
        // What the window gave the graphics card comes first, and isn't the picture's.
        _ = wgpu.wgpuDevicePoll(self.tracer.device, @intFromBool(true), null);
        band.pieces.wanted_ns = @min(nanoseconds, path_tracer.wanted_ns);
        const began = std.Io.Timestamp.now(io, .awake);
        var longest: u64 = 0;
        while (try self.tracer.step(self.picture, band)) |took| {
            longest = @max(longest, took);
            const spent: u64 = @intCast(@max(began.untilNow(io, .awake).toNanoseconds(), 0));
            if (spent + longest > nanoseconds) return band.pieces.next() == null;
        }
        return true;
    }

    /// Show the picture in `target`, once what is left of its paths is followed.
    pub fn show(self: *PathJob, target: path_tracer.Target) !void {
        while (!try self.follow(std.math.maxInt(u64))) {}
        self.tracer.show(self.picture, target, 0, self.picture.height);
    }
};

/// What a picture's last render draws: the first one's world, camera and time.
pub const Moment = struct {
    bytes: world_snapshot.WorldSnapshot,
    /// The world's `write_revision`: for as long as it stands there nothing changed.
    revision: u64,
    viewer: viewer_mod.Viewer,
    held: HeldCamera,
    time: f32,

    fn of(allocator: Allocator, view: View) error{OutOfMemory}!Moment {
        const across: f32 = @floatFromInt(view.width);
        const down: f32 = @floatFromInt(view.height);
        return .{
            .bytes = try .capture(allocator, view.world),
            .revision = view.world.write_revision,
            .viewer = view.world.viewer,
            .held = .{ .view = view.camera.viewMatrix(), .projection = view.camera.projectionMatrix(across / down), .place = view.camera.position() },
            .time = view.time,
        };
    }

    pub fn camera(self: *const Moment) Camera {
        return Camera.init(&self.held, &HeldCamera.vtable);
    }

    /// `world` as it was then: itself if nothing in it changed, or a copy made in
    /// `copy`, which the caller frees.
    pub fn worldThen(self: *const Moment, allocator: Allocator, world: *const World, copy: *?World) !*const World {
        if (world.write_revision == self.revision) return world;
        copy.* = .init(allocator);
        const then = &copy.*.?;
        try self.bytes.restore(then);
        then.viewer = self.viewer;
        then.behaveLike(world);
        // These point at what a system held then. Of one that it holds no more, or another
        // in its place, there is nothing left to draw.
        inline for (.{ cloth_mod.Handle, crowd_mod.Handle, height_map.Handle, ground_rules.Masks, wading.Handle }) |Held| {
            var left = then.entitiesWith(Held).len;
            while (left > 0) {
                left -= 1;
                const entity = then.entitiesWith(Held)[left];
                const now = world.getComponent(entity, Held);
                if (now == null or !std.meta.eql(now.?.*, then.getComponent(entity, Held).?.*)) then.removeComponent(entity, Held);
            }
        }
        return then;
    }
};

/// A camera as it was, for pictures of the one shape it was asked about.
const HeldCamera = struct {
    view: Mat,
    projection: Mat,
    place: zm.Vec,

    pub fn viewMatrix(self: *const HeldCamera) Mat {
        return self.view;
    }

    pub fn projectionMatrix(self: *const HeldCamera, _: f32) Mat {
        return self.projection;
    }

    pub fn position(self: *const HeldCamera) zm.Vec {
        return self.place;
    }

    const vtable = Camera.vtableFor(HeldCamera);
};

test {
    _ = @import("path_job_tests.zig");
}

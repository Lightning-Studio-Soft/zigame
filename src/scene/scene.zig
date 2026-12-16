/// Scene builder — composes camera, lights, and scene parameters into GPU-ready data.
///
/// The builder collects lights dynamically (no fixed limit) and produces `SceneData`
/// containing the scene uniforms and a dynamically-sized light array ready for GPU upload.
/// Uses a storage buffer on the GPU side, so there is no hard cap on light count.
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const camera_mod = @import("camera/camera.zig");
const light_mod = @import("light/light.zig");
const gpu_types = @import("../gpu/gpu_types.zig");
const cluster = @import("../gpu/cluster.zig");

const Camera = camera_mod.Camera;
const Light = light_mod.Light;
const GpuLight = light_mod.GpuLight;
const SceneUniforms = gpu_types.SceneUniforms;

/// Computed scene data ready for GPU upload.
pub const SceneData = struct {
    uniforms: SceneUniforms,
    /// GPU-format lights. Owned by this struct — call `deinit()` when done.
    gpu_lights: []GpuLight,
    light_count: u32,
    /// Cluster culling data for fragment shader. Owned.
    cluster_data: cluster.ClusterData,
    allocator: std.mem.Allocator,

    /// Get lights as raw bytes for GPU upload.
    pub fn lightBytes(self: *const SceneData) []const u8 {
        if (self.light_count == 0) return &.{};
        const byte_ptr: [*]const u8 = @ptrCast(self.gpu_lights.ptr);
        return byte_ptr[0 .. self.light_count * @sizeOf(GpuLight)];
    }

    /// Get uniforms as raw bytes for GPU upload.
    pub fn uniformBytes(self: *const SceneData) []const u8 {
        const byte_ptr: [*]const u8 = @ptrCast(&self.uniforms);
        return byte_ptr[0..@sizeOf(SceneUniforms)];
    }

    pub fn deinit(self: *SceneData) void {
        self.allocator.free(self.gpu_lights);
        self.cluster_data.deinit();
    }
};

/// Scene builder — accumulates lights and parameters, then builds SceneData.
/// No fixed light limit — uses dynamic allocation.
pub const Scene = struct {
    camera: ?Camera = null,
    lights: std.ArrayList(Light) = .empty,
    allocator: std.mem.Allocator,
    /// Ambient light intensity (multiplies albedo in the shader).
    ambient: f32 = 0.1,
    /// Elapsed seconds, for shader animation.
    time: f32 = 0.0,
    /// Render target size in pixels (aspect ratio and cluster tiling).
    screen_width: f32 = 1.0,
    screen_height: f32 = 1.0,
    /// Shadow map resolution handed to the shader.
    shadow_map_size: f32 = 2048.0,

    pub fn init(allocator: std.mem.Allocator) Scene {
        return .{
            .lights = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Scene) void {
        self.lights.deinit(self.allocator);
    }

    /// Reset for reuse next frame (keeps allocated capacity).
    pub fn reset(self: *Scene) void {
        self.lights.clearRetainingCapacity();
        self.camera = null;
    }

    /// Set the camera.
    pub fn setCamera(self: *Scene, cam: Camera) *Scene {
        self.camera = cam;
        return self;
    }

    /// Add a light to the scene. No limit — grows dynamically.
    pub fn addLight(self: *Scene, light: Light) !void {
        try self.lights.append(self.allocator, light);
    }

    /// Set ambient light intensity.
    pub fn setAmbient(self: *Scene, ambient: f32) *Scene {
        self.ambient = ambient;
        return self;
    }

    /// Set elapsed time (for shader animations).
    pub fn setTime(self: *Scene, time: f32) *Scene {
        self.time = time;
        return self;
    }

    /// Set screen dimensions.
    pub fn setScreen(self: *Scene, width: f32, height: f32) *Scene {
        self.screen_width = width;
        self.screen_height = height;
        return self;
    }

    /// Set shadow map resolution.
    pub fn setShadowMapSize(self: *Scene, size: f32) *Scene {
        self.shadow_map_size = size;
        return self;
    }

    /// Build the scene data. Requires a camera to have been set.
    /// Caller owns the returned SceneData and must call `deinit()` on it.
    /// Returns null if no camera is set.
    pub fn build(self: *const Scene, allocator: std.mem.Allocator) !?SceneData {
        const cam = self.camera orelse return null;

        const aspect = self.screen_width / self.screen_height;
        const view = cam.vtable.viewMatrix(cam.ptr);
        const proj = cam.vtable.projectionMatrix(cam.ptr, aspect);
        const vp = zm.mul(view, proj);
        const cam_pos = cam.vtable.position(cam.ptr);

        // zmath rows are already the GPU's columns (see `math.matToColMajor`).
        const vp_col = vp;

        // Convert all lights to GPU format
        const light_count: u32 = @intCast(self.lights.items.len);
        var gpu_lights = try allocator.alloc(GpuLight, light_count);
        for (self.lights.items, 0..) |light, i| {
            gpu_lights[i] = light.toGpu();
        }

        // Compute cluster params
        const planes = cluster.clipPlanes(proj);
        const params = cluster.clusterParams(planes.near, planes.far, self.screen_width, self.screen_height);
        const log_ratio = params.log_ratio;

        // Assign lights to clusters
        const inv_proj = zm.inverse(proj);
        // With no light too: the clusters on the GPU still name the last
        // frame's lights until empty ones replace them.
        const cluster_data = try cluster.assignLights(allocator, gpu_lights, view, inv_proj, params);

        const uniforms = SceneUniforms{
            .vp_c0 = vp_col[0],
            .vp_c1 = vp_col[1],
            .vp_c2 = vp_col[2],
            .vp_c3 = vp_col[3],
            .camera_pos = .{ cam_pos[0], cam_pos[1], cam_pos[2] },
            .time = self.time,
            .screen_width = self.screen_width,
            .screen_height = self.screen_height,
            .ambient = self.ambient,
            .light_count = light_count,
            .shadow_map_size = self.shadow_map_size,
            .cluster_z_near = planes.near,
            .cluster_z_far = planes.far,
            .cluster_log_ratio = log_ratio,
            .cluster_x = cluster.CLUSTER_X,
            .cluster_y = cluster.CLUSTER_Y,
            .cluster_z = cluster.CLUSTER_Z,
            .orthographic = @intFromBool(planes.orthographic),
        };

        return SceneData{
            .uniforms = uniforms,
            .gpu_lights = gpu_lights,
            .light_count = light_count,
            .cluster_data = cluster_data,
            .allocator = allocator,
        };
    }
};

test {
    _ = @import("scene_tests.zig");
}

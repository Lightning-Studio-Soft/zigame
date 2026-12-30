//! Rays through a `TraceScene` on a real device, for tests: what a pass that
//! includes `shaders/trace_scene.wgsl` is told, read back.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_pass = @import("trace_pass.zig");
const trace_scene = @import("trace_scene.zig");
const path_tracer = @import("path_tracer.zig");
const gpu_types = @import("gpu_types.zig");
const zm = @import("zmath");
const env_uniforms = @import("../environment/uniforms.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const folder_walk = @import("../util/folder_walk.zig");
const shared_file = @import("../util/shared_file.zig");

const Allocator = std.mem.Allocator;

/// What to trace, as `trace_walk` takes it.
pub const Wanted = struct {
    pub const nearest: u32 = 0;
    pub const any: u32 = 1;
    pub const casters: u32 = 2;
    pub const fronts: u32 = 4;
    pub const out: u32 = 8;
    pub const within: u32 = 16;
};

pub const Ray = struct {
    origin: [3]f32,
    direction: [3]f32,
    limit: f32 = 1.0e30,
};

/// What the shader found, and what `trace_surface` makes of it.
pub const Answer = extern struct {
    at: f32,
    instance: u32,
    triangle: u32,
    behind: u32,
    position: [3]f32,
    roughness: f32,
    face: [3]f32,
    metallic: f32,
    normal: [3]f32,
    spare_a: f32,
    base: [3]f32,
    spare_b: f32,
    glow: [3]f32,
    spare_c: f32,

    pub fn met(self: *const Answer) bool {
        return self.instance != trace_bvh.no_child;
    }
};

const source = @embedFile("../shaders/trace_scene.wgsl") ++
    \\
    \\struct Asked { origin: vec3<f32>, limit: f32, along: vec3<f32>, wanted: u32 };
    \\struct Told { found: vec4<u32>, position: vec4<f32>, face: vec4<f32>, normal: vec4<f32>, base: vec4<f32>, glow: vec4<f32> };
    \\@group(0) @binding(0) var<storage, read> asked: array<Asked>;
    \\@group(0) @binding(1) var<storage, read_write> told: array<Told>;
    \\@compute @workgroup_size(64)
    \\fn cs_ask(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    if (id.x >= arrayLength(&asked)) { return; }
    \\    let ray = asked[id.x];
    \\    var hit: TraceHit;
    \\    if (ray.wanted == TRACE_WITHIN) {
    \\        hit = trace_closest_within(ray.origin, ray.along, ray.limit);
    \\    } else {
    \\        hit = trace_walk(ray.origin, ray.along, ray.limit, ray.wanted);
    \\    }
    \\    var answer: Told;
    \\    answer.found = vec4<u32>(bitcast<u32>(hit.at), hit.instance, hit.triangle, select(0u, 1u, hit.behind));
    \\    if (hit.instance != TRACE_NOTHING) {
    \\        let surface = trace_surface(hit, ray.origin, ray.along);
    \\        answer.position = vec4<f32>(surface.position, surface.roughness);
    \\        answer.face = vec4<f32>(surface.face, surface.metallic);
    \\        answer.normal = vec4<f32>(surface.normal, 0.0);
    \\        answer.base = vec4<f32>(surface.base, 0.0);
    \\        answer.glow = vec4<f32>(surface.glow, 0.0);
    \\    }
    \\    told[id.x] = answer;
    \\}
;

const Asked = extern struct { origin: [3]f32, limit: f32, along: [3]f32, wanted: u32 };

/// Trace `rays` through `scene` as of its last `commit`. The caller owns the answers.
pub fn ask(allocator: Allocator, scene: *trace_scene.TraceScene, rays: []const Ray, wanted: u32) ![]Answer {
    const device = try headless.sharedDevice();
    const layout = trace_pass.bindGroupLayout(device.device, "trace_ask", &.{ compute.storageBufferEntry(0, true), compute.storageBufferEntry(1, false) });
    defer pipeline_share.releaseBindGroupLayout(layout);
    const pipeline = trace_pass.pipeline(device.device, "trace_ask", source, "cs_ask", &.{ layout, scene.layout }, &.{});
    defer pipeline_share.releaseComputePipeline(pipeline);

    const asked = try allocator.alloc(Asked, rays.len);
    defer allocator.free(asked);
    for (asked, rays) |*one, ray| one.* = .{ .origin = ray.origin, .limit = ray.limit, .along = ray.direction, .wanted = wanted };
    const asked_buffer = compute.createStorageBuffer(device.device, "trace_asked", asked.len * @sizeOf(Asked));
    defer wgpu.wgpuBufferRelease(asked_buffer);
    wgpu.wgpuQueueWriteBuffer(device.queue, asked_buffer, 0, asked.ptr, asked.len * @sizeOf(Asked));
    const size: u64 = rays.len * @sizeOf(Answer);
    const told_buffer = compute.createStorageBuffer(device.device, "trace_told", size);
    defer wgpu.wgpuBufferRelease(told_buffer);
    const readback = compute.createReadbackBuffer(device.device, "trace_told", size);
    defer wgpu.wgpuBufferRelease(readback);
    const group = trace_pass.bindGroup(device.device, "trace_ask", layout, &.{
        trace_pass.bufferEntry(0, asked_buffer, 0, asked.len * @sizeOf(Asked)),
        trace_pass.bufferEntry(1, told_buffer, 0, size),
    });
    defer wgpu.wgpuBindGroupRelease(group);

    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("trace_ask") });
    const pass = trace_pass.begin(encoder, "trace_ask");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, trace_scene.group_index, try scene.bindGroup(), 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @intCast((rays.len + 63) / 64), 1, 1);
    trace_pass.end(pass);
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, told_buffer, 0, readback, 0, size);
    submit.submitEncoder(device.queue, encoder, "trace_ask");

    const mapped = compute.mapBufferSync(device.instance, readback, size) orelse return error.MapFailed;
    defer wgpu.wgpuBufferUnmap(readback);
    const answers = try allocator.alloc(Answer, rays.len);
    @memcpy(std.mem.sliceAsBytes(answers), mapped[0..@intCast(size)]);
    return answers;
}

/// `count` values from the start of a storage buffer. The caller owns them.
pub fn readBuffer(allocator: Allocator, comptime Value: type, device: *const headless.HeadlessDevice, buffer: wgpu.WGPUBuffer, count: usize) ![]Value {
    const size: u64 = count * @sizeOf(Value);
    const readback = compute.createReadbackBuffer(device.device, "trace_read", size);
    defer wgpu.wgpuBufferRelease(readback);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("trace_read") });
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, buffer, 0, readback, 0, size);
    submit.submitEncoder(device.queue, encoder, "trace_read");
    const mapped = compute.mapBufferSync(device.instance, readback, size) orelse return error.MapFailed;
    defer wgpu.wgpuBufferUnmap(readback);
    const values = try allocator.alloc(Value, count);
    @memcpy(std.mem.sliceAsBytes(values), mapped[0..@intCast(size)]);
    return values;
}

/// What was written so far reaches the GPU, and the memory of it comes back.
pub fn flush() !void {
    const device = try headless.sharedDevice();
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("trace_flush") });
    submit.submitEncoder(device.queue, encoder, "trace_flush");
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
}

/// A scene on the shared device.
pub fn sceneWith(allocator: Allocator, options: trace_scene.Options) !trace_scene.TraceScene {
    const device = try headless.sharedDevice();
    return .init(allocator, device.device, device.queue, options);
}

/// The scene's own copy of a mesh's triangles.
pub fn trianglesOf(allocator: Allocator, mesh: *const @import("../scene/mesh/mesh.zig").Mesh) !trace_scene.Triangles {
    const vertices = try allocator.dupe(@import("../scene/mesh/mesh.zig").Vertex, mesh.vertices);
    errdefer allocator.free(vertices);
    return .{ .vertices = vertices, .indices = try allocator.dupe(u32, mesh.indices) };
}

/// A scene of boxes with a sky of one colour, and a tracer to look at it with.
pub const Stage = struct {
    scene: trace_scene.TraceScene,
    tracer: path_tracer.PathTracer,
    box: *trace_scene.Mesh,
    white: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
    camera: wgpu.WGPUBuffer,
    environment: wgpu.WGPUBuffer,
    uniforms: env_uniforms.EnvUniforms = env_uniforms.disabled,

    const allocator = std.testing.allocator;

    pub fn init() !Stage {
        const device = try headless.sharedDevice();
        var scene = try sceneWith(allocator, .{ .background = false });
        errdefer scene.deinit();
        var mesh = try cube_mesh.cube(allocator);
        defer mesh.deinit();
        const box = try scene.addMesh(.{ .source = 1 }, try trianglesOf(allocator, &mesh));
        const white = wgpu.wgpuDeviceCreateTexture(device.device, &.{
            .nextInChain = null,
            .label = trace_pass.text("white_sky"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = 1, .height = 1, .depthOrArrayLayers = 1 },
            .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        }).?;
        const texel = [4]u8{ 255, 255, 255, 255 };
        wgpu.wgpuQueueWriteTexture(device.queue, &.{ .texture = white, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All }, &texel, 4, &.{ .offset = 0, .bytesPerRow = 4, .rowsPerImage = 1 }, &.{ .width = 1, .height = 1, .depthOrArrayLayers = 1 });
        const dark = std.mem.zeroes(gpu_types.SceneUniforms);
        return .{
            .scene = scene,
            .tracer = .init(allocator, device.device, device.queue),
            .box = box,
            .white = white,
            .view = wgpu.wgpuTextureCreateView(white, null).?,
            .sampler = wgpu.wgpuDeviceCreateSampler(device.device, &.{
                .nextInChain = null,
                .label = trace_pass.text("white_sky"),
                .addressModeU = wgpu.WGPUAddressMode_Repeat,
                .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
                .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
                .magFilter = wgpu.WGPUFilterMode_Linear,
                .minFilter = wgpu.WGPUFilterMode_Linear,
                .mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear,
                .lodMinClamp = 0,
                .lodMaxClamp = 1,
                .compare = wgpu.WGPUCompareFunction_Undefined,
                .maxAnisotropy = 1,
            }).?,
            .camera = compute.createUniformBuffer(device.device, "stage_camera", std.mem.asBytes(&dark)),
            .environment = compute.createUniformBuffer(device.device, "stage_sky", std.mem.asBytes(&env_uniforms.disabled)),
        };
    }

    pub fn deinit(self: *Stage) void {
        self.tracer.deinit();
        self.scene.deinit();
        trace_pass.dropTexture(self.white, self.view);
        wgpu.wgpuSamplerRelease(self.sampler);
        trace_pass.dropBuffer(self.camera);
        trace_pass.dropBuffer(self.environment);
    }

    /// A box from corner `low` to corner `high`.
    pub fn stand(self: *Stage, low: [3]f32, high: [3]f32, surface: trace_scene.Surface) !void {
        const size = zm.scaling(high[0] - low[0], high[1] - low[1], high[2] - low[2]);
        const place = zm.translation((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2);
        _ = try self.scene.place(self.box, zm.mul(size, place), surface);
    }

    /// The sky gives `light` from everywhere.
    pub fn lightUp(self: *Stage, light: f32) !void {
        const uniforms = &self.uniforms;
        uniforms.sky_zenith = .{ light, light, light, 1 };
        uniforms.sky_horizon = .{ light, light, light, 0 };
        uniforms.sky_ground = .{ light, light, light, 0 };
        uniforms.rotation = .{ 1, 0, light, 0 };
        uniforms.lighting = .{ 1, 1, 1, 0 };
        // The same from everywhere is the first harmonic and no other.
        uniforms.sh[0] = .{ light / 0.282095, light / 0.282095, light / 0.282095, 0 };
        try self.upload();
    }

    /// Give the shaders `uniforms` as they are now.
    pub fn upload(self: *Stage) !void {
        const device = try headless.sharedDevice();
        wgpu.wgpuQueueWriteBuffer(device.queue, self.environment, 0, &self.uniforms, @sizeOf(env_uniforms.EnvUniforms));
    }

    /// What light probes ask of it.
    pub fn inputs(self: *Stage) @import("light_probes.zig").Inputs {
        return .{ .scene = &self.scene, .sky = self.sky() };
    }

    pub fn sky(self: *const Stage) path_tracer.Sky {
        return .{ .scene = self.camera, .environment = self.environment, .specular = self.view, .sampler = self.sampler };
    }

    /// A camera's view-projection, as `path_tracer.undone` has it.
    pub fn toWorld(eye: [3]f32, target: [3]f32, narrow: f32) zm.Mat {
        // Any way up that isn't the way it looks.
        const steep = @abs(target[1] - eye[1]) > 0.9 * std.math.hypot(target[0] - eye[0], target[2] - eye[2]);
        const up: zm.Vec = if (steep) .{ 0, 0, 1, 0 } else .{ 0, 1, 0, 0 };
        const view = zm.lookAtRh(.{ eye[0], eye[1], eye[2], 1 }, .{ target[0], target[1], target[2], 1 }, up);
        return path_tracer.undone(zm.mul(view, zm.perspectiveFovRh(narrow, 1, 0.01, 1000)), eye);
    }

    /// The mean light of the pixels of a `side` x `side` picture from `eye` to
    /// `target`, `narrow` radians across.
    pub fn look(self: *Stage, eye: [3]f32, target: [3]f32, narrow: f32, side: u32, options: path_tracer.Options) ![3]f64 {
        const sums = try self.sumsOf(eye, target, narrow, side, options);
        defer allocator.free(sums);
        var mean = [3]f64{ 0, 0, 0 };
        for (sums) |sum| for (&mean, sum[0..3]) |*lane, value| {
            lane.* += value;
        };
        for (&mean) |*lane| lane.* /= @as(f64, @floatFromInt(options.samples)) * @as(f64, @floatFromInt(side * side));
        return mean;
    }

    pub fn sumsOf(self: *Stage, eye: [3]f32, target: [3]f32, narrow: f32, side: u32, options: path_tracer.Options) ![][4]f32 {
        const device = try headless.sharedDevice();
        try self.scene.commit();
        const picture = path_tracer.Picture{
            .scene = &self.scene,
            .sky = self.sky(),
            .eye = eye,
            .to_world = toWorld(eye, target, narrow),
            .width = side,
            .height = side,
            .options = options,
        };
        try self.tracer.trace(picture, 0, side);
        return readBuffer(allocator, [4]f32, device, self.tracer.sums.?, side * side);
    }
};

/// A surface that shows its colour and nothing else.
pub fn matte(colour: [3]f32) trace_scene.Surface {
    return .{ .base = colour, .roughness = 1 };
}

/// Whether the machine's graphics card can take a test that follows hundreds of
/// millions of rays: a software adapter follows them for minutes.
pub fn tracesFast() !bool {
    const software = (try headless.sharedDevice()).software;
    if (software) std.debug.print("a software adapter follows this test's rays for minutes; skipping\n", .{});
    return !software;
}

/// Pictures, numbers and the path tracer's slow answers, for whoever works on
/// the light: in `.zig-cache/light_lab/` if somebody made that folder, and
/// nowhere otherwise.
pub const lab = struct {
    const folder = ".zig-cache/light_lab/";
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    fn open() ?std.Io.Dir {
        return std.Io.Dir.cwd().openDir(io, folder, .{}) catch null;
    }

    /// Whether somebody asked for the measurement `name`: too slow for every run.
    pub fn wants(name: []const u8) bool {
        var dir = open() orelse return false;
        defer dir.close(io);
        dir.access(io, name, .{}) catch return false;
        return true;
    }

    /// A line in `said.txt`: a test that passes shows nothing of what it prints.
    pub fn say(comptime line: []const u8, args: anytype) void {
        var dir = open() orelse return;
        defer dir.close(io);
        // Windows tells the size only of a file that may be read.
        const file = shared_file.create(dir, io, "said.txt", .{ .read = true }) catch return;
        defer file.close(io);
        var buffer: [1024]u8 = undefined;
        const words = std.fmt.bufPrint(&buffer, line, args) catch return;
        const end = (file.stat(io) catch return).size;
        file.writePositionalAll(io, words, end) catch return;
    }

    /// Square pictures side by side in `<name>.ppm`, `bright` times as bright.
    pub fn show(name: []const u8, side: u32, pictures: []const []const [4]f32, bright: f32) !void {
        var dir = open() orelse return;
        defer dir.close(io);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.print(allocator, "P6\n{d} {d}\n255\n", .{ side * pictures.len, side });
        for (0..side) |row| for (pictures) |picture| for (picture[row * side ..][0..side]) |pixel| for (pixel[0..3]) |lane| {
            try bytes.append(allocator, @intFromFloat(std.math.pow(f32, std.math.clamp(lane * bright, 0, 1), 1.0 / 2.2) * 255));
        };
        const path = try std.fmt.allocPrint(allocator, "{s}.ppm", .{name});
        defer allocator.free(path);
        try dir.writeFile(io, .{ .sub_path = path, .data = bytes.items });
    }

    /// Pictures as a screenshot has them, side by side in `<name>.ppm`.
    pub fn showPictures(name: []const u8, width: u32, height: u32, pictures: []const []const u8) !void {
        var dir = open() orelse return;
        defer dir.close(io);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.print(allocator, "P6\n{d} {d}\n255\n", .{ width * pictures.len, height });
        for (0..height) |row| for (pictures) |picture| for (0..width) |column| {
            try bytes.appendSlice(allocator, picture[(row * width + column) * 4 ..][0..3]);
        };
        const path = try std.fmt.allocPrint(allocator, "{s}.ppm", .{name});
        defer allocator.free(path);
        try dir.writeFile(io, .{ .sub_path = path, .data = bytes.items });
    }

    /// What an earlier run kept as `name`, if it is as long as that. The caller owns it.
    pub fn recall(name: []const u8, count: usize) !?[][4]f32 {
        const bytes = try recallBytes(name, count * 16) orelse return null;
        defer allocator.free(bytes);
        const values = try allocator.alloc([4]f32, count);
        @memcpy(std.mem.sliceAsBytes(values), bytes);
        return values;
    }

    pub fn recallBytes(name: []const u8, count: usize) !?[]u8 {
        var dir = open() orelse return null;
        defer dir.close(io);
        const file = try keptAs(name);
        defer allocator.free(file);
        const bytes = dir.readFileAlloc(io, file, allocator, .limited(1 << 28)) catch return null;
        if (bytes.len == count) return bytes;
        allocator.free(bytes);
        return null;
    }

    pub fn keep(name: []const u8, values: []const [4]f32) !void {
        return keepBytes(name, std.mem.sliceAsBytes(values));
    }

    pub fn keepBytes(name: []const u8, bytes: []const u8) !void {
        var dir = open() orelse return;
        defer dir.close(io);
        const file = try keptAs(name);
        defer allocator.free(file);
        try dir.writeFile(io, .{ .sub_path = file, .data = bytes });
    }

    /// Another path tracer has other answers.
    fn keptAs(name: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{x} {s}", .{ std.hash.Wyhash.hash(0, path_tracer.shader), name });
    }

    /// What all the files of a folder hold, as a number.
    pub fn hashOf(folder_path: []const u8) !u64 {
        var dir = try std.Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer folder_walk.end(&walker, io);
        var sum: u64 = 0;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(1 << 28));
            defer allocator.free(bytes);
            sum +%= std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, entry.path), bytes);
        }
        return sum;
    }
};

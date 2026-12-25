//! **What `ForwardPipeline` puts in the picture**, measured on the shared device.
//!
//! Every test here renders into a real colour target, reads the pixels back and
//! asserts something a person would notice: the background is the colour it was
//! cleared to, a red cube is red and where the camera is pointing, three
//! instances are three cubes, a light past the initial buffer capacity still
//! lights the scene, a resize repaints the WHOLE new picture, and the sun's
//! shadow makes the ground under the cube darker than the ground beside it.
//! "It did not crash" is not one of the assertions — the six tests this file
//! used to hold said little else, and it cost nothing to keep saying it while
//! the code underneath moved.
//!
//! ⚠ **This file was in no test root at all until 2026-09-06.** Six tests, never
//! compiled, silently rotting against a scene API that had moved out from under
//! them (`PerspectiveCamera.init`, `Mesh.cube`, a `Scene.init` with no
//! allocator): `zig build test:all` was green the whole time because
//! `refAllDecls` pulls in no test blocks and nobody named the file.
//! `src/test_reachability_tests.zig` is the scan that now makes that impossible;
//! the story is docs/TESTING.md -> "A test file nobody imports".
//!
//! Probe positions are not guessed. Each one projects a WORLD point through the
//! same view-projection the pipeline was handed, the way
//! `gpu/shadow_render_tests.zig` does, so a camera tweak moves the probes with
//! the picture instead of quietly aiming them at background.
//!
//! One device for the whole binary (`GpuTestDevice.shared`), and a census test
//! at the bottom that says this file gives back what it takes
//! (docs/TESTING.md).
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");

const gpu_test_helper = @import("gpu_test_helper.zig");
const headless = @import("headless.zig");
const forward = @import("forward_pipeline.zig");
const world_renderer = @import("world_renderer.zig");
const post_pipeline = @import("post_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const constants = @import("constants.zig");
const shadow_system = @import("shadow_system.zig");
const scene_mod = @import("../scene/scene.zig");
const perspective_mod = @import("../scene/camera/perspective.zig");
const light_mod = @import("../scene/light/light.zig");
const directional_mod = @import("../scene/light/directional.zig");
const point_mod = @import("../scene/light/point.zig");
const cube_mod = @import("../scene/mesh/cube.zig");
const plane_mod = @import("../scene/mesh/plane.zig");
const math = @import("../math/vec.zig");

const GpuTestDevice = gpu_test_helper.GpuTestDevice;
const ForwardPipeline = forward.ForwardPipeline;
const DrawCommand = forward.DrawCommand;
const InstanceData = gpu_types.InstanceData;
const PerspectiveCamera = perspective_mod.PerspectiveCamera;
const Vec = math.Vec;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The background every test renders over. Nothing like black and nothing like
/// a lit surface, so "this pixel is background" is a fact and not a guess.
const clear_color = [4]f64{ 0.10, 0.20, 0.40, 1.0 };

/// `clear_color` as the bytes a `RGBA8Unorm` target holds.
const clear_bytes = [3]u8{ 26, 51, 102 };

/// A colour is the background if every channel is within this of it. The clear
/// value is written by the hardware with no shader in the way; 2 covers the
/// rounding of 0.10 * 255 = 25.5 and nothing else.
const clear_slack: i32 = 2;

// ─── The rig ────────────────────────────────────────────────────────────────

/// A pipeline and a colour target of the same size and format, on the one
/// device the binary shares.
///
/// ⚠ The pipeline's `surface_format` and the target's format are the same
/// constant on purpose (`world_renderer.target_format`): a render pass whose
/// attachment format differs from the pipeline's is a validation error at
/// submit, and wgpu's default handler ABORTS the process rather than failing a
/// test.
const Rig = struct {
    gpu: GpuTestDevice,
    pipeline: ForwardPipeline,
    target: world_renderer.ColorTarget,
    width: u32,
    height: u32,

    fn open(width: u32, height: u32) !Rig {
        const gpu = try GpuTestDevice.shared();
        var pipeline = ForwardPipeline.init(
            gpu.device,
            gpu.queue,
            world_renderer.target_format,
            post_pipeline.hdr_format,
            width,
            height,
            .{ .clear_color = clear_color },
        );
        errdefer pipeline.deinit();
        const target = try world_renderer.ColorTarget.create(gpu.device, width, height);
        return .{ .gpu = gpu, .pipeline = pipeline, .target = target, .width = width, .height = height };
    }

    fn deinit(self: *Rig) void {
        self.target.deinit();
        self.pipeline.deinit();
        self.* = undefined;
    }

    /// Give the rig a target of a new size (what a window resize does to it).
    fn retarget(self: *Rig, width: u32, height: u32) !void {
        self.target.deinit();
        self.target = try world_renderer.ColorTarget.create(self.gpu.device, width, height);
        self.width = width;
        self.height = height;
    }

    /// Render `draws` and read the picture back as tightly packed RGBA8.
    /// Caller owns the result.
    fn renderAndRead(self: *Rig, draws: []const DrawCommand, frame: *const shadow_system.ShadowFrameData) ![]u8 {
        self.pipeline.uploadShadowData(frame);
        self.pipeline.render(self.target.view, draws, frame, false);
        return headless.readback(allocator, self.gpu.instance, self.gpu.device, self.gpu.queue, &self.target);
    }
};

/// A mesh and its instances on the GPU, released together.
const Model = struct {
    mesh: forward.MeshBuffer,
    instances: wgpu.WGPUBuffer,
    count: u32,

    fn upload(rig: *Rig, mesh: anytype, instances: []const InstanceData) Model {
        const buffer = rig.pipeline.uploadMesh(mesh);
        const instance_buffer = rig.pipeline.createInstanceBuffer(@intCast(instances.len));
        rig.pipeline.uploadInstances(instance_buffer, instances);
        return .{ .mesh = buffer, .instances = instance_buffer, .count = @intCast(instances.len) };
    }

    fn deinit(self: *Model) void {
        self.mesh.deinit();
        wgpu.wgpuBufferRelease(self.instances);
        self.* = undefined;
    }

    /// A draw of `count` of this model's instances starting at `offset`
    /// (all of them by default).
    fn draw(self: *const Model, options: struct {
        offset: u32 = 0,
        count: ?u32 = null,
        cast_shadows: bool = true,
    }) DrawCommand {
        return .{
            .vertex_buffer = self.mesh.vertex_buffer,
            .vertex_count = self.mesh.vertex_count,
            .index_buffer = self.mesh.index_buffer,
            .index_count = self.mesh.index_count,
            .instance_buffer = self.instances,
            .instance_offset = options.offset,
            .instance_count = options.count orelse self.count,
            .cast_shadows = options.cast_shadows,
        };
    }
};

/// Build the scene from a camera and some lights, upload it, and hand back the
/// data (the caller frees it, and its lights are what the shadow frame is fitted
/// to).
fn uploadScene(
    rig: *Rig,
    camera: *const PerspectiveCamera,
    lights: []const light_mod.Light,
    ambient: f32,
) !scene_mod.SceneData {
    var builder = scene_mod.Scene.init(allocator);
    defer builder.deinit();
    _ = builder.setCamera(camera.camera());
    _ = builder.setAmbient(ambient);
    _ = builder.setScreen(@floatFromInt(rig.width), @floatFromInt(rig.height));
    for (lights) |light| try builder.addLight(light);

    var data = (try builder.build(allocator)) orelse return error.SceneHasNoCamera;
    rig.pipeline.uploadScene(&data);
    return data;
}

/// The shadow frame for this camera and these lights — `SunShadow.none()` when
/// nothing casts, which is what every test that is not about shadows wants.
fn shadowFrame(rig: *const Rig, camera: *const PerspectiveCamera, data: *const scene_mod.SceneData) shadow_system.ShadowFrameData {
    const aspect = @as(f32, @floatFromInt(rig.width)) / @as(f32, @floatFromInt(rig.height));
    const view = camera.viewMatrix();
    const view_proj = zm.mul(view, camera.projectionMatrix(aspect));
    return shadow_system.buildShadowFrame(
        data.gpu_lights[0..data.light_count],
        .{
            .position = camera.position(),
            .forward = shadow_system.viewForward(view),
            .view_proj = view_proj,
            .inv_view_proj = zm.inverse(view_proj),
        },
        constants.SUN_SHADOW_DISTANCE,
        constants.CSM_CASCADE_SIZE,
    );
}

// ─── Reading the picture ────────────────────────────────────────────────────

/// Where `point` lands in the readback image (rows top to bottom), clamped one
/// pixel inside the edge so a 3x3 patch around it is always in frame.
fn pixelOf(rig: *const Rig, camera: *const PerspectiveCamera, point: Vec) struct { x: usize, y: usize } {
    const width_f: f32 = @floatFromInt(rig.width);
    const height_f: f32 = @floatFromInt(rig.height);
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(width_f / height_f));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    return .{
        .x = @intFromFloat(std.math.clamp((ndc_x * 0.5 + 0.5) * width_f, 1.0, width_f - 2.0)),
        .y = @intFromFloat(std.math.clamp((1.0 - (ndc_y * 0.5 + 0.5)) * height_f, 1.0, height_f - 2.0)),
    };
}

/// The RGB of one pixel.
fn rgbAt(pixels: []const u8, rig: *const Rig, x: usize, y: usize) [3]u8 {
    const index = (y * rig.width + x) * 4;
    return .{ pixels[index], pixels[index + 1], pixels[index + 2] };
}

/// The RGB where `point` projects.
fn rgbOf(pixels: []const u8, rig: *const Rig, camera: *const PerspectiveCamera, point: Vec) [3]u8 {
    const at = pixelOf(rig, camera, point);
    return rgbAt(pixels, rig, at.x, at.y);
}

/// Mean Rec.709 luma (0..255) of the 3x3 patch centred where `point` projects.
fn lumaOf(pixels: []const u8, rig: *const Rig, camera: *const PerspectiveCamera, point: Vec) f32 {
    const center = pixelOf(rig, camera, point);
    var total: f32 = 0;
    var samples: f32 = 0;
    var row = center.y - 1;
    while (row <= center.y + 1) : (row += 1) {
        var column = center.x - 1;
        while (column <= center.x + 1) : (column += 1) {
            const rgb = rgbAt(pixels, rig, column, row);
            total += 0.2126 * @as(f32, @floatFromInt(rgb[0])) +
                0.7152 * @as(f32, @floatFromInt(rgb[1])) +
                0.0722 * @as(f32, @floatFromInt(rgb[2]));
            samples += 1;
        }
    }
    return total / samples;
}

/// Whether this pixel is the background the frame was cleared to.
fn isClear(rgb: [3]u8) bool {
    for (rgb, clear_bytes) |channel, want| {
        const difference = @as(i32, channel) - @as(i32, want);
        if (@abs(difference) > clear_slack) return false;
    }
    return true;
}

/// The share of the picture that is NOT the background — "how much of the frame
/// did the geometry cover".
fn coveredFraction(pixels: []const u8, rig: *const Rig) f32 {
    var covered: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (!isClear(.{ pixels[index], pixels[index + 1], pixels[index + 2] })) covered += 1;
    }
    return @as(f32, @floatFromInt(covered)) / @as(f32, @floatFromInt(rig.width * rig.height));
}

/// The camera these tests look through: a 1 m cube at the origin, whole, in the
/// middle of the frame.
fn frontCamera(distance: f32) PerspectiveCamera {
    return .{
        .pos = math.vec3(0, 0, distance),
        .target = math.vec3_zero,
        .up = math.vec3_up,
        .fov_y = math.toRadians(60.0),
        .near = 0.1,
        .far = 100.0,
    };
}

/// A sun over the shoulder of `frontCamera`, so the face towards the camera is
/// the lit one.
fn frontSun(cast_shadows: bool) directional_mod.DirectionalLight {
    return .{
        .direction = math.vec3(-0.3, -0.4, -1.0),
        .color = math.vec3(1, 1, 1),
        .intensity = 3.0,
        .cast_shadows = cast_shadows,
    };
}

// ─── The tests ──────────────────────────────────────────────────────────────

test "an empty frame is the clear colour, every pixel of it" {
    var rig = try Rig.open(64, 64);
    defer rig.deinit();

    const camera = frontCamera(2.5);
    var sun = frontSun(false);
    var lights = [_]light_mod.Light{sun.light()};
    var data = try uploadScene(&rig, &camera, &lights, 0.1);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);

    const pixels = try rig.renderAndRead(&.{}, &frame);
    defer allocator.free(pixels);

    // Every pixel, not a sample: a pass that cleared only part of the target
    // (a stale viewport, a half-sized depth buffer) is exactly the bug this
    // catches, and it never shows up in the middle of the frame.
    try expectEqual(@as(usize, 64 * 64 * 4), pixels.len);
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const rgb = [3]u8{ pixels[index], pixels[index + 1], pixels[index + 2] };
        if (isClear(rgb)) continue;
        std.debug.print(
            "pixel {d} is {d},{d},{d}, not the clear colour {d},{d},{d}\n",
            .{ index / 4, rgb[0], rgb[1], rgb[2], clear_bytes[0], clear_bytes[1], clear_bytes[2] },
        );
        return error.FrameNotCleared;
    }
    try expectEqual(@as(f32, 0.0), coveredFraction(pixels, &rig));
}

test "a red cube lands where the camera is pointing, lit and red" {
    var rig = try Rig.open(96, 96);
    defer rig.deinit();

    const camera = frontCamera(2.5);
    var sun = frontSun(false);
    var lights = [_]light_mod.Light{sun.light()};
    var data = try uploadScene(&rig, &camera, &lights, 0.05);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);

    var mesh = try cube_mod.cube(allocator);
    defer mesh.deinit();
    var model = Model.upload(&rig, &mesh, &.{
        InstanceData.fromMatrix(zm.identity(), .{ .albedo = math.vec4(0.8, 0.05, 0.05, 1) }),
    });
    defer model.deinit();

    const pixels = try rig.renderAndRead(&.{model.draw(.{})}, &frame);
    defer allocator.free(pixels);

    // The middle of the frame is the cube's front face: lit, and RED — which is
    // the instance's own albedo arriving in the shader, not just any geometry.
    const front = rgbOf(pixels, &rig, &camera, math.vec3(0, 0, 0.5));
    try expect(!isClear(front));
    try expect(front[0] > 90);
    try expect(front[0] > front[1] + 40);
    try expect(front[0] > front[2] + 40);

    // The corners are background: a 1 m cube at 2.5 m through a 60 degrees lens
    // does not fill the frame…
    try expect(isClear(rgbAt(pixels, &rig, 1, 1)));
    try expect(isClear(rgbAt(pixels, &rig, rig.width - 2, rig.height - 2)));

    // …and it covers about a fifth of it: 0.191 measured, and the bounds are
    // wide enough for a driver's rasterisation and narrow enough to fail the
    // two ways this goes wrong — geometry that missed the camera covers 0, and
    // a broken projection covers the lot.
    const covered = coveredFraction(pixels, &rig);
    try expect(covered > 0.10);
    try expect(covered < 0.35);
}

test "three instances draw three cubes; an offset picks one of them" {
    var rig = try Rig.open(128, 96);
    defer rig.deinit();

    const camera = frontCamera(5.0);
    var sun = frontSun(false);
    var lights = [_]light_mod.Light{sun.light()};
    var data = try uploadScene(&rig, &camera, &lights, 0.05);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);

    const spacing: f32 = 1.4;
    var mesh = try cube_mod.cube(allocator);
    defer mesh.deinit();
    var model = Model.upload(&rig, &mesh, &.{
        InstanceData.fromMatrix(zm.translation(-spacing, 0, 0), .{}),
        InstanceData.fromMatrix(zm.identity(), .{}),
        InstanceData.fromMatrix(zm.translation(spacing, 0, 0), .{}),
    });
    defer model.deinit();

    const left = math.vec3(-spacing, 0, 0.5);
    const middle = math.vec3(0, 0, 0.5);
    const right = math.vec3(spacing, 0, 0.5);
    const gap = math.vec3(-spacing * 0.5, 0, 0.5);

    {
        const pixels = try rig.renderAndRead(&.{model.draw(.{})}, &frame);
        defer allocator.free(pixels);
        // Three cubes, three places, and background in the gap between them —
        // one instance drawn three times over would pass "something rendered"
        // and fail this.
        try expect(!isClear(rgbOf(pixels, &rig, &camera, left)));
        try expect(!isClear(rgbOf(pixels, &rig, &camera, middle)));
        try expect(!isClear(rgbOf(pixels, &rig, &camera, right)));
        try expect(isClear(rgbOf(pixels, &rig, &camera, gap)));
    }

    {
        // One instance, taken from the far end of the same buffer: only the
        // right-hand cube is in the picture now.
        const pixels = try rig.renderAndRead(&.{model.draw(.{ .offset = 2, .count = 1 })}, &frame);
        defer allocator.free(pixels);
        try expect(!isClear(rgbOf(pixels, &rig, &camera, right)));
        try expect(isClear(rgbOf(pixels, &rig, &camera, left)));
        try expect(isClear(rgbOf(pixels, &rig, &camera, middle)));
    }
}

test "a light past the initial buffer capacity still lights the cube" {
    var rig = try Rig.open(64, 64);
    defer rig.deinit();

    // `INITIAL_LIGHT_CAPACITY` dark lights and one red one AFTER them: the red
    // light only reaches the shader if the storage buffer grew and the whole
    // array was re-uploaded, so a red pixel is the growth path working
    // end to end rather than a capacity number agreeing with itself.
    const dark_count = constants.INITIAL_LIGHT_CAPACITY + 3;
    var points: [dark_count + 1]point_mod.PointLight = undefined;
    var lights: [points.len]light_mod.Light = undefined;
    for (0..dark_count) |index| {
        points[index] = .{
            .position = math.vec3(0, 0, 1.5),
            .color = math.vec3(1, 1, 1),
            .intensity = 0.0,
            .range = 8.0,
            .cast_shadows = false,
        };
        lights[index] = points[index].light();
    }
    points[dark_count] = .{
        .position = math.vec3(0, 0, 1.5),
        .color = math.vec3(1, 0, 0),
        .intensity = 12.0,
        .range = 8.0,
        .cast_shadows = false,
    };
    lights[dark_count] = points[dark_count].light();

    try expectEqual(constants.INITIAL_LIGHT_CAPACITY, rig.pipeline.light_buffer_capacity);
    const camera = frontCamera(2.5);
    var data = try uploadScene(&rig, &camera, &lights, 0.0);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);
    try expect(rig.pipeline.light_buffer_capacity >= lights.len);
    try expectEqual(@as(u32, lights.len), data.light_count);

    var mesh = try cube_mod.cube(allocator);
    defer mesh.deinit();
    var model = Model.upload(&rig, &mesh, &.{
        InstanceData.fromMatrix(zm.identity(), .{ .albedo = math.vec4(1, 1, 1, 1) }),
    });
    defer model.deinit();

    const pixels = try rig.renderAndRead(&.{model.draw(.{})}, &frame);
    defer allocator.free(pixels);

    // Ambient is zero and every other light is off, so the only reason this
    // white cube is anything but black is light number 20.
    //
    // ⚠ This test was black for a different reason first: a POINT light one
    // metre from the camera was assigned to no cluster at all, because
    // `cluster.sliceDepthRange` started slice 0 at `effective_near` (9.6 m)
    // while `depthToSlice` and the shader put every nearer fragment INTO slice
    // 0. Nothing rendered a point light in the whole suite, so nobody knew
    // (`gpu/cluster_tests.zig` -> "the near catch-all").
    const front = rgbOf(pixels, &rig, &camera, math.vec3(0, 0, 0.5));
    try expect(front[0] > 80);
    try expect(front[0] > front[1] + 40);
    try expect(front[0] > front[2] + 40);
}

test "resize repaints the whole picture at the new size" {
    var rig = try Rig.open(64, 64);
    defer rig.deinit();

    rig.pipeline.resize(128, 96);
    try expectEqual(@as(u32, 128), rig.pipeline.width);
    try expectEqual(@as(u32, 96), rig.pipeline.height);
    // Zero is not a size; the old one stands.
    rig.pipeline.resize(0, 0);
    try expectEqual(@as(u32, 128), rig.pipeline.width);
    try expectEqual(@as(u32, 96), rig.pipeline.height);

    try rig.retarget(128, 96);
    const camera = frontCamera(2.5);
    var sun = frontSun(false);
    var lights = [_]light_mod.Light{sun.light()};
    var data = try uploadScene(&rig, &camera, &lights, 0.05);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);

    var mesh = try cube_mod.cube(allocator);
    defer mesh.deinit();
    var model = Model.upload(&rig, &mesh, &.{InstanceData.identity()});
    defer model.deinit();

    const pixels = try rig.renderAndRead(&.{model.draw(.{})}, &frame);
    defer allocator.free(pixels);

    // A pipeline that kept its old 64x64 depth buffer draws into the top-left
    // corner and leaves the rest of the texture as it was created — all zeroes,
    // which is neither the clear colour nor the cube. So: the far corners are
    // the CLEAR colour (they were painted this frame), and the cube is in the
    // middle of the NEW frame, not a quarter of the way across it.
    try expectEqual(@as(usize, 128 * 96 * 4), pixels.len);
    try expect(isClear(rgbAt(pixels, &rig, 126, 94)));
    try expect(isClear(rgbAt(pixels, &rig, 126, 4)));
    try expect(isClear(rgbAt(pixels, &rig, 4, 94)));
    try expect(!isClear(rgbOf(pixels, &rig, &camera, math.vec3(0, 0, 0.5))));
}

test "the sun's shadow darkens the ground under the cube" {
    var rig = try Rig.open(240, 180);
    defer rig.deinit();

    // A 45 degrees sun towards -Z maps a cube spanning y in [0, 1] onto ground
    // z in [-1.5, -0.5], the same geometry `gpu/shadow_render_tests.zig` uses.
    var sun = directional_mod.DirectionalLight{
        .direction = math.normalize3(math.vec3(0, -1, -1)),
        .color = math.vec3(1, 1, 1),
        .intensity = 3.0,
        .cast_shadows = true,
    };
    var lights = [_]light_mod.Light{sun.light()};
    // Off to the +X side, so neither probe hides behind the cube.
    const camera = PerspectiveCamera{
        .pos = math.vec3(7, 5, 4),
        .target = math.vec3(0, 0, -1),
        .up = math.vec3_up,
        .fov_y = math.toRadians(50.0),
        .near = 0.1,
        .far = 100.0,
    };
    var data = try uploadScene(&rig, &camera, &lights, 0.05);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);
    try expect(frame.has_directional);

    var ground_mesh = try plane_mod.plane(allocator, 12.0);
    defer ground_mesh.deinit();
    var ground = Model.upload(&rig, &ground_mesh, &.{InstanceData.identity()});
    defer ground.deinit();

    var cube_mesh = try cube_mod.cube(allocator);
    defer cube_mesh.deinit();
    var cube = Model.upload(&rig, &cube_mesh, &.{
        InstanceData.fromMatrix(zm.translation(0, 0.5, 0), .{}),
    });
    defer cube.deinit();

    const draws = [_]DrawCommand{
        ground.draw(.{ .cast_shadows = false }),
        cube.draw(.{}),
    };
    const pixels = try rig.renderAndRead(&draws, &frame);
    defer allocator.free(pixels);

    // Ground under the cube against open ground the same distance away: same
    // material, same light, same distance from the camera — the only difference
    // is the shadow map.
    const shadowed = lumaOf(pixels, &rig, &camera, math.vec3(0, 0, -1.0));
    const lit = lumaOf(pixels, &rig, &camera, math.vec3(2.5, 0, -1.0));
    std.debug.print("shadow probe {d:.1}, open ground {d:.1}\n", .{ shadowed, lit });
    try expect(lit > 20.0); // the ground is lit at all…
    try expect(shadowed < lit * 0.75); // …and the shadow is a real darkening.

    // …and the cube itself is still in front of both, lit from above.
    try expect(lumaOf(pixels, &rig, &camera, math.vec3(0, 1.0, 0)) > shadowed);
}

test "init compiles only the pbr variants every frame needs; HDR and skinned wait for their first frame" {
    // Each pipeline built from `pbr.wgsl` is a full shader compile, and in a
    // browser the first seconds of a web game wait on them (the web gate's
    // real-time check measured 50 -> 42 steps a second when the shader grew).
    // A scene without post-processing or a skinned mesh needs the four LDR
    // main variants; the four HDR ones, and the skinned pair, come with the
    // first frame that draws through them. On Direct3D 12 those four wait too
    // (`lit_ahead.zig`).
    const gpu = try GpuTestDevice.shared();
    var pipeline = ForwardPipeline.init(gpu.device, gpu.queue, world_renderer.target_format, post_pipeline.hdr_format, 64, 64, .{});
    defer pipeline.deinit();
    try std.testing.expectEqual(@as(u32, if (pipeline.sparing) 0 else 4), pipeline.lit.built);
    pipeline.ensureLitSet(true, false);
    pipeline.ensureLitSet(true, true);
    try std.testing.expectEqual(@as(u32, 8), pipeline.lit.built);
    pipeline.ensureLit(.{ .toon = true, .skinned = true });
    pipeline.ensureLit(.{ .toon = true, .skinned = true, .hdr = true });
    try std.testing.expectEqual(@as(u32, 10), pipeline.lit.built);
    // Not warmed up, so a draw without a toon material goes through those too.
    try std.testing.expect(pipeline.litVariant(.{ .vertex_buffer = null, .vertex_count = 0, .index_buffer = null, .index_count = 0, .instance_buffer = null, .instance_offset = 0, .instance_count = 0, .toon = false }, false).toon);
    // The same rule for FXAA's pass: nothing until a frame asks for it.
    var post = post_pipeline.PostPipeline.init(gpu.device, gpu.queue, world_renderer.target_format);
    defer post.deinit();
    try std.testing.expect(post.fxaa_pipeline == null);
}

/// What one scope says to `answer`, as wgpu-native and a browser call it.
fn say(answer: *forward.ShaderAnswer, kind: wgpu.WGPUErrorType, words: []const u8) void {
    forward.ShaderAnswer.hear(wgpu.WGPUPopErrorScopeStatus_Success, kind, .{ .data = words.ptr, .length = words.len }, @ptrCast(answer), null);
}

test "what is said of a shader is known when every scope has answered, and its first words are kept" {
    const answer = try forward.ShaderAnswer.create(std.testing.allocator);
    defer answer.release();
    answer.due = 3;
    say(answer, wgpu.WGPUErrorType_NoError, "");
    try std.testing.expectEqual(@as(?[]const u8, null), answer.problem());
    say(answer, wgpu.WGPUErrorType_Validation, "the compiler's");
    try std.testing.expect(!answer.isIn());
    say(answer, wgpu.WGPUErrorType_Internal, "the driver's");
    try std.testing.expect(answer.isIn());
    try std.testing.expectEqualStrings("the compiler's", answer.problem().?);
}

test "an answer about a shader that nobody waits for any more has a place to go to, and frees it" {
    const answer = try forward.ShaderAnswer.create(std.testing.allocator);
    answer.due = 2;
    // The game's renderer is gone, or the file has changed.
    answer.release();
    say(answer, wgpu.WGPUErrorType_Validation, "a longer message than the few words that were on the stack");
    // The last one: the test's allocator tells of a place that is never freed, or twice.
    say(answer, wgpu.WGPUErrorType_NoError, "");
}

test "a pipeline cycle gives the shared device back" {
    // These tests build a `ForwardPipeline` on the device the whole binary
    // shares, and a pipeline owns three depth textures — the cascade map, the
    // point-shadow cube array and the depth buffer. `deinit` used to DESTROY
    // them without RELEASING them, which is what took `zig build test:all` down
    // (docs/TESTING.md); with a device per test that
    // was invisible here, because the whole device went away afterwards.
    // Sharing one makes it this file's business, so this file asserts it.
    const gpu = try GpuTestDevice.shared();
    const cycles: usize = 4;

    // One whole cycle first: shader modules and bind-group layouts are built
    // once per process, and that growth is not a leak.
    {
        var warm = ForwardPipeline.init(gpu.device, gpu.queue, world_renderer.target_format, post_pipeline.hdr_format, 256, 256, .{});
        warm.deinit();
    }
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..cycles) |_| {
        var pipeline = ForwardPipeline.init(gpu.device, gpu.queue, world_renderer.target_format, post_pipeline.hdr_format, 256, 256, .{});
        pipeline.resize(320, 200);
        pipeline.deinit();
    }
    try guard.expectFlat("four ForwardPipeline cycles");
}

test "a rendered frame gives the shared device back too" {
    // The rig above is a pipeline AND a colour target AND a mesh AND an
    // instance buffer per test; the census only stays flat if every one of
    // them is released. (Mutation check: drop `model.deinit()` from
    // `renderCycle` and this fails with "+2 buffers" on the first cycle.)
    const gpu = try GpuTestDevice.shared();
    try renderCycle();
    const guard = headless.CensusGuard.take(gpu.instance);
    for (0..3) |_| try renderCycle();
    try guard.expectFlat("three rendered frames");
}

/// Open a rig, draw one cube, read it back, close everything.
fn renderCycle() !void {
    var rig = try Rig.open(64, 64);
    defer rig.deinit();
    const camera = frontCamera(2.5);
    var sun = frontSun(false);
    var lights = [_]light_mod.Light{sun.light()};
    var data = try uploadScene(&rig, &camera, &lights, 0.05);
    defer data.deinit();
    const frame = shadowFrame(&rig, &camera, &data);
    var mesh = try cube_mod.cube(allocator);
    defer mesh.deinit();
    var model = Model.upload(&rig, &mesh, &.{InstanceData.identity()});
    defer model.deinit();
    const pixels = try rig.renderAndRead(&.{model.draw(.{})}, &frame);
    defer allocator.free(pixels);
}

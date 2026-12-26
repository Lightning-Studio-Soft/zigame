//! **Phase 22, "Stylized rendering and capture", as a headless scenario**
//! (docs/RENDERING.md → "Toon shading",
//! "Outlines", "Anime face shading", "Capture"). Three promises, each a
//! number:
//!
//! 1. A skinned character (`assets/toon_fixtures.zig`'s humanoid, mid-`Wave`)
//!    rendered with a toon material, an inverted-hull outline whose width
//!    follows the vertex colour's alpha, and SDF face shading on its head, at
//!    1920x1080, looks like the recorded `tests/render/gate22_toon.png` at the
//!    one tolerance every picture has (`gpu/reference_picture.zig`): room for
//!    another GPU's rasterisation, none for a missing band, a lost outline or a
//!    face lit from the wrong side.
//! 2. The same scene with every new feature switched off draws
//!    what it draws with none of them there, and looks like the recorded
//!    `gate22_plain.png`: the plain PBR picture from before Phase 22.
//!    Both pictures are recorded a second time as 1.0 drew them
//!    (`gate22_toon_1_0.png`, `gate22_plain_1_0.png`), and a project from 1.0
//!    still looks like those.
//! 3. A 4K (3840x2160) capture of a two-second replay writes 120 frames,
//!    `frame_00001.png` … `frame_00120.png`, and every frame's state digest
//!    equals the one the recording holds for that frame.
//!
//! Until the pieces exist the guarded steps fail with a named error (never a
//! skip): `error.GateNotImplemented` is what this file said on the commit that
//! introduced it. Needs a GPU.
const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const render_test_support = @import("render_test_support.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");
const png = @import("../image/png.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const harness = @import("../harness/harness.zig");
const reference_picture = @import("reference_picture.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// The reference's size: a full HD frame, never scaled down.
const reference_width: u32 = 1920;
const reference_height: u32 = 1080;

/// The capture's size: 4K.
const capture_width: u32 = 3840;
const capture_height: u32 = 2160;

/// Two seconds at the fixed step.
const capture_frames: u32 = 120;

/// Whether every door the stylized render needs exists yet.
const stylized_ready = @hasDecl(components, "Outline") and @hasDecl(components, "FaceShading") and @hasField(components.MaterialComponent, "model");
/// Whether the capture op exists yet.
const capture_ready = @hasDecl(api.Ops, "capture");

/// A temp "project" holding the humanoid and its face-shadow map, with its
/// absolute root.
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const humanoid = try toon_fixtures.humanoidGlb(allocator);
        defer allocator.free(humanoid);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/humanoid.glb", .data = humanoid });
        const face = try toon_fixtures.faceShadowPng(allocator, 128);
        defer allocator.free(face);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face_shadow.png", .data = face });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

/// The character seen from the front, a little above eye level.
fn characterCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0.3, 1.5, 3.4), math.vec3(0, 1.0, 0));
}

/// The animator every part of the character shares: a quarter into `Wave`,
/// frozen, so the right arm is swung 75° out to its side (a little below
/// level) and nothing depends on a clock.
fn waveAnimator() components.Animator {
    var animator = components.Animator{ .speed = 1, .playing = false, .loop = true, .time = 0.25 };
    animator.setClip("Wave");
    return animator;
}

/// One part of the character: a mesh node of the humanoid, animated.
fn addPart(world: *World, name: []const u8, node: []const u8) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, Transform.ident);
    var renderer = components.MeshRenderer{};
    var reference_buffer: [64]u8 = undefined;
    const reference = try std.fmt.bufPrint(&reference_buffer, "assets/humanoid.glb#{s}", .{node});
    renderer.setMesh(reference);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.Animator, waveAnimator());
    return entity;
}

/// What the gate scene's character wears.
const Look = enum { plain, switched_off, stylized };

/// The gate scene: a ground, a sun from the front right and above, the
/// humanoid's body and head. `stylized` adds the toon material, the outline
/// and the face shading, `switched_off` the outline and the face shading with
/// their switches off, and `plain` neither: plain PBR.
fn characterWorld(world: *World, look: Look) !void {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, Transform.ident);
    var ground_renderer = components.MeshRenderer{};
    ground_renderer.setMesh("plane");
    ground_renderer.setMaterial("ground");
    try world.setComponent(ground, components.MeshRenderer, ground_renderer);

    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(0.5, -0.8, -0.6))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });

    const body = try addPart(world, "Body", toon_fixtures.body_node);
    const head = try addPart(world, "Head", toon_fixtures.head_node);
    if (look == .plain) return;
    if (look == .switched_off) {
        for ([_]Entity{ body, head }) |part| {
            try world.setComponent(part, components.Outline, .{ .enabled = false, .width = 3, .vertex_alpha_width = true });
            var off = components.FaceShading{ .enabled = false };
            off.setTexture("assets/face_shadow.png");
            try world.setComponent(part, components.FaceShading, off);
        }
        return;
    }
    if (stylized_ready) {
        // A blue coat and a skin-toned head (the fixture's own palette), so
        // the bands and the tint read against a colour, not on white.
        var body_material = components.MaterialComponent{ .model = .toon, .toon_bands = 2, .base_color = .{ 0.2, 0.4, 0.9, 1 }, .rim_width = 0.3, .rim_color = .{ 1.0, 0.9, 0.7, 1 }, .specular_size = 0.15 };
        body_material.shadow_tint = .{ 0.45, 0.4, 0.65, 1 };
        try world.setComponent(body, components.MaterialComponent, body_material);
        var head_material = components.MaterialComponent{ .model = .toon, .toon_bands = 1, .base_color = .{ 0.95, 0.8, 0.7, 1 } };
        head_material.shadow_tint = .{ 0.7, 0.5, 0.5, 1 };
        try world.setComponent(head, components.MaterialComponent, head_material);
        try world.setComponent(body, components.Outline, .{ .width = 3, .vertex_alpha_width = true });
        try world.setComponent(head, components.Outline, .{ .width = 3 });
        var face = components.FaceShading{};
        face.setTexture("assets/face_shadow.png");
        try world.setComponent(head, components.FaceShading, face);
    }
}

/// Whose project the scene is in: a new one, or one from 1.0 that has turned nothing on (docs/PROJECT_FORMAT.md → "Behaviour").
const Begun = enum { new, from_1_0 };

fn renderCharacter(device: *headless.HeadlessDevice, root: []const u8, look: Look, size: [2]u32) ![]u8 {
    return renderCharacterIn(.new, device, root, look, size);
}

fn renderCharacterIn(begun: Begun, device: *headless.HeadlessDevice, root: []const u8, look: Look, size: [2]u32) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    world.shadows_meet_casters = begun == .new;
    world.glass_lets_light_in = begun == .new;
    try characterWorld(&world, look);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = characterCamera();
    return headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size[0], size[1], 0, null);
}

test "gate 22: the humanoid, toon + outline + face shading at 1920x1080, looks like its recorded picture" {
    const device = try headless.sharedDevice();
    if (!stylized_ready) return error.GateNotImplemented;
    var assets = try AssetDir.init();
    defer assets.deinit();
    const pixels = try renderCharacter(device, assets.root(), .stylized, .{ reference_width, reference_height });
    defer allocator.free(pixels);
    try reference_picture.expect(.render, "gate22_toon", .{ .pixels = pixels, .width = reference_width, .height = reference_height });
}

test "gate 22: in a project from 1.0 the character and its shadow look as 1.0 drew them" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const large = [2]u32{ reference_width, reference_height };
    const toon = try renderCharacterIn(.from_1_0, device, assets.root(), .stylized, large);
    defer allocator.free(toon);
    try reference_picture.expect(.render, "gate22_toon_1_0", .{ .pixels = toon, .width = large[0], .height = large[1] });
    const small = [2]u32{ 480, 270 };
    const plain = try renderCharacterIn(.from_1_0, device, assets.root(), .plain, small);
    defer allocator.free(plain);
    try reference_picture.expect(.render, "gate22_plain_1_0", .{ .pixels = plain, .width = small[0], .height = small[1] });
    // The premise: a new project's are other pictures.
    const new = try renderCharacter(device, assets.root(), .plain, small);
    defer allocator.free(new);
    try std.testing.expect(render_test_support.differingBytes(plain, new) > 200);
}

test "gate 22: every new feature switched off draws what none of them draws, the plain picture" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const size = [2]u32{ 480, 270 };
    const without = try renderCharacter(device, assets.root(), .plain, size);
    defer allocator.free(without);
    const off = try renderCharacter(device, assets.root(), .switched_off, size);
    defer allocator.free(off);
    try reference_picture.expectSame(without, off);
    try reference_picture.expect(.render, "gate22_plain", .{ .pixels = without, .width = size[0], .height = size[1] });
    // The premise: switched on, they change it.
    const on = try renderCharacter(device, assets.root(), .stylized, size);
    defer allocator.free(on);
    try std.testing.expect(render_test_support.differingBytes(without, on) > 1000);
}

/// A project (the empty template) with a spinning toon cube, its default
/// scene saved with the cube in it.
const CaptureProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !CaptureProject {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "gate22" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "gate22", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *CaptureProject) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Open a session on the project with the default scene loaded.
    fn open(self: *CaptureProject) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return session;
    }
};

/// Put a spinning cube into the open scene and save it.
fn addSpinningCube(session: *Session) !void {
    const cube = try session.world.createNamedEntity("Spinner");
    try session.world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    renderer.setMaterial("orange");
    try session.world.setComponent(cube, components.MeshRenderer, renderer);
    try session.world.setComponent(cube, components.Spinner, .{ .degrees_per_second = 90 });
    if (stylized_ready) {
        try session.world.setComponent(cube, components.MaterialComponent, .{ .model = .toon, .toon_bands = 2 });
        try session.world.setComponent(cube, components.Outline, .{ .width = 4 });
    }
    try session.ops().saveScene("scenes/main.json");
}

/// Record `capture_frames` frames of play from the scene as saved, one digest
/// per frame, into `replays/two_seconds.replay`.
fn recordTwoSeconds(session: *Session, digests: []u64) !void {
    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .seed = session.project.manifest().seed orelse 0, .step = 1.0 / 60.0 });
    defer recording.deinit();
    try session.ops().setPlayState(.playing);
    for (0..capture_frames) |frame| {
        digests[frame] = session.stateDigest();
        try recording.addDigest(@intCast(frame), digests[frame]);
        try session.ops().step(1);
    }
    try session.ops().setPlayState(.stopped);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    const replays = try std.fs.path.join(allocator, &.{ session.project.root, "replays" });
    defer allocator.free(replays);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, replays);
    const path = try std.fs.path.join(allocator, &.{ replays, "two_seconds.replay" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
}

test "gate 22: a 4K capture of a two-second replay writes 120 frames whose digests equal the recording's" {
    const device = try headless.sharedDevice();
    if (!capture_ready) return error.GateNotImplemented;
    var project = try CaptureProject.init();
    defer project.deinit();
    const session = try project.open();
    defer session.deinit();
    try addSpinningCube(session);
    var recorded: [capture_frames]u64 = undefined;
    try recordTwoSeconds(session, &recorded);

    var renderer = try headless.SessionRenderer.initOn(allocator, device, session.project.root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    if (capture_ready) {
        const result = try session.ops().capture(allocator, .{
            .out = "captures/two_seconds",
            .replay = "replays/two_seconds.replay",
            .width = capture_width,
            .height = capture_height,
            .fps = 60,
            .video = false,
        });
        defer Session.freeCaptureResult(allocator, result);
        try std.testing.expectEqual(capture_frames, result.frames);
        try std.testing.expectEqual(@as(?u64, null), result.diverged_frame);
        try std.testing.expectEqual(@as(usize, capture_frames), result.digests.len);
        for (recorded, result.digests) |want, got| try std.testing.expectEqual(want, got);
        // The files, first and last, at the stated size.
        for ([_]u32{ 1, capture_frames }) |frame| {
            var name_buffer: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "captures/two_seconds/frame_{d:0>5}.png", .{frame});
            const path = try std.fs.path.join(allocator, &.{ session.project.root, name });
            defer allocator.free(path);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(128 * 1024 * 1024));
            defer allocator.free(bytes);
            var image = try png.decode(allocator, bytes);
            defer image.deinit(allocator);
            try std.testing.expectEqual(capture_width, image.width);
            try std.testing.expectEqual(capture_height, image.height);
        }
        // Every frame in between exists too.
        var count: u32 = 0;
        const folder = try std.fs.path.join(allocator, &.{ session.project.root, "captures", "two_seconds" });
        defer allocator.free(folder);
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, folder, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var iterator = dir.iterate();
        while (try iterator.next(std.testing.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, "frame_") and std.mem.endsWith(u8, entry.name, ".png")) count += 1;
        }
        try std.testing.expectEqual(capture_frames, count);
        if (builtin.os.tag == .windows) std.debug.print("\n[gate22] {d} frames of {d}x{d} in {s}\n", .{ count, capture_width, capture_height, folder });
    }
}

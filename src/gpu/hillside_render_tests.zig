//! **The hillside, drawn** (docs/PROCGEN.md → "A volume set into a height map"):
//! `ops/hillside_fixture.zig` seen from the meadow, at both mouths, in the passage
//! and the hall. Under a sky of its own colour not a pixel of it shows where ground
//! or rock should be: in the passage, where no opening is in sight, or under the
//! edge of the hill from outside.
//!
//! `ZIGAME_HILLSIDE_PNG_DIR=<folder>` draws it dressed (grass, rock, trees, a
//! morning sky) from more places and writes the pictures there;
//! `ZIGAME_HILLSIDE_DIR=<new folder>` makes the dressed hillside a project there,
//! for `zigame bench`, `screenshot` or the editor. Needs a GPU (a headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const small_copies = @import("small_copies_render_tests.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const hillside = @import("../ops/hillside_fixture.zig");
const rock_face = @import("../ops/climb_voxel_fixture.zig");

const allocator = std.testing.allocator;
const Camera = world_renderer.EntityCamera;

/// One look at it.
const Look = struct {
    name: []const u8,
    eye: [3]f32,
    target: [3]f32,
    /// Under the hill: where a lamp hangs and how bright it is, and how much of the
    /// sky's soft light comes there. It is lowered as a game's script would lower it.
    lamp: ?[3]f32 = null,
    bright: f32 = 16,
    soft: f32 = 1,
};

fn cameraAt(look: Look) Camera {
    var camera = Camera.lookingAt(math.vec3(look.eye[0], look.eye[1], look.eye[2]), math.vec3(look.target[0], look.target[1], look.target[2]));
    camera.near = 0.05;
    camera.far = 4000;
    return camera;
}

/// The hillside with a renderer to look at it.
const Drawn = struct {
    scene: hillside.Scene,
    renderer: world_renderer.WorldRenderer,

    fn init(self: *Drawn, options: hillside.Options) !void {
        const device = try headless.sharedDevice();
        self.scene = try hillside.Scene.init(allocator, options);
        errdefer self.scene.deinit();
        self.renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        self.renderer.setAssetRoot(self.scene.root);
        self.renderer.chunk_source = &self.scene.session.procgen.registry;
    }

    fn deinit(self: *Drawn) void {
        self.renderer.deinit();
        self.scene.deinit();
    }

    /// The game's camera goes to the eye, everything it wants is built, and it is drawn.
    fn draw(self: *Drawn, look: Look, width: u32, height: u32) ![]u8 {
        return drawnFrom(self.scene.session, &self.renderer, self.scene.camera, look, width, height);
    }
};

fn drawnFrom(session: *ops_mod.Session, renderer: *world_renderer.WorldRenderer, eye: api.Entity, look: Look, width: u32, height: u32) ![]u8 {
    const device = try headless.sharedDevice();
    const camera = cameraAt(look);
    const at = session.world.getComponentMut(eye, components.Transform).?;
    at.position = camera.pos;
    at.rotation = hillside.turnedTo(camera.forward);
    session.flushProcgen(null);
    return headless.renderToPixels(allocator, renderer, device.instance, &session.world, camera.camera(), width, height, 0, null);
}

fn isSky(pixels: []const u8, index: usize) bool {
    const pixel = pixels[index * 4 ..][0..3];
    return pixel[0] > 90 and pixel[2] > 90 and pixel[1] < 40;
}

/// Pixels of sky with ground over them.
fn holesIn(pixels: []const u8, width: usize, height: usize) usize {
    var holes: usize = 0;
    for (0..width) |column| {
        var under = false;
        for (0..height) |row| {
            const sky = isSky(pixels, row * width + column);
            if (!sky) under = true;
            holes += @intFromBool(sky and under);
        }
    }
    return holes;
}

test "hillside_render: no sky shows through the hill, in the passage or where it meets the grass, and its rock is sharp near by" {
    var drawn: Drawn = undefined;
    try drawn.init(.{});
    defer drawn.deinit();
    const world = &drawn.scene.session.world;
    // The sky shows between two trees, whatever is behind them.
    world.removeComponent(drawn.scene.land, components.TerrainScatter);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 1, 0, 1, 1 }, .ambient_intensity = 0, .reflection_intensity = 0 });
    // Where the way bends out of sight of both mouths and of the hole in the roof.
    const looks = [_]Look{
        .{ .name = "passage-north", .eye = .{ 4.4, 2, 49 }, .target = .{ 7.5, 2.8, 61 } },
        .{ .name = "passage-back", .eye = .{ 7.4, 2.9, 60 }, .target = .{ 4.5, 1.9, 50 } },
        .{ .name = "meadow", .eye = .{ -34, 9, -34 }, .target = .{ -14, 1, 4 } },
        .{ .name = "over", .eye = .{ -60, 70, -60 }, .target = .{ -6, 4, 40 } },
        .{ .name = "mouth", .eye = .{ -18.5, 2.4, -3 }, .target = .{ -16, 0.4, 4 } },
        .{ .name = "valley", .eye = .{ 10, 11, 112 }, .target = .{ -2, 3, 84 } },
    };
    const width = 640;
    const height = 360;
    for (looks) |look| {
        const pixels = try drawn.draw(look, width, height);
        defer allocator.free(pixels);
        try keep("check-", look.name, pixels, width, height);
        const holes = holesIn(pixels, width, height);
        if (holes > 0) std.debug.print("{s}: {d} pixels of sky under the hill\n", .{ look.name, holes });
        try std.testing.expectEqual(@as(usize, 0), holes);
    }
    try rockNearBy(&drawn);
}

/// The passage's floor and its wall from near by, and a shallow bowl dug into the
/// turf of a land without rows, whose rim goes from one into the other, in a smooth
/// picture with smooth bumps: no pixel is read from a far too small copy.
fn rockNearBy(drawn: *Drawn) !void {
    // (`height_ground_tests.zig` says why a software GPU cannot tell.)
    if ((try headless.sharedDevice()).software) return;
    const session = drawn.scene.session;
    for ([_][]const u8{ "assets/calm.png", "assets/calm_lean.png" }, [_][]u8{ try small_copies.painted(small_copies.calmColors), try small_copies.painted(small_copies.calmLean) }) |path, bytes| {
        defer allocator.free(bytes);
        try session.project.writeFile(path, bytes);
    }
    const rock = "assets/materials/calm.json";
    try session.project.writeFile(rock, "{\"roughness\":1,\"base_color_texture\":\"assets/calm.png\",\"normal_texture\":\"assets/calm_lean.png\"}");
    session.world.getComponentMut(drawn.scene.land, components.TerrainMaterials).?.materials[1].setMaterial(rock);
    session.world.getComponentMut(drawn.scene.cave, components.TerrainVolume).?.setMaterial(rock);
    const sky = session.world.entitiesWith(components.Environment)[0];
    session.world.getComponentMut(sky, components.Environment).?.sky_color = .{ 1, 1, 1, 1 };
    session.world.getComponentMut(sky, components.Environment).?.ambient_intensity = 1;
    const width = 480;
    var wrong: usize = 0;
    for ([_]Look{
        .{ .name = "rock-floor", .eye = .{ 5.8, 2.6, 54 }, .target = .{ 5.9, 0.4, 54.3 } },
        // Where the picture goes from one side of the rock over to another.
        .{ .name = "rock-wall", .eye = .{ 4.9, 2.4, 54.3 }, .target = .{ 3, 2.6, 55 } },
        .{ .name = "bowl", .eye = .{ -19.5, 3, -2.4 }, .target = .{ -19.8, 0, -3.2 } },
    }) |look| {
        if (std.mem.eql(u8, look.name, "bowl")) {
            const land = drawn.scene.land;
            session.world.getComponentMut(land, components.TerrainMaterials).?.* = .{};
            session.world.getComponentMut(land, components.Terrain).?.setMaterial("assets/calm.png");
            var turf = components.MaterialComponent{ .roughness = 1, .uv_scale = .{ 128, 128, 0, 0 } };
            turf.setNormalTexture("assets/calm_lean.png");
            try session.world.setComponent(land, components.MaterialComponent, turf);
            _ = try procgen_ops.edit(session, .{ .entity = drawn.scene.cave, .op = .dig, .center = .{ -19.8, 2.6, -3.2 }, .radius = 3 });
        }
        const pixels = try drawn.draw(look, width, 320);
        defer allocator.free(pixels);
        try keep("check-", look.name, pixels, width, 320);
        const count = small_copies.standOut(pixels, width, 24);
        if (count > 0) std.debug.print("{s}: {d} pixels stand out\n", .{ look.name, count });
        wrong += count;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

/// With `ZIGAME_HILLSIDE_PNG_DIR` set, a picture is written there to look at.
fn keep(prefix: []const u8, name: []const u8, rgba: []u8, width: u32, height: u32) !void {
    const folder = std.c.getenv("ZIGAME_HILLSIDE_PNG_DIR") orelse return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}{s}.png", .{ std.mem.span(folder), prefix, name });
    for (0..rgba.len / 4) |pixel| rgba[pixel * 4 + 3] = 255;
    const encoded = try png.encodeRgba(allocator, width, height, rgba);
    defer allocator.free(encoded);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded });
    std.debug.print("wrote {s}\n", .{path});
}

const pictures = [_]Look{
    .{ .name = "meadow", .eye = .{ -25, 3.4, -52 }, .target = .{ -13, 8, 6 } },
    .{ .name = "over", .eye = .{ -75, 62, -70 }, .target = .{ -4, 8, 34 } },
    .{ .name = "mouth", .eye = .{ -17.6, 1.7, -8.5 }, .target = .{ -15.8, 1.9, 5 } },
    .{ .name = "join", .eye = .{ -18.6, 1.6, -1.6 }, .target = .{ -15.4, 0.2, 3.4 } },
    .{ .name = "looking-out", .eye = .{ -14.6, 1.5, 14 }, .target = .{ -16, 1.4, 0 }, .soft = 0.25 },
    .{ .name = "hall", .eye = .{ -13.2, 0.9, 21 }, .target = .{ -6.8, 4.2, 33 }, .lamp = .{ -9.6, 2.2, 27.5 }, .bright = 60, .soft = 0.1 },
    .{ .name = "passage", .eye = .{ 4.5, 2.2, 49 }, .target = .{ 7.6, 2.5, 60 }, .lamp = .{ 6, 3.3, 54 }, .bright = 26, .soft = 0.1 },
    .{ .name = "far-mouth", .eye = .{ -9.4, 4.6, 117 }, .target = .{ -3, 5, 86 } },
    .{ .name = "valley", .eye = .{ 46, 24, 150 }, .target = .{ -4, 12, 70 } },
};

const dressed = hillside.Options{ .side = 1025, .dressed = true, .lod_distance = 3 };
const picture_width = 1600;
const picture_height = 900;

/// Dug across the line where the hill's ground ends at the mouth, in the grass and
/// out of the hill's face, and seen from over the path.
const pits = [_]struct { at: [3]f32, radius: f32 }{
    .{ .at = .{ -18.6, 0, 0.6 }, .radius = 1.5 },
    .{ .at = .{ -19.8, 0, -3.2 }, .radius = 1.3 },
    .{ .at = .{ -18.8, 0.2, -5 }, .radius = 1 },
    .{ .at = .{ -20.6, 3.4, 4 }, .radius = 1.3 },
};
const over_the_pits = Look{ .name = "dug", .eye = .{ -14.4, 4.4, -7.6 }, .target = .{ -18.8, 0.4, 0.4 } };

test "hillside_render: the dressed hillside, to look at" {
    if (std.c.getenv("ZIGAME_HILLSIDE_DIR")) |folder| {
        const session = try hillside.open(allocator, std.mem.span(folder), dressed);
        defer session.deinit();
        try session.ops().saveScene("scenes/main.json");
    }
    if (std.c.getenv("ZIGAME_HILLSIDE_PNG_DIR") == null) return;
    var drawn: Drawn = undefined;
    try drawn.init(dressed);
    defer drawn.deinit();
    const session = drawn.scene.session;
    // Somebody in the mouth, for the size of it.
    _ = try session.ops().spawn(.{
        .name = "Figure",
        .components_json =
        \\{"Transform":{"position":[-15.4,-0.12,2.2],"rotation":[0,0.98,0,0.2]},"MeshRenderer":{"mesh":"assets/climber.glb"},"Animator":{"clip":"Idle"}}
        ,
    });
    const lamp = try session.ops().spawn(.{
        .name = "Lamp",
        .components_json =
        \\{"Transform":{},"Light":{"kind":"point","color":[1,0.72,0.42,1],"range":20}}
        ,
    });
    const sky = session.findEntityByName("Sky") orelse return error.NoSky;
    for (pictures ++ .{over_the_pits}, 0..) |look, index| {
        if (index == pictures.len) {
            for (pits) |pit| _ = try procgen_ops.edit(session, .{ .entity = drawn.scene.cave, .op = .dig, .center = pit.at, .radius = pit.radius });
        }
        const hung = look.lamp orelse [3]f32{ 0, -100, 0 };
        session.world.getComponentMut(lamp, components.Transform).?.position = math.vec3(hung[0], hung[1], hung[2]);
        session.world.getComponentMut(lamp, components.LightComponent).?.intensity = look.bright;
        session.world.getComponentMut(sky, components.Environment).?.ambient_intensity = look.soft;
        session.world.getComponentMut(sky, components.Environment).?.reflection_intensity = look.soft;
        const pixels = try drawn.draw(look, picture_width, picture_height);
        defer allocator.free(pixels);
        try keep("", look.name, pixels, picture_width, picture_height);
    }
}

fn writeDressed(to: std.mem.Allocator, project: *const ops_mod.Project) anyerror!void {
    return hillside.write(to, project, dressed);
}

fn spawnDressed(to: std.mem.Allocator, session: *ops_mod.Session) anyerror!api.Entity {
    _ = try hillside.spawnLand(to, session, dressed);
    const cave = try hillside.spawnCave(to, session, dressed);
    try hillside.hangSky(session);
    return cave;
}

test "hillside_render: the climb beside the mouth, to look at" {
    if (std.c.getenv("ZIGAME_HILLSIDE_PNG_DIR") == null) return;
    const device = try headless.sharedDevice();
    var run: rock_face.Run = undefined;
    try run.initAt(allocator, .{ .write = writeDressed, .spawn = spawnDressed, .at = hillside.cave_at });
    defer run.deinit();
    run.measured = false;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(run.root);
    renderer.chunk_source = &run.session.procgen.registry;
    const views = [_]struct { move: usize, look: Look }{
        .{ .move = 15, .look = .{ .name = "climb", .eye = .{ 4.6, 3.1, -3.8 }, .target = .{ -1.6, 2.3, 1.4 } } },
        .{ .move = 25, .look = .{ .name = "climb-ledge", .eye = .{ 4.2, 5.6, -4 }, .target = .{ -1.2, 3.6, 1.6 } } },
    };
    for (views) |view| {
        while (run.driver.move < view.move and run.frames < 60 * 60) try run.step();
        const pixels = try drawnFrom(run.session, &renderer, run.camera, view.look, picture_width, picture_height);
        defer allocator.free(pixels);
        try keep("", view.look.name, pixels, picture_width, picture_height);
    }
}

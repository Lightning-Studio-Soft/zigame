//! **A small project on a real graphics card**, for the tests of what a frame
//! costs and what the card holds: a folder of its own, a session, and a
//! renderer on the device every test shares.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const headless = @import("headless.zig");
const environment = @import("../components/environment.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const fixtures = @import("../assets/fixtures.zig");
const png = @import("../image/png.zig");

const testing = std.testing;
const allocator = std.testing.allocator;

pub const Scene = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    renderer: *headless.SessionRenderer,
    device: *const headless.HeadlessDevice,

    pub fn init() !Scene {
        return of("empty");
    }

    /// The same of any template or example (`project/templates.zig`).
    pub fn of(template: []const u8) !Scene {
        const device = try headless.sharedDevice();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "measured" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template, "Measured", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const renderer = try allocator.create(headless.SessionRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = try .initOn(allocator, device, root);
        session.setRenderer(renderer.renderer());
        return .{ .tmp = tmp, .root = root, .session = session, .renderer = renderer, .device = device };
    }

    /// One of everything that has a texture, a buffer or a pass of its own, in
    /// front of a camera with every effect on. Playing.
    pub fn everything() !Scene {
        var scene: Scene = try .init();
        errdefer scene.deinit();
        const picture = try checkered(64);
        defer allocator.free(picture);
        try scene.write("assets/tile.png", picture);
        const cube = try fixtures.cubeGlb(allocator);
        defer allocator.free(cube);
        try scene.write("assets/crate.glb", cube);
        try scene.write("assets/warm.cube", "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n");
        // Large enough to have levels that come and go.
        const large = try checkered(256);
        defer allocator.free(large);
        try scene.write("assets/cliff.png", large);
        const face = try anim_fixtures.morphGlb(allocator);
        defer allocator.free(face);
        try scene.write("assets/face.glb", face);

        const parts = [_]struct { []const u8, []const u8 }{
            .{ "Tiles", "{\"Transform\":{\"scale\":[9,1,9]},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/tile.png\",\"normal_texture\":\"assets/tile.png\",\"roughness\":0.1}}" },
            .{ "Crate", "{\"Transform\":{\"position\":[1,1,0]},\"MeshRenderer\":{\"mesh\":\"assets/crate.glb\"}}" },
            .{ "Window", "{\"Transform\":{\"position\":[0,1,1]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"white\"},\"Material\":{\"transmission\":1,\"thickness\":0.5}}" },
            .{ "Badge", "{\"Transform\":{\"position\":[-1,1,0]},\"Sprite\":{\"texture\":\"assets/tile.png\"}}" },
            .{ "Stain", "{\"Transform\":{},\"Decal\":{\"texture\":\"assets/tile.png\",\"size\":[2,2,2]}}" },
            .{ "Sticker", "{\"Transform\":{\"position\":[0.5,0,0]},\"Decal\":{\"texture\":\"assets/tile.png\",\"size\":[2,2,2],\"lit\":true}}" },
            .{ "Cobbles", "{\"Transform\":{\"position\":[-2,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/cliff.png\",\"height_texture\":\"assets/tile.png\",\"depth\":0.05},\"SurfaceWear\":{\"dirt\":0.5,\"mask_texture\":\"assets/tile.png\"}}" },
            .{ "Face", "{\"Transform\":{\"position\":[-1,0,1]},\"MeshRenderer\":{\"mesh\":\"assets/face.glb\"},\"Morph\":{\"weights\":[0.5,0,0,0]},\"SurfaceWear\":{\"dirt\":0.5,\"moves\":true}}" },
            .{ "Smoke", "{\"Transform\":{\"position\":[0,1,0]},\"ParticleEmitter\":{\"rate\":60}}" },
            .{ "Sparks", "{\"Transform\":{\"position\":[0,1,0]},\"ParticleEmitter\":{\"rate\":60,\"simulation\":\"gpu\"}}" },
            .{ "Comet", "{\"Transform\":{\"position\":[0,1,0]},\"ParticleEmitter\":{\"rate\":60,\"render\":\"trail\"}}" },
            .{ "Hills", "{\"Transform\":{\"position\":[0,-9,0]},\"Terrain\":{\"size\":32,\"resolution\":16}}" },
            .{ "Lake", "{\"Transform\":{\"position\":[0,-1,0]},\"Water\":{\"resolution\":8}}" },
            .{ "Flag", "{\"Transform\":{\"position\":[2,2,0]},\"Cloth\":{\"cols\":6,\"rows\":6}}" },
            .{ "Moon", "{\"Transform\":{\"position\":[0,-60,-60]},\"Planet\":{\"radius\":30,\"max_height\":3,\"resolution\":8,\"detail\":2}}" },
            .{ "Swarm", "{\"Transform\":{},\"Crowd\":{\"capacity\":64,\"spawn_at_start\":16,\"region_size\":32,\"cell_size\":2}}" },
            .{ "Mirror", "{\"Transform\":{\"position\":[0,1,0]},\"ReflectionProbe\":{\"resolution\":32}}" },
            .{ "Lamp", "{\"Transform\":{\"position\":[0,3,0]},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}" },
            .{ "Torch", "{\"Transform\":{\"position\":[1,3,0]},\"Light\":{\"kind\":\"spot\",\"cast_shadows\":true}}" },
            .{ "Fire", "{\"Transform\":{},\"Effect\":{\"effect\":\"bonfire\"}}" },
            .{ "Blast", "{\"Transform\":{\"position\":[2,0,0]},\"Effect\":{\"effect\":\"explosion\"}}" },
            .{ "Storm", "{\"Transform\":{\"position\":[-2,0,0]},\"Effect\":{\"effect\":\"lightning\"}}" },
            .{ "Score", "{\"Label\":{\"text\":\"1,200\"}}" },
            .{ "Mist", "{\"Transform\":{},\"FogVolume\":{}}" },
            // Far behind all of that, something behind a wall, for a view's boxes.
            .{ "Wall", "{\"Transform\":{\"position\":[0,-4,-30],\"scale\":[9,9,1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Occluder\":{}}" },
            .{ "Unseen", "{\"Transform\":{\"position\":[0,-4,-34]},\"MeshRenderer\":{\"mesh\":\"sphere\"}}" },
        };
        for (parts) |part| _ = scene.spawn(part[0], part[1]) catch |err| {
            std.debug.print("{s} was not made: {s}\n", .{ part[0], @errorName(err) });
            return err;
        };
        const camera = @import("../ui/bindings.zig").findByName(&scene.session.world, "Camera").?;
        try scene.session.ops().setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json = "{\"bloom\":0.5,\"ssao\":0.5,\"ssr\":0.5,\"depth_of_field\":0.5,\"motion_blur\":0.5,\"taa\":true,\"edges\":0.5,\"painterly\":0.5,\"god_rays\":0.5,\"fxaa\":true,\"lut\":\"assets/warm.cube\"}" });
        try scene.session.ops().setComponent(.{ .entity = try scene.weather(), .component = "Environment", .fields_json = "{\"sky\":\"atmosphere\",\"atmosphere_model\":\"full\",\"air\":true}" });
        // However long this card takes, the fire's box of air is drawn.
        try scene.session.ops().setPerfSettings("{\"effects_ms\":0}");

        const sky = environment.owner(&scene.session.world) orelse try scene.spawn("Sky", "{\"Environment\":{}}");
        try scene.session.ops().setComponent(.{ .entity = sky, .component = "Environment", .fields_json = "{\"bounced_light\":\"low\"}" });
        // Its passes and what they keep are the same, however soon it is done learning.
        scene.renderer.world.bounced.rounds = 3;

        try scene.session.ops().setPlayState(.playing);
        return scene;
    }

    pub fn deinit(self: *Scene) void {
        self.session.deinit();
        self.renderer.deinit();
        allocator.destroy(self.renderer);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn write(self: *Scene, relative: []const u8, bytes: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// Whose Environment the scene is drawn in, a new one's where it has none.
    pub fn weather(self: *Scene) !api.Entity {
        if (components.environment_mod.owner(&self.session.world)) |entity| return entity;
        return self.spawn("Weather", "{\"Environment\":{}}");
    }

    pub fn spawn(self: *Scene, name: []const u8, components_json: []const u8) !api.Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = components_json });
    }
};

/// A picture of squares, as a file.
pub fn checkered(side: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, side) * side * 4);
    defer allocator.free(pixels);
    for (0..side * side) |index| {
        const light: u8 = if ((index % side / 8 + index / side / 8) % 2 == 0) 220 else 40;
        pixels[index * 4 ..][0..4].* = .{ light, light, 255 - light, 255 };
    }
    return png.encodeRgbaOptions(allocator, side, side, pixels, .{ .filter = .none, .compression = .fastest });
}

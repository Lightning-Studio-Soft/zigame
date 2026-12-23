//! **A frame that measures itself is the frame that does not** (docs/TESTING.md
//! → "Why is it slow?", docs/RENDERING.md → "Kept draws"). Two renderers draw
//! one game, and both keep their draws. One only draws, as a window does; the
//! other goes the way of `zigame perf`: every pass and every kind of work is
//! timed, and after each frame it is asked what that was made of and what the
//! graphics card holds. The pictures are the same bytes, as many draws are made
//! and moved, and the same levels of the textures are there and asked for.
const std = @import("std");
const components = @import("../components/mod.zig");
const bindings = @import("../ui/bindings.zig");
const frame_trial = @import("../ops/frame_trial.zig");
const math = @import("../math/vec.zig");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const streamed_yard = @import("texture_stream_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Scene = @import("measured_scene_fixture.zig").Scene;
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const WorldRenderer = world_renderer.WorldRenderer;
const testing = std.testing;
const allocator = std.testing.allocator;

const width = 160;
const height = 120;

/// What a frame did to the draws that are kept.
const Kept = struct {
    made: u64 = 0,
    moved: u64 = 0,

    fn of(renderer: *const WorldRenderer) Kept {
        return .{ .made = renderer.kept.made, .moved = renderer.kept.moved };
    }

    fn since(self: Kept, before: Kept) Kept {
        return .{ .made = self.made - before.made, .moved = self.moved - before.moved };
    }
};

const Rig = struct {
    scene: Scene,
    /// Only draws. The scene's own is the one that is measured.
    plain: WorldRenderer,
    target: world_renderer.ColorTarget,

    /// A floor with depth in it and snow on it, a wall, something far away,
    /// crates in a row and two decals, with the project's `rendering` as it says.
    fn create(rendering: []const u8) !*Rig {
        const rig = try allocator.create(Rig);
        errdefer allocator.destroy(rig);
        rig.scene = try .init();
        errdefer rig.scene.deinit();
        const scene = &rig.scene;
        // The world alone: only one of the two has the game's screens.
        if (scene.renderer.overlay) |overlay| overlay.destroy();
        scene.renderer.overlay = null;

        var folder = try std.Io.Dir.cwd().openDir(testing.io, scene.root, .{});
        defer folder.close(testing.io);
        try folder.createDirPath(testing.io, "assets");
        for ([_][]const u8{ "floor", "wall", "far", "heights" }, 1..) |name, seed| try streamed_yard.writePicture(folder, name, seed, false);
        try scene.session.ops().setRenderingSettings(rendering);
        _ = try scene.spawn("Floor",
            \\{"Transform":{"scale":[14,1,14]},"MeshRenderer":{"mesh":"plane","material":"white"},
            \\"Material":{"base_color_texture":"assets/floor.png","height_texture":"assets/heights.png","depth":0.05,"uv_scale":[6,6]},
            \\"SurfaceWear":{"snow":0.4,"wetness":0.5}}
        );
        _ = try scene.spawn("Wall",
            \\{"Transform":{"position":[0,1.5,-2],"scale":[5,3,0.2]},"MeshRenderer":{"mesh":"cube","material":"white"},
            \\"Material":{"base_color_texture":"assets/wall.png"}}
        );
        _ = try scene.spawn("Far",
            \\{"Transform":{"position":[9,3,-26],"scale":[6,6,1]},"MeshRenderer":{"mesh":"cube","material":"white"},
            \\"Material":{"base_color_texture":"assets/far.png","mapping":"world"}}
        );
        _ = try scene.spawn("Stain", "{\"Transform\":{\"position\":[0.5,0,1]},\"Decal\":{\"size\":[2,1,2],\"lit\":true}}");
        _ = try scene.spawn("Mark", "{\"Transform\":{\"position\":[-1.6,0,1.4]},\"Decal\":{\"size\":[1,1,1]}}");
        for (0..6) |index| {
            var name: [16]u8 = undefined;
            const crate = try scene.spawn(try std.fmt.bufPrint(&name, "Crate {d}", .{index}), "{\"Transform\":{\"scale\":[0.5,0.5,0.5]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"red\"}}");
            scene.session.world.getComponentMut(crate, Transform).?.position = math.vec3(@as(f32, @floatFromInt(index)) * 1.1 - 3, 0.3, 0.5);
        }

        const device = scene.device;
        rig.target = try .create(device.device, width, height);
        errdefer rig.target.deinit();
        // The levels of the textures are in files, as when a game was open once.
        {
            var first = WorldRenderer.init(allocator, device.device, device.queue);
            defer first.deinit();
            first.setAssetRoot(scene.root);
            first.assets.setTextures(.cook);
            const camera = world_renderer.gameCamera(&scene.session.world);
            try first.render(&scene.session.world, camera.camera(), &rig.target, 0);
        }
        rig.plain = WorldRenderer.init(allocator, device.device, device.queue);
        rig.plain.setInstance(device.instance);
        rig.plain.setAssetRoot(scene.root);
        rig.plain.setAssetUse(.measured);
        return rig;
    }

    fn destroy(self: *Rig) void {
        self.plain.deinit();
        self.target.deinit();
        self.scene.deinit();
        allocator.destroy(self);
    }

    fn named(self: *Rig, name: []const u8) Entity {
        return bindings.findByName(&self.scene.session.world, name).?;
    }

    fn of(self: *Rig, comptime Component: type, name: []const u8) *Component {
        return self.scene.session.world.getComponentMut(self.named(name), Component).?;
    }

    /// The next frame, drawn by both, and the pictures held one to the other.
    /// What each did to its draws, the measured one second.
    fn frame(self: *Rig, what: []const u8) ![2]Kept {
        errdefer std.debug.print("\n[measured] {s}\n", .{what});
        const session = self.scene.session;
        const device = self.scene.device;
        const measured = &self.scene.renderer.world;
        const before = [2]Kept{ .of(&self.plain), .of(measured) };

        const camera = world_renderer.gameCamera(&session.world);
        try self.plain.renderWithSettings(&session.world, camera.camera(), &self.target, session.elapsed, session.project.manifest().rendering orelse .{});
        const renderer = session.renderer.?;
        const stats = try renderer.renderFrame(session, width, height);
        try testing.expect(stats.work.get(.decals) > 0);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const made_of = try renderer.describeFrame(arena.allocator(), session, width, height);
        try testing.expect(made_of.drawn.len != 0 and made_of.textures.len != 0);
        try testing.expect((try renderer.describeMemory(arena.allocator(), session, width, height)).len > made_of.textures.len);

        const drawn = try headless.readback(allocator, device.instance, device.device, device.queue, &self.target);
        defer allocator.free(drawn);
        const timed = try headless.readback(allocator, device.instance, device.device, device.queue, &self.scene.renderer.frame_target.?);
        defer allocator.free(timed);
        try reference_picture.expectExact(device.repeats, drawn, timed);
        try testing.expect(self.plain.kept.ready and measured.kept.ready);
        inline for (.{ "draw_calls", "triangles", "instances", "texture_bytes", "mesh_bytes" }) |number| {
            errdefer std.debug.print("{s}\n", .{number});
            try testing.expectEqual(@field(self.plain.frameStats(), number), @field(measured.frameStats(), number));
        }
        return .{ Kept.of(&self.plain).since(before[0]), Kept.of(measured).since(before[1]) };
    }

    /// A frame in which both do the same to their draws, and `wanted` where a
    /// test knows it, and have and ask for the same levels.
    fn alike(self: *Rig, what: []const u8, wanted: ?Kept) !void {
        const drawn, const timed = try self.frame(what);
        errdefer std.debug.print("\n[measured] {s}\n", .{what});
        try testing.expectEqual(drawn, timed);
        if (wanted) |kept| try testing.expectEqual(kept, drawn);
        const plain = self.plain.assets.stream orelse return error.NothingStreamed;
        const measured = self.scene.renderer.world.assets.stream orelse return error.NothingStreamed;
        try testing.expectEqual(plain.records.items.len, measured.records.items.len);
        for (plain.records.items, measured.records.items) |one, other| {
            errdefer std.debug.print("{s}\n", .{one.key});
            try testing.expectEqualStrings(one.key, other.key);
            try testing.expectEqual(one.needed(), other.needed());
            try testing.expectEqual(one.texture.?.top, other.texture.?.top);
        }
    }
};

test "measured frame: it draws the picture of one nobody measures, keeps as much and asks for the same levels" {
    try goThrough("{\"textures\":{\"budget_mb\":2}}");
}

test "measured frame: the same of a scene drawn at half its size and made of several frames" {
    try goThrough("{\"textures\":{\"budget_mb\":2},\"resolution\":{\"scale\":0.5}}");
}

/// Frames in which one thing changes after another. Whole, the four textures take
/// 5.6 MB.
fn goThrough(rendering: []const u8) !void {
    const rig = try Rig.create(rendering);
    defer rig.destroy();
    errdefer std.debug.print("\n[measured] {s}\n", .{rendering});
    errdefer streamed_yard.say(&rig.scene.renderer.world.assets);
    const still: Kept = .{};
    for (0..3) |_| try rig.alike("settling", null);
    try rig.alike("a still frame", still);
    // Not all of them have room, so what is asked for matters.
    try testing.expect(rig.plain.assets.stream.?.asking);

    rig.of(Transform, "Crate 3").position[1] += 0.4;
    try rig.alike("a crate moved", .{ .moved = 1 });
    rig.of(components.MeshRenderer, "Crate 4").setMaterial("gold");
    try rig.alike("a crate repainted", .{ .made = 1 });
    rig.of(Transform, "Camera").position = math.vec3(0.4, 1.4, 1.2);
    try rig.alike("the eye near the wall", still);
    rig.of(Transform, "Stain").position[0] = -1;
    try rig.alike("a decal moved", still);
    rig.of(components.MaterialComponent, "Floor").depth = 0.02;
    try rig.alike("a flatter floor", .{ .made = 1 });
    rig.of(Transform, "Camera").position = math.vec3(6, 2, -14);
    try rig.alike("the eye near what was far away", still);
    rig.scene.session.world.destroyEntity(rig.named("Crate 0"));
    try rig.alike("a crate gone", null);
    // Each draw has its turn to ask.
    for (0..16) |_| try rig.alike("a still frame again", still);
}

test "measured frame: what is taken away to be timed is put back, and kept like before" {
    const rig = try Rig.create("{\"textures\":{\"budget_mb\":64}}");
    defer rig.destroy();
    for (0..3) |_| _ = try rig.frame("settling");
    const session = rig.scene.session;
    var suspects = [_]frame_trial.Suspect{
        .{ .kind = .light, .members = &.{rig.named("Sun")} },
        .{ .kind = .model, .members = &.{ rig.named("Crate 1"), rig.named("Crate 2") } },
        .{ .kind = .material, .members = &.{rig.named("Wall")} },
        .{ .kind = .texture, .members = &.{rig.named("Floor")} },
        .{ .kind = .depth, .members = &.{rig.named("Floor")} },
        .{ .kind = .wear, .members = &.{rig.named("Floor")} },
    };
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    try frame_trial.measure(scratch.allocator(), &.{ .session = session, .renderer = session.renderer.?, .width = width, .height = height }, &suspects);
    // The last of them is made once more, and from then on nothing is.
    _ = try rig.frame("after the trial");
    try testing.expectEqual([2]Kept{ .{}, .{} }, try rig.frame("a still frame"));
}

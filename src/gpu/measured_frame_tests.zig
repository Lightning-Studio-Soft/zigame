//! A run is measured with the renderer the editor's pane is drawn with
//! (`editor/preview_measure.zig`): the pane's next frame has to stay that of a
//! window nothing was measured with, vectors and picture, and what is measured
//! has to be what a window's frames cost, the past they go on from included.
const std = @import("std");
const compare = @import("../image/compare.zig");
const perf = @import("../harness/perf.zig");
const Session = @import("../ops/ops.zig").Session;
const Transform = @import("../math/transform.zig").Transform;
const headless = @import("headless.zig");
const measured_frame = @import("measured_frame.zig");
const velocity_tests = @import("velocity_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;

const allocator = std.testing.allocator;

const width = 256;
const height = 160;

const eye: world_renderer.EntityCamera = .{ .pos = .{ 0, 2, 7, 0 }, .forward = .{ 0, -0.2, -0.98, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 0.9, .near = 0.1, .far = 100 };

/// A game with a crate on its way over a lake, drawn as `rendering` says.
const Game = struct {
    scene: Scene,
    crate: u32,

    fn start(rendering: ?[]const u8) !Game {
        var scene: Scene = try .init();
        errdefer scene.deinit();
        if (rendering) |settings| try scene.session.ops().setRenderingSettings(settings);
        const crate = try scene.spawn("Crate", "{\"Transform\":{\"position\":[-1.5,1,0],\"scale\":[1.5,1.5,1.5]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"red\"}}");
        _ = try scene.spawn("Lake", "{\"Transform\":{},\"Water\":{\"resolution\":24}}");
        const camera = @import("../ui/bindings.zig").findByName(&scene.session.world, "Camera").?;
        try scene.session.ops().setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json = "{\"motion_blur\":0.5}" });
        try scene.session.ops().setPlayState(.playing);
        return .{ .scene = scene, .crate = crate };
    }

    fn step(self: *Game) !void {
        try self.scene.session.ops().step(1);
        self.scene.session.world.getComponentMut(self.crate, Transform).?.position[0] += 0.12;
    }
};

/// A window on a game, whose renderer somebody measures pictures with too.
const Window = struct {
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    measured: ?world_renderer.ColorTarget = null,
    device: *headless.HeadlessDevice,

    fn open(game: *const Game) !Window {
        const device = try headless.sharedDevice();
        var renderer: world_renderer.WorldRenderer = .init(allocator, device.device, device.queue);
        errdefer renderer.deinit();
        renderer.setAssetRoot(game.scene.root);
        return .{ .renderer = renderer, .target = try .create(device.device, width, height), .device = device };
    }

    fn close(self: *Window) void {
        self.renderer.deinit();
        self.target.deinit();
        if (self.measured) |*target| target.deinit();
    }

    fn show(self: *Window, session: *Session) !void {
        try self.renderer.renderWithSettings(&session.world, eye.camera(), &self.target, session.elapsed, session.project.manifest().rendering orelse .{});
    }

    fn measure(self: *Window, session: *Session, across: u32, down: u32) !perf.RenderStats {
        return measured_frame.draw(.{ .world = &self.renderer, .overlay = null, .target = &self.measured }, session, eye.camera(), across, down);
    }

    fn pixels(self: *Window) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }
};

/// How the last frame of the window pictures were measured with differs from
/// that of the window left alone.
const Apart = struct {
    /// Pixels with a vector of their own in the window left alone, and those
    /// whose vector is not that one.
    moving: usize = 0,
    wrong: usize = 0,
    picture: compare.Redraw,
    repeats: bool,

    fn of(busy: *Window, alone: *Window) !Apart {
        const found = try velocity_tests.readVectors(&busy.renderer, busy.device);
        defer allocator.free(found);
        const wanted = try velocity_tests.readVectors(&alone.renderer, alone.device);
        defer allocator.free(wanted);
        const pictures = [2][]u8{ try busy.pixels(), try alone.pixels() };
        defer for (pictures) |picture| allocator.free(picture);
        var apart: Apart = .{ .picture = compare.compareRedraw(pictures[0], pictures[1]), .repeats = alone.device.repeats };
        for (wanted, 0..) |vector, index| {
            const moves = velocity_tests.isOwn(vector);
            apart.moving += @intFromBool(moves);
            // A frame on which nothing moved draws none at all.
            const there = index < found.len and velocity_tests.isOwn(found[index]);
            const same = there == moves and (!moves or @max(@abs(found[index][0] - vector[0]), @abs(found[index][1] - vector[1])) < 0.0005);
            apart.wrong += @intFromBool(!same);
        }
        return apart;
    }

    fn isNothing(self: Apart) bool {
        return self.wrong == 0 and (self.picture.worst <= 1 or (!self.repeats and self.picture.near()));
    }
};

test "what is measured between two of a window's frames leaves them as they were" {
    var wrong: usize = 0;
    var moving: usize = 0;
    for ([_][]const u8{ "{\"resolution\":{\"scale\":0.5}}", "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"spatial\"}}" }) |rendering| {
        var game: Game = try .start(rendering);
        defer game.scene.deinit();
        // What a report plays out of sight is a game of its own.
        var other: Game = try .start(rendering);
        defer other.scene.deinit();
        for ([_]*Game{ &game, &other }) |measured| {
            var busy: Window = try .open(&game);
            defer busy.close();
            var alone: Window = try .open(&game);
            defer alone.close();
            for (0..5) |frame| {
                try game.step();
                if (measured == &other) try other.step();
                if (frame != 0) for (0..2) |_| {
                    _ = try busy.measure(measured.scene.session, 96, 72);
                };
                for ([_]*Window{ &busy, &alone }) |window| try window.show(game.scene.session);
                const apart: Apart = try .of(&busy, &alone);
                moving = @max(moving, apart.moving);
                if (apart.isNothing()) continue;
                wrong += 1;
                std.debug.print("\n[{s}] frame {d}, after two pictures of {s} were measured: {d} vectors are wrong, of {d}; the picture is {d} of 255 off\n", .{ rendering, frame, if (measured == &game) "the game" else "another game", apart.wrong, apart.moving, apart.picture.worst });
            }
            game.scene.session.world.getComponentMut(game.crate, Transform).?.position[0] = -1.5;
        }
    }
    try std.testing.expect(moving > 400);
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

/// How many frames of its view came before the last one of a line, which is a
/// renderer or its `past_aside`. Null where nothing was rebuilt.
fn ageOf(line: anytype) ?u32 {
    const made = line.temporal orelse return null;
    return (made.last orelse return null).age;
}

test "pictures measured one after another go on from each other, as a window's frames do" {
    var game: Game = try .start("{\"resolution\":{\"scale\":0.5}}");
    defer game.scene.deinit();
    var window: Window = try .open(&game);
    defer window.close();
    for (0..3) |_| {
        try game.step();
        try window.show(game.scene.session);
    }
    // At once, as when a game that stands still is asked about, and step by step.
    for (0..4) |frame| {
        if (frame > 1) try game.step();
        _ = try window.measure(game.scene.session, 96, 72);
        try std.testing.expectEqual(@as(?u32, @intCast(frame)), ageOf(&window.renderer));
    }
    // The window waits beside it, and goes on where it was.
    try std.testing.expectEqual(@as(?u32, 2), ageOf(&window.renderer.past_aside));
    try window.show(game.scene.session);
    try std.testing.expectEqual(@as(?u32, 3), ageOf(&window.renderer));
    try std.testing.expect(!window.renderer.measured);
}

test "a game that says nothing of its resolution has the one line of frames it had" {
    var game: Game = try .start(null);
    defer game.scene.deinit();
    var window: Window = try .open(&game);
    defer window.close();
    for (0..2) |_| {
        try game.step();
        try window.show(game.scene.session);
        _ = try window.measure(game.scene.session, 96, 72);
        try std.testing.expect(!window.renderer.past_of_readbacks);
        try std.testing.expect(window.renderer.temporal == null and window.renderer.velocity == null);
    }
}

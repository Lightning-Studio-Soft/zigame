//! **What moved by itself, when the draws are kept** (docs/RENDERING.md →
//! "Motion vectors", "Kept draws"). A board slides through a street of things
//! that stand still. However its draws are laid out and at every render scale,
//! its motion vectors say how far it went on the picture since the last frame,
//! and nothing else has any: on the first frame it moves, as it comes out from
//! behind a wall, from one level to the next, and after a picture somebody asked
//! for in between. `kept_draws_render_tests.zig`'s two renderers draw it, so the
//! pictures too are the same with what is kept and without.
const std = @import("std");
const kept_tests = @import("kept_draws_render_tests.zig");
const velocity_tests = @import("velocity_render_tests.zig");
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Pair = kept_tests.Pair;
const Way = kept_tests.Way;

/// Metres the board is wide, tall and thick; it faces the camera.
const board_size = math.Vec{ 1.2, 0.8, 0.02, 0 };

/// Where the board and the camera are on one frame.
const Stand = struct {
    board: math.Vec,
    eye: math.Vec,
};

/// The street, and what the last frame of a window showed of it.
const Street = struct {
    pair: *Pair,
    board: Entity,
    now: Stand = .{ .board = .{ -0.6, 1.5, 8, 0 }, .eye = .{ 0, 1.6, 12, 1 } },
    before: ?Stand = null,

    fn init(way: Way) !Street {
        const pair = try Pair.create(way);
        errdefer pair.destroy();
        const world = &pair.world;
        const eye = try world.createNamedEntity("Camera");
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        // Motion vectors at a scale that rebuilds nothing over time, too.
        try world.setComponent(eye, components.PostProcess, .{ .motion_blur = 1 });
        _ = try pair.mesh("cube", "ground", .{ .position = .{ 0, -0.1, 0, 0 }, .scale = .{ 40, 0.2, 60, 0 } });
        for (0..24) |index| {
            const along: f32 = @floatFromInt(index / 2);
            const across: f32 = if (index % 2 == 0) -4.5 else 4.5;
            _ = try pair.mesh(if (index % 3 == 0) "cylinder" else "cube", ([_][]const u8{ "blue", "orange", "green" })[index % 3], .{ .position = .{ across, 1.2, 6 - along * 3, 0 }, .scale = .{ 1.5, 2.4, 1.5, 0 } });
        }
        var street = Street{ .pair = pair, .board = undefined };
        street.board = try pair.mesh("cube", "white", .{ .position = street.now.board, .scale = board_size });
        return street;
    }

    fn deinit(self: *Street) void {
        self.pair.destroy();
    }

    fn slide(self: *Street, by: math.Vec) void {
        self.now.board += by;
        self.pair.world.getComponentMut(self.board, Transform).?.position = self.now.board;
    }

    fn draw(self: *Street, what: []const u8) !void {
        self.pair.time += 1.0 / 60.0;
        self.pair.view = .lookingAt(self.now.eye, self.now.eye - math.Vec{ 0, 0, 1, 0 });
        _ = try self.pair.frame(what);
    }

    /// One frame of a window, and how many pixels of it have a motion vector of
    /// their own: each has to be the board's, from where it was on the last.
    fn frame(self: *Street, what: []const u8) !usize {
        try self.draw(what);
        const pair = self.pair;
        const renderer = pair.kept();
        const vectors = try velocity_tests.readVectors(renderer, pair.device);
        defer allocator.free(vectors);
        const before = self.before orelse self.now;
        self.before = self.now;
        var own: usize = 0;
        var furthest: f32 = 0;
        const size = [2]f32{ @floatFromInt(renderer.pipeline.width), @floatFromInt(renderer.pipeline.height) };
        for (vectors, 0..) |vector, index| {
            if (!velocity_tests.isOwn(vector)) continue;
            own += 1;
            const wide: usize = renderer.pipeline.width;
            const place = [2]f32{ (@as(f32, @floatFromInt(index % wide)) + 0.5) / size[0], (@as(f32, @floatFromInt(index / wide)) + 0.5) / size[1] };
            const wanted = self.motionAt(place, before);
            // In pixels of the picture it is shown in.
            furthest = @max(furthest, @abs(vector[0] - wanted[0]) * kept_tests.width, @abs(vector[1] - wanted[1]) * kept_tests.height);
        }
        errdefer std.debug.print("\n[kept motion] {s}, laid out {t}, {d:.0} pixels wide: {d} pixels have a vector, one of them {d:.3} pixels off\n", .{ what, pair.way, size[0], own, furthest });
        try expect(furthest < 0.06);
        return own;
    }

    /// How far the board's front went on the picture where it is at `place`.
    fn motionAt(self: *const Street, place: [2]f32, before: Stand) [2]f32 {
        const front = self.now.board[2] + board_size[2] / 2;
        const half = (self.now.eye[2] - front) * @tan(self.pair.view.fov_y / 2);
        const point = math.vec3(self.now.eye[0] + (place[0] * 2 - 1) * half * aspect, self.now.eye[1] + (1 - place[1] * 2) * half, front);
        var view = self.pair.view;
        view.pos = before.eye;
        const was = velocity_tests.onPicture(math.mul(view.viewMatrix(), view.projectionMatrix(aspect)), point - self.now.board + before.board);
        return .{ place[0] - was[0], place[1] - was[1] };
    }

    /// How many pixels the board's front covers, at the size the scene is drawn.
    fn boardPixels(self: *const Street) f32 {
        const half = (self.now.eye[2] - self.now.board[2]) * @tan(self.pair.view.fov_y / 2);
        const a_metre = @as(f32, @floatFromInt(self.pair.kept().pipeline.height)) / (2 * half);
        return board_size[0] * board_size[1] * a_metre * a_metre;
    }

    fn expectMoved(self: *Street, what: []const u8) !void {
        const own: f32 = @floatFromInt(try self.frame(what));
        errdefer std.debug.print("\n[kept motion] {s}, laid out {t}: {d:.0} pixels have a vector, the board covers {d:.0}\n", .{ what, self.pair.way, own, self.boardPixels() });
        try std.testing.expectApproxEqRel(self.boardPixels(), own, 0.25);
    }

    fn expectNone(self: *Street, what: []const u8) !void {
        const own = try self.frame(what);
        errdefer std.debug.print("\n[kept motion] {s}, laid out {t}: {d} pixels have a vector\n", .{ what, self.pair.way, own });
        try expectEqual(0, own);
    }
};

const aspect: f32 = @as(f32, kept_tests.width) / @as(f32, kept_tests.height);

test "kept motion: what moves in a street that stands still, at every scale and however it is laid out" {
    for (Way.layouts) |way| {
        var street = try Street.init(way);
        defer street.deinit();
        for ([_]f32{ 0.33, 0.5, 0.67, 0.8, 1, 1.5 }) |scale| {
            street.pair.settings.resolution = .{ .scale = scale };
            try street.expectNone("a street that stands still");
            street.slide(.{ 0.1, 0.03, 0, 0 });
            try street.expectMoved("the board slides");
            street.slide(.{ 0.1, -0.02, 0, 0 });
            street.now.eye += .{ 0.05, 0, 0.1, 0 };
            try street.expectMoved("the board slides and the camera with it");
            street.now.eye -= .{ 0.05, 0, 0.1, 0 };
            try street.expectNone("the camera alone moves");
        }
    }
}

test "kept motion: from the first frame it moves until it rests, and none where it was not seen before" {
    for (Way.layouts) |way| {
        var street = try Street.init(way);
        defer street.deinit();
        street.pair.settings.resolution = .{ .scale = 0.5 };
        for (0..3) |_| try street.expectNone("it stands");
        street.slide(.{ 0.1, 0, 0, 0 });
        try street.expectMoved("it begins to move");
        street.slide(.{ 0.1, 0, 0, 0 });
        try street.expectMoved("it goes on");
        try street.expectNone("it came to rest");
        // Painted where it stands: another draw, and no motion.
        street.pair.renderer_of(street.board).setMaterial("gold");
        try street.expectNone("it is painted");
        street.slide(.{ 0.1, 0, 0, 0 });
        street.pair.renderer_of(street.board).setMaterial("blue");
        try street.expectMoved("it is painted as it moves");
        street.pair.renderer_of(street.board).visible = false;
        try street.expectNone("it is hidden");
        street.slide(.{ 0.3, 0, 0, 0 });
        street.pair.renderer_of(street.board).visible = true;
        try street.expectNone("it is shown again elsewhere");
        street.slide(.{ 0.1, 0, 0, 0 });
        try street.expectMoved("it goes on from there");
    }
}

test "kept motion: out from behind a wall it has the way it came" {
    for (Way.layouts) |way| {
        var street = try Street.init(way);
        defer street.deinit();
        const pair = street.pair;
        pair.settings.resolution = .{ .scale = 0.8 };
        const wall = try pair.mesh("cube", "orange", .{ .position = .{ 0, 1.5, 9.5, 0 }, .scale = .{ 1.2, 3, 0.1, 0 } });
        // The CPU leaves out what it hides only where it is told to.
        if (way == .here) try pair.world.setComponent(wall, components.Occluder, .{});
        street.slide(.{ -1.4, 0, 0, 0 });
        var whole: usize = 0;
        var part: usize = 0;
        var gone: usize = 0;
        for (0..21) |step| {
            const own = try street.frame("it slides behind a wall and out again");
            if (step > 0) {
                const all = street.boardPixels();
                const seen: f32 = @floatFromInt(own);
                if (own == 0) gone += 1 else if (seen > all * 0.85) whole += 1 else part += 1;
                if (own == 0) switch (way) {
                    .here => try expect(pair.kept().frameStats().culled.occluded > 0),
                    .gpu, .shadows => {},
                    .hiding => try expect(pair.hidden().instances > 0),
                };
            }
            street.slide(.{ 0.2, 0, 0, 0 });
        }
        errdefer std.debug.print("\n[kept motion] laid out {t}: {d} frames whole, {d} in part, {d} hidden\n", .{ way, whole, part, gone });
        try expect(whole >= 4 and part >= 4 and gone >= 2);
    }
}

test "kept motion: from one level to the next it goes on" {
    for (Way.layouts) |way| {
        var street = try Street.init(way);
        defer street.deinit();
        const pair = street.pair;
        pair.settings.resolution = .{ .scale = 0.67 };
        // As flat as the first one, and drawn from another mesh.
        var steps = components.Lod{ .distance1 = 4.5 };
        steps.setMesh1("cylinder");
        try pair.world.setComponent(street.board, components.Lod, steps);
        _ = try street.frame("near");
        for (0..6) |_| {
            street.slide(.{ 0.05, 0, 0, 0 });
            street.now.eye += .{ 0, 0, 0.2, 0 };
            try expect(try street.frame("further away with every frame") > 60);
        }
    }
}

test "kept motion: both levels move while one fades into the next" {
    for (Way.layouts) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        try kept_tests.writeFiles(pair);
        pair.settings.resolution = .{ .scale = 0.8 };
        const statue = try pair.mesh("assets/statue.glb", "", Transform.ident);
        var fading: usize = 0;
        for (0..40) |step| {
            pair.view = .lookingAt(.{ 0, 1, 4 + @as(f32, @floatFromInt(step)), 1 }, .{ 0, 1, 0, 1 });
            pair.time += 1.0 / 60.0;
            _ = try pair.frame("a statue that slides away");
            pair.world.getComponentMut(statue, Transform).?.position[0] += 0.02;
            if (step == 0) continue;
            // One draw, or the two levels between which it is.
            const drawn = pair.kept().velocity.?.items.items;
            try expectEqual(pair.kept().draws.items.len, drawn.len);
            fading += @intFromBool(drawn.len == 2);
        }
        try expect(fading > 0);
    }
}

test "kept motion: a picture or a film between a window's frames leaves the window its own past" {
    for (Way.layouts) |way| {
        var street = try Street.init(way);
        defer street.deinit();
        const pair = street.pair;
        pair.settings.resolution = .{ .scale = 0.5 };
        for ([_]bool{ false, true }) |film| {
            _ = try street.frame("a window");
            street.slide(.{ 0.1, 0, 0, 0 });
            try street.expectMoved("a window");
            // It moves once more, and the pictures see that first.
            street.slide(.{ 0.15, 0, 0, 0 });
            for (&pair.renderers) |*renderer| {
                renderer.readback = true;
                renderer.film = film;
            }
            for (0..3) |_| try street.draw("a picture somebody asks for");
            for (&pair.renderers) |*renderer| {
                renderer.readback = false;
                renderer.film = false;
            }
            try street.expectMoved("the window goes on");
            try street.expectNone("and stands");
        }
    }
}

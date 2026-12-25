//! Two windows show the same world, and somebody asks one of them for pictures
//! in between: from the same place, looking away, before, after or past the step
//! its next frame shows. Its frames have to stay those of the window that is left
//! alone, vectors and picture (`frame_past.zig`).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const scenes = @import("motion_scenes.zig");
const velocity_tests = @import("velocity_render_tests.zig");
const picture_error = @import("picture_error.zig");
const compare = @import("../image/compare.zig");
const components = @import("../components/mod.zig");
const Resolution = @import("../project/rendering_settings.zig").Resolution;

const allocator = std.testing.allocator;
const EntityCamera = world_renderer.EntityCamera;

/// A window on a scene: a renderer nobody films, and what it draws into.
const Window = struct {
    renderer: world_renderer.WorldRenderer,
    target: world_renderer.ColorTarget,
    device: *headless.HeadlessDevice,

    fn open(scene: *const scenes.Scene, width: u32, height: u32) !Window {
        const device = try headless.sharedDevice();
        var renderer = scene.renderer(device);
        errdefer renderer.deinit();
        renderer.film = false;
        return .{ .renderer = renderer, .target = try .create(device.device, width, height), .device = device };
    }

    fn close(self: *Window) void {
        self.renderer.deinit();
        self.target.deinit();
    }

    /// Give it another size.
    fn drag(self: *Window, width: u32, height: u32) !void {
        const target = try world_renderer.ColorTarget.create(self.device.device, width, height);
        self.target.deinit();
        self.target = target;
    }

    /// Its next frame.
    fn show(self: *Window, scene: *const scenes.Scene, eye: EntityCamera) !void {
        try self.renderer.renderWithSettings(&scene.world, eye.camera(), &self.target, scene.seconds, scene.settings);
    }

    /// Its last frame's picture. Caller frees.
    fn picture(self: *Window) ![]u8 {
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    /// The picture somebody asks for, which nobody looks at here.
    fn ask(self: *Window, scene: *const scenes.Scene, eye: EntityCamera) !void {
        allocator.free(try scene.draw(&self.renderer, self.device, eye));
    }
};

/// How the last frame of the window that was asked differs from the other's.
const Apart = struct {
    /// Pixels whose vector of their own is gone.
    lost: usize = 0,
    /// Pixels with one that should have none.
    made_up: usize = 0,
    /// Pixels with another one, and by how much, in pixels.
    wrong: usize = 0,
    furthest: f32 = 0,
    /// Pixels that have one on the window left alone.
    wanted: usize = 0,
    /// How the two pictures differ, and whether the GPU can draw one twice.
    picture: compare.Redraw,
    repeats: bool,

    fn of(asked: *Window, alone: *Window) !Apart {
        const vectors = [2][][2]f32{ try velocity_tests.readVectors(&asked.renderer, asked.device), try velocity_tests.readVectors(&alone.renderer, alone.device) };
        defer for (vectors) |read| allocator.free(read);
        const size = [2]f32{ @floatFromInt(alone.renderer.pipeline.width), @floatFromInt(alone.renderer.pipeline.height) };
        const pictures = [2][]u8{ try asked.picture(), try alone.picture() };
        defer for (pictures) |pixels| allocator.free(pixels);
        var apart = Apart{ .picture = compare.compareRedraw(pictures[0], pictures[1]), .repeats = alone.device.repeats };
        for (0..@max(vectors[0].len, vectors[1].len)) |index| {
            // A frame on which nothing moved draws none at all.
            const found = if (index < vectors[0].len) vectors[0][index] else no_vector;
            const wanted = if (index < vectors[1].len) vectors[1][index] else no_vector;
            const is_there = velocity_tests.isOwn(found);
            const is_wanted = velocity_tests.isOwn(wanted);
            apart.wanted += @intFromBool(is_wanted);
            apart.lost += @intFromBool(is_wanted and !is_there);
            apart.made_up += @intFromBool(is_there and !is_wanted);
            if (!is_there or !is_wanted) continue;
            const off = @max(@abs(found[0] - wanted[0]) * size[0], @abs(found[1] - wanted[1]) * size[1]);
            apart.wrong += @intFromBool(off > 0.05);
            apart.furthest = @max(apart.furthest, off);
        }
        return apart;
    }

    const no_vector = [2]f32{ 1000, 1000 };

    fn isNothing(self: Apart) bool {
        const same_picture = self.picture.worst <= 1 or (!self.repeats and self.picture.near());
        return self.lost + self.made_up + self.wrong == 0 and same_picture;
    }
};

/// When the pictures are asked for.
const Moment = enum {
    /// Before the window has shown anything.
    first,
    /// Of what it has just shown.
    behind,
    /// Of the step its next frame shows.
    ahead,
    /// Of a step it never shows: its next frame is one past it.
    skipped,
    /// Of a world in which nothing moves any more.
    at_rest,
};

/// Play every moment, the pictures looking where the window does and away from it,
/// and answer how many of the frames after them were not as they should be.
fn disturb(mover: scenes.Mover, resolution: Resolution) !usize {
    var scene = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
    defer scene.deinit();
    scene.settings = .{ .resolution = resolution };
    var asked = try Window.open(&scene, scenes.width, scenes.height);
    defer asked.close();
    var alone = try Window.open(&scene, scenes.width, scenes.height);
    defer alone.close();
    const eye = scene.camera();
    var away = eye;
    away.forward = -away.forward;
    var wrong: usize = 0;
    var told: usize = 0;
    for (std.enums.values(Moment)) |moment| for ([_]bool{ false, true }) |looks_away| {
        // There is one first time.
        if (moment == .first and looks_away) continue;
        const from = if (looks_away) away else eye;
        const moves = moment != .at_rest;
        switch (moment) {
            .first, .behind => {},
            .ahead => try scene.step(),
            .skipped => {
                try scene.step();
                try asked.ask(&scene, from);
                try scene.step();
            },
            // Both see that it stopped.
            .at_rest => for ([_]*Window{ &asked, &alone }) |window| try window.show(&scene, eye),
        }
        if (moment != .skipped) try asked.ask(&scene, from);
        if (moment == .behind) try scene.step();
        for (0..2) |frame| {
            if (frame > 0 and moves) try scene.step();
            for ([_]*Window{ &asked, &alone }) |window| try window.show(&scene, eye);
            const apart = try Apart.of(&asked, &alone);
            told += @intFromBool(apart.wanted > 400);
            if (apart.isNothing()) continue;
            wrong += 1;
            std.debug.print("\n[{t}, {t} at {d}] a picture asked for {t}, looking {s}, frame {d} after it: of {d} vectors {d} are lost, {d} made up, {d} wrong by up to {d:.1} pixels; the picture is {d} of 255 off\n", .{ mover, resolution.upscaler, resolution.scale, moment, if (looks_away) "away" else "the same way", frame, apart.wanted, apart.lost, apart.made_up, apart.wrong, apart.furthest, apart.picture.worst });
        }
        // Back the way it came, or it is out of the picture before the last of them.
        scene.way = -scene.way;
    };
    // Vectors that were never there are not lost.
    errdefer std.debug.print("\n[{t}] only {d} frames had a motion of their own\n", .{ mover, told });
    try std.testing.expect(told > 4);
    return wrong;
}

fn expectUndisturbed(movers: []const scenes.Mover, resolutions: []const Resolution) !void {
    var wrong: usize = 0;
    for (movers) |mover| for (resolutions) |resolution| {
        wrong += try disturb(mover, resolution);
    };
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "a picture asked for in between leaves a window's motion alone: shapes made anew, and a crowd" {
    // Drawn whole, and rebuilt from the frames before.
    try expectUndisturbed(&.{ .morph, .face, .wave, .cloth, .crowd }, &.{ .{ .upscaler = .spatial }, .{ .scale = 0.67 } });
}

test "a picture asked for in between leaves a window's motion alone: everything else that moves" {
    try expectUndisturbed(&.{ .limb, .particles, .crowd_walk, .crowd_card, .body, .outline, .sprite, .tiles }, &.{.{ .scale = 0.67 }});
}

test "what a picture is measured from is let go when the window goes on" {
    for ([_]scenes.Mover{ .morph, .face, .wave, .cloth, .crowd }) |mover| {
        var scene = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
        defer scene.deinit();
        var window = try Window.open(&scene, scenes.width, scenes.height);
        defer window.close();
        // Two pictures of a film: the second is measured from the first.
        window.renderer.film = true;
        for (0..2) |_| {
            try window.show(&scene, scene.camera());
            try scene.step();
        }
        for (0..2) |_| {
            try window.ask(&scene, scene.camera());
            try scene.step();
        }
        errdefer std.debug.print("\n[{t}]\n", .{mover});
        try std.testing.expectEqual(Held{ .own = 1, .aside = 1 }, Held.of(&window.renderer, mover));
        try window.show(&scene, scene.camera());
        try std.testing.expectEqual(Held{ .own = 1, .aside = 0 }, Held.of(&window.renderer, mover));
    }
}

test "a worn mesh in a morph leaves nothing of a picture behind when the window goes on" {
    var scene = try scenes.Scene.init(.morph, .{ .motion_blur = 1 });
    defer scene.deinit();
    const morphs = scene.world.entitiesWith(components.Morph);
    // Snow that stays on its skin is laid by the shape it has at rest.
    for (morphs) |entity| try scene.world.setComponent(entity, components.SurfaceWear, .{ .snow = 0.5, .moves = true });
    var window = try Window.open(&scene, scenes.width, scenes.height);
    defer window.close();
    try window.show(&scene, scene.camera());
    try scene.step();
    try window.ask(&scene, scene.camera());
    try scene.step();
    try window.show(&scene, scene.camera());
    // The picture's copy of it is gone: another shape may be at its address soon.
    var named: usize = 0;
    var groups = window.renderer.pipeline.surfaced.groups.keyIterator();
    while (groups.next()) |group| {
        if (group.rest == 0) continue;
        named += 1;
        var shapes = window.renderer.morph_buffers.valueIterator();
        while (shapes.next()) |shape| {
            if (@intFromPtr(shape.rest) == group.rest) break;
        } else return error.NamesWhatIsGone;
    }
    try std.testing.expectEqual(morphs.len, named);
}

/// How many meshes of their own, or crowds' places, the two lines of frames have:
/// the one that is drawn, and the one that is not.
const Held = struct {
    own: usize,
    aside: usize,

    fn of(renderer: *world_renderer.WorldRenderer, mover: scenes.Mover) Held {
        if (mover != .crowd) return .{
            .own = renderer.morph_buffers.count() + renderer.water_meshes.count() + renderer.cloth_meshes.count(),
            .aside = renderer.past_aside.morph_buffers.count() + renderer.past_aside.water_meshes.count() + renderer.past_aside.cloth_meshes.count(),
        };
        var places = [2]usize{ 0, 0 };
        var states = renderer.crowd_draw.states.valueIterator();
        while (states.next()) |state| for (state.*.motion, &places) |line, *count| {
            count.* += @intFromBool(line != null);
        };
        const drawn: usize = @intFromBool(renderer.past_of_readbacks);
        return .{ .own = places[drawn], .aside = places[1 - drawn] };
    }
};

test "the first frame of a window that was given another shape is that of a window just opened" {
    // With the same camera every point is elsewhere on it: a frame measured from the
    // last one said that all of it had moved, and motion blur smeared it.
    for ([_]Resolution{ .{ .upscaler = .spatial }, .{ .scale = 0.67 }, .{ .scale = 1 } }) |resolution| {
        var scene = try scenes.Scene.init(.body, .{ .motion_blur = 1 });
        defer scene.deinit();
        scene.settings = .{ .resolution = resolution };
        const eye = scene.camera();
        var window = try Window.open(&scene, scenes.width, scenes.height);
        defer window.close();
        for (0..3) |_| {
            try window.show(&scene, eye);
            try scene.step();
        }
        for ([_][2]u32{ .{ 320, 160 }, .{ 160, 192 }, .{ 240, 288 } }) |size| {
            try window.drag(size[0], size[1]);
            var opened = try Window.open(&scene, size[0], size[1]);
            defer opened.close();
            var pictures: [2][]u8 = undefined;
            for ([_]*Window{ &window, &opened }, &pictures) |each, *pixels| {
                try each.show(&scene, eye);
                pixels.* = try each.picture();
            }
            defer for (pictures) |pixels| allocator.free(pixels);
            const off = picture_error.rms(pictures[0], pictures[1]);
            errdefer std.debug.print("\n[{t} at {d}] given the shape {d}x{d} its first frame is {d:.2} of 255 off that of a window opened so\n", .{ resolution.upscaler, resolution.scale, size[0], size[1], off });
            try std.testing.expect(off < 0.5);
            // It goes on from there like any other.
            try scene.step();
            try window.show(&scene, eye);
            const vectors = try velocity_tests.readVectors(&window.renderer, window.device);
            defer allocator.free(vectors);
            var own: usize = 0;
            for (vectors) |vector| own += @intFromBool(velocity_tests.isOwn(vector));
            try std.testing.expect(own > 400);
        }
    }
}

//! Light that bounces comes in behind the frames of a window (`light_behind.zig`): until all that
//! it needs is made a frame is the one without it, then it comes in by and by, and a picture that
//! somebody asks for has it at once.
//!
//! The workers of these windows are stopped (`first_use_render_tests.hold`): what they have been
//! given is made when a test says so. These need a GPU; without an adapter they skip.
const std = @import("std");
const components = @import("../components/mod.zig");
const first_use = @import("first_use_render_tests.zig");
const headless = @import("headless.zig");
const held_memory = @import("held_memory.zig");
const light_behind = @import("light_behind.zig");
const Entity = @import("../ecs/world.zig").Entity;
const math = @import("../math/vec.zig");
const pipeline_share = @import("pipeline_share.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Quality = components.EnvironmentBouncedLight;
const Level = @import("../project/rendering_settings.zig").Resolution.Quality;
const Shot = first_use.Shot;
const Window = first_use.Window;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

/// A frame may change a pixel by so many of 255 while the light comes in.
const most_step = 10;
/// Frames in which it is there: the probes learn for up to 120 of them unseen.
const enough = 240;

/// How the light came: how far a pixel went in the first frame that had some of it, and in one frame at most, and in how
/// many frames.
const Came = struct { begins: u8 = 0, step: u8 = 0, frames: usize = 0 };

/// A floor between two walls whose colour it takes on.
const Room = struct {
    window: Window,
    sky: Entity,

    fn init(self: *Room, quality: Quality) !void {
        try self.window.initOn(false);
        errdefer self.window.deinit();
        const world = &self.window.slab.world;
        _ = try self.window.cube("Red", math.vec3(-0.35, 0.2, -0.35), .{ .base_color = .{ 0.9, 0.1, 0.05, 1 }, .roughness = 0.95 });
        _ = try self.window.cube("White", math.vec3(0.3, 0.2, -0.3), .{ .base_color = .{ 0.9, 0.9, 0.9, 1 }, .roughness = 0.95 });
        // The sky does not reach what is under it.
        _ = try self.window.cube("Roof", math.vec3(0, 0.6, -0.35), .{ .base_color = .{ 0.9, 0.9, 0.9, 1 }, .roughness = 0.95 });
        self.sky = try world.createNamedEntity("Sky");
        try world.setComponent(self.sky, components.Environment, .{ .bounced_light = quality });
        // No picture waits for the light, whatever the clock says.
        self.window.slab.renderer.bounced.behind.patience = 0;
        // It has run for a while, at sixty frames a second. With a clock that stood the light came in as it should, and
        // jumped in every game.
        self.window.seconds = 90;
        self.window.pace = 1.0 / 60.0;
    }

    fn deinit(self: *Room) void {
        self.window.deinit();
    }

    /// Textures and buffers that there are and the list of what the card holds doesn't have: the window's own.
    fn unlisted(self: *Room) ![2]usize {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var list: held_memory.List = .init(arena.allocator());
        try held_memory.collect(&list, &self.window.slab.renderer, &self.window.slab.world, &.{});
        const all = headless.census((try headless.sharedDevice()).instance);
        return .{ all.textures - list.textures, all.buffers - list.buffers };
    }

    /// What has the light from around by other rules than a matte surface: a polished floor, metal, glass and fog.
    fn furnish(self: *Room) !void {
        const world = &self.window.slab.world;
        try self.window.slab.wear(.{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.2 });
        _ = try self.window.cube("Barrel", math.vec3(0.35, 0.2, 0.3), .{ .base_color = .{ 0.9, 0.85, 0.8, 1 }, .metallic = 1, .roughness = 0.25 });
        _ = try self.window.cube("Pane", math.vec3(-0.35, 0.2, 0.35), .{ .base_color = .{ 0.9, 1, 0.95, 1 }, .roughness = 0.05, .transmission = 1, .thickness = 0.1 });
        const sky = world.getComponentMut(self.sky, components.Environment).?;
        sky.air = true;
        sky.air_density = 0.2;
        sky.air_distance = 10;
    }

    /// A roof and four walls around all of it and the camera: the sky doesn't get in.
    fn shut(self: *Room) !void {
        const sides = [_]struct { name: []const u8, at: math.Vec, size: math.Vec }{
            .{ .name = "Over", .at = math.vec3(0, 3, 0), .size = math.vec3(9, 0.4, 9) },
            .{ .name = "Left", .at = math.vec3(-4, 1, 0), .size = math.vec3(0.4, 5, 9) },
            .{ .name = "Right", .at = math.vec3(4, 1, 0), .size = math.vec3(0.4, 5, 9) },
            .{ .name = "Behind", .at = math.vec3(0, 1, -4), .size = math.vec3(9, 5, 0.4) },
            .{ .name = "Before", .at = math.vec3(0, 1, 4), .size = math.vec3(9, 5, 0.4) },
        };
        const world = &self.window.slab.world;
        for (sides) |side| {
            const wall = try self.window.cube(side.name, side.at, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95 });
            world.getComponentMut(wall, components.Transform).?.scale = side.size;
        }
        world.getComponentMut(self.sky, components.Environment).?.sky_intensity = 15;
    }

    /// Metal, and a reflection probe that has a picture of the room for it.
    fn mirror(self: *Room, realtime: bool) !void {
        const world = &self.window.slab.world;
        _ = try self.window.cube("Barrel", math.vec3(0.35, 0.2, 0.3), .{ .base_color = .{ 0.9, 0.9, 0.9, 1 }, .metallic = 1, .roughness = 0.1 });
        const probe = try world.createNamedEntity("Mirror");
        try world.setComponent(probe, components.Transform, components.Transform.ident.translate(math.vec3(0, 0.5, 0.4)));
        try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 20, 10, 20, 0 }, .resolution = 32, .realtime = realtime });
    }

    fn turn(self: *Room, quality: Quality) void {
        const world = &self.window.slab.world;
        world.getComponentMut(self.sky, components.Environment).?.bounced_light = quality;
    }

    /// For how many frames the fog in the window has seen the same.
    fn fogRested(self: *Room) u32 {
        for (self.window.slab.renderer.air.?.air.views) |view| if (view) |one| {
            if (one.name == .live) return one.rested;
        };
        unreachable;
    }

    fn behind(self: *Room) *light_behind.Behind {
        return &self.window.slab.renderer.bounced.behind;
    }

    fn next(self: *Room) !Shot {
        try self.window.frame();
        return self.window.shown();
    }

    /// A picture that is read back and waits for no more light than the window has.
    fn asWindow(self: *Room) !Shot {
        const renderer = &self.window.slab.renderer;
        renderer.bounced.as_window = true;
        defer renderer.bounced.as_window = false;
        return self.window.readBack(renderer);
    }

    /// Frames until `quality` is shown and all of it, each held against the one before.
    fn follow(self: *Room, quality: Quality) !Came {
        var came: Came = .{};
        var last = try self.next();
        defer last.deinit();
        for (0..enough) |_| {
            const now = try self.next();
            const step = farthest(last, now);
            last.deinit();
            last = now;
            if (self.behind().shown == quality) {
                if (came.frames == 0) came.begins = step;
                came.frames += 1;
            }
            came.step = @max(came.step, step);
            if (self.isWhole(quality)) {
                // What the last of them lacks would come in the one after it.
                const after = try self.next();
                defer after.deinit();
                came.step = @max(came.step, farthest(last, after));
                return came;
            }
        }
        return error.NeverShown;
    }

    /// Frames until then and twenty more: how far a pixel ever was from all that lies between `one` and `other`.
    fn strays(self: *Room, quality: Quality, one: Shot, other: Shot) !u8 {
        var most: u8 = 0;
        var left: usize = enough;
        var more: usize = 20;
        while (more > 0) : (left -= 1) {
            if (left == 0) return error.NeverShown;
            const now = try self.next();
            defer now.deinit();
            for (one.pixels, other.pixels, now.pixels) |left_lane, right_lane, lane| {
                most = @max(most, @min(left_lane, right_lane) -| lane, lane -| @max(left_lane, right_lane));
            }
            more -= @intFromBool(self.isWhole(quality));
        }
        return most;
    }

    fn isWhole(self: *Room, quality: Quality) bool {
        return self.behind().shown == quality and self.window.slab.renderer.bounced.live.?.shows >= 1;
    }
};

fn farthest(one: Shot, other: Shot) u8 {
    var most: u8 = 0;
    for (one.pixels, other.pixels) |left, right| most = @max(most, @max(left, right) - @min(left, right));
    return most;
}

/// What a window shows that waited for all of the light, after `frames` more.
fn usual(quality: Quality, frames: usize) !Shot {
    var room: Room = undefined;
    try room.init(quality);
    defer room.deinit();
    room.behind().patience = null;
    for (0..frames) |_| try room.window.frame();
    try expectEqual(quality, room.behind().shown);
    return room.window.shown();
}

test "light_behind: a window's first pictures are the ones without the light while that is made, and then it comes in" {
    var without: Room = undefined;
    try without.init(.off);
    defer without.deinit();
    var room: Room = undefined;
    try room.init(.medium);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    try first_use.hold(&renderer.pipeline.builder);

    for (0..6) |_| {
        const plain = try without.next();
        defer plain.deinit();
        const first = try room.next();
        defer first.deinit();
        try std.testing.expectEqualSlices(u8, plain.pixels, first.pixels);
        try expect(renderer.bounced.used == null and !renderer.pipeline.probes);
    }
    const plain = try without.next();
    defer plain.deinit();

    // Whoever asks for a picture has the light in it, as another renderer that draws nothing else.
    const asked = try room.window.readBack(renderer);
    defer asked.deinit();
    const alone = try room.window.still();
    defer alone.deinit();
    try expectEqual(0, farthest(alone, asked));
    try expect(farthest(plain, asked) > 2 * most_step);
    try expectEqual(Quality.off, room.behind().shown);

    try room.window.frame();
    light_behind.finish(renderer);
    const waited = renderer.pipeline.builder.waited_for;
    const came = try room.follow(.medium);
    for (0..enough) |_| try room.window.frame();
    const last = try room.window.shown();
    defer last.deinit();
    const whole = try usual(.medium, enough);
    defer whole.deinit();
    std.debug.print("light_behind: it comes in within {d} frames by {d} of 255 at most, and ends {d} from the usual one, which is {d} from the one without\n", .{ came.frames, came.step, farthest(last, whole), farthest(plain, whole) });
    try expect(farthest(plain, whole) > 2 * most_step);
    try expect(came.step <= most_step);
    // Two thirds of a second.
    try expect(came.frames >= 38 and came.frames <= 42);
    try expect(farthest(last, whole) <= 4);
    // No frame waited for one of its pipelines.
    try expectEqual(waited, renderer.pipeline.builder.waited_for);
}

test "light_behind: a polished floor, metal, glass and fog begin as they were without the light" {
    for ([_]Quality{ .low, .medium }) |quality| {
        var room: Room = undefined;
        try room.init(quality);
        defer room.deinit();
        try room.furnish();
        const renderer = &room.window.slab.renderer;
        try first_use.hold(&renderer.pipeline.builder);
        // Until the fog is the same from frame to frame.
        for (0..60) |_| try room.window.frame();
        const plain = try room.next();
        defer plain.deinit();
        const still = try room.next();
        defer still.deinit();
        light_behind.finish(renderer);
        const came = try room.follow(quality);
        const whole = try room.next();
        defer whole.deinit();
        std.debug.print("light_behind: things that shine, glass and fog at {t}: {d} of 255 from frame to frame before, {d} in the first with the light, {d} at most in {d}, and {d} in all\n", .{ quality, farthest(plain, still), came.begins, came.step, came.frames, farthest(plain, whole) });
        try expect(farthest(plain, whole) > most_step);
        try expect(came.begins <= farthest(plain, still) + 1);
        try expect(came.step <= most_step);
        try expect(came.frames >= 38 and came.frames <= 42);
    }
}

test "light_behind: fog remembers as little as for a camera that moves while the light comes in, becomes another one or goes" {
    var room: Room = undefined;
    try room.init(.off);
    defer room.deinit();
    try room.furnish();
    const renderer = &room.window.slab.renderer;
    try first_use.hold(&renderer.pipeline.builder);
    for ([_]Quality{ .low, .medium, .off }) |quality| {
        for (0..60) |_| try room.window.frame();
        try expect(room.fogRested() > 50);
        room.turn(quality);
        // The first frame that has it, and with a light that comes in all until it is there.
        var fresh: usize = 0;
        for (0..enough) |frame| {
            if (frame == 1) light_behind.finish(renderer);
            const coming = room.behind().shown != quality or (quality != .off and !room.isWhole(quality));
            if (!coming) break;
            try room.window.frame();
            if (room.behind().shown != quality) continue;
            try expectEqual(0, room.fogRested());
            fresh += 1;
        } else return error.NeverShown;
        try expect(if (quality == .low) fresh >= 38 else fresh == 1);
        for (0..5) |_| try room.window.frame();
        try expectEqual(5, room.fogRested());
    }
}

test "light_behind: a room that the sky doesn't get into goes dark evenly, and not in its last moment" {
    var room: Room = undefined;
    try room.init(.low);
    defer room.deinit();
    try room.shut();
    const renderer = &room.window.slab.renderer;
    try first_use.hold(&renderer.pipeline.builder);
    for (0..6) |_| try room.window.frame();
    const plain = try room.next();
    defer plain.deinit();
    light_behind.finish(renderer);
    const came = try room.follow(.low);
    const whole = try room.next();
    defer whole.deinit();
    std.debug.print("light_behind: a shut room gets darker by {d} of 255 in {d} frames, by {d} at most in one\n", .{ farthest(plain, whole), came.frames, came.step });
    try expect(farthest(plain, whole) > 100);
    try expect(came.step <= most_step);
}

test "light_behind: metal that has a reflection probe's picture gets the light in it by and by as well" {
    // In a room that gets dark it has to go as evenly as the walls.
    for ([_]bool{ false, true, false }, [_]bool{ false, false, true }) |realtime, shut| {
        var room: Room = undefined;
        try room.init(.low);
        defer room.deinit();
        try room.mirror(realtime);
        if (shut) try room.shut();
        const renderer = &room.window.slab.renderer;
        try first_use.hold(&renderer.pipeline.builder);
        for (0..20) |_| try room.window.frame();
        const plain = try room.next();
        defer plain.deinit();
        light_behind.finish(renderer);
        const came = try room.follow(.low);
        // It takes its picture one face a frame, and has it by and by as long as the light took.
        var last = try room.next();
        defer last.deinit();
        var step = came.step;
        for (0..60) |_| {
            const now = try room.next();
            step = @max(step, farthest(last, now));
            last.deinit();
            last = now;
        }
        std.debug.print("light_behind: metal with a picture of the {s}room, {s}: {d} of 255 at most from frame to frame, and {d} in all\n", .{ if (shut) "shut " else "", if (realtime) "taken every frame" else "taken once", step, farthest(plain, last) });
        try expect(farthest(plain, last) > 2 * most_step);
        try expect(step <= most_step);
    }
}

test "light_behind: a game goes on in the light it has while another one is made, and nothing flashes" {
    var room: Room = undefined;
    try room.init(.low);
    defer room.deinit();
    room.behind().patience = null;
    const renderer = &room.window.slab.renderer;
    for (0..enough) |_| try room.window.frame();
    const low = try room.window.shown();
    defer low.deinit();
    const medium = try usual(.medium, enough);
    defer medium.deinit();
    room.behind().patience = 0;
    try first_use.hold(&renderer.pipeline.builder);

    // Another quality.
    room.turn(.medium);
    for (0..6) |_| {
        try room.window.frame();
        try expectEqual(Quality.low, renderer.bounced.used.?.quality);
    }
    light_behind.finish(renderer);
    const finer = try room.strays(.medium, low, medium);

    // Off, which is at once, and on.
    room.turn(.off);
    try room.window.frame();
    try expect(renderer.bounced.used == null);
    room.turn(.high);
    for (0..6) |_| {
        try room.window.frame();
        try expect(renderer.bounced.used == null);
    }
    light_behind.finish(renderer);
    // A machine that shows five frames a second doesn't have half of it in the second one.
    room.window.pace = 0.2;
    const slow = try room.follow(.high);

    // Off for a second and on again: all of it is there still.
    room.turn(.off);
    for (0..5) |_| try room.window.frame();
    room.turn(.high);
    room.window.pace = 1.0 / 60.0;
    const again = try room.follow(.high);
    std.debug.print("light_behind: from low to medium, {d} of 255 apart, {d} beside both at most; from off to high by {d} in {d} slow frames, and again by {d} in {d}\n", .{ farthest(low, medium), finer, slow.step, slow.frames, again.step, again.frames });
    try expect(finer <= most_step and slow.step <= most_step and again.step <= most_step);
    try expect(again.frames >= 38 and again.frames <= 42);
}

test "light_behind: what comes into a scene that has the light has it from its first picture on" {
    const Comes = struct {
        fn after(held: bool) !Shot {
            var room: Room = undefined;
            try room.init(.low);
            defer room.deinit();
            room.behind().patience = null;
            for (0..40) |_| try room.window.frame();
            if (held) try first_use.hold(&room.window.slab.renderer.pipeline.builder);
            // Of a kind that nothing here had, so none of its pipelines was foreseen.
            _ = try room.window.cube("New", math.vec3(0, 0.2, 0.3), .{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 0.95, .double_sided = true, .model = .toon });
            return room.next();
        }
    };
    const made = try Comes.after(false);
    defer made.deinit();
    const held = try Comes.after(true);
    defer held.deinit();
    try expectEqual(0, farthest(made, held));
}

test "light_behind: with all of it kept from before, the first picture has the light" {
    // Makes it.
    (try usual(.low, 1)).deinit();
    var room: Room = undefined;
    try room.init(.low);
    defer room.deinit();
    room.behind().patience = light_behind.patience_ms;
    try room.window.frame();
    try expect(room.window.slab.renderer.bounced.used != null);
    try expectEqual(1, room.window.slab.renderer.bounced.live.?.shows);
}

test "light_behind: a window that is closed or asks for something else meanwhile leaves nothing" {
    var room: Room = undefined;
    try room.init(.low);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    try first_use.hold(&renderer.pipeline.builder);
    try room.window.frame();
    try expect(room.behind().isAtWork());
    // Until it is there nothing is begun that nobody waits for.
    try room.window.rest();
    try room.window.rest();
    try expectEqual(0, renderer.pipeline.builder.ahead);
    room.turn(.medium);
    try room.window.frame();
    try expectEqual(Quality.medium, room.behind().coming.?.field.quality);
    const meanwhile = try room.unlisted();
    room.turn(.off);
    try room.window.frame();
    try expect(room.behind().coming == null and !room.behind().isAtWork());
    // What the light had made was in the list of what the card holds.
    try expectEqual(try room.unlisted(), meanwhile);
    room.turn(.low);
    try room.window.frame();
    try expect(room.behind().isAtWork());
}

test "light_behind: a picture beside the frames waits a second for the light at most, and then has what the window shows" {
    var room: Room = undefined;
    try room.init(.off);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    try first_use.hold(&renderer.pipeline.builder);
    // Before its first frame it isn't taken for a hidden one.
    try expectEqual(0, room.behind().drawn_at);
    try expect(!light_behind.reaches(renderer, .low));
    try room.window.frame();
    const without = try room.window.readBack(renderer);
    defer without.deinit();
    try expect(light_behind.reaches(renderer, .off));
    // From the moment on that it is asked for, before a frame is drawn with it.
    room.turn(.low);
    const made = pipeline_share.counts(renderer.device).made;
    // The picture before may have taken a slow machine longer than a window that is looked at goes without a frame.
    room.behind().drawn_at += std.time.ns_per_hour;
    try expect(!light_behind.reaches(renderer, .low));
    const early = try room.asWindow();
    defer early.deinit();
    try expectEqual(0, farthest(without, early));
    try expectEqual(made, pipeline_share.counts(renderer.device).made);
    try room.window.frame();
    try expect(!light_behind.reaches(renderer, .low));
    // A hidden window draws no frames, so it would never get there, and nobody sees it stand still.
    const drawn = room.behind().drawn_at;
    room.behind().drawn_at -= std.time.ns_per_hour;
    try expect(light_behind.reaches(renderer, .low));
    room.behind().drawn_at = drawn;
    // All is there before the window shows any of it.
    light_behind.finish(renderer);
    try expect(light_behind.reaches(renderer, .low));
    try expectEqual(Quality.off, room.behind().shown);
    const whole = try room.window.readBack(renderer);
    defer whole.deinit();
    try expect(farthest(without, whole) > 10);
}

test "light_behind: a picture right after the light was switched on waits for it, though a frame has asked before" {
    var room: Room = undefined;
    try room.init(.off);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    try room.window.frame();
    room.turn(.low);
    try room.window.frame();
    try expectEqual(Quality.off, room.behind().shown);
    const coming = room.behind().coming.?;
    // Its second is over: at once, and the workers have no more in hand for it.
    coming.asked_at -= std.time.ns_per_hour;
    const handed = coming.handed;
    try expect(!light_behind.reaches(renderer, .low));
    try expectEqual(handed, coming.handed);
    // It has only begun, on whatever machine.
    coming.asked_at += 2 * std.time.ns_per_hour;
    try expect(light_behind.reaches(renderer, .low));
}

test "light_behind: while a window goes over to more light a picture beside its frames has the light of before" {
    var room: Room = undefined;
    try room.init(.low);
    defer room.deinit();
    room.behind().patience = null;
    const renderer = &room.window.slab.renderer;
    try room.window.frame();
    const low = try room.window.readBack(renderer);
    defer low.deinit();
    try first_use.hold(&renderer.pipeline.builder);
    room.behind().patience = 0;
    room.turn(.medium);
    try room.window.frame();
    try expect(!light_behind.reaches(renderer, .medium));
    const early = try room.asWindow();
    defer early.deinit();
    try expect(farthest(low, early) <= 1);
}

test "light_behind: a level of picture quality caps it, and what is made before the first picture is made for that level" {
    {
        var room: Room = undefined;
        try room.init(.high);
        defer room.deinit();
        for ([_]Level{ .standard, .low, .balanced }, [_]Quality{ .high, .low, .medium }) |level, light| {
            room.window.settings = .{ .resolution = .{ .quality = level } };
            for (0..4 * enough) |_| {
                try room.window.frame();
                if (room.behind().shown == light) break;
                light_behind.finish(&room.window.slab.renderer);
            }
            try expectEqual(light, room.behind().shown);
            try expectEqual(light, room.window.slab.renderer.bounced.used.?.quality);
        }
        // Where a scene has none, no level brings any.
        room.turn(.off);
        for ([_]Level{ .standard, .balanced, .low, .minimum }) |level| {
            room.window.settings = .{ .resolution = .{ .quality = level } };
            for (0..4) |_| try room.window.frame();
            try expectEqual(Quality.off, room.behind().shown);
            try expect(room.behind().coming == null and room.window.slab.renderer.bounced.used == null);
        }
    }
    // Auto chose Low on the title. The next scene comes while it may not choose again.
    var room: Room = undefined;
    try room.init(.high);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    room.behind().patience = null;
    room.window.settings = .{ .resolution = .{ .quality = .auto, .quality_when = "menu", .frame_rate = 60 } };
    renderer.frame_rate.on = true;
    renderer.frame_rate.quality = .{ .level = .low, .fixed = true, .request = .{ .world = 0, .width = 1, .height = 1, .scale = .{ .frame_rate = 60, .least = 1, .most = 1, .start = 1 } } };
    try room.window.frame();
    if (renderer.frame_clock.cannot) return;
    try expectEqual(Quality.low, room.behind().shown);
    try expect(room.behind().coming == null);
}

test "light_behind: Auto judges no level by frames that have another light" {
    var room: Room = undefined;
    try room.init(.medium);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    for (0..4 * enough) |_| {
        try room.window.frame();
        if (room.behind().shown == .medium) break;
        light_behind.finish(renderer);
    }
    try expectEqual(Quality.medium, room.behind().shown);
    try first_use.hold(&renderer.pipeline.builder);
    room.window.settings = .{ .resolution = .{ .quality = .auto, .frame_rate = 60 } };
    renderer.frame_rate.on = true;
    const trial = &renderer.frame_rate.quality;
    room.turn(.high);
    for (0..12) |_| {
        try room.window.frame();
        renderer.frame_clock.finish();
        if (renderer.frame_clock.cannot) return error.SkipZigTest;
        try expectEqual(Quality.medium, room.behind().shown);
        try expect(trial.count == 0 and !trial.fixed and trial.level == .standard);
    }
    light_behind.finish(renderer);
    for (0..2 * enough) |_| {
        try room.window.frame();
        renderer.frame_clock.finish();
        if (trial.count > 0 or trial.fixed) break;
    }
    try expect(trial.count > 0 or trial.fixed);
    try expectEqual(Quality.high, room.behind().shown);
}

/// What a weak card would answer, in milliseconds: the picture at this level and size, the light
/// on it, and half of one that learns unseen.
fn weakCard(renderer: *const WorldRenderer) f32 {
    const bounce = struct {
        fn of(light: Quality) f32 {
            return switch (light) {
                .off => 0,
                .low => 5,
                .medium => 10,
                .high => 20,
            };
        }
    }.of;
    const rate = &renderer.frame_rate;
    const behind = &renderer.bounced.behind;
    const picture: f32 = switch (rate.quality.level) {
        .project, .auto, .standard => 30,
        .balanced => 27,
        .low => 20,
        .minimum => 12,
    };
    const learns = if (behind.coming) |coming| (if (coming.learned > 0) 0.5 * bounce(coming.field.quality) else 0) else 0;
    return picture * rate.hold.scale * rate.hold.scale + bounce(behind.shown) + learns;
}

/// One frame on that card. The real answer is thrown away, and this one told in its place.
fn weakFrame(room: *Room) !f32 {
    const renderer = &room.window.slab.renderer;
    try room.window.frame();
    renderer.frame_clock.finish();
    if (renderer.frame_clock.cannot) return error.SkipZigTest;
    const cost = weakCard(renderer);
    room.window.pace = cost / 1000;
    const auto = &renderer.frame_rate;
    if (renderer.frame_clock.worked(&auto.heard)) |reply| auto.quality.heardOf(&auto.hold, cost, reply.mark);
    return cost;
}

test "light_behind: a level whose own light comes after the title is measured in the game" {
    var room: Room = undefined;
    try room.init(.high);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    const rate = &renderer.frame_rate;
    // The driver has kept the first light, and none for a lower level.
    for (0..4 * enough) |_| {
        try room.window.frame();
        if (room.behind().shown == .high) break;
        light_behind.finish(renderer);
    }
    try expectEqual(Quality.high, room.behind().shown);
    try first_use.hold(&renderer.pipeline.builder);
    room.window.settings = .{ .resolution = .{ .quality = .auto, .frame_rate = 60, .min_scale = 0.5 } };
    rate.on = true;
    for (0..60) |_| _ = try weakFrame(&room);
    try expectEqual(Quality.high, room.behind().shown);
    try expect(rate.quality.level == .balanced and !rate.quality.fixed);
    // The title ends before the light for Balanced is there.
    room.window.settings.resolution.?.quality_when = "menu";
    var time: f32 = 0;
    while (time < 20_000 and !rate.quality.frozen) {
        time += try weakFrame(&room);
        if (room.behind().coming != null) light_behind.finish(renderer);
    }
    try expect(rate.quality.frozen and rate.quality.fixed);
    try expectEqual(.low, rate.quality.level);
    try expectEqual(Quality.low, room.behind().shown);
    try expect(try weakFrame(&room) < 1000.0 / 60.0);
}

test "light_behind: a first light that takes longer than the title is a part of what Auto chooses" {
    var room: Room = undefined;
    try room.init(.high);
    defer room.deinit();
    const renderer = &room.window.slab.renderer;
    const rate = &renderer.frame_rate;
    room.window.settings = .{ .resolution = .{ .quality = .auto, .frame_rate = 60, .min_scale = 0.5 } };
    rate.on = true;
    try first_use.hold(&renderer.pipeline.builder);
    // The title, while the driver makes the light's passes. Too slow without it is too slow.
    var time: f32 = 0;
    while (time < 3000) time += try weakFrame(&room);
    try expectEqual(Quality.off, room.behind().shown);
    try expectEqual(.low, rate.quality.level);
    try expect(!rate.quality.fixed);
    // The game begins, and its gate is shut. The light comes later.
    room.window.settings.resolution.?.quality_when = "menu";
    for (0..5) |_| _ = try weakFrame(&room);
    light_behind.finish(renderer);
    time = 0;
    while (time < 10_000 and !rate.quality.frozen) time += try weakFrame(&room);
    try expect(rate.quality.frozen and rate.quality.fixed);
    try expectEqual(.low, rate.quality.level);
    try expectEqual(Quality.low, room.behind().shown);
    try expect(try weakFrame(&room) < 1000.0 / 60.0);
    // From here on the game keeps what it has, whatever it draws.
    const chosen = rate.hold.scale;
    for (0..60) |_| rate.quality.heardOf(&rate.hold, 90, rate.hold.number);
    _ = try weakFrame(&room);
    try expectEqual(chosen, rate.hold.scale);
}

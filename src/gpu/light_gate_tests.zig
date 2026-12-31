//! Bounced light where a game would meet it: the projects in `tests/light/`
//! drawn with the light probes and by the path tracer, and how far apart the
//! pictures may be. Open them in the editor, or with `zigame screenshot`, to see
//! what is measured here.
const std = @import("std");
const zm = @import("zmath");
const headless = @import("headless.zig");

const reference_picture = @import("reference_picture.zig");
const light_probes = @import("light_probes.zig");
const components = @import("../components/mod.zig");
const environment = @import("../components/environment.zig");
const tree = @import("../package/tree.zig");
const blocking_io = @import("../util/blocking_io.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");
const perf = @import("../harness/perf.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const EntityCamera = @import("world_camera.zig").EntityCamera;
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Session = @import("../ops/ops.zig").Session;
const support = @import("trace_test_support.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Quality = components.EnvironmentBouncedLight;

/// A project of `tests/light/`, copied to a temporary folder and opened there.
pub const Visit = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    session: *Session,
    renderer: headless.SessionRenderer,
    /// What is in the project's files, as a number.
    files: u64,
    /// How many frames it has drawn (`frame`).
    frames: u64 = 0,

    pub fn open(name: []const u8, scene: []const u8) !Visit {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], name });
        errdefer allocator.free(root);
        const kept = try std.fs.path.join(allocator, &.{ reference_picture.tests_dir, "light", name });
        defer allocator.free(kept);
        _ = try tree.copyDir(allocator, testing.io, kept, root);
        const files = try lab.hashOf(kept);
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.ops().loadScene(scene);
        return .{ .tmp = tmp, .root = root, .session = session, .renderer = try .initOn(allocator, try headless.sharedDevice(), root), .files = files };
    }

    pub fn close(self: *Visit) void {
        self.renderer.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn setQuality(self: *Visit, quality: Quality) void {
        const world = &self.session.world;
        world.getComponentMut(environment.owner(world).?, components.Environment).?.bounced_light = quality;
    }

    /// Which of the probes' rays the next pictures begin with.
    fn startFrom(self: *Visit, start: u16) void {
        const light = &self.renderer.world.bounced;
        light.turned = start;
        if (light.still) |field| field.probes.turned = start;
    }

    /// The game's own view, path traced with so many samples a pixel if any.
    /// The caller owns the pixels.
    pub fn picture(self: *Visit, width: u32, height: u32, samples: u32) ![]u8 {
        self.session.render_path_traced = if (samples == 0) null else .{ .samples = samples };
        defer self.session.render_path_traced = null;
        const backend = self.renderer.renderer();
        return backend.vtable.renderSession.?(backend.ctx, allocator, self.session, .game, width, height);
    }

    /// The next picture of film number `film`. The caller owns the pixels.
    fn filmed(self: *Visit, film: u64, width: u32, height: u32) ![]u8 {
        self.session.picture = .film;
        self.session.film = film;
        defer {
            self.session.picture = .moment;
            self.session.film = 0;
        }
        return self.picture(width, height, 0);
    }

    /// One more frame of the game as it is played: the light goes on learning
    /// from where the last frame left it.
    pub fn frame(self: *Visit, width: u32, height: u32) !perf.RenderStats {
        self.frames += 1;
        const backend = self.renderer.renderer();
        return backend.renderFrame(self.session, width, height);
    }

    /// What the last such frame shows. The caller owns the pixels.
    pub fn shown(self: *Visit) ![]u8 {
        const device = try headless.sharedDevice();
        return headless.readback(allocator, device.instance, device.device, device.queue, &self.renderer.frame_target.?);
    }

    /// The path traced picture, from an earlier run where one was kept: the
    /// good ones take a minute.
    fn traced(self: *Visit, name: []const u8, width: u32, height: u32, samples: u32) ![]u8 {
        const file = try std.fmt.allocPrint(allocator, "traced {s} {d}x{d} {d} {x}.rgba", .{ name, width, height, samples, self.files });
        defer allocator.free(file);
        if (try lab.recallBytes(file, @as(usize, width) * height * 4)) |kept| return kept;
        const pixels = try self.picture(width, height, samples);
        errdefer allocator.free(pixels);
        try lab.keepBytes(file, pixels);
        return pixels;
    }
};

/// How far a picture is from the path tracer's, of 255: over squares of
/// `square` pixels, so that the grain of the traced one doesn't count.
const Apart = struct {
    mean: f64 = 0,
    /// Shares of the squares off by more than so much in some channel.
    over_8: f64 = 0,
    over_24: f64 = 0,

    const square = 4;

    fn of(picture: []const u8, traced: []const u8, width: usize, height: usize) Apart {
        var apart = Apart{};
        for (0..height / square) |row| for (0..width / square) |column| {
            var most: f64 = 0;
            for (0..3) |lane| {
                var sum: f64 = 0;
                for (0..square) |down| for (0..square) |across| {
                    const at = ((row * square + down) * width + column * square + across) * 4 + lane;
                    sum += @as(f64, @floatFromInt(picture[at])) - @as(f64, @floatFromInt(traced[at]));
                };
                const off = @abs(sum) / (square * square);
                apart.mean += off / 3;
                most = @max(most, off);
            }
            apart.over_8 += @floatFromInt(@intFromBool(most > 8));
            apart.over_24 += @floatFromInt(@intFromBool(most > 24));
        };
        const count: f64 = @floatFromInt((height / square) * (width / square));
        return .{ .mean = apart.mean / count, .over_8 = apart.over_8 / count, .over_24 = apart.over_24 / count };
    }
};

const Gate = struct {
    project: []const u8,
    scene: []const u8,
    name: []const u8,
    /// How far off the path tracer's picture the one with bounced light at low,
    /// medium and high may be, of 255.
    most: [3]f64,
};
const gates = [_]Gate{
    .{ .project = "room", .scene = "scenes/main.json", .name = "room", .most = .{ 14, 12.5, 12.5 } },
    .{ .project = "courtyard", .scene = "scenes/main.json", .name = "courtyard", .most = .{ 4.8, 4.6, 3.9 } },
    .{ .project = "cave", .scene = "scenes/main.json", .name = "cave", .most = .{ 9, 8, 7 } },
    .{ .project = "street", .scene = "scenes/noon.json", .name = "noon", .most = .{ 6.8, 6.8, 6.3 } },
    .{ .project = "street", .scene = "scenes/dusk.json", .name = "dusk", .most = .{ 5.6, 5.6, 5.2 } },
};

fn measure(gate: Gate) !void {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const large = lab.wants("large");
    const width: u32 = if (large) 960 else 240;
    const height: u32 = if (large) 540 else 136;
    var visit = try Visit.open(gate.project, gate.scene);
    defer visit.close();
    const traced = try visit.traced(gate.name, width, height, if (large) 8192 else 256);
    defer allocator.free(traced);
    var pictures: [3][]const u8 = undefined;
    pictures[2] = traced;
    var aparts: [4]?f64 = @splat(null);
    for ([_]Quality{ .off, .low, .medium, .high }, &aparts) |quality, *off| {
        // What lies between two that are right is left to who asks for all.
        if (quality == .medium and !lab.wants("gates")) continue;
        visit.setQuality(quality);
        const picture = try visit.picture(width, height, 0);
        const apart = Apart.of(picture, traced, width, height);
        off.* = apart.mean;
        lab.say("gate {s} {s}: mean {d:.2} over 8 {d:.3} over 24 {d:.3}\n", .{ gate.name, @tagName(quality), apart.mean, apart.over_8, apart.over_24 });
        switch (quality) {
            .off => pictures[0] = picture,
            .high => pictures[1] = picture,
            else => allocator.free(picture),
        }
    }
    defer for (pictures[0..2]) |picture| allocator.free(picture);
    const name = try std.fmt.allocPrint(allocator, "gate {s}", .{gate.name});
    defer allocator.free(name);
    try lab.showPictures(name, width, height, &pictures);
    for (aparts[1..], gate.most) |measured, most| {
        const apart = measured orelse continue;
        try testing.expect(apart < most);
        // And it is worth it: at most half as far off as without.
        try testing.expect(apart < aparts[0].? / 2);
    }
}

/// A ball of polished metal in the room, and a reflection probe to go with it.
fn addMirror(visit: *Visit) !void {
    const world = &visit.session.world;
    const ball = try world.createEntity();
    try world.setComponent(ball, Transform, .{ .position = .{ 2.6, 1.7, 2.2, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 0.9, 0.9, 0.9, 0 } });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    try world.setComponent(ball, components.MeshRenderer, mesh);
    try world.setComponent(ball, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.05 });
    const probe = try world.createEntity();
    try world.setComponent(probe, Transform, .{ .position = .{ 2.6, 1.7, 2.2, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 1, 1, 1, 0 } });
    try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 12, 8, 12, 0 }, .resolution = 64 });
}

test "light_gate: a still picture is the same whatever was drawn before it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var pictures: [2][]u8 = undefined;
    for (&pictures, [_]bool{ false, true }) |*picture, before| {
        var visit = try Visit.open("room", "scenes/main.json");
        defer visit.close();
        visit.setQuality(.low);
        try addMirror(&visit);
        const camera = visit.session.world.entitiesWith(components.CameraComponent)[0];
        const stood = visit.session.world.getComponent(camera, Transform).?.*;
        if (before) for ([_]f32{ 300, 3 }) |away| {
            // From somewhere else, and played for a while.
            visit.session.world.getComponentMut(camera, Transform).?.position[0] = stood.position[0] - away;
            allocator.free(try visit.picture(320, 180, 0));
            for (0..5) |_| _ = try visit.frame(320, 180);
        };
        visit.session.world.getComponentMut(camera, Transform).?.* = stood;
        picture.* = visit.picture(320, 180, 0) catch |err| {
            if (before) allocator.free(pictures[0]);
            return err;
        };
    }
    defer for (pictures) |picture| allocator.free(picture);
    try reference_picture.expectExact((try headless.sharedDevice()).repeats, pictures[0], pictures[1]);
}

/// `change` of the pixels of a picture of 320 x 180 that the ball of `addMirror` fills.
fn changeOfBall(one: []const u8, other: []const u8) [2]f64 {
    var ball: [2][44 * 40 * 4]u8 = undefined;
    for (&ball, [_][]const u8{ one, other }) |*pixels, picture| for (0..44) |row| {
        @memcpy(pixels[row * 40 * 4 ..][0 .. 40 * 4], picture[((50 + row) * 320 + 128) * 4 ..][0 .. 40 * 4]);
    };
    return change(&ball[0], &ball[1]);
}

test "light_gate: whoever walks into a room finds its light in a mirror" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var visit = try Visit.open("room", "scenes/main.json");
    defer visit.close();
    visit.setQuality(.low);
    try addMirror(&visit);
    const world = &visit.session.world;
    const camera = world.entitiesWith(components.CameraComponent)[0];
    const stood = world.getComponent(camera, Transform).?.position;
    // Farther than the probes reach until the light is at rest there, then two
    // metres a frame.
    var away: f32 = 160;
    world.getComponentMut(camera, Transform).?.position[0] = stood[0] - away;
    for (0..60) |_| _ = try visit.frame(320, 180);
    try testing.expect(visit.renderer.world.bounced.settled_measured > 0);
    while (away > 0) : (away -= 2) {
        world.getComponentMut(camera, Transform).?.position[0] = stood[0] - away;
        _ = try visit.frame(320, 180);
    }
    world.getComponentMut(camera, Transform).?.position = stood;
    for (0..240) |_| _ = try visit.frame(320, 180);
    const shown = try visit.shown();
    defer allocator.free(shown);
    // What somebody sees who was never anywhere else.
    var other = try Visit.open("room", "scenes/main.json");
    defer other.close();
    other.setQuality(.low);
    try addMirror(&other);
    const right = try other.picture(320, 180, 0);
    defer allocator.free(right);
    const apart = change(shown, right);
    const ball = changeOfBall(shown, right);
    lab.say("walked in: {d:.3} off, {d:.4} over 8; the ball {d:.3} off, {d:.4} over 8\n", .{ apart[0], apart[1], ball[0], ball[1] });
    try lab.showPictures("walked in", 320, 180, &.{ shown, right });
    // The grain of the light and no more. With a picture of where somebody came from
    // in it, the ball is 38 off.
    try testing.expect(apart[0] < 3.5);
    try testing.expect(ball[0] < 8);
}

test "light_gate: nothing jumps when the probes move on with the camera" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var visit = try Visit.open("room", "scenes/main.json");
    defer visit.close();
    visit.setQuality(.low);
    const world = &visit.session.world;
    const camera = world.entitiesWith(components.CameraComponent)[0];
    const stood = world.getComponent(camera, Transform).?.position;
    for (0..3) |axis| {
        world.getComponentMut(camera, Transform).?.position = stood;
        _ = try visit.frame(320, 180);
        const probes = &visit.renderer.world.bounced.measured.?.probes;
        // Where along this axis the nearest probes go one step on: as near as it
        // gets, and until the light is at rest.
        const low = probes.levels[0].low;
        const left = @as(f32, @floatFromInt(low[axis])) + light_probes.sway[axis] - probes.wantedLow(0)[axis];
        var place: [4]f32 = stood;
        const line = place[axis] + left * probes.shape.spacing;
        place[axis] = line - 0.0005;
        world.getComponentMut(camera, Transform).?.position = place;
        for (0..100) |_| _ = try visit.frame(320, 180);
        var before = try visit.shown();
        defer allocator.free(before);
        place[axis] = line + 0.0005;
        world.getComponentMut(camera, Transform).?.position = place;
        var most = [2]f64{ 0, 0 };
        for (0..24) |_| {
            _ = try visit.frame(320, 180);
            const now = try visit.shown();
            const jump = change(before, now);
            for (&most, jump) |*top, value| top.* = @max(top.*, value);
            allocator.free(before);
            before = now;
        }
        lab.say("scroll {c}: {d:.4} off, {d:.4} over 8 at most\n", .{ "xyz"[axis], most[0], most[1] });
        try testing.expect(most[0] < 1 and most[1] < 0.03);
        try testing.expect(!std.meta.eql(low, probes.levels[0].low));
    }
}

test "light_gate: a courtyard seen from high above" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var visit = try Visit.open("courtyard", "scenes/main.json");
    defer visit.close();
    const world = &visit.session.world;
    const camera = world.entitiesWith(components.CameraComponent)[0];
    const target = zm.f32x4(4.6, 0, 3.6, 1);
    const eye = target + zm.f32x4(14, 40, 22, 0);
    const transform = world.getComponentMut(camera, Transform).?;
    transform.position = eye;
    transform.rotation = zm.quatFromMat(zm.inverse(zm.lookAtRh(eye, target, zm.f32x4(0, 1, 0, 0))));
    world.getComponentMut(camera, components.CameraComponent).?.fov = 15;
    for (world.entitiesWith(components.LightComponent)) |light| world.getComponentMut(light, components.LightComponent).?.shadow_distance = 120;
    const width: u32 = 240;
    const height: u32 = 136;
    const traced = try visit.traced("above", width, height, 256);
    defer allocator.free(traced);
    var pictures: [3][]const u8 = .{ undefined, undefined, traced };
    var apart: [2]Apart = undefined;
    for ([_]Quality{ .off, .medium }, pictures[0..2], &apart) |quality, *picture, *off| {
        visit.setQuality(quality);
        picture.* = try visit.picture(width, height, 0);
        off.* = .of(picture.*, traced, width, height);
        lab.say("gate above {s}: mean {d:.2} over 8 {d:.3} over 24 {d:.3}\n", .{ @tagName(quality), off.mean, off.over_8, off.over_24 });
    }
    defer for (pictures[0..2]) |picture| allocator.free(picture);
    try lab.showPictures("gate above", width, height, &pictures);
    try testing.expect(apart[1].mean < apart[0].mean * 0.6);
}

test "light_gate: a room lit through one window" {
    try measure(gates[0]);
}

test "light_gate: a red wall beside a white one" {
    try measure(gates[1]);
}

test "light_gate: the mouth of a cave" {
    try measure(gates[2]);
}

test "light_gate: a street at noon" {
    try measure(gates[3]);
}

test "light_gate: a street at dusk" {
    try measure(gates[4]);
}

// ─── As it is lived in ──────────────────────────────────────────────────────

/// How far two pictures are apart: the mean over all channels, of 255, and the
/// share of pixels off by more than 8 in one.
fn change(first: []const u8, second: []const u8) [2]f64 {
    var sum: f64 = 0;
    var over: f64 = 0;
    for (0..first.len / 4) |pixel| {
        var most: u32 = 0;
        for (first[pixel * 4 ..][0..3], second[pixel * 4 ..][0..3]) |left, right| {
            const off = @abs(@as(i32, left) - right);
            sum += @floatFromInt(off);
            most = @max(most, off);
        }
        over += @floatFromInt(@intFromBool(most > 8));
    }
    const pixels: f64 = @floatFromInt(first.len / 4);
    return .{ sum / pixels / 3, over / pixels };
}

/// Goes on for `frames`, the last of which are looked at, and says how far the
/// live picture is then from what a still one shows of the same world.
fn settling(visit: *Visit, name: []const u8, width: u32, height: u32, frames: []const u32) ![2]f64 {
    const right = try visit.picture(width, height, 0);
    defer allocator.free(right);
    var kept: std.ArrayList([]const u8) = .empty;
    defer {
        for (kept.items) |picture| allocator.free(picture);
        kept.deinit(allocator);
    }
    var frame: u32 = 0;
    var apart = [2]f64{ 0, 0 };
    for (frames) |until| {
        while (frame < until) : (frame += 1) _ = try visit.frame(width, height);
        const shown = try visit.shown();
        apart = change(shown, right);
        lab.say("settle {s} frame {d}: off {d:.2} (over 8 {d:.3})\n", .{ name, until, apart[0], apart[1] });
        kept.append(allocator, shown) catch |err| {
            allocator.free(shown);
            return err;
        };
    }
    try kept.append(allocator, try allocator.dupe(u8, right));
    const file = try std.fmt.allocPrint(allocator, "settle {s}", .{name});
    defer allocator.free(file);
    try lab.showPictures(file, width, height, kept.items);
    return apart;
}

test "light_gate: light settles soon after a shutter opens and after it closes" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const whole = lab.wants("settle");
    const width: u32 = if (whole) 480 else 320;
    const height: u32 = if (whole) 270 else 180;
    // Half a second of a game: in a room that was dark until now, and one that was light.
    const frames: []const u32 = if (whole) &.{ 1, 2, 4, 8, 16, 24, 32, 64, 128, 256, 512 } else &.{30};
    var visit = try Visit.open("room", "scenes/main.json");
    defer visit.close();
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        if (!whole and quality == .high) continue;
        visit.setQuality(quality);
        const world = &visit.session.world;
        const shutter = try world.createEntity();
        try world.setComponent(shutter, Transform, .{ .position = .{ -0.4, 1.5, 2.7, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 0.1, 2.4, 3.4, 0 } });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try world.setComponent(shutter, components.MeshRenderer, mesh);
        for (0..120) |_| _ = try visit.frame(width, height);

        var name: [64]u8 = undefined;
        world.getComponentMut(shutter, Transform).?.position[1] = 30;
        const opened = try settling(&visit, try std.fmt.bufPrint(&name, "{s} opened", .{@tagName(quality)}), width, height, frames);
        for (0..120) |_| _ = try visit.frame(width, height);
        world.getComponentMut(shutter, Transform).?.position[1] = 1.5;
        const closed = try settling(&visit, try std.fmt.bufPrint(&name, "{s} closed", .{@tagName(quality)}), width, height, frames);
        // Of 255; with the shutter open the room is a hundred bright.
        try testing.expect(opened[0] < 10);
        try testing.expect(closed[0] < 12);
        if (whole) {
            for (0..120) |_| _ = try visit.frame(width, height);
            const lamp = try world.createEntity();
            try world.setComponent(lamp, Transform, .{ .position = .{ 4.55, 1.3, 0.45, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 1, 1, 1, 0 } });
            try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.8, 0.5, 1 }, .intensity = 6, .range = 12 });
            _ = try settling(&visit, try std.fmt.bufPrint(&name, "{s} lamp", .{@tagName(quality)}), width, height, frames);
            world.destroyEntity(lamp);
        }
        world.destroyEntity(shutter);
    }
}

/// What learning took of the graphics card in the newest picture it has timed, in ms.
fn learningTime(stats: perf.RenderStats) f64 {
    var sum: f64 = 0;
    if (stats.gpu) |gpu| for (gpu.slice()) |*pass| {
        if (std.mem.startsWith(u8, pass.name.slice(), "probe_")) sum += gpu_timings.toMs(@floatFromInt(pass.ns));
    };
    return sum;
}

/// The next picture of a game after it went somewhere else, and how far it is
/// from what a still shows of that place, of 255.
fn arrival(visit: *Visit, name: []const u8) !f64 {
    const whole = lab.wants("cut");
    const width: u32 = if (whole) 480 else 320;
    const height: u32 = if (whole) 270 else 180;
    const live = visit.renderer.world.bounced.measured;
    var before = if (live) |field| field.probes.groups_traced else 0;
    const arrived = try visit.frame(width, height);
    const probes = &visit.renderer.world.bounced.measured.?.probes;
    lab.say("arrival {s}: {d} groups of rays, {d:.1} ms on the graphics card\n", .{ name, probes.groups_traced -| before, learningTime(arrived) });
    const shown = try visit.shown();
    defer allocator.free(shown);
    // Neither this picture nor one after it has all the rays at once: a game goes on.
    const most = probes.shape.cut + probes.room;
    try testing.expect(probes.groups_traced -| before <= most);
    for (0..8) |_| {
        before = probes.groups_traced;
        _ = try visit.frame(width, height);
        lab.say("arrival {s}: then {d} groups of rays\n", .{ name, probes.groups_traced - before });
        try testing.expect(probes.groups_traced - before <= most);
    }
    const right = try visit.picture(width, height, 0);
    defer allocator.free(right);
    const apart = change(shown, right);
    lab.say("arrival {s}: off {d:.2} (over 8 {d:.3})\n", .{ name, apart[0], apart[1] });
    const file = try std.fmt.allocPrint(allocator, "arrival {s}", .{name});
    defer allocator.free(file);
    try lab.showPictures(file, width, height, &.{ shown, right });
    if (whole) _ = try settling(visit, name, width, height, &.{ 1, 2, 3, 7, 15, 31, 63 });
    return apart[0];
}

test "light_gate: the first picture of a level, of another place and of another level has its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        if (quality != .low and !lab.wants("cut") and !lab.wants("arrival")) continue;
        var visit = try Visit.open("street", "scenes/noon.json");
        defer visit.close();
        visit.setQuality(quality);
        try testing.expect(try arrival(&visit, @tagName(quality)) < 6);

        const world = &visit.session.world;
        const camera = world.entitiesWith(components.CameraComponent)[0];
        const stood = world.getComponent(camera, Transform).?.position;
        world.getComponentMut(camera, Transform).?.position[0] += 400;
        for (0..60) |_| _ = try visit.frame(320, 180);
        world.getComponentMut(camera, Transform).?.position = stood;
        try testing.expect(try arrival(&visit, "after a cut") < 6);

        // As a game does it that keeps near zero by itself: all there is, in one step.
        for (0..60) |_| _ = try visit.frame(320, 180);
        for (world.entitiesWith(Transform)) |entity| {
            if (world.getParent(entity) == null) world.getComponentMut(entity, Transform).?.position[2] -= 1024;
        }
        try testing.expect(try arrival(&visit, "of a shifted world") < 6);

        for (0..60) |_| _ = try visit.frame(320, 180);
        try visit.session.ops().loadScene("scenes/dusk.json");
        visit.setQuality(quality);
        try testing.expect(try arrival(&visit, "of another level") < 6);
        try originMoves(&visit);
    }
}

/// The engine's own floating origin moves everything by a kilometre, lamps too:
/// for the light that is a picture like any other.
fn originMoves(visit: *Visit) !void {
    const world = &visit.session.world;
    const carrier = try world.createEntity();
    try world.setComponent(carrier, components.FloatingOrigin, .{});
    for (0..60) |_| _ = try visit.frame(320, 180);
    const probes = &visit.renderer.world.bounced.measured.?.probes;
    // The level was loaded just before, and for a while after that the light sends more rays than usual, whatever moves: at `high` for
    // about 81 pictures. Counted before that is over, they would look like the move's. Longer than 129 pictures it must not take.
    for (0..60) |_| {
        const before = probes.groups_traced;
        _ = try visit.frame(320, 180);
        if (probes.groups_traced - before <= probes.shape.groups) break;
    } else return error.StillSendsMoreRaysThanUsual;
    const traced = probes.groups_traced;
    const drawn = visit.frames;
    var learned: u16 = 0;
    while (learned < light_probes.all_rounds and probes.hasLearned(learned + 1)) learned += 1;

    floating_origin.applyShift(world, .{ 1, 0, -2 }, 512);
    const origin = world.getComponentMut(carrier, components.FloatingOrigin).?;
    origin.origin_x += 1;
    origin.origin_z -= 2;
    try testing.expect(try arrival(visit, "of a moved origin") < 6);
    lab.say("origin moved: {d} rounds learned, {d} groups of rays\n", .{ learned, probes.groups_traced - traced });
    try testing.expect(learned >= 8 and probes.hasLearned(learned));
    try testing.expect(probes.groups_traced - traced <= (visit.frames - drawn) * probes.shape.groups);
}

/// How restless two pictures of the same moment are: the mean change of squares
/// of 16 x 16 pixels, of 255, and that of the most restless one. Grain in single
/// pixels is seen by nobody; a patch of wall that breathes is.
fn restless(first: []const u8, second: []const u8, width: usize, height: usize) [2]f64 {
    const square = 16;
    var sum: f64 = 0;
    var most: f64 = 0;
    var count: f64 = 0;
    var top: usize = 0;
    while (top + square <= height) : (top += square) {
        var left: usize = 0;
        while (left + square <= width) : (left += square) {
            var off: [3]f64 = @splat(0);
            for (top..top + square) |row| for (left..left + square) |column| {
                const at = (row * width + column) * 4;
                for (&off, first[at..][0..3], second[at..][0..3]) |*lane, one, two| lane.* += @as(f64, @floatFromInt(one)) - @as(f64, @floatFromInt(two));
            };
            const worst = @max(@abs(off[0]), @abs(off[1]), @abs(off[2])) / (square * square);
            sum += worst;
            most = @max(most, worst);
            count += 1;
        }
    }
    return .{ sum / count, most };
}

/// What goes round and round while the light is watched.
const Lively = enum {
    /// Somebody who runs in a circle in the room.
    mover,
    /// A lamp in the room that flickers.
    torch,
    /// One of a street's lamps at dusk that does.
    lamp,
    /// The room's window, whose shutter goes up and down.
    door,
    /// The camera, a few steps to and fro.
    walk,

    fn open(self: Lively) !Visit {
        return if (self == .lamp) Visit.open("street", "scenes/dusk.json") else Visit.open("room", "scenes/main.json");
    }

    /// Pictures in which it is once round.
    fn length(self: Lively) usize {
        return if (self == .door) 128 else 64;
    }

    /// The thing that goes round, put in the world where it isn't there already.
    fn join(self: Lively, world: *World) !Entity {
        switch (self) {
            .walk => return world.entitiesWith(components.CameraComponent)[0],
            .lamp => for (world.entitiesWith(components.LightComponent)) |entity| {
                if (std.mem.eql(u8, world.getName(entity) orelse "", "Lamp Light 0")) return entity;
            } else return error.NoSuchLamp,
            .mover, .torch, .door => {},
        }
        const thing = try world.createEntity();
        if (self == .torch) {
            try world.setComponent(thing, Transform, .{ .position = .{ 3, 1.4, 2.4, 1 }, .rotation = Transform.ident.rotation, .scale = .{ 1, 1, 1, 0 } });
            try world.setComponent(thing, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.7, 0.4, 1 }, .intensity = 8, .range = 10 });
            return thing;
        }
        const door = self == .door;
        try world.setComponent(thing, Transform, .{ .position = if (door) .{ -0.4, 1.5, 2.7, 1 } else .{ 3, 0.85, 2.4, 1 }, .rotation = Transform.ident.rotation, .scale = if (door) .{ 0.1, 2.4, 3.4, 0 } else .{ 0.5, 1.7, 0.4, 0 } });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try world.setComponent(thing, components.MeshRenderer, mesh);
        return thing;
    }

    /// Put `thing` where it is `turn` of the way round, in radians.
    fn go(self: Lively, world: *World, thing: Entity, turn: f32) void {
        const flicker = 8 + 3 * @sin(turn * 5) + 2 * @sin(turn * 13 + 1);
        switch (self) {
            .mover => world.getComponentMut(thing, Transform).?.position = .{ 3 + 1.2 * @sin(turn), 0.85, 2.4 + 0.6 * @cos(turn), 1 },
            .torch, .lamp => world.getComponentMut(thing, components.LightComponent).?.intensity = flicker,
            .door => world.getComponentMut(thing, Transform).?.position[1] = 1.5 + 2.4 * std.math.clamp(1.5 * @sin(turn), 0, 1),
            .walk => world.getComponentMut(thing, Transform).?.position[2] = 5.15 - 0.7 + 0.7 * @cos(turn),
        }
    }
};

test "light_gate: light stays calm beside what moves and flickers" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const whole = lab.wants("flicker");
    const width: u32 = if (whole) 480 else 320;
    const height: u32 = if (whole) 272 else 176;
    // What moves does the same over and over: the light is compared with itself,
    // one time round earlier.
    const rounds: usize = if (whole) 6 else 4;
    // The mean change of a square, and that of the most restless one. Every card has
    // its own grain, so they are a quarter more than the most restless of them had.
    const most_change = std.EnumArray(Lively, [2]f64).init(.{ .mover = .{ 1.9, 13 }, .torch = .{ 1.5, 7.5 }, .lamp = .{ 1.6, 10 }, .door = .{ 6.5, 41 }, .walk = .{ 2, 13 } });
    for ([_]Quality{ .low, .medium, .high }) |quality| for (std.enums.values(Lively)) |what| {
        // What is most restless at the least there is, and everything at the usual.
        if (!whole and (quality == .high or (quality == .low and what != .mover and what != .torch))) continue;
        var visit = try what.open();
        defer visit.close();
        visit.setQuality(quality);
        const world = &visit.session.world;
        const thing = try what.join(world);
        const loop = what.length();
        var kept: [16]?[]const u8 = @splat(null);
        defer for (kept) |held| if (held) |picture| allocator.free(picture);
        var mean: f64 = 0;
        var most: f64 = 0;
        var count: f64 = 0;
        for (0..rounds * loop) |frame| {
            what.go(world, thing, @as(f32, @floatFromInt(frame % loop)) / @as(f32, @floatFromInt(loop)) * std.math.tau);
            _ = try visit.frame(width, height);
            // The first two times the light still finds its way.
            if (frame < 2 * loop or frame % 8 != 0) continue;
            const now = try visit.shown();
            const slot = &kept[frame % loop / 8];
            if (slot.*) |before| {
                const off = restless(now, before, width, height);
                mean += off[0];
                most += off[1];
                count += 1;
                allocator.free(before);
            }
            slot.* = now;
        }
        lab.say("flicker {s} {s}: from loop to loop {d:.3} on average, {d:.3} in the most restless square\n", .{ @tagName(what), @tagName(quality), mean / count, most / count });
        try testing.expect(mean / count < most_change.get(what)[0]);
        try testing.expect(most / count < most_change.get(what)[1]);
    };
}

/// How far the squares of a picture, 16 x 16 pixels each, are from halfway between
/// those of the picture before it and those of the one after it: the mean, of 255.
/// What glides by hardly is; light that flickers is.
fn jumps(pictures: [3][]const u8, width: usize, height: usize) f64 {
    const square = 16;
    var sum: f64 = 0;
    for (0..height / square) |down| for (0..width / square) |across| {
        var light: [3]f64 = @splat(0);
        for (&light, pictures) |*lit, picture| for (down * square..(down + 1) * square) |row| {
            for (picture[(row * width + across * square) * 4 ..][0 .. square * 4], 0..) |value, lane| {
                if (lane % 4 != 3) lit.* += @floatFromInt(value);
            }
        };
        sum += @abs(light[1] - (light[0] + light[2]) / 2) / (square * square * 3);
    };
    return sum / @as(f64, @floatFromInt((height / square) * (width / square)));
}

test "light_gate: a film is as calm as the window it was played in, and the same every time" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const width: u32 = 320;
    const height: u32 = 176;
    const count = 24;
    var visit = try Visit.open("room", "scenes/main.json");
    defer visit.close();
    visit.setQuality(.medium);
    const world = &visit.session.world;
    const camera = world.entitiesWith(components.CameraComponent)[0];
    const stood = world.getComponent(camera, Transform).?.position;
    // The first frame of a window here has everything loaded anew that was loaded for a
    // still (`setAssetUse`), and light looks at new pictures and meshes again.
    _ = try visit.frame(width, height);
    // Half a metre to the left, thirty pictures a second of a window's sixty.
    const Way = enum { film, again, window };
    var shown: [3][count]?[]u8 = @splat(@splat(null));
    defer for (shown) |pictures| for (pictures) |picture| if (picture) |pixels| allocator.free(pixels);
    for ([_]Way{ .film, .again, .window }, &shown) |way, *pictures| {
        world.getComponentMut(camera, Transform).?.position = stood;
        // A window's light is at rest before anybody moves.
        if (way == .window) for (0..240) |_| {
            _ = try visit.frame(width, height);
        };
        for (0..2 * count) |frame| {
            const passed = @as(f32, @floatFromInt(frame)) / 60;
            visit.session.elapsed = passed;
            world.getComponentMut(camera, Transform).?.position[0] = stood[0] - 0.6 * passed;
            if (way == .window) _ = try visit.frame(width, height);
            if (frame % 2 != 0) continue;
            pictures[frame / 2] = if (way == .window) try visit.shown() else try visit.filmed(if (way == .film) 1 else 2, width, height);
            // What else is drawn meanwhile makes no difference to it.
            if (way == .again and frame == 10) {
                _ = try visit.frame(width, height);
                allocator.free(try visit.picture(width, height, 0));
            }
        }
    }
    const repeats = (try headless.sharedDevice()).repeats;
    for (shown[0], shown[1]) |one, other| try reference_picture.expectExact(repeats, one.?, other.?);
    var jump: [2]f64 = @splat(0);
    for (1..count - 1) |at| for (&jump, [_]usize{ 0, 2 }) |*mean, way| {
        mean.* += jumps(.{ shown[way][at - 1].?, shown[way][at].?, shown[way][at + 1].? }, width, height) / (count - 2);
    };
    lab.say("film: jumps by {d:.3}, the window by {d:.3}\n", .{ jump[0], jump[1] });
    try testing.expect(jump[0] < 1.5 * jump[1] + 0.05);

    // Its first picture has its light.
    world.getComponentMut(camera, Transform).?.position = stood;
    const right = try visit.picture(width, height, 0);
    defer allocator.free(right);
    const apart = change(shown[0][0].?, right);
    lab.say("film: the first picture {d:.2} off a still\n", .{apart[0]});
    try lab.showPictures("film", width, height, &.{ shown[0][0].?, right, shown[0][count - 1].?, shown[2][count - 1].? });
    try testing.expect(apart[0] < 2.5);
}

/// Turns the game's camera to `place`, for a picture as large as at 1080p that shows only what is there.
fn looksAt(world: *World, place: [3]f32) EntityCamera {
    const eye = for (world.entitiesWith(components.CameraComponent)) |entity| break entity else unreachable;
    const view = world.getComponentMut(eye, components.CameraComponent).?;
    view.fov = 2 * std.math.radiansToDegrees(std.math.atan(@as(f32, AtWindow.sides[1]) / 1080 * @tan(std.math.degreesToRadians(view.fov / 2))));
    const stands = world.getComponentMut(eye, Transform).?;
    const way = math.vec4(place[0], place[1], place[2], 1) - stands.position;
    stands.rotation = euler.quatFromDegrees(.{
        std.math.radiansToDegrees(std.math.atan2(way[1], @sqrt(way[0] * way[0] + way[2] * way[2]))),
        std.math.radiansToDegrees(std.math.atan2(-way[0], -way[2])),
        0,
    });
    return EntityCamera.fromTransform(stands.*, view.*);
}

/// How far a picture is from a traced one at an end of a window: a curtain, a board along the foot
/// of its wall and a bright floor before it. All of 255.
const AtWindow = struct {
    /// How many of a hundred places on the curtain are dabs: more than 8 lighter or darker than what is above
    /// and below them on the fold. In the traced picture a fold is even.
    /// Of three columns of pixels together. The edge between two folds leans: of one column alone it lies
    /// on the one fold here and on the next one there, so that goes up and down as much as a fold is
    /// lighter than the next, dabs or none.
    /// ⚠ The mean of nine rows sees no dots two or three pixels apart: those fail the test about the shade
    /// under a table for dolls (light_picture_tests.zig).
    dabs: f64,
    /// How much lighter the curtain is as a whole, and how much more its lightest line up and down
    /// is so than its darkest: a fold's one side against the other.
    curtain: f64,
    across: f64,
    /// How much lighter the upper edge of the board is than the board below it, more than traced.
    top: f64,
    /// How much more red and how much more blue the floor has.
    red: f64,
    blue: f64,

    const sides = [2]u32{ 256, 400 };
    const samples = 4096;
    const steps = 8;

    /// One of the window's two ends: where the first bar of its curtain hangs, the way to the
    /// next one, and from where on the board and the floor are looked at, a metre along z. Its dabs at `medium`
    /// are the middle of what so many starts of the probes' rays have.
    /// ⚠ One start tells nothing there: with nothing wrong the near end has 0.15 to 0.79 from twelve of them, on a
    /// Radeon and on an Apple M5, for a patch at a fold's edge is just under 8 off or just over. The middle of any
    /// five of those is at most 0.54. If a fold asks the probes by its own normal, one of the places has 0.68 or more.
    const End = struct { name: []const u8, looks: [3]f32, first: f32, next: f32, wall: f32, starts: []const u16 };
    const ends = [2]End{
        .{ .name = "near", .looks = .{ 0.1, 0.95, 3.85 }, .first = 4.2, .next = 0.075, .wall = 3.1, .starts = &.{ 0, 83, 166, 249, 332 } },
        .{ .name = "far", .looks = .{ 0.1, 0.95, 1.5 }, .first = 1.2, .next = -0.075, .wall = 1.35, .starts = &.{0} },
    };

    fn of(picture: []const u8, traced: []const u8, camera: *const EntityCamera, end: End) !AtWindow {
        const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, sides[0]) / sides[1]));
        const last = end.first + 5 * end.next;
        const half_bar: f32 = if (end.next < 0) -0.0425 else 0.0425;
        const rims = [2]f32{ pixel(seen, .{ 0.1, 1.3, end.first - half_bar })[0], pixel(seen, .{ 0.12, 1.3, last + half_bar })[0] };
        const low = pixel(seen, .{ 0.11, 0.2, last });
        const half = pixel(seen, .{ 0.11, 1.3, last });
        const high = pixel(seen, .{ 0.11, 2.3, last });
        const rows = [2]usize{ @intFromFloat(high[1]), @intFromFloat(low[1]) };
        var dabs: f64 = 0;
        var lighter: f64 = 0;
        var lines = [2]f64{ 255, -255 };
        const across: usize = @intFromFloat(@abs(rims[1] - rims[0]) - 6);
        for (0..across) |column| {
            var own: [sides[1]]f64 = undefined;
            var more: f64 = 0;
            for (own[0 .. rows[1] - rows[0]], rows[0]..) |*light, row| {
                const lean = (low[0] - high[0]) * (@as(f32, @floatFromInt(row)) - half[1]) / (low[1] - high[1]);
                const at = [2]f32{ @min(rims[0], rims[1]) + 3 + @as(f32, @floatFromInt(column)) + lean, @floatFromInt(row) };
                const own_light = lightAt(picture, at, 1);
                light.* = (lightAt(picture, .{ at[0] - 1, at[1] }, 1) + own_light + lightAt(picture, .{ at[0] + 1, at[1] }, 1)) / 3;
                more += (own_light - lightAt(traced, at, 1)) / @as(f64, @floatFromInt(rows[1] - rows[0]));
            }
            const line = own[0 .. rows[1] - rows[0]];
            for (4..line.len - 4) |place| {
                const off = @abs(mean(line, place, 4) - mean(line, place, 24));
                dabs += @as(f64, @floatFromInt(@intFromBool(off > 8))) * 100 / @as(f64, @floatFromInt(across * (line.len - 8)));
            }
            lighter += more / @as(f64, @floatFromInt(across));
            lines = .{ @min(lines[0], more), @max(lines[1], more) };
        }
        var top: f64 = 0;
        for (0..200) |along| {
            const at = pixel(seen, .{ 0.02, 0.1, end.wall + @as(f32, @floatFromInt(along)) / 199 });
            // The lightest of the three rows it may be on, against the board's middle.
            var most = [2]f64{ 0, 0 };
            for ([_][]const u8{ picture, traced }, &most) |shown, *own| {
                for ([_]f32{ -1, 0, 1 }) |lower| own.* = @max(own.*, lightAt(shown, .{ at[0], at[1] + lower }, 1));
                own.* -= lightAt(shown, .{ at[0], at[1] + 6 }, 1);
            }
            top += (most[0] - most[1]) / 200;
        }
        var floor: [3]f64 = @splat(0);
        for (0..24) |out| for (0..24) |along| {
            const at = pixel(seen, .{ 0.05 + 0.55 * @as(f32, @floatFromInt(out)) / 23, 0, end.wall + @as(f32, @floatFromInt(along)) / 23 });
            for (&floor, 0..) |*own, lane| own.* += (lightAt(picture, at, lane) - lightAt(traced, at, lane)) / (24 * 24);
        };
        return .{
            .dabs = dabs,
            .curtain = lighter,
            .across = lines[1] - lines[0],
            .top = top,
            .red = floor[0],
            .blue = floor[2],
        };
    }

    /// Where in the picture a place is.
    fn pixel(seen: math.Mat, place: [3]f32) [2]f32 {
        const clip = math.mul(math.vec4(place[0], place[1], place[2], 1), seen);
        return .{ (clip[0] / clip[3] * 0.5 + 0.5) * sides[0], (0.5 - clip[1] / clip[3] * 0.5) * sides[1] };
    }

    fn lightAt(shown: []const u8, at: [2]f32, lane: usize) f64 {
        const column: usize = @intFromFloat(std.math.clamp(at[0], 0, @as(f32, sides[0]) - 1));
        const row: usize = @intFromFloat(std.math.clamp(at[1], 0, @as(f32, sides[1]) - 1));
        return @floatFromInt(shown[(row * sides[0] + column) * 4 + lane]);
    }

    fn mean(line: []const f64, place: usize, beside: usize) f64 {
        const around = line[place -| beside..@min(place + beside + 1, line.len)];
        var sum: f64 = 0;
        for (around) |own| sum += own;
        return sum / @as(f64, @floatFromInt(around.len));
    }
};

test "light_gate: a curtain, a ledge and the floor at a window have their light wherever the probes stand" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for (AtWindow.ends) |end| {
        var visit = try Visit.open("room", "scenes/main.json");
        defer visit.close();
        const world = &visit.session.world;
        const camera = looksAt(world, end.looks);
        var name: [64]u8 = undefined;
        const traced = try visit.traced(try std.fmt.bufPrint(&name, "window's {s} end", .{end.name}), AtWindow.sides[0], AtWindow.sides[1], AtWindow.samples);
        defer allocator.free(traced);

        // The probes stand still in the world: the room moves away from under them, by an eighth
        // of the way from one to the next at a time.
        var moved: f32 = 0;
        for ([_]Quality{ .low, .medium, .high }, [_]f32{ 1, 0.75, 0.5 }) |quality, spacing| {
            visit.setQuality(quality);
            var pictures: [AtWindow.steps + 1][]const u8 = @splat(traced);
            defer for (pictures[0..AtWindow.steps]) |picture| if (picture.ptr != traced.ptr) allocator.free(picture);
            // Kept of a red one too.
            defer lab.showPictures(std.fmt.bufPrint(&name, "window {s} {s}", .{ end.name, @tagName(quality) }) catch unreachable, AtWindow.sides[0], AtWindow.sides[1], &pictures) catch {};
            for (pictures[0..AtWindow.steps], 0..) |*picture, step| {
                // The wall is where a finer grid of probes ends, or not quite: these three tell most.
                if (step != 0 and step != 2 and step != 5 and !lab.wants("gates")) continue;
                const goes = spacing * @as(f32, @floatFromInt(step)) / AtWindow.steps;
                for (world.entitiesWith(Transform)) |entity| {
                    if (world.getParent(entity) == null) world.getComponentMut(entity, Transform).?.position[0] += goes - moved;
                }
                moved = goes;
                const starts = end.starts[0..if (quality == .medium) end.starts.len else 1];
                var dabs: [5]f64 = undefined;
                for (starts[1..], 1..) |start, number| {
                    visit.startFrom(start);
                    const other = try visit.picture(AtWindow.sides[0], AtWindow.sides[1], 0);
                    defer allocator.free(other);
                    dabs[number] = (try AtWindow.of(other, traced, &camera, end)).dabs;
                }
                visit.startFrom(starts[0]);
                picture.* = try visit.picture(AtWindow.sides[0], AtWindow.sides[1], 0);
                var at = try AtWindow.of(picture.*, traced, &camera, end);
                dabs[0] = at.dabs;
                std.mem.sort(f64, dabs[0..starts.len], {}, std.sort.asc(f64));
                at.dabs = dabs[starts.len / 2];
                lab.say("window {s} {s} {d}: dabs {d:.2} ({d:.2} to {d:.2}) curtain {d:.1} across {d:.1} top {d:.1} floor red {d:.1} blue {d:.1}\n", .{ end.name, @tagName(quality), step, at.dabs, dabs[0], dabs[starts.len - 1], at.curtain, at.across, at.top, at.red, at.blue });
                errdefer std.debug.print("the window's {s} end, {s}, {d:.2} m on: dabs in {d:.2} of 100 places of the curtain, across its folds {d:.1}, the board's edge {d:.1}, the floor {d:.1} more blue\n", .{ end.name, @tagName(quality), goes, at.dabs, at.across, at.top, at.blue });
                try testing.expect(at.dabs < 0.6);
                try testing.expect(at.across < 56);
                try testing.expect(at.top < 3);
                try testing.expect(at.blue < 60);
            }
        }
    }
}

/// The room's window as the camera goes sideways by a third of a pixel a picture.
const Passing = struct {
    pictures: [count]?[]u8 = @splat(null),

    const count = 26;

    fn of(visit: *Visit, camera: *const EntityCamera) !Passing {
        const sides = AtWindow.sides;
        const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, sides[0]) / sides[1]));
        const step = 1 / (3 * @abs(AtWindow.pixel(seen, .{ 0.1, 1.3, 3 })[0] - AtWindow.pixel(seen, .{ 0.1, 1.3, 2 })[0]));
        const world = &visit.session.world;
        const stands = world.getComponentMut(world.entitiesWith(components.CameraComponent)[0], Transform).?;
        const stood = stands.position;
        defer stands.position = stood;
        // Until the light is at rest.
        for (0..150) |_| _ = try visit.frame(sides[0], sides[1]);
        var passing = Passing{};
        errdefer passing.free();
        for (&passing.pictures, 0..) |*picture, number| {
            stands.position[2] = stood[2] + step * @as(f32, @floatFromInt(number));
            _ = try visit.frame(sides[0], sides[1]);
            picture.* = try visit.shown();
        }
        return passing;
    }

    fn free(self: *const Passing) void {
        for (self.pictures) |picture| if (picture) |pixels| allocator.free(pixels);
    }

    /// By how much a pixel is lighter or darker in one picture than in the one before it and in the next.
    fn blinks(self: *const Passing, number: usize, column: usize, row: usize) f64 {
        const at = [2]f32{ @floatFromInt(column), @floatFromInt(row) };
        const now = AtWindow.lightAt(self.pictures[number].?, at, 1);
        const came = now - AtWindow.lightAt(self.pictures[number - 1].?, at, 1);
        const went = now - AtWindow.lightAt(self.pictures[number + 1].?, at, 1);
        return @max(0, @min(came, went), @min(-came, -went));
    }
};

test "light_gate: the creases of a curtain don't blink as the camera goes by" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const sides = AtWindow.sides;
    for (AtWindow.ends) |end| {
        var visit = try Visit.open("room", "scenes/main.json");
        defer visit.close();
        const camera = looksAt(&visit.session.world, end.looks);
        const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, sides[0]) / sides[1]));
        const last = end.first + 5 * end.next;
        const low = AtWindow.pixel(seen, .{ 0.1, 0.2, last });
        const high = AtWindow.pixel(seen, .{ 0.1, 2.3, last });
        const first = AtWindow.pixel(seen, .{ 0.1, 1.3, end.first })[0];
        const columns = [2]usize{ @intFromFloat(@min(first, low[0], high[0])), @intFromFloat(@max(first, low[0], high[0])) };
        const rows = [2]usize{ @intFromFloat(high[1]), @intFromFloat(low[1]) };
        // An edge that blinks without that light as well is none of its doing.
        visit.setQuality(.off);
        const bare = try Passing.of(&visit, &camera);
        defer bare.free();
        for ([_]Quality{ .low, .high }) |quality| {
            visit.setQuality(quality);
            const lit = try Passing.of(&visit, &camera);
            defer lit.free();
            var blinking: f64 = 0;
            for (1..Passing.count - 1) |number| for (rows[0]..rows[1]) |row| for (columns[0]..columns[1]) |column| {
                blinking += @floatFromInt(@intFromBool(lit.blinks(number, column, row) > 8 and bare.blinks(number, column, row) < 2));
            };
            const share = blinking * 100 / @as(f64, @floatFromInt((Passing.count - 2) * (rows[1] - rows[0]) * (columns[1] - columns[0])));
            lab.say("creases {s} {s}: {d:.3} of 100 pixels blink\n", .{ end.name, @tagName(quality), share });
            errdefer std.debug.print("the window's {s} end, {s}: {d:.3} of 100 pixels of the curtain blink\n", .{ end.name, @tagName(quality), share });
            try testing.expect(share < 1.4);
        }
    }
}

/// Makes the room's window a wall with a door in it that stands a hand's breadth ajar, the sun behind it.
fn doorAjar(world: *World) !void {
    // The window, its frame and the board under it make room.
    for ([_][]const u8{ "Wall Under Window", "Wall Over Window", "Sill", "Frame 0", "Frame 1", "Frame 2", "Frame 3", "Frame Top", "Frame Low", "Skirting Left" }) |name| {
        const gone = for (world.entitiesWith(Transform)) |entity| {
            if (std.mem.eql(u8, world.getName(entity) orelse "", name)) break entity;
        } else return error.NoSuchThing;
        world.destroyEntity(gone);
    }
    const plaster = [4]f32{ 0.86, 0.84, 0.8, 1 };
    for ([_]struct { at: [3]f32, sides: [3]f32, turned: f32 = 0, color: [4]f32 = plaster, roughness: f32 = 0.95 }{
        .{ .at = .{ -0.15, 1.45, 3.125 }, .sides = .{ 0.3, 2.9, 2.05 } },
        .{ .at = .{ -0.15, 2.5, 1.675 }, .sides = .{ 0.3, 0.8, 0.85 } },
        .{ .at = leaf.at, .sides = leaf.sides, .turned = leaf.turned, .color = .{ 0.45, 0.28, 0.16, 1 }, .roughness = 0.6 },
    }) |box| {
        const thing = try world.createEntity();
        try world.setComponent(thing, Transform, .{ .position = math.vec4(box.at[0], box.at[1], box.at[2], 1), .rotation = euler.quatFromDegrees(.{ 0, box.turned, 0 }), .scale = math.vec4(box.sides[0], box.sides[1], box.sides[2], 0) });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try world.setComponent(thing, components.MeshRenderer, mesh);
        try world.setComponent(thing, components.MaterialComponent, .{ .base_color = box.color, .roughness = box.roughness });
    }
}

/// The door of `doorAjar`: its middle, its sides, and how far it is turned, in degrees.
const leaf = struct {
    const at = [3]f32{ -0.295, 1.05, 1.649 };
    const sides = [3]f32{ 0.05, 2.1, 0.85 };
    const turned: f32 = -20;

    /// The most that small places of the door's face are lighter or darker than what is above and
    /// below them, of 255: what 98 of a hundred are below.
    fn patches(picture: []const u8, seen: math.Mat) !f64 {
        var all: std.ArrayList(f64) = .empty;
        defer all.deinit(allocator);
        for (0..32) |across| {
            const along = sides[2] * (0.04 + 0.92 * @as(f32, @floatFromInt(across)) / 31 - 0.5);
            var line: [160]f64 = undefined;
            for (&line, 0..) |*light, up| light.* = AtWindow.lightAt(picture, on(seen, along, sides[1] * (0.03 + 0.94 * @as(f32, @floatFromInt(up)) / 159)), 1);
            for (0..line.len) |place| try all.append(allocator, @abs(AtWindow.mean(&line, place, 2) - AtWindow.mean(&line, place, 24)));
        }
        std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
        return all.items[all.items.len * 98 / 100];
    }

    /// Where in the picture a place of its face is, `along` from its middle and `up` from the floor.
    fn on(seen: math.Mat, along: f32, up: f32) [2]f32 {
        const turn = std.math.degreesToRadians(turned);
        const out = sides[0] / 2;
        return AtWindow.pixel(seen, .{ at[0] + out * @cos(turn) + along * @sin(turn), up, at[2] - out * @sin(turn) + along * @cos(turn) });
    }

    /// How much lighter the lightest four by four pixels of its upper corner are than its middle, of 255:
    /// there it stands off the wall, and the sun is right behind it. In a picture `larger` times as wide and
    /// high as `AtWindow` has it: a block of a texel or two is lost in a small one.
    fn corner(picture: []const u8, seen: math.Mat, larger: usize) f64 {
        const first = pixelOf(on(seen, 0.5 * sides[2] - 0.01, sides[1] - 0.02), larger);
        var most: f64 = 0;
        for (0..24 * larger) |down| for (0..24 * larger) |across| {
            most = @max(most, square(picture, .{ first[0] + across, first[1] + down }, larger));
        };
        return most - square(picture, pixelOf(on(seen, 0, 0.5 * sides[1]), larger), larger);
    }

    fn pixelOf(at_small: [2]f32, larger: usize) [2]usize {
        const times: f32 = @floatFromInt(larger);
        return .{ @intFromFloat(at_small[0] * times), @intFromFloat(at_small[1] * times) };
    }

    fn square(picture: []const u8, first: [2]usize, larger: usize) f64 {
        var sum: f64 = 0;
        for (first[1]..first[1] + 4) |row| for (first[0]..first[0] + 4) |column| {
            sum += @as(f64, @floatFromInt(picture[(row * AtWindow.sides[0] * larger + column) * 4 + 1])) / 16;
        };
        return sum;
    }
};

test "light_gate: a door that stands ajar has no patches of the light behind it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var visit = try Visit.open("room", "scenes/main.json");
    defer visit.close();
    const world = &visit.session.world;
    try doorAjar(world);
    const camera = looksAt(world, .{ -0.27, 1.05, 1.65 });
    const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, AtWindow.sides[0]) / AtWindow.sides[1]));
    const traced = try visit.traced("door ajar", AtWindow.sides[0], AtWindow.sides[1], AtWindow.samples);
    defer allocator.free(traced);
    lab.say("a door ajar, traced: patches {d:.1}\n", .{try leaf.patches(traced, seen)});
    const larger = 3;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        visit.setQuality(quality);
        const picture = try visit.picture(AtWindow.sides[0], AtWindow.sides[1], 0);
        defer allocator.free(picture);
        const patches = try leaf.patches(picture, seen);
        const large = try visit.picture(AtWindow.sides[0] * larger, AtWindow.sides[1] * larger, 0);
        defer allocator.free(large);
        const corner = leaf.corner(large, seen, larger);
        var name: [64]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "door ajar {s}", .{@tagName(quality)}), AtWindow.sides[0], AtWindow.sides[1], &.{ picture, traced });
        try lab.showPictures(try std.fmt.bufPrint(&name, "door ajar {s}, large", .{@tagName(quality)}), AtWindow.sides[0] * larger, AtWindow.sides[1] * larger, &.{large});
        lab.say("a door ajar, {s}: patches {d:.1}, its corner {d:.1} lighter\n", .{ @tagName(quality), patches, corner });
        errdefer std.debug.print("a door ajar, {s}: patches {d:.1}, its corner {d:.1} lighter\n", .{ @tagName(quality), patches, corner });
        try testing.expect(patches < 6);
        try testing.expect(corner < 30);
    }
}

/// What the passes of the frames of several visits cost on the GPU, drawn in
/// turns, so that a busy or a slow moment is all of theirs.
fn cost(visits: []Visit, names: []const []const u8, width: u32, height: u32, frames: usize) !void {
    const Pass = struct { visit: usize, name: gpu_timings.Name, times: std.ArrayList(f64), pixels: u64 };
    var passes: std.ArrayList(Pass) = .empty;
    defer {
        for (passes.items) |*pass| pass.times.deinit(allocator);
        passes.deinit(allocator);
    }
    for (0..frames) |_| for (visits, 0..) |*visit, index| {
        const stats = try visit.frame(width, height);
        const gpu = stats.gpu orelse return;
        const whole = gpu_timings.Pass{ .name = .of("whole"), .ns = gpu.span_ns orelse 0 };
        for (0..gpu.slice().len + 1) |place| {
            const pass = if (place == gpu.slice().len) &whole else &gpu.slice()[place];
            const known = for (passes.items) |*held| {
                if (held.visit == index and held.name.eql(&pass.name)) break held;
            } else made: {
                try passes.append(allocator, .{ .visit = index, .name = pass.name, .times = .empty, .pixels = 0 });
                break :made &passes.items[passes.items.len - 1];
            };
            known.pixels = pass.fragments;
            try known.times.append(allocator, gpu_timings.toMs(@floatFromInt(pass.ns)));
        }
    };
    for (passes.items) |*pass| {
        std.mem.sort(f64, pass.times.items, {}, std.sort.asc(f64));
        const times = pass.times.items;
        if (times[times.len / 2] < 0.05) continue;
        lab.say("cost {s} {d}x{d} {s}: best {d:.3} quarter {d:.3} middle {d:.3} ms, {d:.2} M pixels ({d} frames)\n", .{ names[pass.visit], width, height, pass.name.slice(), times[0], times[times.len / 4], times[times.len / 2], @as(f64, @floatFromInt(pass.pixels)) / 1.0e6, times.len });
    }
}

test "light_gate: what it costs" {
    if (!lab.wants("cost")) return;
    const qualities = [_]Quality{ .off, .low, .medium, .high };
    for (gates) |gate| {
        if (std.mem.eql(u8, gate.name, "dusk") or std.mem.eql(u8, gate.name, "room")) continue;
        var visits: [qualities.len]Visit = undefined;
        var names: [qualities.len][]const u8 = undefined;
        var open: usize = 0;
        defer for (visits[0..open], names[0..open]) |*visit, name| {
            visit.close();
            allocator.free(name);
        };
        for (qualities, &visits, &names) |quality, *visit, *name| {
            name.* = try std.fmt.allocPrint(allocator, "{s} {s}", .{ gate.name, @tagName(quality) });
            visit.* = Visit.open(gate.project, gate.scene) catch |err| {
                allocator.free(name.*);
                return err;
            };
            visit.setQuality(quality);
            open += 1;
        }
        for ([_][2]u32{ .{ 1920, 1080 }, .{ 3840, 2160 } }) |size| {
            for (&visits) |*visit| for (0..2) |_| {
                _ = try visit.frame(size[0], size[1]);
            };
            try cost(&visits, &names, size[0], size[1], 40);
        }
    }
}

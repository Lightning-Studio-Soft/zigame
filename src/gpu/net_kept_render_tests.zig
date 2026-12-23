//! **What a match does to a client's world is heard by its picture**
//! (docs/RENDERING.md → "Kept draws", docs/NETWORKING.md → "Predicted
//! actions"). The renderer draws what nobody wrote from what it kept: an
//! action done before the host's word, the same action taken back, and what the
//! next snapshot brings must each reach it. The puller of the lever in
//! `net/client_actions_tests.zig` is refused once and then allowed, and that
//! screen's frames are drawn from what was kept and anew.
const std = @import("std");
const headless = @import("headless.zig");
const lever = @import("../net/client_actions_tests.zig");
const reference_picture = @import("reference_picture.zig");
const sim_harness = @import("../net/sim_harness.zig");
const world_renderer = @import("world_renderer.zig");
const Driver = @import("../net/driver.zig").Driver;
const Session = @import("../ops/ops.zig").Session;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const ColorTarget = world_renderer.ColorTarget;
const WorldRenderer = world_renderer.WorldRenderer;

const width: u32 = 160;
const height: u32 = 90;

/// The ticks whose frames are drawn: from before the first pull until the
/// host's word is long there, and around the second.
const drawn = [_][2]u64{ .{ 80, 160 }, .{ 325, 345 } };

/// The ticks in which something the picture shows became another.
const Turns = struct {
    at: [8]u64 = @splat(0),
    count: usize = 0,
    last: ?u64 = null,

    fn note(self: *Turns, tick: u64, now: u64) void {
        defer self.last = now;
        if (now == self.last orelse now) return;
        if (self.count < self.at.len) self.at[self.count] = tick;
        self.count += 1;
    }

    fn ticks(self: *const Turns) []const u64 {
        return self.at[0..@min(self.count, self.at.len)];
    }
};

/// The puller's screen.
const Screen = struct {
    device: *headless.HeadlessDevice,
    /// `[0]` keeps its draws, `[1]` collects every one every frame.
    renderers: [2]WorldRenderer,
    targets: [2]ColorTarget,
    line: lever.Timeline = .{},
    /// By the triangles in the picture: a crystal and its glow, or neither.
    crystal: Turns = .{},
    /// By whether anything in it is red.
    lamp: Turns = .{},
    frames: u32 = 0,
    failed: ?anyerror = null,

    fn init(root: []const u8) !Screen {
        const device = try headless.sharedDevice();
        var self = Screen{ .device = device, .renderers = undefined, .targets = undefined };
        for (&self.renderers, &self.targets) |*renderer, *target| {
            renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
            renderer.setInstance(device.instance);
            renderer.setAssetRoot(root);
            target.* = try .create(device.device, width, height);
        }
        self.renderers[1].keep_draws = false;
        return self;
    }

    fn deinit(self: *Screen) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        for (&self.targets) |*target| target.deinit();
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Screen = @ptrCast(@alignCast(ctx));
        lever.Timeline.watch(&self.line, slot, tick, session, driver);
        if (slot != 2 or self.failed != null) return;
        for (drawn) |ticks| {
            if (tick >= ticks[0] and tick < ticks[1]) break;
        } else return;
        self.draw(tick, session) catch |err| {
            std.debug.print("\nthe puller's screen in tick {d}\n", .{tick});
            self.failed = err;
        };
    }

    fn draw(self: *Screen, tick: u64, session: *Session) !void {
        var camera = world_renderer.gameCamera(&session.world);
        var pictures: [2][]u8 = undefined;
        for (&self.renderers, &self.targets, &pictures) |*renderer, *target, *picture| {
            try renderer.renderWithSettings(&session.world, camera.camera(), target, session.elapsed, .{});
            picture.* = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target);
        }
        defer for (pictures) |picture| allocator.free(picture);
        try expect(self.renderers[0].kept.ready and !self.renderers[1].kept.ready);
        try reference_picture.expectExact(self.device.repeats, pictures[0], pictures[1]);
        self.frames += 1;
        self.crystal.note(tick, self.renderers[0].frameStats().triangles);
        self.lamp.note(tick, @intFromBool(hasRed(pictures[0])));
    }
};

fn hasRed(picture: []const u8) bool {
    var index: usize = 0;
    while (index + 3 < picture.len) : (index += 4) {
        if (picture[index] > 60 and picture[index] > 2 * @as(u16, @max(picture[index + 1], picture[index + 2]))) return true;
    }
    return false;
}

test "kept draws: an action is in its player's picture at once, and out of it with the host's refusal" {
    var project = try lever.leverProject(&.{
        .{ .name = "Eye", .json = "{\"Transform\":{\"position\":[0,2,-17]},\"Camera\":{\"fov\":60,\"priority\":50}}" },
    });
    defer project.deinit();
    var screen = try Screen.init(project.root);
    defer screen.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .state_sync,
        .peers = 3,
        .ticks = 400,
        .conditions = lever.bad_wire,
        .seed = 7,
        .drive = .{ .ctx = &screen.line, .call = lever.Timeline.drive },
        .watch = .{ .ctx = &screen, .call = Screen.watch },
    });
    defer report.deinit(allocator);
    if (screen.failed) |err| return err;
    try expect(report.in_sync);
    try std.testing.expectEqual(@as(u32, 100), screen.frames);
    // The crystal goes and the lamp turns red with the key, both are as they
    // were with the refusal, and the second pull stays.
    const pulls = [_]u64{ screen.line.began[0], screen.line.refused, screen.line.began[1] };
    try std.testing.expectEqualSlices(u64, &pulls, screen.crystal.ticks());
    try std.testing.expectEqualSlices(u64, &pulls, screen.lamp.ticks());
}

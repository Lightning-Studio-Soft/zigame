//! **`/settings`'s live meters** (docs/AUDIO.md → "Meters"),
//! in real frames through the pane harness: a strip that is
//! sounding draws a fill exactly as long as its level's decibels reach, a
//! silent strip draws none, and the fill follows the mix — at 1.0 and at the
//! 1.75, where the fill's edges must land on whole physical pixels.
//!
//! Written before the meter existed: the first run failed at
//! `error.TagNotFound` for `settings-meter-<row>`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const settings_sheet = @import("settings_sheet.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const wav = @import("../audio/wav.zig");
const blocking_io = @import("../util/blocking_io.zig");
const fixtures = @import("input_sheet_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    /// An empty project with `assets/tone.wav` (2 s of 330 Hz) playing on
    /// `voice`, the sheet open.
    fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Meters", .{ .git = false });
        project.deinit();
        const clip = try std.fs.path.join(allocator, &.{ root, "assets", "tone.wav" });
        defer allocator.free(clip);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), std.fs.path.dirname(clip).?);
        try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 2.0, 330);
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Radio", .components_json = "{\"AudioSource\":{\"clip\":\"assets/tone.wav\",\"bus\":\"voice\"}}" });
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    fn deinit(self: *Fixture) void {
        self.preview.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
    }

    pub fn draw(self: *Fixture) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// Mix `frames` of the no-device session the way a device would.
    fn pull(self: *Fixture, frames: usize) !void {
        var block: [2400 * 2]f32 = undefined;
        var left = frames;
        while (left > 0) {
            const now: usize = @min(left, 2400);
            if (self.session.audio.?.readFrames(block[0 .. now * 2]) != now) return error.ShortRead;
            left -= now;
        }
    }

    fn row(self: *Fixture, name: []const u8) !usize {
        for (self.preview.settings_sheet.slice(), 0..) |bus, index| {
            if (std.mem.eql(u8, bus.name(), name)) return index;
        }
        return error.NoSuchBus;
    }
};

test "a meter fill follows the decibels, and silence draws none" {
    try std.testing.expectEqual(@as(f32, 0), settings_sheet.meterFraction(0));
    try std.testing.expectEqual(@as(f32, 1), settings_sheet.meterFraction(1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), settings_sheet.meterFraction(0.001 * @sqrt(@as(f32, 1000))), 1e-4);
    try std.testing.expectEqual(@as(f32, 0), settings_sheet.meterFraction(0.0005));
    try std.testing.expectEqual(@as(f32, 0), settings_sheet.meterFraction(std.math.nan(f32)));
}

fn checkAt(scale: f32) !void {
    const physical: f32 = scale;
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1100 * physical), @intFromFloat(900 * physical));
    defer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(4);
    fixture.preview.openSettings();
    fixture.preview.settings_sheet.go(.audio, fixture.session, allocator);
    try fixture.settle(4);

    const voice = try fixture.row("voice");
    const music = try fixture.row("music");
    // Nothing mixed yet: no strip has a fill.
    try expect(harness.window().tags.get(settings_sheet.meter_tags[voice]) == null);

    // The source started on the first stopped tick; mix 100 ms of it.
    try fixture.pull(4800);
    try fixture.settle(2);
    const level = fixture.session.audio.?.busLevel("voice").?;
    try expect(level.rms > 0.05);
    const fill = harness.window().tags.get(settings_sheet.meter_tags[voice]) orelse return error.TagNotFound;
    // As long as the level's decibels reach on the −60…0 dB track, rounded
    // down onto the physical grid, and starting on it.
    const expected = @floor(settings_sheet.meter_width * scale * settings_sheet.meterFraction(level.rms));
    try std.testing.expectApproxEqAbs(expected, fill.rect.w, 0.01);
    try std.testing.expectApproxEqAbs(@round(fill.rect.x), fill.rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@round(fill.rect.y), fill.rect.y, 0.01);
    // The music strip, with nothing on it, has only its empty track.
    try expect(harness.window().tags.get(settings_sheet.meter_tags[music]) == null);
    // The sheet's own copy agrees with the op.
    try std.testing.expectEqual(level.rms, fixture.preview.settings_sheet.slice()[voice].rms);
    // The picture, lint-clean in the sheet's own file: `voice` sounding, the
    // rest empty tracks (tests/ui/settings_meters@1.75.png).
    if (scale == 1.75) try fixtures.blessTagged(&harness, &fixture, "settings_meters@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);

    // The tone decays: two seconds on, the meter reads less and draws less.
    try fixture.pull(48_000);
    try fixture.settle(2);
    const later = fixture.session.audio.?.busLevel("voice").?;
    try expect(later.rms < level.rms * 0.5);
    const shorter = harness.window().tags.get(settings_sheet.meter_tags[voice]) orelse return error.TagNotFound;
    try expect(shorter.rect.w < fill.rect.w);
}

test "a sounding strip's meter fill is as long as its level, at 1.0" {
    try checkAt(1.0);
}

test "a sounding strip's meter fill is as long as its level, on whole pixels at 1.75" {
    try checkAt(1.75);
}

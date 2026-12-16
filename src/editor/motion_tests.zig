//! **Nothing in the editor changes on one frame** (`motion.zig`, docs/EDITOR.md
//! → "Motion"), measured: for each kind of transition, that it starts at its
//! first state, reaches its last within its token's duration, turns around
//! from where it is, and under reduced motion is at its last state on the
//! first frame; and that a settled sheet lints exactly like a still one.
//!
//! Every frame here is the harness's synthetic clock (`fixed_clock`, one
//! frame = 16.67 ms), with motion on (`harness.motion`): frame N is always the
//! same point of a transition. A machine with no headless GPU adapter skips.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");

const motion = @import("motion.zig");
const appearance = @import("appearance.zig");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const context_mod = @import("context.zig");
const preview_pane = @import("preview_pane.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The frames a token's duration (microseconds, like every `ds.motion` token)
/// takes at the harness's 60 Hz, plus the one that shows the last state.
fn framesFor(microseconds: i32) usize {
    const frame_us = @divTrunc(harness_mod.frame_step_ns, 1000);
    return @intCast(@divTrunc(@as(i128, microseconds) + frame_us - 1, frame_us) + 1);
}

/// A throwaway sandbox project with no git.
fn makeProject(root_out: *[]u8) !void {
    var tmp = std.testing.tmpDir(.{});
    // Not cleaned up here: `tmpDir` removes the whole tree when the process ends.
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Motion", .{ .git = false });
    project.deinit();
    root_out.* = root;
}

/// The physical rect of the widget tagged `tag` in one more frame, or null
/// when that frame does not draw it.
fn rectOf(run: *ui_dump.Run, tag: []const u8) !?dvui.Rect.Physical {
    var dump = try run.capture(allocator);
    defer dump.deinit();
    for (dump.frame.widgets) |*widget| {
        if (std.mem.eql(u8, widget.tag, tag)) return widget.physical;
    }
    return null;
}

/// Lint findings of one more frame, by rule.
fn lintCounts(run: *ui_dump.Run) ![ui_lint.rule_count]u32 {
    var dump = try run.capture(allocator);
    defer dump.deinit();
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    return findings.counts();
}

test "a sheet rises into place within normal, turns around where it is, sinks away, and is still under reduced motion" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var run = ui_dump.Run.open(allocator, session, .preview, 1.0, .rest) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer run.deinit();
    run.harness.fixed_clock = true;
    const tag = preview_pane.shortcut_sheet_tag;
    const sheet_frames = framesFor(ds.motion.normal);

    // Where it stands, still: the reference every other frame is held to.
    run.scene.preview.show_shortcuts = true;
    try run.settle(ui_dump.Run.settle_frames);
    const still = (try rectOf(&run, tag)) orelse return error.NoSheet;
    const still_lint = try lintCounts(&run);
    run.scene.preview.show_shortcuts = false;
    try expect((try rectOf(&run, tag)) == null);

    // Opened with motion on: its first frame is the bottom of the rise.
    run.harness.motion = true;
    try run.settle(2);
    run.scene.preview.show_shortcuts = true;
    const first = (try rectOf(&run, tag)) orelse return error.NoSheet;
    const rise = ds.motion.rise * run.harness.naturalScale();
    try std.testing.expectApproxEqAbs(still.y + rise, first.y, 0.5);
    try std.testing.expectApproxEqAbs(still.x, first.x, 0.01);
    try std.testing.expectApproxEqAbs(still.h, first.h, 0.01);
    // Within `normal` it stands exactly where a still one does, and the lint
    // has nothing new to say about it.
    try run.settle(sheet_frames - 1);
    const landed = (try rectOf(&run, tag)) orelse return error.NoSheet;
    try expectEqual(still.y, landed.y);
    const settled_lint = try lintCounts(&run);
    try std.testing.expectEqualSlices(u32, &still_lint, &settled_lint);

    // Closed: still drawn on the frame it was closed (its way out starts at
    // the top), lower on the next.
    run.scene.preview.show_shortcuts = false;
    const leaving = (try rectOf(&run, tag)) orelse return error.SheetVanished;
    try expectEqual(still.y, leaving.y);
    const sinking = (try rectOf(&run, tag)) orelse return error.SheetVanished;
    try expect(sinking.y > still.y and sinking.y < still.y + rise);
    // Opened again half way: it turns around from where it is, not from the
    // bottom, and is back in fewer frames than a whole rise.
    run.scene.preview.show_shortcuts = true;
    const turned = (try rectOf(&run, tag)) orelse return error.SheetVanished;
    try expect(turned.y > still.y and turned.y < still.y + rise - 1);
    try run.settle(sheet_frames - 2);
    try expectEqual(still.y, ((try rectOf(&run, tag)) orelse return error.SheetVanished).y);

    // Closed for good: gone within `normal`.
    run.scene.preview.show_shortcuts = false;
    try run.settle(sheet_frames);
    try expect((try rectOf(&run, tag)) == null);

    // Reduced motion: in place on its first frame, gone on the first frame
    // after it is closed.
    run.harness.motion = false;
    run.scene.preview.show_shortcuts = true;
    try expectEqual(still.y, ((try rectOf(&run, tag)) orelse return error.NoSheet).y);
    run.scene.preview.show_shortcuts = false;
    try expect((try rectOf(&run, tag)) == null);
}

test "a menu stays on its way out for fast, no longer, and goes at once under reduced motion" {
    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    var run = ui_dump.Run.open(allocator, session, .preview, 1.0, .rest) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer run.deinit();
    run.harness.fixed_clock = true;
    run.harness.motion = true;
    const tag = preview_pane.time_menu_tag;
    const menu_frames = framesFor(ds.motion.fast);

    run.scene.preview.show_time_menu = true;
    // Drawn from its first frame (faded), where it stands.
    const first = (try rectOf(&run, tag)) orelse return error.NoMenu;
    try run.settle(menu_frames);
    const settled = (try rectOf(&run, tag)) orelse return error.NoMenu;
    try expectEqual(settled.y, first.y);

    run.scene.preview.show_time_menu = false;
    try expect((try rectOf(&run, tag)) != null);
    try run.settle(menu_frames);
    try expect((try rectOf(&run, tag)) == null);

    run.harness.motion = false;
    run.scene.preview.show_time_menu = true;
    try expect((try rectOf(&run, tag)) != null);
    run.scene.preview.show_time_menu = false;
    try expect((try rectOf(&run, tag)) == null);
}

/// One frame of `present` for `kind`, read back.
const Probe = struct {
    shown: bool = false,
    kind: motion.Kind = .menu,
    phase: ?f32 = null,

    pub fn draw(self: *Probe) void {
        var box = dvui.box(@src(), .{}, .{ .expand = .both });
        defer box.deinit();
        self.phase = switch (self.kind) {
            .menu => if (motion.present("test_menu", self.shown, .menu)) |p| p.phase else null,
            .sheet => if (motion.present("test_sheet", self.shown, .sheet)) |p| p.phase else null,
        };
    }
};

test "a menu fades in over fast and a sheet over normal, each from nothing" {
    var harness = harness_mod.openShared(allocator, 320, 240) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer harness.deinit();
    harness.fixed_clock = true;
    harness.motion = true;

    inline for (.{ motion.Kind.menu, motion.Kind.sheet }) |kind| {
        var probe: Probe = .{ .kind = kind };
        try harness.settle(&probe, 2);
        try expectEqual(@as(?f32, null), probe.phase);
        probe.shown = true;
        try harness.frame(&probe);
        try std.testing.expectApproxEqAbs(@as(f32, 0), probe.phase.?, 0.0001);
        // Half way through its token it is moving, and eased: past half.
        const frames = framesFor(kind.duration());
        try harness.settle(&probe, frames / 2);
        try expect(probe.phase.? > 0.5 and probe.phase.? < 1);
        try harness.settle(&probe, frames - frames / 2);
        try expectEqual(@as(f32, 1), probe.phase.?);
    }
}

/// A page shown inside one holder, faded in when it changes.
const PageProbe = struct {
    page: usize = 0,
    alpha: f32 = 0,

    pub fn draw(self: *PageProbe) void {
        var box = dvui.box(@src(), .{}, .{ .expand = .both });
        defer box.deinit();
        const fade = motion.pageFade("test_page", self.page);
        defer fade.restore();
        self.alpha = dvui.alpha(1);
    }
};

test "a page switched to fades in over normal; the first page and a still editor do not fade" {
    var harness = harness_mod.openShared(allocator, 320, 240) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer harness.deinit();
    harness.fixed_clock = true;
    harness.motion = true;

    var probe: PageProbe = .{};
    try harness.frame(&probe);
    try expectEqual(@as(f32, 1), probe.alpha);
    probe.page = 1;
    try harness.frame(&probe);
    try expect(probe.alpha < 0.01);
    try harness.settle(&probe, framesFor(ds.motion.normal));
    try expectEqual(@as(f32, 1), probe.alpha);

    harness.motion = false;
    probe.page = 2;
    try harness.frame(&probe);
    try expectEqual(@as(f32, 1), probe.alpha);
}

/// Something drawn on some frames only, faded in each time it shows.
const FadeInProbe = struct {
    drawn: bool = false,
    alpha: f32 = 0,

    pub fn draw(self: *FadeInProbe) void {
        var box = dvui.box(@src(), .{}, .{ .expand = .both });
        defer box.deinit();
        if (!self.drawn) return;
        const fade = motion.fadeIn("test_fade_in", .menu);
        defer fade.restore();
        self.alpha = dvui.alpha(1);
    }
};

test "a row menu, a lane menu or the version line fades in over fast, and again each time it shows" {
    var harness = harness_mod.openShared(allocator, 320, 240) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer harness.deinit();
    harness.fixed_clock = true;
    harness.motion = true;

    var probe: FadeInProbe = .{ .drawn = true };
    try harness.frame(&probe);
    try expect(probe.alpha < 0.01);
    try harness.settle(&probe, framesFor(ds.motion.fast));
    try expectEqual(@as(f32, 1), probe.alpha);
    // Gone for a frame or two, then shown again: from nothing once more.
    probe.drawn = false;
    try harness.settle(&probe, 2);
    probe.drawn = true;
    try harness.frame(&probe);
    try expect(probe.alpha < 0.01);

    harness.motion = false;
    probe.drawn = false;
    try harness.settle(&probe, 2);
    probe.drawn = true;
    try harness.frame(&probe);
    try expectEqual(@as(f32, 1), probe.alpha);
}

test "the drawer slides on the default curve, turns around where it is, and arrives at once under reduced motion" {
    defer ds.motion.setReduced(false);
    ds.motion.setReduced(false);
    // The slide takes `normal`, like every other panel.
    try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(ds.motion.normal)) / 1_000_000, inspect_drawer.slide_seconds, 0.000001);
    var drawer = inspect_drawer.InspectDrawer{};
    drawer.state.open = true;
    drawer.advance(inspect_drawer.slide_seconds / 2);
    // Half the time is past half the way: eased out, not linear.
    try expect(drawer.slid() > 0.5 and drawer.slid() < 1);
    try std.testing.expectApproxEqAbs(ds.motion.default(0.5), drawer.slid(), 0.0001);
    // Closed half way: it goes back from where it is.
    const turned_at = drawer.slid();
    drawer.state.open = false;
    drawer.advance(inspect_drawer.slide_seconds / 20);
    try expect(drawer.slid() < turned_at and drawer.slid() > turned_at - 0.2);
    drawer.advance(inspect_drawer.slide_seconds);
    try expectEqual(@as(f32, 0), drawer.slid());

    ds.motion.setReduced(true);
    drawer.state.open = true;
    drawer.advance(0.001);
    try expectEqual(@as(f32, 1), drawer.slid());
}

test "reduced motion is an editor preference: it round-trips and reaches the design system and dvui" {
    const json = try settings.encode(allocator, .{ .reduced_motion = true });
    defer allocator.free(json);
    const back = try settings.parse(allocator, json);
    try expect(back.reduced_motion);
    try expect(back.appearancePreferences().reduced_motion);
    try expect(!(try settings.parse(allocator, "{}")).reduced_motion);

    var harness = harness_mod.openShared(allocator, 320, 240) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer harness.deinit();
    defer appearance.forget();
    _ = appearance.apply(harness.window(), .{ .reduced_motion = true });
    try expect(ds.motion.reduced());
    try expect(dvui.reduce_motion);
    _ = appearance.apply(harness.window(), .{ .reduced_motion = false });
    try expect(!ds.motion.reduced());
}

/// The preview pane over a sandbox project with the Settings sheet open, an
/// editor settings store with no file behind it (nothing on this machine is
/// written), and the frame loop's `appearance.apply` after every frame.
const SettingsFixture = struct {
    root: []u8,
    session: *ops_mod.Session,
    preview: preview_pane.PreviewPane,
    store: settings.Store,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    fn init(harness: *harness_mod.Harness) !SettingsFixture {
        var root: []u8 = undefined;
        try makeProject(&root);
        errdefer allocator.free(root);
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .root = root,
            .session = session,
            .preview = preview_pane.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = ops_mod.Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    fn deinit(self: *SettingsFixture) void {
        self.preview.deinit();
        self.session.deinit();
        allocator.free(self.root);
    }

    pub fn draw(self: *SettingsFixture) void {
        self.preview.settings_store = &self.store;
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.ctx.now += ops_mod.Session.fixed_dt;
    }

    /// One frame, then what the frame loop does before the next.
    fn frame(self: *SettingsFixture) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
        _ = appearance.apply(self.harness.window(), self.store.current.appearancePreferences());
    }

    fn settle(self: *SettingsFixture, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    /// Wheel the sheet down until `tag` is on screen, then click its middle.
    fn click(self: *SettingsFixture, tag: []const u8) !void {
        for (0..40) |_| {
            if (self.harness.window().tags.get(tag)) |found| {
                if (found.visible) break;
            }
            const sheet = self.harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
            const middle = sheet.rect.center();
            try self.harness.open();
            try self.harness.moveTo(middle.x, middle.y);
            try self.harness.wheel(-100);
            self.draw();
            try self.harness.close();
        } else return error.TagNotVisible;
        try self.settle(4);
        const found = self.harness.window().tags.get(tag) orelse return error.TagNotFound;
        const middle = found.rect.center();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        _ = appearance.apply(self.harness.window(), self.store.current.appearancePreferences());
        try self.settle(3);
    }
};

test "Settings → General → Appearance: the Reduced motion box saves the preference and stills the editor" {
    var harness = harness_mod.openShared(allocator, 1100, 900) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer harness.deinit();
    var fixture = try SettingsFixture.init(&harness);
    defer fixture.deinit();
    defer appearance.forget();
    // The person's editor moves; only the box stills it.
    harness.motion = true;
    harness.fixed_clock = true;
    try fixture.settle(4);
    fixture.preview.openSettings();
    try fixture.settle(framesFor(ds.motion.normal));
    try expect(!fixture.store.current.reduced_motion);
    try expect(!ds.motion.reduced());

    try fixture.click(settings_sheet.motion_tag);
    try expect(fixture.store.current.reduced_motion);
    try expect(ds.motion.reduced());
    try fixture.click(settings_sheet.motion_tag);
    try expect(!fixture.store.current.reduced_motion);
    try expect(!ds.motion.reduced());
}

/// Microseconds per frame over `frames` frames of `run`, toggling the F1
/// sheet every `toggle_every` frames (0: never).
fn timeFrames(run: *ui_dump.Run, frames: usize, toggle_every: usize) !f64 {
    const io = std.testing.io;
    const started = std.Io.Timestamp.now(io, .awake);
    for (0..frames) |index| {
        if (toggle_every > 0 and index % toggle_every == 0) {
            run.scene.preview.show_shortcuts = !run.scene.preview.show_shortcuts;
        }
        try run.settle(1);
    }
    const elapsed: f64 = @floatFromInt(started.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
    return elapsed / 1000 / @as(f64, @floatFromInt(frames));
}

test "motion pictures and costs, on request: the F1 sheet part way in, and a frame's cost still and moving" {
    // `ZIGAME_MOTION_SHOTS=<folder>` writes the pane at four points of the
    // sheet's rise; `ZIGAME_MOTION_MEASURE=1` prints what a frame costs with
    // nothing open, with the sheet coming and going, and the same still.
    const shots: ?[]const u8 = if (std.c.getenv("ZIGAME_MOTION_SHOTS")) |value| std.mem.span(value) else null;
    const measure = std.c.getenv("ZIGAME_MOTION_MEASURE") != null;
    if (shots == null and !measure) return error.SkipZigTest;

    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = ui_dump.Run.open(allocator, session, .preview, 1.75, .rest) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer run.deinit();
    run.harness.fixed_clock = true;
    run.harness.motion = true;
    try run.settle(ui_dump.Run.settle_frames);

    if (shots) |folder| {
        run.scene.preview.show_shortcuts = true;
        var drawn: usize = 0;
        for ([_]usize{ 1, 3, 6, 14 }) |at| {
            if (at > drawn + 1) try run.settle(at - drawn - 1);
            var image = try run.shot(allocator);
            defer image.deinit(allocator);
            drawn = at;
            var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrint(&name_buffer, "{s}/sheet-frame-{d:0>2}.png", .{ folder, at });
            try ui_dump.writeShot(allocator, image, path);
        }
        run.scene.preview.show_shortcuts = false;
        try run.settle(framesFor(ds.motion.normal));
    }

    if (measure) {
        const frames = 240;
        const idle = try timeFrames(&run, frames, 0);
        const moving = try timeFrames(&run, frames, framesFor(ds.motion.normal));
        run.harness.motion = false;
        const still_idle = try timeFrames(&run, frames, 0);
        const still_toggling = try timeFrames(&run, frames, framesFor(ds.motion.normal));
        std.debug.print(
            "motion measure (us/frame, preview at 1.75): idle {d:.0}, sheet coming and going {d:.0}; reduced motion: idle {d:.0}, same toggling {d:.0}\n",
            .{ idle, moving, still_idle, still_toggling },
        );
    }
}

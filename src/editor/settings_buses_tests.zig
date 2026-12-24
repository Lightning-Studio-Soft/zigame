//! **`/settings`'s audio buses and the status strip's "something is playing"
//! pill** (docs/AUDIO.md → "Buses").
//!
//! Written before the sheet existed (2026-09-06): the first run was
//! `error.TagNotFound` on `settings-sheet`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const settings_sheet = @import("settings_sheet.zig");
const reachPage = @import("settings_pages_tests.zig").reachPage;
const catalog = @import("settings_catalog.zig");
const input_sheet = @import("input_sheet.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const theme_dvui = @import("theme_dvui.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// **A real, if very short, WAV**: 16-bit mono at 8 kHz, 64 samples of silence.
const silent_wav = blk: {
    const samples = 64;
    const data_bytes = samples * 2;
    const silence: [data_bytes]u8 = @splat(0);
    break :blk "RIFF" ++
        std.mem.toBytes(@as(u32, 36 + data_bytes)) ++
        "WAVEfmt " ++
        std.mem.toBytes(@as(u32, 16)) ++
        std.mem.toBytes(@as(u16, 1)) ++
        std.mem.toBytes(@as(u16, 1)) ++
        std.mem.toBytes(@as(u32, 8000)) ++
        std.mem.toBytes(@as(u32, 16000)) ++
        std.mem.toBytes(@as(u16, 2)) ++
        std.mem.toBytes(@as(u16, 16)) ++
        "data" ++
        std.mem.toBytes(@as(u32, data_bytes)) ++
        silence;
};

// ─── The model ──────────────────────────────────────────────────────────────

test "the slider's fraction and the bus's gain agree in both directions" {
    // A slider that disagreed with itself would walk a bus every time the sheet
    // redrew, which is the shape of bug this pair exists to prevent.
    try std.testing.expectApproxEqAbs(@as(f32, 1), settings_sheet.volumeFromFraction(0.5), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), settings_sheet.volumeFromFraction(0), 0.0001);
    try std.testing.expectApproxEqAbs(settings_sheet.max_volume, settings_sheet.volumeFromFraction(1), 0.0001);
    for ([_]f32{ 0, 0.2, 0.5, 0.75, 1 }) |fraction| {
        const back = settings_sheet.fractionFromVolume(settings_sheet.volumeFromFraction(fraction));
        try std.testing.expectApproxEqAbs(fraction, back, 0.0001);
    }
    // Out of range, and not a number at all, both clamp rather than escaping —
    // `std.math.clamp(NaN, …)` returns the HIGH bound on this Zig master, so
    // the finite test comes first (the trap is in the toolchain skill).
    try std.testing.expectApproxEqAbs(@as(f32, 1), settings_sheet.fractionFromVolume(99), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), settings_sheet.fractionFromVolume(-1), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), settings_sheet.fractionFromVolume(std.math.nan(f32)), 0.0001);
}

/// Fill a kilobyte of stack with poison. Called between taking a slice and
/// reading it, so a slice into a dead frame cannot read as the right bytes.
fn scribble() void {
    var poison: [1024]u8 = undefined;
    @memset(&poison, 0xAA);
    // Enough of a use that the fill cannot be dropped.
    if (poison[0] != 0xAA) unreachable;
}

// ─── The sheet, in a real frame ─────────────────────────────────────────────

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Buses", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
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

    fn tagged(self: *Fixture, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    fn busVolume(self: *Fixture, name: []const u8) !f32 {
        const list = try self.session.ops().getBuses(allocator);
        defer Session.freeBuses(allocator, list);
        for (list) |row| {
            if (std.mem.eql(u8, row.name, name)) return row.volume;
        }
        return error.NoSuchBus;
    }
};

test "the sheet lists every bus the mixer has, master first" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    fixture.preview.openSettings();
    try fixture.settle(6);
    try expect(fixture.tagged(settings_sheet.sheet_tag) != null);
    try expect(fixture.tagged(settings_sheet.transparency_tag) != null);
    try clickSettings(&harness, &fixture, "settings.audio-tab");
    try expect(fixture.tagged(settings_sheet.first_bus_tag) != null);

    const list = fixture.preview.settings_sheet.slice();
    try expect(list.len >= 4);
    // `master` first: it is the one that turns everything down, and the sheet
    // shows the mix in the order the op reports it.
    try expectEqualStrings("master", list[0].name());
    try expect(fixture.preview.settings_sheet.find("music") != null);
    try expect(fixture.preview.settings_sheet.find("sfx") != null);
}

test "one transient sheet at a time: opening one closes the others" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    fixture.preview.openInput("");
    try fixture.settle(4);
    try expect(fixture.preview.input.open);
    try expect(fixture.tagged(input_sheet.sheet_tag) != null);

    // ⚠ They all centre on the same free area and all draw glass, so a second
    // one opens ON TOP of the first and the one underneath shows around its
    // edges — which reads as a rendering fault, not as two panels (live drive
    // at 175 %, 2026-09-06).
    fixture.preview.openSettings();
    try fixture.settle(4);
    try expect(!fixture.preview.input.open);
    try expect(fixture.preview.settings_sheet.open);
    try expect(fixture.tagged(input_sheet.sheet_tag) == null);
    try expect(fixture.tagged(settings_sheet.sheet_tag) != null);

    // …and the other way round.
    fixture.preview.openInput("");
    try fixture.settle(4);
    try expect(!fixture.preview.settings_sheet.open);
    try expect(fixture.tagged(settings_sheet.sheet_tag) == null);

    // …and `/assets` is one of them too.
    fixture.preview.openAssets("");
    try fixture.settle(4);
    try expect(!fixture.preview.input.open);
    try expect(fixture.preview.assets.open);
}

test "dragging a bus slider writes through set_bus_volume" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.audio-tab");
    try harness.wheelIntoView(&fixture, "audio.viewport", settings_sheet.first_bus_tag, 0);

    const before = try fixture.busVolume("master");
    const found = fixture.tagged(settings_sheet.first_bus_tag) orelse return error.NoSlider;
    const middle = found.rect.center();
    try harness.dragTo(
        &fixture,
        found.rect.x + found.rect.w * 0.9,
        middle.y,
        found.rect.x + found.rect.w * 0.2,
        middle.y,
        6,
    );
    try fixture.settle(3);

    const after = try fixture.busVolume("master");
    try expect(after < before - 0.05);
    // …and the sheet shows what the MIXER holds, not what the slider asked for.
    const shown = fixture.preview.settings_sheet.find("master") orelse return error.NoBus;
    try std.testing.expectApproxEqAbs(after, shown.volume, 0.0001);
    // The strip said what moved.
    try expect(fixture.preview.notice_len > 0);
}

test "the reduced-transparency box turns the blur off, with no store to persist it" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    // The environment wins over everything, so a machine that pinned an arm
    // cannot answer this question.
    const pinned = blk: {
        theme_dvui.forgetEnvironment();
        theme_dvui.setBackdropCapture(null);
        const on = theme_dvui.backdropCapture();
        theme_dvui.applyPreference(true);
        const off = theme_dvui.backdropCapture();
        theme_dvui.setBackdropCapture(null);
        break :blk on == off;
    };
    if (pinned) return error.SkipZigTest;
    defer theme_dvui.setBackdropCapture(null);

    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try expect(theme_dvui.backdropCapture());

    const found = fixture.tagged(settings_sheet.transparency_tag) orelse return error.NoCheckbox;
    const middle = found.rect.center();
    try harness.open();
    try harness.moveTo(middle.x, middle.y);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
    try expect(!theme_dvui.backdropCapture());
}

test "the status strip says something is playing, and stops saying it" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    // Silent: no pill. The control that makes the arm below mean something.
    try expect(fixture.tagged(preview_pane_mod.sound_pill_tag) == null);

    const game = blk: {
        var iterator = fixture.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const name = fixture.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "Game")) break :blk entity;
        }
        return error.NoGameEntity;
    };
    // ⚠ A real file: the mixer refuses one that is not there ("Resource does
    // not exist"), and a `Music` whose track never loaded is a `Music` the
    // strip is RIGHT to say nothing about — the test would then pass for the
    // wrong reason on the silent arm and fail on the playing one.
    try fixture.session.project.writeFile("assets/music/theme.wav", silent_wav);
    try fixture.session.ops().setComponent(.{
        .entity = game,
        .component = "Music",
        .fields_json = "{\"track\":\"assets/music/theme.wav\",\"fade_in\":0.2,\"looping\":true}",
    });
    try fixture.session.ops().setPlayState(.playing);
    try fixture.settle(30);
    try expect(fixture.tagged(preview_pane_mod.sound_pill_tag) != null);

    // ⚠ **And the pill's TEXT is the track's name, not nine boxes.**
    // `musicPlaying` used to capture the record's `Track` BY VALUE
    // (`record.active orelse continue`), so the name it handed back pointed
    // into a stack frame that was already gone: the strip drew a pill of the
    // right width full of missing-glyph boxes, and nothing in the suite could
    // see it because the slice's LENGTH was right (live drive at 175 %,
    // 2026-09-06). Asserted at the engine's own door, which is where the bug
    // was.
    {
        const sound = fixture.session.audio orelse return error.NoAudioEngine;
        const playing = sound.musicPlaying() orelse return error.NothingPlaying;
        // ⚠ **Clobber the stack before reading the slice.** A dangling slice
        // into a returned function's frame reads CORRECTLY if nothing has used
        // that memory since — which is why the plain assertion below passed on
        // a machine where the strip drew nine missing-glyph boxes. `scribble`
        // fills the frames a returned `musicPlaying` would have left behind,
        // so the read is of the map's bytes or of poison, never of luck.
        scribble();
        try expectEqualStrings("assets/music/theme.wav", playing.track);
        for (playing.track) |byte| try expect(byte >= 0x20 and byte < 0x7f);
    }

    try fixture.session.ops().setPlayState(.stopped);
    try fixture.settle(6);
    try expect(fixture.tagged(preview_pane_mod.sound_pill_tag) == null);
}

// ─── The picture ────────────────────────────────────────────────────────────

/// `blessTagged` lives in `input_sheet_tests.zig` because it names the
/// `ui_paths` build option, which only the full TEST module has — a file the
/// engine can reach may not import it.
const fixtures = @import("input_sheet_tests.zig");

test "project metadata editor validates saves resets and preserves the window draft at every layout" {
    const View = struct { w: u32, h: u32, scale: f32 };
    for ([_]View{ .{ .w = 1920, .h = 1440, .scale = 1 }, .{ .w = 1920, .h = 1440, .scale = 1.75 }, .{ .w = 1280, .h = 720, .scale = 1.75 } }, 0..) |view, index| {
        var harness = try harness_mod.openShared(allocator, view.w, view.h);
        defer harness.deinit();
        harness.scale = view.scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        const pixels: [16 * 16 * 4]u8 = @splat(255);
        const icon = try @import("../image/png.zig").encodeRgba(allocator, 16, 16, &pixels);
        defer allocator.free(icon);
        const path = try fixture.session.project.resolve(allocator, "assets/icon.png");
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = icon });
        try fixture.settle(8);
        fixture.preview.openSettings();
        try fixture.settle(8);
        try clickSettings(&harness, &fixture, "settings.window-tab");
        try typeSetting(&harness, &fixture, "settings.window.title", "Unsaved window title");
        try clickSettings(&harness, &fixture, "settings.metadata.open");
        const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(before);
        try typeSetting(&harness, &fixture, "metadata.version", "1..2");
        try clickSettings(&harness, &fixture, "metadata.apply");
        try expect(fixture.tagged("metadata.problem") != null);
        const refused = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(refused);
        try expectEqualStrings(before, refused);
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try typeSetting(&harness, &fixture, "metadata.version", "1.2.3-beta.1");
        try typeSetting(&harness, &fixture, "metadata.author", "Moon Studio");
        try typeSetting(&harness, &fixture, "metadata.icon", "assets/missing.png");
        try clickSettings(&harness, &fixture, "metadata.apply");
        try expect(fixture.tagged("metadata.problem") != null);
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try typeSetting(&harness, &fixture, "metadata.icon", "assets/icon.png");
        try clickSettings(&harness, &fixture, "metadata.apply");
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        const saved = try fixture.session.project.manifest().metadataSettings();
        try expectEqualStrings("1.2.3-beta.1", saved.version);
        try expectEqualStrings("Moon Studio", saved.author);
        try expectEqualStrings("assets/icon.png", saved.icon);
        try fixture.settle(24);
        if (index > 0) try fixtures.blessTagged(&harness, &fixture, if (index == 1) "settings_metadata@1.75" else "settings_metadata_compact@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
        try clickSettings(&harness, &fixture, "settings.window-tab");
        try expect(fixture.tagged("settings.window.title") != null);
        try expectEqualStrings("Unsaved window title", std.mem.sliceTo(&fixture.preview.settings_sheet.window_page.title, 0));
        try clickSettings(&harness, &fixture, "settings.metadata.open");
        try clickSettings(&harness, &fixture, "metadata.reset");
        try expectEqualStrings("Moon Studio", fixture.session.project.manifest().author.?);
        try clickSettings(&harness, &fixture, "metadata.apply");
        const reset = try fixture.session.project.manifest().metadataSettings();
        try expectEqualStrings("0.0.0", reset.version);
        try expectEqualStrings("", reset.author);
        try expectEqualStrings("", reset.icon);
    }
}

test "project rendering settings editor applies valid drafts and resets through shared operations" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try clickSettings(&harness, &fixture, "settings.rendering-tab");
        const exposure_rect = fixture.tagged("rendering.exposure").?.rect;
        const viewport_rect = fixture.tagged("rendering.viewport").?.rect;
        try expect(exposure_rect.x + exposure_rect.w <= viewport_rect.x + viewport_rect.w - 12 * scale);
        try clickSettings(&harness, &fixture, "rendering.enabled");
        try clickSettings(&harness, &fixture, "rendering.tonemap.reinhard");
        const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(before);
        try typeSetting(&harness, &fixture, "rendering.exposure", "33");
        try clickSettings(&harness, &fixture, "rendering.apply");
        try expect(fixture.tagged("rendering.problem") != null);
        const invalid = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(invalid);
        try expectEqualStrings(before, invalid);
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try typeSetting(&harness, &fixture, "rendering.exposure", "1.5");
        try clickSettings(&harness, &fixture, "rendering.apply");
        const post = fixture.session.project.manifest().rendering.?.post_process.?;
        try expect(post.enabled);
        try expectEqual(@as(f32, 1.5), post.exposure);
        try expectEqualStrings("reinhard", @tagName(post.tonemap));
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        try fixture.settle(24);
        if (scale == 1.75) try fixtures.blessTagged(&harness, &fixture, "settings_rendering@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
        try clickSettings(&harness, &fixture, "rendering.enabled");
        try clickSettings(&harness, &fixture, "rendering.apply");
        const disabled = fixture.session.project.manifest().rendering.?.post_process.?;
        try expect(!disabled.enabled);
        try expectEqual(@as(f32, 1.5), disabled.exposure);
        try clickSettings(&harness, &fixture, "rendering.reset");
        try expect(fixture.session.project.manifest().rendering.?.post_process != null);
        try clickSettings(&harness, &fixture, "rendering.apply");
        try expect(fixture.session.project.manifest().rendering.?.post_process == null);
    }
}

test "project rendering settings editor reaches the last controls at compact 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setRenderingSettings("{\"post_process\":{\"exposure\":1.5}}");
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.rendering-tab");
    for (0..20) |_| {
        const clip = fixture.tagged("rendering.viewport").?.rect;
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.moveTo(clip.center().x, clip.center().y);
        try harness.wheel(-160);
        fixture.draw();
        try harness.close();
        try fixture.settle(4);
    }
    // The last of them is in sight where the page ends.
    try expect(fixture.tagged("rendering.texture_streaming").?.visible);
    try typeSetting(&harness, &fixture, "rendering.texture_budget", "3000");
    const budget_rect = fixture.tagged("rendering.texture_budget").?.rect;
    const viewport_rect = fixture.tagged("rendering.viewport").?.rect;
    try expect(budget_rect.x + budget_rect.w <= viewport_rect.x + viewport_rect.w - 12 * harness.scale);
    try clickSettings(&harness, &fixture, "rendering.texture_streaming");
    try typeSetting(&harness, &fixture, "rendering.grain_seed", "12");
    try clickSettings(&harness, &fixture, "rendering.fxaa");
    try clickSettings(&harness, &fixture, "rendering.apply");
    const rendering = fixture.session.project.manifest().rendering.?;
    const saved = rendering.post_process.?;
    try expectEqual(@as(f32, 12), saved.grain_seed);
    try expect(saved.fxaa);
    try expectEqual(@as(u32, 3000), rendering.textures.?.budget_mb);
    try expect(!rendering.textures.?.streaming);
    try expect(fixture.tagged("rendering.apply").?.visible);
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_rendering_compact@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
}

test "project rendering settings editor keeps the saved effects it has no row for" {
    // The page drafts exposure, grading and FXAA; a project can also carry
    // effects set through the CLI or the agent (SSAO). Applying a draft must
    // not quietly reset those to their defaults.
    var harness = try harness_mod.openShared(allocator, 1920, 1440);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setRenderingSettings("{\"post_process\":{\"exposure\":1.5,\"ssao\":0.6,\"ssao_radius\":1.2},\"textures\":{\"budget_mb\":1536}}");
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.rendering-tab");
    try typeSetting(&harness, &fixture, "rendering.exposure", "2");
    try clickSettings(&harness, &fixture, "rendering.apply");
    const saved = fixture.session.project.manifest().rendering.?.post_process.?;
    try expectEqual(@as(f32, 2), saved.exposure);
    try expectEqual(@as(f32, 0.6), saved.ssao);
    try expectEqual(@as(f32, 1.2), saved.ssao_radius);
    try expectEqual(@as(u32, 1536), fixture.session.project.manifest().rendering.?.textures.?.budget_mb);
}

test "the rendering page says what textures may take, and writes it only when it was changed" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.rendering-tab");
    const manifest = fixture.session.project.manifest();

    // The textures alone: no effects come with them.
    try typeSetting(&harness, &fixture, "rendering.texture_budget", "1024");
    try clickSettings(&harness, &fixture, "rendering.texture_streaming");
    try clickSettings(&harness, &fixture, "rendering.apply");
    try expect(manifest.rendering.?.post_process == null);
    try expectEqual(@as(u32, 1024), manifest.rendering.?.textures.?.budget_mb);
    try expect(!manifest.rendering.?.textures.?.streaming);

    // What it cannot be is said, and nothing is written.
    try typeSetting(&harness, &fixture, "rendering.texture_budget", "0");
    try clickSettings(&harness, &fixture, "rendering.apply");
    try expect(fixture.tagged("rendering.problem").?.visible);
    try expectEqual(@as(u32, 1024), manifest.rendering.?.textures.?.budget_mb);

    // Reset drafts the defaults; Apply takes what is saved away, which is them.
    try clickSettings(&harness, &fixture, "rendering.reset");
    try expect(!manifest.rendering.?.textures.?.streaming);
    try clickSettings(&harness, &fixture, "rendering.apply");
    try expectEqual(null, manifest.rendering.?.textures);
    const defaults = manifest.rendering.?.resolved().textures.?;
    try expectEqual(@as(u32, 2048), defaults.budget_mb);
    try expect(defaults.streaming);
}

test "applying an effect leaves the textures to who changed them meanwhile" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.rendering-tab");
    // The agent sets a budget while an effect is being drafted.
    try typeSetting(&harness, &fixture, "rendering.exposure", "2");
    try fixture.session.ops().setRenderingSettings("{\"textures\":{\"budget_mb\":512}}");
    try clickSettings(&harness, &fixture, "rendering.apply");
    const saved = fixture.session.project.manifest().rendering.?;
    try expectEqual(@as(f32, 2), saved.post_process.?.exposure);
    try expectEqual(@as(u32, 512), saved.textures.?.budget_mb);
    // The page says so from then on.
    try expectEqualStrings("512", fixture.preview.settings_sheet.rendering_page.keys.text(.texture_budget));
}

test "project rendering settings editor leaves the size of the scene and its air alone when an effect is applied" {
    // Apply wrote the page's whole draft, in which the two keys it had no row
    // for were null, and null takes a key out of project.json.
    var harness = try harness_mod.openShared(allocator, 1920, 1440);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setRenderingSettings("{\"resolution\":{\"scale\":0.67,\"frame_rate\":60},\"air_quality\":\"high\"}");
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.rendering-tab");
    try typeSetting(&harness, &fixture, "rendering.exposure", "2");
    try clickSettings(&harness, &fixture, "rendering.apply");
    const saved = fixture.session.project.manifest().rendering.?;
    try expectEqual(@as(f32, 2), saved.post_process.?.exposure);
    const resolution = saved.resolution orelse return error.ResolutionErased;
    try expectEqual(@as(f32, 0.67), resolution.scale);
    try expectEqual(@as(f32, 60), resolution.frame_rate);
    try expectEqualStrings("high", @tagName(saved.air_quality orelse return error.AirQualityErased));
}

test "project audio settings can be authored without changing runtime volumes until Apply" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.session.ops().setAudioSettings("{\"buses\":{\"music\":2.5}}");
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try clickSettings(&harness, &fixture, "settings.audio-tab");
        const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(before);
        try typeSetting(&harness, &fixture, "audio.gain.0", "invalid");
        try clickSettings(&harness, &fixture, "audio.apply");
        try expect(fixture.tagged("audio.problem") != null);
        const invalid = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(invalid);
        try expectEqualStrings(before, invalid);
        try typeSetting(&harness, &fixture, "audio.gain.0", "0.5");
        try clickSettings(&harness, &fixture, "audio.add");
        try typeSetting(&harness, &fixture, "audio.name.5", "ambience");
        try typeSetting(&harness, &fixture, "audio.gain.5", "0.25");
        try expectEqual(@as(?f32, null), fixture.session.audio.?.busVolume("ambience"));
        try expectEqual(@as(f32, 1), fixture.session.audio.?.masterVolume());
        try clickSettings(&harness, &fixture, "audio.apply");
        try expectEqual(@as(?f32, 0.25), fixture.session.audio.?.busVolume("ambience"));
        try expectEqual(@as(?f32, 2.5), fixture.session.audio.?.busVolume("music"));
        try expectEqual(@as(f32, 0.5), fixture.session.audio.?.masterVolume());
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        try typeSetting(&harness, &fixture, "audio.name.5", "wind");
        try clickSettings(&harness, &fixture, "audio.apply");
        try expectEqual(@as(?f32, null), fixture.session.audio.?.busVolume("ambience"));
        try expectEqual(@as(?f32, 0.25), fixture.session.audio.?.busVolume("wind"));
        try clickSettings(&harness, &fixture, "audio.remove.5");
        try clickSettings(&harness, &fixture, "audio.apply");
        try expectEqual(@as(?f32, null), fixture.session.audio.?.busVolume("wind"));
        var reopened = try Project.open(allocator, fixture.root);
        defer reopened.deinit();
        try expectEqual(@as(?f32, 2.5), reopened.manifest().audio.?.buses.map.get("music"));
        try expectEqual(@as(?f32, null), reopened.manifest().audio.?.buses.map.get("wind"));
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| std.debug.print("audio settings lint: {s}:{d}: {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}

test "project audio settings reach the ninth bus in a compact editor at 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setAudioSettings("{\"buses\":{\"a\":1,\"b\":1,\"c\":1,\"d\":1}}");
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.audio-tab");
    for (0..6) |_| {
        const clip = fixture.tagged("audio.viewport").?.rect;
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.moveTo(clip.center().x, clip.center().y);
        try harness.wheel(-160);
        fixture.draw();
        try harness.close();
        try fixture.settle(4);
    }
    try typeSetting(&harness, &fixture, "audio.gain.8", "0.5");
    try clickSettings(&harness, &fixture, "audio.apply");
    try expectEqual(@as(?f32, 0.5), fixture.session.audio.?.busVolume("d"));
    try expect(fixture.tagged("audio.apply").?.visible);
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_audio_compact@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
}

test "project audio settings fixture shows saved starting gains at 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1920, 1440);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setAudioSettings("{\"buses\":{\"master\":0.8,\"music\":2.5,\"voice\":0.6}}");
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.audio-tab");
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_audio@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
}

test "project physics settings can be authored through the sheet and collision matrix" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try clickSettings(&harness, &fixture, "settings.physics-tab");
        try clickSettings(&harness, &fixture, "physics.mode.2d");
        const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(before);
        try typeSetting(&harness, &fixture, "physics.gravity.y", "bad");
        try clickSettings(&harness, &fixture, "physics.apply");
        const unchanged = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(unchanged);
        try expectEqualStrings(before, unchanged);
        try expect(fixture.tagged("physics.problem") != null);
        try typeSetting(&harness, &fixture, "physics.gravity.y", "-3");
        try clickSettings(&harness, &fixture, "physics.layers");
        try clickSettings(&harness, &fixture, "physics.layer.add");
        try typeSetting(&harness, &fixture, "physics.layer.1", "player");
        try clickSettings(&harness, &fixture, "physics.layer.add");
        try typeSetting(&harness, &fixture, "physics.layer.2", "ghost");
        try clickSettings(&harness, &fixture, "physics.pair.1.2");
        try clickSettings(&harness, &fixture, "physics.apply");
        var reopened = try Project.open(allocator, fixture.root);
        defer reopened.deinit();
        const saved = try reopened.manifest().physicsSettings();
        try expectEqual(@import("../project/physics_settings.zig").Mode.@"2d", saved.mode);
        try expectEqual(@as(f32, -3), saved.gravity[1]);
        try expectEqual(@as(usize, 1), saved.collision.ignore.len);
        try expectEqualStrings("player", saved.collision.ignore[0][0]);
        try expectEqualStrings("ghost", saved.collision.ignore[0][1]);
        const matrix = fixture.session.physics.?.layerMatrix();
        try expect(!matrix.collide(matrix.indexOf("player").?, matrix.indexOf("ghost").?));
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        try clickSettings(&harness, &fixture, "physics.layer.add");
        try typeSetting(&harness, &fixture, "physics.layer.3", "wall");
        try clickSettings(&harness, &fixture, "physics.pair.2.3");
        try clickSettings(&harness, &fixture, "physics.remove.1");
        try clickSettings(&harness, &fixture, "physics.apply");
        const edited = try fixture.session.project.manifest().physicsSettings();
        try expectEqual(@as(usize, 1), edited.collision.ignore.len);
        try expectEqualStrings("ghost", edited.collision.ignore[0][0]);
        try expectEqualStrings("wall", edited.collision.ignore[0][1]);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| std.debug.print("physics settings lint: {s}:{d}: {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}

test "project physics settings fit a compact editor at 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(24);
    fixture.preview.openSettings();
    try fixture.settle(12);
    try clickSettings(&harness, &fixture, "settings.physics-tab");
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_physics_compact@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
}

test "project physics settings reach the last row and column of a sixteen-layer matrix" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setPhysicsSettings(
        \\{"collision":{"layers":["default","layer1","layer2","layer3","layer4","layer5","layer6","layer7","layer8","layer9","layer10","layer11","layer12","layer13","layer14","layer15"]}}
    );
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try clickSettings(&harness, &fixture, "settings.physics-tab");
    try clickSettings(&harness, &fixture, "physics.layers");
    for (0..8) |_| {
        const clip = fixture.tagged("physics.viewport").?.rect;
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.moveTo(clip.center().x, clip.center().y);
        _ = try harness.window().addEventMouseWheel(-160, .horizontal, .mouse);
        fixture.draw();
        try harness.close();
        try fixture.settle(4);
    }
    const target = fixture.tagged("physics.pair.0.15").?;
    const clip = fixture.tagged("physics.viewport").?.rect;
    try expect(target.visible and target.rect.center().x > clip.x and target.rect.center().x < clip.x + clip.w);
    try clickSettings(&harness, &fixture, "physics.pair.0.15");
    for (0..8) |_| {
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.moveTo(clip.center().x, clip.center().y);
        try harness.wheel(-160);
        fixture.draw();
        try harness.close();
        try fixture.settle(4);
    }
    const last = fixture.tagged("physics.pair.15.15").?;
    try expect(last.visible and last.rect.center().y > clip.y and last.rect.center().y < clip.y + clip.h);
    try clickSettings(&harness, &fixture, "physics.pair.15.15");
    try clickSettings(&harness, &fixture, "physics.apply");
    const saved = try fixture.session.project.manifest().physicsSettings();
    try expectEqual(@as(usize, 16), saved.collision.layerCount());
    try expectEqual(@as(usize, 2), saved.collision.ignore.len);
    try expectEqualStrings("default", saved.collision.ignore[0][0]);
    try expectEqualStrings("layer15", saved.collision.ignore[0][1]);
    try expectEqualStrings("layer15", saved.collision.ignore[1][0]);
    try expectEqualStrings("layer15", saved.collision.ignore[1][1]);
    var lint = try harness.lintUi(&fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| std.debug.print("physics matrix lint: {s}:{d}: {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    try expectEqual(@as(usize, 0), lint.findings.items.len);
}

test "project physics settings collision matrix fixture at 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1920, 1440);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setPhysicsSettings("{\"collision\":{\"layers\":[\"default\",\"player\",\"enemy\"],\"ignore\":[[\"player\",\"player\"]]}}");
    try fixture.settle(24);
    fixture.preview.openSettings();
    try fixture.settle(12);
    try clickSettings(&harness, &fixture, "settings.physics-tab");
    try clickSettings(&harness, &fixture, "physics.layers");
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_collision@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
}

test "window settings can be edited by pointer and keyboard without saving invalid drafts" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try clickSettings(&harness, &fixture, "settings.window-tab");
        const before = try fixture.session.project.readFile(allocator, "project.json", 65536);
        defer allocator.free(before);
        try typeSetting(&harness, &fixture, "settings.window.width", "0");
        try clickSettings(&harness, &fixture, "settings.window.apply");
        const rejected = try fixture.session.project.readFile(allocator, "project.json", 65536);
        defer allocator.free(rejected);
        try expectEqualStrings(before, rejected);
        try expect(fixture.tagged("settings.window.problem") != null);
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try typeSetting(&harness, &fixture, "settings.window.title", "Moon game");
        try typeSetting(&harness, &fixture, "settings.window.width", "800");
        try typeSetting(&harness, &fixture, "settings.window.height", "600");
        try clickSettings(&harness, &fixture, "settings.window.fullscreen");
        try clickSettings(&harness, &fixture, "settings.window.vsync");
        try clickSettings(&harness, &fixture, "settings.window.apply");
        try expect(fixture.tagged("settings.window.problem") == null);
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        var reopened = try Project.open(allocator, fixture.root);
        defer reopened.deinit();
        const saved = reopened.manifest().window.?;
        try expectEqualStrings("Moon game", saved.title);
        try expectEqual(@as(u32, 800), saved.width);
        try expectEqual(@as(u32, 600), saved.height);
        try expect(saved.fullscreen);
        try expect(!saved.vsync);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| std.debug.print("window settings lint: {s}:{d}: {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}

/// Wheels the open page to `tag`, from its top, as a person looks for a control
/// that is not on screen.
fn reveal(harness: *Harness, fixture: *Fixture, tag: []const u8) !void {
    for ([_][]const u8{ "window.viewport", "metadata.viewport", "rendering.viewport", "performance.viewport", "physics.viewport", "audio.viewport", "network.viewport" }) |viewport| {
        const outer = fixture.tagged(viewport) orelse continue;
        const found = fixture.tagged(tag) orelse return;
        // Beside the page: an entry of the list, which may end lower than it.
        if (found.rect.x + found.rect.w <= outer.rect.x) return;
        const middle = found.rect.center().y;
        // Under the page: its footer.
        if (found.rect.y >= outer.rect.y + outer.rect.h and found.visible) return;
        if (found.visible and middle > outer.rect.y and middle < outer.rect.y + outer.rect.h) return;
        for (0..12) |_| {
            try harness.open();
            errdefer if (harness.encoder != null) harness.close() catch {};
            try harness.moveTo(outer.rect.center().x, outer.rect.center().y);
            try harness.wheel(160);
            fixture.draw();
            try harness.close();
        }
        try harness.wheelIntoView(fixture, viewport, tag, 0);
        // The last notches may move a page further than a compact window shows of
        // it: then back, a little at a time.
        for (0..16) |_| {
            const now = fixture.tagged(tag) orelse return;
            if (now.visible and now.rect.center().y > outer.rect.y) return;
            try harness.open();
            errdefer if (harness.encoder != null) harness.close() catch {};
            try harness.moveTo(outer.rect.center().x, outer.rect.center().y);
            try harness.wheel(20);
            fixture.draw();
            try harness.close();
            try fixture.settle(2);
        }
        return error.TagNotVisible;
    }
}

fn clickSettings(harness: *Harness, fixture: *Fixture, tag: []const u8) !void {
    try reachPage(harness, fixture, tag);
    try reveal(harness, fixture, tag);
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(4);
}

test "window settings fit a compact editor at 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(24);
    fixture.preview.openSettings();
    try fixture.settle(12);
    try clickSettings(&harness, &fixture, "settings.window-tab");
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_window_compact@1.75", settings_sheet.sheet_tag, 8, &settings_sheet.source_files, 0);
    try clickSettings(&harness, &fixture, "settings.window.fullscreen");
    try clickSettings(&harness, &fixture, "settings.window.vsync");
    try clickSettings(&harness, &fixture, "settings.window.apply");
    const saved = fixture.session.project.manifest().window.?;
    try expect(saved.fullscreen and !saved.vsync);
}

fn typeSetting(harness: *Harness, fixture: *Fixture, tag: []const u8, value: []const u8) !void {
    try clickSettings(harness, fixture, tag);
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.selectAll();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.typeText(value);
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

/// Where the text of the visible widget showing `text` starts, logical, or null.
fn textStart(dump: anytype, text: []const u8) ?f32 {
    for (dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.eql(u8, widget.text, text)) return widget.content.x;
    }
    return null;
}

test "every setting's name starts on one text column, on every page, at 1.0 and 1.75" {
    // Switching from one page to another must not move the column the eye reads
    // down: each page had drawn its labels with an inset of its own.
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 2560, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(12);
        fixture.preview.openSettings();
        try fixture.settle(12);
        var column: ?f32 = null;
        var misplaced: usize = 0;
        for (std.enums.values(settings_sheet.Page)) |page| {
            // The binding editor is a table of its own.
            if (page == .input) continue;
            try clickSettings(&harness, &fixture, page.tag());
            try fixture.settle(6);
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            var found: usize = 0;
            for (std.enums.values(catalog.Setting)) |setting| {
                // Its row is named by the version, and its name is on the button.
                if (setting == .check_now) continue;
                const info = setting.info();
                if (info.page != page) continue;
                const start = textStart(&lint.dump, info.name) orelse continue;
                found += 1;
                const wanted = column orelse start;
                column = wanted;
                if (@abs(start - wanted) <= 0.5) continue;
                std.debug.print("@{d} {s}: \"{s}\" starts at {d:.2}, the others at {d:.2}\n", .{ scale, @tagName(page), info.name, start, wanted });
                misplaced += 1;
            }
            if (found == 0) {
                std.debug.print("@{d} {s}: none of its settings' names is on the page\n", .{ scale, @tagName(page) });
                misplaced += 1;
            }
        }
        try expectEqual(@as(usize, 0), misplaced);
    }
}

test "the /settings sheet, at 175 %" {
    var harness = try harness_mod.openShared(allocator, 1100 * 7 / 4, 900 * 7 / 4);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(24);
    fixture.preview.openSettings();
    try fixture.settle(24);
    try fixtures.blessTagged(
        &harness,
        &fixture,
        "settings_sheet@1.75",
        settings_sheet.sheet_tag,
        8,
        &settings_sheet.source_files,
        0,
    );
}

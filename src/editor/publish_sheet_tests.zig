//! **`/publish`'s own rows**,
//! through both panes with a real synthetic mouse and real keys at 1.0 and
//! 1.75: the itch.io field, a target this machine cannot build, the last
//! target that cannot be turned off, and the sheet's fixture after a build.
//! The gate (`gate14_tests.zig`) walks the release itself; these are the rows
//! around it.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const chat_pane = @import("chat_pane.zig");
const publish_sheet = @import("publish_sheet.zig");
const input_sheet_tests = @import("input_sheet_tests.zig");
const tour_pane_tests = @import("tour_pane_tests.zig");
const layout = @import("layout.zig");
const publish_settings = @import("../project/publish_settings.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const publish_ops = @import("../ops/publish_ops.zig");
const fixture = @import("../ops/gate14/fixture.zig");
const sign = @import("../package/manifest_sign.zig");
const blocking_io = @import("../util/blocking_io.zig");
const signing_support = @import("../package/signing_test_support.zig");
const butler_install = @import("../package/butler_install.zig");
const butler = @import("../package/publish_butler.zig");
const ui_lint = @import("ui_lint.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The gate's game (icon, settings, key, two checkpoints) under both panes,
/// with stand-in launchers for Windows and this machine and no butler anywhere.
const Sheet = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    launcher: []u8,
    /// This machine's own target's stand-in, in a folder of its own: never
    /// this test binary, hundreds of megabytes to bundle in a Debug build.
    host_launcher: []u8 = &.{},
    runtimes: [1]publish_ops.Runtime = undefined,
    recorder: publish_sheet.Recorder = .{},
    /// The person's signing setup: a file in the sandbox, never the
    /// machine's own.
    signing_config: []u8 = &.{},
    /// Connect itch.io's machine (`connectable`): an empty PATH, a home and a
    /// tools folder in the sandbox, a fake broth and a fake Windows.
    bin: []u8 = &.{},
    home: []u8 = &.{},
    tools: []u8 = &.{},
    archive: []u8 = &.{},
    pin_hex: [64]u8 = undefined,
    broth: fixture.FakeBroth = undefined,
    windows: fixture.FakeWindows = .{},

    fn init(harness: *Harness) !*Sheet {
        if (!fixture.hasGit()) return error.SkipZigTest;
        const self = try allocator.create(Sheet);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(sandbox);
        const root = try std.fs.path.join(allocator, &.{ sandbox, "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", fixture.game_name, .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const launcher = try std.fs.path.join(allocator, &.{ sandbox, "zigame.exe" });
        errdefer allocator.free(launcher);
        try Dir.cwd().writeFile(io, .{ .sub_path = launcher, .data = fixture.fake_launcher_contents });
        self.* = .{ .tmp = tmp, .sandbox = sandbox, .root = root, .session = session, .scene = undefined, .harness = harness, .launcher = launcher };
        self.signing_config = try std.fs.path.join(allocator, &.{ sandbox, "config", "zigame", "signing.json" });
        session.signing_config = self.signing_config;
        self.runtimes = .{.{ .target = .windows, .path = self.launcher }};
        const host_dir = try std.fs.path.join(allocator, &.{ sandbox, "host" });
        defer allocator.free(host_dir);
        try Dir.cwd().createDirPath(io, host_dir);
        self.host_launcher = try fixture.standInLauncher(allocator, host_dir, builtin.os.tag);
        session.publish_host = .{
            // A PATH and a HOME with nothing in them: no butler, no login.
            .env = fixture.envWith(sandbox, sandbox),
            .runtimes = &self.runtimes,
            .launcher = self.host_launcher,
            .customize_windows_executable = false,
            // No ISCC, appimagetool or hdiutil of this machine, and no download
            // or runtime this machine's own cache holds.
            .tools_env = .{},
            .fetch_runtimes = false,
            .runtime_cache = sandbox,
        };
        try fixture.prepareGame(allocator, session, sign.generate(io));
        self.scene = try ui_dump.Scene.create(allocator, harness, session);
        self.scene.preview.publish_sheet.recorder = &self.recorder;
        return self;
    }

    /// **Connect itch.io's machine**: no butler on PATH, a home and a tools
    /// folder of the sandbox's own, broth and Windows faked (this machine's
    /// channel; itch corp. signed it; the checksum pinned to the fake archive
    /// elsewhere). Nothing reaches the network or the person's home.
    fn connectable(self: *Sheet) !void {
        self.bin = try std.fs.path.join(allocator, &.{ self.sandbox, "bin" });
        try Dir.cwd().createDirPath(io, self.bin);
        self.home = try std.fs.path.join(allocator, &.{ self.sandbox, "home" });
        try Dir.cwd().createDirPath(io, self.home);
        self.tools = try std.fs.path.join(allocator, &.{ self.sandbox, "LocalAppData", "zigame", "tools" });
        const channel = butler_install.Channel.host() orelse return error.SkipZigTest;
        self.archive = try fixture.fakeButlerArchive(allocator, self.sandbox, channel);
        self.broth = .{ .channel = channel.key(), .version = "15.31.0", .archive = self.archive };
        self.session.publish_host.env = fixture.envWithTools(self.bin, self.home, self.tools);
        self.session.publish_host.broth = self.broth.fetcher();
        self.session.publish_host.authenticode = self.windows.verifier();
        self.session.publish_host.butler_pin = fixture.pinOf(self.archive, "15.31.0", &self.pin_hex);
    }

    /// Where Connect installs butler in the sandbox. Caller frees.
    fn installedDir(self: *const Sheet) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.tools, butler_install.install_dir_name });
    }

    /// Frames until `done` says so (a child process answering), with a
    /// short rest between them and no deadline: butler runs on its own, and
    /// a busy machine starts it seconds late.
    fn settleUntil(self: *Sheet, comptime done: fn (*Sheet) bool, what: []const u8) !void {
        var patience: Patience = .start(io, what);
        while (!done(self)) {
            _ = patience.due();
            try self.settle(1);
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
    }

    fn deinit(self: *Sheet) void {
        self.scene.destroy();
        self.session.deinit();
        allocator.free(self.bin);
        allocator.free(self.home);
        allocator.free(self.tools);
        allocator.free(self.archive);
        allocator.free(self.launcher);
        allocator.free(self.host_launcher);
        allocator.free(self.signing_config);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Sheet) void {
        self.scene.draw();
        if (self.scene.chat.takeSheetRequest()) |request| {
            if (request.which == .publish) self.scene.preview.openPublish();
        }
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn settle(self: *Sheet, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn hasTag(self: *Sheet, name: []const u8) bool {
        return self.harness.window().tags.get(name) != null;
    }

    fn click(self: *Sheet, tag: []const u8) !void {
        if (!self.hasTag(tag)) {
            std.debug.print("@{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, tag });
            return error.NoSuchTag;
        }
        try self.harness.open();
        try self.harness.moveToTag(tag);
        self.draw();
        try self.harness.close();
        try self.settle(2);
        try self.harness.open();
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn typeText(self: *Sheet, text: []const u8) !void {
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn key(self: *Sheet, code: dvui.enums.Key) !void {
        try self.harness.open();
        try self.harness.pressKey(code);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn open(self: *Sheet) !void {
        try self.click(chat_pane.composer_tag);
        try self.typeText("/publish");
        try self.key(.enter);
        try self.settle(2);
        if (!self.hasTag(publish_sheet.sheet_tag)) return error.SheetNotOpen;
    }

    fn sheet(self: *Sheet) *publish_sheet.PublishSheet {
        return &self.scene.preview.publish_sheet;
    }

    fn lintFindings(self: *Sheet, what: []const u8) !usize {
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
        try self.settle(3);
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ what, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        return lint.findings.items.len;
    }
};

const Opened = struct { harness: *Harness, sheet: *Sheet };

fn openAt(scale: f32) !Opened {
    return openIn(2560, 1440, scale);
}

/// In a window of `width` x `height` physical pixels.
fn openIn(width: u32, height: u32, scale: f32) !Opened {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, width, height);
    errdefer harness.deinit();
    harness.scale = scale;
    harness.fixed_clock = true;
    const sheet = try Sheet.init(harness);
    errdefer sheet.deinit();
    try sheet.settle(8);
    return .{ .harness = harness, .sheet = sheet };
}

fn closeAll(opened: anytype) void {
    opened.sheet.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

test "/publish: the itch.io field saves the page as one direct edit, and a page that is not user/game is explained" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        try sheet.open();
        const edits = sheet.scene.preview.direct_edits.count();

        // Select what is there, type over it, Save.
        try sheet.click(publish_sheet.itch_field_tag);
        try sheet.harness.open();
        try sheet.harness.selectAll();
        sheet.draw();
        try sheet.harness.close();
        try sheet.typeText("someone/other-game");
        try sheet.click(publish_sheet.itch_save_tag);
        const settings = try sheet.session.ops().getPublishSettings(allocator);
        defer allocator.free(settings);
        try expect(std.mem.indexOf(u8, settings, "\"someone/other-game\"") != null);
        try expectEqual(edits + 1, sheet.scene.preview.direct_edits.count());
        try expectEqualStrings("someone/other-game", sheet.sheet().plan.?.itch);

        // A bad page: said in the sheet, and nothing written.
        try sheet.click(publish_sheet.itch_field_tag);
        try sheet.harness.open();
        try sheet.harness.selectAll();
        sheet.draw();
        try sheet.harness.close();
        try sheet.typeText("not a page");
        try sheet.click(publish_sheet.itch_save_tag);
        try expect(sheet.hasTag(publish_sheet.problem_tag));
        try expect(std.mem.indexOf(u8, sheet.sheet().problemText(), "user/game") != null);
        try expectEqual(edits + 1, sheet.scene.preview.direct_edits.count());
        try expectEqual(@as(usize, 0), try sheet.lintFindings("itch field"));
    }
}

fn tagged(widgets: []const ui_lint.Widget, tag: []const u8) ?usize {
    for (widgets, 0..) |*widget, index| {
        if (std.mem.eql(u8, widget.tag, tag)) return index;
    }
    return null;
}

fn isInside(widgets: []const ui_lint.Widget, index: usize, holder: usize) bool {
    var at = widgets[index].parent;
    while (at) |up| : (at = widgets[up].parent) {
        if (up == holder) return true;
    }
    return false;
}

/// What has no room in the sheet as it is drawn: the form, a button that is
/// not whole (one that only has to be scrolled to is), words cut or squashed;
/// and what the layout lint says of it.
fn faultsOf(sheet: *Sheet) !usize {
    const harness = sheet.harness;
    var dump = try ui_dump.captureUi(allocator, harness, sheet, .{ .pane = .shell, .scale = harness.scale });
    defer dump.deinit();
    const widgets = dump.frame.widgets;
    const panel = tagged(widgets, publish_sheet.sheet_tag) orelse return error.SheetNotOpen;
    const form = tagged(widgets, publish_sheet.form_tag) orelse return error.NoSuchTag;
    var count: usize = 0;
    const room = widgets[form].content.h;
    if (room < 80) {
        std.debug.print("{d} x {d} @{d}: the form has {d:.0} px\n", .{ harness.width, harness.height, harness.scale, room });
        count += 1;
    }
    var buttons: std.ArrayList([]const u8) = .empty;
    defer buttons.deinit(allocator);
    for (std.enums.values(api.PublishBump)) |bump| try buttons.append(allocator, publish_sheet.bumpTag(bump));
    try buttons.appendSlice(allocator, &.{ publish_sheet.itch_save_tag, publish_sheet.github_tag, publish_sheet.build_tag, publish_sheet.connect_tag });
    const pressed = buttons.items.len;
    for (publish_settings.all_targets) |target| try buttons.append(allocator, publish_sheet.targetTag(target));
    for (buttons.items, 0..) |tag, position| {
        const index = tagged(widgets, tag) orelse {
            std.debug.print("{d} x {d} @{d}: \"{s}\" is not drawn\n", .{ harness.width, harness.height, harness.scale, tag });
            count += 1;
            continue;
        };
        const button = widgets[index].border;
        const holder = widgets[if (isInside(widgets, index, form)) form else panel].content;
        const past = button.right() - holder.right();
        if (past <= 0.6 and (position >= pressed or button.h > layout.control_height - 0.6)) continue;
        std.debug.print("{d} x {d} @{d}: \"{s}\" is {d:.0} px tall and ends {d:.0} px past its room\n", .{ harness.width, harness.height, harness.scale, tag, button.h, @max(past, 0) });
        count += 1;
    }
    for (widgets, 0..) |*widget, index| {
        if (!isInside(widgets, index, panel)) continue;
        const cut = ui_lint.wordsCut(widgets, widget);
        const own = std.mem.eql(u8, widget.src_file, "publish_sheet.zig") and std.mem.eql(u8, widget.name, "TextLayout") and widget.text.len > 0;
        if (cut == 0 and !(own and (widget.content.w < 60 or ui_lint.wordsBroken(widget)))) continue;
        std.debug.print("{d} x {d} @{d}: \"{s}\" is cut by {d:.0} px, in a column of {d:.0}\n", .{ harness.width, harness.height, harness.scale, widget.text[0..@min(widget.text.len, 48)], cut, widget.content.w });
        count += 1;
    }
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    for (findings.items) |finding| {
        if (!std.mem.eql(u8, finding.src_file, "publish_sheet.zig")) continue;
        std.debug.print("{d} x {d} @{d}: {s}:{d} {s}: {s}\n", .{ harness.width, harness.height, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        count += 1;
    }
    return count;
}

/// Whether some text of the sheet holds `words`.
fn says(sheet: *Sheet, words: []const u8) !bool {
    var dump = try ui_dump.captureUi(allocator, sheet.harness, sheet, .{ .pane = .shell, .scale = sheet.harness.scale });
    defer dump.deinit();
    for (dump.frame.widgets) |*widget| {
        if (std.mem.eql(u8, widget.src_file, "publish_sheet.zig") and std.mem.indexOf(u8, widget.text, words) != null) return true;
    }
    std.debug.print("{d} x {d} @{d}: nothing says \"{s}\"\n", .{ sheet.harness.width, sheet.harness.height, sheet.harness.scale, words });
    return false;
}

test "/publish in a small window: the form has room, every button is whole and no words are cut or squashed" {
    var wrong: usize = 0;
    for ([_]struct { width: u32, height: u32, scale: f32 }{
        .{ .width = 642, .height = 360, .scale = 1 },
        .{ .width = 1280, .height = 720, .scale = 1.75 },
    }) |size| {
        const opened = try openIn(size.width, size.height, size.scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        sheet.harness.drawn = tour_pane_tests.wantsPictures();
        sheet.scene.preview.openPublish();
        try sheet.settle(8);
        wrong += try faultsOf(sheet);
        // The file GitHub gets is one long word: whole, or without its middle folder.
        if (!try says(sheet, if (size.width == 642) "Writes .github/…/zigame-publish.yml: " else "/zigame-publish.yml: ")) wrong += 1;
        try tour_pane_tests.savePicture(sheet.harness, "publish-form");
        for ([_][]const u8{ publish_sheet.targetTag(.web), publish_sheet.itch_save_tag, publish_sheet.connect_tag, publish_sheet.github_tag, publish_sheet.signing_tag }, 1..) |tag, screen| {
            if (!tour_pane_tests.wantsPictures()) break;
            sheet.harness.wheelIntoView(sheet, publish_sheet.form_tag, tag, 8) catch {};
            var name: [32]u8 = undefined;
            try tour_pane_tests.savePicture(sheet.harness, try std.fmt.bufPrint(&name, "publish-form-{d}", .{screen}));
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "/publish: a target this machine cannot build says why, and the last target cannot be turned off" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        try sheet.open();

        try sheet.click(publish_sheet.targetTag(.macos));
        try expect(sheet.sheet().targetOn(.macos));
        const plan = sheet.sheet().plan.?;
        var reason: []const u8 = "";
        for (plan.targets) |row| {
            if (row.target == .macos) reason = row.reason;
        }
        try expect(std.mem.indexOf(u8, reason, "macOS runtime") != null);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("macOS on"));

        try sheet.click(publish_sheet.targetTag(.macos));
        try sheet.click(publish_sheet.targetTag(.windows));
        // Windows was the only one: it stays on, and the sheet says why.
        try expect(sheet.sheet().targetOn(.windows));
        try expect(std.mem.indexOf(u8, sheet.sheet().problemText(), "at least one target") != null);
    }
}

test "/publish: Stop clears \"The game is playing: stop it first.\" and Play brings it, with the sheet open" {
    // F18 (2026-12-05 first-hour run): the plan was read when the sheet
    // opened, so the line stayed after Stop until something else re-read it.
    const opened = try openAt(1);
    defer closeAll(opened);
    const sheet = opened.sheet;
    const playing_line = "The game is playing: stop it first.";
    try sheet.session.ops().setPlayState(.playing);
    try sheet.open();
    try expect(hasProblem(sheet.sheet().plan.?, playing_line));

    try sheet.session.ops().setPlayState(.stopped);
    try sheet.settle(2);
    try expect(!hasProblem(sheet.sheet().plan.?, playing_line));

    try sheet.session.ops().setPlayState(.playing);
    try sheet.settle(2);
    try expect(hasProblem(sheet.sheet().plan.?, playing_line));
    try sheet.session.ops().setPlayState(.stopped);
}

fn hasProblem(plan: api.PublishPlan, line: []const u8) bool {
    for (plan.problems) |problem| {
        if (std.mem.eql(u8, problem, line)) return true;
    }
    return false;
}

test "/publish: the sheet after a build, at 175 %, lints clean and matches its fixture" {
    const opened = try openAt(1.75);
    defer closeAll(opened);
    const sheet = opened.sheet;
    try sheet.open();
    try sheet.click(publish_sheet.bumpTag(.major));
    try sheet.click(publish_sheet.build_tag);
    try sheet.settle(4);
    try expect(sheet.sheet().report != null);
    // The picture shows stated sizes, not the build's (`statedSize`), and
    // leaves out the updater's two files, which only a Windows build makes.
    const report = &sheet.sheet().report.?;
    const artefacts = @constCast(report.artefacts);
    var shown: usize = 0;
    for (artefacts) |artefact| {
        try expect(artefact.size > 0);
        if (artefact.kind == .update_manifest or artefact.kind == .update_artefact) continue;
        artefacts[shown] = artefact;
        artefacts[shown].size = statedSize(artefact.kind);
        shown += 1;
    }
    try expect(shown > 0);
    report.artefacts = artefacts[0..shown];
    try expectEqual(@as(usize, 0), try sheet.lintFindings("after a build"));
    try sheet.settle(24);
    try input_sheet_tests.blessTagged(sheet.harness, sheet, "publish_sheet@1.75", publish_sheet.sheet_tag, 8, &.{"publish_sheet.zig"}, 0);
}

/// **The size each kind of artefact shows in the picture after a build,**
/// stated here rather than measured. A package's real size moves with every
/// change to a template, the fake launcher or the notices every package
/// carries (docs/PACKAGING.md -> "Licences and notices"), and on each machine
/// differently, so a measured size made the picture fail for a change the
/// sheet never saw. The picture checks how the sheet lays a size
/// out, not how big a build is. The numbers are the ones the picture
/// showed when they were stated.
fn statedSize(kind: api.PublishArtefactKind) u64 {
    return switch (kind) {
        .folder => 82_534, // 80.6 KB
        .single_file, .update_artefact => 84_070, // 82.1 KB
        .changelog => 25,
        .update_manifest, .installer_script => 416,
        // Every archive and installer: 33.1 KB.
        else => 33_894,
    };
}

test "/publish: the two slots — Publish from GitHub and the signing line — at 175 %, lint clean, and their fixture" {
    // Before any build the whole form fits: the GitHub row after a click that
    // wrote the workflow (Windows and Linux pinned), and the signing line the
    // sign-house stream will fill.
    const opened = try openAt(1.75);
    defer closeAll(opened);
    const sheet = opened.sheet;
    const served = try std.fs.path.join(allocator, &.{ sheet.sandbox, "runtimes-server" });
    defer allocator.free(served);
    try Dir.cwd().createDirPath(io, served);
    const pin = try fixture.runtimePin(allocator, served, &.{ .windows, .linux });
    defer allocator.free(pin);
    sheet.session.runtime_manifest_override = pin;
    try sheet.open();
    try sheet.click(publish_sheet.github_tag);
    try expect(sheet.sheet().github_ok);
    try expect(sheet.hasTag(publish_sheet.signing_tag));
    try expectEqual(@as(usize, 0), try sheet.lintFindings("the slots"));
    try sheet.settle(24);
    try input_sheet_tests.blessTagged(sheet.harness, sheet, "publish_slots@1.75", publish_sheet.sheet_tag, 8, &.{"publish_sheet.zig"}, 0);
}

test "/publish: the sheet opened again after a release shows the saved itch.io page in its field" {
    // Found by the editor gate's step 4 (2026-09-25): `show` copied the page
    // out of a plan it had just freed by re-planning with the suggested bump,
    // and the second open drew a field full of freed bytes — dvui's UTF-8
    // decoder panicked on them. The re-plan happens whenever the suggested
    // bump is not "Keep", which after a release it never is.
    const opened = try openAt(1);
    defer closeAll(opened);
    const sheet = opened.sheet;
    try sheet.open();
    try sheet.click(publish_sheet.bumpTag(.major));
    try sheet.click(publish_sheet.build_tag);
    try sheet.settle(4);
    try sheet.key(.escape);
    try expect(!sheet.sheet().open);
    for (0..3) |_| {
        try sheet.open();
        try expectEqual(api.PublishBump.patch, sheet.sheet().bump);
        try expectEqualStrings(fixture.itch_page, std.mem.sliceTo(&sheet.sheet().itch_buffer, 0));
        try sheet.key(.escape);
    }
}

test "/publish: the artefact kinds read as words and every row tag is its own" {
    for (std.enums.values(api.PublishArtefactKind)) |kind| try expect(publish_sheet.kindWord(kind).len > 0);
    for (0..publish_sheet.max_artefacts) |index| {
        for (0..index) |earlier| {
            try expect(!std.mem.eql(u8, publish_sheet.revealTag(index), publish_sheet.revealTag(earlier)));
            try expect(!std.mem.eql(u8, publish_sheet.copyTag(index), publish_sheet.copyTag(earlier)));
        }
    }
    try expectEqualStrings("publish.target.installer", publish_sheet.targetTag(.installer));
    try expectEqualStrings("publish.bump.major", publish_sheet.bumpTag(.major));
}

test "/publish: a build whose signing fails says so in the signing tool's own words, and nothing is released" {
    // D15/D27 in the sheet: the person set up a certificate the machine does
    // not have (the fake `failing` signtool says what signtool says then);
    // Build stops, the status line carries signtool's own sentence, no tag is
    // made and no report is shown — at 1.0 and 1.75, lint clean.
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        // A real PE as the Windows launcher: signtool signs nothing else.
        try signing_support.writeMinimalPe(allocator, io, sheet.launcher);
        var fakes = try signing_support.FakeTools.init(allocator, io, sheet.sandbox);
        defer fakes.deinit(allocator);
        const failing = try fakes.path(allocator, "failing");
        defer allocator.free(failing);
        const setup = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"thumbprint\":\"0123456789ABCDEF0123456789ABCDEF01234567\",\"signtool\":{f}}}}}", .{std.json.fmt(failing, .{})});
        defer allocator.free(setup);
        try sheet.session.ops().setSigning(setup);

        try sheet.open();
        try sheet.click(publish_sheet.bumpTag(.major));
        try sheet.click(publish_sheet.build_tag);
        try sheet.settle(4);
        try expect(sheet.sheet().report == null);
        try expect(sheet.hasTag(publish_sheet.problem_tag));
        const said = sheet.sheet().problemText();
        if (std.mem.indexOf(u8, said, "No certificates were found") == null) std.debug.print("the status line: \"{s}\"\n", .{said});
        try expect(std.mem.indexOf(u8, said, "No certificates were found that met all the given criteria.") != null);
        try expect(std.mem.indexOf(u8, said, "nothing was published") != null);
        const tags = try fixture.git(allocator, sheet.root, &.{ "tag", "--list", "v*" });
        defer allocator.free(tags);
        try expectEqualStrings("", tags);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("signing failed"));
    }
}

test "/publish: the changelog's lines, the targets' reasons, the warnings and the signing paragraphs stack one under another" {
    // Found by this stream's first picture of the Signing row (2026-09-25):
    // dvui does not PACK a child whose gravity in its box's own direction is
    // strictly between 0 and 1 — it overlays it (`BoxWidget.rectFor`) — and
    // every wrapped line of the sheet carried the gravity_y 0.5 that centres
    // it in a ROW. In a vertical list that drew them all on one spot, and the
    // layout lint reads a fully overlapping pair as a deliberate stack, so it
    // said nothing. One line each hid it until then: the gate's changelogs
    // are one line long, and its releases warned about nothing.
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        // Three changes, two targets this machine cannot build (on Windows),
        // and a release that warns twice: an installer with no Inno Setup, and
        // a real PE with no signing set up.
        for ([_][]const u8{ "Made the coin gold", "Moved the door" }, 0..) |caption, index| {
            var buffer: [16]u8 = undefined;
            _ = try sheet.session.ops().spawn(.{ .name = try std.fmt.bufPrint(&buffer, "Thing{d}", .{index}), .components_json = "{\"Transform\":{\"position\":[3,1,0]}}" });
            try fixture.checkpoint(allocator, sheet.session, caption);
        }
        try signing_support.writeMinimalPe(allocator, io, sheet.launcher);
        try sheet.session.ops().setPublishSettings("{\"targets\":[\"windows\",\"installer\",\"linux\",\"macos\"]}");
        try sheet.open();
        {
            var lint = try sheet.harness.lintUi(sheet, allocator);
            defer lint.dump.deinit();
            defer lint.findings.deinit();
            try expectStacked(lint.dump.frame, publish_sheet.changelog_tag, 3);
            try expectStacked(lint.dump.frame, publish_sheet.target_notes_tag, if (builtin.os.tag == .windows) 2 else 1);
            try expectStacked(lint.dump.frame, publish_sheet.signing_tag, 3);
        }
        try sheet.click(publish_sheet.bumpTag(.major));
        try sheet.click(publish_sheet.build_tag);
        try sheet.settle(4);
        const report = sheet.sheet().report orelse return error.NoRelease;
        try expect(report.warnings.len >= 2);
        // This machine's own target ships its stand-in too.
        try fixture.expectOnlyStandIns(report.artefacts);
        {
            var lint = try sheet.harness.lintUi(sheet, allocator);
            defer lint.dump.deinit();
            defer lint.findings.deinit();
            try expectStacked(lint.dump.frame, publish_sheet.built_tag, report.artefacts.len + report.warnings.len);
        }
        try expectEqual(@as(usize, 0), try sheet.lintFindings("stacked lines"));
    }
}

/// Every child of the widget tagged `tag` starts below the one before it
/// ends, and there are at least `at_least` of them.
fn expectStacked(frame: ui_lint.Frame, tag: []const u8, at_least: usize) !void {
    const parent = for (frame.widgets, 0..) |widget, index| {
        if (std.mem.eql(u8, widget.tag, tag)) break index;
    } else {
        std.debug.print("nothing is tagged \"{s}\"\n", .{tag});
        return error.NoSuchTag;
    };
    var above: ?ui_lint.Widget = null;
    var count: usize = 0;
    for (frame.widgets) |widget| {
        if (widget.parent != parent) continue;
        count += 1;
        if (above) |previous| {
            if (widget.border.y < previous.border.bottom() - 0.5) {
                std.debug.print("{s} @{d}: \"{s}\" (y {d:.1}) is drawn over \"{s}\" (y {d:.1} to {d:.1})\n", .{ tag, frame.scale, widget.label(), widget.border.y, previous.label(), previous.border.y, previous.border.bottom() });
                return error.LinesOverlaid;
            }
        }
        above = widget;
    }
    if (count < at_least) std.debug.print("{s}: {d} lines, expected at least {d}\n", .{ tag, count, at_least });
    try expect(count >= at_least);
}

test "/publish: the Signing row puts a broken setup first, says why a set-up platform would not sign, and needs no costs when all is signed" {
    const signing = @import("../package/signing.zig");
    var status = signing.Status{ .config_path = "C:/config/zigame/signing.json", .file = "invalid", .problem = "it holds a password" };
    var slot = publish_sheet.composeSigning(&status, .{ .windows = true, .macos = false });
    try expectEqual(publish_sheet.SigningSlot.Tone.problem, slot.paragraph(0).tone);
    try expect(std.mem.indexOf(u8, slot.paragraph(0).text, "it holds a password") != null);
    // A broken file signs nothing, so what players meet follows it.
    try expect(std.mem.indexOf(u8, slot.text(), signing.reality.windows.body) != null);

    status = .{
        .file = "ok",
        .windows = .{ .configured = true, .method = "pfx file", .certificate = "C:/certs/studio.pfx", .problem = "the password variable is not set in this environment" },
        .macos = .{ .configured = true, .ready = true, .method = "Developer ID", .certificate = "Developer ID Application: Jane Doe (TEAM123456)", .notarize = true },
    };
    slot = publish_sheet.composeSigning(&status, .{ .windows = true, .macos = true });
    try expectEqual(@as(usize, 2), slot.count);
    try expectEqual(publish_sheet.SigningSlot.Tone.problem, slot.paragraph(0).tone);
    try expect(std.mem.indexOf(u8, slot.paragraph(0).text, "would not sign: the password variable is not set") != null);
    try expectEqual(publish_sheet.SigningSlot.Tone.signed, slot.paragraph(1).tone);
    try expect(std.mem.indexOf(u8, slot.paragraph(1).text, "signed as Developer ID Application: Jane Doe (TEAM123456), notarised and stapled") != null);
    try expect(std.mem.indexOf(u8, slot.text(), signing.reality.costs.body) == null);

    slot = publish_sheet.composeSigning(&status, .{ .windows = false, .macos = false });
    try expectEqual(@as(usize, 1), slot.count);
    try expect(std.mem.indexOf(u8, slot.text(), "Linux") != null);
}

// ─── Connect itch.io, and Upload with progress (D25 as amended 2026-09-27) ───

fn hasLink(sheet: *Sheet) bool {
    return sheet.hasTag(publish_sheet.copy_link_tag);
}

fn loggedOut(sheet: *Sheet) bool {
    return !sheet.sheet().loggingIn();
}

fn uploaded(sheet: *Sheet) bool {
    return sheet.sheet().upload != null;
}

fn halfUploaded(sheet: *Sheet) bool {
    var buffer: [240]u8 = undefined;
    return std.mem.indexOf(u8, sheet.sheet().uploadProgressText(&buffer), "50 %") != null;
}

test "/publish: Connect itch.io installs butler from itch.io, shows the login link while butler waits, and says Connected once the key is written" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        try sheet.connectable();
        try sheet.open();

        // No butler anywhere: the row offers Connect, and says what it does.
        try expect(sheet.hasTag(publish_sheet.connect_tag));
        try expect(!sheet.hasTag(publish_sheet.upload_tag));
        try expect(sheet.hasTag(publish_sheet.upload_problem_tag));
        try expectEqual(api.ButlerState.not_installed, sheet.sheet().plan.?.butler);
        try expect(std.mem.indexOf(u8, sheet.sheet().plan.?.butler_message, "Connect itch.io installs it from itch.io") != null);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("connect offered"));

        // Connect: the install (fake broth, fake Windows), then butler login.
        try sheet.click(publish_sheet.connect_tag);
        try expectEqual(@as(usize, 1), sheet.broth.archive_calls);
        if (butler_install.Channel.host().?.method() == .authenticode) try expectEqual(@as(usize, 3), sheet.windows.checked);
        try expect(sheet.sheet().loggingIn());
        try sheet.settleUntil(hasLink, "butler's login link");
        try expect(sheet.hasTag(publish_sheet.login_link_tag));
        var link_buffer: [butler.max_link_bytes]u8 = undefined;
        try expectEqualStrings(fixture.fake_login_link, sheet.sheet().loginLink(&link_buffer));
        try expectEqual(@as(usize, 0), try sheet.lintFindings("login waiting"));
        // Copy link hands over the WHOLE link (the line shows its start).
        try sheet.click(publish_sheet.copy_link_tag);
        try expectEqualStrings(fixture.fake_login_link, sheet.recorder.copied());

        // The person finishes in the browser: the key appears in the
        // sandbox's home, and the sheet says Connected; the row is Upload's.
        const installed = try sheet.installedDir();
        defer allocator.free(installed);
        try fixture.finishLogin(allocator, installed);
        try sheet.settleUntil(loggedOut, "the login's key");
        try sheet.settle(2);
        try expect(sheet.hasTag(publish_sheet.connected_tag));
        try expect(std.mem.indexOf(u8, sheet.sheet().connectText(), "Connected") != null);
        try expect(std.mem.indexOf(u8, sheet.sheet().connectText(), fixture.itch_page) != null);
        try expect(sheet.hasTag(publish_sheet.upload_tag));
        try expectEqual(api.ButlerState.ready, sheet.sheet().plan.?.butler);
        const credentials = (try butler.credentialsPath(allocator, sheet.session.publish_host.env.?)).?;
        defer allocator.free(credentials);
        try expect(butler.hasKey(io, credentials));
        try expectEqual(@as(usize, 0), try sheet.lintFindings("connected"));
    }
}

test "/publish: a download that is not itch corp.'s is refused in the sheet's own words and nothing is kept; Cancel login stops butler" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        try sheet.connectable();
        if (butler_install.Channel.host().?.method() == .authenticode) {
            sheet.windows.verdict = .{ .trusted = @import("../package/authenticode.zig").Signer.named("Mallory Ltd", "Mallory Ltd") };
        } else {
            sheet.session.publish_host.butler_pin = .{ .version = "15.31.0", .sha256 = "00000000000000000000000000000000000000000000000000000000deadbeef" };
        }
        try sheet.open();
        try sheet.click(publish_sheet.connect_tag);
        try expect(sheet.hasTag(publish_sheet.connect_problem_tag));
        try expect(std.mem.indexOf(u8, sheet.sheet().connectText(), "nothing was kept") != null);
        try expect(!sheet.sheet().loggingIn());
        const installed = try sheet.installedDir();
        defer allocator.free(installed);
        try expect(if (Dir.cwd().access(io, installed, .{})) |_| false else |_| true);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("install refused"));

        // butler of the person's own, not logged in: Connect starts the
        // login straight away, and the same button cancels it.
        const own = try fixture.writeFakeButler(allocator, sheet.bin);
        allocator.free(own);
        try sheet.open();
        try sheet.click(publish_sheet.connect_tag);
        try expect(sheet.sheet().loggingIn());
        // Cancel once butler's link is on the row: its line makes the row
        // taller and moves the button, so a click aimed before the link
        // came, which a slow butler brings mid-click, would miss it.
        try sheet.settleUntil(hasLink, "butler's login link");
        try sheet.click(publish_sheet.connect_tag);
        try expect(!sheet.sheet().loggingIn());
        try expect(std.mem.indexOf(u8, sheet.sheet().connectText(), "cancelled") != null);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("login cancelled"));
    }
}

test "/publish: Upload shows each push's progress, then its build number" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openAt(scale);
        defer closeAll(opened);
        const sheet = opened.sheet;
        try sheet.connectable();
        const own = try fixture.writeFakeButler(allocator, sheet.bin);
        allocator.free(own);
        try fixture.writeCredentials(allocator, sheet.session.publish_host.env.?);
        try sheet.open();
        try sheet.click(publish_sheet.bumpTag(.major));
        try sheet.click(publish_sheet.build_tag);
        try sheet.settle(4);
        try expect(sheet.sheet().report != null);

        // The push stops half way until the test lets it go on.
        try fixture.touch(allocator, sheet.bin, fixture.push_hold_file);
        try sheet.click(publish_sheet.upload_tag);
        try sheet.settleUntil(halfUploaded, "the push half way");
        try expect(sheet.hasTag(publish_sheet.progress_tag));
        var buffer: [240]u8 = undefined;
        const progress = sheet.sheet().uploadProgressText(&buffer);
        try expect(std.mem.indexOf(u8, progress, "windows, 1 of 1") != null);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("upload half way"));

        try fixture.touch(allocator, sheet.bin, fixture.push_go_file);
        try sheet.settleUntil(uploaded, "the push's end");
        try sheet.settle(2);
        try expect(sheet.sheet().upload.?.ok());
        try expect(sheet.hasTag(publish_sheet.upload_result_tag));
        var result: [480]u8 = undefined;
        const said = sheet.sheet().uploadText(&result);
        if (std.mem.indexOf(u8, said, "windows build 1401") == null) std.debug.print("the result line: {s}\n", .{said});
        try expect(std.mem.indexOf(u8, said, "windows build 1401") != null);
        try expectEqual(@as(usize, 0), try sheet.lintFindings("uploaded"));
    }
}

test "adversarial-gpu: /publish toggling a target when refresh drops the plan never reads freed memory" {
    const opened = try openAt(1);
    defer closeAll(opened);
    const sheet = opened.sheet;
    try sheet.open();
    try expect(sheet.sheet().plan != null);
    // Corrupt .git/packed-refs after opening: setPublishSettings still updates
    // project.json and History.open still succeeds, then refresh() fails
    // planPublish() -> listReleases (`git for-each-ref` exits 128 -> GitFailed)
    // and frees + nulls self.plan mid-drawForm.
    const packed_refs = try std.fs.path.join(allocator, &.{ sheet.root, ".git", "packed-refs" });
    defer allocator.free(packed_refs);
    try Dir.cwd().writeFile(io, .{ .sub_path = packed_refs, .data = "^broken\n" });
    try sheet.click(publish_sheet.targetTag(.linux));
    try expect(sheet.sheet().plan == null);
    try expect(sheet.sheet().problemText().len > 0);
}

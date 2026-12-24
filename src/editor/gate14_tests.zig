//! **The Phase 14 gate's editor half, as a test.**
//!
//! The gate reads: *from the editor, `/publish` produces a Windows single-file
//! build with an icon and a version, uploads it to an itch.io page, and a
//! tester on a clean machine plays it; a second publish delivers 1.0.1 through
//! the updater.*
//!
//! `src/ops/gate14_tests.zig` performs that sentence through the ops; this
//! file performs it FROM THE EDITOR: `/publish` typed into the chat, and every
//! choice after it made with a real synthetic mouse on the `/publish` sheet at
//! 100 % and 175 %, with the layout lint clean at each stop. The same
//! stand-ins as the ops half (`src/ops/gate14/fixture.zig`): a fake butler that
//! records its argv, a fresh per-user data directory as the tester's clean
//! machine, the updater's `Fetcher` over the second release's folder, and a
//! small stand-in launcher shipped as the Windows target's runtime. Reveal and
//! Copy path land in the sheet's `Recorder` rather than in the person's file
//! manager and clipboard — a test must not touch the desktop it runs on.
//!
//! **Written first (2026-09-25)**, before the sheet existed: the first run
//! did not compile — see the stream report. Steps 7 and 8 are the two slots the
//! other streams fill: 7 (Publish from GitHub) is real since the
//! cross-platform stream's op was cherry-picked in; 8 (the signing row)
//! since the pubsign stream filled it — it FAILED first, on the stub line that
//! named a `signing.reality_text` that never existed. Every step reads its
//! signing setup from a file in the sandbox (`Session.signing_config`), never
//! the person's own.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const chat_pane = @import("chat_pane.zig");
const publish_sheet = @import("publish_sheet.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const publish_ops = @import("../ops/publish_ops.zig");
const fixture = @import("../ops/gate14/fixture.zig");
const update = @import("../package/update.zig");
const sign = @import("../package/manifest_sign.zig");
const blocking_io = @import("../util/blocking_io.zig");
const signing = @import("../package/signing.zig");
const signing_support = @import("../package/signing_test_support.zig");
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

const scales = [_]f32{ 1, 1.75 };
/// Wide enough for the chat, the picture and a sheet at 175 %.
const window_width: u32 = 2560;
const window_height: u32 = 1440;

/// The shell (chat | preview) over the gate's game, with the hand-overs
/// `Shell.update` makes between the panes every frame.
const Gate = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    launcher: []u8,
    bin: []u8,
    home: []u8,
    /// The person's signing setup: a file in the sandbox, absent until
    /// a step writes it — never the person's own.
    signing_config: []u8,
    key: sign.Ed25519.KeyPair,
    runtimes: [1]publish_ops.Runtime = undefined,
    /// Where Reveal and Copy path go instead of the desktop.
    recorder: publish_sheet.Recorder = .{},

    fn init(harness: *Harness) !*Gate {
        if (!fixture.hasGit()) return error.SkipZigTest;
        const self = try allocator.create(Gate);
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
        const bin = try std.fs.path.join(allocator, &.{ sandbox, "bin" });
        errdefer allocator.free(bin);
        try Dir.cwd().createDirPath(io, bin);
        const home = try std.fs.path.join(allocator, &.{ sandbox, "home" });
        errdefer allocator.free(home);
        try Dir.cwd().createDirPath(io, home);
        const signing_config = try std.fs.path.join(allocator, &.{ sandbox, "config", "zigame", "signing.json" });
        errdefer allocator.free(signing_config);
        self.* = .{
            .tmp = tmp,
            .sandbox = sandbox,
            .root = root,
            .session = session,
            .scene = undefined,
            .harness = harness,
            .launcher = launcher,
            .bin = bin,
            .home = home,
            .signing_config = signing_config,
            .key = sign.generate(io),
        };
        session.signing_config = self.signing_config;
        self.runtimes = .{.{ .target = .windows, .path = self.launcher }};
        session.publish_host = .{
            .env = fixture.envWith(self.bin, self.home),
            .runtimes = &self.runtimes,
            .customize_windows_executable = false,
            // No ISCC, appimagetool or hdiutil of this machine, and no download.
            .tools_env = .{},
            .fetch_runtimes = false,
        };
        try fixture.prepareGame(allocator, session, self.key);
        self.scene = try ui_dump.Scene.create(allocator, harness, session);
        self.scene.preview.publish_sheet.recorder = &self.recorder;
        return self;
    }

    fn deinit(self: *Gate) void {
        self.scene.destroy();
        self.session.deinit();
        allocator.free(self.launcher);
        allocator.free(self.bin);
        allocator.free(self.home);
        allocator.free(self.signing_config);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Gate) void {
        self.scene.draw();
        // What `Shell.update` hands across: the chat asked for the sheet, the
        // preview draws it.
        if (self.scene.chat.takeSheetRequest()) |request| {
            if (request.which == .publish) self.scene.preview.openPublish();
        }
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn frame(self: *Gate) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
    }

    fn settle(self: *Gate, frames: usize) !void {
        for (0..frames) |_| try self.frame();
    }

    fn hasTag(self: *Gate, name: []const u8) bool {
        return self.harness.window().tags.get(name) != null;
    }

    /// Arrive, rest two frames (a tooltip under the last click must not take
    /// the press), press, release. `settle_after` frames follow.
    fn clickTagThen(self: *Gate, tag: []const u8, settle_after: usize) !void {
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
        try self.settle(settle_after);
    }

    fn clickTag(self: *Gate, tag: []const u8) !void {
        return self.clickTagThen(tag, 3);
    }

    /// `/publish` typed into the composer and sent with Enter, as a person does.
    fn openSheet(self: *Gate) !void {
        try self.clickTag(chat_pane.composer_tag);
        try self.harness.open();
        try self.harness.typeText("/publish");
        self.draw();
        try self.harness.close();
        try self.settle(2);
        try self.harness.open();
        try self.harness.pressKey(.enter);
        self.draw();
        try self.harness.close();
        try self.settle(4);
        if (!self.hasTag(publish_sheet.sheet_tag)) return error.SheetNotOpen;
    }

    fn sheet(self: *Gate) *publish_sheet.PublishSheet {
        return &self.scene.preview.publish_sheet;
    }

    /// Build with the sheet's button: the progress frame, then the result.
    fn build(self: *Gate) !*const api.PublishReport {
        try self.clickTagThen(publish_sheet.build_tag, 0);
        // The frame the button was released in draws the progress line; the
        // build runs at the top of the next one.
        if (!self.hasTag(publish_sheet.progress_tag)) return error.NoProgressShown;
        try self.settle(4);
        const report = if (self.sheet().report) |*built| built else {
            std.debug.print("@{d}: the build failed: {s}\n", .{ self.harness.scale, self.sheet().problemText() });
            return error.BuildFailed;
        };
        return report;
    }

    fn expectLintClean(self: *Gate, label: []const u8) !void {
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
        try self.settle(3);
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("gate 14 ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }

    fn installButler(self: *Gate, logged_in: bool) !void {
        const path = try fixture.writeFakeButler(allocator, self.bin);
        allocator.free(path);
        if (logged_in) try fixture.writeCredentials(allocator, self.session.publish_host.env.?);
    }
};

fn open(scale: f32) !struct { harness: *Harness, gate: *Gate } {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, window_width, window_height);
    errdefer harness.deinit();
    harness.scale = scale;
    const gate = try Gate.init(harness);
    errdefer gate.deinit();
    try gate.settle(10);
    return .{ .harness = harness, .gate = gate };
}

fn close(opened: anytype) void {
    opened.gate.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

fn artefactRow(sheet: *const publish_sheet.PublishSheet, kind: api.PublishArtefactKind) !usize {
    return sheet.artefactIndex(kind) orelse {
        std.debug.print("the sheet lists no {s} row\n", .{@tagName(kind)});
        return error.NoSuchRow;
    };
}

// ─── Step 1: the sheet ───────────────────────────────────────────────────────

test "gate 14 editor step 1: /publish typed into the chat opens the sheet with the version and its bumps, the changelog, the icon, the Windows target and the two slots, lint clean" {
    // Asserts: after `/publish` + Enter the sheet is up with its plan read;
    // the changelog shows "Added a coin" and not the sheet's own settings
    // edit; the icon preview is drawn from assets/icon.png; the Windows
    // target's toggle is on; the "Publish from GitHub" and Signing rows are
    // there; clicking Major makes the plan's
    // version 1.0.0 from 0.0.0; and the layout lint finds nothing.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.openSheet();
        const sheet = gate.sheet();
        const plan = sheet.plan orelse return error.NoPlan;
        try expectEqualStrings("0.0.0", plan.current_version);
        var coin = false;
        for (plan.changelog) |line| {
            if (std.mem.eql(u8, line, "Added a coin")) coin = true;
            try expect(!std.mem.eql(u8, line, fixture.settings_caption));
        }
        try expect(coin);
        try expect(gate.hasTag(publish_sheet.changelog_tag));
        try expect(gate.hasTag(publish_sheet.icon_tag));
        try expect(sheet.iconShown());
        try expect(sheet.targetOn(.windows));
        try expect(gate.hasTag(publish_sheet.targetTag(.windows)));
        try expect(gate.hasTag(publish_sheet.github_tag));
        try expect(gate.hasTag(publish_sheet.signing_tag));

        try gate.clickTag(publish_sheet.bumpTag(.major));
        try expectEqual(api.PublishBump.major, sheet.bump);
        try expectEqualStrings("1.0.0", (sheet.plan orelse return error.NoPlan).version);
        try gate.expectLintClean("the sheet, major");
    }
}

// ─── Step 2: the targets ─────────────────────────────────────────────────────

test "gate 14 editor step 2: a target toggle writes publish.targets as one direct edit" {
    // Asserts: clicking the Installer toggle writes ["windows","installer"]
    // into project.json → publish.targets and records ONE direct edit; clicking
    // it again writes ["windows"] back and records one more.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.openSheet();
        const edits = gate.scene.preview.direct_edits.count();
        try gate.clickTag(publish_sheet.targetTag(.installer));
        {
            const settings = try gate.session.ops().getPublishSettings(allocator);
            defer allocator.free(settings);
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, settings, .{});
            defer parsed.deinit();
            const targets = parsed.value.object.get("targets").?.array.items;
            try expectEqual(@as(usize, 2), targets.len);
            try expectEqualStrings("installer", targets[1].string);
        }
        try expectEqual(edits + 1, gate.scene.preview.direct_edits.count());
        try expect(gate.sheet().targetOn(.installer));
        try gate.clickTag(publish_sheet.targetTag(.installer));
        try expect(!gate.sheet().targetOn(.installer));
        try expectEqual(edits + 2, gate.scene.preview.direct_edits.count());
        try gate.expectLintClean("targets toggled");
    }
}

// ─── Step 3: Build ───────────────────────────────────────────────────────────

test "gate 14 editor step 3: Build shows progress, then every artefact with Reveal and Copy path, and the release is one checkpoint and a tag" {
    // Asserts: Major then Build draws the progress line on the release frame,
    // then the artefact list: a single-file row whose path ends in
    // Gate14-single/Gate14.exe, a share zip row and a latest.json row. Copy
    // path on the single file's row hands exactly that path to the recorder
    // (the clipboard's stand-in); Reveal hands it to the recorder (the file
    // manager's). HEAD is `edit: Release 1.0.0`, tagged v1.0.0. Lint
    // clean with the list shown.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.openSheet();
        try gate.clickTag(publish_sheet.bumpTag(.major));
        const report = try gate.build();
        try expectEqualStrings("1.0.0", report.version);
        const sheet = gate.sheet();
        const single = try artefactRow(sheet, .single_file);
        const single_path = report.artefacts[single].path;
        try expect(std.mem.endsWith(u8, single_path, "Gate14-single" ++ [_]u8{std.fs.path.sep} ++ "Gate14.exe"));
        _ = try artefactRow(sheet, .share_zip);
        // The gate's Windows build is this machine's own only on Windows; anywhere
        // else it is a cross build, which D26 publishes no update for and the
        // report says so (the ops gate's `updatesHere`).
        if (builtin.os.tag == .windows) {
            _ = try artefactRow(sheet, .update_manifest);
        } else {
            var says_no_updater = false;
            for (report.warnings) |warning| {
                if (std.mem.indexOf(u8, warning, "carries no updater") != null) says_no_updater = true;
            }
            try expect(says_no_updater);
        }

        try gate.clickTag(publish_sheet.copyTag(single));
        try expectEqualStrings(single_path, gate.recorder.copied());
        try gate.clickTag(publish_sheet.revealTag(single));
        try expectEqualStrings(single_path, gate.recorder.revealed());

        const subject = try fixture.git(allocator, gate.root, &.{ "log", "-1", "--format=%s" });
        defer allocator.free(subject);
        try expectEqualStrings("edit: Release 1.0.0", subject);
        const tagged = try fixture.git(allocator, gate.root, &.{ "tag", "--list", "v[0-9]*" });
        defer allocator.free(tagged);
        try expectEqualStrings("v1.0.0", tagged);
        try gate.expectLintClean("built");
    }
}

// ─── Step 4: Upload to itch.io ───────────────────────────────────────────────

test "gate 14 editor step 4: Upload to itch.io says what is missing, then runs butler push with the version" {
    // Asserts, after a Build: with no butler on PATH the upload line says
    // butler is not installed and the button does nothing (the fake's record
    // stays empty); with the fake butler but no login it says `butler login`;
    // logged in, Upload shows its progress, then the result line with the
    // build number, and the fake butler was started once with `push <single
    // file> tester/gate-14:windows --userversion 1.0.0 --json`. Lint clean at
    // the result.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.openSheet();
        try gate.clickTag(publish_sheet.bumpTag(.major));
        const report = try gate.build();
        const single_path = try allocator.dupe(u8, report.artefacts[try artefactRow(gate.sheet(), .single_file)].path);
        defer allocator.free(single_path);

        try expect(gate.hasTag(publish_sheet.upload_problem_tag));
        try expect(std.mem.indexOf(u8, gate.sheet().uploadProblemText(), "not installed") != null);
        try gate.expectLintClean("upload: not installed");

        try gate.installButler(false);
        try gate.openSheet();
        try expect(std.mem.indexOf(u8, gate.sheet().uploadProblemText(), "butler login") != null);

        try fixture.writeCredentials(allocator, gate.session.publish_host.env.?);
        try gate.openSheet();
        try expect(!gate.hasTag(publish_sheet.upload_problem_tag));
        try gate.clickTagThen(publish_sheet.upload_tag, 0);
        try expect(gate.hasTag(publish_sheet.progress_tag));
        // The pushes run in the background since Connect itch.io landed
        // (D25 as amended): frames go on until butler has answered, however
        // long the fake takes on a busy machine.
        var patience: Patience = .start(io, "butler's push to answer");
        while (gate.sheet().upload == null) {
            _ = patience.due();
            try gate.settle(1);
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
        try gate.settle(2);
        const uploaded = gate.sheet().upload.?;
        try expect(uploaded.ok());
        try expect(gate.hasTag(publish_sheet.upload_result_tag));
        try expectEqual(@as(?u64, fixture.fake_build_id), uploaded.pushes[0].build_id);

        const expected = try std.fmt.allocPrint(allocator, "push {s} {s}:windows --userversion 1.0.0 --json\n", .{ single_path, fixture.itch_page });
        defer allocator.free(expected);
        const calls = try fixture.butlerCalls(allocator, gate.bin);
        defer allocator.free(calls);
        try expectEqualStrings(expected, calls);
        try gate.expectLintClean("uploaded");
    }
}

// ─── Step 5: the tester, and the second publish through the updater ─────────

test "gate 14 editor step 5: a tester plays what the sheet built, and the sheet's second publish delivers 1.0.1 through the updater" {
    // Asserts: the single file the sheet built for 1.0.0 unpacks into the
    // tester's fresh data directory and plays `play_frames` frames with no
    // script error; after one more checkpoint the sheet, opened again,
    // preselects Patch (1.0.0 is released); Build publishes 1.0.1 with a
    // changelog of exactly "Made the coin gold"; and on Windows the tester's
    // installed 1.0.0 stages 1.0.1 through the fetcher and its next start
    // swaps it in (the swapped file's sha256 IS the 1.0.1 single file's).
    const opened = try open(1.75);
    defer close(opened);
    const gate = opened.gate;
    try gate.openSheet();
    try gate.clickTag(publish_sheet.bumpTag(.major));
    const first = try gate.build();
    const first_single = try allocator.dupe(u8, first.artefacts[try artefactRow(gate.sheet(), .single_file)].path);
    defer allocator.free(first_single);

    var tester = try fixture.Tester.init(allocator, gate.sandbox);
    defer tester.deinit();
    const installed = try tester.download(first_single);
    defer allocator.free(installed);
    var unpacked = try tester.unpack(installed);
    defer unpacked.deinit();
    const played = try tester.play(unpacked.dir, fixture.play_frames);
    try expectEqual(fixture.play_frames, played.frames);
    try expectEqual(@as(usize, 0), played.script_errors);
    try expectEqualStrings("1.0.0", played.version());

    _ = try gate.session.ops().spawn(.{ .name = "Gold", .components_json = "{\"Transform\":{\"position\":[3,1,0]}}" });
    try fixture.checkpoint(allocator, gate.session, "Made the coin gold");
    try gate.openSheet();
    try expectEqual(api.PublishBump.patch, gate.sheet().bump);
    const second = try gate.build();
    try expectEqualStrings("1.0.1", second.version);
    try expectEqual(@as(usize, 1), second.changelog.len);
    try expectEqualStrings("Made the coin gold", second.changelog[0]);
    try gate.expectLintClean("second release");

    if (builtin.os.tag != .windows) return;
    const manifest_row = try artefactRow(gate.sheet(), .update_manifest);
    const manifest_path = second.artefacts[manifest_row].path;
    const second_digest = try allocator.dupe(u8, second.artefacts[try artefactRow(gate.sheet(), .single_file)].sha256);
    defer allocator.free(second_digest);
    var fetcher = fixture.FolderFetcher{ .base = fixture.update_base, .folder = std.fs.path.dirname(manifest_path).? };
    var found = (try @import("../package/launch.zig").findIn(allocator, io, unpacked.dir)).?;
    defer found.deinit(allocator);
    try expectEqual(update.Outcome.available, update.runForLaunch(allocator, io, fetcher.fetcher(), .{ .exe_dir = tester.downloads, .one_file = "Gate14.exe" }, found.config()));
    const swap = update.applyPendingIn(allocator, io, tester.downloads, "Gate14.exe");
    try expect(swap.swapped);
    try expectEqualStrings("1.0.1", swap.version());
    const swapped = try update.hashFile(allocator, io, installed);
    try expectEqualStrings(second_digest, &swapped);
}

// ─── Steps 6–8: the slots the other streams fill ─────────────────────────────

test "gate 14 editor step 6: Esc closes the sheet, and a refused build says why in the sheet instead of failing silently" {
    // Asserts: with the version already released (Build 1.0.0, then None
    // selected) Build shows the problem line naming "already released" and
    // writes no second tag; Esc closes the sheet.
    const opened = try open(1);
    defer close(opened);
    const gate = opened.gate;
    try gate.openSheet();
    try gate.clickTag(publish_sheet.bumpTag(.major));
    _ = try gate.build();
    try gate.clickTag(publish_sheet.bumpTag(.none));
    try gate.clickTagThen(publish_sheet.build_tag, 4);
    try expect(gate.hasTag(publish_sheet.problem_tag));
    try expect(std.mem.indexOf(u8, gate.sheet().problemText(), "already released") != null);
    const tags = try fixture.git(allocator, gate.root, &.{ "tag", "--list", "v[0-9]*" });
    defer allocator.free(tags);
    try expectEqualStrings("v1.0.0", tags);
    try gate.harness.open();
    try gate.harness.pressKey(.escape);
    gate.draw();
    try gate.harness.close();
    try gate.settle(2);
    try expect(!gate.sheet().open);
}

test "gate 14 editor step 7: Publish from GitHub writes the workflow into the project (cross-platform stream, D26)" {
    // Asserts, with Windows and Linux runtimes pinned for this engine: first
    // with none pinned, the click says so on the sheet and writes nothing;
    // then one click on `publish.github` writes
    // `.github/workflows/zigame-publish.yml` (triggered by `v*` tags, the tag
    // a release makes), in ONE `edit:` checkpoint that
    // `write_publish_workflow` makes itself; the sheet's line names the file
    // and both platforms; and the lint is clean — at 1.0 and 1.75.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        const empty_pin = "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{}}";
        gate.session.runtime_manifest_override = empty_pin;
        try gate.openSheet();
        try gate.clickTag(publish_sheet.github_tag);
        try expect(!gate.sheet().github_ok);
        try expect(std.mem.indexOf(u8, gate.sheet().githubText(), "nothing to build") != null);
        try expect(!gate.session.project.exists(".github/workflows/zigame-publish.yml"));

        const served = try std.fs.path.join(allocator, &.{ gate.sandbox, "runtimes-server" });
        defer allocator.free(served);
        try Dir.cwd().createDirPath(io, served);
        const pin = try fixture.runtimePin(allocator, served, &.{ .windows, .linux });
        defer allocator.free(pin);
        gate.session.runtime_manifest_override = pin;
        const head = try fixture.git(allocator, gate.root, &.{ "rev-parse", "HEAD" });
        defer allocator.free(head);

        try gate.clickTag(publish_sheet.github_tag);
        try expect(gate.sheet().github_ok);
        try expect(gate.hasTag(publish_sheet.github_result_tag));
        const said = gate.sheet().githubText();
        try expect(std.mem.indexOf(u8, said, "zigame-publish.yml") != null);
        try expect(std.mem.indexOf(u8, said, "windows-x86_64") != null and std.mem.indexOf(u8, said, "linux-x86_64") != null);
        const workflow = try gate.session.project.readFile(allocator, ".github/workflows/zigame-publish.yml", 1 << 20);
        defer allocator.free(workflow);
        try expect(std.mem.indexOf(u8, workflow, "tags: [\"v*\"]") != null);
        const parent = try fixture.git(allocator, gate.root, &.{ "rev-parse", "HEAD~1" });
        defer allocator.free(parent);
        try expectEqualStrings(head, parent);
        const subject = try fixture.git(allocator, gate.root, &.{ "log", "-1", "--format=%s" });
        defer allocator.free(subject);
        try expect(std.mem.startsWith(u8, subject, "edit: "));
        try gate.expectLintClean("workflow written");
    }
}

test "gate 14 editor step 8: the sheet explains SmartScreen and Gatekeeper, and says who signs once signing is set up (sign-house stream, D27)" {
    // Asserts, at 1.0 and 1.75 with the lint clean at each stop:
    //   * with no signing set up on this machine (the sandbox's signing file
    //     absent — never the person's own), the `publish.signing` slot shows
    //     `signing.reality.windows` word for word ("More info", then "Run
    //     anyway") and what signing costs (`signing.reality.costs`), and
    //     nothing of macOS while no macOS target is ticked;
    //   * ticking macOS adds `signing.reality.macos` (Control-click → Open;
    //     Open Anyway on macOS 15);
    //   * once the person's setup names a certificate and a Developer ID
    //     (through `set_signing`, the fake signtool and codesign configured),
    //     the sheet opened again says "signed with" that thumbprint and
    //     "signed as" that identity, and no longer shows the SmartScreen or
    //     Gatekeeper paragraphs.
    // Adjusted to the real API (2026-09-25): the comment written first named
    // `signing.reality_text` and `signing.configured`, which never existed;
    // the text is `signing.reality` (`.windows`, `.macos`, `.costs`), and
    // whether signing is set up is `signing.readStatus` — what the
    // `get_signing` tool answers — read when the sheet re-plans.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.openSheet();
        try expect(gate.hasTag(publish_sheet.signing_tag));
        {
            const said = gate.sheet().signingText();
            try expectContains(said, signing.reality.windows.body);
            try expectContains(said, "More info");
            try expectContains(said, "Run anyway");
            try expectContains(said, signing.reality.costs.body);
            try expect(std.mem.indexOf(u8, said, signing.reality.macos.body) == null);
        }
        try gate.expectLintClean("signing, nothing set up");

        try gate.clickTag(publish_sheet.targetTag(.macos));
        try expectContains(gate.sheet().signingText(), signing.reality.macos.body);
        try gate.expectLintClean("signing, macOS ticked");

        var fakes = try signing_support.FakeTools.init(allocator, io, gate.sandbox);
        defer fakes.deinit(allocator);
        const signtool = try fakes.path(allocator, "signtool");
        defer allocator.free(signtool);
        const codesign = try fakes.path(allocator, "codesign");
        defer allocator.free(codesign);
        const setup = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"thumbprint\":\"{s}\",\"signtool\":{f}}},\"macos\":{{\"identity\":\"{s}\",\"codesign\":{f}}}}}", .{ thumbprint, std.json.fmt(signtool, .{}), identity, std.json.fmt(codesign, .{}) });
        defer allocator.free(setup);
        try gate.session.ops().setSigning(setup);
        try gate.openSheet();
        {
            const said = gate.sheet().signingText();
            try expectContains(said, "signed with " ++ thumbprint);
            try expectContains(said, "signed as " ++ identity);
            try expect(std.mem.indexOf(u8, said, signing.reality.windows.body) == null);
            try expect(std.mem.indexOf(u8, said, signing.reality.macos.body) == null);
        }
        try gate.expectLintClean("signing, set up");
    }
}

/// The certificate and the Developer ID the gate's person set up.
const thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";
const identity = "Developer ID Application: Gate Tester (TEAM000014)";

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

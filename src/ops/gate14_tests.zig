//! **The Phase 14 gate, as a test.** (docs/TESTING.md)
//!
//! The gate reads: *from the editor, `/publish` produces a Windows single-file
//! build with an icon and a version, uploads it to an itch.io page, and a
//! tester on a clean machine plays it; a second publish delivers 1.0.1 through
//! the updater.*
//!
//! This file performs that sentence through the `publish` ops — the one
//! function every door calls (the sheet, `zigame publish`, the MCP tool);
//! `src/editor/gate14_tests.zig` is the half only a real frame can answer (the
//! sheet, with a real mouse at 100 % and 175 %). Every step answers from the
//! artefacts: the files on disk with their sizes and SHA-256, `project.json`,
//! `CHANGELOG.md`, the commit and the tag in git, the signed `latest.json`, the
//! argv butler was started with, and the frames a read-only session played.
//!
//! **What stands in for the outside world** (never reached from here — no
//! upload, no socket, no itch.io account, `src/ops/gate14/fixture.zig`):
//!   * butler is a script that records its argv (`writeFakeButler`);
//!   * the clean machine is a fresh Downloads folder and a fresh per-user data
//!     directory the single-file build unpacks into, played headless for
//!     `play_frames` fixed steps through a read-only session (`Tester`);
//!   * the update host is `update.Fetcher`'s vtable over the second release's
//!     folder (`FolderFetcher`), staged and swapped exactly as a start does;
//!   * the launcher is a small stand-in file carrying its system's executable
//!     magic, shipped as the Windows target's runtime (`publish_host.runtimes`)
//!     — or, in step 12, served as the pinned Linux and macOS runtimes through
//!     the same `Fetcher` — except in step 4, which ships THIS binary, a real
//!     PE, to read its icon and version resources back on Windows.
//!
//! **Written first (2026-09-25)**, before the publish settings, the ops, the
//! zip writer and the butler door existed. The first run did not compile:
//! `unable to load 'src/package/publish_butler.zig': FileNotFound` (the
//! fixture's import) — see the stream report for the full first run. Steps 12
//! to 15 belonged to the two streams running beside this one and skipped BY
//! NAME; 12 and 13 became real once the cross-platform stream's runtimes and
//! `write_publish_workflow` were cherry-picked in — and 13 found that
//! the first tag scheme, `release/<v>`, was one its workflow never builds on,
//! so a release is tagged `v<version>` now. 14 and 15 (the sign-house
//! stream) became real once `publish` passed the person's signing setup
//! to every build (the pubsign stream, 2026-09-25): step 14 FAILED first —
//! signtool never ran — and passes since. Signing's stand-ins: the person's
//! setup is a file in the sandbox (`Session.signing_config`, set for EVERY
//! step, so no step can read the person's own and run a real signtool on this
//! binary), and signtool is a script that records its argv
//! (`package/signing_test_support.zig`).
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const fixture = @import("gate14/fixture.zig");
const blocking_io = @import("../util/blocking_io.zig");
const update = @import("../package/update.zig");
const sign = @import("../package/manifest_sign.zig");
const single_file = @import("../package/single_file.zig");
const butler = @import("../package/publish_butler.zig");
const publish_settings = @import("../project/publish_settings.zig");
const publish_ops = @import("publish_ops.zig");
const args_mod = @import("../cli/args.zig");
const components = @import("../components/mod.zig");
const signing_support = @import("../package/signing_test_support.zig");
const save_paths = @import("../save/paths.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// A throwaway, git-backed **platformer** called Gate14 with an icon, the
/// publish settings above and an update signing key, set up the way the person
/// would have: the icon and the settings through their ops, then two
/// checkpoints — the sheet's own `Publish settings: …` edit and a real
/// change, `Added a coin`, which is what the first release's changelog is made
/// of.
const Gate = struct {
    tmp: std.testing.TmpDir,
    /// The sandbox's absolute path.
    sandbox: []u8,
    root: []u8,
    session: *Session,
    /// The stand-in launcher shipped as the Windows target.
    launcher: []u8,
    /// The only folder on the gate's PATH (empty until a fake butler is put in).
    bin: []u8,
    /// The gate's HOME (where `butler login` would leave its credentials).
    home: []u8,
    /// Where the gate's signing setup is read: a file in the sandbox,
    /// absent until a step writes it through `set_signing` — never the person's
    /// own `%APPDATA%\zigame\signing.json`, which could name a real certificate
    /// and run a real signtool on this test's binary (step 4 ships it).
    signing_config: []u8,
    key: sign.Ed25519.KeyPair,
    runtimes: [1]publish_ops.Runtime = undefined,

    fn init() !*Gate {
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
        try test_project.createWithGit(root, "platformer", fixture.game_name);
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
        return self;
    }

    fn deinit(self: *Gate) void {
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

    fn ops(self: *Gate) api.Ops {
        return self.session.ops();
    }

    fn checkpoint(self: *Gate, summary: []const u8) !void {
        try fixture.checkpoint(allocator, self.session, summary);
    }

    /// `git <args>` in the project; trimmed stdout. Caller frees.
    fn git(self: *Gate, args: []const []const u8) ![]u8 {
        return fixture.git(allocator, self.root, args);
    }

    fn readProjectFile(self: *Gate, path: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, path, 1 << 22);
    }

    /// Put a fake butler on the gate's PATH, optionally logged in.
    fn installButler(self: *Gate, logged_in: bool) !void {
        const path = try fixture.writeFakeButler(allocator, self.bin);
        allocator.free(path);
        if (logged_in) try fixture.writeCredentials(allocator, self.session.publish_host.env.?);
    }

    /// The first release, 1.0.0, from the 0.0.0 the template starts at.
    fn publishFirst(self: *Gate) !api.PublishReport {
        return self.ops().publish(allocator, .{ .bump = .major });
    }
};

fn artefactOf(report: *const api.PublishReport, kind: api.PublishArtefactKind) !api.PublishArtefact {
    for (report.artefacts) |artefact| {
        if (artefact.kind == kind) return artefact;
    }
    std.debug.print("the report has no {s} artefact\n", .{@tagName(kind)});
    return error.NoSuchArtefact;
}

/// **Whether the gate's Windows build carries its updater on this machine.**
/// The gate ships a Windows target everywhere (the stand-in runtime); on
/// Windows that is this machine's own build, which publishes its update, and
/// anywhere else it is a cross build, which D26 publishes no update for (an
/// update is signed where its platform builds it) — the report says so
/// instead, and the tester's launch file has no `update` block.
fn updatesHere() bool {
    return builtin.os.tag == .windows;
}

fn hasWarning(report: *const api.PublishReport, needle: []const u8) bool {
    for (report.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, needle) != null) return true;
    }
    return false;
}

fn containsCaption(captions: []const []const u8, wanted: []const u8) bool {
    for (captions) |caption| {
        if (std.mem.eql(u8, caption, wanted)) return true;
    }
    return false;
}

// ─── Step 1: the settings are plain files ────────────────────────────────────

test "gate 14 step 1: the publish settings are a validated block in project.json, read and written through their op" {
    // Asserts: after `set_publish_settings`, project.json has a `publish`
    // object with the targets, the itch page and the update URL as written;
    // `get_publish_settings` answers them WITH the defaults filled in (the
    // Windows target's itch channel is "windows"); and four bad patches — an
    // http:// update URL, an itch page that is not user/game, a target that
    // does not exist, a key that is not a publish setting — are each refused
    // with InvalidField and leave project.json byte-identical.
    const gate = try Gate.init();
    defer gate.deinit();

    const manifest = try gate.readProjectFile("project.json");
    defer allocator.free(manifest);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, manifest, .{});
    defer parsed.deinit();
    const block = parsed.value.object.get("publish") orelse return error.NoPublishBlock;
    try expectEqualStrings("windows", block.object.get("targets").?.array.items[0].string);
    try expectEqualStrings(fixture.itch_page, block.object.get("itch").?.string);
    try expectEqualStrings(fixture.update_base, block.object.get("update_url").?.string);

    const read = try gate.ops().getPublishSettings(allocator);
    defer allocator.free(read);
    var effective = try std.json.parseFromSlice(std.json.Value, allocator, read, .{});
    defer effective.deinit();
    try expectEqualStrings("windows", effective.value.object.get("channels").?.object.get("windows").?.string);

    for ([_][]const u8{
        "{\"update_url\":\"http://updates.example/gate14\"}",
        "{\"itch\":\"not a page\"}",
        "{\"targets\":[\"windows\",\"amiga\"]}",
        "{\"butler\":\"C:/butler.exe\"}",
    }) |bad| {
        try expectError(error.InvalidField, gate.ops().setPublishSettings(bad));
        const after = try gate.readProjectFile("project.json");
        defer allocator.free(after);
        try expectEqualStrings(manifest, after);
    }
}

// ─── Step 2: what a publish would do, before it does it ─────────────────────

test "gate 14 step 2: plan_publish names the version, the changelog since the last release, the target, the icon and what itch.io still needs" {
    // Asserts: with bump=major from 0.0.0 the plan's version is "1.0.0" and
    // next_patch/minor/major are 0.0.1/0.1.0/1.0.0; there is no last release;
    // the changelog holds the person's change ("Added a coin") and not the
    // sheet's own "Publish settings: …" edit, which is the publishing; the
    // Windows target is buildable with the supplied runtime and the "windows"
    // channel; the icon is assets/icon.png with no problem; the update key is
    // there; and butler walks through its four states as the machine changes:
    // not_installed (nothing on PATH) → not_logged_in (the fake on PATH) →
    // ready (credentials written) → no_itch_target (the page cleared).
    const gate = try Gate.init();
    defer gate.deinit();

    {
        var plan = try gate.ops().planPublish(allocator, .{ .bump = .major });
        defer plan.deinit();
        try expectEqualStrings("0.0.0", plan.current_version);
        try expectEqualStrings("", plan.last_release);
        try expectEqualStrings("1.0.0", plan.version);
        try expectEqualStrings("0.0.1", plan.next_patch);
        try expectEqualStrings("0.1.0", plan.next_minor);
        try expectEqualStrings("1.0.0", plan.next_major);
        try expect(containsCaption(plan.changelog, "Added a coin"));
        try expect(!containsCaption(plan.changelog, fixture.settings_caption));
        try expectEqual(@as(usize, 1), plan.targets.len);
        try expectEqual(api.PublishTarget.windows, plan.targets[0].target);
        try expectEqualStrings("", plan.targets[0].reason);
        try expectEqualStrings("windows", plan.targets[0].channel);
        try expectEqualStrings("assets/icon.png", plan.icon);
        try expectEqualStrings("", plan.icon_problem);
        try expect(plan.has_update_key);
        try expectEqual(@as(usize, 0), plan.problems.len);
        try expectEqual(api.ButlerState.not_installed, plan.butler);
        try expect(plan.butler_message.len > 0);
    }
    try gate.installButler(false);
    {
        var plan = try gate.ops().planPublish(allocator, .{});
        defer plan.deinit();
        try expectEqual(api.ButlerState.not_logged_in, plan.butler);
        try expect(std.mem.indexOf(u8, plan.butler_message, "butler login") != null);
    }
    try fixture.writeCredentials(allocator, gate.session.publish_host.env.?);
    {
        var plan = try gate.ops().planPublish(allocator, .{});
        defer plan.deinit();
        try expectEqual(api.ButlerState.ready, plan.butler);
        try expect(std.mem.endsWith(u8, plan.butler_path, if (builtin.os.tag == .windows) "butler.cmd" else "butler"));
    }
    try gate.ops().setPublishSettings("{\"itch\":null}");
    {
        var plan = try gate.ops().planPublish(allocator, .{});
        defer plan.deinit();
        try expectEqual(api.ButlerState.no_itch_target, plan.butler);
    }
}

// ─── Step 3: the first publish ───────────────────────────────────────────────

test "gate 14 step 3: the first publish bumps to 1.0.0, builds the single file, the share zip and the signed manifest, makes ONE edit: checkpoint and the v1.0.0 tag" {
    // Asserts, in files and numbers:
    //   * the report says 1.0.0, previous "" and tag v1.0.0, and its
    //     folder is <project>/dist/releases/1.0.0;
    //   * the single file is <folder>/Gate14-single/Gate14.exe; its size and
    //     sha256 in the report are the file's own; it is uploadable;
    //   * the share zip opens with std.zip and holds Gate14/zigame-launch.json
    //     and Gate14/game/project.json;
    //   * latest.json says version 1.0.0, verifies against the project's key,
    //     and its notes carry the changelog ("Added a coin");
    //   * HEAD's subject is `edit: Release 1.0.0`; that commit changed
    //     project.json (now version 1.0.0), CHANGELOG.md (a "## 1.0.0" section
    //     with "- Added a coin") and .gitignore (now ignoring dist/); nothing
    //     under dist/ is tracked; the one commit before it is "Added a coin";
    //   * `v1.0.0` points at HEAD, and history's named versions (`v/<slug>`)
    //     are still empty — the release tag does not collide with them.
    const gate = try Gate.init();
    defer gate.deinit();
    var report = try gate.publishFirst();
    defer report.deinit();

    try expectEqualStrings("1.0.0", report.version);
    try expectEqualStrings("", report.previous_version);
    try expectEqualStrings("v1.0.0", report.tag);
    try expect(std.mem.endsWith(u8, report.folder, "dist" ++ [_]u8{std.fs.path.sep} ++ "releases" ++ [_]u8{std.fs.path.sep} ++ "1.0.0"));

    const single = try artefactOf(&report, .single_file);
    try expect(std.mem.endsWith(u8, single.path, "Gate14-single" ++ [_]u8{std.fs.path.sep} ++ "Gate14.exe"));
    try expectEqual(api.PublishTarget.windows, single.target.?);
    try expect(single.uploads);
    const single_stat = try Dir.cwd().statFile(io, single.path, .{});
    try expectEqual(single_stat.size, single.size);
    const single_digest = try update.hashFile(allocator, io, single.path);
    try expectEqualStrings(&single_digest, single.sha256);

    const zip = try artefactOf(&report, .share_zip);
    {
        const zip_file = try Dir.cwd().openFile(io, zip.path, .{});
        defer zip_file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = zip_file.reader(io, &buffer);
        var iterator = try std.zip.Iterator.init(&reader);
        var saw_launch = false;
        var saw_manifest = false;
        var name_buffer: [512]u8 = undefined;
        while (try iterator.next()) |entry| {
            const name = try entry.getFilename(&reader, &name_buffer, .{});
            if (std.mem.eql(u8, name, "Gate14/zigame-launch.json")) saw_launch = true;
            if (std.mem.eql(u8, name, "Gate14/game/project.json")) saw_manifest = true;
        }
        try expect(saw_launch and saw_manifest);
    }

    if (updatesHere()) {
        const manifest_artefact = try artefactOf(&report, .update_manifest);
        const manifest_bytes = try Dir.cwd().readFileAlloc(io, manifest_artefact.path, allocator, .limited(update.max_manifest_bytes));
        defer allocator.free(manifest_bytes);
        var manifest = try update.parseManifest(allocator, manifest_bytes);
        defer manifest.deinit();
        const public = sign.publicText(gate.key);
        try expectEqual(update.Signature.verified, update.checkSignature(&manifest, &public));
        var manifest_json = try std.json.parseFromSlice(std.json.Value, allocator, manifest_bytes, .{});
        defer manifest_json.deinit();
        try expectEqualStrings("1.0.0", manifest_json.value.object.get("version").?.string);
        try expect(std.mem.indexOf(u8, manifest_json.value.object.get("notes").?.string, "Added a coin") != null);
    } else try expect(hasWarning(&report, "carries no updater"));

    const subject = try gate.git(&.{ "log", "-1", "--format=%s" });
    defer allocator.free(subject);
    try expectEqualStrings("edit: Release 1.0.0", subject);
    const changed = try gate.git(&.{ "show", "--name-only", "--format=", "HEAD" });
    defer allocator.free(changed);
    for ([_][]const u8{ "project.json", "CHANGELOG.md", ".gitignore" }) |path| {
        if (std.mem.indexOf(u8, changed, path) == null) {
            std.debug.print("the release commit did not change {s}: {s}\n", .{ path, changed });
            return error.ReleaseCommitIncomplete;
        }
    }
    const previous = try gate.git(&.{ "log", "-1", "--format=%s", "HEAD~1" });
    defer allocator.free(previous);
    try expectEqualStrings("edit: Added a coin", previous);
    const tracked = try gate.git(&.{ "ls-files", "dist" });
    defer allocator.free(tracked);
    try expectEqualStrings("", tracked);
    const tag = try gate.git(&.{ "rev-parse", "v1.0.0^{commit}" });
    defer allocator.free(tag);
    const head = try gate.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(head);
    try expectEqualStrings(head, tag);
    try expectEqualStrings(head, report.checkpoint);

    const metadata = try gate.ops().getMetadataSettings(allocator);
    defer allocator.free(metadata);
    try expect(std.mem.indexOf(u8, metadata, "\"1.0.0\"") != null);
    const changelog = try gate.readProjectFile("CHANGELOG.md");
    defer allocator.free(changelog);
    try expect(std.mem.indexOf(u8, changelog, "## 1.0.0") != null);
    try expect(std.mem.indexOf(u8, changelog, "- Added a coin") != null);

    var versions = try gate.ops().listVersions(allocator);
    defer versions.deinit();
    try expectEqual(@as(usize, 0), versions.items.len);
}

// ─── Step 4: an icon and a version ───────────────────────────────────────────

test "gate 14 step 4: the single-file build carries the project's icon and its version" {
    // Asserts: the folder bundle beside the single file has icon.png (256x256),
    // icon.ico and icon.icns; the launch file inside the single file's payload
    // says version 1.0.0 and names assets/icon.png. On Windows the gate then
    // publishes THIS test binary — a real PE — as the launcher and reads the
    // single file's own resources back: the version resource spells "1.0.0" in
    // UTF-16 and the icon group lists the seven sizes of `icon_formats.ico`.
    const gate = try Gate.init();
    defer gate.deinit();
    var report = try gate.publishFirst();
    defer report.deinit();
    const folder = try artefactOf(&report, .folder);
    for ([_][]const u8{ "icon.png", "icon.ico", "icon.icns" }) |name| {
        const path = try std.fs.path.join(allocator, &.{ folder.path, name });
        defer allocator.free(path);
        _ = try Dir.cwd().statFile(io, path, .{});
    }
    var tester = try fixture.Tester.init(allocator, gate.sandbox);
    defer tester.deinit();
    const single = try artefactOf(&report, .single_file);
    var unpacked = try tester.unpack(single.path);
    defer unpacked.deinit();
    const launch_path = try std.fs.path.join(allocator, &.{ unpacked.dir, "zigame-launch.json" });
    defer allocator.free(launch_path);
    const launch_bytes = try Dir.cwd().readFileAlloc(io, launch_path, allocator, .limited(64 * 1024));
    defer allocator.free(launch_bytes);
    var launch = try @import("../package/launch.zig").parse(allocator, launch_bytes);
    defer launch.deinit();
    try expectEqualStrings("1.0.0", launch.value.version);
    try expectEqualStrings("assets/icon.png", launch.value.icon);

    if (builtin.os.tag != .windows) return;
    // A real PE: this binary, stamped as the publish stamps a shipped one.
    gate.session.publish_host.runtimes = &.{};
    gate.session.publish_host.customize_windows_executable = true;
    gate.session.publish_host.zip_level = .store;
    var real = try gate.ops().publish(allocator, .{ .bump = .patch });
    defer real.deinit();
    const real_single = try artefactOf(&real, .single_file);
    const resources = @import("../package/windows_resources.zig");
    const version = try resources.readFirst(allocator, real_single.path, 16);
    defer allocator.free(version);
    const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, "1.0.1");
    defer allocator.free(wide);
    try expect(std.mem.indexOf(u8, version, std.mem.sliceAsBytes(wide)) != null);
    const group = try resources.readFirst(allocator, real_single.path, 14);
    defer allocator.free(group);
    try expectEqual(@as(u16, 7), std.mem.readInt(u16, group[4..6], .little));
}

// ─── Step 5: a tester on a clean machine ─────────────────────────────────────

test "gate 14 step 5: a tester on a clean machine downloads the single file, it unpacks into a fresh data directory, and it plays" {
    // Asserts: the downloaded copy unpacks (`extracted`, the marker written)
    // into <tester>/AppData/Local/zigame/games/Gate14-<id> with id = the first
    // 16 hex of the payload's SHA-256; the unpacked launch file names 1.0.0 and
    // the update manifest URL under the gate's base with the project's public
    // key; opened read-only it plays `play_frames` fixed frames, still playing,
    // with no script error; and the unpacked tree is byte-identical afterwards
    // (a shipped game writes nothing under itself).
    const gate = try Gate.init();
    defer gate.deinit();
    var report = try gate.publishFirst();
    defer report.deinit();
    var tester = try fixture.Tester.init(allocator, gate.sandbox);
    defer tester.deinit();
    const single = try artefactOf(&report, .single_file);
    const downloaded = try tester.download(single.path);
    defer allocator.free(downloaded);

    var unpacked = try tester.unpack(downloaded);
    defer unpacked.deinit();
    try expect(unpacked.extracted);
    try expect(std.mem.startsWith(u8, unpacked.dir, tester.games));
    try expect(std.mem.endsWith(u8, unpacked.dir, unpacked.id()));
    var found = (try @import("../package/launch.zig").findIn(allocator, io, unpacked.dir)).?;
    defer found.deinit(allocator);
    try expectEqualStrings("1.0.0", found.config().version);
    if (updatesHere()) {
        const block = found.config().update orelse return error.NoUpdateBlock;
        try expectEqualStrings(fixture.update_base ++ "/latest.json", block.url);
        const public = sign.publicText(gate.key);
        try expectEqualStrings(&public, block.public_key);
    } else try expect(found.config().update == null);

    const before = try fixture.treeDigest(allocator, unpacked.dir);
    defer allocator.free(before);
    const played = try tester.play(unpacked.dir, fixture.play_frames);
    try expectEqual(fixture.play_frames, played.frames);
    try expect(played.playing);
    try expectEqual(@as(usize, 0), played.script_errors);
    try expectEqualStrings("1.0.0", played.version());
    const after = try fixture.treeDigest(allocator, unpacked.dir);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

// ─── Step 6: the upload is the person's ──────────────────────────────────────

test "gate 14 step 6: uploading is the person's: never an MCP tool, and each refusal says what is missing" {
    // Asserts: `upload_release` is in `api.forbidden_tool_names` and is no
    // row of `api.tools`, while `publish` (the build) IS a tool that asks the
    // person first (`requires_user_interaction`); and `upload_release` refuses
    // in the order the sheet explains it: NoRelease before a build, then
    // ButlerMissing, NotLoggedIn, and NoItchTarget once the page is cleared —
    // each without starting butler (the fake's record stays empty).
    var forbidden = false;
    for (api.forbidden_tool_names) |name| {
        if (std.mem.eql(u8, name, "upload_release")) forbidden = true;
    }
    try expect(forbidden);
    var publish_is_tool = false;
    for (api.tools) |tool| {
        try expect(!std.mem.eql(u8, tool.name, "upload_release"));
        if (std.mem.eql(u8, tool.name, "publish")) {
            publish_is_tool = true;
            try expect(tool.mutates and tool.requires_user_interaction);
        }
    }
    try expect(publish_is_tool);

    const gate = try Gate.init();
    defer gate.deinit();
    try expectError(error.NoRelease, gate.ops().uploadRelease(allocator, .{}));
    var report = try gate.publishFirst();
    report.deinit();
    try expectError(error.ButlerMissing, gate.ops().uploadRelease(allocator, .{}));
    try gate.installButler(false);
    try expectError(error.NotLoggedIn, gate.ops().uploadRelease(allocator, .{}));
    try fixture.writeCredentials(allocator, gate.session.publish_host.env.?);
    try gate.ops().setPublishSettings("{\"itch\":null}");
    try expectError(error.NoItchTarget, gate.ops().uploadRelease(allocator, .{}));
    const calls = try fixture.butlerCalls(allocator, gate.bin);
    defer allocator.free(calls);
    try expectEqualStrings("", calls);
}

// ─── Step 7: the upload ──────────────────────────────────────────────────────

test "gate 14 step 7: Upload runs butler push <single file> tester/gate-14:windows --userversion 1.0.0 --json" {
    // Asserts: with a logged-in fake butler on PATH, `upload_release` for the
    // current version starts butler exactly once with the argv
    // `push <the single file's absolute path> tester/gate-14:windows
    // --userversion 1.0.0 --json`, and the report's one push is ok, names the
    // windows target and channel, carries that argv (butler first) and the
    // build number butler reported.
    const gate = try Gate.init();
    defer gate.deinit();
    var report = try gate.publishFirst();
    defer report.deinit();
    try gate.installButler(true);

    var uploaded = try gate.ops().uploadRelease(allocator, .{});
    defer uploaded.deinit();
    try expectEqualStrings("1.0.0", uploaded.version);
    try expectEqual(@as(usize, 1), uploaded.pushes.len);
    const push = uploaded.pushes[0];
    try expect(push.ok);
    try expectEqual(api.PublishTarget.windows, push.target);
    try expectEqualStrings("windows", push.channel);
    const single = try artefactOf(&report, .single_file);
    try expectEqualStrings(single.path, push.file);

    // `--json`: butler's own machine-readable output, which is how the push's
    // progress and its build number are read (D25 as amended 2026-09-27).
    const expected = try std.fmt.allocPrint(allocator, "push {s} {s}:windows --userversion 1.0.0 --json\n", .{ single.path, fixture.itch_page });
    defer allocator.free(expected);
    const calls = try fixture.butlerCalls(allocator, gate.bin);
    defer allocator.free(calls);
    try expectEqualStrings(expected, calls);
    try expectEqualStrings("push", push.argv[1]);
    try expectEqualStrings("--userversion", push.argv[4]);
    try expectEqual(@as(?u64, fixture.fake_build_id), push.build_id);
}

// ─── Step 8: 1.0.1 through the updater ───────────────────────────────────────

test "gate 14 step 8: a second publish delivers 1.0.1 through the updater to the tester's installed 1.0.0" {
    // Asserts:
    //   * after one more checkpoint ("Made the coin gold"), bump=patch
    //     publishes 1.0.1 with previous 1.0.0, tag v1.0.1, and a
    //     changelog of exactly ["Made the coin gold"] (nothing from 1.0.0);
    //   * CHANGELOG.md now has "## 1.0.1" ABOVE "## 1.0.0";
    //   * on Windows (the manifest names the windows-x86_64 target, which only
    //     a Windows updater looks up): the tester's installed 1.0.0 checks
    //     `latest.json` through the fetcher — `available`, `.update/pending.json`
    //     written — and its next start swaps: `swapped`, version "1.0.1",
    //     `Gate14.exe.old` left for the sweep; the swapped file's bytes ARE the
    //     1.0.1 single file (same sha256); it unpacks into a NEW games folder
    //     and plays 1.0.1 for `play_frames` frames; the next start sweeps .old.
    const gate = try Gate.init();
    defer gate.deinit();
    var first = try gate.publishFirst();
    defer first.deinit();
    var tester = try fixture.Tester.init(allocator, gate.sandbox);
    defer tester.deinit();
    const installed = try tester.download((try artefactOf(&first, .single_file)).path);
    defer allocator.free(installed);
    var first_unpack = try tester.unpack(installed);
    defer first_unpack.deinit();

    _ = try gate.ops().spawn(.{ .name = "Gold", .components_json = "{\"Transform\":{\"position\":[3,1,0]}}" });
    try gate.checkpoint("Made the coin gold");
    var second = try gate.ops().publish(allocator, .{ .bump = .patch });
    defer second.deinit();
    try expectEqualStrings("1.0.1", second.version);
    try expectEqualStrings("1.0.0", second.previous_version);
    try expectEqualStrings("v1.0.1", second.tag);
    try expectEqual(@as(usize, 1), second.changelog.len);
    try expectEqualStrings("Made the coin gold", second.changelog[0]);
    const changelog = try gate.readProjectFile("CHANGELOG.md");
    defer allocator.free(changelog);
    const newer_at = std.mem.indexOf(u8, changelog, "## 1.0.1") orelse return error.NoNewSection;
    const older_at = std.mem.indexOf(u8, changelog, "## 1.0.0") orelse return error.NoOldSection;
    try expect(newer_at < older_at);

    if (builtin.os.tag != .windows) return;
    const manifest = try artefactOf(&second, .update_manifest);
    var fetcher = fixture.FolderFetcher{ .base = fixture.update_base, .folder = std.fs.path.dirname(manifest.path).? };
    var found = (try @import("../package/launch.zig").findIn(allocator, io, first_unpack.dir)).?;
    defer found.deinit(allocator);
    const outcome = update.runForLaunch(allocator, io, fetcher.fetcher(), .{ .exe_dir = tester.downloads, .one_file = "Gate14.exe" }, found.config());
    try expectEqual(update.Outcome.available, outcome);
    try expect(fetcher.calls >= 2);
    var pending = (try update.readPending(allocator, io, .{ .exe_dir = tester.downloads, .one_file = "Gate14.exe" })) orelse return error.NothingStaged;
    pending.deinit();

    const swap = update.applyPendingIn(allocator, io, tester.downloads, "Gate14.exe");
    try expect(swap.swapped);
    try expectEqualStrings("1.0.1", swap.version());
    const old_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ installed, update.old_suffix });
    defer allocator.free(old_path);
    _ = try Dir.cwd().statFile(io, old_path, .{});
    const swapped_digest = try update.hashFile(allocator, io, installed);
    try expectEqualStrings((try artefactOf(&second, .single_file)).sha256, &swapped_digest);

    var second_unpack = try tester.unpack(installed);
    defer second_unpack.deinit();
    try expect(second_unpack.extracted);
    try expect(!std.mem.eql(u8, first_unpack.dir, second_unpack.dir));
    const played = try tester.play(second_unpack.dir, fixture.play_frames);
    try expectEqualStrings("1.0.1", played.version());
    try expectEqual(fixture.play_frames, played.frames);
    try expectEqual(@as(usize, 0), played.script_errors);

    update.sweepIn(allocator, io, tester.downloads, "Gate14.exe");
    try expectError(error.FileNotFound, Dir.cwd().statFile(io, old_path, .{}));
}

// ─── Step 9: what a publish refuses ──────────────────────────────────────────

test "gate 14 step 9: a publish that would break the updater or the history is refused and writes nothing" {
    // Asserts, each refusal leaving HEAD, project.json and dist/releases as
    // they were: publishing 1.0.0 again (bump none after the release) →
    // AlreadyReleased; an explicit 0.9.0 → VersionNotNewer; while the game is
    // playing → PlayInProgress; an update URL with the signing key deleted →
    // NoSigningKey; and the plan lists the same reasons as problems.
    const gate = try Gate.init();
    defer gate.deinit();
    var report = try gate.publishFirst();
    report.deinit();
    const head = try gate.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(head);
    const manifest = try gate.readProjectFile("project.json");
    defer allocator.free(manifest);

    try expectError(error.AlreadyReleased, gate.ops().publish(allocator, .{}));
    try expectError(error.VersionNotNewer, gate.ops().publish(allocator, .{ .version = "0.9.0" }));
    {
        var plan = try gate.ops().planPublish(allocator, .{ .version = "0.9.0" });
        defer plan.deinit();
        try expect(plan.problems.len > 0);
    }
    try gate.ops().setPlayState(.playing);
    try expectError(error.PlayInProgress, gate.ops().publish(allocator, .{ .bump = .patch }));
    try gate.ops().setPlayState(.stopped);
    const secret = try std.fs.path.join(allocator, &.{ gate.root, sign.secret_path });
    defer allocator.free(secret);
    try Dir.cwd().deleteFile(io, secret);
    try expectError(error.NoSigningKey, gate.ops().publish(allocator, .{ .bump = .patch }));

    const head_after = try gate.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(head_after);
    try expectEqualStrings(head, head_after);
    const manifest_after = try gate.readProjectFile("project.json");
    defer allocator.free(manifest_after);
    try expectEqualStrings(manifest, manifest_after);
    try expect(!gate.session.project.exists("dist/releases/1.0.1"));
}

// ─── Step 10: the MCP door ───────────────────────────────────────────────────

test "gate 14 step 10: the agent's doors: plan_publish, the settings tools and publish (build only), and no upload" {
    // Asserts, through `mcp/tools.zig` against the real session: `plan_publish`
    // with bump "major" answers JSON whose version is "1.0.0";
    // `get_publish_settings` answers the itch page; `set_publish_settings`
    // writes the update URL; `publish` builds 1.0.0 and answers JSON naming the
    // single file; and calling `upload_release` is UnknownTool.
    const gate = try Gate.init();
    defer gate.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const planned = try callTool(arena, gate.session, "plan_publish", "{\"bump\":\"major\"}");
    const plan = try std.json.parseFromSliceLeaky(std.json.Value, arena, resultText(planned), .{});
    try expectEqualStrings("1.0.0", plan.object.get("version").?.string);
    const settings = try callTool(arena, gate.session, "get_publish_settings", null);
    try expect(std.mem.indexOf(u8, resultText(settings), fixture.itch_page) != null);
    const written = try callTool(arena, gate.session, "set_publish_settings", "{\"settings\":{\"update_url\":\"https://updates.example/elsewhere\"}}");
    try expect(written.object.get("isError") == null);
    const published = try callTool(arena, gate.session, "publish", "{\"bump\":\"major\"}");
    try expect(published.object.get("isError") == null);
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, resultText(published), .{});
    try expectEqualStrings("1.0.0", answer.object.get("version").?.string);
    try expect(std.mem.indexOf(u8, resultText(published), "Gate14.exe") != null);
    try expectError(error.UnknownTool, callTool(arena, gate.session, "upload_release", null));
}

fn callTool(arena: std.mem.Allocator, session: *Session, name: []const u8, arguments: ?[]const u8) !std.json.Value {
    const tools = @import("../mcp/tools.zig");
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const map: ?std.json.ObjectMap = if (arguments) |text| (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object else null;
    try tools.call(.{ .arena = arena, .io = io, .ops = session.ops() }, name, map, &out, &problem);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
}

fn resultText(result: std.json.Value) []const u8 {
    return result.object.get("content").?.array.items[0].object.get("text").?.string;
}

// ─── Step 11: the CLI door ───────────────────────────────────────────────────

test "gate 14 step 11: zigame publish parses its forms, and the upload must be asked for by name" {
    // Asserts: `publish <dir>` builds with bump none and no upload;
    // `--bump patch|minor|major|<version>` sets the bump or the version;
    // `--upload` is the only way the build form uploads; `publish <dir>
    // upload [version]`, `ls`, `set <json>` and `plan` are the other actions;
    // `--bump sideways` is refused.
    const plain = try args_mod.parse(&.{ "publish", "game" });
    try expectEqual(args_mod.Command.publish, plain.command);
    try expectEqualStrings("game", plain.dir.?);
    try expectEqual(@as(?args_mod.PublishAction, null), plain.publish_action);
    try expect(!plain.upload);
    try expectEqual(api.PublishBump.none, plain.bump);

    const patch = try args_mod.parse(&.{ "publish", "game", "--bump", "patch", "--upload" });
    try expectEqual(api.PublishBump.patch, patch.bump);
    try expect(patch.upload);
    const explicit = try args_mod.parse(&.{ "publish", "game", "--bump", "2.1.0" });
    try expectEqualStrings("2.1.0", explicit.release_version.?);

    const upload = try args_mod.parse(&.{ "publish", "game", "upload", "1.0.0" });
    try expectEqual(args_mod.PublishAction.upload, upload.publish_action.?);
    try expectEqualStrings("1.0.0", upload.rest()[0]);
    for ([_][]const u8{ "ls", "plan" }) |word| {
        const parsed = try args_mod.parse(&.{ "publish", "game", word });
        try expect(parsed.publish_action != null);
    }
    const set = try args_mod.parse(&.{ "publish", "game", "set", "{\"itch\":\"a/b\"}" });
    try expectEqual(args_mod.PublishAction.set, set.publish_action.?);
    try expectError(error.InvalidOptionValue, args_mod.parse(&.{ "publish", "game", "--bump", "sideways" }));
}

// ─── Steps 12–15: the two streams beside this one ────────────────────────────

test "gate 14 step 12: from this Windows machine the same publish also emits the Linux tarball and the Mac .app, from the pinned runtimes it downloads once" {
    // Asserts, with targets ["windows","linux","macos"], this machine's own
    // target shipping a stand-in, and the OTHER two platforms' runtimes pinned
    // (url, size, sha256) and served by the fetcher from a folder:
    //   * the plan says the two will download first, and nothing refuses;
    //   * the publish skips nothing: a `single_file` (Gate14.exe), a `tarball`
    //     whose `Gate14/Gate14` IS the Linux stand-in's bytes, and an `app`
    //     whose `Contents/MacOS/Gate14` IS the macOS stand-in's bytes;
    //   * the fetcher was asked for the two runtimes exactly once each, and a
    //     second publish (patch) asks for nothing: they are in the cache,
    //     re-hashed on use.
    const gate = try Gate.init();
    defer gate.deinit();
    const host_system: std.Target.Os.Tag = switch (builtin.os.tag) {
        .windows, .linux, .macos => builtin.os.tag,
        else => return error.SkipZigTest,
    };
    const served = try std.fs.path.join(allocator, &.{ gate.sandbox, "runtimes-server" });
    defer allocator.free(served);
    try Dir.cwd().createDirPath(io, served);
    const cache = try std.fs.path.join(allocator, &.{ gate.sandbox, "runtime-cache" });
    defer allocator.free(cache);
    const host_launcher = try fixture.standInLauncher(allocator, gate.sandbox, host_system);
    defer allocator.free(host_launcher);
    var others: [2]std.Target.Os.Tag = undefined;
    var count: usize = 0;
    for ([_]std.Target.Os.Tag{ .windows, .linux, .macos }) |system| {
        if (system == host_system) continue;
        others[count] = system;
        count += 1;
    }
    const pin = try fixture.runtimePin(allocator, served, &others);
    defer allocator.free(pin);
    var fetcher = fixture.FolderFetcher{ .base = "https://runtimes.example", .folder = served };
    gate.session.runtime_manifest_override = pin;
    gate.session.publish_host.runtimes = &.{};
    gate.session.publish_host.launcher = host_launcher;
    gate.session.publish_host.runtime_cache = cache;
    gate.session.publish_host.runtime_fetcher = fetcher.fetcher();
    gate.session.publish_host.fetch_runtimes = true;
    try gate.ops().setPublishSettings("{\"targets\":[\"windows\",\"linux\",\"macos\"]}");

    {
        var plan = try gate.ops().planPublish(allocator, .{ .bump = .major });
        defer plan.deinit();
        try expectEqual(@as(usize, 0), plan.problems.len);
        var downloads: usize = 0;
        for (plan.targets) |row| {
            try expectEqualStrings("", row.reason);
            if (std.mem.indexOf(u8, row.note, "downloads") != null) downloads += 1;
        }
        try expectEqual(@as(usize, 2), downloads);
    }

    var report = try gate.publishFirst();
    defer report.deinit();
    try expectEqual(@as(usize, 0), report.skipped.len);
    try expectEqual(@as(usize, 2), fetcher.calls);
    _ = try artefactOf(&report, .single_file);

    const tarball = try artefactOf(&report, .tarball);
    try expect(std.mem.endsWith(u8, tarball.path, "Gate14-linux-x86_64.tar.gz"));
    const unpacked = try std.fs.path.join(allocator, &.{ gate.sandbox, "tarball" });
    defer allocator.free(unpacked);
    try Dir.cwd().createDirPath(io, unpacked);
    _ = try update.unpackTarGz(allocator, io, tarball.path, unpacked);
    const linux_launcher = try std.fs.path.join(allocator, &.{ unpacked, "Gate14", "Gate14" });
    defer allocator.free(linux_launcher);
    try expectSameBytes(linux_launcher, "\x7fELF this stands in for the Linux zigame");

    const app = try artefactOf(&report, .app);
    const mac_launcher = try std.fs.path.join(allocator, &.{ app.path, "Contents", "MacOS", "Gate14" });
    defer allocator.free(mac_launcher);
    try expectSameBytes(mac_launcher, "\xcf\xfa\xed\xfe this stands in for the macOS zigame");

    var again = try gate.ops().publish(allocator, .{ .bump = .patch });
    defer again.deinit();
    try expectEqual(@as(usize, 2), fetcher.calls);
    try expectEqual(@as(usize, 0), again.skipped.len);
}

fn expectSameBytes(path: []const u8, wanted: []const u8) !void {
    const bytes = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, wanted, bytes);
}

test "gate 14 step 13: Publish from GitHub writes the workflow a release's own tag starts (cross-platform stream, D26)" {
    // Asserts, through `write_publish_workflow` (the op the `/publish`
    // sheet's "Publish from GitHub" button calls) with Windows and Linux
    // pinned: the project gains `.github/workflows/zigame-publish.yml` in ONE
    // `edit:` checkpoint, triggered by `tags: ["v*"]`, with a job for each
    // pinned platform; and the tag the first release then makes, `v1.0.0`,
    // is one that trigger starts on (a `v` and no `/`: GitHub's `*` never
    // crosses one, so `/history`'s `v/<slug>` versions never start a build).
    const gate = try Gate.init();
    defer gate.deinit();
    const served = try std.fs.path.join(allocator, &.{ gate.sandbox, "runtimes-server" });
    defer allocator.free(served);
    try Dir.cwd().createDirPath(io, served);
    const pin = try fixture.runtimePin(allocator, served, &.{ .windows, .linux });
    defer allocator.free(pin);
    gate.session.runtime_manifest_override = pin;

    const written = try gate.ops().writePublishWorkflow(allocator, .{});
    defer Session.freePublishWorkflow(allocator, written);
    try expect(written.created);
    const workflow = try gate.readProjectFile(".github/workflows/zigame-publish.yml");
    defer allocator.free(workflow);
    try expect(std.mem.indexOf(u8, workflow, "tags: [\"v*\"]") != null);
    try expect(std.mem.indexOf(u8, workflow, "windows-x86_64:") != null);
    try expect(std.mem.indexOf(u8, workflow, "linux-x86_64:") != null);
    const subject = try gate.git(&.{ "log", "-1", "--format=%s" });
    defer allocator.free(subject);
    try expect(std.mem.startsWith(u8, subject, "edit: "));

    var report = try gate.publishFirst();
    defer report.deinit();
    try expectEqualStrings("v1.0.0", report.tag);
    try expect(std.mem.startsWith(u8, report.tag, "v") and std.mem.indexOfScalar(u8, report.tag, '/') == null);
    try expectEqualStrings("1.0.0", publish_ops.releaseVersionOf(report.tag).?);
    // …and the workflow reads the version back the same way (`#v`).
    try expect(std.mem.indexOf(u8, workflow, "${GITHUB_REF_NAME#v}") != null);
}

test "gate 14 step 14: a signed Windows build is signed AFTER the payload is appended, and the report says so (sign-house stream, D27)" {
    // Asserts, with the person's signing setup written through `set_signing`
    // (to the sandbox's file, never the person's) naming a certificate
    // thumbprint and a fake `signtool` that records its argv and snapshots the
    // file it was handed (`signing_test_support.FakeTools`), and a minimal
    // real PE shipped as the Windows launcher (signtool passes over a file that
    // is not one):
    //   * signtool ran exactly twice — on the folder bundle's launcher, then on
    //     the finished `Gate14-single/Gate14.exe` — each with `/sha1
    //     <thumbprint>` and `/d Gate14`;
    //   * what signtool was handed as the single file (the snapshot at signing
    //     time) already carried the payload, its digest and the trailer, and no
    //     certificate table: appended first, signed second;
    //   * after signing — on Windows the fake appends an Authenticode-shaped
    //     table — the trailer is still found past it, and the tester's download
    //     unpacks and plays;
    //   * the report marks the folder, the single file and the share zip
    //     `signed` with signtool's words, `release.json` says so too, and on
    //     Windows the update artefact is signed and IS the signed single file;
    //   * with Windows signing removed from the setup (`{"windows":null}`), the
    //     next publish runs no signtool, marks the single file `unsigned` with
    //     the note naming `zigame signing set` and SmartScreen, and the report
    //     carries exactly ONE warning that says so (both executables share it).
    // Adjusted to the real API (2026-09-25): the comment written first said
    // "signtool runs once per publish"; it runs once per executable, the
    // folder's launcher and the single file, as `zigame build` always has.
    const gate = try Gate.init();
    defer gate.deinit();
    const pe = try std.fs.path.join(allocator, &.{ gate.sandbox, "zigame-pe.exe" });
    defer allocator.free(pe);
    try signing_support.writeMinimalPe(allocator, io, pe);
    gate.runtimes = .{.{ .target = .windows, .path = pe }};
    var fakes = try signing_support.FakeTools.init(allocator, io, gate.sandbox);
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const setup = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"thumbprint\":\"{s}\",\"signtool\":{f}}}}}", .{ thumbprint, std.json.fmt(signtool, .{}) });
    defer allocator.free(setup);
    try gate.ops().setSigning(setup);

    var report = try gate.publishFirst();
    defer report.deinit();
    const folder = try artefactOf(&report, .folder);
    const single = try artefactOf(&report, .single_file);
    {
        const calls = try fakes.calls(allocator, io);
        defer signing_support.freeCalls(allocator, calls);
        if (calls.len != 2) std.debug.print("signtool ran {d} times, not twice\n", .{calls.len});
        try expectEqual(@as(usize, 2), calls.len);
        const folder_exe = try std.fs.path.join(allocator, &.{ folder.path, fixture.game_name ++ ".exe" });
        defer allocator.free(folder_exe);
        try expectEqualStrings(folder_exe, calls[0][calls[0].len - 1]);
        try expectEqualStrings(single.path, calls[1][calls[1].len - 1]);
        for (calls) |call| {
            try expectEqualStrings("signtool", call[0]);
            try expect(followedBy(call, "/sha1", thumbprint));
            try expect(followedBy(call, "/d", fixture.game_name));
        }
    }

    // At signing time the single file already held its payload, digest and
    // trailer, and no signature.
    {
        const at_signing = try fakes.snapshot(allocator, 2);
        defer allocator.free(at_signing);
        var then = try OpenedFile.open(at_signing);
        defer then.close();
        const trailer = switch (try single_file.locate(&then.reader)) {
            .payload => |found| found,
            else => return error.NoPayloadAtSigningTime,
        };
        try expect(trailer.digest != null);
        try expect((try single_file.readImage(&then.reader, try then.reader.getSize())).certificates == null);
    }
    if (builtin.os.tag == .windows) {
        // The fake signs as signtool does: a certificate table after the tail.
        var now = try OpenedFile.open(single.path);
        defer now.close();
        try expect((try single_file.readImage(&now.reader, try now.reader.getSize())).certificates != null);
        try expect((try single_file.readTrailer(&now.reader)) != null);
    }
    {
        var tester = try fixture.Tester.init(allocator, gate.sandbox);
        defer tester.deinit();
        const downloaded = try tester.download(single.path);
        defer allocator.free(downloaded);
        var unpacked = try tester.unpack(downloaded);
        defer unpacked.deinit();
        try expect(unpacked.extracted);
        const played = try tester.play(unpacked.dir, fixture.play_frames);
        try expectEqual(fixture.play_frames, played.frames);
        try expectEqual(@as(usize, 0), played.script_errors);
    }

    for ([_]api.PublishArtefactKind{ .folder, .single_file, .share_zip }) |kind| {
        const artefact = try artefactOf(&report, kind);
        if (artefact.signing != api.PublishSigned.signed) std.debug.print("the {s} artefact: signing {?} \"{s}\"\n", .{ @tagName(kind), artefact.signing, artefact.signing_note });
        try expectEqual(@as(?api.PublishSigned, .signed), artefact.signing);
        try expect(std.mem.indexOf(u8, artefact.signing_note, "signed with signtool") != null);
    }
    try expectEqual(@as(?api.PublishSigned, null), (try artefactOf(&report, .changelog)).signing);
    try expect(!hasWarning(&report, "Not signed"));
    {
        const release_path = try std.fs.path.join(allocator, &.{ report.folder, publish_ops.release_file });
        defer allocator.free(release_path);
        const release_bytes = try Dir.cwd().readFileAlloc(io, release_path, allocator, .limited(1 << 20));
        defer allocator.free(release_bytes);
        var release = try std.json.parseFromSlice(std.json.Value, allocator, release_bytes, .{});
        defer release.deinit();
        var marked = false;
        for (release.value.object.get("artefacts").?.array.items) |entry| {
            if (!std.mem.eql(u8, entry.object.get("kind").?.string, "single_file")) continue;
            const said = entry.object.get("signing") orelse return error.ReleaseFileSaysNothingOfSigning;
            try expectEqualStrings("signed", said.string);
            marked = true;
        }
        try expect(marked);
    }
    if (updatesHere()) {
        const published = try artefactOf(&report, .update_artefact);
        try expectEqual(@as(?api.PublishSigned, .signed), published.signing);
        try expectEqualStrings(single.sha256, published.sha256);
    }

    // No Windows signing on this machine: nothing runs, and the report says
    // what players will meet — once.
    try gate.ops().setSigning("{\"windows\":null}");
    var bare = try gate.ops().publish(allocator, .{ .bump = .patch });
    defer bare.deinit();
    {
        const calls = try fakes.calls(allocator, io);
        defer signing_support.freeCalls(allocator, calls);
        try expectEqual(@as(usize, 2), calls.len);
    }
    const bare_single = try artefactOf(&bare, .single_file);
    try expectEqual(@as(?api.PublishSigned, .unsigned), bare_single.signing);
    try expect(std.mem.indexOf(u8, bare_single.signing_note, "zigame signing set") != null);
    try expect(std.mem.indexOf(u8, bare_single.signing_note, "SmartScreen") != null);
    var smartscreen: usize = 0;
    for (bare.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "SmartScreen") != null) smartscreen += 1;
    }
    try expectEqual(@as(usize, 1), smartscreen);
}

/// A thumbprint in the shape `set_signing` accepts (40 hex digits).
const thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";

/// Whether `argv` has `flag` immediately followed by `value`.
fn followedBy(argv: []const []const u8, flag: []const u8, value: []const u8) bool {
    if (argv.len < 2) return false;
    for (argv[0 .. argv.len - 1], 0..) |arg, index| {
        if (std.mem.eql(u8, arg, flag) and std.mem.eql(u8, argv[index + 1], value)) return true;
    }
    return false;
}

/// An open file and a reader over it (the trailer and image readers want one).
const OpenedFile = struct {
    file: std.Io.File,
    buffer: []u8,
    reader: std.Io.File.Reader,

    fn open(path: []const u8) !OpenedFile {
        const buffer = try allocator.alloc(u8, 64 * 1024);
        errdefer allocator.free(buffer);
        const file = try Dir.cwd().openFile(io, path, .{});
        return .{ .file = file, .buffer = buffer, .reader = file.reader(io, buffer) };
    }

    fn close(self: *OpenedFile) void {
        self.file.close(io);
        allocator.free(self.buffer);
    }
};

test "gate 14 step 15: the tester's download carries its own digest, and a damaged one refuses before unpacking (sign-house stream, D27)" {
    // Asserts:
    //   * the published single file's trailer is version 2 and carries the
    //     payload's SHA-256 — recomputed here from the bytes the trailer's
    //     offset and length name — and that digest is what the tester's clean
    //     unpack names its folder by (`Gate14-<first 16 hex>`) and writes into
    //     the `.zigame-extracted` marker;
    //   * the tester's download with ONE payload byte flipped refuses to start
    //     through the launcher's own start (`single_file.launchIn`):
    //     GameFileDamaged with `digest_mismatch`, whose sentence says
    //     "damaged" and "Download it again", and nothing is written under the
    //     games directory — not a folder, not a lock;
    //   * (Windows, where the manifest's windows-x86_64 target is looked up)
    //     the player's save in 1.0.0 stays where it was, byte for byte, after
    //     1.0.1 arrives through the updater and unpacks into a new folder, and
    //     1.0.1 resolves the same saves folder (docs/PROJECT_FORMAT.md →
    //     "Saves").
    // Adjusted to the real API (2026-09-25): a read-only Session saves into
    // the REAL per-user directory (`Session.saveRoot` reads the process
    // environment, with no seam), so the save is written straight into the
    // folder `save/paths.zig` resolves for the tester's own environment — the
    // folder a packaged game resolves — as `package/prune_tests.zig` does.
    const gate = try Gate.init();
    defer gate.deinit();
    var first = try gate.publishFirst();
    defer first.deinit();
    const single = try artefactOf(&first, .single_file);

    const bytes = try Dir.cwd().readFileAlloc(io, single.path, allocator, .limited(1 << 28));
    defer allocator.free(bytes);
    var digest_hex: [64]u8 = undefined;
    {
        var opened = try OpenedFile.open(single.path);
        defer opened.close();
        const trailer = (try single_file.readTrailer(&opened.reader)) orelse return error.NoTrailer;
        try expectEqual(single_file.format_version, trailer.version);
        const carried = trailer.digest orelse return error.NoDigest;
        const start: usize = @intCast(trailer.offset);
        const payload = bytes[start..][0..@intCast(trailer.length)];
        var computed: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload, &computed, .{});
        try std.testing.expectEqualSlices(u8, &computed, &carried);
        _ = try std.fmt.bufPrint(&digest_hex, "{x}", .{carried});

        // One byte of the payload flipped, as a bad download might.
        var tester = try fixture.Tester.init(allocator, gate.sandbox);
        defer tester.deinit();
        const damaged = try tester.exePath("Gate14.exe");
        defer allocator.free(damaged);
        const flipped = try allocator.dupe(u8, bytes);
        defer allocator.free(flipped);
        flipped[start + payload.len / 2] ^= 0x5a;
        try Dir.cwd().writeFile(io, .{ .sub_path = damaged, .data = flipped });
        var damage: single_file.Damage = undefined;
        try expectError(error.GameFileDamaged, single_file.launchIn(allocator, io, damaged, tester.games, &damage));
        try expectEqual(single_file.Damage.digest_mismatch, damage);
        try expect(std.mem.indexOf(u8, damage.describe(), "damaged") != null);
        try expect(std.mem.indexOf(u8, damage.describe(), "Download it again") != null);
        try expect(!exists(tester.games));
    }

    var tester = try fixture.Tester.init(allocator, gate.sandbox);
    defer tester.deinit();
    const installed = try tester.download(single.path);
    defer allocator.free(installed);
    var unpacked = try tester.unpack(installed);
    defer unpacked.deinit();
    try expect(unpacked.extracted);
    try expectEqualStrings(digest_hex[0..single_file.id_hex_len], unpacked.id());
    const marker_path = try std.fs.path.join(allocator, &.{ unpacked.dir, single_file.marker_name });
    defer allocator.free(marker_path);
    const marker = try Dir.cwd().readFileAlloc(io, marker_path, allocator, .limited(1024));
    defer allocator.free(marker);
    try expect(std.mem.indexOf(u8, marker, &digest_hex) != null);

    if (!updatesHere()) return;
    // The player saves in 1.0.0, where a packaged game keeps its saves.
    const data = try std.fs.path.join(allocator, &.{ gate.sandbox, "tester", "AppData", "Roaming" });
    defer allocator.free(data);
    const save_env: save_paths.Env = .{ .app_data = data };
    const saves = try savesOf(unpacked.dir, save_env);
    defer allocator.free(saves);
    try expect(std.mem.startsWith(u8, saves, data));
    const slot = try std.fs.path.join(allocator, &.{ saves, "slot1.json" });
    defer allocator.free(slot);
    const save_bytes = "{\"zigame_save\":1,\"project\":\"Gate14\",\"variables\":{\"vars\":[{\"name\":\"coins\",\"number\":7}]},\"entities\":[]}\n";
    try Dir.cwd().createDirPath(io, saves);
    try Dir.cwd().writeFile(io, .{ .sub_path = slot, .data = save_bytes });

    // 1.0.1, through the updater's own stage and swap, into a new folder.
    _ = try gate.ops().spawn(.{ .name = "Gold", .components_json = "{\"Transform\":{\"position\":[3,1,0]}}" });
    try gate.checkpoint("Made the coin gold");
    var second = try gate.ops().publish(allocator, .{ .bump = .patch });
    defer second.deinit();
    const manifest = try artefactOf(&second, .update_manifest);
    var fetcher = fixture.FolderFetcher{ .base = fixture.update_base, .folder = std.fs.path.dirname(manifest.path).? };
    var found = (try @import("../package/launch.zig").findIn(allocator, io, unpacked.dir)).?;
    defer found.deinit(allocator);
    try expectEqual(update.Outcome.available, update.runForLaunch(allocator, io, fetcher.fetcher(), .{ .exe_dir = tester.downloads, .one_file = "Gate14.exe" }, found.config()));
    const swap = update.applyPendingIn(allocator, io, tester.downloads, "Gate14.exe");
    try expect(swap.swapped);
    var next = try tester.unpack(installed);
    defer next.deinit();
    try expect(!std.mem.eql(u8, unpacked.dir, next.dir));

    const kept = try Dir.cwd().readFileAlloc(io, slot, allocator, .limited(1 << 16));
    defer allocator.free(kept);
    try expectEqualStrings(save_bytes, kept);
    const saves_now = try savesOf(next.dir, save_env);
    defer allocator.free(saves_now);
    try expectEqualStrings(saves, saves_now);
}

/// Where the game unpacked at `dir` keeps its saves on the tester's machine:
/// its project's own name through `save/paths.zig`, as `Session.saveRoot`
/// resolves it for a read-only (packaged) project. Caller frees.
fn savesOf(dir: []const u8, env: save_paths.Env) ![]u8 {
    const project_dir = try std.fs.path.join(allocator, &.{ dir, "game" });
    defer allocator.free(project_dir);
    var project = try Project.openWith(allocator, project_dir, .{ .side_files = false });
    defer project.deinit();
    return save_paths.saveDirWith(allocator, env, project.manifest().name) orelse error.NoDataDirectory;
}

fn exists(path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

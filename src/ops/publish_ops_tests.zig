//! `publish_ops.zig` beyond the gate: targets this machine
//! cannot build, the installer and Linux targets, a project with no git, a
//! `dist/` git already tracked, and what the plan preselects. The gate
//! (`gate14_tests.zig`) is the Windows single file end to end; these are the
//! edges around it. Core tier: a stand-in launcher, a fake butler, no socket.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const publish_ops = @import("publish_ops.zig");
const fixture = @import("gate14/fixture.zig");
const blocking_io = @import("../util/blocking_io.zig");
const signing_support = @import("../package/signing_test_support.zig");
const web_support = @import("../package/web_test_support.zig");
const rt = @import("../package/runtimes_tests.zig");
const runtimes_mod = @import("../package/runtimes.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// A throwaway project (git optional) where every operating system's launcher
/// is a small stand-in carrying that system's executable magic
/// (`fixture.standInLauncher`), so any target can be "built" here — and no
/// tool, runtime download or butler of this machine is ever reached.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    session: *Session,
    /// This machine's own system's stand-in (what the host target ships).
    launcher: []u8,
    /// One stand-in per system: Windows, Linux, macOS.
    stand_ins: [3][]u8 = undefined,
    runtimes: [3]publish_ops.Runtime = undefined,
    /// The person's signing setup, a file in the sandbox that no test
    /// writes unless it is about signing: never the person's own.
    signing_config: []u8 = &.{},

    fn init(with_git: bool, runtimes: []const api.PublishTarget) !*Fixture {
        return initWith(with_git, runtimes, "sandbox3d");
    }

    /// `init` from another template (the Web target wants a 2D game).
    fn initWith(with_git: bool, runtimes: []const api.PublishTarget, template: []const u8) !*Fixture {
        if (with_git and !fixture.hasGit()) return error.SkipZigTest;
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(sandbox);
        const root = try std.fs.path.join(allocator, &.{ sandbox, "game" });
        errdefer allocator.free(root);
        if (with_git) {
            try test_project.createWithGit(root, template, "Edges");
        } else {
            var project = try Project.createWithOptions(allocator, root, template, "Edges", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{ .tmp = tmp, .sandbox = sandbox, .root = root, .session = session, .launcher = undefined };
        const systems = [_]std.Target.Os.Tag{ .windows, .linux, .macos };
        for (systems, &self.stand_ins) |system, *slot| slot.* = try fixture.standInLauncher(allocator, sandbox, system);
        self.launcher = self.standIn(builtin.os.tag);
        for (runtimes, 0..) |target, index| self.runtimes[index] = .{ .target = target, .path = self.standIn(target.os()) };
        self.signing_config = try std.fs.path.join(allocator, &.{ sandbox, "config", "zigame", "signing.json" });
        session.signing_config = self.signing_config;
        session.publish_host = .{
            // No butler anywhere: nothing here uploads.
            .env = .{ .path = sandbox, .home = sandbox },
            .runtimes = self.runtimes[0..runtimes.len],
            // This machine's own target ships its stand-in too.
            .launcher = self.launcher,
            .customize_windows_executable = false,
            // No ISCC, appimagetool or hdiutil of this machine, and no download.
            .tools_env = .{},
            .fetch_runtimes = false,
            .runtime_cache = sandbox,
        };
        return self;
    }

    fn standIn(self: *const Fixture, system: std.Target.Os.Tag) []u8 {
        return switch (system) {
            .windows => self.stand_ins[0],
            .linux => self.stand_ins[1],
            else => self.stand_ins[2],
        };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        for (self.stand_ins) |path| allocator.free(path);
        allocator.free(self.signing_config);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// Write the person's signing file as it is on disk, a broken one included
    /// (`set_signing` would refuse that).
    fn writeSigning(self: *Fixture, text: []const u8) !void {
        if (std.fs.path.dirname(self.signing_config)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = self.signing_config, .data = text });
    }

    /// Ship a minimal real PE as the Windows launcher: signtool (and its
    /// fake) sign a PE and pass over anything else.
    fn shipMinimalPe(self: *Fixture) !void {
        try signing_support.writeMinimalPe(allocator, io, self.stand_ins[0]);
    }

    /// Windows signing set up the person's way (`set_signing`), with the fake
    /// `tool` ("signtool", or "failing") as signtool.
    fn signWindowsWith(self: *Fixture, fakes: *const signing_support.FakeTools, tool: []const u8) !void {
        const path = try fakes.path(allocator, tool);
        defer allocator.free(path);
        const patch = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"thumbprint\":\"0123456789ABCDEF0123456789ABCDEF01234567\",\"signtool\":{f}}}}}", .{std.json.fmt(path, .{})});
        defer allocator.free(patch);
        try self.ops().setSigning(patch);
    }

    fn git(self: *Fixture, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ "git", "-C", self.root });
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, io, .{ .argv = argv.items });
        defer allocator.free(result.stderr);
        defer allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }
};

/// Hand the publish a web game module (a byte-built stand-in, `web_test_support.zig`); returns
/// its path (caller frees).
fn shipWebModule(edges: *Fixture) ![]u8 {
    const bytes = try web_support.goodModule(allocator);
    defer allocator.free(bytes);
    const path = try std.fs.path.join(allocator, &.{ edges.sandbox, "zigame.wasm" });
    errdefer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    edges.session.publish_host.web_module = path;
    return path;
}

fn find(report: *const api.PublishReport, kind: api.PublishArtefactKind) ?api.PublishArtefact {
    for (report.artefacts) |artefact| {
        if (artefact.kind == kind) return artefact;
    }
    return null;
}

test "a target with no launcher on this machine is skipped with its reason, and the rest is built" {
    // Only the Windows runtime is handed in (plus this machine's own launcher):
    // macOS has none unless this IS a Mac, so it is skipped by name and the
    // Windows single file is still built.
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\",\"macos\"]}");
    var plan = try edges.ops().planPublish(allocator, .{ .bump = .minor });
    defer plan.deinit();
    try expectEqualStrings("", plan.targets[0].reason);
    try expect(std.mem.indexOf(u8, plan.targets[1].reason, "macOS runtime") != null);

    var report = try edges.ops().publish(allocator, .{ .bump = .minor });
    defer report.deinit();
    try expectEqual(@as(usize, 1), report.skipped.len);
    try expectEqual(api.PublishTarget.macos, report.skipped[0].target);
    try expect(find(&report, .single_file) != null);
    try expect(find(&report, .app) == null);
    try expectEqualStrings("supplied", report.launcher_mode);
}

test "nothing buildable is refused before anything is written" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const edges = try Fixture.init(true, &.{});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"macos\"]}");
    const head = try edges.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(head);
    try expectError(error.NothingToBuild, edges.ops().publish(allocator, .{ .bump = .patch }));
    const after = try edges.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(after);
    try expectEqualStrings(head, after);
    try expect(!edges.session.project.exists("CHANGELOG.md"));
}

test "the installer target writes the Inno Setup script beside the Windows bundle, and the Linux target the tarball it uploads" {
    const edges = try Fixture.init(true, &.{ .windows, .linux });
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"installer\",\"linux\"]}");
    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    const script = find(&report, .installer_script) orelse return error.NoInstallerScript;
    try expect(std.mem.endsWith(u8, script.path, ".iss"));
    try expect(!script.uploads);
    // The installer alone is not the single file.
    try expect(find(&report, .single_file) == null);
    const tarball = find(&report, .tarball) orelse return error.NoTarball;
    try expect(std.mem.endsWith(u8, tarball.path, ".tar.gz"));
    try expect(tarball.uploads);
    var warned = false;
    for (report.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "Inno Setup") != null) warned = true;
    }
    try expect(warned);
    // Two share zips, one per operating system.
    var zips: usize = 0;
    for (report.artefacts) |artefact| {
        if (artefact.kind == .share_zip) zips += 1;
    }
    try expectEqual(@as(usize, 2), zips);
}

test "a project without git still publishes, with no checkpoint, no tag and a warning" {
    const edges = try Fixture.init(false, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    // The game's own, in a folder that is called like an agent CLI's.
    try edges.session.project.writeFile("_agents/scout.lua", "return {}\n");
    try edges.session.project.writeFile("server/.env", "API_KEY=for this person alone\n");
    var report = try edges.ops().publish(allocator, .{ .version = "0.3.0" });
    defer report.deinit();
    try expectEqualStrings("0.3.0", report.version);
    try expectEqualStrings("", report.tag);
    try expectEqualStrings("", report.checkpoint);
    var said = [_]bool{ false, false, false };
    for (report.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "not a git repository") != null) said[0] = true;
        if (std.mem.startsWith(u8, warning, "_agents/scout.lua: it stays out of every build")) said[1] = true;
        if (std.mem.startsWith(u8, warning, "server/.env: it stays out of every build")) said[2] = true;
    }
    try expectEqual([_]bool{ true, true, true }, said);
    try expect(find(&report, .single_file) != null);
    try expect(edges.session.project.exists("dist/releases/0.3.0/release.json"));
}

test "a dist/ git already tracks is untracked by the release checkpoint, and its files stay on disk" {
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    try edges.session.project.writeFile("dist/Old/old.txt", "an old build\n");
    const committed = try edges.ops().checkpoint(allocator, .{ .summary = "Old build", .kind = .direct_edit });
    allocator.free(committed.commit);
    const tracked_before = try edges.git(&.{ "ls-files", "dist" });
    defer allocator.free(tracked_before);
    try expect(tracked_before.len > 0);

    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    const tracked_after = try edges.git(&.{ "ls-files", "dist" });
    defer allocator.free(tracked_after);
    try expectEqualStrings("", tracked_after);
    try expect(edges.session.project.exists("dist/Old/old.txt"));
    const ignore = try edges.session.project.readFile(allocator, ".gitignore", 1 << 16);
    defer allocator.free(ignore);
    try expectEqual(@as(usize, 1), std.mem.count(u8, ignore, "\ndist/\n"));

    // A second release does not add the line twice.
    var again = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer again.deinit();
    const ignore_again = try edges.session.project.readFile(allocator, ".gitignore", 1 << 16);
    defer allocator.free(ignore_again);
    try expectEqualStrings(ignore, ignore_again);
}

test "a release whose notes are longer than a command line still gets its tag" {
    // The tag message — every caption since the last release — went on git's
    // command line as `-m`: past Windows' 32,767 characters the spawn failed
    // AFTER the release checkpoint and every build, and a retry failed the same
    // way, so D26's workflow (which runs on the tag) never fired.
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    const long: [8000]u8 = @splat('x');
    for (0..5) |index| {
        const subject = try std.fmt.allocPrint(allocator, "edit: change {d} {s}", .{ index, &long });
        defer allocator.free(subject);
        const committed = try edges.git(&.{ "-c", "user.name=zigame", "-c", "user.email=zigame@localhost", "commit", "-q", "--allow-empty", "-m", subject });
        allocator.free(committed);
    }
    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    const tag = try std.fmt.allocPrint(allocator, "v{s}", .{report.version});
    defer allocator.free(tag);
    const tags = try edges.git(&.{ "tag", "-l", tag });
    defer allocator.free(tags);
    try expectEqualStrings(tag, tags);
    const message = try edges.git(&.{ "tag", "-l", "--format=%(contents)", tag });
    defer allocator.free(message);
    try expect(message.len > 5 * long.len);
}

test "the plan preselects the version already typed when it is new, and a patch after a release" {
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    {
        var plan = try edges.ops().planPublish(allocator, .{});
        defer plan.deinit();
        // 0.0.0 is the template's placeholder, never a release.
        try expectEqual(api.PublishBump.patch, plan.suggested_bump);
    }
    try edges.ops().setMetadataSettings("{\"version\":\"0.4.0\"}");
    {
        var plan = try edges.ops().planPublish(allocator, .{});
        defer plan.deinit();
        try expectEqual(api.PublishBump.none, plan.suggested_bump);
        try expect(!plan.released);
    }
    var report = try edges.ops().publish(allocator, .{});
    report.deinit();
    {
        var plan = try edges.ops().planPublish(allocator, .{});
        defer plan.deinit();
        try expectEqual(api.PublishBump.patch, plan.suggested_bump);
        try expect(plan.released);
        try expectEqualStrings("0.4.0", plan.last_release);
    }
}

test "the launcher's build mode is spelled the way -Doptimize spells it, and a Debug one is a warning" {
    // Found by the first CLI run (2026-09-25): `@tagName(builtin.mode)` is
    // "debug" on the pinned Zig, so the report said "debug" and the Debug
    // warning, which compared against "Debug", never fired.
    try expectEqualStrings("Debug", publish_ops.modeName(.debug));
    try expectEqualStrings("ReleaseFast", publish_ops.modeName(.fast));
    const edges = try Fixture.init(true, &.{});
    defer edges.deinit();
    // This machine's own target, shipped from THIS binary's own mode.
    edges.session.publish_host.launcher = null;
    edges.session.publish_host.zip_level = .store;
    const host = @import("../project/publish_settings.zig").hostTarget() orelse return error.SkipZigTest;
    const targets = try std.fmt.allocPrint(allocator, "{{\"targets\":[\"{s}\"]}}", .{host.text()});
    defer allocator.free(targets);
    try edges.ops().setPublishSettings(targets);
    // With none handed in, the plan finds this binary...
    {
        var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
        defer plan.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const own = buffer[0..try std.process.executablePath(io, &buffer)];
        try expectEqual(@as(usize, 1), plan.targets.len);
        try expectEqualStrings("", plan.targets[0].reason);
        try expectEqualStrings(own, plan.targets[0].launcher);
    }
    // ...and the publish ships it as found there, but from a stand-in: a Debug
    // test binary is hundreds of megabytes to bundle.
    edges.session.publish_host.own_executable = edges.launcher;
    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    try fixture.expectOnlyStandIns(report.artefacts);
    try expectEqualStrings(publish_ops.modeName(builtin.mode), report.launcher_mode);
    var warned = false;
    for (report.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "Debug launcher") != null) warned = true;
    }
    try expectEqual(builtin.mode == .debug, warned);
}

test "the publish settings may change while the game plays; a publish may not" {
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPlayState(.playing);
    try edges.ops().setPublishSettings("{\"itch\":\"someone/edges\"}");
    try expectError(error.PlayInProgress, edges.ops().publish(allocator, .{ .bump = .patch }));
    try edges.ops().setPlayState(.stopped);
    const settings = try edges.ops().getPublishSettings(allocator);
    defer allocator.free(settings);
    try expect(std.mem.indexOf(u8, settings, "someone/edges") != null);
}

// ─── Signing: the person's setup, through every build a publish makes ──

test "a signing setup that is there and broken refuses the publish before anything is written, and the plan says why" {
    // D27: a file the person set up but that cannot be used is not "not set
    // up" — no build can honour it — so the refusal comes BEFORE the version,
    // the changelog and the checkpoint, and the plan already names it.
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    try edges.writeSigning("{\"zigame_signing\":1,\"windows\":{\"thumbprint\":\"not hex\"}}");
    {
        var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
        defer plan.deinit();
        var named = false;
        for (plan.problems) |problem| {
            if (std.mem.indexOf(u8, problem, "signing setup") != null) named = true;
        }
        try expect(named);
    }
    const head = try edges.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(head);
    try expectError(error.SigningFailed, edges.ops().publish(allocator, .{ .bump = .patch }));
    const after = try edges.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(after);
    try expectEqualStrings(head, after);
    try expect(!edges.session.project.exists("CHANGELOG.md"));
    try expect(!edges.session.project.exists("dist"));
    try expect(std.mem.indexOf(u8, edges.session.publish_failure.text(), edges.signing_config) != null);
}

test "a signing tool that refuses stops the release: no tag, no release folder, the tool's own words; the same version builds once it signs" {
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.shipMinimalPe();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    var fakes = try signing_support.FakeTools.init(allocator, io, edges.sandbox);
    defer fakes.deinit(allocator);
    try edges.signWindowsWith(&fakes, "failing");

    try expectError(error.SigningFailed, edges.ops().publish(allocator, .{ .bump = .patch }));
    const said = edges.session.publish_failure.text();
    if (std.mem.indexOf(u8, said, "No certificates were found") == null) std.debug.print("publish_failure: \"{s}\"\n", .{said});
    try expect(std.mem.indexOf(u8, said, "No certificates were found that met all the given criteria.") != null);
    // Nothing a person (or `upload_release`) could push: no tag, no folder.
    const tags = try edges.git(&.{ "tag", "--list", "v*" });
    defer allocator.free(tags);
    try expectEqualStrings("", tags);
    try expect(!edges.session.project.exists("dist/releases/0.0.1"));
    try expectError(error.NoRelease, edges.ops().uploadRelease(allocator, .{}));
    // The version's checkpoint stays, so the same version builds again.
    const subject = try edges.git(&.{ "log", "-1", "--format=%s" });
    defer allocator.free(subject);
    try expectEqualStrings("edit: Release 0.0.1", subject);

    try edges.signWindowsWith(&fakes, "signtool");
    var report = try edges.ops().publish(allocator, .{});
    defer report.deinit();
    try expectEqualStrings("0.0.1", report.version);
    try expectEqual(@as(?api.PublishSigned, .signed), (find(&report, .single_file) orelse return error.NoSingleFile).signing);
    try expectEqualStrings("", edges.session.publish_failure.text());
}

test "the .app is signed before hdiutil packs it into the .dmg, and the setup exe after ISCC makes it" {
    // The two platform artefacts a publish finishes with a tool: codesign
    // seals the .app (the fake writes `_CodeSignature/CodeResources`), THEN
    // hdiutil packs it — the fake lists what it was handed; ISCC makes the
    // setup exe (the fake copies a minimal PE there), THEN signtool signs it.
    const edges = try Fixture.init(true, &.{ .windows, .macos });
    defer edges.deinit();
    try edges.shipMinimalPe();
    try edges.ops().setPublishSettings("{\"targets\":[\"installer\",\"macos\"]}");
    var fakes = try signing_support.FakeTools.init(allocator, io, edges.sandbox);
    defer fakes.deinit(allocator);
    try edges.signWindowsWith(&fakes, "signtool");
    const codesign = try fakes.path(allocator, "codesign");
    defer allocator.free(codesign);
    const mac_setup = try std.fmt.allocPrint(allocator, "{{\"macos\":{{\"identity\":\"Developer ID Application: Edges (TEAM000014)\",\"codesign\":{f}}}}}", .{std.json.fmt(codesign, .{})});
    defer allocator.free(mac_setup);
    try edges.ops().setSigning(mac_setup);
    const tools = try std.fs.path.join(allocator, &.{ edges.sandbox, "platform-tools" });
    defer allocator.free(tools);
    const pe = try std.fs.path.join(allocator, &.{ edges.sandbox, "setup-template.exe" });
    defer allocator.free(pe);
    try signing_support.writeMinimalPe(allocator, io, pe);
    const iscc = try writePlatformTool(tools, .iscc, pe);
    defer allocator.free(iscc);
    const hdiutil = try writePlatformTool(tools, .hdiutil, pe);
    defer allocator.free(hdiutil);
    edges.session.publish_host.tools_env = .{ .iscc = iscc, .hdiutil = hdiutil };

    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    const app = find(&report, .app) orelse return error.NoApp;
    if (app.signing == null) std.debug.print("the .app carries no signing line\n", .{});
    try expectEqual(@as(?api.PublishSigned, .signed), app.signing);
    try expect(std.mem.indexOf(u8, app.signing_note, "Developer ID Application: Edges (TEAM000014)") != null);
    const dmg = find(&report, .dmg) orelse return error.NoDmg;
    try expectEqual(@as(?api.PublishSigned, .signed), dmg.signing);
    const listing_path = try std.fs.path.join(allocator, &.{ tools, "hdiutil.listing" });
    defer allocator.free(listing_path);
    const listing = try Dir.cwd().readFileAlloc(io, listing_path, allocator, .limited(1 << 20));
    defer allocator.free(listing);
    try expect(std.mem.indexOf(u8, listing, "CodeResources") != null);

    const setup = find(&report, .installer) orelse return error.NoSetupExe;
    try expectEqual(@as(?api.PublishSigned, .signed), setup.signing);
    const calls = try fakes.calls(allocator, io);
    defer signing_support.freeCalls(allocator, calls);
    var signed_setup = false;
    for (calls) |call| {
        if (std.mem.eql(u8, call[0], "signtool") and std.mem.eql(u8, call[call.len - 1], setup.path)) signed_setup = true;
    }
    try expect(signed_setup);
    // The setup exe's recorded size and digest are the SIGNED file's.
    const digest = try @import("../package/update.zig").hashFile(allocator, io, setup.path);
    try expectEqualStrings(&digest, setup.sha256);
}

/// A fake `ISCC` (copies `pe` to `<O>/<F>.exe`, a setup exe signtool will
/// sign) or `hdiutil` (lists the folder it packs into `hdiutil.listing`
/// beside itself, then writes the image). Windows: a `.cmd` over a `.ps1`;
/// elsewhere a `/bin/sh` script. Returns its path; caller frees.
fn writePlatformTool(dir: []const u8, tool: @import("../package/platform_tools.zig").Tool, pe: []const u8) ![]u8 {
    try Dir.cwd().createDirPath(io, dir);
    const name = switch (tool) {
        .iscc => "ISCC",
        .hdiutil => "hdiutil",
        .appimagetool => unreachable,
    };
    const windows_body = switch (tool) {
        .iscc =>
        \\$folder = ($args | Where-Object { $_ -like '/O*' } | Select-Object -First 1).Substring(2)
        \\$base = ($args | Where-Object { $_ -like '/F*' } | Select-Object -First 1).Substring(2)
        \\Copy-Item -LiteralPath '@PE@' -Destination (Join-Path $folder "$base.exe")
        \\exit 0
        \\
        ,
        else =>
        \\$listed = ''
        \\for ($i = 0; $i -lt $args.Count - 1; $i++) { if ($args[$i] -eq '-srcfolder') { $listed = $args[$i + 1] } }
        \\if ($listed) { Get-ChildItem -LiteralPath $listed -Recurse -Name | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'hdiutil.listing') }
        \\Set-Content -LiteralPath $args[$args.Count - 1] -Value 'dmg'
        \\exit 0
        \\
        ,
    };
    const posix_body = switch (tool) {
        .iscc =>
        \\#!/bin/sh
        \\for arg in "$@"; do case "$arg" in /O*) folder="${arg#/O}";; /F*) base="${arg#/F}";; esac; done
        \\cp '@PE@' "$folder/$base.exe"
        \\exit 0
        \\
        ,
        else =>
        \\#!/bin/sh
        \\here="$(dirname "$0")"
        \\prev=""; listed=""; last=""
        \\for arg in "$@"; do [ "$prev" = "-srcfolder" ] && listed="$arg"; prev="$arg"; last="$arg"; done
        \\[ -d "$listed" ] && (cd "$listed" && find . > "$here/hdiutil.listing")
        \\echo dmg > "$last"
        \\exit 0
        \\
        ,
    };
    const body = try std.mem.replaceOwned(u8, allocator, if (builtin.os.tag == .windows) windows_body else posix_body, "@PE@", pe);
    defer allocator.free(body);
    if (builtin.os.tag == .windows) {
        const script = try std.fmt.allocPrint(allocator, "{s}{c}{s}.ps1", .{ dir, std.fs.path.sep, name });
        defer allocator.free(script);
        try Dir.cwd().writeFile(io, .{ .sub_path = script, .data = body });
        const wrapper = try std.fmt.allocPrint(allocator, "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0{s}.ps1\" %*\r\n", .{name});
        defer allocator.free(wrapper);
        const path = try std.fmt.allocPrint(allocator, "{s}{c}{s}.cmd", .{ dir, std.fs.path.sep, name });
        errdefer allocator.free(path);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = wrapper });
        return path;
    }
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    errdefer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body, .flags = .{ .permissions = .executable_file } });
    return path;
}

test "the report's JSON — what the publish tool and zigame publish --json answer — says what signing did to each artefact" {
    const edges = try Fixture.init(false, &.{.windows});
    defer edges.deinit();
    try edges.shipMinimalPe();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\"]}");
    var fakes = try signing_support.FakeTools.init(allocator, io, edges.sandbox);
    defer fakes.deinit(allocator);
    try edges.signWindowsWith(&fakes, "signtool");
    var report = try edges.ops().publish(allocator, .{ .version = "0.2.0" });
    defer report.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try @import("publish_json.zig").writeReport(&json, &report);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    var single = false;
    for (parsed.value.object.get("artefacts").?.array.items) |artefact| {
        const kind = artefact.object.get("kind").?.string;
        const signed = artefact.object.get("signing") orelse return error.NoSigningField;
        const note = (artefact.object.get("signing_note") orelse return error.NoSigningNote).string;
        if (std.mem.eql(u8, kind, "single_file")) {
            try expectEqualStrings("signed", signed.string);
            try expect(std.mem.indexOf(u8, note, "signed with signtool") != null);
            single = true;
        }
        if (std.mem.eql(u8, kind, "changelog")) {
            try expect(signed == .null);
            try expectEqualStrings("", note);
        }
    }
    try expect(single);
}

test "a signing failure's words are cut on a whole character, never inside one" {
    // The sheet draws `Session.publish_failure` (and cuts its own status line
    // the same way); dvui's decoder refuses a broken UTF-8 sequence.
    const words = "signtool: C:/Users/Jos\xc3\xa9/\xe2\x86\x92 fails";
    try expectEqual(@as(usize, 5), publish_ops.wholeCharacters(words, 5));
    const e_acute = std.mem.indexOf(u8, words, "\xc3\xa9").?;
    try expectEqual(e_acute, publish_ops.wholeCharacters(words, e_acute + 1));
    try expectEqual(e_acute + 2, publish_ops.wholeCharacters(words, e_acute + 2));
    const arrow = std.mem.indexOf(u8, words, "\xe2\x86\x92").?;
    try expectEqual(arrow, publish_ops.wholeCharacters(words, arrow + 2));
    try expectEqual(arrow + 3, publish_ops.wholeCharacters(words, arrow + 3));
    try expectEqual(words.len, publish_ops.wholeCharacters(words, words.len));
    for (0..words.len + 1) |length| {
        try expect(std.unicode.utf8ValidateSlice(words[0..publish_ops.wholeCharacters(words, length)]));
    }
}

test "the Web target builds the browser folder and its zip into the release, and the zip goes to itch.io's html5 channel" {
    const edges = try Fixture.initWith(true, &.{}, "top_down_2d");
    defer edges.deinit();
    try edges.ops().setPhysicsSettings("{\"mode\":\"2d\"}");
    const module = try shipWebModule(edges);
    defer allocator.free(module);
    try edges.ops().setPublishSettings("{\"targets\":[\"web\"],\"itch\":\"someone/edges\"}");
    var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer plan.deinit();
    try expectEqual(@as(usize, 1), plan.targets.len);
    try expectEqual(api.PublishTarget.web, plan.targets[0].target);
    try expectEqualStrings("", plan.targets[0].reason);
    try expectEqualStrings(module, plan.targets[0].launcher);
    try expectEqualStrings("html5", plan.targets[0].channel);
    try expectEqual(@as(usize, 0), plan.problems.len);

    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    try expectEqual(@as(usize, 0), report.skipped.len);
    try expect(find(&report, .single_file) == null);
    const folder = find(&report, .folder) orelse return error.NoWebFolder;
    try expectEqual(api.PublishTarget.web, folder.target.?);
    try expect(std.mem.endsWith(u8, folder.path, "Edges-web"));
    const index = try std.fs.path.join(allocator, &.{ folder.path, "index.html" });
    defer allocator.free(index);
    try Dir.cwd().access(io, index, .{});
    const zip = find(&report, .web_zip) orelse return error.NoWebZip;
    try expect(zip.uploads);
    try expectEqual(api.PublishTarget.web, zip.target.?);
    try expect(std.mem.endsWith(u8, zip.path, "Edges-0.0.1-web.zip"));
    try expectEqual(@as(usize, 64), zip.sha256.len);

    // Uploading pushes that zip — and only that — to user/game:html5.
    const bin = try std.fs.path.join(allocator, &.{ edges.sandbox, "bin" });
    defer allocator.free(bin);
    const butler_path = try fixture.writeFakeButler(allocator, bin);
    allocator.free(butler_path);
    edges.session.publish_host.env = fixture.envWith(bin, edges.sandbox);
    try fixture.writeCredentials(allocator, edges.session.publish_host.env.?);
    var uploaded = try edges.ops().uploadRelease(allocator, .{});
    defer uploaded.deinit();
    try expectEqual(@as(usize, 1), uploaded.pushes.len);
    try expectEqual(api.PublishTarget.web, uploaded.pushes[0].target);
    try expectEqualStrings("html5", uploaded.pushes[0].channel);
    const calls = try fixture.butlerCalls(allocator, bin);
    defer allocator.free(calls);
    try expect(std.mem.indexOf(u8, calls, "Edges-0.0.1-web.zip someone/edges:html5 --userversion 0.0.1") != null);
}

test "a 3D-physics game's Web target builds beside the Windows one; without a module it is skipped with the reason" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    const module = try shipWebModule(edges);
    defer allocator.free(module);
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\",\"web\"]}");
    // sandbox3d simulates bodies in 3D: the web build has Jolt, so the Web target builds.
    var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer plan.deinit();
    try expectEqualStrings("", plan.targets[0].reason);
    try expectEqualStrings("", plan.targets[1].reason);
    try expectEqual(@as(usize, 0), plan.problems.len);
    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    try expectEqual(@as(usize, 0), report.skipped.len);
    try expect(find(&report, .single_file) != null);
    try expect(find(&report, .web_zip) != null);

    // No module at all: the plan says where one comes from, and a publish skips the target.
    const nowhere = try std.fs.path.join(allocator, &.{ edges.sandbox, "missing", "zigame.wasm" });
    defer allocator.free(nowhere);
    edges.session.publish_host.web_module = nowhere;
    var again = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer again.deinit();
    try expect(std.mem.indexOf(u8, again.targets[1].reason, "zig build web") != null);
}

test "the Web target of a project with native code: the plan names an untrusted project, then a missing engine archive, and is clear with one beside the module" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    const module = try shipWebModule(edges);
    defer allocator.free(module);
    try edges.ops().setPublishSettings("{\"targets\":[\"web\"]}");
    // The plan reads the file's presence; nothing is compiled.
    try edges.session.project.writeFile("src/root.zig", "pub const components = .{};\npub const systems = .{};\n");
    // A pin that names no engine archive: the engine's own (1.0.0 on) names
    // one, which the next test downloads.
    const pin = try rt.manifestJsonWithWebFiles(&.{}, null, null);
    defer allocator.free(pin);
    edges.session.runtime_manifest_override = pin;

    // D30 (9): the browser build links a project's Zig only for a project the person trusts.
    edges.session.trusted = false;
    var untrusted = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer untrusted.deinit();
    try expect(std.mem.indexOf(u8, untrusted.targets[0].reason, "not trusted") != null);

    edges.session.trusted = true;
    var no_archive = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer no_archive.deinit();
    try expect(std.mem.indexOf(u8, no_archive.targets[0].reason, "libzigame-web.a") != null);
    try expect(std.mem.indexOf(u8, no_archive.targets[0].reason, "zig build web") != null);

    const archive = try std.fs.path.join(allocator, &.{ edges.sandbox, "libzigame-web.a" });
    defer allocator.free(archive);
    try Dir.cwd().writeFile(io, .{ .sub_path = archive, .data = "!<arch>\n" });
    var ready = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer ready.deinit();
    try expectEqualStrings("", ready.targets[0].reason);
}

test "the Web target of a project with native code and no archive beside the module takes the one the engine pins: the plan says it downloads, then that it is ready" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    const module = try shipWebModule(edges);
    defer allocator.free(module);
    try edges.ops().setPublishSettings("{\"targets\":[\"web\"]}");
    try edges.session.project.writeFile("src/root.zig", "pub const components = .{};\npub const systems = .{};\n");
    edges.session.trusted = true;

    // A release's pin: a person's answer (2026-12-09) ships libzigame-web.a with it.
    const pin = try rt.manifestJsonWithWebFiles(&.{}, null, rt.web_archive);
    defer allocator.free(pin);
    edges.session.runtime_manifest_override = pin;
    var network: rt.FakeFetcher = .{ .published = &.{}, .archive = rt.web_archive };
    edges.session.publish_host.runtime_fetcher = network.fetcher();

    var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer plan.deinit();
    try expectEqualStrings("", plan.targets[0].reason);
    try expect(std.mem.indexOf(u8, plan.targets[0].note, "downloads the pinned engine archive first") != null);
    try expectEqual(@as(usize, 0), network.calls);

    // Downloaded (as a publish does first): the plan is ready, with nothing to fetch.
    var manifest = try runtimes_mod.parse(allocator, pin);
    defer manifest.deinit();
    var fetched = try runtimes_mod.ensureWebFile(.{ .allocator = allocator, .io = io, .manifest = &manifest, .cache_dir = edges.sandbox, .fetcher = network.fetcher() }, .archive);
    defer fetched.deinit();
    var cached = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer cached.deinit();
    try expectEqualStrings("", cached.targets[0].reason);
    try expectEqualStrings("", cached.targets[0].note);
    try expectEqual(@as(usize, 1), network.calls);
}

test "an untrusted project with native code: every desktop target's plan says so, and a publish builds none of its Zig" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    const edges = try Fixture.init(true, &.{.windows});
    defer edges.deinit();
    try edges.ops().setPublishSettings("{\"targets\":[\"windows\",\"linux\"]}");
    try edges.session.project.writeFile("src/root.zig", "pub const components = .{};\npub const systems = .{};\n");

    // a desktop build compiles and loads src/ only for a
    // project the person trusts, as the browser build does (D30 (9)).
    edges.session.trusted = false;
    var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer plan.deinit();
    for (plan.targets) |target| try expect(std.mem.indexOf(u8, target.reason, "not trusted") != null);
    try expectError(error.NothingToBuild, edges.ops().publish(allocator, .{ .bump = .patch }));
    // Nothing was compiled: no native build folder under .zigame/.
    try expect(!edges.session.project.exists(".zigame/native"));

    edges.session.trusted = true;
    var trusted = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer trusted.deinit();
    // Trusted, no target is refused for trust. A target this host cannot build
    // for other reasons keeps its own (on Windows, Linux has no published runtime
    // yet), and the host's own target builds.
    var buildable: usize = 0;
    for (trusted.targets) |target| {
        try expect(std.mem.indexOf(u8, target.reason, "not trusted") == null);
        if (target.reason.len == 0) buildable += 1;
    }
    try expect(buildable >= 1);
}

test "with no module beside zigame, the Web target uses the browser module the engine pins: the plan says it downloads, the publish fetches and checks it once" {
    const edges = try Fixture.initWith(false, &.{}, "top_down_2d");
    defer edges.deinit();
    try edges.ops().setPhysicsSettings("{\"mode\":\"2d\"}");
    try edges.ops().setPublishSettings("{\"targets\":[\"web\"]}");
    const module = try web_support.goodModule(allocator);
    defer allocator.free(module);
    const pin = try rt.manifestJsonWithWeb(&.{}, module);
    defer allocator.free(pin);
    edges.session.runtime_manifest_override = pin;
    var network: rt.FakeFetcher = .{ .published = &.{}, .web = module };
    edges.session.publish_host.runtime_fetcher = network.fetcher();

    var plan = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer plan.deinit();
    try expectEqualStrings("", plan.targets[0].reason);
    try expect(std.mem.indexOf(u8, plan.targets[0].note, "downloads the pinned browser module first") != null);
    try expectEqual(@as(usize, 0), network.calls);

    var report = try edges.ops().publish(allocator, .{ .bump = .patch });
    defer report.deinit();
    try expectEqual(@as(usize, 0), report.skipped.len);
    try expect(find(&report, .web_zip) != null);
    try expectEqual(@as(usize, 1), network.calls);

    // Now it is cached: the plan names it, and nothing is fetched again.
    var cached = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer cached.deinit();
    try expectEqualStrings("", cached.targets[0].note);
    try expect(std.mem.endsWith(u8, cached.targets[0].launcher, "zigame.wasm"));
    try expect(std.mem.indexOf(u8, cached.targets[0].launcher, "web-") != null);

    // A pin that names no browser module: the target says where one comes from.
    const no_web = try rt.manifestJson(&.{});
    defer allocator.free(no_web);
    edges.session.runtime_manifest_override = no_web;
    var none = try edges.ops().planPublish(allocator, .{ .bump = .patch });
    defer none.deinit();
    try expect(std.mem.indexOf(u8, none.targets[0].reason, "zig build web") != null);
}

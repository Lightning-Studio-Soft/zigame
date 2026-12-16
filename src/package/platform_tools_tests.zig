//! Tests for the platform tools (`platform_tools.zig`): finding
//! `ISCC`, `hdiutil` and `appimagetool`, running them, saying where to get one
//! that is missing, and the per-platform artefacts `zigame build` writes for an
//! OS this machine is not. Core-only. The tools are FAKES that record their
//! argv (a `.cmd` + `.ps1` pair on Windows, a shell script elsewhere — the
//! `errors_for_humans_tests.writeEchoCli` pattern), and the network is the
//! fake `update.Fetcher` from `runtimes_tests.zig`.
const std = @import("std");
const builtin = @import("builtin");
const platform_tools = @import("platform_tools.zig");
const runtimes = @import("runtimes.zig");
const bundle = @import("bundle.zig");
const inno = @import("inno.zig");
const linux = @import("linux.zig");
const archive = @import("archive.zig");
const rt = @import("runtimes_tests.zig");
const signing = @import("signing.zig");
const signing_support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Tool = platform_tools.Tool;
const is_windows = builtin.os.tag == .windows;

// ─── Finding a tool ──────────────────────────────────────────────────────────

test "a platform tool is found through its variable, then PATH, then where its installer puts it" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const on_path = try writeFakeTool(bin, "ISCC", .{});
    defer allocator.free(on_path);

    // Nothing anywhere: not found.
    try expect((try platform_tools.find(allocator, io, .iscc, .{})) == null);

    // On PATH (with an unrelated folder first).
    const path_list = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ sandbox.path(), if (is_windows) @as(u8, ';') else ':', bin });
    defer allocator.free(path_list);
    const found = (try platform_tools.find(allocator, io, .iscc, .{ .path = path_list })).?;
    defer allocator.free(found);
    try expectEqualStrings(on_path, found);

    // Per-user and machine-wide Inno Setup 6 installs, without PATH.
    const per_user = try sandbox.write("local/Programs/Inno Setup 6/ISCC.exe", "MZ fake");
    defer allocator.free(per_user);
    const local = try sandbox.sub("local");
    defer allocator.free(local);
    const from_local = (try platform_tools.find(allocator, io, .iscc, .{ .local_app_data = local })).?;
    defer allocator.free(from_local);
    try expectSamePath(per_user, from_local);
    const machine = try sandbox.write("pf86/Inno Setup 6/ISCC.exe", "MZ fake");
    defer allocator.free(machine);
    const program_files_x86 = try sandbox.sub("pf86");
    defer allocator.free(program_files_x86);
    const from_program_files = (try platform_tools.find(allocator, io, .iscc, .{ .program_files_x86 = program_files_x86, .local_app_data = local })).?;
    defer allocator.free(from_program_files);
    try expectSamePath(machine, from_program_files);

    // The variable names it outright, and wins over PATH.
    const named = try sandbox.write("elsewhere/my-iscc.exe", "MZ fake");
    defer allocator.free(named);
    const overridden = (try platform_tools.find(allocator, io, .iscc, .{ .path = path_list, .iscc = named })).?;
    defer allocator.free(overridden);
    try expectSamePath(named, overridden);
    // …but a variable naming nothing is not a tool.
    const missing = try sandbox.sub("nothing-here.exe");
    defer allocator.free(missing);
    try expect((try platform_tools.find(allocator, io, .iscc, .{ .iscc = missing })) == null);
}

test "appimagetool is found where make_appimage.sh leaves it, and each tool only under its own names" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const cache_home = try sandbox.sub("cache");
    defer allocator.free(cache_home);
    const cached = try sandbox.write("cache/zigame/appimagetool-x86_64.AppImage", "\x7fELF fake");
    defer allocator.free(cached);
    const found = (try platform_tools.find(allocator, io, .appimagetool, .{ .xdg_cache_home = cache_home, .home = sandbox.path() })).?;
    defer allocator.free(found);
    try expectSamePath(cached, found);
    const home_bin = try sandbox.write("home/.local/bin/appimagetool", "\x7fELF fake");
    defer allocator.free(home_bin);
    const home = try sandbox.sub("home");
    defer allocator.free(home);
    const from_home = (try platform_tools.find(allocator, io, .appimagetool, .{ .home = home })).?;
    defer allocator.free(from_home);
    try expectSamePath(home_bin, from_home);

    // An ISCC on PATH is not an hdiutil.
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const iscc = try writeFakeTool(bin, "ISCC", .{});
    defer allocator.free(iscc);
    try expect((try platform_tools.find(allocator, io, .hdiutil, .{ .path = bin })) == null);
}

test "make_appimage.sh runs only the pinned appimagetool, checked against its SHA-256 first" {
    const script = try linux.renderAppImageScript(allocator, .{
        .name = "Game",
        .version = "1.0.0",
        .slug = "game",
        .launcher = "Game",
        .archive = "Game-linux-x86_64.tar.gz",
    });
    defer allocator.free(script);
    try expect(std.mem.indexOf(u8, script, "/continuous/") == null);
    try expect(std.mem.indexOf(u8, script, linux.appimagetool_url) != null);
    try expect(std.mem.indexOf(u8, script, linux.appimagetool_sha256) != null);
    // The check is a command, not a comment, and it comes before the tool runs.
    var check_at: ?usize = null;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| : (offset += line.len + 1) {
        const code = std.mem.trimStart(u8, line, " ");
        if (code.len == 0 or code[0] == '#') continue;
        if (check_at == null and std.mem.indexOf(u8, code, "sha256sum -c") != null) check_at = offset;
    }
    const runs_at = std.mem.indexOf(u8, script, "\"$TOOL\" \"$APPDIR\"") orelse return error.TestUnexpectedResult;
    try expect(check_at != null and check_at.? < runs_at);
}

test "a missing tool says which one it is and where to get it" {
    try expectContains(Tool.iscc.hint(), "winget install JRSoftware.InnoSetup");
    try expectContains(Tool.iscc.hint(), "https://jrsoftware.org/isdl.php");
    try expectContains(Tool.hdiutil.hint(), "macOS");
    try expectContains(Tool.hdiutil.hint(), "publish-workflow");
    try expectContains(Tool.appimagetool.hint(), "https://github.com/AppImage/appimagetool/releases");
    for (std.enums.values(Tool)) |tool| {
        try expect(tool.displayName().len > 0);
        try expect(std.mem.startsWith(u8, tool.overrideVariable(), "ZIGAME_"));
    }
}

// ─── Running a tool ──────────────────────────────────────────────────────────

test "ISCC is run on the script with the output named, and the Setup exe is the artefact" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const tool = try writeFakeTool(bin, "ISCC", .{ .create = "/F" });
    defer allocator.free(tool);
    const out = try sandbox.sub("dist");
    defer allocator.free(out);
    const script = try sandbox.write("dist/My Game.iss", "; fake");
    defer allocator.free(script);

    var run = try platform_tools.buildInstaller(allocator, io, tool, script, out, "My Game");
    defer run.deinit();
    try expect(run.ok());
    const expected = try std.fs.path.join(allocator, &.{ out, "My Game-setup.exe" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, run.artefact.?);
    const argv = try recordedArgv(bin, "ISCC");
    defer freeLines(argv);
    try expectEqual(@as(usize, 4), argv.len);
    try expectEqualStrings("/Q", argv[0]);
    try expect(std.mem.startsWith(u8, argv[1], "/O"));
    try expectEqualStrings(out, argv[1][2..]);
    try expectEqualStrings("/FMy Game-setup", argv[2]);
    try expectEqualStrings(script, argv[3]);
}

test "a tool that fails is reported with its exit code and the end of what it said" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const tool = try writeFakeTool(bin, "ISCC", .{ .fail_with = "Error on line 12: unknown directive" });
    defer allocator.free(tool);
    const out = try sandbox.sub("dist");
    defer allocator.free(out);
    const script = try sandbox.write("dist/My Game.iss", "; fake");
    defer allocator.free(script);

    var run = try platform_tools.buildInstaller(allocator, io, tool, script, out, "My Game");
    defer run.deinit();
    try expect(!run.ok());
    try expectEqual(@as(?u32, 3), run.exit_code);
    try expectContains(run.output, "Error on line 12: unknown directive");
}

test "a tool that exits 0 without writing its artefact has not succeeded" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const tool = try writeFakeTool(bin, "ISCC", .{});
    defer allocator.free(tool);
    const out = try sandbox.sub("dist");
    defer allocator.free(out);
    const script = try sandbox.write("dist/My Game.iss", "; fake");
    defer allocator.free(script);
    // A Setup exe from an EARLIER build must not pass for this one's.
    const stale = try sandbox.write("dist/My Game-setup.exe", "MZ last week's installer");
    defer allocator.free(stale);

    var run = try platform_tools.buildInstaller(allocator, io, tool, script, out, "My Game");
    defer run.deinit();
    try expect(!run.ok());
    try expectEqual(@as(?u32, 0), run.exit_code);
    try expect(!rt.has(&.{stale}));
}

test "hdiutil makes a compressed image from a staged copy of the .app, and the stage goes away" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const tool = try writeFakeTool(bin, "hdiutil", .{ .create = "last" });
    defer allocator.free(tool);
    const out = try sandbox.sub("dist");
    defer allocator.free(out);
    const plist = try sandbox.write("dist/My Game.app/Contents/Info.plist", "<plist/>");
    defer allocator.free(plist);
    const app = try sandbox.sub("dist/My Game.app");
    defer allocator.free(app);

    var run = try platform_tools.buildDmg(allocator, io, tool, app, out, "My Game", "1.2.0");
    defer run.deinit();
    try expect(run.ok());
    const dmg = try std.fs.path.join(allocator, &.{ out, "My Game-1.2.0.dmg" });
    defer allocator.free(dmg);
    try expectEqualStrings(dmg, run.artefact.?);
    const argv = try recordedArgv(bin, "hdiutil");
    defer freeLines(argv);
    try expectEqual(@as(usize, 9), argv.len);
    try expectEqualStrings("create", argv[0]);
    try expectEqualStrings("-volname", argv[1]);
    try expectEqualStrings("My Game", argv[2]);
    try expectEqualStrings("-srcfolder", argv[3]);
    try expectEqualStrings("-ov", argv[5]);
    try expectEqualStrings("-format", argv[6]);
    try expectEqualStrings("UDZO", argv[7]);
    try expectEqualStrings(dmg, argv[8]);
    // The stage held the .app itself (the fake listed it) and is gone now.
    const listing = try rt.readFile(&.{ bin, "hdiutil.listing" });
    defer allocator.free(listing);
    try expectContains(listing, "Info.plist");
    try expect(!rt.has(&.{argv[4]}));
    try expect(rt.has(&.{ app, "Contents", "Info.plist" }));
}

test "appimagetool gets an AppDir with AppRun, the menu entry, an icon and the game beside the launcher" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const bin = try sandbox.sub("bin");
    defer allocator.free(bin);
    const tool = try writeFakeTool(bin, "appimagetool", .{ .create = "last" });
    defer allocator.free(tool);
    const game = try sandbox.bundleWith("dist", "My Game", rt.linux_runtime);
    defer allocator.free(game);
    const out = try sandbox.sub("dist");
    defer allocator.free(out);

    var run = try platform_tools.buildAppImage(allocator, io, tool, game, out, .{
        .name = "My Game",
        .version = "1.2.0",
        .slug = "my-game",
        .launcher = "My Game",
        .archive = "My Game-linux-x86_64.tar.gz",
    });
    defer run.deinit();
    try expect(run.ok());
    const image = try std.fs.path.join(allocator, &.{ out, "my-game-1.2.0-x86_64.AppImage" });
    defer allocator.free(image);
    try expectEqualStrings(image, run.artefact.?);

    const argv = try recordedArgv(bin, "appimagetool");
    defer freeLines(argv);
    try expectEqual(@as(usize, 2), argv.len);
    try expectEqualStrings(image, argv[1]);
    const arch = try rt.readFile(&.{ bin, "appimagetool.arch" });
    defer allocator.free(arch);
    try expectEqualStrings("x86_64", std.mem.trim(u8, arch, " \r\n"));
    // What the tool was handed, as it saw it.
    const listing = try rt.readFile(&.{ bin, "appimagetool.listing" });
    defer allocator.free(listing);
    for ([_][]const u8{ "AppRun", "my-game.desktop", "my-game.png", "zigame-launch.json", "project.json", "256x256" }) |needle| {
        try expectContains(listing, needle);
    }
    // A successful run leaves no AppDir behind.
    try expect(!rt.has(&.{argv[0]}));
}

// ─── The artefacts for another platform ──────────────────────────────────────

test "a Windows machine's --targz ships a Linux tarball around the pinned Linux runtime" {
    var fixture = try Fixture.init(&.{.{ .target = .linux_x86_64, .bytes = rt.linux_runtime }});
    defer fixture.deinit();

    var report = try fixture.build(&.{.targz}, .{});
    defer report.deinit();
    try expectEqual(@as(usize, 1), report.items.len);
    const item = report.items[0];
    try expectEqual(runtimes.Target.linux_x86_64, item.target);
    try expectEqual(runtimes.Source.downloaded, item.runtime.?);
    try expectEqual(platform_tools.State.tool_missing, item.state);
    try expectContains(item.note, "appimagetool");

    // <out>/linux-x86_64/My Game-linux-x86_64.tar.gz, beside the Linux bundle.
    const tarball = item.written.?;
    try expectEqualStrings("My Game-linux-x86_64.tar.gz", std.fs.path.basename(tarball));
    try expectEqualStrings("linux-x86_64", std.fs.path.basename(std.fs.path.dirname(tarball).?));
    var entries = try readTarGz(tarball);
    defer entries.deinit();
    const launcher = entries.find("My Game/My Game").?;
    try expectEqualStrings(rt.linux_runtime, launcher.content);
    try expect(launcher.executable);
    try expect(entries.find("My Game/My Game.exe") == null);
    try expect(entries.find("My Game/game/project.json") != null);
}

test "a Mac .app skeleton from any machine carries the macOS runtime and says why there is no .dmg" {
    var fixture = try Fixture.init(&.{.{ .target = .macos_aarch64, .bytes = rt.macos_runtime }});
    defer fixture.deinit();

    var report = try fixture.build(&.{.mac_app}, .{});
    defer report.deinit();
    const item = report.items[0];
    try expectEqual(platform_tools.State.tool_missing, item.state);
    const app = item.written.?;
    try expectEqualStrings("My Game.app", std.fs.path.basename(app));
    const launcher = try rt.readFile(&.{ app, "Contents", "MacOS", "My Game" });
    defer allocator.free(launcher);
    try expectEqualStrings(rt.macos_runtime, launcher);
    try expect(rt.has(&.{ app, "Contents", "Resources", "game", "project.json" }));
    try expectContains(item.note, "hdiutil");
    try expectContains(item.note, "unsigned");
    try expect(item.script != null);
}

test "an artefact whose runtime is not published is refused with a sentence, and the others still land" {
    var fixture = try Fixture.init(&.{});
    defer fixture.deinit();

    var report = try fixture.build(&.{ .targz, .installer }, .{});
    defer report.deinit();
    try expectEqual(@as(usize, 2), report.items.len);
    const tarball = report.items[0];
    try expectEqual(platform_tools.State.refused, tarball.state);
    try expect(tarball.written == null);
    try expectContains(tarball.note, "linux-x86_64");
    try expectContains(tarball.note, "published");
    // The installer is for the platform the fixture's bundle is (Windows), so
    // it needs no runtime at all.
    const setup = report.items[1];
    try expect(setup.written != null);
    try expect(setup.runtime == null);
    try expectEqualStrings("My Game.iss", std.fs.path.basename(setup.written.?));
    try expectEqual(platform_tools.State.tool_missing, setup.state);
    try expectContains(setup.note, "winget install JRSoftware.InnoSetup");
}

test "when the tool is there it is run, and its artefact is the finished one" {
    var fixture = try Fixture.init(&.{});
    defer fixture.deinit();
    const bin = try fixture.sandbox.sub("bin");
    defer allocator.free(bin);
    const tool = try writeFakeTool(bin, "ISCC", .{ .create = "/F" });
    defer allocator.free(tool);

    var report = try fixture.build(&.{.installer}, .{ .path = bin });
    defer report.deinit();
    const item = report.items[0];
    try expectEqual(platform_tools.State.finished, item.state);
    try expectEqualStrings("My Game-setup.exe", std.fs.path.basename(item.finished.?));
    try expectEqualStrings(tool, item.tool_path.?);
    try expect(rt.has(&.{item.finished.?}));

    // …and not when told not to.
    var quiet = try fixture.buildWith(&.{.installer}, .{ .path = bin }, false);
    defer quiet.deinit();
    try expectEqual(platform_tools.State.tools_off, quiet.items[0].state);
}

test "the .app is signed before hdiutil packs it, with the person's own setup (D26 x D27)" {
    // The two streams met here: platform_tools writes the .app and runs
    // hdiutil, signing signs the .app — and a .dmg of an unsigned .app ships
    // unsigned. The fake codesign seals `_CodeSignature/CodeResources` into
    // the .app; the fake hdiutil lists the folder it was given.
    var fixture = try Fixture.init(&.{.{ .target = .macos_aarch64, .bytes = rt.macos_runtime }});
    defer fixture.deinit();
    const bin = try fixture.sandbox.sub("bin");
    defer allocator.free(bin);
    const hdiutil = try writeFakeTool(bin, "hdiutil", .{ .create = "last" });
    defer allocator.free(hdiutil);
    var fakes = try signing_support.FakeTools.init(allocator, io, fixture.sandbox.path());
    defer fakes.deinit(allocator);
    const codesign = try fakes.path(allocator, "codesign");
    defer allocator.free(codesign);
    const config_text = try std.fmt.allocPrint(allocator, "{{\"zigame_signing\":1,\"macos\":{{\"identity\":\"Developer ID Application: Test\",\"codesign\":{f}}}}}", .{std.json.fmt(codesign, .{})});
    defer allocator.free(config_text);
    const config = try fixture.sandbox.write("signing.json", config_text);
    defer allocator.free(config);
    var signer = try signing.Signer.init(allocator, io, .{ .source = .{ .file = config } }, fixture.project_dir);
    defer signer.deinit();

    var report = try fixture.buildSigned(&.{.mac_app}, .{ .hdiutil = hdiutil }, &signer);
    defer report.deinit();
    const item = report.items[0];
    if (item.state != .finished) std.debug.print("the .app item: {s}: {s}\n", .{ @tagName(item.state), item.note });
    try expectEqual(platform_tools.State.finished, item.state);
    try expectEqual(@as(usize, 1), signer.report.entries.items.len);
    try expectEqual(signing.Outcome.signed, signer.report.entries.items[0].outcome);
    const listing = try rt.readFile(&.{ bin, "hdiutil.listing" });
    defer allocator.free(listing);
    try expectContains(listing, "CodeResources");
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// A project, its Windows bundle (a fake PE launcher, as a Windows machine
/// builds it), and the fake release its other platforms come from.
const Fixture = struct {
    sandbox: rt.Sandbox,
    project_dir: []u8,
    cache: []u8,
    network: rt.Network,
    result: bundle.Result,

    fn init(published: []const rt.Published) !Fixture {
        var sandbox = try rt.Sandbox.init();
        errdefer sandbox.deinit();
        const project_dir = try sandbox.project("My Game");
        errdefer allocator.free(project_dir);
        const cache = try sandbox.sub("cache");
        errdefer allocator.free(cache);
        const launcher = try sandbox.write("zigame.exe", rt.windows_runtime);
        defer allocator.free(launcher);
        var network = try rt.Network.init(published);
        errdefer network.deinit();
        const result = try bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .executable = launcher,
            .target = .windows_x86_64,
            .host = .windows_x86_64,
            .customize_windows_executable = false,
        }, null);
        return .{ .sandbox = sandbox, .project_dir = project_dir, .cache = cache, .network = network, .result = result };
    }

    fn build(self: *Fixture, wanted: []const platform_tools.Artefact, env: platform_tools.Env) !platform_tools.Report {
        return self.buildWith(wanted, env, true);
    }

    fn buildWith(self: *Fixture, wanted: []const platform_tools.Artefact, env: platform_tools.Env, run_tools: bool) !platform_tools.Report {
        return self.buildOptions(wanted, env, run_tools, null);
    }

    fn buildSigned(self: *Fixture, wanted: []const platform_tools.Artefact, env: platform_tools.Env, signer: *signing.Signer) !platform_tools.Report {
        return self.buildOptions(wanted, env, true, signer);
    }

    fn buildOptions(self: *Fixture, wanted: []const platform_tools.Artefact, env: platform_tools.Env, run_tools: bool, signer: ?*signing.Signer) !platform_tools.Report {
        return platform_tools.buildArtefacts(.{
            .allocator = allocator,
            .io = io,
            .build = .{ .allocator = allocator, .io = io, .project_dir = self.project_dir, .customize_windows_executable = false, .host = .windows_x86_64 },
            .bundle_root = self.result.root,
            .bundle_target = .windows_x86_64,
            .wanted = wanted,
            .runtime = .{
                .allocator = allocator,
                .io = io,
                .manifest = &self.network.manifest,
                .target = .windows_x86_64,
                .cache_dir = self.cache,
                .fetcher = self.network.fake.fetcher(),
                .host = .windows_x86_64,
                .host_executable = "unused-host-executable",
            },
            .env = env,
            .run_tools = run_tools,
            .signer = signer,
        });
    }

    fn deinit(self: *Fixture) void {
        self.result.deinit();
        self.network.deinit();
        allocator.free(self.cache);
        allocator.free(self.project_dir);
        self.sandbox.deinit();
    }
};

/// What a fake tool does besides recording its argv (one per line) in
/// `<bin>/<name>.argv`, a recursive listing of its first argument's
/// folder in `<name>.listing` (or of `-srcfolder`'s), and `$ARCH` in `<name>.arch`.
const FakeBehaviour = struct {
    /// Write the artefact: "/F" → `<the /O folder>/<the /F name>.exe` (ISCC's
    /// shape), "last" → the last argument (hdiutil's and appimagetool's).
    create: ?[]const u8 = null,
    /// Print this on stderr and exit 3.
    fail_with: ?[]const u8 = null,
};

/// A fake tool named `name` in `dir`; returns the path `find` would return.
fn writeFakeTool(dir: []const u8, name: []const u8, behaviour: FakeBehaviour) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const create = behaviour.create orelse "";
    const fail = behaviour.fail_with orelse "";
    if (is_windows) {
        // ⚠ Not `function Echo` (errors_for_humans_tests): an alias beats a function.
        const ps1 = try std.fmt.allocPrint(allocator,
            \\$here = $PSScriptRoot
            \\Set-Content -LiteralPath (Join-Path $here '{[name]s}.argv') -Value $args
            \\Set-Content -LiteralPath (Join-Path $here '{[name]s}.arch') -Value "$env:ARCH"
            \\$listed = $args[0]
            \\for ($i = 0; $i -lt $args.Count - 1; $i++) {{ if ($args[$i] -eq '-srcfolder') {{ $listed = $args[$i + 1] }} }}
            \\if ($listed -and (Test-Path -LiteralPath $listed -PathType Container)) {{
            \\  Get-ChildItem -LiteralPath $listed -Recurse -Name | Set-Content -LiteralPath (Join-Path $here '{[name]s}.listing')
            \\}}
            \\$fail = '{[fail]s}'
            \\if ($fail) {{ [Console]::Error.WriteLine($fail); exit 3 }}
            \\$create = '{[create]s}'
            \\if ($create -eq 'last') {{ Set-Content -LiteralPath $args[$args.Count - 1] -Value 'built' }}
            \\if ($create -eq '/F') {{
            \\  $folder = ($args | Where-Object {{ $_ -like '/O*' }} | Select-Object -First 1).Substring(2)
            \\  $base = ($args | Where-Object {{ $_ -like '/F*' }} | Select-Object -First 1).Substring(2)
            \\  Set-Content -LiteralPath (Join-Path $folder "$base.exe") -Value 'MZ built'
            \\}}
            \\exit 0
            \\
        , .{ .name = name, .fail = fail, .create = create });
        defer allocator.free(ps1);
        const ps1_name = try std.fmt.allocPrint(allocator, "{s}.ps1", .{name});
        defer allocator.free(ps1_name);
        try writeIn(dir, ps1_name, ps1);
        const cmd = try std.fmt.allocPrint(allocator, "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0{s}.ps1\" %*\r\n", .{name});
        defer allocator.free(cmd);
        const cmd_name = try std.fmt.allocPrint(allocator, "{s}.cmd", .{name});
        defer allocator.free(cmd_name);
        try writeIn(dir, cmd_name, cmd);
        return std.fs.path.join(allocator, &.{ dir, cmd_name });
    }
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\here="$(dirname "$0")"
        \\printf '%s\n' "$@" > "$here/{[name]s}.argv"
        \\printf '%s\n' "$ARCH" > "$here/{[name]s}.arch"
        \\listed="$1"; prev=""
        \\for arg in "$@"; do [ "$prev" = "-srcfolder" ] && listed="$arg"; prev="$arg"; last="$arg"; done
        \\[ -d "$listed" ] && (cd "$listed" && find . > "$here/{[name]s}.listing")
        \\if [ -n '{[fail]s}' ]; then echo '{[fail]s}' >&2; exit 3; fi
        \\if [ '{[create]s}' = last ]; then echo built > "$last"; fi
        \\if [ '{[create]s}' = /F ]; then
        \\  for arg in "$@"; do case "$arg" in /O*) folder="${{arg#/O}}";; /F*) base="${{arg#/F}}";; esac; done
        \\  echo built > "$folder/$base.exe"
        \\fi
        \\exit 0
        \\
    , .{ .name = name, .fail = fail, .create = create });
    defer allocator.free(script);
    try writeIn(dir, name, script);
    var handle = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer handle.close(io);
    try handle.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ dir, name });
}

fn writeIn(dir: []const u8, name: []const u8, contents: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(full);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = contents });
}

/// The argv a fake recorded, one argument per line. Caller frees with `freeLines`.
fn recordedArgv(dir: []const u8, name: []const u8) ![][]u8 {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.argv", .{name});
    defer allocator.free(file_name);
    const text = try rt.readFile(&.{ dir, file_name });
    defer allocator.free(text);
    var lines: std.ArrayList([]u8) = .empty;
    errdefer freeLines(lines.items);
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        try lines.append(allocator, try allocator.dupe(u8, line));
    }
    return lines.toOwnedSlice(allocator);
}

fn freeLines(lines: [][]u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

/// The same file, whichever separators each spelling used.
fn expectSamePath(expected: []const u8, actual: []const u8) !void {
    try expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| {
        const same = left == right or (std.fs.path.isSep(left) and std.fs.path.isSep(right));
        if (!same) {
            std.debug.print("expected {s}\nfound    {s}\n", .{ expected, actual });
            return error.TestExpectedEqual;
        }
    }
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// One entry of a `.tar.gz`, read back through the engine's own ustar reader.
const TarEntry = struct {
    path: []u8,
    content: []u8,
    executable: bool,
};

const TarEntries = struct {
    list: std.ArrayList(TarEntry),

    fn find(self: *const TarEntries, path: []const u8) ?TarEntry {
        for (self.list.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }

    fn deinit(self: *TarEntries) void {
        for (self.list.items) |entry| {
            allocator.free(entry.path);
            allocator.free(entry.content);
        }
        self.list.deinit(allocator);
    }
};

fn readTarGz(path: []const u8) !TarEntries {
    const window_len = @max(64 * 1024, std.compress.flate.max_window_len);
    const file_buffer = try allocator.alloc(u8, window_len);
    defer allocator.free(file_buffer);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var file_reader = file.reader(io, file_buffer);
    var decompress: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    var entries = archive.Reader{ .in = &decompress.reader };
    var result = TarEntries{ .list = .empty };
    errdefer result.deinit();
    while (try entries.next()) |entry| {
        if (entry.kind != .file) continue;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try entries.streamEntry(&out.writer);
        const owned = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(owned);
        try result.list.append(allocator, .{ .path = owned, .content = try out.toOwnedSlice(), .executable = entry.executable });
    }
    return result;
}

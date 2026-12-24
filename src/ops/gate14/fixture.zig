//! **The Phase 14 gate's stand-ins**, shared byte for byte by its two halves
//! (`src/ops/gate14_tests.zig` and `src/editor/gate14_tests.zig`).
//!
//! The gate reads: *from the editor, `/publish` produces a Windows single-file
//! build with an icon and a version, uploads it to an itch.io page, and a
//! tester on a clean machine plays it; a second publish delivers 1.0.1 through
//! the updater.* Three parts of that sentence need a person and are never
//! reached from a test (COMMON4): a real itch.io page with `butler`
//! credentials, a tester's clean machine, and a real https update host. Each has
//! a stand-in here, and each says what it stands in for:
//!
//!   * **butler** — `writeFakeButler`: a script named `butler` that appends
//!     every argument list it is started with to `butler-calls.txt` beside it
//!     and exits 0. The argv the engine passes IS the contract with itch.io
//!     (`butler push <file> <user/game>:<channel> --userversion <version>
//!     --json`), so recording it is the whole check; its push prints what the
//!     real one prints with `--json` (progress, build `fake_build_id`), and its
//!     `login --identity <path>` prints the real one's link and writes a key at
//!     `<path>` once `finishLogin` says the browser is done. Nothing is
//!     uploaded, no socket opens.
//!   * **broth and Windows** (Connect itch.io's install) — `FakeBroth`, an
//!     `update.Fetcher` serving `fakeButlerArchive` for one channel, and
//!     `FakeWindows`, a signature check that says whatever the test wants
//!     (itch corp. by default). The real Windows check is exercised on its own:
//!     refusing this archive's script (`package/butler_install_tests.zig`) and
//!     reading a real signer (`package/authenticode_tests.zig`).
//!   * **the clean machine** — `Tester`: a fresh "Downloads" folder the
//!     single-file build is copied into and a fresh per-user data directory it
//!     unpacks into (`single_file.prepareIn`, the seam the launcher's own
//!     `prepare` calls with `%LOCALAPPDATA%`), then the unpacked project is
//!     opened READ-ONLY (as the launcher opens it) and played headless for a
//!     number of frames through a `Session` — `startGame` and the fixed tick,
//!     exactly the loop `zigame run --headless` and a packaged game's
//!     `--headless --seconds N` run (`runtime/standalone.zig`).
//!   * **the update host** — `FolderFetcher`: `update.Fetcher`'s vtable
//!     answering every URL under the published base URL with the file of that
//!     name in the second release's `<Name>-update/` folder. `update.runForLaunch`
//!     stages it and `update.applyPendingIn` swaps it in exactly as a real
//!     start does.
const std = @import("std");
const test_project = @import("../../project/test_project.zig");
const builtin = @import("builtin");
const child_run = @import("../../util/child_run.zig");
const copy_file = @import("../../util/copy_file.zig");
const folder_walk = @import("../../util/folder_walk.zig");
const update = @import("../../package/update.zig");
const single_file = @import("../../package/single_file.zig");
const launch = @import("../../package/launch.zig");
const butler = @import("../../package/publish_butler.zig");
const butler_install = @import("../../package/butler_install.zig");
const authenticode = @import("../../package/authenticode.zig");
const png = @import("../../image/png.zig");
const project_mod = @import("../../project/project.zig");
const ops_mod = @import("../ops.zig");
const api = @import("../api.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const io = std.testing.io;

/// The game's name: no space, so a path in the fake butler's record needs no
/// unquoting on any shell.
pub const game_name = "Gate14";
/// The itch.io page the gate "uploads" to (never reached).
pub const itch_page = "tester/gate-14";
/// Where the gate's updates are "served" from (never reached).
pub const update_base = "https://updates.example/gate14";
/// The file the fake butler appends its argument lists to.
pub const calls_file = "butler-calls.txt";
/// How long the tester plays, in fixed frames (two seconds at 60 Hz).
pub const play_frames: u32 = 120;

/// The settings the gate publishes with: the Windows single file, an itch.io
/// page, and an update base URL (signed with the key `prepareGame` writes).
pub const settings_json = "{\"targets\":[\"windows\"],\"itch\":\"" ++ itch_page ++ "\",\"update_url\":\"" ++ update_base ++ "\"}";

/// The caption the `/publish` sheet gives its settings edits — publishing,
/// not the game, so no changelog lists it.
pub const settings_caption = "Publish settings: windows, itch.io " ++ itch_page ++ ", updates";

/// **The gate's game, as the person would have set it up**: an icon through
/// the metadata op, the publish settings through theirs, the update key
/// `zigame build <dir> --new-update-key` writes (git-ignored under
/// `.zigame/`), then two checkpoints — the sheet's own settings edit and a real
/// change, `Added a coin`, which is what the first release's changelog is.
pub fn prepareGame(allocator: Allocator, session: *Session, key: @import("../../package/manifest_sign.zig").Ed25519.KeyPair) !void {
    const icon = try iconPng(allocator);
    defer allocator.free(icon);
    try session.project.writeFile("assets/icon.png", icon);
    try session.ops().setMetadataSettings("{\"icon\":\"assets/icon.png\"}");
    try session.ops().setPublishSettings(settings_json);
    try @import("../../package/manifest_sign.zig").writeSecret(allocator, io, session.project.root, key);
    try checkpoint(allocator, session, settings_caption);
    _ = try session.ops().spawn(.{ .name = "Coin", .components_json = "{\"Transform\":{\"position\":[2,1,0]}}" });
    try checkpoint(allocator, session, "Added a coin");
}

/// One `edit:` checkpoint, as a person's direct edit makes it.
pub fn checkpoint(allocator: Allocator, session: *Session, summary: []const u8) !void {
    const result = try session.ops().checkpoint(allocator, .{ .summary = summary, .kind = .direct_edit });
    allocator.free(result.commit);
}

/// `git <args>` in `root`; trimmed stdout. Caller frees.
pub fn git(allocator: Allocator, root: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "-C", root });
    try argv.appendSlice(allocator, args);
    const result = try child_run.runUnheld(allocator, io, .{ .argv = argv.items });
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);
    if (!result.term.success()) return error.GitFailed;
    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
}

/// Whether `git` is on `PATH` here (the release checkpoint and tag need it).
pub fn hasGit() bool {
    return test_project.hasGit();
}

/// A square PNG the project uses as its icon (`assets/icon.png`).
pub fn iconPng(allocator: Allocator) ![]u8 {
    var pixels: [64 * 64 * 4]u8 = undefined;
    for (0..64) |row| {
        for (0..64) |column| {
            const at = (row * 64 + column) * 4;
            pixels[at + 0] = @intCast(column * 4);
            pixels[at + 1] = @intCast(row * 4);
            pixels[at + 2] = 200;
            pixels[at + 3] = 255;
        }
    }
    return png.encodeRgba(allocator, 64, 64, &pixels);
}

/// The stand-in for the zigame binary a folder test packages (a test must not
/// copy its own 20+ MB executable for every step). `customize_windows_executable`
/// is off wherever this is shipped: it is not a PE.
pub const fake_launcher_contents = "MZ this stands in for the zigame launcher";

/// **A stand-in launcher for one operating system**, carrying that system's
/// executable magic (`runtimes.formatOfBytes`: `MZ`, `\x7fELF`, Mach-O's
/// `cf fa ed fe`) — what `bundle.build` checks a platform's launcher by
/// — and nothing else. Returns its absolute path; caller frees.
pub fn standInLauncher(allocator: Allocator, dir: []const u8, os: std.Target.Os.Tag) ![]u8 {
    const file_name, const contents = switch (os) {
        .windows => .{ "zigame.exe", fake_launcher_contents },
        .linux => .{ "zigame-linux", "\x7fELF this stands in for the Linux zigame" },
        else => .{ "zigame-macos", "\xcf\xfa\xed\xfe this stands in for the macOS zigame" },
    };
    const path = try std.fs.path.join(allocator, &.{ dir, file_name });
    errdefer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
    return path;
}

/// The most any one artefact of a release made from stand-in launchers
/// comes to: the game and a stand-in are a few megabytes, and a Debug test
/// binary is hundreds.
pub const stand_in_artefact_bytes: u64 = 16 * 1024 * 1024;

/// Fails when an artefact is too big to carry only stand-ins
/// (`stand_in_artefact_bytes`): the publish shipped this test binary, whose
/// bundling, at each scale a test runs, is most of the test's time.
pub fn expectOnlyStandIns(artefacts: []const api.PublishArtefact) !void {
    for (artefacts) |artefact| {
        if (artefact.size <= stand_in_artefact_bytes) continue;
        std.debug.print("{s} is {d} bytes: it carries this test binary, not a stand-in launcher\n", .{ artefact.path, artefact.size });
        return error.ShippedTheTestBinary;
    }
}

/// The build number the fake butler's every push reports (`buildCreated`,
/// then the `result`), as the real one does with `--json`.
pub const fake_build_id = 1401;
/// The link the fake `butler login` prints, the shape of the real one (the
/// real redirect names a port; this one never opens).
pub const fake_login_link = "https://itch.io/user/oauth?client_id=butler&redirect_uri=http%3A%2F%2F127.0.0.1%3A9%2Foauth%2Fcallback&response_type=token&scope=wharf";
/// The file that stands for "the person finished logging in in the
/// browser": the fake `butler login` waits for it beside itself, then writes
/// the key where `--identity` says, as the real one does.
pub const login_go_file = "login-go";
/// With this file beside it, the fake `butler push` stops half way (after
/// `progress` 0.5) until `push-go` appears: how a test sees an upload's
/// progress on the sheet, which a real push shows for minutes.
pub const push_hold_file = "push-hold";
/// Lets a held push finish.
pub const push_go_file = "push-go";

/// Put a file named `name` (one of the handshake files) in `dir`.
pub fn touch(allocator: Allocator, dir: []const u8, name: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "go\n" });
}

/// **The fake `butler`'s program** for this OS (see `writeFakeButler`).
pub const fake_butler_script = if (builtin.os.tag == .windows) fake_butler_script_windows else fake_butler_script_posix;

/// The fake `butler` as a Windows batch file.
pub const fake_butler_script_windows =
    "@echo off\r\n" ++
    "echo %*>>\"%~dp0" ++ calls_file ++ "\"\r\n" ++
    "if \"%1\"==\"-V\" echo v15.24.0\r\n" ++
    "if \"%1\"==\"push\" goto push\r\n" ++
    "if \"%1\"==\"login\" goto login\r\n" ++
    "exit /b 0\r\n" ++
    ":push\r\n" ++
    "echo {\"type\":\"log\",\"level\":\"info\",\"message\":\"For channel: pushing first build\"}\r\n" ++
    "echo {\"type\":\"buildCreated\",\"buildId\":1401,\"channel\":\"fake\"}\r\n" ++
    "echo {\"type\":\"progress\",\"progress\":0.5,\"eta\":1,\"bps\":1000}\r\n" ++
    "if not exist \"%~dp0" ++ push_hold_file ++ "\" goto pushed\r\n" ++
    "set /a waited=0\r\n" ++
    ":pushwait\r\n" ++
    "if exist \"%~dp0" ++ push_go_file ++ "\" goto pushed\r\n" ++
    "set /a waited+=1\r\n" ++
    "if %waited% gtr 4000 exit /b 1\r\n" ++
    "ping -n 1 -w 10 127.0.0.1 >nul\r\n" ++
    "goto pushwait\r\n" ++
    ":pushed\r\n" ++
    "echo {\"type\":\"progress\",\"progress\":1,\"eta\":0,\"bps\":1000}\r\n" ++
    "echo {\"type\":\"result\",\"value\":{\"buildId\":1401,\"channel\":\"fake\",\"dryRun\":false,\"skipped\":false,\"reason\":\"\"}}\r\n" ++
    "exit /b 0\r\n" ++
    ":login\r\n" ++
    "echo If it hasn't already, open the following link in your browser to authenticate: 1>&2\r\n" ++
    "echo https://itch.io/user/oauth?client_id=butler^&redirect_uri=http%%3A%%2F%%2F127.0.0.1%%3A9%%2Foauth%%2Fcallback^&response_type=token^&scope=wharf 1>&2\r\n" ++
    "set /a waited=0\r\n" ++
    ":wait\r\n" ++
    "if exist \"%~dp0" ++ login_go_file ++ "\" goto done\r\n" ++
    "set /a waited+=1\r\n" ++
    "if %waited% gtr 4000 exit /b 1\r\n" ++
    "ping -n 1 -w 10 127.0.0.1 >nul\r\n" ++
    "goto wait\r\n" ++
    ":done\r\n" ++
    "if not exist \"%~dp3\" mkdir \"%~dp3\"\r\n" ++
    "echo not a real key>\"%~3\"\r\n" ++
    "exit /b 0\r\n";

/// The fake `butler` as a POSIX shell script.
pub const fake_butler_script_posix =
    "#!/bin/sh\n" ++
    "here=\"$(dirname \"$0\")\"\n" ++
    "printf '%s\\n' \"$*\" >> \"$here/" ++ calls_file ++ "\"\n" ++
    "case \"$1\" in\n" ++
    "  -V) echo v15.24.0 ;;\n" ++
    "  push)\n" ++
    "    echo '{\"type\":\"log\",\"level\":\"info\",\"message\":\"For channel: pushing first build\"}'\n" ++
    "    echo '{\"type\":\"buildCreated\",\"buildId\":1401,\"channel\":\"fake\"}'\n" ++
    "    echo '{\"type\":\"progress\",\"progress\":0.5,\"eta\":1,\"bps\":1000}'\n" ++
    "    if [ -f \"$here/" ++ push_hold_file ++ "\" ]; then waited=0; while [ ! -f \"$here/" ++ push_go_file ++ "\" ]; do waited=$((waited+1)); [ $waited -gt 4000 ] && exit 1; sleep 0.01; done; fi\n" ++
    "    echo '{\"type\":\"progress\",\"progress\":1,\"eta\":0,\"bps\":1000}'\n" ++
    "    echo '{\"type\":\"result\",\"value\":{\"buildId\":1401,\"channel\":\"fake\",\"dryRun\":false,\"skipped\":false,\"reason\":\"\"}}' ;;\n" ++
    "  login)\n" ++
    "    echo \"If it hasn't already, open the following link in your browser to authenticate:\" >&2\n" ++
    "    echo '" ++ fake_login_link ++ "' >&2\n" ++
    "    waited=0\n" ++
    "    while [ ! -f \"$here/" ++ login_go_file ++ "\" ]; do waited=$((waited+1)); [ $waited -gt 4000 ] && exit 1; sleep 0.01; done\n" ++
    "    mkdir -p \"$(dirname \"$3\")\"\n" ++
    "    echo 'not a real key' > \"$3\" ;;\n" ++
    "esac\n" ++
    "exit 0\n";

/// The fake butler's file name on this OS.
pub const fake_butler_name = if (builtin.os.tag == .windows) "butler.cmd" else "butler";

/// **A fake `butler`**: records every argument list it is started with, one
/// line each, into `<dir>/butler-calls.txt`, and succeeds. On Windows a `.cmd`
/// (Zig's `std.process` quotes a batch file's arguments itself); elsewhere a
/// `/bin/sh` script. Answers `-V` with a version like the real one; `push`
/// prints what the real one prints with `--json` (a log line, `buildCreated`
/// with build `fake_build_id`, two progress lines, the `result`); `login
/// --identity <path>` prints the link to stderr like the real one, waits for
/// `login-go` beside itself (the person finishing in the browser), then writes
/// a key at `<path>` — never anywhere else, so the person's own login is never
/// touched. Returns its absolute path; caller frees.
pub fn writeFakeButler(allocator: Allocator, dir: []const u8) ![]u8 {
    try Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(allocator, &.{ dir, fake_butler_name });
    errdefer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = fake_butler_script });
    if (builtin.os.tag != .windows) {
        // The same call `editor/errors_for_humans_tests.zig`'s fake CLI makes.
        var directory = try Dir.cwd().openDir(io, dir, .{});
        defer directory.close(io);
        try directory.setFilePermissions(io, fake_butler_name, @fromBackingInt(@intCast(0o755)), .{});
    }
    return path;
}

/// "The person finished logging in in the browser": the file the fake
/// `butler login` in `dir` waits for.
pub fn finishLogin(allocator: Allocator, dir: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, login_go_file });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "go\n" });
}

// ─── broth, itch.io's distribution server ────────────────────────────────────

/// **A fake broth**: `update.Fetcher` answering `<broth>/<channel>/LATEST`
/// with `version` and `<broth>/<channel>/<version>/archive/default` with
/// `archive`; every other URL fails. Counts what it was asked, so a test can
/// say the network was (not) touched — no socket ever opens.
pub const FakeBroth = struct {
    channel: []const u8,
    version: []const u8,
    archive: []const u8,
    calls: usize = 0,
    archive_calls: usize = 0,

    pub fn fetcher(self: *FakeBroth) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeBroth = @ptrCast(@alignCast(context));
        self.calls += 1;
        var buffer: [512]u8 = undefined;
        const latest = std.fmt.bufPrint(&buffer, "{s}/{s}/LATEST", .{ butler_install.broth_url, self.channel }) catch return update.FetchError.FetchFailed;
        if (std.mem.eql(u8, url, latest)) {
            sink.writeAll(self.version) catch return update.FetchError.WriteFailed;
            sink.writeAll("\n") catch return update.FetchError.WriteFailed;
            return;
        }
        const archive = std.fmt.bufPrint(&buffer, "{s}/{s}/{s}/archive/default", .{ butler_install.broth_url, self.channel, self.version }) catch return update.FetchError.FetchFailed;
        if (std.mem.eql(u8, url, archive)) {
            self.archive_calls += 1;
            sink.writeAll(self.archive) catch return update.FetchError.WriteFailed;
            return;
        }
        return update.FetchError.FetchFailed;
    }
};

/// **A fake Windows for the install's signature check**: every file it is
/// asked about gets `verdict` (by default, signed by itch corp.). Counts the
/// files it was asked about.
pub const FakeWindows = struct {
    verdict: authenticode.Verdict = .{ .trusted = authenticode.Signer.named(butler_install.signer_name, butler_install.signer_name) },
    checked: usize = 0,

    pub fn verifier(self: *FakeWindows) butler_install.Verifier {
        return .{ .context = self, .vtable = &.{ .verify = verifyImpl } };
    }

    fn verifyImpl(context: ?*anyopaque, allocator: Allocator, path: []const u8) authenticode.Error!authenticode.Verdict {
        _ = allocator;
        _ = path;
        const self: *FakeWindows = @ptrCast(@alignCast(context.?));
        self.checked += 1;
        return self.verdict;
    }
};

/// **butler's archive as broth serves it**, with the fake butler inside as
/// `channel`'s executable would be — `butler.cmd` beside two stand-in DLLs
/// for Windows (only a fake Windows approves a script), `butler` beside a
/// stand-in `.so` elsewhere. Made in `work_dir`. Caller frees the bytes.
pub fn fakeButlerArchive(allocator: Allocator, work_dir: []const u8, channel: butler_install.Channel) ![]u8 {
    const source = try std.fs.path.join(allocator, &.{ work_dir, "broth-files" });
    defer allocator.free(source);
    Dir.cwd().deleteTree(io, source) catch {};
    try Dir.cwd().createDirPath(io, source);
    const windows = channel == .windows_amd64;
    const files: []const [2][]const u8 = if (windows)
        &.{ .{ "butler.cmd", fake_butler_script_windows }, .{ "7z.dll", "MZ stands in for 7z.dll" }, .{ "c7zip.dll", "MZ stands in for c7zip.dll" } }
    else
        &.{ .{ "butler", fake_butler_script_posix }, .{ "7z.so", "\x7fELF stands in for 7z.so" } };
    for (files) |file| {
        const path = try std.fs.path.join(allocator, &.{ source, file[0] });
        defer allocator.free(path);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = file[1] });
    }
    const zip_path = try std.fs.path.join(allocator, &.{ work_dir, "broth-archive.zip" });
    defer allocator.free(zip_path);
    _ = try @import("../../package/publish_zip.zig").write(allocator, io, source, zip_path, .{ .executable_name = if (windows) null else "butler" });
    defer Dir.cwd().deleteFile(io, zip_path) catch {};
    return Dir.cwd().readFileAlloc(io, zip_path, allocator, .limited(1 << 20));
}

/// The pin a checksum-checked install of `archive` needs.
pub fn pinOf(archive: []const u8, version: []const u8, hex: *[64]u8) butler_install.Pin {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    hex.* = std.fmt.bytesToHex(digest, .lower);
    return .{ .version = version, .sha256 = hex };
}

/// What the fake butler recorded, with the quotes a shell may have kept
/// removed; "" when it never ran. Caller frees.
pub fn butlerCalls(allocator: Allocator, dir: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ dir, calls_file });
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (bytes) |byte| {
        if (byte == '"' or byte == '\r') continue;
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}

/// **The environment the gate's butler is found in**: PATH names only `bin`
/// (so the person's own butler, if there is one, is never seen), HOME is the
/// sandbox's (so their `butler login` is never seen either), and no
/// `BUTLER_API_KEY`. Strings borrow the caller's.
pub fn envWith(bin: []const u8, home: []const u8) butler.Env {
    return .{ .path = bin, .home = home, .app_data = home, .xdg_config_home = null, .api_key = null, .configured = null };
}

/// `envWith`, plus the engine's per-user tools folder in the sandbox — where
/// Connect itch.io installs butler (never the person's real one).
pub fn envWithTools(bin: []const u8, home: []const u8, tools: []const u8) butler.Env {
    var env = envWith(bin, home);
    env.tools_dir = tools;
    return env;
}

/// `butler login`'s result, as the engine looks for it: the credentials file
/// under `env`'s home.
pub fn writeCredentials(allocator: Allocator, env: butler.Env) !void {
    const path = (try butler.credentialsPath(allocator, env)) orelse return error.NoHome;
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "not a real key\n" });
}

/// A runtime pin (the D26 manifest) naming `systems`' stand-ins in `served`
/// under `https://runtimes.example/`, with their real sizes and SHA-256.
pub fn runtimePin(allocator: Allocator, served: []const u8, systems: []const std.Target.Os.Tag) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"release\":\"https://runtimes.example/v0.1.0\",\"targets\":{");
    for (systems, 0..) |system, index| {
        const path = try standInLauncher(allocator, served, system);
        defer allocator.free(path);
        const stat = try Dir.cwd().statFile(io, path, .{});
        const digest = try update.hashFile(allocator, io, path);
        const key = switch (system) {
            .windows => "windows-x86_64",
            .linux => "linux-x86_64",
            else => "macos-aarch64",
        };
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("\"{s}\":{{\"url\":\"https://runtimes.example/{s}\",\"size\":{d},\"sha256\":\"{s}\"}}", .{ key, std.fs.path.basename(path), stat.size, &digest });
    }
    try out.writer.writeAll("}}");
    return out.toOwnedSlice();
}

// ─── The update host ─────────────────────────────────────────────────────────

/// `update.Fetcher` over a folder: `<base>/<name>` answers the file `<name>` in
/// `folder`. Counts calls so a test can say the network was (not) touched.
pub const FolderFetcher = struct {
    base: []const u8,
    folder: []const u8,
    calls: usize = 0,

    pub fn fetcher(self: *FolderFetcher) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FolderFetcher = @ptrCast(@alignCast(context));
        self.calls += 1;
        const base = std.mem.trimEnd(u8, self.base, "/");
        if (!std.mem.startsWith(u8, url, base) or url.len <= base.len + 1) return update.FetchError.FetchFailed;
        const name = url[base.len + 1 ..];
        if (std.mem.indexOfAny(u8, name, "/\\") != null) return update.FetchError.FetchFailed;
        var path_buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ self.folder, std.fs.path.sep, name }) catch return update.FetchError.FetchFailed;
        const bytes = Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(256 << 20)) catch return update.FetchError.FetchFailed;
        defer std.testing.allocator.free(bytes);
        sink.writeAll(bytes) catch return update.FetchError.WriteFailed;
    }
};

// ─── The tester's clean machine ──────────────────────────────────────────────

/// What playing the unpacked game did.
pub const Played = struct {
    /// Fixed steps taken.
    frames: u32,
    /// The game was still playing at the end (nothing stopped it).
    playing: bool,
    /// Script failures reported while it played.
    script_errors: usize,
    /// The launch file's version.
    version_buffer: [64]u8 = undefined,
    version_len: usize = 0,

    pub fn version(self: *const Played) []const u8 {
        return self.version_buffer[0..self.version_len];
    }
};

/// **A clean machine**: a Downloads folder and a per-user data directory that
/// have never seen the game. Absolute paths, owned.
pub const Tester = struct {
    allocator: Allocator,
    /// Where the downloaded single-file build sits (and where `.update/` goes).
    downloads: []u8,
    /// The per-user games directory a single-file build unpacks into
    /// (`%LOCALAPPDATA%\zigame\games` on the tester's machine).
    games: []u8,

    pub fn init(allocator: Allocator, root: []const u8) !Tester {
        const downloads = try std.fs.path.join(allocator, &.{ root, "tester", "Downloads" });
        errdefer allocator.free(downloads);
        const games = try std.fs.path.join(allocator, &.{ root, "tester", "AppData", "Local", single_file.app_dir_name, single_file.games_dir_name });
        errdefer allocator.free(games);
        try Dir.cwd().createDirPath(io, downloads);
        return .{ .allocator = allocator, .downloads = downloads, .games = games };
    }

    pub fn deinit(self: *Tester) void {
        self.allocator.free(self.downloads);
        self.allocator.free(self.games);
        self.* = undefined;
    }

    /// The path the downloaded executable has. Caller frees.
    pub fn exePath(self: *const Tester, file_name: []const u8) ![]u8 {
        return std.fs.path.join(self.allocator, &.{ self.downloads, file_name });
    }

    /// "Download" a published single-file build: a copy into Downloads.
    pub fn download(self: *const Tester, published: []const u8) ![]u8 {
        const target = try self.exePath(std.fs.path.basename(published));
        errdefer self.allocator.free(target);
        try copy_file.copyFile(Dir.cwd(), published, Dir.cwd(), target, io, .{});
        return target;
    }

    /// Start the downloaded game the way the launcher does: unpack its payload
    /// (once) into the per-user games directory. Free with `Prepared.deinit`.
    pub fn unpack(self: *const Tester, exe_path: []const u8) !single_file.Prepared {
        const buffer = try self.allocator.alloc(u8, 64 * 1024);
        defer self.allocator.free(buffer);
        const file = try Dir.cwd().openFile(io, exe_path, .{});
        defer file.close(io);
        var reader = file.reader(io, buffer);
        const trailer = (try single_file.readTrailer(&reader)) orelse return error.NoPayload;
        return single_file.prepareIn(self.allocator, io, &reader, trailer, exe_path, self.games);
    }

    /// Play an unpacked game headless for `frames` fixed steps, read-only, as
    /// a packaged game plays (`runtime/standalone.zig`'s headless loop).
    pub fn play(self: *const Tester, unpacked_dir: []const u8, frames: u32) !Played {
        var found = (try launch.findIn(self.allocator, io, unpacked_dir)) orelse return error.NoLaunchFile;
        defer found.deinit(self.allocator);
        var played = Played{ .frames = 0, .playing = false, .script_errors = 0 };
        const version = found.config().version;
        played.version_len = @min(version.len, played.version_buffer.len);
        @memcpy(played.version_buffer[0..played.version_len], version[0..played.version_len]);

        // What the launcher says before it plays anything: nothing this
        // process opens may write under the bundle.
        project_mod.setSideFilesDefault(false);
        defer project_mod.setSideFilesDefault(true);
        const session = try Session.open(self.allocator, @import("../../util/blocking_io.zig").io(), found.project_dir);
        defer session.deinit();
        try session.loadDefaultScene();
        try session.startGame();
        for (0..frames) |_| {
            session.tick(Session.fixed_dt);
            played.frames += 1;
        }
        played.playing = session.play_state == .playing;
        played.script_errors = session.script_errors.items.len;
        return played;
    }
};

/// A stable description of a tree (sorted, size + SHA-256 per file): two equal
/// descriptions are two byte-identical trees. Caller frees.
pub fn treeDigest(allocator: Allocator, root: []const u8) ![]u8 {
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(1 << 26));
        defer allocator.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s} {d} {x}\n", .{ entry.path, bytes.len, digest }));
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (lines.items) |line| try out.appendSlice(allocator, line);
    return out.toOwnedSlice(allocator);
}

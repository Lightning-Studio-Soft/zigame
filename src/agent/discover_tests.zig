const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const discover = @import("discover.zig");
const program_path = @import("../util/program_path.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;
const expectEqual = testing.expectEqual;

const is_windows = builtin.os.tag == .windows;
const launcher_name = if (is_windows) "claude.cmd" else "claude";

/// A temp directory with its absolute path.
const Sandbox = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Sandbox {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(testing.io, &buffer);
        const path = try testing.allocator.dupe(u8, buffer[0..len]);
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *Sandbox) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// Writes a fake launcher that prints a version, executable on POSIX.
    fn writeLauncher(self: *Sandbox, rel_dir: []const u8, version: []const u8) !void {
        if (rel_dir.len > 0) try self.tmp.dir.createDirPath(testing.io, rel_dir);
        const rel_path = try std.fs.path.join(testing.allocator, &.{ rel_dir, launcher_name });
        defer testing.allocator.free(rel_path);
        const script = if (is_windows)
            try std.fmt.allocPrint(testing.allocator, "@echo off\r\necho {s}\r\n", .{version})
        else
            try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\necho '{s}'\n", .{version});
        defer testing.allocator.free(script);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel_path, .data = script });
        if (!is_windows) try self.tmp.dir.setFilePermissions(testing.io, rel_path, @fromBackingInt(@intCast(0o755)), .{});
    }

    /// `writeLauncher` for a provider other than Claude Code.
    fn writeNamed(self: *Sandbox, rel_dir: []const u8, name: []const u8) !void {
        if (rel_dir.len > 0) try self.tmp.dir.createDirPath(testing.io, rel_dir);
        const rel_path = try std.fs.path.join(testing.allocator, &.{ rel_dir, name });
        defer testing.allocator.free(rel_path);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel_path, .data = "" });
    }

    /// A fake executable at an arbitrary name that prints `line` and exits 0,
    /// regardless of the arguments it is called with — enough to stand in for
    /// `<exe> auth status --json` / `<exe> login status` in `checkSignedIn` tests.
    fn writeOutputScript(self: *Sandbox, rel_dir: []const u8, name: []const u8, line: []const u8) ![]u8 {
        if (rel_dir.len > 0) try self.tmp.dir.createDirPath(testing.io, rel_dir);
        const rel_path = try std.fs.path.join(testing.allocator, &.{ rel_dir, name });
        defer testing.allocator.free(rel_path);
        const script = if (is_windows)
            try std.fmt.allocPrint(testing.allocator, "@echo off\r\necho {s}\r\n", .{line})
        else
            try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\necho '{s}'\n", .{line});
        defer testing.allocator.free(script);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel_path, .data = script });
        if (!is_windows) try self.tmp.dir.setFilePermissions(testing.io, rel_path, @fromBackingInt(@intCast(0o755)), .{});
        return self.join(rel_path);
    }

    /// `writeOutputScript` with the exit code and the stream the real CLI
    /// uses: Claude Code 2.1.332's `auth status --json` exits 1 when signed
    /// out, and `codex login status` may answer on stderr.
    fn writeAnswerScript(self: *Sandbox, name: []const u8, line: []const u8, exit_code: u8, to_stderr: bool) ![]u8 {
        try self.tmp.dir.createDirPath(testing.io, "bin");
        const rel_path = try std.fs.path.join(testing.allocator, &.{ "bin", name });
        defer testing.allocator.free(rel_path);
        const script = if (is_windows)
            try std.fmt.allocPrint(testing.allocator, "@echo off\r\necho {s}{s}\r\nexit /b {d}\r\n", .{ line, if (to_stderr) " 1>&2" else "", exit_code })
        else
            try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\necho '{s}'{s}\nexit {d}\n", .{ line, if (to_stderr) " >&2" else "", exit_code });
        defer testing.allocator.free(script);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel_path, .data = script });
        if (!is_windows) try self.tmp.dir.setFilePermissions(testing.io, rel_path, @fromBackingInt(@intCast(0o755)), .{});
        return self.join(rel_path);
    }

    fn join(self: *Sandbox, rel: []const u8) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ self.path, rel });
    }
};

/// The launcher name each provider is looked up under on this OS.
fn binaryName(provider: api.Provider) []const u8 {
    return switch (provider) {
        .claude => if (is_windows) "claude.exe" else "claude",
        .codex => if (is_windows) "codex.exe" else "codex",
        .gemini => if (is_windows) "gemini.cmd" else "gemini",
        .antigravity => if (is_windows) "agy.exe" else "agy",
    };
}

test "the install hint names the official installer for this OS" {
    const hint = discover.installHint(.claude);
    try expect(std.mem.indexOf(u8, hint, "claude.ai/install") != null);
    if (is_windows) try expect(std.mem.startsWith(u8, hint, "irm ")) else try expect(std.mem.startsWith(u8, hint, "curl "));
}

test "an empty environment finds nothing and keeps the install hint" {
    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{}, .run_version = false }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    try expect(discovery.executable == null);
    try expect(discovery.version == null);
    try expectEqualStrings(discover.installHint(.claude), discovery.install_hint);
    try expect(discovery.provider == .claude);
}

test "a launcher in a fake PATH directory is found and answers --version" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.writeLauncher("bin", "9.9.9 (Claude Code)");
    const bin = try sandbox.join("bin");
    defer testing.allocator.free(bin);
    const missing = try sandbox.join("does-not-exist");
    defer testing.allocator.free(missing);
    const path = try std.mem.join(testing.allocator, if (is_windows) ";" else ":", &.{ missing, bin });
    defer testing.allocator.free(path);

    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .path = path } }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.startsWith(u8, executable, bin));
    try expect(std.mem.endsWith(u8, executable, launcher_name));
    try expectEqualStrings("9.9.9 (Claude Code)", discovery.version orelse return error.TestExpectedVersion);
}

test "a relative PATH entry is never searched: it names the working directory the CLI runs in" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.writeLauncher("bin", "6.6.6 (planted)");
    // The same folder, spelled relative to this process's working directory
    // (where `testing.tmpDir` puts it): found through it, a spawn with the
    // project as `cwd` would resolve the relative result against the project.
    const relative = try std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &sandbox.tmp.sub_path, "bin" });
    defer testing.allocator.free(relative);
    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .path = relative }, .run_version = false }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    try expect(discovery.executable == null);
}

test "Finder: with launchd's PATH, a CLI only Homebrew's folder holds is found once the launch PATH is widened" {
    if (is_windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.writeLauncher("opt/homebrew/bin", "2.1.0 (Claude Code)");
    const brew = try sandbox.join("opt/homebrew/bin");
    defer testing.allocator.free(brew);
    const home = try sandbox.join("home");
    defer testing.allocator.free(home);

    // What Finder hands the app: launchd's PATH and nothing in the home folder.
    var before = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .path = program_path.finder_path, .home = home }, .run_version = false }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &before);
    try expect(before.executable == null);

    // What `main` does first (`program_path.widenForLaunch`), with the sandbox
    // standing in for /opt/homebrew/bin.
    const widened = (try program_path.widenPathWith(testing.allocator, testing.io, program_path.finder_path, &.{brew})) orelse return error.NotWidened;
    defer testing.allocator.free(widened);
    var after = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .path = widened, .home = home } }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &after);
    try expect(std.mem.startsWith(u8, after.executable orelse return error.TestExpectedExecutable, brew));
    try expectEqualStrings("2.1.0 (Claude Code)", after.version orelse return error.TestExpectedVersion);
}

test "PATH directories without the launcher are skipped" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .path = sandbox.path }, .run_version = false }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    try expect(discovery.executable == null);
}

test "the home fallbacks find ~/.local/bin/claude" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const rel = if (is_windows) ".local\\bin" else ".local/bin";
    try sandbox.writeLauncher(rel, "1.0.0");
    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .home = sandbox.path }, .run_version = false }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, ".local") != null);
    try expect(discovery.version == null);
}

test "the newest VS Code extension binary wins, compared numerically" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const platform = switch (builtin.os.tag) {
        .windows => "win32-x64",
        .macos => "darwin-arm64",
        else => "linux-x64",
    };
    const binary = if (is_windows) "claude.exe" else "claude";
    const versions = [_][]const u8{ "2.1.9", "2.1.258", "2.1.30" };
    for (versions) |version| {
        const dir = try std.fmt.allocPrint(testing.allocator, ".vscode/extensions/anthropic.claude-code-{s}-{s}/resources/native-binary", .{ version, platform });
        defer testing.allocator.free(dir);
        try sandbox.tmp.dir.createDirPath(testing.io, dir);
        const file = try std.fs.path.join(testing.allocator, &.{ dir, binary });
        defer testing.allocator.free(file);
        try sandbox.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "" });
    }
    // A foreign platform directory with a higher version must be ignored.
    try sandbox.tmp.dir.createDirPath(testing.io, ".vscode/extensions/anthropic.claude-code-9.0.0-solaris-sparc/resources/native-binary");

    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .home = sandbox.path }, .run_version = false }, .claude);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "anthropic.claude-code-2.1.258-") != null);
}

test "the other providers carry an npm install hint and find nothing in an empty environment" {
    for ([_]api.Provider{ .codex, .gemini }) |provider| {
        var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{}, .run_version = false }, provider);
        defer discover.deinitDiscovery(testing.allocator, &discovery);
        try expect(discovery.executable == null);
        try expect(discovery.provider == provider);
        try expect(std.mem.indexOf(u8, discovery.install_hint, "npm install -g") != null);
    }
}

test "codex is found under the desktop app's opaque build-hash directory, which PATH never lists" {
    // This is the layout observed on the machine this was written on: the CLI
    // exists and works but a PATH-only search reports "not installed".
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const hashed = if (is_windows) "OpenAI\\Codex\\bin\\d7e8094cfb76a267" else "OpenAI/Codex/bin/d7e8094cfb76a267";
    try sandbox.writeNamed(hashed, binaryName(.codex));

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .local_app_data = sandbox.path },
        .run_version = false,
    }, .codex);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "d7e8094cfb76a267") != null);
    try expect(std.mem.endsWith(u8, executable, binaryName(.codex)));
}

test "codex is found where its installer puts it since December 2026, which PATH may not list" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const programs = if (is_windows) "Programs\\OpenAI\\Codex\\bin" else "Programs/OpenAI/Codex/bin";
    try sandbox.writeNamed(programs, binaryName(.codex));

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .local_app_data = sandbox.path },
        .run_version = false,
    }, .codex);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "Programs") != null);
}

test "codex is found in its package's release folder when the junctions to it cannot be followed" {
    // `Programs\OpenAI\Codex\bin` and `~/.codex/packages/standalone/current` are
    // junctions; a process started over SSH is refused them ("an untrusted
    // mount point"), and here they are simply missing.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const release = if (is_windows) ".codex\\packages\\standalone\\releases\\0.178.0-x86_64-pc-windows-msvc\\bin" else ".codex/packages/standalone/releases/0.178.0-x86_64-pc-windows-msvc/bin";
    try sandbox.writeNamed(release, binaryName(.codex));

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .home = sandbox.path },
        .run_version = false,
    }, .codex);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "0.178.0") != null);
    try expect(std.mem.endsWith(u8, executable, binaryName(.codex)));
}

test "codex's December install wins over the desktop app's older folder its update left behind" {
    // An update to the new layout can leave an older Codex under the
    // build-hash folder.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const old = if (is_windows) "local\\OpenAI\\Codex\\bin\\22cfb1d302613eae" else "local/OpenAI/Codex/bin/22cfb1d302613eae";
    const release = if (is_windows) "home\\.codex\\packages\\standalone\\releases\\0.178.0-x86_64-pc-windows-msvc\\bin" else "home/.codex/packages/standalone/releases/0.178.0-x86_64-pc-windows-msvc/bin";
    try sandbox.writeNamed(old, binaryName(.codex));
    try sandbox.writeNamed(release, binaryName(.codex));
    const local = try std.fs.path.join(testing.allocator, &.{ sandbox.path, "local" });
    defer testing.allocator.free(local);
    const home = try std.fs.path.join(testing.allocator, &.{ sandbox.path, "home" });
    defer testing.allocator.free(home);

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .local_app_data = local, .home = home },
        .run_version = false,
    }, .codex);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "0.178.0") != null);
}

test "codex's current release wins over its other release folders" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const current = if (is_windows) ".codex\\packages\\standalone\\current\\bin" else ".codex/packages/standalone/current/bin";
    const other = if (is_windows) ".codex\\packages\\standalone\\releases\\9.9.9\\bin" else ".codex/packages/standalone/releases/9.9.9/bin";
    try sandbox.writeNamed(other, binaryName(.codex));
    try sandbox.writeNamed(current, binaryName(.codex));

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .home = sandbox.path },
        .run_version = false,
    }, .codex);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "current") != null);
}

test "PATH still wins over the build-hash directory for codex" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.writeNamed("onpath", binaryName(.codex));
    const hashed = if (is_windows) "OpenAI\\Codex\\bin\\abc123" else "OpenAI/Codex/bin/abc123";
    try sandbox.writeNamed(hashed, binaryName(.codex));
    const bin = try sandbox.join("onpath");
    defer testing.allocator.free(bin);

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .path = bin, .local_app_data = sandbox.path },
        .run_version = false,
    }, .codex);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.startsWith(u8, executable, bin));
}

test "gemini is found in the npm global directory" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.writeNamed("npm", binaryName(.gemini));

    var discovery = try discover.discoverWith(testing.allocator, .{
        .io = testing.io,
        .env = .{ .app_data = sandbox.path },
        .run_version = false,
    }, .gemini);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    const executable = discovery.executable orelse return error.TestExpectedExecutable;
    try expect(std.mem.indexOf(u8, executable, "npm") != null);
}

test "antigravity is found where its installers put it, which PATH may not list" {
    // Outside: https://antigravity.google/docs/getting-started.md, checked 2026-12-23
    for ([_]struct { folder: []const u8, windows: bool }{
        .{ .folder = ".local/bin", .windows = false },
        .{ .folder = "agy/bin", .windows = true },
    }) |place| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.writeNamed(place.folder, binaryName(.antigravity));
        const env: discover.Env = if (place.windows) .{ .local_app_data = sandbox.path } else .{ .home = sandbox.path };
        var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = env, .run_version = false }, .antigravity);
        defer discover.deinitDiscovery(testing.allocator, &discovery);
        const expected = try sandbox.join(place.folder);
        defer testing.allocator.free(expected);
        const folder = std.fs.path.dirname(discovery.executable orelse return error.TestExpectedExecutable).?;
        const found = try std.fs.path.resolve(testing.allocator, &.{folder});
        defer testing.allocator.free(found);
        const wanted = try std.fs.path.resolve(testing.allocator, &.{expected});
        defer testing.allocator.free(wanted);
        try expectEqualStrings(wanted, found);
    }
    // One on PATH comes first.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.writeNamed("bin", binaryName(.antigravity));
    try sandbox.writeNamed("home/.local/bin", binaryName(.antigravity));
    const bin = try sandbox.join("bin");
    defer testing.allocator.free(bin);
    const home = try sandbox.join("home");
    defer testing.allocator.free(home);
    var discovery = try discover.discoverWith(testing.allocator, .{ .io = testing.io, .env = .{ .path = bin, .home = home }, .run_version = false }, .antigravity);
    defer discover.deinitDiscovery(testing.allocator, &discovery);
    try expect(std.mem.startsWith(u8, discovery.executable orelse return error.TestExpectedExecutable, bin));
}

test "another program called agy is passed over, and named when Antigravity CLI is not there" {
    const line_end = if (is_windows) "\r\necho " else "\n";
    const name = if (is_windows) "agy.cmd" else "agy";
    // An IDE's launcher; programs of other people's; one that says nothing.
    for ([_][]const u8{ "1.104.0" ++ line_end ++ "0123456789abcdef" ++ line_end ++ "x64", "something else 2.0.1", "usage: agy FILE", "2.1", if (is_windows) "." else "" }) |other| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const theirs = try sandbox.writeOutputScript("bin", name, other);
        defer testing.allocator.free(theirs);
        const bin = try sandbox.join("bin");
        defer testing.allocator.free(bin);
        const home = try sandbox.join("home");
        defer testing.allocator.free(home);
        const options: discover.Options = .{ .io = testing.io, .env = .{ .path = bin, .home = home } };
        {
            var discovery = try discover.discoverWith(testing.allocator, options, .antigravity);
            defer discover.deinitDiscovery(testing.allocator, &discovery);
            errdefer std.debug.print("taken for the CLI: {s}\n", .{other});
            try expect(discovery.executable == null);
            try expectEqualStrings(theirs, discovery.other_program orelse return error.TestExpectedOther);
            var buffer: [2048]u8 = undefined;
            try expect(std.mem.endsWith(u8, discover.otherProgramText(discovery, &buffer), theirs));
            try expect(discover.otherProgramText(discovery, &.{}).len > 0);
        }
        // The CLI itself behind it is found, and nothing else is said.
        for ([_][]const u8{ "1.6.3", "1.7.0-beta.1", "antigravity 1.7.0" }) |version| {
            const ours = try sandbox.writeOutputScript("home/.local/bin", name, version);
            defer testing.allocator.free(ours);
            var discovery = try discover.discoverWith(testing.allocator, options, .antigravity);
            defer discover.deinitDiscovery(testing.allocator, &discovery);
            const found = try std.fs.path.resolve(testing.allocator, &.{discovery.executable orelse return error.TestExpectedExecutable});
            defer testing.allocator.free(found);
            const wanted = try std.fs.path.resolve(testing.allocator, &.{ours});
            defer testing.allocator.free(wanted);
            try expectEqualStrings(wanted, found);
            try expectEqualStrings(version, discovery.version orelse return error.TestExpectedVersion);
            try expect(discovery.other_program == null);
        }
    }
}

test "discoverAll returns one entry per provider, in declaration order" {
    var discoveries = try discover.discoverAll(testing.allocator);
    defer for (&discoveries) |*discovery| discover.deinitDiscovery(testing.allocator, discovery);

    try expect(discoveries.len == std.enums.values(api.Provider).len);
    inline for (comptime std.enums.values(api.Provider), 0..) |provider, index| {
        try expect(discoveries[index].provider == provider);
        try expect(discoveries[index].install_hint.len > 0);
    }
}

/// A discovery set where exactly `installed` have an executable.
fn fakeSet(installed: []const api.Provider) [std.enums.values(api.Provider).len]api.Discovery {
    var set: [std.enums.values(api.Provider).len]api.Discovery = undefined;
    inline for (comptime std.enums.values(api.Provider), 0..) |provider, index| {
        var present = false;
        for (installed) |one| {
            if (one == provider) present = true;
        }
        set[index] = .{
            .provider = provider,
            .executable = if (present) "fake" else null,
            .version = null,
            .install_hint = discover.installHint(provider),
        };
    }
    return set;
}

test "pickInstalled honours the request, falls back to Claude, then to anything installed" {
    // The requested provider wins when it is installed.
    try expect(discover.pickInstalled(&fakeSet(&.{ .claude, .codex }), .codex).? == .codex);
    // So does Gemini, asked for by name.
    try expect(discover.pickInstalled(&fakeSet(&.{ .claude, .codex, .gemini }), .gemini).? == .gemini);
    // A request for a missing CLI falls back to Claude.
    try expect(discover.pickInstalled(&fakeSet(&.{ .claude, .codex }), .gemini).? == .claude);
    // Without Claude, whichever is installed.
    try expect(discover.pickInstalled(&fakeSet(&.{.codex}), .gemini).? == .codex);
    // No preference at all still prefers Claude.
    try expect(discover.pickInstalled(&fakeSet(&.{ .gemini, .claude }), null).? == .claude);
    // Nothing installed is nothing picked.
    try expect(discover.pickInstalled(&fakeSet(&.{}), .claude) == null);
}

test "an untested CLI is never picked ahead of a tested one" {
    // Google's two are offered, untested: with no
    // choice made one is the pick only where nothing else is installed.
    for ([_]api.Provider{ .gemini, .antigravity }) |untested| {
        try expect(discover.pickInstalled(&fakeSet(&.{ untested, .codex }), null).? == .codex);
        try expect(discover.pickInstalled(&fakeSet(&.{ untested, .codex }), .claude).? == .codex);
        try expect(discover.pickInstalled(&fakeSet(&.{ untested, .claude }), null).? == .claude);
        try expect(discover.pickInstalled(&fakeSet(&.{untested}), null).? == untested);
        try expect(discover.pickInstalled(&fakeSet(&.{ .claude, .codex, untested }), untested).? == untested);
    }
}

// ─── Install / sign-in commands ───────────────

test "installCommand spawns the shell for Claude and npm directly for Codex/Gemini" {
    var buffer: [discover.max_install_argv][]const u8 = undefined;
    const claude = discover.installCommand(.claude, false, &buffer);
    try expectEqualStrings(discover.installHint(.claude), claude.display);
    if (is_windows) {
        try expectEqualStrings("powershell.exe", claude.argv[0]);
    } else {
        try expectEqualStrings("bash", claude.argv[0]);
    }

    const codex = discover.installCommand(.codex, false, &buffer);
    try expectEqualStrings(discover.installHint(.codex), codex.display);
    const codex_joined = try std.mem.join(testing.allocator, " ", codex.argv);
    defer testing.allocator.free(codex_joined);
    try expect(std.mem.indexOf(u8, codex_joined, "npm") != null);
    try expect(std.mem.indexOf(u8, codex_joined, "@openai/codex") != null);
    if (is_windows) try expectEqualStrings("cmd.exe", codex.argv[0]);

    const gemini = discover.installCommand(.gemini, false, &buffer);
    try expect(std.mem.indexOf(u8, gemini.display, "@google/gemini-cli") != null);

    // Antigravity CLI brings an installer of its own, as Claude Code does.
    const antigravity = discover.installCommand(.antigravity, false, &buffer);
    try expectEqualStrings(discover.installHint(.antigravity), antigravity.display);
    try expect(std.mem.indexOf(u8, antigravity.display, "https://antigravity.google/cli/install.") != null);
    try expectEqualStrings(if (is_windows) "powershell.exe" else "bash", antigravity.argv[0]);
    try expect(std.mem.indexOf(u8, antigravity.argv[antigravity.argv.len - 1], "https://antigravity.google/cli/install.") != null);
}

test "installsWithNpm says of each CLI whether its command starts with npm" {
    inline for (comptime std.enums.values(api.Provider)) |provider| {
        try expectEqual(std.mem.startsWith(u8, discover.installHint(provider), "npm "), discover.installsWithNpm(provider));
    }
}

test "installCommand(fake=true) is the same harmless echo for every provider" {
    var buffer: [discover.max_install_argv][]const u8 = undefined;
    inline for (comptime std.enums.values(api.Provider)) |provider| {
        const command = discover.installCommand(provider, true, &buffer);
        try expectEqualStrings("echo installed", command.display);
        try expect(std.mem.indexOf(u8, command.argv[command.argv.len - 1], "echo installed") != null);
    }
}

test "signInCommand: every CLI but Gemini's signs in headlessly" {
    const claude = discover.signInCommand(.claude);
    try expect(claude.args != null);
    try expectEqualStrings("auth", claude.args.?[0]);
    try expectEqualStrings("login", claude.args.?[1]);
    try expectEqualStrings("claude auth login", claude.display);

    const codex = discover.signInCommand(.codex);
    try expect(codex.args != null);
    try expectEqualStrings("login", codex.args.?[0]);

    const gemini = discover.signInCommand(.gemini);
    try expect(gemini.args == null);
    try expect(gemini.explanation.len > 0);

    const antigravity = discover.signInCommand(.antigravity);
    try expectEqual(@as(usize, 1), antigravity.args.?.len);
    try expectEqualStrings("login", antigravity.args.?[0]);
    try expectEqualStrings("agy login", antigravity.display);
}

test "hasNpm finds npm.cmd/npm on PATH and is false in an empty environment" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try expect(!try discover.hasNpm(testing.allocator, testing.io, .{}));

    const npm_name = if (is_windows) "npm.cmd" else "npm";
    try sandbox.writeNamed("bin", npm_name);
    const bin = try sandbox.join("bin");
    defer testing.allocator.free(bin);
    try expect(try discover.hasNpm(testing.allocator, testing.io, .{ .path = bin }));
}

test "checkSignedIn reads Claude's JSON status and Codex's text status" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const claude_in = try sandbox.writeOutputScript("bin", if (is_windows) "fake_claude.cmd" else "fake_claude", "{\"loggedIn\":true,\"email\":\"a@b.test\"}");
    defer testing.allocator.free(claude_in);
    try expect(discover.checkSignedIn(testing.allocator, testing.io, claude_in, .claude) == .signed_in);

    const claude_out = try sandbox.writeOutputScript("bin", if (is_windows) "fake_claude_out.cmd" else "fake_claude_out", "{\"loggedIn\":false}");
    defer testing.allocator.free(claude_out);
    try expect(discover.checkSignedIn(testing.allocator, testing.io, claude_out, .claude) == .signed_out);

    const codex_in = try sandbox.writeOutputScript("bin", if (is_windows) "fake_codex.cmd" else "fake_codex", "Logged in using ChatGPT");
    defer testing.allocator.free(codex_in);
    try expect(discover.checkSignedIn(testing.allocator, testing.io, codex_in, .codex) == .signed_in);

    const codex_out = try sandbox.writeOutputScript("bin", if (is_windows) "fake_codex_out.cmd" else "fake_codex_out", "Not logged in");
    defer testing.allocator.free(codex_out);
    try expect(discover.checkSignedIn(testing.allocator, testing.io, codex_out, .codex) == .signed_out);

    // Gemini has no probe; an executable that does not exist is `.unknown` either way.
    try expect(discover.checkSignedIn(testing.allocator, testing.io, "definitely-not-a-real-exe", .gemini) == .unknown);
    try expect(discover.checkSignedIn(testing.allocator, testing.io, "definitely-not-a-real-exe", .claude) == .unknown);
}

test "checkSignedIn hears a signed-out CLI as the real ones say it: Claude exits 1, Codex may answer on stderr" {
    // Claude Code 2.1.332, captured 2026-12-06 in a scratch HOME: signed out,
    // `auth status --json` prints this and EXITS 1. The probe read any
    // non-zero exit as "cannot say", so no real signed-out Claude was ever
    // reported signed out, and the setup card never showed Sign in for it.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const claude_out = try sandbox.writeAnswerScript(if (is_windows) "claude_2_1_332_out.cmd" else "claude_2_1_332_out",
        \\{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty","loginExpiresAt":null}
    , 1, false);
    defer testing.allocator.free(claude_out);
    try expectEqual(discover.SignInStatus.signed_out, discover.checkSignedIn(testing.allocator, testing.io, claude_out, .claude));

    // An API key in the environment: exit 0, signed in.
    const claude_key = try sandbox.writeAnswerScript(if (is_windows) "claude_key.cmd" else "claude_key",
        \\{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty","apiKeySource":"ANTHROPIC_API_KEY"}
    , 0, false);
    defer testing.allocator.free(claude_key);
    try expectEqual(discover.SignInStatus.signed_in, discover.checkSignedIn(testing.allocator, testing.io, claude_key, .claude));

    // Bedrock, Vertex and the like sign in outside Anthropic's own login, so
    // `loggedIn` cannot speak for them: never a false "not signed in".
    const claude_cloud = try sandbox.writeAnswerScript(if (is_windows) "claude_cloud.cmd" else "claude_cloud",
        \\{"loggedIn":false,"authMethod":"none","apiProvider":"bedrock"}
    , 1, false);
    defer testing.allocator.free(claude_cloud);
    try expectEqual(discover.SignInStatus.unknown, discover.checkSignedIn(testing.allocator, testing.io, claude_cloud, .claude));

    // A failure that is not a status (no JSON) still cannot say.
    const claude_broken = try sandbox.writeAnswerScript(if (is_windows) "claude_broken.cmd" else "claude_broken", "error: unknown command auth", 1, false);
    defer testing.allocator.free(claude_broken);
    try expectEqual(discover.SignInStatus.unknown, discover.checkSignedIn(testing.allocator, testing.io, claude_broken, .claude));

    // `codex login status` signed out, on stderr with exit 1.
    const codex_out = try sandbox.writeAnswerScript(if (is_windows) "codex_err_out.cmd" else "codex_err_out", "Not logged in", 1, true);
    defer testing.allocator.free(codex_out);
    try expectEqual(discover.SignInStatus.signed_out, discover.checkSignedIn(testing.allocator, testing.io, codex_out, .codex));
    const codex_in = try sandbox.writeAnswerScript(if (is_windows) "codex_err_in.cmd" else "codex_err_in", "Logged in using ChatGPT", 0, true);
    defer testing.allocator.free(codex_in);
    try expectEqual(discover.SignInStatus.signed_in, discover.checkSignedIn(testing.allocator, testing.io, codex_in, .codex));
}

test "checkSignedIn hears what Antigravity CLI's own status command says" {
    // `agy login --status` of 1.6.3, recorded on 2026-12-23: everything on stderr.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    for ([_]struct { said: []const u8, exit_code: u8, status: discover.SignInStatus }{
        .{ .said = "Error: not signed in; run antigravity login to sign in", .exit_code = 1, .status = .signed_out },
        .{ .said = "Signed in via Gemini API key.", .exit_code = 0, .status = .signed_in },
        // A person who told it to use a key, with none in the environment.
        .{ .said = "Error: modelProvider is set to gemini in settings.json, but the GEMINI_API_KEY environment variable is not set.", .exit_code = 1, .status = .signed_out },
        // A version that does not know the question cannot say.
        .{ .said = "Error: unknown flag: --status", .exit_code = 1, .status = .unknown },
    }, 0..) |case, index| {
        var name: [32]u8 = undefined;
        const script = try std.fmt.bufPrint(&name, "agy_{d}{s}", .{ index, if (is_windows) ".cmd" else "" });
        const executable = try sandbox.writeAnswerScript(script, case.said, case.exit_code, true);
        defer testing.allocator.free(executable);
        expectEqual(case.status, discover.checkSignedIn(testing.allocator, testing.io, executable, .antigravity)) catch |err| {
            std.debug.print("\"{s}\" with exit {d}\n", .{ case.said, case.exit_code });
            return err;
        };
    }
    try expectEqual(discover.SignInStatus.unknown, discover.checkSignedIn(testing.allocator, testing.io, "definitely-not-a-real-exe", .antigravity));
}

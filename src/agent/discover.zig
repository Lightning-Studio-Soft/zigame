//! Finds a provider's CLI for the first-run sheet:
//! `discover` walks the well-known install locations, asks the binary for
//! `--version`, and returns an `api.Discovery` with the install command to offer
//! when nothing is found. `discoverWith` takes the environment and the `Io`
//! explicitly so tests can point it at a fake PATH directory.
//!
//! Search order for Claude Code (first hit wins):
//! 1. `claude` on PATH (what `where`/`which` would find; `.exe`/`.cmd`/`.bat` on Windows)
//! 2. `~/.local/bin/claude` (the native installer's default)
//! 3. `%LOCALAPPDATA%\Programs\claude\claude.exe` (Windows native installer)
//! 4. `%APPDATA%\npm\claude.cmd` (npm global on Windows)
//! 5. `~/.claude/local/claude` (the CLI's own local install)
//! 6. the newest `~/.vscode/extensions/anthropic.claude-code-<ver>-<os>-<arch>/
//!    resources/native-binary/claude[.exe]` (the VS Code extension's bundled binary)
const std = @import("std");
const program_path = @import("../util/program_path.zig");
const child_run = @import("../util/child_run.zig");
const builtin = @import("builtin");
const api = @import("api.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.agent);

const is_windows = builtin.os.tag == .windows;

/// The environment `discoverWith` reads. `null` fields are treated as unset.
pub const Env = struct {
    /// `PATH`, in the platform's separator convention.
    path: ?[]const u8 = null,
    /// `HOME` (POSIX) or `USERPROFILE` (Windows).
    home: ?[]const u8 = null,
    /// `LOCALAPPDATA` (Windows).
    local_app_data: ?[]const u8 = null,
    /// `APPDATA` (Windows).
    app_data: ?[]const u8 = null,
};

pub const Options = struct {
    io: std.Io,
    env: Env,
    /// Run `<exe> --version` on the hit to fill `Discovery.version`.
    run_version: bool = true,
};

pub const Error = error{OutOfMemory};

/// The install command the first-run sheet offers for `provider` on this OS.
pub fn installHint(provider: api.Provider) []const u8 {
    return switch (provider) {
        .claude => if (is_windows) "irm https://claude.ai/install.ps1 | iex" else "curl -fsSL https://claude.ai/install.sh | bash",
        .codex => "npm install -g @openai/codex",
        .gemini => "npm install -g @google/gemini-cli",
        // Outside: https://antigravity.google/docs/getting-started.md, checked 2026-12-23
        .antigravity => if (is_windows) "irm https://antigravity.google/cli/install.ps1 | iex" else "curl -fsSL https://antigravity.google/cli/install.sh | bash",
    };
}

/// Whether `provider` installs with npm, which has to be there first
/// (`hasNpm`). The others bring their own installer.
pub fn installsWithNpm(provider: api.Provider) bool {
    return switch (provider) {
        .claude, .antigravity => false,
        .codex, .gemini => true,
    };
}

// ─── Install / sign-in commands the first-run card runs in a console card ──
//
// `installCommand`/`signInCommand` return an argv the console card
// (`editor/console_card.zig`) can spawn directly — no shell string parsing on
// our side. Claude's and Antigravity's official installers are shell pipelines
// (`installHint`), so they run through the platform shell; Codex and Gemini
// install with `npm`, spawned directly (through `cmd.exe /c` on Windows, since
// a `.cmd` shim is not a PE image `CreateProcess` can launch on its own).
//
// Sign-in verified live 2026-09-03 against the real CLIs on this machine:
// `claude auth login` (from `claude auth --help`)
// prints the OAuth URL, best-effort opens the browser, and completes on its
// own via a local callback — no TTY needed, so it runs in a console card like
// `installCommand`'s output. When no browser opens it waits for "Paste code
// here if prompted >" (the manual code flow, found 2026-09-27), so a sign-in
// card's stdin is a pipe and the card offers a code field. `codex
// login status` (verified) and `claude auth status --json` (verified) are the
// cheap post-sign-in probes `checkSignedIn` runs. `codex login`'s own
// interactive behaviour was NOT exercised live (Codex was already signed in
// on this machine) — its shape is taken from `codex login --help` only.
// Gemini CLI has no sign-in command and no status command (0.73.0 read):
// bare `gemini` in a terminal asks how to
// sign in, so `signInCommand` returns `args = null` for it and the first-run
// card says how in words instead of spawning anything.
// `agy login` (1.6.3, started 2026-12-23 where no browser can open) prints the
// address and waits for "Paste the authorization code (or full callback URL)
// and press Enter:", which the card's code field answers; the way through a
// browser was not run. `agy login --status` was, signed out and with a key.

/// One command the console card can run: `argv` to spawn, `display` as the
/// same command on one line (the card's header, "Copy command", and what a
/// human reads before confirming).
pub const Command = struct {
    argv: []const []const u8,
    display: []const u8,
};

/// Set (to any non-empty value) to swap `installCommand`'s real argv for a
/// harmless `echo`, so the first-run card's Install flow can be driven end to
/// end without touching a package manager or the network.
pub const fake_install_env_var = "ZIGAME_FAKE_INSTALL";

/// Whether `fake_install_env_var` is set in the real process environment.
pub fn fakeInstallRequested(allocator: Allocator) bool {
    var map = std.process.Environ.createMap(processEnviron(), allocator) catch return false;
    defer map.deinit();
    const value = map.get(fake_install_env_var) orelse return false;
    return value.len > 0;
}

/// Longest argv `installCommand` ever returns (the Windows PowerShell form).
pub const max_install_argv = 5;

/// `installHint`, split into an argv the console card can spawn, written into
/// `buffer`. `buffer` must outlive the returned `Command.argv` (a shell
/// installer's argv embeds a runtime string — `installHint`'s result — which
/// cannot live in a `&.{...}` literal past this call: only the branches whose
/// argv is entirely comptime-known literals, Codex's and Gemini's, could
/// return `&.{...}` directly; `buffer` keeps the API the same shape for every
/// branch). With `fake` every provider returns the same harmless `echo` instead.
pub fn installCommand(provider: api.Provider, fake: bool, buffer: *[max_install_argv][]const u8) Command {
    if (fake) return fakeCommand(buffer);
    const hint = installHint(provider);
    return switch (provider) {
        .claude, .antigravity => if (is_windows) blk: {
            buffer[0] = "powershell.exe";
            buffer[1] = "-NoProfile";
            buffer[2] = "-NonInteractive";
            buffer[3] = "-Command";
            buffer[4] = hint;
            break :blk .{ .argv = buffer[0..5], .display = hint };
        } else blk: {
            buffer[0] = "bash";
            buffer[1] = "-lc";
            buffer[2] = hint;
            break :blk .{ .argv = buffer[0..3], .display = hint };
        },
        .codex => .{
            .argv = if (is_windows) &.{ "cmd.exe", "/c", "npm", "install", "-g", "@openai/codex" } else &.{ "npm", "install", "-g", "@openai/codex" },
            .display = hint,
        },
        .gemini => .{
            .argv = if (is_windows) &.{ "cmd.exe", "/c", "npm", "install", "-g", "@google/gemini-cli" } else &.{ "npm", "install", "-g", "@google/gemini-cli" },
            .display = hint,
        },
    };
}

fn fakeCommand(buffer: *[max_install_argv][]const u8) Command {
    if (is_windows) {
        buffer[0] = "cmd.exe";
        buffer[1] = "/c";
        buffer[2] = "echo installed";
        return .{ .argv = buffer[0..3], .display = "echo installed" };
    }
    buffer[0] = "sh";
    buffer[1] = "-c";
    buffer[2] = "echo installed";
    return .{ .argv = buffer[0..3], .display = "echo installed" };
}

/// The provider's sign-in command.
pub const SignIn = struct {
    /// Arguments after the executable (`{"auth","login"}` for Claude); `null`
    /// when there is no command this editor can run headlessly for the
    /// provider — the first-run card shows `display` as something to run in a
    /// terminal instead of spawning it.
    args: ?[]const []const u8,
    /// The full command as one line, using the bare provider name
    /// (`claude auth login`) rather than the resolved executable path.
    display: []const u8,
    /// Shown above the command: what happens when it runs.
    explanation: []const u8,
};

/// The provider's sign-in command (see the section comment above for what was
/// verified live and what was read from `--help` only).
pub fn signInCommand(provider: api.Provider) SignIn {
    return switch (provider) {
        .claude => .{
            .args = &.{ "auth", "login" },
            .display = "claude auth login",
            .explanation = "Opens a browser to sign in to your Anthropic account. This card updates once it's done.",
        },
        .codex => .{
            .args = &.{"login"},
            .display = "codex login",
            .explanation = "Opens a browser to sign in with your ChatGPT or API account. This card updates once it's done.",
        },
        .gemini => .{
            .args = null,
            .display = "gemini",
            // Outside: https://geminicli.com/docs/get-started/authentication, checked 2026-12-22
            .explanation = "Gemini CLI signs in outside the editor: run `gemini` once in a terminal, or put GEMINI_API_KEY=<your key> in the file .gemini/.env in your home folder. Then click Check again here.",
        },
        .antigravity => .{
            .args = &.{"login"},
            .display = "agy login",
            .explanation = "Opens a browser to sign in with your Google account. This card updates once it's done.",
        },
    };
}

/// A provider's sign-in state, from the cheap status probe `checkSignedIn`
/// runs. `.unknown` covers both "the probe failed" and "there is no probe" —
/// callers already have the reactive fallback (a turn's `result`/`stderr_line`
/// through `agent_session.isAuthError`), so this is a hint, not a gate.
pub const SignInStatus = enum { signed_in, signed_out, unknown };

/// Runs `executable`'s cheap whoami/status command (verified for Claude, Codex
/// and Antigravity; Gemini has none) and interprets the answer. Best-effort:
/// any failure (the process does not run, times out, or answers something this
/// does not understand) is `.unknown`, never an error — this is a UI hint.
pub fn checkSignedIn(allocator: Allocator, io: std.Io, executable: []const u8, provider: api.Provider) SignInStatus {
    return switch (provider) {
        .claude => checkClaudeSignedIn(allocator, io, executable),
        .codex => checkCodexSignedIn(allocator, io, executable),
        .gemini => .unknown,
        .antigravity => checkAntigravitySignedIn(allocator, io, executable),
    };
}

/// `claude auth status --json` (verified live 2026-09-03 signed in, 2.1.259;
/// 2026-12-06 signed out and with an API key, 2.1.332). Signed in it exits 0
/// with `{"loggedIn":true,"authMethod":"claude.ai"|"api_key",…}`; signed out
/// it prints `{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty",…}`
/// and **exits 1** — so the JSON is read whatever the exit code (a non-zero
/// exit used to read as "cannot say", and no real signed-out Claude was ever
/// reported signed out). `loggedIn` speaks only for Anthropic's own sign-in:
/// under Bedrock, Vertex and the like (`apiProvider` other than
/// `firstParty`) the cloud's own credentials sign it in, so it cannot say.
fn checkClaudeSignedIn(allocator: Allocator, io: std.Io, executable: []const u8) SignInStatus {
    // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
    // working directory first unless told not to (util/program_path.zig).
    var child_environ = program_path.childEnviron(allocator) catch null;
    defer if (child_environ) |*map| map.deinit();
    const result = child_run.run(allocator, io, .{
        .argv = &.{ executable, "auth", "status", "--json" },
        .cwd = statusCwd(executable),
        .environ_map = if (child_environ) |*map| map else null,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return claudeStatus(allocator, result.stdout);
}

/// What `claude auth status --json`'s output says (`checkClaudeSignedIn`).
fn claudeStatus(allocator: Allocator, stdout: []const u8) SignInStatus {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), stdout, .{}) catch return .unknown;
    if (root != .object) return .unknown;
    const logged_in = root.object.get("loggedIn") orelse return .unknown;
    if (logged_in != .bool) return .unknown;
    if (logged_in.bool) return .signed_in;
    if (root.object.get("apiProvider")) |provider| {
        if (provider != .string or !std.mem.eql(u8, provider.string, "firstParty")) return .unknown;
    }
    return .signed_out;
}

/// Where a status command runs: the CLI's own folder, never the editor's
/// working directory, which may be a project folder nobody has trusted (the
/// CLI reads a folder's own settings). A bare name keeps the editor's.
fn statusCwd(executable: []const u8) std.process.Child.Cwd {
    const folder = std.fs.path.dirname(executable) orelse return .inherit;
    return if (std.fs.path.isAbsolute(folder)) .{ .path = folder } else .inherit;
}

/// `codex login status` (verified live 2026-09-03, signed-in case only: exits
/// 0 and prints "Logged in using ChatGPT"). The signed-out wording is not
/// verified; a plain-text scan is used rather than trusting
/// the exit code alone, and of both streams, since which one a version prints
/// its status on was not captured either.
fn checkCodexSignedIn(allocator: Allocator, io: std.Io, executable: []const u8) SignInStatus {
    // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
    // working directory first unless told not to (util/program_path.zig).
    var child_environ = program_path.childEnviron(allocator) catch null;
    defer if (child_environ) |*map| map.deinit();
    const result = child_run.run(allocator, io, .{
        .argv = &.{ executable, "login", "status" },
        .cwd = statusCwd(executable),
        .environ_map = if (child_environ) |*map| map else null,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const out = codexStatus(result.stdout, result.term.success());
    return if (out != .unknown) out else codexStatus(result.stderr, result.term.success());
}

/// What one stream of `codex login status` says (`checkCodexSignedIn`).
fn codexStatus(text: []const u8, exited_ok: bool) SignInStatus {
    var lower_buffer: [256]u8 = undefined;
    const sample = text[0..@min(text.len, lower_buffer.len)];
    const lower = std.ascii.lowerString(lower_buffer[0..sample.len], sample);
    if (std.mem.indexOf(u8, lower, "not logged in") != null or std.mem.indexOf(u8, lower, "logged out") != null) return .signed_out;
    if (exited_ok and std.mem.indexOf(u8, lower, "logged in") != null) return .signed_in;
    return .unknown;
}

/// `agy login --status` (1.6.3, asked on 2026-12-23 signed out and with a key;
/// the exit codes are the documented ones): exit 0 is signed in, whichever way.
/// Exit 1 is also an argument it does not know, so signed out needs its words.
/// Outside: https://antigravity.google/docs/install.md, checked 2026-12-23
fn checkAntigravitySignedIn(allocator: Allocator, io: std.Io, executable: []const u8) SignInStatus {
    var child_environ = program_path.childEnviron(allocator) catch null;
    defer if (child_environ) |*map| map.deinit();
    const result = child_run.run(allocator, io, .{
        .argv = &.{ executable, "login", "--status" },
        .cwd = statusCwd(executable),
        .environ_map = if (child_environ) |*map| map else null,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term.success()) return .signed_in;
    for ([_][]const u8{ result.stderr, result.stdout }) |said| {
        if (std.mem.indexOf(u8, said, "not signed in") != null) return .signed_out;
        // Its settings ask for a key that is not there.
        if (std.mem.indexOf(u8, said, "GEMINI_API_KEY") != null) return .signed_out;
    }
    return .unknown;
}

/// Where to get Node.js (and npm) when a provider needs it and it is missing.
pub const node_download_url = "https://nodejs.org/";

/// Whether `npm` (Codex and Gemini install with it) is reachable on `env`'s `PATH`.
pub fn hasNpm(allocator: Allocator, io: std.Io, env: Env) Error!bool {
    const path_list = env.path orelse return false;
    const names: []const []const u8 = if (is_windows) &.{ "npm.cmd", "npm.exe" } else &.{"npm"};
    var entries = std.mem.splitScalar(u8, path_list, if (is_windows) ';' else ':');
    while (entries.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t\"");
        if (entry.len == 0 or !std.fs.path.isAbsolute(entry)) continue;
        if (try firstExisting(allocator, io, entry, names)) |hit| {
            allocator.free(hit);
            return true;
        }
    }
    return false;
}

/// `hasNpm` over the real process environment, on the `Io` the caller owns.
/// A PATH scan is a stat per directory per candidate name, which is slow enough
/// on a network drive to be worth keeping off a frame — the editor runs this on
/// a worker (`editor/console_card.zig`'s `Probe`), and a worker must not use the
/// process-wide single-caller-thread `Io`.
pub fn hasNpmOn(allocator: Allocator, io: std.Io) Error!bool {
    var map = std.process.Environ.createMap(processEnviron(), allocator) catch return error.OutOfMemory;
    defer map.deinit();
    return hasNpm(allocator, io, .{ .path = map.get("PATH") });
}

/// `hasNpmOn` with the core layer's blocking `Io` — the owner thread only.
pub fn hasNpmNow(allocator: Allocator) Error!bool {
    return hasNpmOn(allocator, blocking_io.io());
}

/// Looks for `provider`'s CLI using the process environment and the core
/// layer's blocking `Io`. On POSIX without libc the environment is not
/// reachable from library code (Zig master keeps it in `std.process.Init`); use
/// `discoverWith` from the binary in that case.
pub fn discover(allocator: Allocator, provider: api.Provider) Error!api.Discovery {
    const io = blocking_io.io();
    var map = std.process.Environ.createMap(processEnviron(), allocator) catch return error.OutOfMemory;
    defer map.deinit();
    return discoverWith(allocator, .{
        .io = io,
        .env = .{
            .path = map.get("PATH"),
            .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
            .local_app_data = map.get("LOCALAPPDATA"),
            .app_data = map.get("APPDATA"),
        },
    }, provider);
}

/// `discover` with an explicit environment and `Io`. The returned strings are
/// owned by the caller; release them with `deinitDiscovery`.
pub fn discoverWith(allocator: Allocator, options: Options, provider: api.Provider) Error!api.Discovery {
    var discovery: api.Discovery = .{
        .provider = provider,
        .executable = null,
        .version = null,
        .install_hint = installHint(provider),
    };
    if (provider == .antigravity and options.run_version) {
        errdefer deinitDiscovery(allocator, &discovery);
        try discoverAntigravity(allocator, options, &discovery);
        return discovery;
    }
    const executable = (try findExecutable(allocator, options, provider)) orelse return discovery;
    discovery.executable = executable;
    if (options.run_version) {
        discovery.version = try readVersion(allocator, options.io, executable);
    }
    return discovery;
}

/// Every provider's discovery, in the order the first-run card lists them
/// (Claude first). Release each with `deinitDiscovery`.
pub fn discoverAll(allocator: Allocator) Error![std.enums.values(api.Provider).len]api.Discovery {
    const providers = comptime std.enums.values(api.Provider);
    var results: [providers.len]api.Discovery = undefined;
    var filled: usize = 0;
    errdefer for (results[0..filled]) |*result| deinitDiscovery(allocator, result);
    inline for (providers, 0..) |provider, index| {
        results[index] = try discover(allocator, provider);
        filled = index + 1;
    }
    return results;
}

/// `discoverAll` over an explicit environment and `Io` (`discoverWith` for
/// each provider) — what a test points at a scratch PATH so a "fresh"
/// install is found there and never on the machine running the test.
pub fn discoverAllWith(allocator: Allocator, options: Options) Error![std.enums.values(api.Provider).len]api.Discovery {
    const providers = comptime std.enums.values(api.Provider);
    var results: [providers.len]api.Discovery = undefined;
    var filled: usize = 0;
    errdefer for (results[0..filled]) |*result| deinitDiscovery(allocator, result);
    inline for (providers, 0..) |provider, index| {
        results[index] = try discoverWith(allocator, options, provider);
        filled = index + 1;
    }
    return results;
}

/// The first installed provider the editor offers, preferring `preferred`
/// when it is installed and offered. `null` when none is. The caller still
/// owns every discovery.
pub fn pickInstalled(discoveries: []const api.Discovery, preferred: ?api.Provider) ?api.Provider {
    // A CLI the editor does not offer is never picked, installed or not,
    // asked for or not.
    if (preferred) |wanted| {
        for (discoveries) |discovery| {
            if (discovery.provider == wanted and discovery.executable != null and api.isOffered(wanted)) return wanted;
        }
    }
    // Claude first, and Google's two last (`api.offered_providers`).
    for (api.offered_providers) |offered| {
        for (discoveries) |discovery| {
            if (discovery.provider == offered and discovery.executable != null) return offered;
        }
    }
    return null;
}

/// Frees the strings of a `Discovery` returned by `discover` / `discoverWith`.
pub fn deinitDiscovery(allocator: Allocator, discovery: *api.Discovery) void {
    if (discovery.executable) |executable| allocator.free(executable);
    if (discovery.version) |version| allocator.free(version);
    if (discovery.other_program) |other| allocator.free(other);
    discovery.executable = null;
    discovery.version = null;
    discovery.other_program = null;
}

/// What a person reads when a program called `agy` was found that is not
/// Antigravity CLI; "" when there is none. Without its path when `buffer` is
/// too small for that.
pub fn otherProgramText(discovery: api.Discovery, buffer: []u8) []const u8 {
    const other = discovery.other_program orelse return "";
    return std.fmt.bufPrint(buffer, "Another program is called agy here, and the editor leaves it alone: {s}", .{other}) catch
        "The agy on this computer is another program, and the editor leaves it alone.";
}

/// The names a provider's launcher can have, in preference order.
fn candidateNames(provider: api.Provider) []const []const u8 {
    return switch (provider) {
        .claude => if (is_windows) &.{ "claude.exe", "claude.cmd", "claude.bat", "claude" } else &.{"claude"},
        .codex => if (is_windows) &.{ "codex.exe", "codex.cmd", "codex" } else &.{"codex"},
        .gemini => if (is_windows) &.{ "gemini.exe", "gemini.cmd", "gemini" } else &.{"gemini"},
        .antigravity => if (is_windows) &.{ "agy.exe", "agy.cmd", "agy" } else &.{"agy"},
    };
}

fn findExecutable(allocator: Allocator, options: Options, provider: api.Provider) Error!?[]u8 {
    const names = candidateNames(provider);

    // 1. PATH
    if (options.env.path) |path_list| {
        var entries = std.mem.splitScalar(u8, path_list, if (is_windows) ';' else ':');
        while (entries.next()) |raw_entry| {
            const entry = std.mem.trim(u8, raw_entry, " \t\"");
            // A relative entry (`.`, `bin`) names the working directory — the
            // project, once the CLI is spawned there (util/program_path.zig).
            if (entry.len == 0 or !std.fs.path.isAbsolute(entry)) continue;
            if (try firstExisting(allocator, options.io, entry, names)) |hit| return hit;
        }
    }
    switch (provider) {
        .claude => {},
        .codex => return findCodex(allocator, options),
        .gemini => return findNpmGlobal(allocator, options, names),
        .antigravity => return findAntigravity(allocator, options),
    }

    // 2. ~/.local/bin/claude
    if (options.env.home) |home| {
        const dir = try std.fs.path.join(allocator, &.{ home, ".local", "bin" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    // 3. %LOCALAPPDATA%\Programs\claude\claude.exe
    if (options.env.local_app_data) |local_app_data| {
        const dir = try std.fs.path.join(allocator, &.{ local_app_data, "Programs", "claude" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    // 4. %APPDATA%\npm\claude.cmd (falls back to ~/AppData/Roaming/npm)
    if (options.env.app_data) |app_data| {
        const dir = try std.fs.path.join(allocator, &.{ app_data, "npm" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    } else if (options.env.home) |home| {
        const dir = try std.fs.path.join(allocator, &.{ home, "AppData", "Roaming", "npm" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    if (options.env.home) |home| {
        // 5. ~/.claude/local/claude
        {
            const dir = try std.fs.path.join(allocator, &.{ home, ".claude", "local" });
            defer allocator.free(dir);
            if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
        }
        // 6. the VS Code extension's bundled binary
        const extensions = try std.fs.path.join(allocator, &.{ home, ".vscode", "extensions" });
        defer allocator.free(extensions);
        if (try newestVscodeBinary(allocator, options.io, extensions)) |hit| return hit;
    }
    return null;
}

/// The Codex CLI outside PATH, in the layouts its installers have used, the
/// newest layout first:
/// - since December 2026, `%LOCALAPPDATA%\Programs\OpenAI\Codex\bin\codex.exe`,
///   a junction to `~/.codex/packages/standalone/current/bin`, itself a junction
///   to `releases/<version>/bin`. A process Windows does not let through a
///   junction a user's program made ("an untrusted mount point": one started
///   over SSH, for one) sees neither, so the newest release folder comes next;
/// - the desktop app's older `%LOCALAPPDATA%\OpenAI\Codex\bin\<build-hash>\codex.exe`
///   (the hash is opaque, so every child of `bin` is tried and the newest
///   wins), which an update to the new layout leaves behind.
fn findCodex(allocator: Allocator, options: Options) Error!?[]u8 {
    const names = candidateNames(.codex);
    if (options.env.local_app_data) |local_app_data| {
        const programs = try std.fs.path.join(allocator, &.{ local_app_data, "Programs", "OpenAI", "Codex", "bin" });
        defer allocator.free(programs);
        if (try firstExisting(allocator, options.io, programs, names)) |hit| return hit;
    }
    if (options.env.home) |home| {
        const current = try std.fs.path.join(allocator, &.{ home, ".codex", "packages", "standalone", "current", "bin" });
        defer allocator.free(current);
        if (try firstExisting(allocator, options.io, current, names)) |hit| return hit;
        const releases = try std.fs.path.join(allocator, &.{ home, ".codex", "packages", "standalone", "releases" });
        defer allocator.free(releases);
        if (try newestInSubdirectory(allocator, options.io, releases, "bin", names)) |hit| return hit;
    }
    if (options.env.local_app_data) |local_app_data| {
        const bin = try std.fs.path.join(allocator, &.{ local_app_data, "OpenAI", "Codex", "bin" });
        defer allocator.free(bin);
        if (try newestInSubdirectory(allocator, options.io, bin, null, names)) |hit| return hit;
    }
    return findNpmGlobal(allocator, options, names);
}

/// Antigravity CLI outside PATH, where its installers put it:
/// `%LOCALAPPDATA%\agy\bin\agy.exe` on Windows, `~/.local/bin/agy` elsewhere.
fn findAntigravity(allocator: Allocator, options: Options) Error!?[]u8 {
    const names = candidateNames(.antigravity);
    if (options.env.local_app_data) |local_app_data| {
        const dir = try std.fs.path.join(allocator, &.{ local_app_data, "agy", "bin" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    if (options.env.home) |home| {
        const dir = try std.fs.path.join(allocator, &.{ home, ".local", "bin" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    return null;
}

/// `~/.local/bin/<name>` then the npm global directory.
fn findNpmGlobal(allocator: Allocator, options: Options, names: []const []const u8) Error!?[]u8 {
    if (options.env.home) |home| {
        const dir = try std.fs.path.join(allocator, &.{ home, ".local", "bin" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    if (options.env.app_data) |app_data| {
        const dir = try std.fs.path.join(allocator, &.{ app_data, "npm" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    } else if (options.env.home) |home| {
        const dir = try std.fs.path.join(allocator, &.{ home, "AppData", "Roaming", "npm" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| return hit;
    }
    return null;
}

/// The most recently modified `<parent>/<any dir>[/<inner>]/<name>` that
/// exists. Used for install layouts that bury the binary under an opaque
/// build-hash or version folder.
fn newestInSubdirectory(allocator: Allocator, io: std.Io, parent: []const u8, inner: ?[]const u8, names: []const []const u8) Error!?[]u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, parent, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?[]u8 = null;
    errdefer if (best) |path| allocator.free(path);
    var best_mtime: i96 = std.math.minInt(i96);
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const child = if (inner) |below|
            try std.fs.path.join(allocator, &.{ parent, entry.name, below })
        else
            try std.fs.path.join(allocator, &.{ parent, entry.name });
        defer allocator.free(child);
        const hit = (try firstExisting(allocator, io, child, names)) orelse continue;
        const stat = std.Io.Dir.cwd().statFile(io, hit, .{}) catch {
            allocator.free(hit);
            continue;
        };
        if (best == null or stat.mtime.nanoseconds > best_mtime) {
            if (best) |old| allocator.free(old);
            best = hit;
            best_mtime = stat.mtime.nanoseconds;
        } else {
            allocator.free(hit);
        }
    }
    return best;
}

/// `<dir>/<name>` for the first name that exists as a file, as an owned path.
fn firstExisting(allocator: Allocator, io: std.Io, dir: []const u8, names: []const []const u8) Error!?[]u8 {
    for (names) |name| {
        const candidate = try std.fs.path.join(allocator, &.{ dir, name });
        if (isFile(io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind != .directory;
}

/// The bundled binary of the newest `anthropic.claude-code-<version>-<platform>`
/// extension directory whose platform matches this OS.
fn newestVscodeBinary(allocator: Allocator, io: std.Io, extensions: []const u8) Error!?[]u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, extensions, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    const prefix = "anthropic.claude-code-";
    const platform_suffixes: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{ "-win32-x64", "-win32-arm64" },
        .macos => &.{ "-darwin-arm64", "-darwin-x64" },
        else => &.{ "-linux-x64", "-linux-arm64" },
    };
    var best_name: ?[]u8 = null;
    defer if (best_name) |name| allocator.free(name);
    var best_version: [3]u32 = .{ 0, 0, 0 };

    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        var version_text: ?[]const u8 = null;
        for (platform_suffixes) |suffix| {
            if (std.mem.endsWith(u8, entry.name, suffix)) {
                version_text = entry.name[prefix.len .. entry.name.len - suffix.len];
                break;
            }
        }
        const text = version_text orelse continue;
        const version = parseVersion(text) orelse continue;
        if (best_name == null or versionLess(best_version, version)) {
            if (best_name) |name| allocator.free(name);
            best_name = try allocator.dupe(u8, entry.name);
            best_version = version;
        }
    }
    const name = best_name orelse return null;
    const binary_dir = try std.fs.path.join(allocator, &.{ extensions, name, "resources", "native-binary" });
    defer allocator.free(binary_dir);
    const names: []const []const u8 = if (is_windows) &.{"claude.exe"} else &.{"claude"};
    return firstExisting(allocator, io, binary_dir, names);
}

/// `major.minor.patch` (extra dotted parts ignored); `null` when not numeric.
fn parseVersion(text: []const u8) ?[3]u32 {
    var parts: [3]u32 = .{ 0, 0, 0 };
    var iterator = std.mem.splitScalar(u8, text, '.');
    var index: usize = 0;
    while (iterator.next()) |part| : (index += 1) {
        if (index == 3) break;
        parts[index] = std.fmt.parseInt(u32, part, 10) catch return null;
    }
    if (index == 0) return null;
    return parts;
}

fn versionLess(lhs: [3]u32, rhs: [3]u32) bool {
    for (lhs, rhs) |left, right| {
        if (left != right) return left < right;
    }
    return false;
}

/// **Takes only a program that answers like Antigravity CLI.** An IDE's
/// launcher may be called `agy` too, and would open a window for each message.
/// Every one on `PATH` is asked, then the one where its installers put it; when
/// none is the CLI, the first is named (`Discovery.other_program`).
fn discoverAntigravity(allocator: Allocator, options: Options, discovery: *api.Discovery) Error!void {
    var candidates: std.ArrayList([]u8) = .empty;
    defer candidates.deinit(allocator);
    defer for (candidates.items) |candidate| allocator.free(candidate);
    if (options.env.path) |path_list| {
        var entries = std.mem.splitScalar(u8, path_list, if (is_windows) ';' else ':');
        while (entries.next()) |raw_entry| {
            const entry = std.mem.trim(u8, raw_entry, " \t\"");
            if (entry.len == 0 or !std.fs.path.isAbsolute(entry)) continue; // as in `findExecutable`
            try candidates.ensureUnusedCapacity(allocator, 1);
            if (try firstExisting(allocator, options.io, entry, candidateNames(.antigravity))) |hit| candidates.appendAssumeCapacity(hit);
        }
    }
    try candidates.ensureUnusedCapacity(allocator, 1);
    if (try findAntigravity(allocator, options)) |hit| candidates.appendAssumeCapacity(hit);

    for (candidates.items, 0..) |candidate, index| {
        const asked = for (candidates.items[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, candidate)) break true;
        } else false;
        if (asked) continue;
        if (try readAnswer(allocator, options.io, candidate)) |answer| {
            if (isAntigravityVersion(answer)) {
                discovery.version = answer;
                discovery.executable = try allocator.dupe(u8, candidate);
                return;
            }
            allocator.free(answer);
        }
        log.info("{s} does not answer like Antigravity CLI", .{candidate});
    }
    if (candidates.items.len > 0) discovery.other_program = try allocator.dupe(u8, candidates.items[0]);
}

/// Whether `--version` was answered as Antigravity CLI does: one line, the
/// number alone (1.6.3) or beside its name. An IDE's launcher says its commit
/// and its processor below the number.
fn isAntigravityVersion(answer: []const u8) bool {
    if (std.mem.findScalar(u8, answer, '\n') != null) return false;
    if (std.ascii.findIgnoreCase(answer, "antigravity") != null) return true;
    const end = std.mem.findAny(u8, answer, " -+") orelse answer.len;
    return std.mem.countScalar(u8, answer[0..end], '.') == 2 and parseVersion(answer[0..end]) != null;
}

/// The first line of `<executable> --version`, or `null` when it did not run.
fn readVersion(allocator: Allocator, io: std.Io, executable: []const u8) Error!?[]u8 {
    const answer = try readAnswer(allocator, io, executable) orelse return null;
    defer allocator.free(answer);
    return try allocator.dupe(u8, std.mem.trimEnd(u8, std.mem.sliceTo(answer, '\n'), " \t\r"));
}

/// All that `<executable> --version` prints, trimmed, or `null` when it did not
/// run or says nothing.
fn readAnswer(allocator: Allocator, io: std.Io, executable: []const u8) Error!?[]u8 {
    // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
    // working directory first unless told not to (util/program_path.zig).
    var child_environ = program_path.childEnviron(allocator) catch null;
    defer if (child_environ) |*map| map.deinit();
    const result = child_run.run(allocator, io, .{
        .argv = &.{ executable, "--version" },
        .environ_map = if (child_environ) |*map| map else null,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.debug("{s} --version failed: {s}", .{ executable, @errorName(err) });
            return null;
        },
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return null;
    const answer = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (answer.len == 0) return null;
    return try allocator.dupe(u8, answer);
}

/// The process environment as library code can reach it: the PEB on Windows,
/// libc's `environ` when linked, otherwise empty.
fn processEnviron() std.process.Environ {
    if (is_windows) return .{ .block = .global };
    if (builtin.link_libc) {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        return .{ .block = .{ .slice = slice } };
    }
    return .empty;
}

test {
    _ = @import("discover_tests.zig");
}

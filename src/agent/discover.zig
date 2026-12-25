//! Finds a provider's CLI for the first-run sheet:
//! `discover` walks the well-known install locations, asks the binary for
//! `--version`, and returns an `api.Discovery` with the install command to offer
//! when nothing is found. `discoverWith` takes the environment and the `Io`
//! explicitly so tests can point it at a fake PATH directory.
//!
//! With `run_version` the first program that ANSWERS wins, not the first that is
//! there: one that does not start, is too old for the editor or is another program of
//! that name is passed over for the next, and named when there is no better one
//! (`Discovery.unusable`, `Discovery.other_program`).
//!
//! Search order for Claude Code:
//! 1. `claude` on PATH (what `where`/`which` would find; `.exe`/`.cmd`/`.bat` on Windows)
//! 2. `~/.local/bin/claude` (the native installer's default)
//! 3. `%LOCALAPPDATA%\Programs\claude\claude.exe` (Windows native installer)
//! 4. `%APPDATA%\npm\claude.cmd` (npm global on Windows)
//! 5. `~/.claude/local/claude` (the CLI's own local install)
//! 6. the newest `~/.vscode/extensions/anthropic.claude-code-<ver>-<os>-<arch>/
//!    resources/native-binary/claude[.exe]` (the VS Code extension's bundled binary)
const std = @import("std");
const program_path = @import("../util/program_path.zig");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");
const installed_by = @import("installed_by.zig");
const antigravity_acp = @import("antigravity_acp.zig");
const maker_install = @import("maker_install.zig");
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
    /// `ProgramFiles` (Windows).
    program_files: ?[]const u8 = null,
};

pub const Options = struct {
    io: std.Io,
    env: Env,
    /// Run `<exe> --version` on the hit to fill `Discovery.version`.
    run_version: bool = true,
    /// The person's own set-up: a program it names is the only one looked at.
    set_up: ?*const launch.SetUp = null,
    /// How long that may take. A virus scanner may hold a large program for a while the
    /// first time.
    answer_limit_ms: i64 = 20_000,
};

pub const Error = error{OutOfMemory};

/// The install command the first-run sheet offers for `provider` on this OS.
pub fn installHint(provider: api.Provider) []const u8 {
    return switch (provider) {
        .claude, .codex, .antigravity => maker_install.recipe(provider).?.display,
        .gemini => maker_install.npm_command,
    };
}

// ─── The CLIs' own sign-in, which the setup card runs ──────────────────────
//
// (Installing them: `maker_install.zig`.) `signInCommand` returns arguments the
// card (`editor/agent_card.zig`) can spawn directly: no shell string parsing on
// our side.
//
// Sign-in verified live 2026-09-03 against the real CLIs on this machine:
// `claude auth login` (from `claude auth --help`)
// prints the OAuth URL, best-effort opens the browser, and completes on its
// own via a local callback — no TTY needed, so it runs behind the card.
// When no browser opens it waits for "Paste code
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

/// Set (to any non-empty value) to swap the setup card's installer for a
/// harmless `echo`, so the first-run card's Install flow can be driven end to
/// end without touching a package manager or the network.
pub const fake_install_env_var = "ZIGAME_FAKE_INSTALL";

/// Whether `fake_install_env_var` is set in the real process environment.
pub fn fakeInstallRequested(allocator: Allocator) bool {
    var map = program_path.readEnviron(allocator) catch return false;
    defer map.deinit();
    const value = map.get(fake_install_env_var) orelse return false;
    return value.len > 0;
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
    /// It can work although its own status says "signed out": the status knows the maker's
    /// account alone, not a model provider of the person's own in the CLI's settings.
    works_signed_out: bool = false,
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
            // Seen 2026-12-23 with Codex 0.180.0 and a `model_provider` in its `config.toml`.
            .works_signed_out = true,
        },
        .gemini => .{
            .args = null,
            .display = "gemini",
            // Outside: https://geminicli.com/docs/get-started/authentication, checked 2026-12-22
            .explanation = "Gemini CLI signs in outside the editor: run `gemini` once in a terminal, or put GEMINI_API_KEY=<your key> in the file .gemini/.env in your home folder. Then press Look again.",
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
/// Asked with `set_up`, whose sign-in is its own.
pub fn checkSignedIn(allocator: Allocator, io: std.Io, executable: []const u8, provider: api.Provider, set_up: ?*const launch.SetUp) SignInStatus {
    var environ = launch.environ(allocator, null, set_up) catch return .unknown;
    defer environ.deinit();
    const said: SignInStatus = switch (provider) {
        .claude => checkClaudeSignedIn(allocator, io, &environ, executable),
        .codex => checkCodexSignedIn(allocator, io, &environ, executable),
        .gemini => .unknown,
        .antigravity => checkAntigravitySignedIn(allocator, io, &environ, executable),
    };
    // Who pays elsewhere is signed out at the maker, and works.
    if (said == .signed_out) if (set_up) |one| if (account_mod.bringsSignIn(one.account)) return .unknown;
    return said;
}

/// How a status question runs: a short answer, or none in time.
fn statusRun(argv: []const []const u8) std.process.RunOptions {
    return .{
        .argv = argv,
        .cwd = statusCwd(argv[0]),
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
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
fn checkClaudeSignedIn(allocator: Allocator, io: std.Io, environ: *const launch.Environ, executable: []const u8) SignInStatus {
    const result = launch.run(allocator, io, environ, statusRun(&.{ executable, "auth", "status", "--json" })) catch return .unknown;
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
fn checkCodexSignedIn(allocator: Allocator, io: std.Io, environ: *const launch.Environ, executable: []const u8) SignInStatus {
    const result = launch.run(allocator, io, environ, statusRun(&.{ executable, "login", "status" })) catch return .unknown;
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
fn checkAntigravitySignedIn(allocator: Allocator, io: std.Io, environ: *const launch.Environ, executable: []const u8) SignInStatus {
    const result = launch.run(allocator, io, environ, statusRun(&.{ executable, "login", "--status" })) catch return .unknown;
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

/// Looks for `provider`'s CLI using the process environment and the core
/// layer's blocking `Io`. On POSIX without libc the environment is not
/// reachable from library code (Zig master keeps it in `std.process.Init`); use
/// `discoverWith` from the binary in that case.
pub fn discover(allocator: Allocator, provider: api.Provider, set_up: ?*const launch.SetUp) Error!api.Discovery {
    const io = blocking_io.io();
    var map = program_path.readEnviron(allocator) catch return error.OutOfMemory;
    defer map.deinit();
    return discoverWith(allocator, .{
        .io = io,
        .env = .{
            .path = map.get("PATH"),
            .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
            .local_app_data = map.get("LOCALAPPDATA"),
            .app_data = map.get("APPDATA"),
        },
        .set_up = set_up,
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
    errdefer deinitDiscovery(allocator, &discovery);
    var found = try candidates(allocator, options, provider);
    defer {
        for (found.items) |path| allocator.free(path);
        found.deinit(allocator);
    }
    if (options.run_version) {
        for (found.items) |candidate| if (try take(allocator, options, candidate, &discovery)) break;
    } else if (found.items.len > 0) {
        discovery.executable = try allocator.dupe(u8, found.items[0]);
    }
    return discovery;
}

/// Every provider's discovery, in the order the first-run card lists them
/// (Claude first), as `set_ups` name them. Release each with `deinitDiscovery`.
pub fn discoverAll(allocator: Allocator, set_ups: launch.InUse) Error![std.enums.values(api.Provider).len]api.Discovery {
    const providers = comptime std.enums.values(api.Provider);
    var results: [providers.len]api.Discovery = undefined;
    var filled: usize = 0;
    errdefer for (results[0..filled]) |*result| deinitDiscovery(allocator, result);
    inline for (providers, 0..) |provider, index| {
        results[index] = try discover(allocator, provider, set_ups.of(provider));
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

/// `discovery` with strings of `allocator`'s own.
pub fn cloneDiscovery(allocator: Allocator, discovery: api.Discovery) Error!api.Discovery {
    var out = discovery;
    out.executable = null;
    out.version = null;
    out.other_program = null;
    errdefer deinitDiscovery(allocator, &out);
    if (discovery.executable) |text| out.executable = try allocator.dupe(u8, text);
    if (discovery.version) |text| out.version = try allocator.dupe(u8, text);
    if (discovery.other_program) |text| out.other_program = try allocator.dupe(u8, text);
    return out;
}

/// Frees the strings of a `Discovery` returned by `discover` / `discoverWith`.
pub fn deinitDiscovery(allocator: Allocator, discovery: *api.Discovery) void {
    if (discovery.executable) |executable| allocator.free(executable);
    if (discovery.version) |version| allocator.free(version);
    if (discovery.other_program) |other| allocator.free(other);
    discovery.executable = null;
    discovery.version = null;
    discovery.other_program = null;
    discovery.unusable = .no;
}

/// What a person reads when a program of the CLI's name was found that is another
/// one (an `agy` that is not Antigravity CLI); "" when there is none. Without its path when `buffer` is
/// too small for that.
pub fn otherProgramText(discovery: api.Discovery, buffer: []u8) []const u8 {
    const other = discovery.other_program orelse return "";
    if (discovery.unusable != .no) return "";
    const name = candidateNames(discovery.provider);
    return std.fmt.bufPrint(buffer, "Another program is called {s} here, and the editor leaves it alone: {s}", .{ name[name.len - 1], other }) catch
        "The program of that name on this computer is another one, and the editor leaves it alone.";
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

/// Every program a provider's launcher may be, in the order they are asked: each one
/// on `PATH`, then the one where an installer puts it off `PATH`.
fn candidates(allocator: Allocator, options: Options, provider: api.Provider) Error!std.ArrayList([]u8) {
    const names = candidateNames(provider);
    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |path| allocator.free(path);
        found.deinit(allocator);
    }
    if (options.set_up) |one| if (one.account.program.len > 0) {
        // The person's own choice: no other is taken for it.
        if (isFile(options.io, one.account.program)) try addOnce(allocator, &found, try allocator.dupe(u8, one.account.program));
        return found;
    };
    if (options.env.path) |path_list| {
        var entries = std.mem.splitScalar(u8, path_list, if (is_windows) ';' else ':');
        while (entries.next()) |raw_entry| {
            const entry = std.mem.trim(u8, raw_entry, " \t\"");
            // A relative entry (`.`, `bin`) names the working directory — the
            // project, once the CLI is spawned there (util/program_path.zig).
            if (entry.len == 0 or !std.fs.path.isAbsolute(entry)) continue;
            if (try firstExisting(allocator, options.io, entry, names)) |hit| try addOnce(allocator, &found, hit);
        }
    }
    if (try findOffPath(allocator, options, provider, names)) |hit| try addOnce(allocator, &found, hit);
    // WinGet's own folder of links, on the PATH of terminals opened since.
    if (options.env.local_app_data) |local_app_data| {
        const dir = try std.fs.path.join(allocator, &.{ local_app_data, "Microsoft", "WinGet", "Links" });
        defer allocator.free(dir);
        if (try firstExisting(allocator, options.io, dir, names)) |hit| try addOnce(allocator, &found, hit);
    }
    return found;
}

/// Adds `path` (owned by the list from here on), unless it is there.
fn addOnce(allocator: Allocator, list: *std.ArrayList([]u8), path: []u8) Allocator.Error!void {
    for (list.items) |known| if (std.mem.eql(u8, known, path)) return allocator.free(path);
    list.append(allocator, path) catch |err| {
        allocator.free(path);
        return err;
    };
}

/// Where a provider's installers put it, for a `PATH` that does not say so yet: the
/// editor keeps the one it was started with.
fn findOffPath(allocator: Allocator, options: Options, provider: api.Provider, names: []const []const u8) Error!?[]u8 {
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

/// **Takes `candidate` when it is the CLI and one the editor can talk to**: true then.
/// Otherwise what is wrong with the first such program is kept, for a person to read:
/// an IDE's launcher may be called `agy` too, and would open a window for each message.
fn take(allocator: Allocator, options: Options, candidate: []const u8, discovery: *api.Discovery) Error!bool {
    const answer = try readAnswer(allocator, options, candidate);
    defer if (answer.text) |text| allocator.free(text);
    const judged = judge(discovery.provider, candidate, answer);
    if (judged == .works) {
        const executable = try allocator.dupe(u8, candidate);
        errdefer allocator.free(executable);
        const version = if (answer.text) |text| try allocator.dupe(u8, firstLineOf(text)) else null;
        forgetProblem(allocator, discovery);
        discovery.executable = executable;
        discovery.version = version;
        return true;
    }
    log.info("{s} is not used: {s}", .{ candidate, @tagName(judged) });
    if (discovery.other_program != null) return false;
    discovery.other_program = try allocator.dupe(u8, candidate);
    switch (judged) {
        .works, .another => {},
        .does_not_start => discovery.unusable = .does_not_start,
        .no_answer => discovery.unusable = .no_answer,
        .too_old => {
            discovery.unusable = .too_old;
            discovery.version = try allocator.dupe(u8, numberOf(answer.text.?).?);
        },
    }
    return false;
}

fn forgetProblem(allocator: Allocator, discovery: *api.Discovery) void {
    if (discovery.other_program) |other| allocator.free(other);
    if (discovery.version) |version| allocator.free(version);
    discovery.other_program = null;
    discovery.version = null;
    discovery.unusable = .no;
}

const Judged = enum { works, another, does_not_start, no_answer, too_old };

/// What an answer to `--version` says of the program that gave it. Some other `agy` that
/// says nothing is not Antigravity CLI; one that does not start in the folder its maker's
/// installer uses is that one, broken.
fn judge(provider: api.Provider, candidate: []const u8, answer: Answer) Judged {
    if (provider == .antigravity) {
        const text = answer.text orelse {
            if (installed_by.of(provider, candidate) != .maker) return .another;
            return if (answer.hangs) .no_answer else if (answer.started) .another else .does_not_start;
        };
        if (!isAntigravityVersion(text)) return .another;
    }
    const text = answer.text orelse return if (answer.hangs) .no_answer else if (answer.started) .works else .does_not_start;
    const number = numberOf(text) orelse return if (provider == .antigravity) .works else .another;
    // Built from its source: nobody gave it a number.
    if (std.mem.eql(u32, &parseVersion(number).?, &.{ 0, 0, 0 })) return .works;
    const least = leastVersion(provider) orelse return .works;
    return if (versionLess(parseVersion(number).?, parseVersion(least).?)) .too_old else .works;
}

/// The oldest version the editor can talk to, or null where none is known. Only what
/// surely fails is below it: a CLI that turns out not to know what the editor asks of
/// it says so itself when it starts (`setup_trouble.saysTooOld`).
pub fn leastVersion(provider: api.Provider) ?[]const u8 {
    return switch (provider) {
        .claude, .gemini => null,
        // Asking before a tool of the engine's runs (`default_tools_approval_mode`).
        .codex => "0.122.0",
        .antigravity => antigravity_acp.oldest_version,
    };
}

/// The first "2.1.357" of a line such as "2.1.357 (Claude Code)" or "codex-cli 0.180.0".
pub fn numberOf(text: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n(),");
    while (words.next()) |word| {
        const bare = std.mem.trimStart(u8, word, "vV");
        const end = std.mem.findAny(u8, bare, "-+") orelse bare.len;
        if (std.mem.countScalar(u8, bare[0..end], '.') == 2 and parseVersion(bare[0..end]) != null) return bare[0..end];
    }
    return null;
}

fn firstLineOf(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, std.mem.sliceTo(text, '\n'), " \t\r");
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

/// What `<executable> --version` did.
const Answer = struct {
    /// All that it printed, trimmed (owned); null when it did not run or says nothing.
    text: ?[]u8 = null,
    /// It ran to a good end.
    started: bool = false,
    /// It was still at it when its time was up. A message to it would wait as long.
    hangs: bool = false,
};

fn readAnswer(allocator: Allocator, options: Options, executable: []const u8) Error!Answer {
    var environ = try launch.environ(allocator, null, options.set_up);
    defer environ.deinit();
    const result = launch.run(allocator, options.io, &environ, .{
        .argv = &.{ executable, "--version" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(options.answer_limit_ms), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.debug("{s} --version failed: {s}", .{ executable, @errorName(err) });
            return .{ .hangs = err == error.Timeout };
        },
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return .{};
    const answer = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (answer.len == 0) return .{ .started = true };
    return .{ .text = try allocator.dupe(u8, answer), .started = true };
}

test {
    _ = @import("discover_tests.zig");
}

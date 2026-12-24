//! **itch.io's `butler`**: finding
//! it, knowing whether it is logged in, logging it in, and the one command a
//! release is pushed with. No zigame-hosted service sits in between — the
//! person's own butler with the person's own credentials does the upload
//! ("keep your own keys").
//!
//! ```
//! butler push <file> <user/game>:<channel> --userversion <version> --json
//! butler login --identity <credentials file>
//! ```
//!
//! `push` takes a file or a folder; `<user/game>:<channel>` is the itch.io page
//! and the channel (itch.io reads the platform from the channel's name);
//! `--userversion` is the version players see instead of butler's build number
//! (itch.io's butler docs, "Pushing builds"). `--json` is butler's own
//! machine-readable output (a hidden global flag the itch app has always
//! used): one JSON object per line — `progress` (0..1), `buildCreated` and the
//! final `result` with the **build number**, `log` lines, and `error` — which
//! is how the `/publish` sheet shows a push's progress and its build.
//!
//! `login` opens the person's browser on itch.io's OAuth page itself and
//! prints the same link (to stderr, through Go's `log`); it waits until the
//! browser hands the key back, writes it to `--identity` and exits. The engine
//! names `--identity` explicitly — the credentials file it checks is exactly
//! the one butler writes, and a test's fake butler writes into its sandbox,
//! never the person's home. On Linux and macOS butler refuses a login whose
//! stdin is not a terminal ("stdin is not a terminal - terminating"): the
//! sheet then shows the command to run in one and keeps watching for the key.
//!
//! **Where butler is looked for**, first hit wins: the path the caller names
//! (the CLI's `--butler`), `ZIGAME_BUTLER`, PATH (`butler.exe`, `butler.cmd`,
//! `butler.bat` on Windows; `butler` elsewhere), then the engine's per-user
//! tools folder, where Connect itch.io installs it (`butler_install.zig`) —
//! never onto PATH. **Logged in** means `BUTLER_API_KEY` is set (butler's CI
//! door) or `butler login` has left a non-empty credentials file:
//! `%USERPROFILE%\.config\itch\butler_creds` on Windows, `~/Library/Application
//! Support/itch/butler_creds` on macOS, `$XDG_CONFIG_HOME/itch/butler_creds`
//! (else `~/.config/…`) on Linux. An empty file is not a login — butler itself
//! starts a new one on it. Neither check starts butler or opens a socket.
//!
//! **`Running`** is butler started in the background: two reader threads keep
//! the last lines of its output and what those lines said (the login link, the
//! progress, the build number, butler's error), and its caller — the sheet's
//! frame, or a blocking CLI loop — polls it. The pattern of
//! `agent/console_process.zig`'s `ConsoleProcess`, whose rules it keeps: its own
//! `std.Io.Threaded`, the reap on the owning thread, and the pipes taken out of
//! the `Child` before a kill.
//!
//! Everything reads an `Env` rather than the process environment, so a test
//! hands in a PATH that holds only its fake butler, a HOME that holds only its
//! fake credentials and a tools folder in its sandbox (`src/ops/gate14/
//! fixture.zig`).
const std = @import("std");
const builtin = @import("builtin");
const butler_install = @import("butler_install.zig");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.publish);

const is_windows = builtin.os.tag == .windows;

/// Where butler's own install page is.
pub const install_url = butler_install.install_url;
/// The environment variable naming butler's path.
pub const path_variable = "ZIGAME_BUTLER";
/// The environment variable butler reads an API key from instead of a login.
pub const api_key_variable = "BUTLER_API_KEY";

/// What butler is looked up in. Null fields are unset.
pub const Env = struct {
    /// `PATH`, in the platform's separator convention.
    path: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME`.
    home: ?[]const u8 = null,
    /// `APPDATA` (Windows): not butler's, kept for tools that follow it.
    app_data: ?[]const u8 = null,
    /// `XDG_CONFIG_HOME` (Linux).
    xdg_config_home: ?[]const u8 = null,
    /// `BUTLER_API_KEY`.
    api_key: ?[]const u8 = null,
    /// `ZIGAME_BUTLER`.
    configured: ?[]const u8 = null,
    /// The engine's per-user tools folder (`butler_install.toolsDirWith`):
    /// where Connect itch.io installs butler, and the last place looked.
    tools_dir: ?[]const u8 = null,
};

/// The process's own environment, as an `Env` over an owned map.
pub const ProcessEnv = struct {
    map: std.process.Environ.Map,
    tools_dir: ?[]u8 = null,

    pub fn init(allocator: Allocator) !ProcessEnv {
        var map = try std.process.Environ.createMap(processEnviron(), allocator);
        errdefer map.deinit();
        const tools_dir = try butler_install.toolsDirWith(allocator, .{
            .local_app_data = map.get("LOCALAPPDATA"),
            .xdg_data_home = map.get("XDG_DATA_HOME"),
            .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
        });
        return .{ .map = map, .tools_dir = tools_dir };
    }

    pub fn deinit(self: *ProcessEnv) void {
        if (self.tools_dir) |dir| self.map.allocator.free(dir);
        self.map.deinit();
    }

    /// Borrows the map: valid while `self` is.
    pub fn env(self: *const ProcessEnv) Env {
        return .{
            .path = self.map.get("PATH"),
            .home = self.map.get(if (is_windows) "USERPROFILE" else "HOME"),
            .app_data = self.map.get("APPDATA"),
            .xdg_config_home = self.map.get("XDG_CONFIG_HOME"),
            .api_key = self.map.get(api_key_variable),
            .configured = self.map.get(path_variable),
            .tools_dir = self.tools_dir,
        };
    }
};

/// The process environment as library code can reach it (the pattern of
/// `agent/discover.zig` and `package/single_file.zig`).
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

/// The names butler's executable can have on this OS, in preference order.
const candidate_names: []const []const u8 = if (is_windows) &.{ "butler.exe", "butler.cmd", "butler.bat" } else &.{"butler"};

/// butler's absolute path: `explicit`, then `ZIGAME_BUTLER`, then PATH, then
/// the engine's tools folder. Null when none of them names a file. Caller
/// frees.
pub fn find(allocator: Allocator, io: std.Io, env: Env, explicit: ?[]const u8) error{OutOfMemory}!?[]u8 {
    for ([_]?[]const u8{ explicit, env.configured }) |named| {
        const path = named orelse continue;
        if (path.len == 0) continue;
        if (std.fs.path.isAbsolute(path) and isFile(io, path)) return try allocator.dupe(u8, path);
        log.warn("butler: {s} is not a file", .{path});
    }
    if (env.path) |list| {
        var entries = std.mem.splitScalar(u8, list, if (is_windows) ';' else ':');
        while (entries.next()) |raw_entry| {
            const entry = std.mem.trim(u8, raw_entry, " \t\"");
            if (entry.len == 0 or !std.fs.path.isAbsolute(entry)) continue;
            if (try inFolder(allocator, io, entry)) |found| return found;
        }
    }
    const tools = nonEmpty(env.tools_dir) orelse return null;
    const installed = try butler_install.installDir(allocator, tools);
    defer allocator.free(installed);
    return inFolder(allocator, io, installed);
}

fn inFolder(allocator: Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!?[]u8 {
    for (candidate_names) |name| {
        const candidate = try std.fs.path.join(allocator, &.{ folder, name });
        if (isFile(io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// Where `butler login` leaves its credentials under `env`, or null when the
/// environment names no home. Caller frees.
pub fn credentialsPath(allocator: Allocator, env: Env) error{OutOfMemory}!?[]u8 {
    switch (builtin.os.tag) {
        .windows => {
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, ".config", "itch", "butler_creds" });
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "itch", "butler_creds" });
        },
        else => {
            if (nonEmpty(env.xdg_config_home)) |config| return try std.fs.path.join(allocator, &.{ config, "itch", "butler_creds" });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, ".config", "itch", "butler_creds" });
        },
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// Whether butler can push without asking anyone: an API key in the
/// environment, or a login's non-empty credentials file.
pub fn loggedIn(allocator: Allocator, io: std.Io, env: Env) error{OutOfMemory}!bool {
    if (nonEmpty(env.api_key) != null) return true;
    const path = (try credentialsPath(allocator, env)) orelse return false;
    defer allocator.free(path);
    return hasKey(io, path);
}

/// A credentials file that holds something (butler writes the key after it
/// creates the file: an empty one is a login still being written, or none).
pub fn hasKey(io: std.Io, credentials: []const u8) bool {
    const stat = Dir.cwd().statFile(io, credentials, .{}) catch return false;
    return stat.kind == .file and stat.size > 0;
}

/// `<butler> push <file> <game>:<channel> --userversion <version> --json`.
/// The slice and its strings are allocated with `allocator` (an arena,
/// typically).
pub fn pushArgv(allocator: Allocator, butler_path: []const u8, file: []const u8, game: []const u8, channel: []const u8, version: []const u8) error{OutOfMemory}![]const []const u8 {
    const argv = try allocator.alloc([]const u8, 7);
    argv[0] = try allocator.dupe(u8, butler_path);
    argv[1] = "push";
    argv[2] = try allocator.dupe(u8, file);
    argv[3] = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ game, channel });
    argv[4] = "--userversion";
    argv[5] = try allocator.dupe(u8, version);
    argv[6] = "--json";
    return argv;
}

/// `<butler> login --identity <credentials>`. Allocated like `pushArgv`.
pub fn loginArgv(allocator: Allocator, butler_path: []const u8, credentials: []const u8) error{OutOfMemory}![]const []const u8 {
    const argv = try allocator.alloc([]const u8, 4);
    argv[0] = try allocator.dupe(u8, butler_path);
    argv[1] = "login";
    argv[2] = "--identity";
    argv[3] = try allocator.dupe(u8, credentials);
    return argv;
}

/// What one push did.
pub const Pushed = struct {
    ok: bool,
    /// The exit code, when it exited.
    exit_code: ?u32,
    /// The end of what butler printed, for the report.
    output: []u8,
    /// The build itch.io made (`buildCreated` / the `result`).
    build_id: ?u64 = null,
};

/// Longest output kept from one push.
pub const max_output_bytes = 4096;

/// Run one push and wait for it. A butler that cannot be started is a failed
/// push, not an error: the report says so and the next target is tried.
/// `output` is allocated with `allocator`.
pub fn run(allocator: Allocator, io: std.Io, argv: []const []const u8) error{OutOfMemory}!Pushed {
    _ = io;
    const running = try Running.start(allocator, argv);
    defer running.destroy();
    running.wait();
    return running.pushed(allocator);
}

// ─── butler in the background ────────────────────────────────────────────────

/// Output lines a `Running` keeps; the oldest is dropped past this.
pub const max_lines = 48;
/// Longest line kept (a longer one is cut; its first part is what matters).
pub const max_line_len = 512;
/// Longest line READ: butler's `error` objects can carry a stack trace.
pub const max_read_line = 16 * 1024;
/// Longest login link kept.
pub const max_link_bytes = 1024;

/// Where a `Running` is.
pub const Status = enum {
    running,
    /// Exited on its own; `exit_code` says how.
    exited,
    /// `destroy` ended it first.
    stopped,
    /// It could not be started; the one line says why.
    failed_to_start,
};

/// A cheap read of a `Running`, for a frame.
pub const Seen = struct {
    status: Status,
    exit_code: ?u32,
    /// The last `progress` (0..1), once one arrived.
    progress: ?f32,
    /// The build number, once `buildCreated` or the `result` named it.
    build_id: ?u64,
    /// butler printed an `error` (or "bailing out").
    failed: bool,
    /// The login link has been printed.
    has_link: bool,
};

const Line = struct {
    len: u16 = 0,
    text: [max_line_len]u8 = undefined,

    fn slice(self: *const Line) []const u8 {
        return self.text[0..self.len];
    }
};

const Pipes = struct {
    stdout: ?std.Io.File = null,
    stderr: ?std.Io.File = null,
};

/// **butler started in the background** (see the file comment). Heap-owned:
/// the reader threads keep its address. `destroy` stops it if it is still
/// running and frees everything.
pub const Running = struct {
    allocator: Allocator,
    /// Own blocking `Io`: the reader threads and the owner thread touch it together.
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    lines: [max_lines]Line = undefined,
    head: usize = 0,
    count: usize = 0,
    status: Status = .running,
    exit_code: ?u32 = null,
    child: ?std.process.Child = null,
    pipes: Pipes = .{},
    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    link_buffer: [max_link_bytes]u8 = undefined,
    link_len: usize = 0,
    progress: ?f32 = null,
    build_id: ?u64 = null,
    failure_buffer: [max_line_len]u8 = undefined,
    failure_len: usize = 0,

    /// Start `argv` (butler's absolute path first) with no stdin and both
    /// outputs read. Only `OutOfMemory` fails: a butler that cannot start is
    /// a `Running` in `failed_to_start` with the reason as its one line.
    pub fn start(allocator: Allocator, argv: []const []const u8) Allocator.Error!*Running {
        const self = try allocator.create(Running);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .threaded = .init_single_threaded, .io = undefined };
        // Master's Windows spawn allocates from the Threaded's allocator
        // (zig-toolchain skill): a real one, never `failing`.
        self.threaded.allocator = allocator;
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.io = self.threaded.io();
        if (argv.len == 0) {
            self.failStart("nothing to run", .{});
            return self;
        }
        // The browser build is single-threaded wasm32-wasi: no process
        // to start and no thread to read it with. Refused here, at compile
        // time, so `zig build web` never reaches the spawns below.
        if (builtin.single_threaded) {
            self.failStart("butler cannot run in this build (no threads)", .{});
            return self;
        }
        // A cmd.exe child (a `butler.cmd`) is told not to search the working
        // directory for what it runs (`util/program_path.zig`).
        var environ = try program_path.childEnviron(allocator);
        defer if (environ) |*map| map.deinit();
        var child = child_run.start(self.io, .{
            .argv = argv,
            .environ_map = if (environ) |*map| map else null,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.err("butler could not be started ({s})", .{@errorName(err)});
            self.failStart("butler could not be started ({s})", .{@errorName(err)});
            return self;
        };
        self.stdout_thread = std.Thread.spawn(.{}, readerThread, .{ self, child.stdout.?, false }) catch {
            child.kill(self.io);
            self.failStart("butler could not be started (no reader thread)", .{});
            return self;
        };
        self.stderr_thread = std.Thread.spawn(.{}, readerThread, .{ self, child.stderr.?, true }) catch {
            self.mutex.lockUncancelable(self.io);
            self.stderr_eof = true;
            self.mutex.unlock(self.io);
            self.terminate(&child);
            self.joinReaders();
            self.closePipes();
            self.failStart("butler could not be started (no reader thread)", .{});
            return self;
        };
        self.child = child;
        return self;
    }

    fn failStart(self: *Running, comptime format: []const u8, args: anytype) void {
        var buffer: [200]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, format, args) catch "butler could not be started";
        self.status = .failed_to_start;
        self.pushLine(message);
        self.setFailure(message);
    }

    /// Stop it if it runs, join everything, free it.
    pub fn destroy(self: *Running) void {
        self.stop();
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    /// End it now if it still runs (a kill), then join the readers.
    pub fn stop(self: *Running) void {
        self.maybeReap();
        self.mutex.lockUncancelable(self.io);
        const was_running = self.status == .running;
        if (was_running) self.status = .stopped;
        self.mutex.unlock(self.io);
        if (was_running) {
            if (self.child) |*child| self.terminate(child);
            self.awaitReaderEof();
        }
        self.joinReaders();
        self.closePipes();
    }

    /// Kill without closing the pipes the readers are inside (the
    /// `ConsoleProcess.terminate` rule).
    fn terminate(self: *Running, child: *std.process.Child) void {
        self.pipes = .{ .stdout = child.stdout, .stderr = child.stderr };
        child.stdout = null;
        child.stderr = null;
        child.kill(self.io);
    }

    fn awaitReaderEof(self: *Running) void {
        var waited: u32 = 0;
        while (waited < 2000) : (waited += 2) {
            self.mutex.lockUncancelable(self.io);
            const done = self.stdout_eof and self.stderr_eof;
            self.mutex.unlock(self.io);
            if (done) return;
            std.Io.sleep(self.io, .fromMilliseconds(2), .awake) catch return;
        }
        log.warn("a butler reader did not end within 2 s of the kill; closing its pipe under it", .{});
        self.closePipes();
    }

    fn closePipes(self: *Running) void {
        if (self.pipes.stdout) |file| file.close(self.io);
        if (self.pipes.stderr) |file| file.close(self.io);
        self.pipes = .{};
    }

    fn joinReaders(self: *Running) void {
        if (self.stdout_thread) |thread| {
            thread.join();
            self.stdout_thread = null;
        }
        if (self.stderr_thread) |thread| {
            thread.join();
            self.stderr_thread = null;
        }
    }

    /// What it is doing and what it said so far. Reaps it (on this, the
    /// owning, thread) once both outputs have closed.
    pub fn poll(self: *Running) Seen {
        self.maybeReap();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .status = self.status,
            .exit_code = self.exit_code,
            .progress = self.progress,
            .build_id = self.build_id,
            .failed = self.failure_len > 0,
            .has_link = self.link_len > 0,
        };
    }

    /// Block until it has ended on its own (or failed to start).
    pub fn wait(self: *Running) void {
        while (self.poll().status == .running) std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch return;
    }

    /// The login link it printed ("" before it has), copied into `out`.
    pub fn linkText(self: *Running, out: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const length = @min(self.link_len, out.len);
        @memcpy(out[0..length], self.link_buffer[0..length]);
        return out[0..length];
    }

    /// butler's own words for what went wrong ("" when nothing did).
    pub fn failureText(self: *Running, out: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const length = @min(self.failure_len, out.len);
        @memcpy(out[0..length], self.failure_buffer[0..length]);
        return out[0..length];
    }

    /// The newest lines that fit in `out`, oldest first, one per line.
    pub fn tail(self: *Running, out: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var kept: usize = 0;
        var total: usize = 0;
        while (kept < self.count) {
            const line = &self.lines[(self.head + self.count - 1 - kept) % max_lines];
            const needed = line.len + @as(usize, if (kept > 0) 1 else 0);
            if (total + needed > out.len) break;
            total += needed;
            kept += 1;
        }
        var at: usize = 0;
        for (0..kept) |index| {
            const line = &self.lines[(self.head + self.count - kept + index) % max_lines];
            if (index > 0) {
                out[at] = '\n';
                at += 1;
            }
            @memcpy(out[at..][0..line.len], line.slice());
            at += line.len;
        }
        return out[0..at];
    }

    /// What a finished push did, for `UploadPush`. `output` is allocated
    /// with `allocator`.
    pub fn pushed(self: *Running, allocator: Allocator) error{OutOfMemory}!Pushed {
        const seen = self.poll();
        var buffer: [max_output_bytes]u8 = undefined;
        var failure_buffer: [max_line_len]u8 = undefined;
        const failure = self.failureText(&failure_buffer);
        const output = if (failure.len > 0) failure else self.tail(&buffer);
        const ok = seen.status == .exited and seen.exit_code == 0 and !seen.failed;
        if (!ok) log.err("butler failed: {s}", .{std.mem.trim(u8, output, " \r\n")});
        return .{ .ok = ok, .exit_code = seen.exit_code, .output = try allocator.dupe(u8, std.mem.trim(u8, output, " \r\n")), .build_id = seen.build_id };
    }

    fn pushLine(self: *Running, text: []const u8) void {
        if (text.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = (self.head + self.count) % max_lines;
        if (self.count == max_lines) {
            self.head = (self.head + 1) % max_lines;
        } else {
            self.count += 1;
        }
        const line = &self.lines[slot];
        line.len = @intCast(keepText(&line.text, text).len);
    }

    /// Keep butler's first words for what went wrong (the caller holds the
    /// lock, or no reader runs yet).
    fn setFailure(self: *Running, text: []const u8) void {
        if (self.failure_len > 0) return;
        const first_line = std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \r\t");
        self.failure_len = keepText(&self.failure_buffer, first_line).len;
    }

    /// One line of output, read on a reader thread: what it says, then kept.
    fn take(self: *Running, raw: []const u8) void {
        const text = std.mem.trim(u8, raw, " \r\t");
        if (text.len == 0) return;
        // A JSON line's words are JSON-escaped (`&`, `\"`).
        const from_json = text[0] == '{';
        var decoded: [max_line_len]u8 = undefined;
        switch (readLine(text)) {
            .progress => |fraction| {
                self.mutex.lockUncancelable(self.io);
                self.progress = fraction;
                self.mutex.unlock(self.io);
            },
            .build => |id| {
                self.mutex.lockUncancelable(self.io);
                self.build_id = id;
                self.mutex.unlock(self.io);
            },
            .failed => |words| {
                const shown = if (from_json) unescape(&decoded, words) else words;
                self.mutex.lockUncancelable(self.io);
                self.setFailure(shown);
                self.mutex.unlock(self.io);
                self.pushLine(shown);
            },
            .said => |words| self.pushLine(if (from_json) unescape(&decoded, words) else words),
            .link => |link| {
                const shown = if (from_json) unescape(&decoded, link) else link;
                self.mutex.lockUncancelable(self.io);
                if (self.link_len == 0) self.link_len = keepText(&self.link_buffer, shown).len;
                self.mutex.unlock(self.io);
                self.pushLine(if (from_json) shown else text);
            },
            .quiet => {},
        }
    }

    fn readerThread(self: *Running, file: std.Io.File, from_stderr: bool) void {
        var buffer: [4096]u8 = undefined;
        var reader = file.readerStreaming(self.io, &buffer);
        var line_bytes: [max_read_line]u8 = undefined;
        while (true) {
            var line: std.Io.Writer = .fixed(&line_bytes);
            var cut = false;
            const streamed = reader.interface.streamDelimiterLimit(&line, '\n', .limited(max_read_line)) catch |err| switch (err) {
                error.StreamTooLong => blk: {
                    cut = true;
                    break :blk max_read_line;
                },
                error.ReadFailed, error.WriteFailed => break,
            };
            const at_delimiter = !cut and reader.interface.bufferedLen() > 0;
            if (at_delimiter) reader.interface.toss(1);
            if (!cut and !at_delimiter and streamed == 0) break;
            self.take(line.buffered());
        }
        self.mutex.lockUncancelable(self.io);
        if (from_stderr) self.stderr_eof = true else self.stdout_eof = true;
        self.mutex.unlock(self.io);
    }

    /// Reap once both outputs closed — on the owning thread only
    /// (`ConsoleProcess.maybeReap` says why).
    fn maybeReap(self: *Running) void {
        self.mutex.lockUncancelable(self.io);
        const ready = self.status == .running and self.stdout_eof and self.stderr_eof;
        self.mutex.unlock(self.io);
        if (!ready) return;
        var code: ?u32 = null;
        if (self.child) |*child| {
            if (child.id != null) {
                const term = child.wait(self.io) catch |err| blk: {
                    log.warn("waiting for butler failed: {s}", .{@errorName(err)});
                    break :blk std.process.Child.Term{ .unknown = 0 };
                };
                code = switch (term) {
                    .exited => |exit| exit,
                    else => null,
                };
            }
        }
        self.joinReaders();
        self.mutex.lockUncancelable(self.io);
        if (self.status == .running) self.status = .exited;
        self.exit_code = code;
        self.mutex.unlock(self.io);
    }
};

/// What one line of butler's output says.
pub const Heard = union(enum) {
    /// `{"type":"progress","progress":0.42,…}`.
    progress: f32,
    /// `buildCreated`, or the `result`: the build itch.io made.
    build: u64,
    /// `{"type":"error","message":…}` or `bailing out: …`: butler's words.
    failed: []const u8,
    /// A line a person may read (a `log` message, or plain text).
    said: []const u8,
    /// A line carrying an `https://` link (the login's), and the link.
    link: []const u8,
    /// Nothing worth keeping.
    quiet,
};

/// **Read one line of butler's output** (JSON with `--json`, text without).
/// The slices point into `line`, or into static text.
pub fn readLine(line: []const u8) Heard {
    const text = std.mem.trim(u8, line, " \r\t");
    if (text.len == 0) return .quiet;
    if (text[0] == '{') {
        if (readJson(text)) |heard| return heard;
    }
    if (std.mem.startsWith(u8, text, "bailing out: ")) return .{ .failed = text["bailing out: ".len..] };
    if (findLink(text)) |link| return .{ .link = link };
    return .{ .said = text };
}

/// The first `https://…` token in `text`.
pub fn findLink(text: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, text, "https://") orelse return null;
    var end = start;
    while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != '"') end += 1;
    return text[start..end];
}

fn readJson(text: []const u8) ?Heard {
    const kind = jsonString(text, "\"type\":\"") orelse return null;
    if (std.mem.eql(u8, kind, "progress")) {
        const number = jsonNumber(text, "\"progress\":") orelse return .quiet;
        const fraction = std.fmt.parseFloat(f32, number) catch return .quiet;
        return .{ .progress = std.math.clamp(fraction, 0, 1) };
    }
    if (std.mem.eql(u8, kind, "buildCreated") or std.mem.eql(u8, kind, "result")) {
        const number = jsonNumber(text, "\"buildId\":") orelse return .quiet;
        const id = std.fmt.parseInt(u64, number, 10) catch return .quiet;
        return if (id == 0) .quiet else .{ .build = id };
    }
    if (std.mem.eql(u8, kind, "error")) return .{ .failed = jsonString(text, "\"message\":\"") orelse "butler reported an error" };
    if (std.mem.eql(u8, kind, "log")) {
        if (jsonString(text, "\"level\":\"")) |level| {
            if (std.mem.eql(u8, level, "debug")) return .quiet;
        }
        const message = jsonString(text, "\"message\":\"") orelse return .quiet;
        if (findLink(message)) |link| return .{ .link = link };
        return .{ .said = message };
    }
    if (std.mem.eql(u8, kind, "login")) {
        const link = jsonString(text, "\"uri\":\"") orelse return .quiet;
        return .{ .link = link };
    }
    return .quiet;
}

/// The raw text of a JSON string field starting right after `key` (which
/// ends in the opening quote), up to its first unescaped quote or escaped
/// newline — the first line of a message. Escapes other than `\n` are left as
/// they are: these words are for a person to read.
fn jsonString(text: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, text, key) orelse return null) + key.len;
    var end = start;
    while (end < text.len) : (end += 1) {
        if (text[end] == '"') break;
        if (text[end] == '\\' and end + 1 < text.len) {
            if (text[end + 1] == 'n') break;
            end += 1;
        }
    }
    return text[start..@min(end, text.len)];
}

/// `raw`'s JSON escapes decoded into `out` (`\"`, `\\`, `\/`, `\uXXXX`; a
/// `\n`, `\r` or `\t` becomes a space), as much as fits.
pub fn unescape(out: []u8, raw: []const u8) []const u8 {
    var at: usize = 0;
    var index: usize = 0;
    while (index < raw.len and at < out.len) {
        const byte = raw[index];
        if (byte != '\\' or index + 1 >= raw.len) {
            out[at] = byte;
            at += 1;
            index += 1;
            continue;
        }
        const escaped = raw[index + 1];
        index += 2;
        switch (escaped) {
            'n', 'r', 't' => {
                out[at] = ' ';
                at += 1;
            },
            'u' => {
                if (index + 4 > raw.len) break;
                const code = std.fmt.parseInt(u16, raw[index..][0..4], 16) catch break;
                index += 4;
                var utf8: [4]u8 = undefined;
                const length = std.unicode.utf8Encode(code, &utf8) catch continue;
                if (at + length > out.len) break;
                @memcpy(out[at..][0..length], utf8[0..length]);
                at += length;
            },
            else => {
                out[at] = escaped;
                at += 1;
            },
        }
    }
    return out[0..at];
}

/// `text` copied into `out` as valid UTF-8 — a byte that starts no valid
/// sequence becomes `?` — never cut inside a character. What the sheet draws
/// comes through here: dvui's text decoder refuses a broken sequence (a cut
/// one once panicked the `/publish` sheet).
pub fn keepText(out: []u8, text: []const u8) []const u8 {
    var at: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
        const valid = length > 0 and index + length <= text.len and
            (length == 1 or (if (std.unicode.utf8Decode(text[index..][0..length])) |_| true else |_| false));
        if (!valid) {
            if (at + 1 > out.len) break;
            out[at] = '?';
            at += 1;
            index += 1;
            continue;
        }
        if (at + length > out.len) break;
        @memcpy(out[at..][0..length], text[index..][0..length]);
        at += length;
        index += length;
    }
    return out[0..at];
}

fn jsonNumber(text: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, text, key) orelse return null) + key.len;
    var end = start;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.' or text[end] == '-' or text[end] == 'e' or text[end] == 'E' or text[end] == '+')) end += 1;
    if (end == start) return null;
    return text[start..end];
}

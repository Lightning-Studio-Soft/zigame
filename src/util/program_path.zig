//! **A program by name, from `PATH` and nowhere else** (the
//! 2026-09-26 pass).
//!
//! On Windows, `std.process.spawn` looks for a bare `argv[0]` such as `"git"`
//! in the CHILD'S WORKING DIRECTORY before `PATH` (`Io/Threaded.zig`: "the cwd
//! provided by options is in effect when choosing the executable path"), and
//! it tries every `PATHEXT` extension there — so a `git.cmd` or `git.exe` at
//! the root of a project someone cloned ran as soon as the editor asked Git
//! anything about it. On POSIX a relative `PATH` entry (`.` or an empty one)
//! does the same after the child has changed into that directory.
//!
//! `find` answers an ABSOLUTE path from the absolute `PATH` entries only, and
//! a spawn given an absolute `argv[0]` searches nothing. `childEnviron` is the
//! other half: a child that is itself a `cmd.exe` script (an npm shim such as
//! `claude.cmd`, the console card's `cmd.exe /c npm …`) goes through cmd's own
//! search, which also starts in the working directory unless
//! `NoDefaultCurrentDirectoryInExePath` is set in its environment.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const is_windows = builtin.os.tag == .windows;

/// The variable `cmd.exe` (and `NeedCurrentDirectoryForExePathW`) reads: when
/// it is set, the working directory is not searched for a program.
pub const no_cwd_variable = "NoDefaultCurrentDirectoryInExePath";

/// The extensions tried on Windows when `PATHEXT` is not set.
const default_pathext = ".COM;.EXE;.BAT;.CMD";

/// The absolute path of `name` along the process's `PATH`, or null when no
/// absolute `PATH` entry holds it. An absolute `name` is answered as itself
/// when it is a file. Caller frees.
pub fn find(allocator: Allocator, io: std.Io, name: []const u8) Allocator.Error!?[]u8 {
    var environ = readEnviron(allocator) catch return error.OutOfMemory;
    defer environ.deinit();
    return findIn(allocator, io, name, pathValue(&environ) orelse "", pathextValue(&environ));
}

/// `find` over an explicit `PATH` (and, on Windows, `PATHEXT`) value — the
/// seam the tests drive. Relative entries are skipped: they name the working
/// directory, which is exactly what this refuses to search.
pub fn findIn(allocator: Allocator, io: std.Io, name: []const u8, path_value: []const u8, pathext: ?[]const u8) Allocator.Error!?[]u8 {
    if (name.len == 0) return null;
    if (std.fs.path.isAbsolute(name)) return if (isFile(io, name)) try allocator.dupe(u8, name) else null;
    // A name with a separator is relative to the working directory: refused.
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return null;

    const separator: u8 = if (is_windows) ';' else ':';
    var dirs = std.mem.tokenizeScalar(u8, path_value, separator);
    while (dirs.next()) |raw| {
        const dir = std.mem.trim(u8, raw, " \"");
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        if (!is_windows) {
            const candidate = try std.fs.path.join(allocator, &.{ dir, name });
            if (isFile(io, candidate)) return candidate;
            allocator.free(candidate);
            continue;
        }
        // Windows: the name as given when it already has an extension, then
        // each PATHEXT extension — the order CreateProcess's callers use.
        if (std.fs.path.extension(name).len != 0) {
            const candidate = try std.fs.path.join(allocator, &.{ dir, name });
            if (isFile(io, candidate)) return candidate;
            allocator.free(candidate);
        }
        var extensions = std.mem.tokenizeScalar(u8, pathext orelse default_pathext, ';');
        while (extensions.next()) |extension| {
            if (extension.len == 0 or extension[0] != '.') continue;
            const with_extension = try std.mem.concat(allocator, u8, &.{ name, extension });
            defer allocator.free(with_extension);
            const candidate = try std.fs.path.join(allocator, &.{ dir, with_extension });
            if (isFile(io, candidate)) return candidate;
            allocator.free(candidate);
        }
    }
    return null;
}

/// The process environment with `no_cwd_variable` set, for a child that may
/// be (or may run) a `cmd.exe` script in a folder the person did not write —
/// null on other systems, where the child inherits the environment as it is
/// (until something was learned of the person's settings: `learn`).
/// Caller deinits the map.
pub fn childEnviron(allocator: Allocator) Allocator.Error!?Environ.Map {
    if (!is_windows and learned.load(.acquire) == null) return null;
    var environ = readEnviron(allocator) catch return error.OutOfMemory;
    errdefer environ.deinit();
    if (is_windows) try environ.put(no_cwd_variable, "1");
    return environ;
}

/// The process environment as library code can reach it (the PEB on Windows,
/// libc's `environ` when linked, otherwise empty) as a map, with what was
/// learned since (`learn`). Caller deinits.
pub fn readEnviron(allocator: Allocator) !Environ.Map {
    var map = try ownEnviron(allocator);
    errdefer map.deinit();
    try addLearned(&map);
    return map;
}

/// The same without what was learned: for whoever puts more of the person's own into it,
/// which `addLearnedFor` has to know.
pub fn ownEnviron(allocator: Allocator) !Environ.Map {
    const block: Environ = if (is_windows) .{ .block = .global } else if (builtin.link_libc) blk: {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        break :blk .{ .block = .{ .slice = slice } };
    } else .empty;
    return block.createMap(allocator);
}

// ─── What this process learned since it was started ─────────────────────────

/// Of the person's settings, what a program that was started now would be given.
pub const Learned = struct {
    /// The `PATH` with everything a new terminal has on it.
    path: ?[]const u8 = null,
    /// The system's proxy for https: the CLIs and their installers read a
    /// variable, a browser reads the settings.
    proxy: ?Proxy = null,
};

/// A proxy as the system's settings name it.
pub const Proxy = struct {
    /// "http://host:port".
    address: []const u8,
    /// What goes past it, in the words of `NO_PROXY` ("intranet.example,10.0.0.0/8"),
    /// `short_names` among them.
    past: []const u8 = "",
};

/// Windows' own word in `Proxy.past` for every name without a dot. `NO_PROXY` has none.
pub const short_names = "<local>";

/// Never freed once it is here: another thread may be reading it. It changes when a
/// person installs something, so a few hundred bytes a time.
var learned: std.atomic.Value(?*const Learned) = .init(null);

/// **Give every child from now on what was learned.** A null field keeps what is known.
/// The process's own environment is left alone: another thread may be copying it.
pub fn learn(news: Learned) Allocator.Error!void {
    const known: Learned = if (learned.load(.acquire)) |now| now.* else .{};
    if (same(news.path, known.path) and sameProxy(news.proxy, known.proxy)) return;
    const allocator = std.heap.page_allocator;
    const next = try allocator.create(Learned);
    next.* = .{
        .path = if (news.path) |path| try allocator.dupe(u8, path) else known.path,
        .proxy = if (news.proxy) |proxy| .{ .address = try allocator.dupe(u8, proxy.address), .past = try allocator.dupe(u8, proxy.past) } else known.proxy,
    };
    learned.store(next, .release);
}

/// **The proxy as the system's settings name it now**: null when they name none (any
/// more), so another network does not keep the last one's.
pub fn learnProxy(proxy: ?Proxy) Allocator.Error!void {
    if (proxy) |named| return learn(.{ .proxy = named });
    const known = (learned.load(.acquire) orelse return).*;
    if (known.proxy == null) return;
    const next = try std.heap.page_allocator.create(Learned);
    next.* = .{ .path = known.path };
    learned.store(next, .release);
}

/// Whether a child has to be given something its parent's environment does not have.
pub fn hasLearned() bool {
    return learned.load(.acquire) != null;
}

/// Puts what was learned into `map`, a child's environment.
pub fn addLearned(map: *Environ.Map) Allocator.Error!void {
    return addLearnedFor(map, &.{});
}

/// The same for a child that is started with `arguments` of the person's own: an address
/// may stand in one of them, as Codex's gateway does.
pub fn addLearnedFor(map: *Environ.Map, arguments: []const []const u8) Allocator.Error!void {
    const known = learned.load(.acquire) orelse return;
    if (known.path) |path| try map.put("PATH", path);
    const proxy = known.proxy orelse return;
    // What the person named there stands, whatever the settings say.
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" }) |name| if (map.get(name) != null) return;
    const allocator = map.allocator;
    const past = if (map.get("NO_PROXY") orelse map.get("no_proxy")) |theirs| try allocator.dupe(u8, theirs) else try goesPast(allocator, proxy.past, map, arguments);
    defer allocator.free(past);
    // wget reads the small letters alone, others the large ones. To Windows they are one.
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy" }) |name| try map.put(name, proxy.address);
    for ([_][]const u8{ "NO_PROXY", "no_proxy" }) |name| if (map.get(name) == null) try map.put(name, past);
}

/// `NO_PROXY` for the settings' own list. In the place of `short_names` stand the names
/// without a dot that the person's variables and `arguments` lead to, as an agent's gateway
/// in the company ("https://gateway:8443"): `NO_PROXY` has no word for all of them.
fn goesPast(allocator: Allocator, listed: []const u8, map: *const Environ.Map, arguments: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // The agents talk to the engine on this very computer.
    try out.appendSlice(allocator, "localhost,127.0.0.1,::1");
    var entries = std.mem.tokenizeScalar(u8, listed, ',');
    while (entries.next()) |entry| {
        if (!std.mem.eql(u8, entry, short_names)) {
            try out.print(allocator, ",{s}", .{entry});
            continue;
        }
        for (map.values()) |value| if (shortNameIn(value)) |name| try out.print(allocator, ",{s}", .{name});
        // "model_providers.gateway.base_url=https://gateway:8443/v1".
        for (arguments) |argument| {
            const at = std.ascii.findIgnoreCase(argument, "https://") orelse continue;
            if (shortNameIn(argument[at..])) |name| try out.print(allocator, ",{s}", .{name});
        }
    }
    return out.toOwnedSlice(allocator);
}

/// "gateway" of "https://gateway:8443/v1"; null for any other value.
fn shortNameIn(value: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(value, "https://")) return null;
    const rest = value["https://".len..];
    const name = rest[0 .. std.mem.findAny(u8, rest, ":/?#\"'") orelse rest.len];
    if (name.len == 0 or name.len > 63) return null;
    for (name) |letter| if (!std.ascii.isAlphanumeric(letter) and letter != '-' and letter != '_') return null;
    return name;
}

/// Whether `news` says nothing that is not `known`.
fn same(news: ?[]const u8, known: ?[]const u8) bool {
    const text = news orelse return true;
    return std.mem.eql(u8, text, known orelse return false);
}

fn sameProxy(news: ?Proxy, known: ?Proxy) bool {
    const named = news orelse return true;
    const old = known orelse return false;
    return std.mem.eql(u8, named.address, old.address) and std.mem.eql(u8, named.past, old.past);
}

/// Back to the environment as it is (a test's end).
pub fn forget() void {
    learned.store(null, .release);
}

// ─── A launch with no shell behind it ───────────────────────────────────────
//
// macOS gives an app opened from Finder, the Dock or Spotlight launchd's PATH
// (`finder_path`) and never reads the person's shell profile, so Homebrew,
// `/usr/local/bin` and every Node version manager are off it: a `claude` or
// `codex` installed with brew or npm is not found, and an npm one
// (`#!/usr/bin/env node`) could not start if it were. A Linux desktop-file
// launch (the AppImage's) can miss `~/.local/bin`, nvm and Linuxbrew the same
// way. `widenForLaunch`, the first thing `main` does, appends the folders of
// `launchDirs` that exist and are not on PATH yet, AFTER the person's own
// entries so nothing they set up is overridden, to the environment every
// reader here and every child sees. Git needs nothing: `/usr/bin/git` is
// Apple's shim to Xcode's or the Command Line Tools' git, on launchd's PATH.

/// The PATH launchd gives an app opened from Finder or the Dock.
pub const finder_path = "/usr/bin:/bin:/usr/sbin:/sbin";

/// The folders a person's command-line tools live in that a launch from the
/// desktop may not have on PATH, in the order they join it: the system's
/// (Homebrew, `/usr/local/bin`), then the home folder's installers (Claude
/// Code's `~/.local/bin`, npm's `~/.npm-global/bin`, Volta, Bun, and nvm's
/// numerically newest node). Empty on Windows, where Explorer passes the
/// person's own PATH. Whether each exists is `widenPathWith`'s question.
/// Caller frees with `freeDirs`.
pub fn launchDirs(allocator: Allocator, io: std.Io, home: ?[]const u8) Allocator.Error![][]u8 {
    var dirs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (dirs.items) |dir| allocator.free(dir);
        dirs.deinit(allocator);
    }
    if (is_windows) return dirs.toOwnedSlice(allocator);
    const system: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin" }
    else
        &.{ "/home/linuxbrew/.linuxbrew/bin", "/usr/local/bin" };
    for (system) |dir| {
        const owned = try allocator.dupe(u8, dir);
        errdefer allocator.free(owned);
        try dirs.append(allocator, owned);
    }
    const home_dir = home orelse return dirs.toOwnedSlice(allocator);
    if (!std.fs.path.isAbsolute(home_dir)) return dirs.toOwnedSlice(allocator);
    // …and the version managers' folders of links, which their shells put on PATH.
    for ([_][]const u8{ ".local/bin", ".npm-global/bin", ".volta/bin", ".bun/bin", ".asdf/shims", ".local/share/mise/shims", ".local/share/pnpm", "Library/pnpm" }) |rel| {
        const owned = try std.fs.path.join(allocator, &.{ home_dir, rel });
        errdefer allocator.free(owned);
        try dirs.append(allocator, owned);
    }
    if (try newestNvmBin(allocator, io, home_dir)) |nvm| {
        errdefer allocator.free(nvm);
        try dirs.append(allocator, nvm);
    }
    return dirs.toOwnedSlice(allocator);
}

pub fn freeDirs(allocator: Allocator, dirs: [][]u8) void {
    for (dirs) |dir| allocator.free(dir);
    allocator.free(dirs);
}

/// `path_value` with each of `dirs` that is an existing absolute folder and
/// not on it yet appended, in order; null when nothing was added (the PATH
/// stays exactly as given). Caller frees.
pub fn widenPathWith(allocator: Allocator, io: std.Io, path_value: []const u8, dirs: []const []const u8) Allocator.Error!?[]u8 {
    const separator: u8 = if (is_windows) ';' else ':';
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, path_value);
    var added = false;
    for (dirs) |dir| {
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        if (onPath(out.items, separator, dir) or !isDirectory(io, dir)) continue;
        if (out.items.len > 0) try out.append(allocator, separator);
        try out.appendSlice(allocator, dir);
        added = true;
    }
    if (!added) return null;
    return try out.toOwnedSlice(allocator);
}

/// A copy of the environment `block` with its `PATH` entry (or a new last
/// one) set to `path_value`. The other entries are the source's own strings;
/// only the array and the new entry are allocated.
pub fn environWithPath(allocator: Allocator, block: [:null]const ?[*:0]const u8, path_value: []const u8) Allocator.Error![:null]?[*:0]u8 {
    var path_index: ?usize = null;
    for (block, 0..) |entry, index| {
        if (std.mem.startsWith(u8, std.mem.span(entry.?), "PATH=")) {
            path_index = index;
            break;
        }
    }
    const copy = try allocator.allocSentinel(?[*:0]u8, block.len + @intFromBool(path_index == null), null);
    errdefer allocator.free(copy);
    for (block, 0..) |entry, index| copy[index] = @constCast(entry);
    const path_entry = try std.mem.concatWithSentinel(allocator, u8, &.{ "PATH=", path_value }, 0);
    copy[path_index orelse block.len] = path_entry.ptr;
    return copy;
}

/// The `std.Io.Threaded` behind `io`, or null when `io` is another kind.
pub fn threadedOf(io: std.Io) ?*std.Io.Threaded {
    const reference = std.Options.debug_threaded_io orelse return null;
    if (io.vtable != reference.io().vtable) return null;
    return @ptrCast(@alignCast(io.userdata orelse return null));
}

/// Once, the first thing `main` does: widen PATH with `launchDirs` for this
/// process and every child. Best effort: a failure leaves the launch with the
/// PATH it was given. A no-op on Windows and without libc.
pub fn widenForLaunch(init: std.process.Init) void {
    if (comptime is_windows or !builtin.link_libc) return;
    widenProcess(init) catch {};
}

fn widenProcess(init: std.process.Init) Allocator.Error!void {
    // Lives as long as the process: std's Threaded instances and libc keep
    // pointing into it after `main` returns.
    const allocator = std.heap.page_allocator;
    const dirs = try launchDirs(allocator, init.io, init.environ_map.get("HOME"));
    defer freeDirs(allocator, dirs);
    const widened = (try widenPathWith(allocator, init.io, init.environ_map.get("PATH") orelse "", dirs)) orelse return;
    const block = try environWithPath(allocator, init.minimal.environ.block.slice, widened);
    // libc's environment: what `readEnviron`, discover and the agent sessions
    // read (and copy for a child they give an environment of their own).
    const value = try allocator.dupeSentinel(u8, widened, 0);
    if (setenv("PATH", value, 1) != 0) return;
    try init.environ_map.put("PATH", widened);
    // std's: a spawn that passes no environment builds the child's from its
    // Threaded's block, and `blocking_io.inheritProcessEnviron` hands every
    // private Threaded the global one's.
    const environ: Environ = .{ .block = .{ .slice = block } };
    if (std.Options.debug_threaded_io) |global| replaceEnviron(global, environ);
    if (threadedOf(init.io)) |threaded| replaceEnviron(threaded, environ);
}

/// **The PATH a new terminal would have**, for this process's lookups and every child
/// from now on (`learn`): an installer changes the person's settings, and a program that
/// is open keeps the PATH it was started with. Windows only, where the settings can be
/// read; the other systems keep them in shell files, and `launchDirs` knows the usual
/// folders. Never in a test: the settings are not its own.
pub fn adoptTerminalPath(allocator: Allocator, io: std.Io) void {
    if (comptime !is_windows or builtin.is_test) return;
    var environ = readEnviron(allocator) catch return;
    defer environ.deinit();
    const now = environ.get("PATH") orelse "";
    var path: ?[]u8 = null;
    defer if (path) |text| allocator.free(text);
    for ([_]settings.Key{ .machine, .person }) |key| {
        const text = settings.readPath(allocator, key) orelse continue;
        defer allocator.free(text);
        const wider = joinPath(allocator, io, path orelse now, text) catch return orelse continue;
        if (path) |old| allocator.free(old);
        path = wider;
    }
    if (path) |wide| learn(.{ .path = wide }) catch {}; // no memory: the PATH stays as it is
}

/// `now` with each folder of `settled` that is there and not on it yet, or null when
/// that adds nothing. Caller frees.
pub fn joinPath(allocator: Allocator, io: std.Io, now: []const u8, settled: []const u8) Allocator.Error!?[]u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(allocator);
    var entries = std.mem.splitScalar(u8, settled, if (is_windows) ';' else ':');
    while (entries.next()) |entry| try dirs.append(allocator, std.mem.trim(u8, entry, " \t\""));
    return widenPathWith(allocator, io, now, dirs.items);
}

/// Where Windows keeps the PATH that every new program gets.
const settings = struct {
    const Key = enum { machine, person };

    /// The value with its `%NAMES%` filled in, or null without one.
    fn readPath(allocator: Allocator, key: Key) ?[]u8 {
        const root: usize = switch (key) {
            .machine => 0x80000002, // HKEY_LOCAL_MACHINE
            .person => 0x80000001, // HKEY_CURRENT_USER
        };
        const folder = switch (key) {
            .machine => std.unicode.utf8ToUtf16LeStringLiteral("SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment"),
            .person => std.unicode.utf8ToUtf16LeStringLiteral("Environment"),
        };
        const name = std.unicode.utf8ToUtf16LeStringLiteral("Path");
        // A PATH is at most 32,767 letters; a longer one is not ours to cut.
        const wide = allocator.alloc(u16, 32 * 1024) catch return null;
        defer allocator.free(wide);
        var bytes: u32 = @intCast(wide.len * 2);
        const any_text = 0x2 | 0x4; // RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ
        if (RegGetValueW(root, folder, name, any_text, null, wide.ptr, &bytes) != 0) return null;
        const letters = bytes / 2;
        return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.trimEnd(u16, wide[0..letters], &.{0})) catch null;
    }

    extern "advapi32" fn RegGetValueW(root: usize, folder: [*:0]const u16, name: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: *u32) callconv(.winapi) c_long;
};

fn replaceEnviron(threaded: *std.Io.Threaded, environ: Environ) void {
    threaded.environ = .{ .process_environ = environ };
    threaded.environ_initialized = environ.block.isEmpty();
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// nvm's `~/.nvm/versions/node/v<major>.<minor>.<patch>/bin` with the highest
/// version, compared numerically; null without one.
fn newestNvmBin(allocator: Allocator, io: std.Io, home: []const u8) Allocator.Error!?[]u8 {
    const versions = try std.fs.path.join(allocator, &.{ home, ".nvm", "versions", "node" });
    defer allocator.free(versions);
    var dir = std.Io.Dir.openDirAbsolute(io, versions, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?[3]u32 = null;
    var best_name: [32]u8 = undefined;
    var best_len: usize = 0;
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory or entry.name.len > best_name.len) continue;
        if (entry.name.len < 2 or entry.name[0] != 'v') continue;
        const version = parseVersion(entry.name[1..]) orelse continue;
        if (best) |current| if (!versionLess(current, version)) continue;
        best = version;
        @memcpy(best_name[0..entry.name.len], entry.name);
        best_len = entry.name.len;
    }
    if (best == null) return null;
    return try std.fs.path.join(allocator, &.{ versions, best_name[0..best_len], "bin" });
}

/// Exactly `major.minor.patch`, all numeric.
fn parseVersion(text: []const u8) ?[3]u32 {
    var parts: [3]u32 = undefined;
    var iterator = std.mem.splitScalar(u8, text, '.');
    for (&parts) |*part| part.* = std.fmt.parseInt(u32, iterator.next() orelse return null, 10) catch return null;
    if (iterator.next() != null) return null;
    return parts;
}

fn versionLess(lhs: [3]u32, rhs: [3]u32) bool {
    for (lhs, rhs) |left, right| if (left != right) return left < right;
    return false;
}

/// Whether `dir` is one of `path_value`'s entries (a trailing slash aside).
fn onPath(path_value: []const u8, separator: u8, dir: []const u8) bool {
    const wanted = std.mem.trimEnd(u8, dir, "/\\");
    var entries = std.mem.tokenizeScalar(u8, path_value, separator);
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, entry, "/\\"), wanted)) return true;
    }
    return false;
}

fn isDirectory(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn pathValue(environ: *const Environ.Map) ?[]const u8 {
    return environ.get("PATH") orelse environ.get("Path");
}

fn pathextValue(environ: *const Environ.Map) ?[]const u8 {
    if (!is_windows) return null;
    return environ.get("PATHEXT");
}

fn isFile(io: std.Io, path: []const u8) bool {
    if (is_windows) return opensAsFile(path);
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// Windows: whether `path` (absolute) opens as something other than a
/// folder, links followed: the open `statFile` makes, asked of the kernel
/// here because every failure only means "not in this folder". The pinned
/// std answers a status it has no name for with a stack trace in a Debug
/// build, and a `PATH` folder can give one: 0xC00004BC, "the path cannot be
/// traversed because it contains an untrusted mount point" (a junction on
/// the way that Windows will not follow for this process).
fn opensAsFile(path: []const u8) bool {
    const windows = std.os.windows;
    const path_w = std.Io.Threaded.sliceToPrefixedFileW(null, path, .{}) catch return false;
    var handle: windows.HANDLE = undefined;
    var io_status: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtCreateFile(
        &handle,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .GENERIC = .{ .READ = true } },
        &.{ .RootDirectory = null, .ObjectName = @constCast(&windows.UNICODE_STRING.init(path_w.span())) },
        &io_status,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT, .NON_DIRECTORY_FILE = true },
        null,
        0,
    );
    if (status != .SUCCESS) return false;
    windows.CloseHandle(handle);
    return true;
}

test {
    _ = @import("program_path_tests.zig");
}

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
/// null on other systems, where the child inherits the environment as it is.
/// Caller deinits the map.
pub fn childEnviron(allocator: Allocator) Allocator.Error!?Environ.Map {
    if (!is_windows) return null;
    var environ = readEnviron(allocator) catch return error.OutOfMemory;
    errdefer environ.deinit();
    try environ.put(no_cwd_variable, "1");
    return environ;
}

/// The process environment as library code can reach it (the PEB on Windows,
/// libc's `environ` when linked, otherwise empty) as a map. Caller deinits.
pub fn readEnviron(allocator: Allocator) !Environ.Map {
    const block: Environ = if (is_windows) .{ .block = .global } else if (builtin.link_libc) blk: {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        break :blk .{ .block = .{ .slice = slice } };
    } else .empty;
    return block.createMap(allocator);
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
    for ([_][]const u8{ ".local/bin", ".npm-global/bin", ".volta/bin", ".bun/bin" }) |rel| {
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

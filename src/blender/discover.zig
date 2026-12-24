//! **Finding Blender** (docs/ASSETS.md →
//! "The art pipeline"): where a Blender may be on this machine, and which one
//! it is. Nothing here runs anything but `blender --version`.
//!
//! Search order (first hit wins), each a place a person could have put it:
//!
//! 1. `ZIGAME_BLENDER` (`Env.explicit`), an absolute path to the executable;
//! 2. `blender` on `PATH` — absolute entries only, never the working
//!    directory (`util/program_path.zig`);
//! 3. zigame's per-user tools folder, `<tools>/blender/` — what
//!    `setup_blender` installs into (`install.zig`);
//! 4. Windows: `%ProgramFiles%\Blender Foundation\Blender <X.Y>\blender.exe`,
//!    the newest version folder first; Steam's
//!    `steamapps\common\Blender\blender.exe`;
//! 5. macOS: `/Applications/Blender.app/Contents/MacOS/Blender`;
//! 6. Linux: `/snap/bin/blender`, then the Flatpak export
//!    (`org.blender.Blender` under the user's or the system's `exports/bin`).
//!
//! The version is what `blender --version` prints on its first line
//! (`Blender 5.2.2`), parsed by `parseVersion`; a Blender that does not answer
//! in `version_budget_ms` is found with no version. Where nothing may be started,
//! `seriesOf` reads the first two numbers off its folders.
const std = @import("std");
const builtin = @import("builtin");
const program_path = @import("../util/program_path.zig");
const child_run = @import("../util/child_run.zig");
const butler_install = @import("../package/butler_install.zig");
const api = @import("../ops/api.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.blender);

const is_windows = builtin.os.tag == .windows;

/// The environment variable that names a Blender outright.
pub const explicit_variable = "ZIGAME_BLENDER";

/// The folder under zigame's per-user tools folder an install goes to.
pub const install_dir_name = "blender";

/// How long `blender --version` may take (a cold start reads its Python).
pub const version_budget_ms: u32 = 20_000;

/// What locates Blender. Null fields are unset; a test hands in a sandbox.
pub const Env = struct {
    /// `PATH`, in the platform's separator convention.
    path: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME`.
    home: ?[]const u8 = null,
    /// `APPDATA` (Windows): Blender's user scripts live under it, and so does
    /// zigame's own config (the add-on's session file).
    app_data: ?[]const u8 = null,
    /// `LOCALAPPDATA` (Windows): where zigame's tools folder derives from.
    local_app_data: ?[]const u8 = null,
    /// `XDG_CONFIG_HOME` (Linux): Blender's user scripts, zigame's config.
    xdg_config_home: ?[]const u8 = null,
    /// `XDG_DATA_HOME` (Linux): zigame's tools folder.
    xdg_data_home: ?[]const u8 = null,
    /// `ProgramFiles` (Windows).
    program_files: ?[]const u8 = null,
    /// `ProgramFiles(x86)` (Windows): where Steam usually is.
    program_files_x86: ?[]const u8 = null,
    /// `ZIGAME_BLENDER`.
    explicit: ?[]const u8 = null,
    /// zigame's per-user tools folder (`butler_install.toolsDirWith`).
    tools_dir: ?[]const u8 = null,
    /// The root the machine-wide installs are under (`/Applications`,
    /// `/snap/bin`, the system flatpak): `/` from `ProcessEnv`, none in an
    /// `Env` a test builds. Without it a sandbox could not be empty on a
    /// machine with Blender installed — the Mac running the suite found
    /// `/Applications/Blender.app` from "an empty sandbox" (2026-11-11).
    system_root: ?[]const u8 = null,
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
            .path = self.map.get("PATH") orelse self.map.get("Path"),
            .home = self.map.get(if (is_windows) "USERPROFILE" else "HOME"),
            .app_data = self.map.get("APPDATA"),
            .local_app_data = self.map.get("LOCALAPPDATA"),
            .xdg_config_home = self.map.get("XDG_CONFIG_HOME"),
            .xdg_data_home = self.map.get("XDG_DATA_HOME"),
            .program_files = self.map.get("ProgramFiles") orelse self.map.get("PROGRAMFILES"),
            .program_files_x86 = self.map.get("ProgramFiles(x86)") orelse self.map.get("PROGRAMFILES(X86)"),
            .explicit = self.map.get(explicit_variable),
            .tools_dir = self.tools_dir,
            .system_root = "/",
        };
    }
};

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

/// A Blender version, `major.minor.patch`.
pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// `major.minor` — the folder Blender keeps its user scripts under.
    pub fn series(self: Version, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{d}.{d}", .{ self.major, self.minor }) catch buffer[0..0];
    }

    /// `major.minor.patch`.
    pub fn text(self: Version, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ self.major, self.minor, self.patch }) catch buffer[0..0];
    }

    pub fn order(left: Version, right: Version) std.math.Order {
        if (left.major != right.major) return std.math.order(left.major, right.major);
        if (left.minor != right.minor) return std.math.order(left.minor, right.minor);
        return std.math.order(left.patch, right.patch);
    }
};

/// `Blender 5.2.2` (the first line of `blender --version`, or a folder name
/// such as `Blender 4.5`) → the version; null for anything else. A missing
/// patch is 0; a suffix after the numbers (` LTS`, ` Alpha`) is ignored.
pub fn parseVersion(text: []const u8) ?Version {
    var rest = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(rest, "blender")) rest = std.mem.trimStart(u8, rest["blender".len..], " \t");
    if (rest.len == 0 or !std.ascii.isDigit(rest[0])) return null;
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) : (end += 1) {}
    var parts = std.mem.splitScalar(u8, rest[0..end], '.');
    const major = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const patch_text = parts.next() orelse "0";
    const patch = if (patch_text.len == 0) 0 else std.fmt.parseInt(u32, patch_text, 10) catch return null;
    if (parts.next() != null) return null;
    return .{ .major = major, .minor = minor, .patch = patch };
}

/// A Blender that was found. `path` is owned.
pub const Found = struct {
    path: []u8,
    source: api.BlenderSource,

    pub fn deinit(self: *Found, allocator: Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

/// The executable names looked for in a folder: Blender's own, then — only
/// ever in a test, whose fake is a script — the script forms.
pub const candidate_names: []const []const u8 = if (is_windows) &.{ "blender.exe", "blender.cmd", "blender.bat" } else &.{"blender"};

/// **Find Blender** in the order the file comment gives. Caller frees.
pub fn find(allocator: Allocator, io: std.Io, env: Env) error{OutOfMemory}!?Found {
    if (nonEmpty(env.explicit)) |explicit| {
        if (std.fs.path.isAbsolute(explicit) and isFile(io, explicit)) return .{ .path = try allocator.dupe(u8, explicit), .source = .explicit };
        log.warn("{s} names {s}, which is not a file", .{ explicit_variable, explicit });
    }
    if (try program_path.findIn(allocator, io, "blender", env.path orelse "", null)) |on_path| return .{ .path = on_path, .source = .path };
    if (nonEmpty(env.tools_dir)) |tools| {
        const folder = try installDir(allocator, tools);
        defer allocator.free(folder);
        if (try inFolder(allocator, io, folder)) |path| return .{ .path = path, .source = .zigame_tools };
    }
    switch (builtin.os.tag) {
        .windows => {
            if (try newestUnderProgramFiles(allocator, io, env.program_files)) |path| return .{ .path = path, .source = .program_files };
            for ([_]?[]const u8{ env.program_files_x86, env.program_files }) |maybe| {
                const base = nonEmpty(maybe) orelse continue;
                const steam = try std.fs.path.join(allocator, &.{ base, "Steam", "steamapps", "common", "Blender", "blender.exe" });
                if (isFile(io, steam)) return .{ .path = steam, .source = .steam };
                allocator.free(steam);
            }
        },
        .macos => {
            if (nonEmpty(env.system_root)) |root| {
                const app = try std.fs.path.join(allocator, &.{ root, "Applications", "Blender.app", "Contents", "MacOS", "Blender" });
                if (isFile(io, app)) return .{ .path = app, .source = .applications };
                allocator.free(app);
            }
            if (nonEmpty(env.home)) |home| {
                const user_app = try std.fs.path.join(allocator, &.{ home, "Applications", "Blender.app", "Contents", "MacOS", "Blender" });
                if (isFile(io, user_app)) return .{ .path = user_app, .source = .applications };
                allocator.free(user_app);
            }
        },
        else => {
            if (nonEmpty(env.system_root)) |root| {
                const snap = try std.fs.path.join(allocator, &.{ root, "snap", "bin", "blender" });
                if (isFile(io, snap)) return .{ .path = snap, .source = .snap };
                allocator.free(snap);
            }
            if (nonEmpty(env.home)) |home| {
                const user_flatpak = try std.fs.path.join(allocator, &.{ home, ".local", "share", "flatpak", "exports", "bin", "org.blender.Blender" });
                if (isFile(io, user_flatpak)) return .{ .path = user_flatpak, .source = .flatpak };
                allocator.free(user_flatpak);
            }
            if (nonEmpty(env.system_root)) |root| {
                const system_flatpak = try std.fs.path.join(allocator, &.{ root, "var", "lib", "flatpak", "exports", "bin", "org.blender.Blender" });
                if (isFile(io, system_flatpak)) return .{ .path = system_flatpak, .source = .flatpak };
                allocator.free(system_flatpak);
            }
        },
    }
    return null;
}

/// **The version of the Blender at `executable`, without starting it**
/// (`readVersion` does, which takes seconds): every Blender keeps its scripts in a
/// folder named by its series, "4.5", which is beside it, in its app's Resources on a
/// Mac, or under share/blender where a Linux system installed it. The patch is 0.
/// Null for one that hides the folder (a snap, a Flatpak).
pub fn seriesOf(allocator: Allocator, io: std.Io, executable: []const u8) error{OutOfMemory}!?Version {
    // A link on PATH leads to where it is.
    const real: ?[:0]u8 = Dir.cwd().realPathFileAlloc(io, executable, allocator) catch null;
    defer if (real) |path| allocator.free(path);
    const folder = std.fs.path.dirname(real orelse executable) orelse return null;
    for ([_][]const []const u8{ &.{folder}, &.{ folder, "..", "Resources" }, &.{ folder, "..", "share", "blender" } }) |parts| {
        const place = try std.fs.path.join(allocator, parts);
        defer allocator.free(place);
        if (newestSeriesIn(io, place)) |version| return version;
    }
    return null;
}

/// The newest `<major>.<minor>` folder in `place` that has Blender's scripts in it.
fn newestSeriesIn(io: std.Io, place: []const u8) ?Version {
    var dir = Dir.cwd().openDir(io, place, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?Version = null;
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.name.len == 0 or !std.ascii.isDigit(entry.name[0]) or std.mem.count(u8, entry.name, ".") != 1) continue;
        const version = parseVersion(entry.name) orelse continue;
        if (best) |current| if (version.order(current) != .gt) continue;
        var buffer: [64]u8 = undefined;
        const scripts = std.fmt.bufPrint(&buffer, "{s}/scripts", .{entry.name}) catch continue;
        dir.access(io, scripts, .{}) catch continue;
        best = version;
    }
    return best;
}

/// `<tools>/blender`. Caller frees.
pub fn installDir(allocator: Allocator, tools_dir: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.join(allocator, &.{ tools_dir, install_dir_name });
}

/// The Blender executable in `folder` (one of `candidate_names`), or null.
pub fn inFolder(allocator: Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!?[]u8 {
    for (candidate_names) |name| {
        const candidate = try std.fs.path.join(allocator, &.{ folder, name });
        if (isFile(io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

/// `<ProgramFiles>\Blender Foundation\Blender <X.Y>\blender.exe`, the newest
/// version folder that holds one. Caller frees.
fn newestUnderProgramFiles(allocator: Allocator, io: std.Io, program_files: ?[]const u8) error{OutOfMemory}!?[]u8 {
    const base = nonEmpty(program_files) orelse return null;
    const foundation = try std.fs.path.join(allocator, &.{ base, "Blender Foundation" });
    defer allocator.free(foundation);
    var dir = Dir.cwd().openDir(io, foundation, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?Version = null;
    var best_name: [128]u8 = undefined;
    var best_len: usize = 0;
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const version = parseVersion(entry.name) orelse continue;
        if (best) |current| {
            if (version.order(current) != .gt) continue;
        }
        if (entry.name.len > best_name.len) continue;
        @memcpy(best_name[0..entry.name.len], entry.name);
        best_len = entry.name.len;
        best = version;
    }
    if (best == null) return null;
    const candidate = try std.fs.path.join(allocator, &.{ foundation, best_name[0..best_len], "blender.exe" });
    if (isFile(io, candidate)) return candidate;
    allocator.free(candidate);
    return null;
}

/// `blender --version`'s first line, parsed; null when it does not run, does
/// not answer in `version_budget_ms`, or prints something else.
pub fn readVersion(allocator: Allocator, io: std.Io, executable: []const u8) ?Version {
    return readVersionWithin(allocator, io, executable, version_budget_ms);
}

/// `readVersion` with another time limit.
pub fn readVersionWithin(allocator: Allocator, io: std.Io, executable: []const u8, budget_ms: u32) ?Version {
    var environ = program_path.childEnviron(allocator) catch null;
    defer if (environ) |*map| map.deinit();
    const result = child_run.runScript(allocator, io, .{
        .argv = &.{ executable, "--version" },
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = true,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(budget_ms), .clock = .awake } },
    }, null) catch |err| {
        log.warn("{s} --version did not run ({s})", .{ executable, @errorName(err) });
        return null;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        if (parseVersion(line)) |version| return version;
    }
    log.warn("{s} --version printed no version: {s}", .{ executable, std.mem.trim(u8, result.stdout, " \r\n") });
    return null;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// Whether `path` is a file (a folder called `blender` is not Blender).
pub fn isFile(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

test {
    _ = @import("discover_tests.zig");
}

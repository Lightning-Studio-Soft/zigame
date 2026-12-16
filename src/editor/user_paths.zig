//! Per-user locations the editor writes **outside** any project: the config
//! directory that holds the recent-projects list, and the folder new projects
//! are created in by default. Documented in `docs/PROJECT_FORMAT.md` →
//! "Per-user files".
//!
//! | What | Windows | elsewhere |
//! | --- | --- | --- |
//! | config directory | `%APPDATA%\zigame` | `$XDG_CONFIG_HOME/zigame`, else `~/.config/zigame` |
//! | default new-project folder | `%USERPROFILE%\zigame` | `~/zigame` |
//!
//! Every resolver has a `*With` variant that takes the environment explicitly,
//! so tests never touch the real home directory (the convention
//! `agent/discover.zig` uses). `null` means "this machine does not say where",
//! never an error: the caller falls back to defaults.
//!
//! Note the editor's own `editor.json` lives elsewhere — `settings.zig` uses
//! SDL's `getPrefPath` (`%APPDATA%\zigame\zigame\`). The recent list is
//! deliberately one level up so a human can find it.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// Directory name under the platform's config root, and the folder new projects
/// go into by default.
pub const app_dir_name = "zigame";

/// The environment these resolvers read. `null` fields are treated as unset.
pub const Env = struct {
    /// `APPDATA` (Windows).
    app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (POSIX).
    home: ?[]const u8 = null,
    /// `XDG_CONFIG_HOME` (POSIX).
    xdg_config_home: ?[]const u8 = null,
};

/// The process environment as library code can reach it: the PEB on Windows,
/// libc's `environ` when linked, otherwise empty. (Mirrors the private helper in
/// `agent/discover.zig`; Zig master keeps the real environment in
/// `std.process.Init`, which only the binary holds.)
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

/// Read the variables the resolvers need. The map owns the strings; free it with
/// `map.deinit()` and keep it alive while the `Env` is used.
pub fn readEnv(allocator: Allocator) ?std.process.Environ.Map {
    return processEnviron().createMap(allocator) catch null;
}

/// The `Env` view of an environment map from `readEnv`.
pub fn envFromMap(map: *const std.process.Environ.Map) Env {
    return .{
        .app_data = map.get("APPDATA"),
        .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_config_home = map.get("XDG_CONFIG_HOME"),
    };
}

/// `%APPDATA%\zigame` / `$XDG_CONFIG_HOME/zigame` / `~/.config/zigame`, or null
/// when the environment names no home at all. Caller frees.
pub fn configDirWith(allocator: Allocator, env: Env) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.app_data)) |app_data| return join(allocator, &.{ app_data, app_dir_name });
        if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, "AppData", "Roaming", app_dir_name });
        return null;
    }
    if (nonEmpty(env.xdg_config_home)) |xdg| return join(allocator, &.{ xdg, app_dir_name });
    if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, ".config", app_dir_name });
    return null;
}

/// The folder `New project` starts in: `%USERPROFILE%\zigame` / `~/zigame`.
/// Created on demand, not here. Caller frees.
pub fn projectsDirWith(allocator: Allocator, env: Env) ?[]u8 {
    const home = nonEmpty(env.home) orelse return null;
    return join(allocator, &.{ home, app_dir_name });
}

/// `configDirWith` for the running process. Caller frees.
pub fn configDir(allocator: Allocator) ?[]u8 {
    var map = readEnv(allocator) orelse return null;
    defer map.deinit();
    return configDirWith(allocator, envFromMap(&map));
}

/// `projectsDirWith` for the running process. Caller frees.
pub fn projectsDir(allocator: Allocator) ?[]u8 {
    var map = readEnv(allocator) orelse return null;
    defer map.deinit();
    return projectsDirWith(allocator, envFromMap(&map));
}

/// The user's home directory, for `~` expansion. Caller frees.
pub fn homeDir(allocator: Allocator) ?[]u8 {
    var map = readEnv(allocator) orelse return null;
    defer map.deinit();
    const home = nonEmpty(envFromMap(&map).home) orelse return null;
    return allocator.dupe(u8, home) catch null;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn join(allocator: Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}

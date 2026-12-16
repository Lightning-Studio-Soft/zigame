//! **Where a save goes** (docs/PACKAGING.md → "A shipped game is read-only",
//! docs/PROJECT_FORMAT.md → "Saves").
//!
//! Two answers, and which one applies is decided by one fact:
//!
//! | the project is… | saves land in |
//! | --- | --- |
//! | writable (the editor, `zigame run` on a project you have) | `<project>/saves/<slot>.json` |
//! | read-only (a packaged game: `side_files = false`) | the per-user data directory |
//!
//! The second is not a preference, it is the rule a shipped game must obey: a
//! bundle must not change itself, or a signed install, a read-only medium and
//! a checksum all break. `Project.writeFile` already refuses on a read-only
//! project, so the launcher path has nowhere else to go.
//!
//! | | Windows | elsewhere |
//! | --- | --- | --- |
//! | data directory | `%APPDATA%\zigame\saves\<project>` | `$XDG_DATA_HOME/zigame/saves/<project>`, else `~/.local/share/zigame/saves/<project>` |
//!
//! The project's own name is the folder, slugged, so two games do not share a
//! slot list. Every resolver has a `*With` variant taking the environment
//! explicitly, so a test never touches the real home directory (the convention
//! `editor/user_paths.zig` and `agent/discover.zig` both use).
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// Directory name under the platform's data root.
pub const app_dir_name = "zigame";

/// Longest project folder name a slug is cut to.
pub const max_slug_len: usize = 48;

/// The environment these resolvers read. `null` fields are treated as unset.
pub const Env = struct {
    /// `APPDATA` (Windows).
    app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (POSIX).
    home: ?[]const u8 = null,
    /// `XDG_DATA_HOME` (POSIX).
    xdg_data_home: ?[]const u8 = null,
};

/// The process environment as library code can reach it: the PEB on Windows,
/// libc's `environ` when linked, otherwise empty. (Mirrors the private helper
/// in `editor/user_paths.zig`; Zig master keeps the real environment in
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

/// Read the variables the resolvers need. The map owns the strings; free it
/// with `map.deinit()` and keep it alive while the `Env` is used.
pub fn readEnv(allocator: Allocator) ?std.process.Environ.Map {
    return processEnviron().createMap(allocator) catch null;
}

/// The `Env` view of an environment map from `readEnv`.
pub fn envFromMap(map: *const std.process.Environ.Map) Env {
    return .{
        .app_data = map.get("APPDATA"),
        .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_data_home = map.get("XDG_DATA_HOME"),
    };
}

/// `%APPDATA%\zigame` / `$XDG_DATA_HOME/zigame` / `~/.local/share/zigame`, or
/// null when the environment names no home at all. Caller frees.
pub fn dataDirWith(allocator: Allocator, env: Env) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.app_data)) |app_data| return join(allocator, &.{ app_data, app_dir_name });
        if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, "AppData", "Roaming", app_dir_name });
        return null;
    }
    if (nonEmpty(env.xdg_data_home)) |xdg| return join(allocator, &.{ xdg, app_dir_name });
    if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, ".local", "share", app_dir_name });
    return null;
}

/// The per-user save folder for a game called `project_name`. Caller frees.
pub fn saveDirWith(allocator: Allocator, env: Env, project_name: []const u8) ?[]u8 {
    const data = dataDirWith(allocator, env) orelse return null;
    defer allocator.free(data);
    var slug_buffer: [max_slug_len]u8 = undefined;
    const folder = slug(&slug_buffer, project_name);
    return join(allocator, &.{ data, "saves", folder });
}

/// Where a web game's saves live (docs/WEB.md -> "Saves"): the page
/// preopens a directory at this WASI path and decides what backs it (the
/// origin's storage, or nothing and the saves last as long as the tab).
pub const web_saves_root = "/saves";

/// A web game's save folder: `/saves/<slug>`, beside no one else's. Always
/// with `/`: it is a WASI path whatever machine built or tests it.
pub fn webSaveDir(allocator: Allocator, project_name: []const u8) ?[]u8 {
    var slug_buffer: [max_slug_len]u8 = undefined;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ web_saves_root, slug(&slug_buffer, project_name) }) catch null;
}

/// The per-user save folder, reading the real environment. Caller frees.
/// A browser has no home directory and no environment (WASI): there the
/// answer is `webSaveDir`.
pub fn saveDir(allocator: Allocator, project_name: []const u8) ?[]u8 {
    if (comptime builtin.os.tag == .wasi) return webSaveDir(allocator, project_name);
    var map = readEnv(allocator) orelse return null;
    defer map.deinit();
    const env = envFromMap(&map);
    return saveDirWith(allocator, env, project_name);
}

/// A file-system-safe folder name for a project: lower case, letters, digits,
/// `-` and `_`, everything else a `-`, never empty.
pub fn slug(buffer: []u8, name: []const u8) []const u8 {
    var length: usize = 0;
    var last_dash = false;
    for (name) |byte| {
        if (length == buffer.len) break;
        const lower = std.ascii.toLower(byte);
        if (std.ascii.isAlphanumeric(lower) or lower == '_') {
            buffer[length] = lower;
            length += 1;
            last_dash = false;
        } else if (!last_dash and length != 0) {
            buffer[length] = '-';
            length += 1;
            last_dash = true;
        }
    }
    while (length > 0 and buffer[length - 1] == '-') length -= 1;
    if (length == 0) {
        const fallback = "game";
        @memcpy(buffer[0..fallback.len], fallback);
        return buffer[0..fallback.len];
    }
    return buffer[0..length];
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn join(allocator: Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}

test "a project name becomes a boring folder name" {
    var buffer: [max_slug_len]u8 = undefined;
    try std.testing.expectEqualStrings("my-game", slug(&buffer, "My Game"));
    try std.testing.expectEqualStrings("a_b-c", slug(&buffer, "a_b  ///c"));
    try std.testing.expectEqualStrings("game", slug(&buffer, "***"));
    try std.testing.expectEqualStrings("game", slug(&buffer, ""));
    const long: [200]u8 = @splat('x');
    try std.testing.expect(slug(&buffer, &long).len == max_slug_len);
}

test "the data directory follows the platform, and says null when nothing does" {
    const allocator = std.testing.allocator;
    if (is_windows) {
        const path = dataDirWith(allocator, .{ .app_data = "C:\\Users\\x\\AppData\\Roaming" }).?;
        defer allocator.free(path);
        try std.testing.expect(std.mem.endsWith(u8, path, "zigame"));
        const from_home = dataDirWith(allocator, .{ .home = "C:\\Users\\x" }).?;
        defer allocator.free(from_home);
        try std.testing.expect(std.mem.indexOf(u8, from_home, "Roaming") != null);
    } else {
        const path = dataDirWith(allocator, .{ .xdg_data_home = "/home/x/.local/share" }).?;
        defer allocator.free(path);
        try std.testing.expectEqualStrings("/home/x/.local/share/zigame", path);
        const from_home = dataDirWith(allocator, .{ .home = "/home/x" }).?;
        defer allocator.free(from_home);
        try std.testing.expectEqualStrings("/home/x/.local/share/zigame", from_home);
    }
    try std.testing.expect(dataDirWith(allocator, .{}) == null);
    try std.testing.expect(saveDirWith(allocator, .{}, "My Game") == null);
}

test "a packaged game's saves are keyed by the project, not shared" {
    const allocator = std.testing.allocator;
    const env: Env = if (is_windows)
        .{ .app_data = "C:\\Roaming" }
    else
        .{ .xdg_data_home = "/data" };
    const first = saveDirWith(allocator, env, "My Game").?;
    defer allocator.free(first);
    const second = saveDirWith(allocator, env, "Other Game").?;
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.indexOf(u8, first, "saves") != null);
    try std.testing.expect(std.mem.endsWith(u8, first, "my-game"));
}

test "a web game saves under the page's /saves preopen, one folder per game" {
    const allocator = std.testing.allocator;
    const path = webSaveDir(allocator, "My Game").?;
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/saves/my-game", path);
    // On the browser's target that IS the save folder: there is no home to
    // find, and without this a shipped web game could not save at all (and
    // its title screen's slot picker logged the failure every frame).
    if (builtin.os.tag != .wasi) return;
    const real = saveDir(allocator, "My Game") orelse return error.TestUnexpectedResult;
    defer allocator.free(real);
    try std.testing.expectEqualStrings(path, real);
}

//! **zigame's Blender add-on, installed**: where Blender keeps
//! a user's scripts for one `major.minor`, and the two files zigame writes
//! there on setup — the add-on package (`addons/zigame/__init__.py` and its
//! `lib.py`, `scripts/*.py` embedded in the engine) and a startup script
//! (`startup/zigame_startup.py`) that enables it when Blender starts, so a
//! window the person opens themselves is driven the same as one zigame opens.
//!
//! Blender's user scripts folder (the `SCRIPTS` user resource):
//!
//! ```
//! %APPDATA%\Blender Foundation\Blender\<X.Y>\scripts\               (Windows)
//! ~/Library/Application Support/Blender/<X.Y>/scripts/              (macOS)
//! $XDG_CONFIG_HOME/blender/<X.Y>/scripts/  (else ~/.config/blender/…) (Linux)
//! ```
//!
//! `isInstalled` compares bytes, so an engine that ships a newer add-on sees
//! the old one as "not installed" and the setup card offers to update it.
const std = @import("std");
const builtin = @import("builtin");
const scripts = @import("scripts.zig");
const discover = @import("discover.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.blender);

/// The add-on's Python module (its folder under `addons/`).
pub const module_name = "zigame";
/// The startup script that enables the add-on.
pub const startup_file = "zigame_startup.py";

/// Blender's user scripts folder for `series` (`5.2`), from the environment;
/// null when it names no home. Caller frees.
pub fn userScriptsDir(allocator: Allocator, env: discover.Env, series: []const u8) error{OutOfMemory}!?[]u8 {
    switch (builtin.os.tag) {
        .windows => {
            if (nonEmpty(env.app_data)) |roaming| return try std.fs.path.join(allocator, &.{ roaming, "Blender Foundation", "Blender", series, "scripts" });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "AppData", "Roaming", "Blender Foundation", "Blender", series, "scripts" });
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "Blender", series, "scripts" });
        },
        else => {
            if (nonEmpty(env.xdg_config_home)) |config| return try std.fs.path.join(allocator, &.{ config, "blender", series, "scripts" });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, ".config", "blender", series, "scripts" });
        },
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// The three files, relative to the scripts folder.
const Placed = struct { relative: []const u8, bytes: []const u8 };
const placed = [_]Placed{
    .{ .relative = "addons/" ++ module_name ++ "/__init__.py", .bytes = scripts.addon_init },
    .{ .relative = "addons/" ++ module_name ++ "/lib.py", .bytes = scripts.lib },
    .{ .relative = "startup/" ++ startup_file, .bytes = scripts.startup },
};

/// Write the add-on and the startup script into `scripts_dir` (made if
/// needed), replacing whatever is there.
pub fn write(allocator: Allocator, io: std.Io, scripts_dir: []const u8) !void {
    for (placed) |file| {
        const path = try std.fs.path.join(allocator, &.{ scripts_dir, file.relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = file.bytes });
    }
    log.info("zigame's Blender add-on written into {s}", .{scripts_dir});
}

/// Whether `scripts_dir` holds exactly this engine's add-on and startup script.
pub fn isInstalled(io: std.Io, scripts_dir: []const u8) bool {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    var contents: [scripts.largest_script]u8 = undefined;
    for (placed) |file| {
        const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ scripts_dir, std.fs.path.sep, file.relative }) catch return false;
        const opened = Dir.cwd().openFile(io, path, .{}) catch return false;
        defer opened.close(io);
        var reader = opened.reader(io, &.{});
        const read = reader.interface.readSliceShort(&contents) catch return false;
        if (read != file.bytes.len) return false;
        if (!std.mem.eql(u8, contents[0..read], file.bytes)) return false;
    }
    return true;
}

test {
    _ = @import("addon_tests.zig");
}

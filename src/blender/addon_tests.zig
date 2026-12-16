//! zigame's add-on in Blender's user scripts (`addon.zig`): the path per
//! platform and series, the three files written byte for byte, and
//! `isInstalled` telling an old or edited copy from this engine's.
const std = @import("std");
const builtin = @import("builtin");
const addon = @import("addon.zig");
const scripts = @import("scripts.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

test "userScriptsDir is Blender's own per-platform path for the series, and null without a home" {
    const dir = (try addon.userScriptsDir(allocator, .{ .app_data = "C:/Users/p/AppData/Roaming", .home = "/home/p", .xdg_config_home = "/home/p/.config" }, "5.2")).?;
    defer allocator.free(dir);
    switch (builtin.os.tag) {
        .windows => try expect(std.mem.indexOf(u8, dir, "Blender Foundation") != null and std.mem.endsWith(u8, dir, "5.2" ++ std.fs.path.sep_str ++ "scripts")),
        .macos => try expect(std.mem.indexOf(u8, dir, "Application Support/Blender/5.2/scripts") != null),
        else => try expectEqualStrings("/home/p/.config/blender/5.2/scripts", dir),
    }
    try expect(try addon.userScriptsDir(allocator, .{}, "5.2") == null);
    // The home alone is enough everywhere.
    const from_home = (try addon.userScriptsDir(allocator, .{ .home = "/home/p" }, "4.5")).?;
    defer allocator.free(from_home);
    try expect(std.mem.indexOf(u8, from_home, "4.5") != null);
}

test "write puts the add-on package and the startup script in place, byte for byte; isInstalled sees a change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const scripts_dir = try std.fs.path.join(allocator, &.{ buffer[0..length], "scripts" });
    defer allocator.free(scripts_dir);
    try expect(!addon.isInstalled(io, scripts_dir));
    try addon.write(allocator, io, scripts_dir);
    try expect(addon.isInstalled(io, scripts_dir));

    const init_path = try std.fs.path.join(allocator, &.{ scripts_dir, "addons", "zigame", "__init__.py" });
    defer allocator.free(init_path);
    const lib_path = try std.fs.path.join(allocator, &.{ scripts_dir, "addons", "zigame", "lib.py" });
    defer allocator.free(lib_path);
    const startup_path = try std.fs.path.join(allocator, &.{ scripts_dir, "startup", addon.startup_file });
    defer allocator.free(startup_path);
    for ([_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = init_path, .bytes = scripts.addon_init },
        .{ .path = lib_path, .bytes = scripts.lib },
        .{ .path = startup_path, .bytes = scripts.startup },
    }) |file| {
        const written = try Dir.cwd().readFileAlloc(io, file.path, allocator, .limited(1 << 20));
        defer allocator.free(written);
        try expectEqualStrings(file.bytes, written);
    }
    // An older engine's add-on (other bytes) is not this one's.
    try Dir.cwd().writeFile(io, .{ .sub_path = init_path, .data = "# an older zigame add-on\n" });
    try expect(!addon.isInstalled(io, scripts_dir));
    try addon.write(allocator, io, scripts_dir);
    try expect(addon.isInstalled(io, scripts_dir));
    // A missing startup script: not installed either.
    try Dir.cwd().deleteFile(io, startup_path);
    try expect(!addon.isInstalled(io, scripts_dir));
}

test "adversarial-b3: Blender add-on disables auto-run scripts on open and lib.py blocks external image exfiltration on export" {
    try expect(std.mem.indexOf(u8, scripts.addon_init, "use_scripts=False") != null);
    try expect(std.mem.indexOf(u8, scripts.lib, "outside the project") != null);
}

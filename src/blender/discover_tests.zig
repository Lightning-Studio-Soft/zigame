//! Finding Blender (`discover.zig`) in a sandbox: the search order, the
//! version line, and that nothing outside the sandbox is ever looked at.
const std = @import("std");
const builtin = @import("builtin");
const discover = @import("discover.zig");
const fixture = @import("../ops/gate23/fixture.zig");
const stand_in_testing = @import("../util/stand_in_testing.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "parseVersion reads Blender's --version line, a folder name, and refuses anything else" {
    const version = discover.parseVersion("Blender 5.2.2").?;
    try expectEqual(@as(u32, 5), version.major);
    try expectEqual(@as(u32, 2), version.minor);
    try expectEqual(@as(u32, 2), version.patch);
    var buffer: [32]u8 = undefined;
    try expectEqualStrings("5.2", version.series(&buffer));
    try expectEqualStrings("5.2.2", version.text(&buffer));
    // The LTS suffix, a bare series, whitespace, a folder name.
    try expectEqual(@as(u32, 4), discover.parseVersion("Blender 4.5.9 LTS\n").?.major);
    try expectEqual(@as(u32, 9), discover.parseVersion("Blender 4.5.9 LTS\n").?.patch);
    try expectEqual(@as(u32, 0), discover.parseVersion("Blender 4.5").?.patch);
    try expectEqual(@as(u32, 4), discover.parseVersion("  blender 4.2.1  ").?.major);
    try expect(discover.parseVersion("build date: 2026-09-15") == null);
    try expect(discover.parseVersion("Blender") == null);
    try expect(discover.parseVersion("Blender x.y") == null);
    try expect(discover.parseVersion("Blender 1.2.3.4") == null);
    try expect(discover.parseVersion("") == null);
    try expectEqual(std.math.Order.gt, discover.parseVersion("Blender 5.2.2").?.order(discover.parseVersion("Blender 4.5.9").?));
    try expectEqual(std.math.Order.lt, discover.parseVersion("Blender 4.5.9").?.order(discover.parseVersion("Blender 4.5.10").?));
}

/// A sandbox with an empty PATH folder and a tools folder.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    empty: []u8,
    bin: []u8,
    tools: []u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const empty = try std.fs.path.join(allocator, &.{ root, "empty" });
        errdefer allocator.free(empty);
        const bin = try std.fs.path.join(allocator, &.{ root, "bin" });
        errdefer allocator.free(bin);
        const tools = try std.fs.path.join(allocator, &.{ root, "tools" });
        errdefer allocator.free(tools);
        try Dir.cwd().createDirPath(io, empty);
        return .{ .tmp = tmp, .root = root, .empty = empty, .bin = bin, .tools = tools };
    }

    fn deinit(self: *Sandbox) void {
        allocator.free(self.tools);
        allocator.free(self.bin);
        allocator.free(self.empty);
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "find: nothing in an empty sandbox; PATH first, then zigame's tools folder, then ZIGAME_BLENDER over both" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try expect(try discover.find(allocator, io, .{ .path = sandbox.empty, .tools_dir = sandbox.tools, .home = sandbox.root }) == null);

    // In zigame's tools folder only.
    const installed_dir = try discover.installDir(allocator, sandbox.tools);
    defer allocator.free(installed_dir);
    const installed = try fixture.writeFakeBlender(allocator, installed_dir, .{ .version = "4.5.9" });
    defer allocator.free(installed);
    {
        var found = (try discover.find(allocator, io, .{ .path = sandbox.empty, .tools_dir = sandbox.tools })) orelse return error.NotFound;
        defer found.deinit(allocator);
        try expectEqual(@import("../ops/api.zig").BlenderSource.zigame_tools, found.source);
        try expectEqualStrings(installed, found.path);
        const version = discover.readVersion(allocator, io, found.path) orelse return error.NoVersion;
        try expectEqual(@as(u32, 4), version.major);
        try expectEqual(@as(u32, 9), version.patch);
    }
    // On PATH too: PATH wins.
    const on_path = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(on_path);
    {
        var found = (try discover.find(allocator, io, .{ .path = sandbox.bin, .tools_dir = sandbox.tools })) orelse return error.NotFound;
        defer found.deinit(allocator);
        try expectEqual(@import("../ops/api.zig").BlenderSource.path, found.source);
        // PATH's search spells the extension as PATHEXT does (`.CMD`).
        try expect(std.ascii.eqlIgnoreCase(on_path, found.path));
    }
    // ZIGAME_BLENDER over both; one that is not a file is ignored.
    {
        var found = (try discover.find(allocator, io, .{ .path = sandbox.bin, .tools_dir = sandbox.tools, .explicit = installed })) orelse return error.NotFound;
        defer found.deinit(allocator);
        try expectEqual(@import("../ops/api.zig").BlenderSource.explicit, found.source);
        try expectEqualStrings(installed, found.path);
        var fallback = (try discover.find(allocator, io, .{ .path = sandbox.bin, .explicit = sandbox.root })) orelse return error.NotFound;
        defer fallback.deinit(allocator);
        try expectEqual(@import("../ops/api.zig").BlenderSource.path, fallback.source);
    }
    // A relative PATH entry (the working directory) is never searched.
    try expect(try discover.find(allocator, io, .{ .path = "." }) == null);
}

test "find: Program Files' newest Blender Foundation folder, and Steam's, on Windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const program_files = try std.fs.path.join(allocator, &.{ sandbox.root, "Program Files" });
    defer allocator.free(program_files);
    for ([_][]const u8{ "Blender 4.2", "Blender 4.5", "Blender 3.6" }) |folder| {
        const dir = try std.fs.path.join(allocator, &.{ program_files, "Blender Foundation", folder });
        defer allocator.free(dir);
        try Dir.cwd().createDirPath(io, dir);
        const exe = try std.fs.path.join(allocator, &.{ dir, "blender.exe" });
        defer allocator.free(exe);
        try Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "MZ" });
    }
    var found = (try discover.find(allocator, io, .{ .path = sandbox.empty, .program_files = program_files })) orelse return error.NotFound;
    defer found.deinit(allocator);
    try expectEqual(@import("../ops/api.zig").BlenderSource.program_files, found.source);
    try expect(std.mem.indexOf(u8, found.path, "Blender 4.5") != null);

    const steam = try std.fs.path.join(allocator, &.{ sandbox.root, "Program Files (x86)", "Steam", "steamapps", "common", "Blender" });
    defer allocator.free(steam);
    try Dir.cwd().createDirPath(io, steam);
    const steam_exe = try std.fs.path.join(allocator, &.{ steam, "blender.exe" });
    defer allocator.free(steam_exe);
    try Dir.cwd().writeFile(io, .{ .sub_path = steam_exe, .data = "MZ" });
    const x86 = try std.fs.path.join(allocator, &.{ sandbox.root, "Program Files (x86)" });
    defer allocator.free(x86);
    var from_steam = (try discover.find(allocator, io, .{ .path = sandbox.empty, .program_files_x86 = x86 })) orelse return error.NotFound;
    defer from_steam.deinit(allocator);
    try expectEqual(@import("../ops/api.zig").BlenderSource.steam, from_steam.source);
}

test "find: a machine-wide install is looked for under the system root only, so a sandbox stays empty" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // /Applications on macOS, /snap/bin elsewhere — inside the sandbox.
    const parts: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "system", "Applications", "Blender.app", "Contents", "MacOS" }
    else
        &.{ "system", "snap", "bin" };
    var dir_parts: std.ArrayList([]const u8) = .empty;
    defer dir_parts.deinit(allocator);
    try dir_parts.append(allocator, sandbox.root);
    try dir_parts.appendSlice(allocator, parts);
    const dir = try std.fs.path.join(allocator, dir_parts.items);
    defer allocator.free(dir);
    try Dir.cwd().createDirPath(io, dir);
    const name = if (builtin.os.tag == .macos) "Blender" else "blender";
    const exe = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(exe);
    try Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "#!/bin/sh\n" });
    const system_root = try std.fs.path.join(allocator, &.{ sandbox.root, "system" });
    defer allocator.free(system_root);

    var found = (try discover.find(allocator, io, .{ .path = sandbox.empty, .system_root = system_root })) orelse return error.NotFound;
    defer found.deinit(allocator);
    try expectEqualStrings(exe, found.path);
    const expected_source: @import("../ops/api.zig").BlenderSource = if (builtin.os.tag == .macos) .applications else .snap;
    try expectEqual(expected_source, found.source);
    // The same Env without a root never looks at the machine.
    try expect(try discover.find(allocator, io, .{ .path = sandbox.empty }) == null);
}

test "seriesOf: the version is read off the folder of scripts, and nothing is started" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    for ([_][3][]const u8{
        .{ "unpacked", "unpacked", "4.5" },
        .{ "Blender.app/Contents/MacOS", "Blender.app/Contents/Resources", "5.2" },
        .{ "usr/bin", "usr/share/blender", "4.2" }, // a package of a Linux system
    }) |row| {
        const executable = try std.fs.path.join(allocator, &.{ sandbox.root, row[0], discover.candidate_names[0] });
        defer allocator.free(executable);
        try Dir.cwd().createDirPath(io, std.fs.path.dirname(executable).?);
        // An empty file: whoever started it would learn nothing.
        try Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = "" });
        try expect(try discover.seriesOf(allocator, io, executable) == null);
        // Of two the newer one runs.
        for ([_][]const u8{ row[2], "3.6" }) |series| {
            const scripts = try std.fs.path.join(allocator, &.{ sandbox.root, row[1], series, "scripts" });
            defer allocator.free(scripts);
            try Dir.cwd().createDirPath(io, scripts);
        }
        var buffer: [32]u8 = undefined;
        try expectEqualStrings(row[2], (try discover.seriesOf(allocator, io, executable)).?.series(&buffer));
    }
}

test "readVersion answers null for a program that prints no version" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // The fake with a version nobody can parse.
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{ .version = "unknown" });
    defer allocator.free(fake);
    try expect(discover.readVersion(allocator, io, fake) == null);
    const missing = try std.fs.path.join(allocator, &.{ sandbox.root, "nowhere", "blender.exe" });
    defer allocator.free(missing);
    try expect(discover.readVersion(allocator, io, missing) == null);
}

test "a Blender that hangs when it is asked its version is not waited for" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Whatever it is asked, it holds on for 20 s.
    const is_windows = builtin.os.tag == .windows;
    const text = if (is_windows) "@\"{s}\" hold\r\n" else "#!/bin/sh\n\"{s}\" hold\n";
    const script = try std.fs.path.join(arena, &.{ sandbox.root, if (is_windows) "blender.cmd" else "blender" });
    try Dir.cwd().writeFile(io, .{ .sub_path = script, .data = try std.fmt.allocPrint(arena, text, .{try stand_in_testing.path(arena, io)}), .flags = .{ .permissions = .executable_file } });
    const began = std.Io.Timestamp.now(io, .awake);
    try expect(discover.readVersionWithin(allocator, io, script, 500) == null);
    try expect(began.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds() < 15);
}

test "ProcessEnv reads this process's environment without failing, and names a tools folder on a machine with a home" {
    var env = try discover.ProcessEnv.init(allocator);
    defer env.deinit();
    const view = env.env();
    // Whatever the machine has: the call must not touch anything but the map.
    _ = view.path;
    if (view.home != null or view.local_app_data != null) try expect(view.tools_dir != null);
}

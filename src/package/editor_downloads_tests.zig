//! Tests for the editor's own downloads (`editor_downloads.zig`): what a person
//! installs from a zigame release on each platform. Core-only (no GPU, no
//! window, no platform tool), so they run in the fast `zig build test`.
//!
//! The executable each one wraps is a stand-in with the right first bytes (a
//! Mach-O, a PE, an ELF header): the layout is what is tested, and the release
//! workflow smoke-tests the real one on each runner.
const std = @import("std");
const archive = @import("archive.zig");
const downloads = @import("editor_downloads.zig");
const editor_icon = @import("editor_icon.zig");
const icon_formats = @import("icon_formats.zig");
const launch = @import("launch.zig");
const notices = @import("notices.zig");
const png = @import("../image/png.zig");
const runtimes = @import("runtimes.zig");
const windows_resources = @import("windows_resources.zig");
const strip_fixture = @import("strip_test_support.zig");
const version = @import("../version.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const Dir = std.Io.Dir;

const mach_o_bytes = "\xcf\xfa\xed\xfe this stands in for zigame on macOS";
const pe_bytes = "MZ this stands in for zigame.exe";
const elf_bytes = "\x7fELF this stands in for zigame on Linux";

test "the macOS download is zigame.app: dev.zigame, this version, its icon and both licences" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe = try sandbox.file("build/zigame", mach_o_bytes);
    defer allocator.free(exe);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);

    var result = try downloads.write(allocator, io, exe, out, .{ .target = .macos_aarch64, .version = "1.0.0" });
    defer result.deinit();
    const app = result.app_path orelse return error.NoApp;
    try expect(std.mem.endsWith(u8, app, "zigame.app"));

    // The executable, by the name CFBundleExecutable gives, and nothing else in
    // Contents/MacOS: codesign treats everything there as code.
    const executable = try readAt(&.{ app, "Contents", "MacOS", "zigame" });
    defer allocator.free(executable);
    try expectEqualStrings(mach_o_bytes, executable);
    try expectExecutable(&.{ app, "Contents", "MacOS", "zigame" });
    try expectEqual(@as(usize, 1), try countEntries(&.{ app, "Contents", "MacOS" }));

    const plist = try readAt(&.{ app, "Contents", "Info.plist" });
    defer allocator.free(plist);
    try expectPlist(plist, "CFBundleIdentifier", "dev.zigame");
    try expectPlist(plist, "CFBundleExecutable", "zigame");
    try expectPlist(plist, "CFBundleName", "zigame");
    try expectPlist(plist, "CFBundleShortVersionString", "1.0.0");
    try expectPlist(plist, "CFBundleVersion", "1.0.0");
    try expectPlist(plist, "CFBundlePackageType", "APPL");
    try expectPlist(plist, "CFBundleIconFile", "zigame");
    try expectPlist(plist, "LSApplicationCategoryType", "public.app-category.developer-tools");
    try expectPlist(plist, "LSMinimumSystemVersion", "11.0");
    try expectContains(plist, "<key>NSHighResolutionCapable</key>");
    try expectContains(plist, "Lightning Studio LLC");
    const pkg_info = try readAt(&.{ app, "Contents", "PkgInfo" });
    defer allocator.free(pkg_info);
    try expectEqualStrings("APPL????", pkg_info);

    // The icon is an icns of the editor's mark, every size Finder asks for.
    const icns = try readAt(&.{ app, "Contents", "Resources", "zigame.icns" });
    defer allocator.free(icns);
    try expect(std.mem.startsWith(u8, icns, "icns"));
    try expectEqual(@as(u32, @intCast(icns.len)), std.mem.readInt(u32, icns[4..8], .big));
    try expect(std.mem.indexOf(u8, icns, "ic10") != null); // 1024 px, the Retina 512

    // The licences of the binary inside, under the repository's own names.
    try expectFileIs(&.{ app, "Contents", "Resources", "LICENSE" }, notices.license);
    try expectFileIs(&.{ app, "Contents", "Resources", "THIRD_PARTY_NOTICES.md" }, notices.third_party);
}

test "every editor download opens the editor: no launch file where the launcher rule looks" {
    // `launch.findNear` is what decides, at start, between playing a packaged
    // game and opening the editor's welcome sheet. It looks beside the
    // executable and in `../Resources`; a download must have nothing there.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const cases = [_]struct { target: runtimes.Target, bytes: []const u8, exe_dir: []const []const u8 }{
        .{ .target = .macos_aarch64, .bytes = mach_o_bytes, .exe_dir = &.{ "zigame.app", "Contents", "MacOS" } },
        .{ .target = .linux_x86_64, .bytes = elf_bytes, .exe_dir = &.{ "zigame.AppDir", "usr", "bin" } },
        .{ .target = .linux_x86_64, .bytes = elf_bytes, .exe_dir = &.{"zigame"} },
        .{ .target = .windows_x86_64, .bytes = pe_bytes, .exe_dir = &.{"zigame"} },
    };
    for (cases, 0..) |case, index| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "case-{d}", .{index});
        const out = try sandbox.sub(name);
        defer allocator.free(out);
        const exe_relative = try std.fmt.allocPrint(allocator, "{s}-build/zigame{s}", .{ name, case.target.extension() });
        defer allocator.free(exe_relative);
        const exe = try sandbox.file(exe_relative, case.bytes);
        defer allocator.free(exe);
        // A stand-in is no program Windows can stamp (the test below).
        var result = try downloads.write(allocator, io, exe, out, .{ .target = case.target, .version = "1.0.0", .windows_resources = false });
        defer result.deinit();

        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(allocator);
        try parts.append(allocator, out);
        try parts.appendSlice(allocator, case.exe_dir);
        const exe_dir = try std.fs.path.join(allocator, parts.items);
        defer allocator.free(exe_dir);
        try expectExecutableIn(exe_dir, case.target);
        try expect(try launch.findNear(allocator, io, exe_dir) == null);
    }
}

test "the Windows download is one zip: zigame/zigame.exe beside LICENSE and THIRD_PARTY_NOTICES.md" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe = try sandbox.file("build/zigame.exe", pe_bytes);
    defer allocator.free(exe);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);

    var result = try downloads.write(allocator, io, exe, out, .{ .target = .windows_x86_64, .version = "1.0.0", .windows_resources = false });
    defer result.deinit();
    const zip_path = result.archive_path orelse return error.NoArchive;
    try expect(std.mem.endsWith(u8, zip_path, downloads.assetName(.windows_x86_64, .zip)));
    try expectEqualStrings("zigame-windows-x86_64.zip", downloads.assetName(.windows_x86_64, .zip));

    // std.zip reads it back: one folder, three files, the bytes they came from.
    const unzipped = try sandbox.sub("unzipped");
    defer allocator.free(unzipped);
    try Dir.cwd().createDirPath(io, unzipped);
    {
        var out_dir = try Dir.cwd().openDir(io, unzipped, .{ .iterate = true });
        defer out_dir.close(io);
        const zip_file = try Dir.cwd().openFile(io, zip_path, .{});
        defer zip_file.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = zip_file.reader(io, &read_buffer);
        try std.zip.extract(out_dir, &reader, .{});
    }
    try expectEqual(@as(usize, 1), try countEntries(&.{unzipped}));
    try expectEqual(@as(usize, 3), try countEntries(&.{ unzipped, "zigame" }));
    try expectFileIs(&.{ unzipped, "zigame", "zigame.exe" }, pe_bytes);
    try expectFileIs(&.{ unzipped, "zigame", "LICENSE" }, notices.license);
    try expectFileIs(&.{ unzipped, "zigame", "THIRD_PARTY_NOTICES.md" }, notices.third_party);
}

test "the Windows zip's zigame.exe is stamped where the zip is made: a stand-in is refused there" {
    // A Windows zip is only ever made on Windows, from the running zigame.exe
    // (`zigame runtimes bundle`), and the stamp is that machine's Win32
    // resource API. There, `write` hands the copy to the stamp, which refuses
    // a stand-in that is no real program; elsewhere the stamp is a no-op.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe = try sandbox.file("build/zigame.exe", pe_bytes);
    defer allocator.free(exe);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);
    const options: downloads.Options = .{ .target = .windows_x86_64, .version = "1.0.0" };
    try expect(options.windows_resources);
    if (@import("builtin").os.tag == .windows) {
        try expectError(error.InvalidWindowsExecutable, downloads.write(allocator, io, exe, out, options));
    } else {
        var result = try downloads.write(allocator, io, exe, out, options);
        result.deinit();
    }
}

test "on Windows the editor's zigame.exe carries its icon, name, version and publisher" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    // A real program to stamp: this test binary, copied (as
    // `windows_resources_tests.zig` does).
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var self_buffer: [Dir.max_path_bytes]u8 = undefined;
    const self_len = try std.process.executablePath(io, &self_buffer);
    const program = try Dir.cwd().readFileAlloc(io, self_buffer[0..self_len], allocator, .limited(1 << 30));
    defer allocator.free(program);
    const exe = try sandbox.file("zigame/zigame.exe", program);
    defer allocator.free(exe);

    try downloads.stampWindowsExe(allocator, exe, "1.0.0");

    // The icon group: one entry per size of the editor's ico, and its 256 px
    // entry is the size of that ico's 256 px PNG (GRPICONDIRENTRY: 14 bytes,
    // the byte count at 8).
    const ico = try editor_icon.ico(allocator);
    defer allocator.free(ico);
    const group = try windows_resources.readFirst(allocator, exe, 14);
    defer allocator.free(group);
    try expectEqual(@as(u16, @intCast(icon_formats.ico_sizes.len)), std.mem.readInt(u16, group[4..6], .little));
    var found = false;
    for (0..icon_formats.ico_sizes.len) |index| {
        const entry = group[6 + 14 * index ..][0..14];
        if (entry[0] != 0) continue; // 256 is a 0
        try expectEqual(@as(u32, @intCast((try icoMember(ico, 256)).len)), std.mem.readInt(u32, entry[8..12], .little));
        found = true;
    }
    try expect(found);

    const version_info = try windows_resources.readFirst(allocator, exe, 16);
    defer allocator.free(version_info);
    for ([_][]const u8{ "zigame", "1.0.0", downloads.publisher }) |text| {
        const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
        defer allocator.free(wide);
        try expect(std.mem.indexOf(u8, version_info, std.mem.sliceAsBytes(wide)) != null);
    }
}

test "the Linux downloads are a tarball of zigame/ and an AppDir appimagetool turns into the AppImage" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe = try sandbox.file("build/zigame", elf_bytes);
    defer allocator.free(exe);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);

    var result = try downloads.write(allocator, io, exe, out, .{ .target = .linux_x86_64, .version = "1.0.0" });
    defer result.deinit();

    // The tarball: one zigame/ folder, the executable 0755 by name.
    const tarball = result.archive_path orelse return error.NoArchive;
    try expect(std.mem.endsWith(u8, tarball, "zigame-linux-x86_64.tar.gz"));
    try expectEqualStrings("zigame-linux-x86_64.tar.gz", downloads.assetName(.linux_x86_64, .tarball));
    try expectEqualStrings("zigame-linux-x86_64.AppImage", downloads.assetName(.linux_x86_64, .appimage));
    var entries = try readTarGz(tarball);
    defer entries.deinit();
    try expectEqual(@as(usize, 3), entries.list.items.len);
    const program = entries.find("zigame/zigame") orelse return error.NoExecutable;
    try expectEqualStrings(elf_bytes, program.content);
    try expect(program.executable);
    try expectEqualStrings(notices.license, (entries.find("zigame/LICENSE") orelse return error.NoLicense).content);
    try expectEqualStrings(notices.third_party, (entries.find("zigame/THIRD_PARTY_NOTICES.md") orelse return error.NoNotices).content);

    // The AppDir: what appimagetool insists on at its root (AppRun, the
    // .desktop file, a 256 px icon), the program in usr/bin, the licences in
    // usr/share/doc.
    const appdir = result.appdir_path orelse return error.NoAppDir;
    try expect(std.mem.endsWith(u8, appdir, "zigame.AppDir"));
    try expectFileIs(&.{ appdir, "usr", "bin", "zigame" }, elf_bytes);
    try expectExecutable(&.{ appdir, "usr", "bin", "zigame" });
    const apprun = try readAt(&.{ appdir, "AppRun" });
    defer allocator.free(apprun);
    try expect(std.mem.startsWith(u8, apprun, "#!/bin/sh\n"));
    try expectContains(apprun, "exec \"$HERE/usr/bin/zigame\" \"$@\"");
    try expectExecutable(&.{ appdir, "AppRun" });

    const desktop = try readAt(&.{ appdir, "zigame.desktop" });
    defer allocator.free(desktop);
    try expect(std.mem.startsWith(u8, desktop, "[Desktop Entry]\n"));
    try expectContains(desktop, "\nType=Application\n");
    try expectContains(desktop, "\nName=zigame\n");
    try expectContains(desktop, "\nExec=zigame\n");
    try expectContains(desktop, "\nIcon=zigame\n");
    try expectContains(desktop, "\nCategories=Development;IDE;\n");
    try expectContains(desktop, "\nTerminal=false\n");
    try expectContains(desktop, "\nX-AppImage-Version=1.0.0\n");
    try expectFileIs(&.{ appdir, "usr", "share", "applications", "zigame.desktop" }, desktop);

    const icon = try readAt(&.{ appdir, "zigame.png" });
    defer allocator.free(icon);
    var image = try png.decode(allocator, icon);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 256), image.width);
    try expectEqual(@as(u32, 256), image.height);
    try expectFileIs(&.{ appdir, ".DirIcon" }, icon);
    try expectFileIs(&.{ appdir, "usr", "share", "icons", "hicolor", "256x256", "apps", "zigame.png" }, icon);
    try expectFileIs(&.{ appdir, "usr", "share", "doc", "zigame", "LICENSE" }, notices.license);
    try expectFileIs(&.{ appdir, "usr", "share", "doc", "zigame", "THIRD_PARTY_NOTICES.md" }, notices.third_party);
}

test "the Linux downloads carry zigame without its debug information, as a packaged game does" {
    // A ReleaseFast Linux zigame is ~50 MB of program and ~140 MB of DWARF
    // (`strip.zig`); the downloads keep the program and the symbol table.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const elf = try strip_fixture.executable(allocator, .tail);
    defer allocator.free(elf);
    const exe = try sandbox.file("build/zigame", elf);
    defer allocator.free(exe);
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);

    var result = try downloads.write(allocator, io, exe, out, .{ .target = .linux_x86_64, .version = "1.0.0" });
    defer result.deinit();
    try expect(result.stripped_bytes > 0);
    const in_appdir = try readAt(&.{ out, "zigame.AppDir", "usr", "bin", "zigame" });
    defer allocator.free(in_appdir);
    try expectEqual(elf.len - result.stripped_bytes, in_appdir.len);
    var entries = try readTarGz(result.archive_path.?);
    defer entries.deinit();
    try expectEqualStrings(in_appdir, (entries.find("zigame/zigame") orelse return error.NoExecutable).content);
    // The source is never touched.
    try expectFileIs(&.{exe}, elf);
}

test "a zigame installed read-only makes its own downloads" {
    // The copy took the program's permissions along, and could then be neither
    // stripped nor stamped: AccessDenied.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const elf = try strip_fixture.executable(allocator, .tail);
    defer allocator.free(elf);
    const exe = try sandbox.file("build/zigame", elf);
    defer allocator.free(exe);
    try sandbox.tmp.dir.setFilePermissions(io, "build/zigame", .fromMode(0o555), .{});
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);

    var result = try downloads.write(allocator, io, exe, out, .{ .target = .linux_x86_64, .version = "1.0.0" });
    defer result.deinit();
    try expect(result.stripped_bytes > 0);
}

test "a download wraps only an executable for its own platform" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);
    const wrong = [_]struct { target: runtimes.Target, bytes: []const u8 }{
        .{ .target = .macos_aarch64, .bytes = pe_bytes },
        .{ .target = .windows_x86_64, .bytes = elf_bytes },
        .{ .target = .linux_x86_64, .bytes = mach_o_bytes },
        .{ .target = .linux_x86_64, .bytes = "#!/bin/sh\necho not a program\n" },
    };
    for (wrong) |case| {
        const exe = try sandbox.file("build/wrong", case.bytes);
        defer allocator.free(exe);
        try expectError(error.LauncherNotForTarget, downloads.write(allocator, io, exe, out, .{ .target = case.target, .version = "1.0.0" }));
    }
    const exe = try sandbox.file("build/zigame", elf_bytes);
    defer allocator.free(exe);
    try expectError(error.InvalidVersion, downloads.write(allocator, io, exe, out, .{ .target = .linux_x86_64, .version = "one" }));
}

test "a download names this engine's version unless told otherwise" {
    const options: downloads.Options = .{ .target = .linux_x86_64 };
    try expectEqualStrings(version.engine, options.version);
    const plist = try downloads.renderInfoPlist(allocator, "1.2.0-rc.1");
    defer allocator.free(plist);
    // Apple's version fields are numeric: the pre-release tag is dropped there.
    try expectPlist(plist, "CFBundleShortVersionString", "1.2.0");
}

test "the editor's icon is the z with the accent dot, in the .app and in the AppImage" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const out = try sandbox.sub("downloads");
    defer allocator.free(out);
    const mac_exe = try sandbox.file("build/macos/zigame", mach_o_bytes);
    defer allocator.free(mac_exe);
    const linux_exe = try sandbox.file("build/linux/zigame", elf_bytes);
    defer allocator.free(linux_exe);
    var mac = try downloads.write(allocator, io, mac_exe, out, .{ .target = .macos_aarch64, .version = "1.0.0" });
    defer mac.deinit();
    var linux = try downloads.write(allocator, io, linux_exe, out, .{ .target = .linux_x86_64, .version = "1.0.0" });
    defer linux.deinit();

    // The AppImage's icon, 256 px.
    const icon = try readAt(&.{ linux.appdir_path orelse return error.NoAppDir, "zigame.png" });
    defer allocator.free(icon);
    var small = try png.decode(allocator, icon);
    defer small.deinit(allocator);
    try expectEqual(downloads.linux_icon_size, small.width);
    try expectMarkA(small, .grid);
    // As the renderer drew it at that size, not shrunk by us.
    try expectEqualStrings(editor_icon.grid_256_png, icon);

    // The icns's largest member, `ic10`, 1024 px: the same art.
    const icns = try readAt(&.{ mac.app_path orelse return error.NoApp, "Contents", "Resources", "zigame.icns" });
    defer allocator.free(icns);
    var large = try png.decode(allocator, try icnsMember(icns, "ic10"));
    defer large.deinit(allocator);
    try expectEqual(@as(u32, 1024), large.width);
    try expectMarkA(large, .grid);
}

test "the editor's Windows icon is the same mark edge to edge, at every size Windows asks for" {
    const ico = try editor_icon.ico(allocator);
    defer allocator.free(ico);
    // 16 to 256 px, as a game's icon (`icon_formats.ico_sizes`).
    try expectEqual(@as(u16, @intCast(icon_formats.ico_sizes.len)), std.mem.readInt(u16, ico[4..6], .little));
    var large = try png.decode(allocator, try icoMember(ico, 256));
    defer large.deinit(allocator);
    try expectMarkA(large, .square);
    // Full-bleed: the square reaches the edge (the grid leaves 100 of 1024
    // clear there), with nothing outside it where the grid has its shadow.
    try expectEqual(@as(u8, 0xff), pixelAt(large, .square, 512, 101)[3]);
    try expectEqual(@as(u8, 0xff), pixelAt(large, .square, 512, 922)[3]);
    var grid = try png.decode(allocator, editor_icon.grid_256_png);
    defer grid.deinit(allocator);
    try expectEqual(@as(u8, 0), pixelAt(grid, .grid, 512, 40)[3]);
    // Every size decodes at its side.
    for (icon_formats.ico_sizes) |side| {
        var image = try png.decode(allocator, try icoMember(ico, side));
        defer image.deinit(allocator);
        try expectEqual(side, image.width);
        try expectEqual(side, image.height);
    }
}

test "a window shows the icon its platform's download carries" {
    // Windows: the full-bleed square, as zigame.exe's; Linux the AppImage's
    // grid. (macOS sets none: its Dock shows the .app's icns.)
    try expectEqualStrings(editor_icon.square_256_png, editor_icon.windowPng(.windows));
    try expectEqualStrings(editor_icon.grid_256_png, editor_icon.windowPng(.linux));
    var image = try png.decode(allocator, editor_icon.windowPng(.windows));
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 256), image.width);
    try expectMarkA(image, .square);
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }

    /// Write `contents` at `relative` (parents made) and return its absolute
    /// path. Caller frees.
    fn file(self: *const Sandbox, relative: []const u8, contents: []const u8) ![]u8 {
        const absolute = try self.sub(relative);
        errdefer allocator.free(absolute);
        if (std.fs.path.dirname(absolute)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = absolute, .data = contents });
        return absolute;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

fn readAt(parts: []const []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, parts);
    defer allocator.free(path);
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20));
}

/// Which part of the icon's 1024 canvas an image shows: Apple's whole grid, or
/// the 824 px square alone (Windows' full-bleed icon).
const Frame = struct {
    origin: u32,
    span: u32,

    const grid: Frame = .{ .origin = 0, .span = 1024 };
    const square: Frame = .{ .origin = 100, .span = 824 };
};

/// The mark a person chose on 2026-12-05 (candidate A,
/// `src/package/brand/zigame-icon.svg`), sampled at points of its 1024 canvas.
/// The placeholder it replaced had the accent dot in the middle.
fn expectMarkA(image: png.Image, frame: Frame) !void {
    const ink = [4]u8{ 0xe8, 0xea, 0xf0, 0xff }; // dvui-ds text_primary: the z
    const accent = [4]u8{ 0x7c, 0xc0, 0xff, 0xff }; // dvui-ds accent: the dot
    // The z's diagonal crosses the middle; its top bar and bottom bar.
    try expectPixelNear(ink, pixelAt(image, frame, 512, 512));
    try expectPixelNear(ink, pixelAt(image, frame, 450, 450));
    try expectPixelNear(ink, pixelAt(image, frame, 460, 710));
    // The accent dot at the z's upper right.
    try expectPixelNear(accent, pixelAt(image, frame, 692, 318));
    // Left of the diagonal, between the bars: the dark ground, opaque.
    const ground = pixelAt(image, frame, 300, 580);
    try expectEqual(@as(u8, 0xff), ground[3]);
    try expect(ground[0] < 0x30 and ground[1] < 0x30 and ground[2] < 0x40);
    // Outside the rounded square: transparent.
    try expectEqual(@as(u8, 0), pixelAt(image, frame, frame.origin + 4, frame.origin + 4)[3]);
}

/// The pixel of `image` at (`x`, `y`) of the 1024 canvas, through `frame`.
fn pixelAt(image: png.Image, frame: Frame, x: u32, y: u32) [4]u8 {
    const px = (x - frame.origin) * image.width / frame.span;
    const py = (y - frame.origin) * image.height / frame.span;
    return image.rgba[(py * image.width + px) * 4 ..][0..4].*;
}

/// The PNG an ico holds at `side` (Windows' 256 is a 0 in its directory).
fn icoMember(ico: []const u8, side: u32) ![]const u8 {
    if (ico.len < 6 or std.mem.readInt(u16, ico[2..4], .little) != 1) return error.BadIco;
    const count = std.mem.readInt(u16, ico[4..6], .little);
    for (0..count) |index| {
        const entry = ico[6 + 16 * index ..][0..16];
        const width: u32 = if (entry[0] == 0) 256 else entry[0];
        if (width != side) continue;
        const length = std.mem.readInt(u32, entry[8..12], .little);
        const offset = std.mem.readInt(u32, entry[12..16], .little);
        if (offset + length > ico.len) return error.BadIco;
        return ico[offset..][0..length];
    }
    return error.NoSuchMember;
}

fn expectPixelNear(expected: [4]u8, actual: [4]u8) !void {
    for (expected, actual) |want, got| {
        if (@abs(@as(i16, want) - @as(i16, got)) > 2) {
            std.debug.print("expected rgba {any}, found {any}\n", .{ expected, actual });
            return error.TestExpectedEqual;
        }
    }
}

/// The payload of an icns member (`kind` is its four-letter type).
fn icnsMember(icns: []const u8, kind: *const [4]u8) ![]const u8 {
    var at: usize = 8;
    while (at + 8 <= icns.len) {
        const length = std.mem.readInt(u32, icns[at + 4 ..][0..4], .big);
        if (length < 8 or at + length > icns.len) return error.BadIcns;
        if (std.mem.eql(u8, icns[at..][0..4], kind)) return icns[at + 8 .. at + length];
        at += length;
    }
    return error.NoSuchMember;
}

fn expectFileIs(parts: []const []const u8, expected: []const u8) !void {
    const bytes = try readAt(parts);
    defer allocator.free(bytes);
    try expectEqualStrings(expected, bytes);
}

fn expectExecutable(parts: []const []const u8) !void {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return;
    const path = try std.fs.path.join(allocator, parts);
    defer allocator.free(path);
    const stat = try Dir.cwd().statFile(io, path, .{});
    try expect(stat.permissions.toMode() & 0o111 == 0o111);
}

/// The executable a download holds in `exe_dir` is there, by its platform's name.
fn expectExecutableIn(exe_dir: []const u8, target: runtimes.Target) !void {
    var name_buffer: [16]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "zigame{s}", .{target.extension()});
    const path = try std.fs.path.join(allocator, &.{ exe_dir, name });
    defer allocator.free(path);
    try expect(try runtimes.formatOfFile(io, path) != .unknown);
}

fn countEntries(parts: []const []const u8) !usize {
    const path = try std.fs.path.join(allocator, parts);
    defer allocator.free(path);
    var dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |_| count += 1;
    return count;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("missing:\n{s}\n", .{needle});
    return error.TestExpectedContains;
}

/// `<key>NAME</key> … <string>VALUE</string>` on one line.
fn expectPlist(plist: []const u8, key: []const u8, value: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const marker = try std.fmt.bufPrint(&buffer, "<key>{s}</key>", .{key});
    const start = std.mem.indexOf(u8, plist, marker) orelse {
        std.debug.print("Info.plist has no {s}\n", .{key});
        return error.TestExpectedPlistKey;
    };
    const end = std.mem.indexOfScalarPos(u8, plist, start, '\n') orelse plist.len;
    var value_buffer: [256]u8 = undefined;
    try expectContains(plist[start..end], try std.fmt.bufPrint(&value_buffer, "<string>{s}</string>", .{value}));
}

const ArchiveEntry = struct { path: []u8, content: []u8, executable: bool };

const ArchiveContents = struct {
    list: std.ArrayList(ArchiveEntry),

    fn find(self: *const ArchiveContents, path: []const u8) ?ArchiveEntry {
        for (self.list.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }

    fn deinit(self: *ArchiveContents) void {
        for (self.list.items) |entry| {
            allocator.free(entry.path);
            allocator.free(entry.content);
        }
        self.list.deinit(allocator);
    }
};

/// Every file of a `.tar.gz`, through `std.compress.flate`'s gzip reader.
fn readTarGz(path: []const u8) !ArchiveContents {
    const window_len = @max(64 * 1024, std.compress.flate.max_window_len);
    const file_buffer = try allocator.alloc(u8, window_len);
    defer allocator.free(file_buffer);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);
    const file = try Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var file_reader = file.reader(io, file_buffer);
    var decompress: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    var entries = archive.Reader{ .in = &decompress.reader };
    var contents = ArchiveContents{ .list = .empty };
    errdefer contents.deinit();
    while (try entries.next()) |entry| {
        if (entry.kind != .file) continue;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try entries.streamEntry(&out.writer);
        const owned_path = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(owned_path);
        try contents.list.append(allocator, .{ .path = owned_path, .content = try out.toOwnedSlice(), .executable = entry.executable });
    }
    return contents;
}

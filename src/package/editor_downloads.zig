//! **The editor's own downloads**: what a person installs from a zigame
//! release (docs/PACKAGING.md). The release workflow builds `zigame` on each platform and runs
//! `zigame runtimes bundle` there, which calls `write` with the running
//! executable:
//!
//! ```
//! macOS    <out>/zigame.app/                  tools/mac/make_dmg.sh -> zigame-macos-aarch64.dmg
//!            Contents/Info.plist                dev.zigame, the engine's version, developer tools
//!            Contents/PkgInfo                   APPL????
//!            Contents/MacOS/zigame              the executable, and nothing else (codesign)
//!            Contents/Resources/zigame.icns     the editor's mark
//!            Contents/Resources/LICENSE, THIRD_PARTY_NOTICES.md
//! Windows  <out>/zigame-windows-x86_64.zip     zigame/zigame.exe, LICENSE, THIRD_PARTY_NOTICES.md
//!                                              (the .exe stamped: the icon, name, version, publisher)
//! Linux    <out>/zigame-linux-x86_64.tar.gz    zigame/zigame (0755), LICENSE, THIRD_PARTY_NOTICES.md
//!          <out>/zigame.AppDir/                 appimagetool -> zigame-linux-x86_64.AppImage
//!            AppRun, zigame.desktop, zigame.png, .DirIcon
//!            usr/bin/zigame
//!            usr/share/applications/, icons/hicolor/256x256/apps/, doc/zigame/
//! ```
//!
//! `<out>/zigame/` stays beside an archive: it is exactly what the archive holds.
//! A release's Windows program is signed there, and `zipSigned` makes the zip
//! again around it (`zigame runtimes bundle --signed <out>/zigame`).
//!
//! **Every one of them opens the editor.** It is the same executable that plays
//! a packaged game, and what decides at start is the launcher rule
//! (`launch.findNear`): a `zigame-launch.json` beside the executable or in
//! `../Resources` plays that game; none opens the welcome sheet. No download
//! carries one.
//!
//! The pieces are the game packagers' (docs/PACKAGING.md -> "Platform
//! artefacts"): `targz.zig` and `publish_zip.zig` write the archives (sorted,
//! timestamps zeroed, the executable 0755 by name), `editor_icon.zig` the icon
//! (the icns through `icon_formats.zig`), `notices.zig` holds the licences of the binary inside (embedded at build
//! time), `metadata.zig` turns the version into Apple's. What is not here:
//! `hdiutil`, `codesign`, `notarytool` and `appimagetool`, which exist on one
//! platform each; the release workflow and `tools/mac/` run them.
const std = @import("std");
const copy_file = @import("../util/copy_file.zig");
const editor_icon = @import("editor_icon.zig");
const mac_app = @import("mac_app.zig");
const metadata = @import("metadata.zig");
const notices = @import("notices.zig");
const pe_signature = @import("pe_signature.zig");
const publish_zip = @import("publish_zip.zig");
const runtimes = @import("runtimes.zig");
const strip = @import("strip.zig");
const targz = @import("targz.zig");
const tree = @import("tree.zig");
const version_mod = @import("../version.zig");
const windows_resources = @import("windows_resources.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// The program's name in every download: the `.app`, the executable, the
/// archives' one folder, the `.desktop` file and the icon.
pub const app_name = "zigame";

/// `CFBundleIdentifier`: the identifier `tools/mac/sign_release.sh` signs.
pub const bundle_id = mac_app.bundle_id_prefix;

/// zigame's licence, under the repository's own name (a game's bundle renames
/// it `zigame-LICENSE.txt`; the editor's download has no other licence).
pub const license_name = "LICENSE";

/// Finder's category for the editor.
pub const mac_category = "public.app-category.developer-tools";

/// What `NSHumanReadableCopyright` says (the LICENSE's own line).
pub const copyright = "Copyright (c) 2026 Lightning Studio LLC. zigame License 1.0.";

/// The Windows copy's `CompanyName`, the publisher Explorer shows.
pub const publisher = "Lightning Studio LLC";

/// The AppImage's `.desktop` categories (freedesktop's main and additional).
pub const desktop_categories = "Development;IDE;";

/// The side of the PNG an AppImage carries (appimagetool's minimum):
/// `editor_icon.grid_256_png`, as the renderer drew it.
pub const linux_icon_size: u32 = 256;

/// The files a release attaches beside the bare runtimes.
pub const Kind = enum {
    /// macOS: `zigame.app` in a disk image (`tools/mac/make_dmg.sh`).
    dmg,
    /// Windows: `zigame/zigame.exe` and the licences.
    zip,
    /// Linux: `zigame/zigame` and the licences.
    tarball,
    /// Linux: `zigame.AppDir` through appimagetool.
    appimage,
};

/// The release asset `kind` is attached as: `zigame-<target>.<extension>`,
/// with no version in it, so `releases/latest/download/<asset>` is a link
/// that keeps working (the bare runtimes are named the same way).
pub fn assetName(target: runtimes.Target, kind: Kind) []const u8 {
    return switch (target) {
        inline else => |known| switch (kind) {
            inline else => |which| "zigame-" ++ comptime known.key() ++ switch (which) {
                .dmg => ".dmg",
                .zip => ".zip",
                .tarball => ".tar.gz",
                .appimage => ".AppImage",
            },
        },
    };
}

pub const Options = struct {
    /// The platform the executable is for; it must say so in its first bytes.
    target: runtimes.Target,
    /// Info.plist's versions and the `.desktop` file's `X-AppImage-Version`.
    version: []const u8 = version_mod.engine,
    /// Windows: stamp the copy with the editor's icon and version resources
    /// (`stampWindowsExe`). Off only for a test whose executable is a stand-in
    /// no Windows can load.
    windows_resources: bool = true,
};

/// What `write` produced. Every path is owned by `allocator`.
pub const Result = struct {
    allocator: Allocator,
    /// macOS: `<out>/zigame.app`.
    app_path: ?[]u8 = null,
    /// Windows: the `.zip`; Linux: the `.tar.gz`.
    archive_path: ?[]u8 = null,
    /// Linux: `<out>/zigame.AppDir`, for appimagetool.
    appdir_path: ?[]u8 = null,
    /// Debug information taken out of the copies (`strip.zig`): a Linux
    /// zigame carries its DWARF inside, macOS and Windows ones do not.
    stripped_bytes: u64 = 0,

    pub fn deinit(self: *Result) void {
        if (self.app_path) |path| self.allocator.free(path);
        if (self.archive_path) |path| self.allocator.free(path);
        if (self.appdir_path) |path| self.allocator.free(path);
        self.* = undefined;
    }
};

pub const Error = error{
    /// The executable is not one for `Options.target` (a Windows `.exe` in a
    /// `.app`, a script anywhere).
    LauncherNotForTarget,
    /// `Options.version` is not a semantic version without build metadata.
    InvalidVersion,
    /// `zipSigned`: the folder's program carries no signature.
    NotSigned,
};

/// Write the downloads of `options.target` around the executable at
/// `exe_path` into `out_dir` (made when missing). What was there under the
/// same names is replaced.
pub fn write(allocator: Allocator, io: std.Io, exe_path: []const u8, out_dir: []const u8, options: Options) !Result {
    const parsed = std.SemanticVersion.parse(options.version) catch return Error.InvalidVersion;
    if (parsed.build != null) return Error.InvalidVersion;
    const wanted: runtimes.Format = switch (options.target.os()) {
        .macos => .mach_o,
        .windows => .pe,
        .linux => .elf,
    };
    if (try runtimes.formatOfFile(io, exe_path) != wanted) return Error.LauncherNotForTarget;
    try Dir.cwd().createDirPath(io, out_dir);

    var result: Result = .{ .allocator = allocator };
    errdefer result.deinit();
    switch (options.target.os()) {
        .macos => result.app_path = try writeMacApp(allocator, io, exe_path, out_dir, options.version, &result.stripped_bytes),
        .windows => {
            const folder = try writeFolder(allocator, io, exe_path, out_dir, app_name ++ ".exe", &result.stripped_bytes);
            defer allocator.free(folder);
            if (options.windows_resources) {
                const exe = try std.fs.path.join(allocator, &.{ folder, app_name ++ ".exe" });
                defer allocator.free(exe);
                try stampWindowsExe(allocator, exe, options.version);
            }
            const zip_path = try std.fs.path.join(allocator, &.{ out_dir, assetName(options.target, .zip) });
            errdefer allocator.free(zip_path);
            _ = try publish_zip.write(allocator, io, folder, zip_path, .{ .prefix = app_name, .executable_name = app_name ++ ".exe" });
            result.archive_path = zip_path;
        },
        .linux => {
            const folder = try writeFolder(allocator, io, exe_path, out_dir, app_name, &result.stripped_bytes);
            defer allocator.free(folder);
            const tar_path = try std.fs.path.join(allocator, &.{ out_dir, assetName(options.target, .tarball) });
            errdefer allocator.free(tar_path);
            _ = try targz.write(allocator, io, folder, tar_path, .{ .prefix = app_name, .executable_name = app_name });
            result.archive_path = tar_path;
            result.appdir_path = try writeAppDir(allocator, io, exe_path, out_dir, options.version, &result.stripped_bytes);
        },
    }
    return result;
}

/// The Windows zip again, from the `zigame/` folder that `write` left and whose
/// program was signed since: every file goes in as it is, by the same writer.
/// On any machine. Caller frees the path.
pub fn zipSigned(allocator: Allocator, io: std.Io, folder: []const u8, out_dir: []const u8) ![]u8 {
    for ([_][]const u8{ app_name ++ ".exe", license_name, notices.notices_name }) |name| {
        const path = try std.fs.path.join(allocator, &.{ folder, name });
        defer allocator.free(path);
        try Dir.cwd().access(io, path, .{});
        if (std.mem.eql(u8, name, app_name ++ ".exe") and !try pe_signature.checkFile(io, path)) return Error.NotSigned;
    }
    try Dir.cwd().createDirPath(io, out_dir);
    const zip_path = try std.fs.path.join(allocator, &.{ out_dir, assetName(.windows_x86_64, .zip) });
    errdefer allocator.free(zip_path);
    _ = try publish_zip.write(allocator, io, folder, zip_path, .{ .prefix = app_name, .executable_name = app_name ++ ".exe" });
    return zip_path;
}

/// `<out>/zigame/`: the executable as `executable_name` and both licences —
/// what the Windows zip and the Linux tarball hold. Caller frees the path.
fn writeFolder(allocator: Allocator, io: std.Io, exe_path: []const u8, out_dir: []const u8, executable_name: []const u8, stripped: *u64) ![]u8 {
    const folder = try std.fs.path.join(allocator, &.{ out_dir, app_name });
    errdefer allocator.free(folder);
    try Dir.cwd().deleteTree(io, folder);
    try Dir.cwd().createDirPath(io, folder);
    stripped.* = try copyExecutable(allocator, io, exe_path, folder, executable_name);
    try writeLicences(allocator, io, folder);
    return folder;
}

/// Give the Windows copy at `exe_path` the editor's icon (`editor_icon.ico`)
/// and version resources (`zigame`, `version`, `publisher`), the way a
/// packaged game's launcher gets its own (`windows_resources.zig`). That is
/// this machine's Win32 resource API, a no-op elsewhere: a Windows zip is only
/// ever made on Windows, from the running zigame.exe. Explorer and the taskbar
/// show the icon, and so does the window (SDL's window class takes the
/// program's first icon).
pub fn stampWindowsExe(allocator: Allocator, exe_path: []const u8, version: []const u8) !void {
    if (@import("builtin").os.tag != .windows) return;
    const ico = try editor_icon.ico(allocator);
    defer allocator.free(ico);
    try windows_resources.stamp(allocator, exe_path, app_name, .{ .version = version, .author = publisher }, ico);
}

/// `<out>/zigame.app`. Caller frees the path.
fn writeMacApp(allocator: Allocator, io: std.Io, exe_path: []const u8, out_dir: []const u8, version: []const u8, stripped: *u64) ![]u8 {
    const app = try std.fs.path.join(allocator, &.{ out_dir, app_name ++ mac_app.app_suffix });
    errdefer allocator.free(app);
    // From scratch: a stale file in Contents/ would break the signature.
    try Dir.cwd().deleteTree(io, app);
    const contents = try std.fs.path.join(allocator, &.{ app, "Contents" });
    defer allocator.free(contents);
    const macos_dir = try std.fs.path.join(allocator, &.{ contents, "MacOS" });
    defer allocator.free(macos_dir);
    const resources = try std.fs.path.join(allocator, &.{ contents, "Resources" });
    defer allocator.free(resources);
    try Dir.cwd().createDirPath(io, macos_dir);
    try Dir.cwd().createDirPath(io, resources);

    stripped.* = try copyExecutable(allocator, io, exe_path, macos_dir, app_name);
    const plist = try renderInfoPlist(allocator, version);
    defer allocator.free(plist);
    try tree.writeFileInto(allocator, io, contents, "Info.plist", plist, false);
    try tree.writeFileInto(allocator, io, contents, "PkgInfo", mac_app.pkg_info, false);

    const icns = try editor_icon.icns(allocator);
    defer allocator.free(icns);
    try tree.writeFileInto(allocator, io, resources, app_name ++ ".icns", icns, false);
    try writeLicences(allocator, io, resources);
    return app;
}

/// `<out>/zigame.AppDir`, the folder appimagetool turns into the AppImage.
/// Caller frees the path.
fn writeAppDir(allocator: Allocator, io: std.Io, exe_path: []const u8, out_dir: []const u8, version: []const u8, stripped: *u64) ![]u8 {
    const appdir = try std.fs.path.join(allocator, &.{ out_dir, app_name ++ ".AppDir" });
    errdefer allocator.free(appdir);
    try Dir.cwd().deleteTree(io, appdir);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bin = try std.fs.path.join(arena, &.{ appdir, "usr", "bin" });
    const applications = try std.fs.path.join(arena, &.{ appdir, "usr", "share", "applications" });
    const icons = try std.fs.path.join(arena, &.{ appdir, "usr", "share", "icons", "hicolor", "256x256", "apps" });
    const doc = try std.fs.path.join(arena, &.{ appdir, "usr", "share", "doc", app_name });
    for ([_][]const u8{ bin, applications, icons, doc }) |dir| try Dir.cwd().createDirPath(io, dir);

    stripped.* = try copyExecutable(allocator, io, exe_path, bin, app_name);
    try tree.writeFileInto(allocator, io, appdir, "AppRun", app_run, true);
    const desktop = try renderDesktopEntry(allocator, version);
    defer allocator.free(desktop);
    try tree.writeFileInto(allocator, io, appdir, app_name ++ ".desktop", desktop, false);
    try tree.writeFileInto(allocator, io, applications, app_name ++ ".desktop", desktop, false);

    const icon = editor_icon.grid_256_png;
    try tree.writeFileInto(allocator, io, appdir, app_name ++ ".png", icon, false);
    try tree.writeFileInto(allocator, io, appdir, ".DirIcon", icon, false);
    try tree.writeFileInto(allocator, io, icons, app_name ++ ".png", icon, false);
    try writeLicences(allocator, io, doc);
    return appdir;
}

/// Copy the executable in as `name`, without its debug information (as a
/// packaged game's launcher is: `strip.zig`, which only ever rewrites an ELF
/// and keeps the symbol table, so a crash still names its functions), without
/// a Windows signature, which the stamp would void (`pe_signature.zig`), and
/// executable wherever the file system says so (a copy from a Windows checkout
/// carries no bit to copy). Returns the bytes the strip removed.
fn copyExecutable(allocator: Allocator, io: std.Io, exe_path: []const u8, directory: []const u8, name: []const u8) !u64 {
    const path = try std.fs.path.join(allocator, &.{ directory, name });
    defer allocator.free(path);
    // Never the source's own permissions: one installed read-only could not
    // be stripped or stamped as a copy.
    try copy_file.copyFile(Dir.cwd(), exe_path, Dir.cwd(), path, io, .{ .permissions = .executable_file });
    _ = try pe_signature.removeFile(io, path);
    const removed: u64 = switch (try strip.stripFile(allocator, io, path)) {
        .stripped => |done| done.removed(),
        .kept, .none => 0,
        .unchanged => |why| blk: {
            log.warn("{s} keeps its debug information: {s}", .{ path, why });
            break :blk 0;
        },
    };
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        var file = try Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        try file.setPermissions(io, .executable_file);
    }
    return removed;
}

/// `LICENSE` and `THIRD_PARTY_NOTICES.md`: the binary's own, embedded when it
/// was built (`notices.zig`).
fn writeLicences(allocator: Allocator, io: std.Io, directory: []const u8) !void {
    try tree.writeFileInto(allocator, io, directory, license_name, notices.license, false);
    try tree.writeFileInto(allocator, io, directory, notices.notices_name, notices.third_party, false);
}

/// `Contents/Info.plist` of `zigame.app`. Apple's version fields are numeric
/// (`metadata.macVersion`), so a pre-release tag is dropped there. Caller frees.
pub fn renderInfoPlist(allocator: Allocator, version: []const u8) ![]u8 {
    var short_buffer: [24]u8 = undefined;
    var build_buffer: [24]u8 = undefined;
    return std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleName</key>                  <string>{[name]s}</string>
        \\  <key>CFBundleDisplayName</key>           <string>{[name]s}</string>
        \\  <key>CFBundleIdentifier</key>            <string>{[id]s}</string>
        \\  <key>CFBundleExecutable</key>            <string>{[name]s}</string>
        \\  <key>CFBundleVersion</key>               <string>{[build]s}</string>
        \\  <key>CFBundleShortVersionString</key>    <string>{[short]s}</string>
        \\  <key>CFBundlePackageType</key>           <string>APPL</string>
        \\  <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
        \\  <key>CFBundleIconFile</key>              <string>{[name]s}</string>
        \\  <key>LSMinimumSystemVersion</key>        <string>{[minimum]s}</string>
        \\  <key>LSApplicationCategoryType</key>     <string>{[category]s}</string>
        \\  <key>NSHighResolutionCapable</key>       <true/>
        \\  <key>NSHumanReadableCopyright</key>      <string>{[copyright]s}</string>
        \\</dict>
        \\</plist>
        \\
    , .{
        .name = app_name,
        .id = bundle_id,
        .build = metadata.macBuildVersion(&build_buffer, version),
        .short = metadata.macVersion(&short_buffer, version),
        .minimum = mac_app.default_minimum_system_version,
        .category = mac_category,
        .copyright = copyright,
    });
}

/// What the AppImage runs. The runtime mounts the image and executes this;
/// the editor finds no launch file beside `usr/bin/zigame`, so it opens the
/// welcome sheet, and arguments pass through (`zigame-linux-x86_64.AppImage
/// --version`, `… mcp <dir>`).
pub const app_run =
    \\#!/bin/sh
    \\# AppRun - what the zigame AppImage runs (src/package/editor_downloads.zig).
    \\HERE="$(dirname "$(readlink -f "$0")")"
    \\exec "$HERE/usr/bin/zigame" "$@"
    \\
;

/// `zigame.desktop`: the menu entry appimagetool insists on. Caller frees.
pub fn renderDesktopEntry(allocator: Allocator, version: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Desktop Entry]
        \\Type=Application
        \\Name={[name]s}
        \\GenericName=Game engine
        \\Comment=Make games with your coding agent
        \\Exec={[name]s}
        \\Icon={[name]s}
        \\Categories={[categories]s}
        \\Terminal=false
        \\X-AppImage-Version={[version]s}
        \\
    , .{ .name = app_name, .categories = desktop_categories, .version = version });
}

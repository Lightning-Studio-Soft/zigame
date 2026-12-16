//! **Linux** — the rule (4): `.tar.gz` first, AppImage second.
//!
//! ```
//! <out>/<Name>-linux-x86_64.tar.gz   the bundle, unpacking to <Name>/
//! <out>/make_appimage.sh             AppDir + appimagetool
//! <out>/AppRun                       what the AppImage exec's
//! <out>/<slug>.desktop               the menu entry appimagetool insists on
//! ```
//!
//! The tarball is the artefact: two commands for the player, no tooling, every
//! distribution, and what itch.io and Steam actually hand out. The AppImage
//! buys one thing on top — a menu entry and an icon — and costs a download of
//! `appimagetool`, which is why the script is **emitted** here: this file
//! fetches nothing. `platform_tools.zig` builds the same AppDir and runs an
//! appimagetool that is already on the machine.
//!
//! Unlike macOS, no engine change is needed: the AppDir keeps `game/` and
//! `zigame-launch.json` beside the binary in `usr/bin`, which is the ordinary
//! launcher rule (`launch.findNear`, first place tried).
//!
//! **The two traps, both in the emitted script's own comments:**
//!   1. **glibc.** An AppImage bundles no libc, so it inherits the rule the
//!      folder bundle already has — build on the oldest distribution you intend
//!      to support. AppImage does not solve this; only musl or an old builder
//!      does.
//!   2. **libfuse2.** Running a type-2 AppImage needs FUSE 2, which Ubuntu
//!      22.04 and later no longer install. `--appimage-extract-and-run` is the
//!      fallback, and recent `appimagetool` releases can emit a static runtime
//!      that needs no FUSE — check which one the pinned release uses before
//!      promising anyone a double-click.
const std = @import("std");
const launch_mod = @import("launch.zig");
const name_mod = @import("name.zig");
const targz = @import("targz.zig");
const tree = @import("tree.zig");
const runtimes = @import("runtimes.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The emitted AppImage script.
pub const appimage_script_name = "make_appimage.sh";

/// The emitted AppDir entry point.
pub const apprun_name = "AppRun";

/// Architecture in the tarball's name. `zigame build` copies the running
/// binary, so a Linux artefact is built on Linux and this is what it is.
pub const default_arch = "x86_64";

/// The appimagetool `make_appimage.sh` and the publish workflow's Linux job
/// download: a numbered release, not `continuous`, so the same tag builds the
/// same AppImage. Bump the URL and the hash together, by hand.
pub const appimagetool_url = "https://github.com/AppImage/appimagetool/releases/download/1.9.0/appimagetool-x86_64.AppImage";

/// Side of the placeholder icon an AppImage gets when the game has none
/// (appimagetool refuses an AppDir without one, and 256 is its minimum).
pub const placeholder_icon_size: u32 = 256;

/// The bundle's generated `icon.png`, else a plain placeholder (an AppImage
/// without an icon is refused by appimagetool). Caller frees.
pub fn appImageIcon(allocator: Allocator, io: std.Io, bundle_root: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ bundle_root, "icon.png" });
    defer allocator.free(path);
    if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20))) |bytes| return bytes else |_| {}
    const side = placeholder_icon_size;
    const pixels = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(pixels);
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        pixels[index..][0..4].* = .{ 0x3b, 0x82, 0xf6, 0xff };
    }
    return @import("../image/png.zig").encodeRgba(allocator, side, side, pixels);
}

/// SHA-256 of `appimagetool_url`'s file (12,632,352 bytes, fetched 2026-11-12;
/// the release publishes no digest of its own). A download that differs is not run.
pub const appimagetool_sha256 = "46fdd785094c7f6e545b61afcfb0f3d98d8eab243f644b4b17698c01d06083d1";

pub const Options = struct {
    /// The game's display name; put through the packaging name rule.
    name: []const u8,
    /// Goes in the file name and in `X-AppImage-Version`.
    version: ?[]const u8 = null,
    /// File name of the launcher inside the bundle; null derives `<Name>`, and
    /// falls back to `<Name>.exe` when that is what the bundle holds.
    executable_name: ?[]const u8 = null,
    /// Architecture tag in the artefact's name.
    arch: []const u8 = default_arch,
    /// `.tar.gz`, or a plain `.tar` when a pin has no compressor.
    compression: targz.Compression = .gzip,
    /// Also emit `make_appimage.sh`, `AppRun` and the `.desktop` file.
    appimage_recipe: bool = true,
    /// The platform the tarball is for. When set, it must be a
    /// Linux one (`error.NotALinuxTarget`), it names the arch, and the bundle's
    /// launcher must be an ELF executable (`error.LauncherNotForTarget`) — the
    /// check that stops a Windows `.exe` from shipping in a Linux tarball.
    target: ?runtimes.Target = null,
};

/// What `write` produced. Every string is owned by `allocator`.
pub const Result = struct {
    allocator: Allocator,
    /// The tarball.
    archive_path: []u8,
    /// The emitted `make_appimage.sh`, when one was asked for.
    script_path: ?[]u8,
    /// The lower-case identity used for the `.desktop` file and the AppImage.
    slug: []u8,
    archive: targz.Result,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.archive_path);
        if (self.script_path) |path| self.allocator.free(path);
        self.allocator.free(self.slug);
        self.* = undefined;
    }
};

pub const Error = error{
    /// The name has no usable characters left (`--name` needed).
    EmptyName,
    /// `bundle_dir` is not a `zigame build` bundle (no `zigame-launch.json`).
    NotABundle,
    /// `target` names a platform that is not Linux.
    NotALinuxTarget,
    /// `target` is set and the bundle's launcher is not an ELF executable.
    LauncherNotForTarget,
};

/// Write `<out_dir>/<Name>-linux-<arch>.tar.gz` from the folder bundle at
/// `bundle_dir`, plus the AppImage recipe beside it.
pub fn write(allocator: Allocator, io: std.Io, bundle_dir: []const u8, out_dir: []const u8, options: Options) !Result {
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const app_name = name_mod.sanitize(&name_buffer, options.name);
    if (app_name.len == 0) return Error.EmptyName;

    const launch_path = try std.fs.path.join(allocator, &.{ bundle_dir, launch_mod.file_name });
    defer allocator.free(launch_path);
    if (!tree.exists(io, launch_path)) return Error.NotABundle;
    const saved = try @import("metadata.zig").read(allocator, io, bundle_dir);
    defer saved.deinit();
    const game_version = options.version orelse saved.value.version;
    if (!@import("../project/metadata_settings.zig").validVersion(game_version)) return error.InvalidMetadataSettings;

    const launcher = try findLauncher(allocator, io, bundle_dir, app_name, options.executable_name);
    defer allocator.free(launcher);
    const arch = if (options.target) |target| blk: {
        if (target.os() != .linux) return Error.NotALinuxTarget;
        const launcher_path = try std.fs.path.join(allocator, &.{ bundle_dir, launcher });
        defer allocator.free(launcher_path);
        if (try runtimes.formatOfFile(io, launcher_path) != .elf) return Error.LauncherNotForTarget;
        break :blk target.arch();
    } else options.arch;

    // The archive holds `<Name>/…`, so unpacking makes a folder rather than
    // spraying a launcher and a `game/` into whatever directory the player is
    // standing in.
    const file_name = try std.fmt.allocPrint(allocator, "{s}-linux-{s}{s}", .{
        app_name,
        arch,
        options.compression.extension(),
    });
    defer allocator.free(file_name);
    const archive_path = try std.fs.path.join(allocator, &.{ out_dir, file_name });
    errdefer allocator.free(archive_path);
    const archive = try targz.write(allocator, io, bundle_dir, archive_path, .{
        .prefix = app_name,
        .executable_name = launcher,
        .compression = options.compression,
    });

    var slug_buffer: [name_mod.max_len]u8 = undefined;
    const slug_text = slugify(&slug_buffer, app_name);
    const slug = try allocator.dupe(u8, if (slug_text.len > 0) slug_text else "game");
    errdefer allocator.free(slug);

    var script_path: ?[]u8 = null;
    errdefer if (script_path) |path| allocator.free(path);
    if (options.appimage_recipe) {
        const fields = RecipeFields{
            .name = app_name,
            .version = game_version,
            .arch = arch,
            .slug = slug,
            .launcher = launcher,
            .archive = file_name,
        };
        const script = try renderAppImageScript(allocator, fields);
        defer allocator.free(script);
        try tree.writeFileInto(allocator, io, out_dir, appimage_script_name, script, true);

        const apprun = try renderAppRun(allocator, fields);
        defer allocator.free(apprun);
        try tree.writeFileInto(allocator, io, out_dir, apprun_name, apprun, true);

        const desktop = try renderDesktopEntry(allocator, fields);
        defer allocator.free(desktop);
        const desktop_name = try std.fmt.allocPrint(allocator, "{s}.desktop", .{slug});
        defer allocator.free(desktop_name);
        try tree.writeFileInto(allocator, io, out_dir, desktop_name, desktop, false);

        // The script takes the game's own icon from the tarball; a game with
        // none gets the placeholder `zigame build`'s own appimagetool run uses,
        // beside the script, where the script looks next.
        const own_icon = try std.fs.path.join(allocator, &.{ bundle_dir, "icon.png" });
        defer allocator.free(own_icon);
        if (!tree.exists(io, own_icon)) {
            const icon = try appImageIcon(allocator, io, bundle_dir);
            defer allocator.free(icon);
            try tree.writeFileInto(allocator, io, out_dir, "icon.png", icon, false);
        }

        script_path = try std.fs.path.join(allocator, &.{ out_dir, appimage_script_name });
    }

    return .{
        .allocator = allocator,
        .archive_path = archive_path,
        .script_path = script_path,
        .slug = slug,
        .archive = archive,
    };
}

/// The launcher's file name inside the bundle. Caller frees.
fn findLauncher(allocator: Allocator, io: std.Io, bundle_dir: []const u8, app_name: []const u8, given: ?[]const u8) ![]u8 {
    if (given) |name| return allocator.dupe(u8, name);
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", ".exe" }) |extension| {
        const path = std.fmt.bufPrint(&path_buffer, "{s}{c}{s}{s}", .{
            bundle_dir,
            std.fs.path.sep,
            app_name,
            extension,
        }) catch continue;
        if (tree.exists(io, path)) return std.fmt.allocPrint(allocator, "{s}{s}", .{ app_name, extension });
    }
    // Nothing found: name what a Linux bundle would hold, so the recipe still
    // reads correctly. Only the executable bit is at stake.
    return allocator.dupe(u8, app_name);
}

/// A lower-case identity: letters and digits kept, every other byte a single
/// `-`, trimmed. The result borrows `buffer`.
pub fn slugify(buffer: *[name_mod.max_len]u8, raw: []const u8) []const u8 {
    var length: usize = 0;
    var owed_separator = false;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            owed_separator = true;
            continue;
        }
        if (owed_separator) {
            owed_separator = false;
            if (length > 0 and length < buffer.len) {
                buffer[length] = '-';
                length += 1;
            }
        }
        if (length == buffer.len) break;
        buffer[length] = std.ascii.toLower(byte);
        length += 1;
    }
    return std.mem.trim(u8, buffer[0..length], "-");
}

/// Everything the emitted Linux scripts need baked in.
pub const RecipeFields = struct {
    name: []const u8,
    version: []const u8,
    arch: []const u8 = default_arch,
    /// Lower-case identity for the `.desktop` file and the AppImage name.
    slug: []const u8,
    /// The launcher's file name inside the bundle.
    launcher: []const u8,
    /// The tarball beside the script.
    archive: []const u8,
};

/// Render `make_appimage.sh`. Caller frees.
pub fn renderAppImageScript(allocator: Allocator, fields: RecipeFields) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\#!/usr/bin/env bash
        \\# {[name]s} - AppImage, from the tarball beside this script. Written by
        \\# `zigame build`; run it ON LINUX.
        \\#
        \\#   ./{[script]s}
        \\#
        \\# The tarball ({[archive]s}) is already the shippable artefact: the
        \\# player unpacks it and runs ./{[launcher]s}. An AppImage buys one file plus a
        \\# menu entry and an icon, and costs the download below.
        \\set -euo pipefail
        \\cd "$(dirname "$0")"
        \\
        \\NAME="{[name]s}"
        \\VERSION="{[version]s}"
        \\SLUG="{[slug]s}"
        \\ARCH="{[arch]s}"
        \\ARCHIVE="{[archive]s}"
        \\APPDIR="build/$NAME.AppDir"
        \\
        \\# --- appimagetool -------------------------------------------------------------
        \\# One MIT-licensed AppImage (~12 MB), pinned: a numbered release and its
        \\# SHA-256. A cached copy that does not match is fetched again, and a download
        \\# that does not match is never run.
        \\TOOL_URL="{[tool_url]s}"
        \\TOOL_SHA256="{[tool_sha256]s}"
        \\TOOL="${{XDG_CACHE_HOME:-$HOME/.cache}}/zigame/appimagetool-$ARCH.AppImage"
        \\if ! echo "$TOOL_SHA256  $TOOL" | sha256sum -c --status - 2>/dev/null; then
        \\  mkdir -p "$(dirname "$TOOL")"
        \\  curl -fL --retry 3 "$TOOL_URL" -o "$TOOL.part"
        \\  if ! echo "$TOOL_SHA256  $TOOL.part" | sha256sum -c --status -; then
        \\    rm -f "$TOOL.part"
        \\    echo "appimagetool's download does not match its pinned SHA-256; not running it" >&2
        \\    exit 1
        \\  fi
        \\  mv "$TOOL.part" "$TOOL"
        \\fi
        \\chmod +x "$TOOL"
        \\
        \\# --- AppDir -------------------------------------------------------------------
        \\#   <Name>.AppDir/
        \\#     AppRun                      what gets exec'd
        \\#     <slug>.desktop  <slug>.png  what appimagetool insists on
        \\#     usr/bin/{[launcher]s}
        \\#     usr/bin/game/               the project
        \\#     usr/bin/zigame-launch.json  the launch file
        \\#
        \\# game/ and zigame-launch.json sit BESIDE the binary, so the ordinary launcher
        \\# rule applies unchanged - no ../Resources case as on macOS.
        \\rm -rf build && mkdir -p "$APPDIR/usr/bin" \
        \\    "$APPDIR/usr/share/applications" \
        \\    "$APPDIR/usr/share/icons/hicolor/256x256/apps"
        \\
        \\tar -xzf "$ARCHIVE" -C build
        \\cp -R "build/$NAME/." "$APPDIR/usr/bin/"
        \\chmod +x "$APPDIR/usr/bin/{[launcher]s}"
        \\
        \\cp "$SLUG.desktop" "$APPDIR/$SLUG.desktop"
        \\cp "$SLUG.desktop" "$APPDIR/usr/share/applications/"
        \\cp {[apprun]s} "$APPDIR/AppRun"
        \\chmod +x "$APPDIR/AppRun"
        \\
        \\# A 256x256 PNG is the MINIMUM appimagetool accepts; without one it fails.
        \\if [ -f "build/$NAME/icon.png" ]; then
        \\  cp "build/$NAME/icon.png" "$APPDIR/$SLUG.png"
        \\  cp "build/$NAME/icon.png" "$APPDIR/usr/share/icons/hicolor/256x256/apps/$SLUG.png"
        \\elif [ -f icon.png ]; then
        \\  cp icon.png "$APPDIR/$SLUG.png"
        \\  cp icon.png "$APPDIR/usr/share/icons/hicolor/256x256/apps/$SLUG.png"
        \\else
        \\  echo "no icon.png beside this script - put a 256x256 (or larger) PNG here" >&2
        \\  exit 1
        \\fi
        \\
        \\ARCH="$ARCH" "$TOOL" "$APPDIR" "$SLUG-$VERSION-$ARCH.AppImage"
        \\chmod +x "$SLUG-$VERSION-$ARCH.AppImage"
        \\
        \\# --- verify -------------------------------------------------------------------
        \\# Two simulated seconds, then exit. Add --appimage-extract-and-run if this box
        \\# has no libfuse2 (see the traps below).
        \\./"$SLUG-$VERSION-$ARCH.AppImage" --seconds 2
        \\echo "built $SLUG-$VERSION-$ARCH.AppImage"
        \\
        \\# --- the two traps ------------------------------------------------------------
        \\# 1. glibc. An AppImage bundles no libc, so it inherits zigame's existing rule:
        \\#    build on the OLDEST distribution you intend to support. AppImage does not
        \\#    solve this; only static musl or an old builder does.
        \\# 2. libfuse2. Running a type-2 AppImage needs FUSE 2, which Ubuntu 22.04+ no
        \\#    longer installs. Fallback: ./x.AppImage --appimage-extract-and-run. Newer
        \\#    appimagetool releases can emit a static runtime that needs no FUSE - check
        \\#    which runtime the release you pinned uses before promising a double-click.
        \\#
        \\# .deb pulls in a distribution matrix for a game with no dependencies to declare;
        \\# Flatpak is the right long-term menu-entry answer but needs a manifest, a
        \\# runtime pin and a Flathub submission. Order: .tar.gz -> AppImage -> Flatpak.
        \\
    , .{
        .name = fields.name,
        .version = fields.version,
        .arch = fields.arch,
        .slug = fields.slug,
        .launcher = fields.launcher,
        .archive = fields.archive,
        .script = appimage_script_name,
        .apprun = apprun_name,
        .tool_url = appimagetool_url,
        .tool_sha256 = appimagetool_sha256,
    });
}

/// Render `AppRun`. Caller frees.
///
/// A shell script rather than a symlink to `usr/bin/<Name>`: the tarball and
/// this file are written on whatever machine ran `zigame build` (Windows
/// included), and a symlink does not survive that. It also gives one place to
/// hang a `LD_LIBRARY_PATH` if a future build ever ships a shared library.
pub fn renderAppRun(allocator: Allocator, fields: RecipeFields) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\# AppRun - what an AppImage exec's. Written by `zigame build`.
        \\#
        \\# The launcher resolves its project from the EXECUTABLE's directory, never the
        \\# working directory, so `game/` and `zigame-launch.json` are found wherever the
        \\# AppImage happens to be mounted. Arguments are passed through, which is what
        \\# makes `./x.AppImage --seconds 2` a usable smoke test.
        \\HERE="$(dirname "$(readlink -f "$0")")"
        \\exec "$HERE/usr/bin/{[launcher]s}" "$@"
        \\
    , .{ .launcher = fields.launcher });
}

/// Render `<slug>.desktop`. Caller frees.
pub fn renderDesktopEntry(allocator: Allocator, fields: RecipeFields) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Desktop Entry]
        \\Type=Application
        \\Name={[name]s}
        \\Comment={[name]s}
        \\Exec={[launcher]s}
        \\Icon={[slug]s}
        \\Categories=Game;
        \\Terminal=false
        \\X-AppImage-Version={[version]s}
        \\
    , .{
        .name = fields.name,
        .launcher = fields.launcher,
        .slug = fields.slug,
        .version = fields.version,
    });
}

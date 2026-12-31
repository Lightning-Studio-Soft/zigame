//! **macOS `.app` + `.dmg`** — the second artefact of the rule, built from
//! the folder bundle with no third-party tooling.
//!
//! ```
//! <out>/<Name>.app/
//!   Contents/
//!     Info.plist                  CFBundleExecutable, identifier, version ...
//!     PkgInfo                     the eight bytes `APPL????`
//!     MacOS/<Name>                the launcher, and nothing else
//!     Resources/
//!       zigame-launch.json        what it plays and in what window
//!       game/                     the project, verbatim
//!       THIRD_PARTY_NOTICES.md    the licences (notices.zig), and zigame-LICENSE.txt
//!       CREDITS.md                the bundle's, when it has one
//! <out>/make_dmg.sh               hdiutil (+ an ad-hoc codesign when the app has no valid signature)
//! ```
//!
//! **Why `Resources/` and not `MacOS/`:** `codesign` treats everything in
//! `Contents/MacOS` as code and refuses a bundle that keeps data there, so the
//! game cannot live beside its executable the way it does on Windows and Linux.
//! That is exactly why `launch.findNear` looks in `../Resources` as well —
//! without it a `.app` starts and finds no game.
//!
//! **What this does not do:** it never runs `hdiutil`, `codesign` or
//! `notarytool` — those exist only on macOS. `write` produces the bundle *and*
//! the script; a Mac runs the script, or `platform_tools.zig` runs `hdiutil`
//! when it is there. The launcher inside is whatever executable the folder
//! bundle holds; a bundle built for `macos-aarch64` holds the pinned macOS
//! runtime (`runtimes.zig`), and `Options.target` checks it is Mach-O.
const std = @import("std");
const launch_mod = @import("launch.zig");
const name_mod = @import("name.zig");
const tree = @import("tree.zig");
const runtimes = @import("runtimes.zig");
const notices = @import("notices.zig");
const credits_name = @import("../assets/credits.zig").markdown_name;

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Extension of the bundle directory.
pub const app_suffix = ".app";

/// The emitted script that turns the `.app` into a `.dmg` on a Mac.
pub const dmg_script_name = "make_dmg.sh";

/// Reverse-DNS prefix of the default bundle identifier.
pub const bundle_id_prefix = "dev.zigame";

/// `Contents/PkgInfo`: the four-byte package type and the four-byte creator
/// code, "no creator" being four question marks. Finder still reads it.
pub const pkg_info = "APPL????";

/// The oldest macOS the bundle claims to run on. 11.0 is the first release with
/// an arm64 Metal stack worth shipping against.
pub const default_minimum_system_version = "11.0";

pub const Options = struct {
    /// The game's display name; put through the packaging name rule, so the
    /// `.app`, the executable inside it and `CFBundleName` cannot disagree.
    name: []const u8,
    /// Reverse-DNS identifier. Null derives `dev.zigame.<slug of name>`.
    bundle_id: ?[]const u8 = null,
    /// `CFBundleVersion` and `CFBundleShortVersionString`.
    version: ?[]const u8 = null,
    /// File name of the launcher inside the folder bundle. Null looks for
    /// `<Name>` and then `<Name>.exe`, which is what `zigame build` writes on
    /// macOS and on Windows respectively.
    executable_name: ?[]const u8 = null,
    /// `LSMinimumSystemVersion`.
    minimum_system_version: []const u8 = default_minimum_system_version,
    /// The platform the `.app` is for. When set, the bundle's
    /// launcher must be a Mach-O executable (`error.LauncherNotForTarget`).
    target: ?runtimes.Target = null,
};

/// What `write` produced. Every string is owned by `allocator`.
pub const Result = struct {
    allocator: Allocator,
    /// The `.app` directory.
    path: []u8,
    /// The emitted `make_dmg.sh`.
    script_path: []u8,
    /// The identifier written into `Info.plist`.
    bundle_id: []u8,
    /// Files and bytes under `Contents/` (the launcher included).
    files: usize,
    bytes: u64,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.path);
        self.allocator.free(self.script_path);
        self.allocator.free(self.bundle_id);
        self.* = undefined;
    }
};

pub const Error = error{
    /// The name has no usable characters left (`--name` needed).
    EmptyName,
    /// `bundle_dir` holds no launcher executable to put in `Contents/MacOS`.
    LauncherNotFound,
    /// `bundle_dir` is not a `zigame build` bundle (no `zigame-launch.json`).
    NotABundle,
    /// `target` is set and the bundle's launcher is not a Mach-O executable
    /// (or `target` is not a macOS one).
    LauncherNotForTarget,
};

/// Write `<out_dir>/<Name>.app` from the folder bundle at `bundle_dir`, plus
/// `make_dmg.sh` beside it. An existing `.app` of the same name is replaced.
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
    var version_buffer: [24]u8 = undefined;
    const native_version = @import("metadata.zig").macVersion(&version_buffer, game_version);
    var build_version_buffer: [24]u8 = undefined;
    const build_version = @import("metadata.zig").macBuildVersion(&build_version_buffer, game_version);
    const icon_source = try std.fs.path.join(allocator, &.{ bundle_dir, "icon.icns" });
    defer allocator.free(icon_source);
    if (saved.value.icon.len > 0 and !tree.exists(io, icon_source)) return error.MissingIcon;

    var launcher_buffer: [name_mod.max_len + 8]u8 = undefined;
    const launcher = try findLauncher(io, &launcher_buffer, bundle_dir, app_name, options.executable_name);
    if (options.target) |target| {
        const launcher_path = try std.fs.path.join(allocator, &.{ bundle_dir, launcher });
        defer allocator.free(launcher_path);
        if (target.os() != .macos or try runtimes.formatOfFile(io, launcher_path) != .mach_o) return Error.LauncherNotForTarget;
    }

    // 1. The tree, from scratch: a stale `Contents/` must not survive a rebuild.
    const folder = try std.fmt.allocPrint(allocator, "{s}{s}", .{ app_name, app_suffix });
    defer allocator.free(folder);
    const app_path = try std.fs.path.join(allocator, &.{ out_dir, folder });
    errdefer allocator.free(app_path);
    try Dir.cwd().deleteTree(io, app_path);
    const contents = try std.fs.path.join(allocator, &.{ app_path, "Contents" });
    defer allocator.free(contents);
    const macos_dir = try std.fs.path.join(allocator, &.{ contents, "MacOS" });
    defer allocator.free(macos_dir);
    const resources_dir = try std.fs.path.join(allocator, &.{ contents, launch_mod.resources_dir_name });
    defer allocator.free(resources_dir);
    try Dir.cwd().createDirPath(io, macos_dir);
    try Dir.cwd().createDirPath(io, resources_dir);

    var totals = tree.Totals{};

    // 2. `Contents/MacOS/<Name>` — the launcher, under the name
    //    `CFBundleExecutable` gives, with no extension (macOS has none).
    const launcher_source = try std.fs.path.join(allocator, &.{ bundle_dir, launcher });
    defer allocator.free(launcher_source);
    totals.bytes += try tree.copyFileInto(allocator, io, launcher_source, macos_dir, app_name);
    totals.files += 1;
    try makeExecutable(io, macos_dir, app_name);

    // 3. `Contents/Resources/` — the launch file and the game beside it, which
    //    is the layout `launch.findNear` reaches through `../Resources`. The
    //    launch file is the bundle's, less the updater: what that puts into an
    //    app ends the app's signature.
    const launch_bytes = try Dir.cwd().readFileAlloc(io, launch_path, allocator, .limited(launch_mod.max_bytes));
    defer allocator.free(launch_bytes);
    var parsed = try launch_mod.parse(allocator, launch_bytes);
    defer parsed.deinit();
    var app_config = parsed.value;
    app_config.update = null;
    const launch_json = try launch_mod.render(allocator, app_config);
    defer allocator.free(launch_json);
    try tree.writeFileInto(allocator, io, resources_dir, launch_mod.file_name, launch_json, false);
    totals.files += 1;
    totals.bytes += launch_json.len;

    const game_source = try std.fs.path.join(allocator, &.{ bundle_dir, launch_mod.default_project_dir });
    defer allocator.free(game_source);
    const game_target = try std.fs.path.join(allocator, &.{ resources_dir, launch_mod.default_project_dir });
    defer allocator.free(game_target);
    const game_totals = try tree.copyDir(allocator, io, game_source, game_target);
    totals.files += game_totals.files;
    totals.bytes += game_totals.bytes;
    if (saved.value.icon.len > 0) {
        const icon_name = try std.fmt.allocPrint(allocator, "{s}.icns", .{app_name});
        defer allocator.free(icon_name);
        totals.bytes += try tree.copyFileInto(allocator, io, icon_source, resources_dir, icon_name);
        totals.files += 1;
    }
    // The licences of what the launcher is built from, and the game's own
    // credits, which the folder bundle keeps at its root (docs/PACKAGING.md ->
    // "Licences and notices").
    const written = try notices.writeInto(allocator, io, resources_dir);
    totals.files += written.files;
    totals.bytes += written.bytes;
    const credits_source = try std.fs.path.join(allocator, &.{ bundle_dir, credits_name });
    defer allocator.free(credits_source);
    if (tree.exists(io, credits_source)) {
        totals.bytes += try tree.copyFileInto(allocator, io, credits_source, resources_dir, credits_name);
        totals.files += 1;
    }

    // 4. `Contents/Info.plist` and `Contents/PkgInfo`.
    const bundle_id = if (options.bundle_id) |given|
        try allocator.dupe(u8, given)
    else
        try defaultBundleId(allocator, app_name);
    errdefer allocator.free(bundle_id);
    const plist = try renderInfoPlist(allocator, .{
        .name = app_name,
        .executable = app_name,
        .bundle_id = bundle_id,
        .version = native_version,
        .build_version = build_version,
        .game_version = game_version,
        .author = saved.value.author,
        .minimum_system_version = options.minimum_system_version,
    });
    defer allocator.free(plist);
    try tree.writeFileInto(allocator, io, contents, "Info.plist", plist, false);
    try tree.writeFileInto(allocator, io, contents, "PkgInfo", pkg_info, false);
    totals.files += 2;
    totals.bytes += plist.len + pkg_info.len;

    // 5. The script a Mac runs to turn all of that into a `.dmg`.
    const script = try renderDmgScript(allocator, .{
        .name = app_name,
        .version = game_version,
        .bundle_id = bundle_id,
    });
    defer allocator.free(script);
    try tree.writeFileInto(allocator, io, out_dir, dmg_script_name, script, true);
    const script_path = try std.fs.path.join(allocator, &.{ out_dir, dmg_script_name });
    errdefer allocator.free(script_path);

    return .{
        .allocator = allocator,
        .path = app_path,
        .script_path = script_path,
        .bundle_id = bundle_id,
        .files = totals.files,
        .bytes = totals.bytes,
    };
}

/// The launcher inside the folder bundle: what the caller named, else `<Name>`
/// (a macOS build), else `<Name>.exe` (a Windows one — the shape is still
/// written, so the layout can be built and tested anywhere).
fn findLauncher(
    io: std.Io,
    buffer: *[name_mod.max_len + 8]u8,
    bundle_dir: []const u8,
    app_name: []const u8,
    given: ?[]const u8,
) Error![]const u8 {
    if (given) |name| return name;
    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", ".exe" }) |extension| {
        const candidate = std.fmt.bufPrint(buffer, "{s}{s}", .{ app_name, extension }) catch continue;
        const path = std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ bundle_dir, std.fs.path.sep, candidate }) catch continue;
        if (tree.exists(io, path)) return candidate;
    }
    return Error.LauncherNotFound;
}

/// Set the executable bit where the file system has one. `copyFile` carries the
/// source's permissions, and a Windows source has none to carry.
fn makeExecutable(io: std.Io, directory: []const u8, file_name: []const u8) !void {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return;
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ directory, std.fs.path.sep, file_name }) catch return;
    var file = try Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    try file.setPermissions(io, .executable_file);
}

/// `dev.zigame.<slug>`: the identifier Apple wants when nobody has registered
/// one. Caller frees.
pub fn defaultBundleId(allocator: Allocator, app_name: []const u8) ![]u8 {
    var buffer: [name_mod.max_len]u8 = undefined;
    const slug = slugify(&buffer, app_name);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ bundle_id_prefix, if (slug.len > 0) slug else "game" });
}

/// A reverse-DNS label: lower-case ASCII letters and digits, every other byte a
/// single `-`, trimmed at both ends. The result borrows `buffer`.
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

/// Everything `Info.plist` says about the bundle.
pub const PlistFields = struct {
    name: []const u8,
    /// `CFBundleExecutable`: the file name inside `Contents/MacOS`.
    executable: []const u8,
    bundle_id: []const u8,
    version: []const u8,
    build_version: []const u8 = "",
    game_version: []const u8 = "",
    author: []const u8 = "",
    minimum_system_version: []const u8 = default_minimum_system_version,
    /// Finder's category; a game is not a document editor.
    category: []const u8 = "public.app-category.games",
};

/// Render Contents/Info.plist. Escape every string, including saved Unicode attribution.
pub fn renderInfoPlist(allocator: Allocator, fields: PlistFields) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const escape = @import("metadata.zig").xml;
    const safe = .{
        .name = try escape(arena.allocator(), fields.name),
        .executable = try escape(arena.allocator(), fields.executable),
        .bundle_id = try escape(arena.allocator(), fields.bundle_id),
        .version = try escape(arena.allocator(), fields.version),
        .build_version = try escape(arena.allocator(), if (fields.build_version.len > 0) fields.build_version else fields.version),
        .game_version = try escape(arena.allocator(), if (fields.game_version.len > 0) fields.game_version else fields.version),
        .author = try escape(arena.allocator(), fields.author),
        .minimum_system_version = try escape(arena.allocator(), fields.minimum_system_version),
        .category = try escape(arena.allocator(), fields.category),
    };
    return std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleName</key>                  <string>{[name]s}</string>
        \\  <key>CFBundleDisplayName</key>           <string>{[name]s}</string>
        \\  <key>CFBundleIdentifier</key>            <string>{[bundle_id]s}</string>
        \\  <key>CFBundleExecutable</key>            <string>{[executable]s}</string>
        \\  <key>CFBundleVersion</key>               <string>{[build_version]s}</string>
        \\  <key>CFBundleShortVersionString</key>    <string>{[version]s}</string>
        \\  <key>ZigameGameVersion</key>              <string>{[game_version]s}</string>
        \\  <key>ZigameAuthor</key>                   <string>{[author]s}</string>
        \\  <key>CFBundlePackageType</key>           <string>APPL</string>
        \\  <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
        \\  <key>CFBundleIconFile</key>              <string>{[name]s}</string>
        \\  <key>LSMinimumSystemVersion</key>        <string>{[minimum_system_version]s}</string>
        \\  <key>LSApplicationCategoryType</key>     <string>{[category]s}</string>
        \\  <key>NSHighResolutionCapable</key>       <true/>
        \\</dict>
        \\</plist>
        \\
    , safe);
}

/// What the emitted `make_dmg.sh` needs baked in.
pub const DmgFields = struct {
    name: []const u8,
    version: []const u8,
    bundle_id: []const u8,
    script: []const u8 = dmg_script_name,
};

/// Render `make_dmg.sh`: the launcher's executable bit (a Windows file system drops it), an
/// ad-hoc `codesign` unless the app has a valid signature, the `hdiutil` step, and
/// the real signing/notarisation commands as comments. Caller frees.
pub fn renderDmgScript(allocator: Allocator, fields: DmgFields) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\#!/usr/bin/env bash
        \\# {[name]s} - .app -> .dmg. Written by `zigame build`; run it ON A MAC, in the
        \\# folder that holds "{[name]s}.app" (hdiutil and codesign ship with macOS).
        \\#
        \\#   ./{[script]s}            # a .dmg anyone can mount and drag to Applications
        \\#   ./{[script]s} --sign     # ...with a new ad-hoc signature (this machine only)
        \\#
        \\# The .app is already built: Contents/MacOS/{[name]s} is the launcher and
        \\# Contents/Resources/ holds zigame-launch.json + game/. Nothing here rebuilds it.
        \\set -euo pipefail
        \\
        \\NAME="{[name]s}"
        \\VERSION="{[version]s}"
        \\BUNDLE_ID="{[bundle_id]s}"
        \\APP="$NAME.app"
        \\STAGE="dmg-stage"
        \\DMG="$NAME-$VERSION.dmg"
        \\
        \\cd "$(dirname "$0")"
        \\[ -d "$APP" ] || {{ echo "no $APP beside this script" >&2; exit 1; }}
        \\
        \\# A copy that went through Windows has lost the launcher's executable bit.
        \\chmod +x "$APP/Contents/MacOS/$NAME"
        \\
        \\# --- icon (optional) ----------------------------------------------------------
        \\# Drop a 1024x1024 icon.png beside this script and it becomes $NAME.icns, which
        \\# Info.plist already names (CFBundleIconFile).
        \\if [ ! -f "$APP/Contents/Resources/$NAME.icns" ] && [ -f icon.png ]; then
        \\  rm -rf icon.iconset && mkdir -p icon.iconset
        \\  for size in 16 32 128 256 512; do
        \\    sips -z $size $size icon.png --out "icon.iconset/icon_${{size}}x${{size}}.png" >/dev/null
        \\    sips -z $((size*2)) $((size*2)) icon.png --out "icon.iconset/icon_${{size}}x${{size}}@2x.png" >/dev/null
        \\  done
        \\  iconutil -c icns icon.iconset -o "$APP/Contents/Resources/$NAME.icns"
        \\fi
        \\
        \\# --- signature ----------------------------------------------------------------
        \\# The launcher is a copy of zigame, signed as zigame, and macOS will not start
        \\# that inside another app: the .app needs a signature of its own. A valid one is
        \\# kept. Otherwise `--sign -` makes the .app runnable on THIS machine and nowhere
        \\# else: Gatekeeper refuses a downloaded ad-hoc app. A smoke test, not a release.
        \\if [ "${{1:-}}" = "--sign" ] || ! codesign --verify --strict "$APP" 2>/dev/null; then
        \\  codesign --force --deep --sign - --timestamp=none "$APP"
        \\  codesign --verify --strict --verbose=2 "$APP"
        \\fi
        \\#
        \\# The real thing, once there is an Apple Developer account:
        \\#   codesign --force --options runtime --timestamp \
        \\#            --sign "Developer ID Application: <You> (<TEAMID>)" "$APP"
        \\#   xcrun notarytool submit "$DMG" --keychain-profile zigame --wait
        \\#   xcrun stapler staple "$DMG"
        \\# Hardened runtime (--options runtime) is required for notarisation. A game that
        \\# carries a .dylib (native code) also needs --entitlements with a plist that has
        \\# com.apple.security.cs.disable-library-validation, or it will not load it.
        \\# The identifier those commands sign: {[bundle_id]s}
        \\
        \\# --- the disk image -----------------------------------------------------------
        \\# Read-only and compressed (UDZO), with a symlink to /Applications so the
        \\# drag-to-install gesture works. The form that needs no extra tooling.
        \\rm -rf "$STAGE" && mkdir -p "$STAGE"
        \\cp -R "$APP" "$STAGE/"
        \\ln -s /Applications "$STAGE/Applications"
        \\hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
        \\rm -rf "$STAGE"
        \\
        \\# --- verify -------------------------------------------------------------------
        \\# Mount it and play two simulated seconds out of the mounted copy: proof that
        \\# the launcher found zigame-launch.json through ../Resources.
        \\hdiutil attach "$DMG" -nobrowse -mountpoint dmg-mnt
        \\"dmg-mnt/$NAME.app/Contents/MacOS/$NAME" --seconds 2
        \\hdiutil detach dmg-mnt
        \\
        \\echo "built $DMG"
        \\
    , fields);
}

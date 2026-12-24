//! Tests for the platform packagers: the macOS `.app`, the Linux `.tar.gz` and
//! its AppImage recipe, and the Windows Inno Setup script. Core-only (no GPU,
//! no window), so they run in the fast `zig build test`.
//!
//! Every one of them turns a **folder bundle** into a platform artefact, so the
//! fixture here is a bundle rather than a project: `Bundle.init` writes the
//! exact shape `zigame build` leaves behind. The platform *tools* (`hdiutil`,
//! `appimagetool`, `ISCC`) exist on one platform each and are never run — what
//! is tested is the file shape and the emitted script's text.
const std = @import("std");
const archive = @import("archive.zig");
const inno = @import("inno.zig");
const launch = @import("launch.zig");
const linux = @import("linux.zig");
const mac_app = @import("mac_app.zig");
const notices = @import("notices.zig");
const targz = @import("targz.zig");
const tree = @import("tree.zig");

const testing = std.testing;
const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "project metadata publisher braces stay literal through the installer preprocessor" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try inno.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game", .publisher = "Moon {#MyAppName} \"A\"" });
    defer result.deinit();
    const script = try readWhole(result.script_path);
    defer allocator.free(script);
    // A simple #emit produces text without re-running inline directives;
    // doubled braces alone would still expose {#MyAppName} to ISPP.
    try expectContains(script, "#emit \"AppPublisher=Moon {{#MyAppName} \\\"A\\\"\"");
}

test "project metadata native versions are numeric and attribution escapes platform syntax" {
    const metadata = @import("metadata.zig");
    var buffer: [24]u8 = undefined;
    try expectEqualStrings("1.2.3.0", metadata.windowsVersion(&buffer, "1.2.3-beta.1+build.2"));
    try expectEqualStrings("2.0.0.0", metadata.windowsVersion(&buffer, "2"));
    try expectEqualStrings("65535.65535.65535.65535", metadata.windowsVersion(&buffer, "99999.99999.99999.99999"));
    try expectEqualStrings("9999.99.99", metadata.macVersion(&buffer, "99999.99999.99999"));
    try expectEqualStrings("0.1.0", metadata.macVersion(&buffer, "0.1"));
    try expectEqualStrings("1.1.0", metadata.macBuildVersion(&buffer, "0.1"));
    const escaped = try metadata.xml(allocator, "Érick & <Moon> \"studio\" 'A'");
    defer allocator.free(escaped);
    try expectEqualStrings("Érick &amp; &lt;Moon&gt; &quot;studio&quot; &apos;A&apos;", escaped);
    const publisher = try metadata.innoText(allocator, "Moon {Studio} \"A\"");
    defer allocator.free(publisher);
    try expectEqualStrings("Moon {{Studio} \"A\"", publisher);
    try expectError(error.InvalidMetadataText, metadata.innoText(allocator, "Moon\nAppName=changed"));
}

test "project metadata is inherited by Mac Linux and Windows installer packages" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const launch_json = try launch.render(allocator, .{ .title = "My Game", .version = "1.2.3-beta.1", .author = "Érick & <Moon>", .icon = "assets/icon.png" });
    defer allocator.free(launch_json);
    try writeInto(bundle.root(), &.{launch.file_name}, launch_json);
    var pixels: [16 * 16 * 4]u8 = @splat(255);
    const image: @import("../image/png.zig").Image = .{ .width = 16, .height = 16, .rgba = &pixels };
    const formats = @import("icon_formats.zig");
    const mac_icon = try formats.icns(allocator, image);
    defer allocator.free(mac_icon);
    try writeInto(bundle.root(), &.{"icon.icns"}, mac_icon);
    const png_icon = try formats.pngAt(allocator, image, 256);
    defer allocator.free(png_icon);
    try writeInto(bundle.root(), &.{"icon.png"}, png_icon);
    const win_icon = try formats.ico(allocator, image);
    defer allocator.free(win_icon);
    try writeInto(bundle.root(), &.{"icon.ico"}, win_icon);
    var app = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer app.deinit();
    const plist = try readFile(&.{ app.path, "Contents", "Info.plist" });
    defer allocator.free(plist);
    try expect(std.mem.indexOf(u8, plist, "1.2.3</string>") != null);
    try expect(std.mem.indexOf(u8, plist, "1.2.3-beta.1</string>") != null);
    try expect(std.mem.indexOf(u8, plist, "Érick &amp; &lt;Moon&gt;") != null);
    const copied_mac_icon = try readFile(&.{ app.path, "Contents", "Resources", "My Game.icns" });
    defer allocator.free(copied_mac_icon);
    try expectEqualStrings(mac_icon, copied_mac_icon);
    var tar = try linux.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer tar.deinit();
    const recipe = try readFile(&.{ bundle.out(), linux.appimage_script_name });
    defer allocator.free(recipe);
    try expect(std.mem.indexOf(u8, recipe, "1.2.3-beta.1") != null);
    try expect(std.mem.indexOf(u8, recipe, "build/$NAME/icon.png") != null);
    var setup = try inno.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer setup.deinit();
    const script = try readFile(&.{setup.script_path});
    defer allocator.free(script);
    try expect(std.mem.indexOf(u8, script, "1.2.3-beta.1") != null);
    try expect(std.mem.indexOf(u8, script, "AppPublisher=Érick & <Moon>") != null);
    try expect(std.mem.indexOf(u8, script, "VersionInfoVersion=1.2.3.0") != null);
    try expect(std.mem.indexOf(u8, script, "SetupIconFile={#BundleDir}\\icon.ico") != null);
}

// ─── The macOS .app ──────────────────────────────────────────────────────────

test "an .app puts the launcher in MacOS and the game in Resources" {
    var bundle = try Bundle.init();
    defer bundle.deinit();

    var result = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();

    const app = try joinPath(&.{ bundle.out(), "My Game.app" });
    defer allocator.free(app);
    try expectEqualStrings(app, result.path);

    // Contents/MacOS holds the launcher, under the name Info.plist gives, and
    // nothing else: codesign refuses data beside the Mach-O.
    const launcher = try readFile(&.{ app, "Contents", "MacOS", "My Game" });
    defer allocator.free(launcher);
    try expectEqualStrings(Bundle.launcher_contents, launcher);
    try expect(!has(&.{ app, "Contents", "MacOS", "game" }));
    try expect(!has(&.{ app, "Contents", "MacOS", launch.file_name }));

    // Contents/Resources holds the launch file and the project, verbatim.
    const scene = try readFile(&.{ app, "Contents", "Resources", "game", "scenes", "main.json" });
    defer allocator.free(scene);
    try expectEqualStrings(Bundle.scene_contents, scene);
    try expect(has(&.{ app, "Contents", "Resources", "game", "project.json" }));
    try expect(has(&.{ app, "Contents", "Resources", launch.file_name }));
    // ...and beside them the licences of what the launcher is made of
    // (docs/PACKAGING.md -> "Licences and notices").
    for (notices.files) |file| {
        const text = try readFile(&.{ app, "Contents", "Resources", file.name });
        defer allocator.free(text);
        try expect(std.mem.eql(u8, file.bytes, text));
    }

    // The launcher, the launch file, three project files, the two notices,
    // Info.plist, PkgInfo.
    try expectEqual(@as(usize, 9), result.files);
    try expect(result.bytes > Bundle.launcher_contents.len);

    const pkg_info = try readFile(&.{ app, "Contents", "PkgInfo" });
    defer allocator.free(pkg_info);
    try expectEqualStrings("APPL????", pkg_info);
}

test "an .app never updates itself: what the updater puts into it would end its signature" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const launch_json = try launch.render(allocator, .{
        .title = "My Game",
        .version = "1.2.0",
        .update = .{ .url = "https://example.test/mygame/latest.json", .public_key = "a key" },
    });
    defer allocator.free(launch_json);
    try writeInto(bundle.root(), &.{launch.file_name}, launch_json);
    var app = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer app.deinit();
    const in_app = try readFile(&.{ app.path, "Contents", "Resources", launch.file_name });
    defer allocator.free(in_app);
    const config = try launch.parse(allocator, in_app);
    defer config.deinit();
    try expect(config.value.update == null);
    // Everything else is the bundle's, and the bundle is as it was.
    try expectEqualStrings("My Game", config.value.title);
    try expectEqualStrings("1.2.0", config.value.version);
    const in_bundle = try readFile(&.{ bundle.root(), launch.file_name });
    defer allocator.free(in_bundle);
    try expectEqualStrings(launch_json, in_bundle);
}

test "an .app carries the bundle's CREDITS.md in Resources, beside the notices" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    try writeInto(bundle.root(), &.{"CREDITS.md"}, "# Credits\n");

    var result = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();
    const credits = try readFile(&.{ result.path, "Contents", "Resources", "CREDITS.md" });
    defer allocator.free(credits);
    try expectEqualStrings("# Credits\n", credits);
}

test "Info.plist names the executable, the identifier and the version" {
    var bundle = try Bundle.init();
    defer bundle.deinit();

    var result = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{
        .name = "My Game",
        .version = "2.3.1",
    });
    defer result.deinit();
    try expectEqualStrings("dev.zigame.my-game", result.bundle_id);

    const plist = try readFile(&.{ result.path, "Contents", "Info.plist" });
    defer allocator.free(plist);
    // CFBundleExecutable MUST equal the file name in Contents/MacOS or the
    // bundle does not launch at all.
    try expectPlist(plist, "CFBundleExecutable", "My Game");
    try expectPlist(plist, "CFBundleName", "My Game");
    try expectPlist(plist, "CFBundleIdentifier", "dev.zigame.my-game");
    try expectPlist(plist, "CFBundleVersion", "2.3.1");
    try expectPlist(plist, "CFBundleShortVersionString", "2.3.1");
    try expectPlist(plist, "CFBundlePackageType", "APPL");
    try expectPlist(plist, "LSMinimumSystemVersion", mac_app.default_minimum_system_version);
    try expect(std.mem.indexOf(u8, plist, "<key>NSHighResolutionCapable</key>       <true/>") != null);
    try expect(std.mem.startsWith(u8, plist, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"));
}

test "a launched .app finds its game through ../Resources" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();

    // What the launcher does at startup: it knows only its own directory.
    const macos_dir = try joinPath(&.{ result.path, "Contents", "MacOS" });
    defer allocator.free(macos_dir);
    try expect((try launch.findIn(allocator, io, macos_dir)) == null);

    var found = (try launch.findNear(allocator, io, macos_dir)).?;
    defer found.deinit(allocator);
    try expectEqualStrings("My Game", found.config().title);

    // …and the project it names resolves inside Resources, not beside the exe.
    const expected = try joinPath(&.{ result.path, "Contents", "Resources", "game" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, found.project_dir);
    try expect(has(&.{ found.project_dir, "project.json" }));
}

test "the directory next to the executable still wins over ../Resources" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    // A folder bundle that happens to sit in a `Contents/MacOS`-shaped tree:
    // the file beside the executable is the one that is played.
    const exe_dir = try sandbox.sub("Contents" ++ std.fs.path.sep_str ++ "MacOS");
    defer allocator.free(exe_dir);
    const resources = try sandbox.sub("Contents" ++ std.fs.path.sep_str ++ "Resources");
    defer allocator.free(resources);
    const beside = try launch.render(allocator, .{ .title = "Beside" });
    defer allocator.free(beside);
    const inside = try launch.render(allocator, .{ .title = "Resources" });
    defer allocator.free(inside);
    try writeInto(exe_dir, &.{launch.file_name}, beside);
    try writeInto(resources, &.{launch.file_name}, inside);

    var found = (try launch.findNear(allocator, io, exe_dir)).?;
    defer found.deinit(allocator);
    try expectEqualStrings("Beside", found.config().title);
}

test "a broken launch file beside the executable is still an error, not a reason to look further" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe_dir = try sandbox.sub("Contents" ++ std.fs.path.sep_str ++ "MacOS");
    defer allocator.free(exe_dir);
    const resources = try sandbox.sub("Contents" ++ std.fs.path.sep_str ++ "Resources");
    defer allocator.free(resources);
    const good = try launch.render(allocator, .{ .title = "Resources" });
    defer allocator.free(good);
    try writeInto(exe_dir, &.{launch.file_name}, "{ not json");
    try writeInto(resources, &.{launch.file_name}, good);

    try expectError(error.NotALaunchFile, launch.findNear(allocator, io, exe_dir));
}

test "the make_dmg script carries the hdiutil step and the ad-hoc signature" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();

    const script = try readWhole(result.script_path);
    defer allocator.free(script);
    try expect(std.mem.startsWith(u8, script, "#!/usr/bin/env bash"));
    try expectContains(script, "hdiutil create -volname \"$NAME\" -srcfolder \"$STAGE\" -ov -format UDZO \"$DMG\"");
    try expectContains(script, "ln -s /Applications \"$STAGE/Applications\"");
    try expectContains(script, "codesign --force --deep --sign - --timestamp=none \"$APP\"");
    try expectContains(script, "xcrun notarytool submit");
    try expectContains(script, "NAME=\"My Game\"");
    try expectContains(script, "dev.zigame.my-game");
    // The verification step proves the ../Resources rule on a real Mac.
    try expectContains(script, "\"dmg-mnt/$NAME.app/Contents/MacOS/$NAME\" --seconds 2");
}

test "the make_dmg script makes an .app that came from Windows, or carries zigame's own signature, one macOS starts" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();
    const script = try readWhole(result.script_path);
    defer allocator.free(script);

    // In this order: the icon changes what a signature covers, and the image holds the signed app.
    const steps = [_][]const u8{
        "\nchmod +x \"$APP/Contents/MacOS/$NAME\"\n",
        "\n  iconutil -c icns",
        "\nif [ \"${1:-}\" = \"--sign\" ] || ! codesign --verify --strict \"$APP\" 2>/dev/null; then\n  codesign --force --deep --sign - ",
        "\nhdiutil create ",
    };
    var from: usize = 0;
    for (steps) |step| from = (std.mem.indexOfPos(u8, script, from, step) orelse {
        std.debug.print("make_dmg.sh has no, or too early: {s}\n", .{step});
        return error.StepMissing;
    }) + step.len;
}

test "rebuilding an .app leaves nothing of the previous one" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var first = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer first.deinit();
    try writeInto(first.path, &.{ "Contents", "Resources", "game", "stale.txt" }, "from an older build\n");
    try expect(has(&.{ first.path, "Contents", "Resources", "game", "stale.txt" }));

    var second = try mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer second.deinit();
    try expect(!has(&.{ second.path, "Contents", "Resources", "game", "stale.txt" }));
    try expect(has(&.{ second.path, "Contents", "Resources", "game", "project.json" }));
}

test "a folder that is not a bundle, and a name with nothing usable, are refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const empty = try sandbox.sub("not-a-bundle");
    defer allocator.free(empty);
    try std.Io.Dir.cwd().createDirPath(io, empty);
    try expectError(error.NotABundle, mac_app.write(allocator, io, empty, sandbox.path(), .{ .name = "My Game" }));

    var bundle = try Bundle.init();
    defer bundle.deinit();
    try expectError(error.EmptyName, mac_app.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "***" }));
}

test "a bundle identifier is a reverse-DNS label whatever the name looks like" {
    try expectBundleId("dev.zigame.my-game", "My Game");
    try expectBundleId("dev.zigame.deep-chapter-2", "Deep_ Chapter 2");
    try expectBundleId("dev.zigame.sandbox3d", "sandbox3d");
}

// ─── The Linux tarball ───────────────────────────────────────────────────────

test "a tar.gz round-trips through the ustar reader" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const out_path = try joinPath(&.{ bundle.out(), "My Game-linux-x86_64.tar.gz" });
    defer allocator.free(out_path);

    const result = try targz.write(allocator, io, bundle.root(), out_path, .{
        .prefix = "My Game",
        .executable_name = "My Game",
    });
    try expectEqual(@as(usize, 5), result.files);
    try expectEqual(targz.Compression.gzip, result.compression);
    try expect(result.file_bytes > 0);

    // A real gzip member, so `tar -xzf` and every archive manager reads it.
    const raw = try readWhole(out_path);
    defer allocator.free(raw);
    try expectEqual(@as(u8, 0x1f), raw[0]);
    try expectEqual(@as(u8, 0x8b), raw[1]);
    try expectEqual(@as(u8, 0x08), raw[2]);

    var entries = try readArchive(out_path, .gzip);
    defer entries.deinit();
    // Everything is under one folder, so unpacking cannot spray files into the
    // player's current directory.
    for (entries.list.items) |entry| {
        try expect(std.mem.startsWith(u8, entry.path, "My Game/"));
    }
    try expectEqualStrings(Bundle.launcher_contents, (entries.find("My Game/My Game")).?.content);
    try expectEqualStrings(Bundle.scene_contents, (entries.find("My Game/game/scenes/main.json")).?.content);
    try expect(entries.find("My Game/" ++ launch.file_name) != null);
    try expect(entries.find("My Game/game/project.json") != null);
}

test "the launcher is executable inside the archive and the game data is not" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const out_path = try joinPath(&.{ bundle.out(), "game.tar.gz" });
    defer allocator.free(out_path);
    _ = try targz.write(allocator, io, bundle.root(), out_path, .{
        .prefix = "My Game",
        .executable_name = "My Game",
    });

    var entries = try readArchive(out_path, .gzip);
    defer entries.deinit();
    // Named rather than read off the source file: a Windows file system has no
    // executable bit to carry, and the tarball still has to work on Linux.
    try expect(entries.find("My Game/My Game").?.executable);
    try expect(!entries.find("My Game/game/project.json").?.executable);
}

test "the same bundle always produces the same archive bytes" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const first_path = try joinPath(&.{ bundle.out(), "first.tar.gz" });
    defer allocator.free(first_path);
    const second_path = try joinPath(&.{ bundle.out(), "second.tar.gz" });
    defer allocator.free(second_path);
    _ = try targz.write(allocator, io, bundle.root(), first_path, .{ .prefix = "My Game" });
    _ = try targz.write(allocator, io, bundle.root(), second_path, .{ .prefix = "My Game" });

    const first = try readWhole(first_path);
    defer allocator.free(first);
    const second = try readWhole(second_path);
    defer allocator.free(second);
    try expectEqualStrings(first, second);
}

test "an uncompressed tar is the same archive without the gzip wrapper" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const out_path = try joinPath(&.{ bundle.out(), "plain.tar" });
    defer allocator.free(out_path);
    const result = try targz.write(allocator, io, bundle.root(), out_path, .{
        .prefix = "My Game",
        .compression = .none,
    });
    try expectEqualStrings(".tar", targz.Compression.none.extension());
    try expectEqualStrings(".tar.gz", targz.Compression.gzip.extension());
    // Uncompressed, the file on disk IS the tar stream: header block, padded
    // content, and the two zero blocks that end an archive.
    try expectEqual(result.archive_bytes, result.file_bytes);

    var entries = try readArchive(out_path, .none);
    defer entries.deinit();
    try expectEqual(@as(usize, 5), entries.list.items.len);
    try expectEqualStrings(Bundle.scene_contents, entries.find("My Game/game/scenes/main.json").?.content);
}

test "gzip is smaller than the tar it wraps" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    const out_path = try joinPath(&.{ bundle.out(), "squeezed.tar.gz" });
    defer allocator.free(out_path);
    // A tar of small files is mostly 512-byte header padding, so this says
    // something even on a fixture: the compressor really ran.
    const result = try targz.write(allocator, io, bundle.root(), out_path, .{ .prefix = "My Game" });
    try expect(result.file_bytes < result.archive_bytes);
}

test "the Linux artefacts are the tarball and the AppImage recipe" {
    var bundle = try Bundle.init();
    defer bundle.deinit();

    var result = try linux.write(allocator, io, bundle.root(), bundle.out(), .{
        .name = "My Game",
        .version = "0.2.0",
    });
    defer result.deinit();

    try expectEqualStrings("my-game", result.slug);
    const expected = try joinPath(&.{ bundle.out(), "My Game-linux-x86_64.tar.gz" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, result.archive_path);
    try expectEqual(@as(usize, 5), result.archive.files);

    var entries = try readArchive(result.archive_path, .gzip);
    defer entries.deinit();
    try expect(entries.find("My Game/My Game").?.executable);

    // The AppDir's three hand-written pieces, beside the tarball.
    try expect(has(&.{ bundle.out(), linux.appimage_script_name }));
    try expect(has(&.{ bundle.out(), linux.apprun_name }));
    try expect(has(&.{ bundle.out(), "my-game.desktop" }));

    const desktop = try readFile(&.{ bundle.out(), "my-game.desktop" });
    defer allocator.free(desktop);
    try expect(std.mem.startsWith(u8, desktop, "[Desktop Entry]"));
    try expectContains(desktop, "Name=My Game");
    try expectContains(desktop, "Exec=My Game");
    try expectContains(desktop, "Icon=my-game");
    try expectContains(desktop, "Categories=Game;");
    try expectContains(desktop, "X-AppImage-Version=0.2.0");

    // AppRun resolves the binary from its own path, never the caller's cwd.
    const apprun = try readFile(&.{ bundle.out(), linux.apprun_name });
    defer allocator.free(apprun);
    try expectContains(apprun, "HERE=\"$(dirname \"$(readlink -f \"$0\")\")\"");
    try expectContains(apprun, "exec \"$HERE/usr/bin/My Game\" \"$@\"");

    const script = try readWhole(result.script_path.?);
    defer allocator.free(script);
    try expectContains(script, "ARCHIVE=\"My Game-linux-x86_64.tar.gz\"");
    try expectContains(script, "appimagetool-$ARCH.AppImage");
    // Both traps are named where whoever runs the script will read them.
    try expectContains(script, "glibc");
    try expectContains(script, "libfuse2");
    try expectContains(script, "--appimage-extract-and-run");
    // game/ sits beside the binary, so no ../Resources case on Linux.
    try expectContains(script, "$APPDIR/usr/bin/");
}

test "a game with no icon gets a placeholder beside make_appimage.sh, which appimagetool needs" {
    // Without one the script stopped at "no icon.png beside this script" for every
    // project that has no icon, the templates included (2026-11-12).
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try linux.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();
    const icon = try readFile(&.{ bundle.out(), "icon.png" });
    defer allocator.free(icon);
    try expect(std.mem.startsWith(u8, icon, "\x89PNG\r\n\x1a\n"));
    // IHDR: width and height, big-endian, at bytes 16 and 20; appimagetool's minimum.
    try expectEqual(@as(u32, 256), std.mem.readInt(u32, icon[16..20], .big));
    try expectEqual(@as(u32, 256), std.mem.readInt(u32, icon[20..24], .big));

    // A game with its own icon brings it in the tarball; nothing is written beside.
    var own = try Bundle.init();
    defer own.deinit();
    try writeInto(own.root(), &.{"icon.png"}, icon);
    var with_icon = try linux.write(allocator, io, own.root(), own.out(), .{ .name = "My Game" });
    defer with_icon.deinit();
    try expect(!has(&.{ own.out(), "icon.png" }));
}

test "the AppImage recipe can be left out and a bad name is refused" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try linux.write(allocator, io, bundle.root(), bundle.out(), .{
        .name = "My Game",
        .appimage_recipe = false,
    });
    defer result.deinit();
    try expect(result.script_path == null);
    try expect(!has(&.{ bundle.out(), linux.appimage_script_name }));
    try expect(has(&.{ bundle.out(), "My Game-linux-x86_64.tar.gz" }));

    try expectError(error.EmptyName, linux.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "///" }));
}

// ─── The Windows installer script ────────────────────────────────────────────

test "the .iss installs per user, upgrades in place and carries the whole bundle" {
    var bundle = try Bundle.init();
    defer bundle.deinit();

    var result = try inno.write(allocator, io, bundle.root(), bundle.out(), .{
        .name = "My Game",
        .version = "1.4.0",
    });
    defer result.deinit();
    try expectEqualStrings("My Game-setup.exe", result.setup_name);

    const script = try readWhole(result.script_path);
    defer allocator.free(script);
    // No administrator, no UAC prompt: an unsigned installer asking for one
    // reads like malware.
    try expectContains(script, "PrivilegesRequired=lowest");
    try expectContains(script, "DefaultDirName={localappdata}\\Programs\\{#MyAppName}");
    // The stable identity that makes the next installer an upgrade.
    try expectContains(script, "AppId={{");
    try expectContains(script, &result.app_id);
    try expectContains(script, "#define MyAppName    \"My Game\"");
    try expectContains(script, "#define MyAppVersion \"1.4.0\"");
    try expectContains(script, "#define MyAppExe     \"My Game.exe\"");
    // The payload: the bundle, recursively, `game/` and all.
    try expectContains(script, "Source: \"{#BundleDir}\\*\"; DestDir: \"{app}\"; Flags: ignoreversion recursesubdirs createallsubdirs");
    // Start menu, the uninstaller's icon, and the optional desktop shortcut.
    try expectContains(script, "Name: \"{group}\\{#MyAppName}\";");
    try expectContains(script, "Filename: \"{uninstallexe}\"");
    try expectContains(script, "UninstallDisplayIcon={app}\\{#MyAppExe}");
    try expectContains(script, "Name: \"desktopicon\";");
    try expectContains(script, "Tasks: desktopicon");
    try expectContains(script, "OutputBaseFilename={#MyAppName}-setup");
}

test "the .iss escapes the backslashes in a #define, which the preprocessor would eat" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try inno.write(allocator, io, bundle.root(), bundle.out(), .{
        .name = "My Game",
        .bundle_path = "D:\\dist\\My Game",
    });
    defer result.deinit();

    const script = try readWhole(result.script_path);
    defer allocator.free(script);
    // ISPP reads a double-quoted string C-style: `\d` in `D:\dist` would be
    // swallowed. Only the #define is escaped — section lines keep their single
    // backslashes, because they are not preprocessor strings.
    try expectContains(script, "#define BundleDir  \"D:\\\\dist\\\\My Game\"");
    try expectContains(script, "Source: \"{#BundleDir}\\*\"");
}

test "the desktop shortcut can be left out" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try inno.write(allocator, io, bundle.root(), bundle.out(), .{
        .name = "My Game",
        .desktop_icon = false,
    });
    defer result.deinit();
    const script = try readWhole(result.script_path);
    defer allocator.free(script);
    try expect(std.mem.indexOf(u8, script, "desktopicon") == null);
    try expect(std.mem.indexOf(u8, script, "[Tasks]") == null);
    try expectContains(script, "[Icons]");
}

test "the AppId is a version-5 UUID, stable per name and different per game" {
    const first = inno.appIdFor("My Game");
    const again = inno.appIdFor("My Game");
    const other = inno.appIdFor("Other Game");
    try expectEqualStrings(&first, &again);
    try expect(!std.mem.eql(u8, &first, &other));
    // The name rule and the slug rule agree, so these are the same game.
    try expectEqualStrings(&first, &inno.appIdFor("my game"));

    // `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}`: 38 characters, uppercase hex,
    // version nibble 5 and the RFC 4122 variant — what Inno expects in AppId.
    try expectEqual(@as(usize, 38), first.len);
    try expectEqual(@as(u8, '{'), first[0]);
    try expectEqual(@as(u8, '}'), first[37]);
    for ([_]usize{ 9, 14, 19, 24 }) |index| try expectEqual(@as(u8, '-'), first[index]);
    try expectEqual(@as(u8, '5'), first[15]);
    try expect(std.mem.indexOfScalar(u8, "89AB", first[20]) != null);
    for (first[1..37]) |byte| {
        try expect(byte == '-' or std.ascii.isDigit(byte) or (byte >= 'A' and byte <= 'F'));
    }
    // Nailed down so a later refactor cannot silently re-key every installer
    // that was ever shipped. Both values cross-checked against an independent
    // implementation: python -c "import uuid;
    // print(uuid.uuid5(uuid.NAMESPACE_DNS, 'dev.zigame.my-game'))".
    try expectEqualStrings("{07B413BF-D822-5D3B-82B5-4E0B5281A657}", &first);
    try expectEqualStrings("{2552DEEB-3CF4-5E4C-8357-9B377C1D930C}", &other);
}

test "build-installer.cmd runs ISCC where it is, or says how to get it" {
    var bundle = try Bundle.init();
    defer bundle.deinit();
    var result = try inno.write(allocator, io, bundle.root(), bundle.out(), .{ .name = "My Game" });
    defer result.deinit();

    const command = try readWhole(result.cmd_path);
    defer allocator.free(command);
    // A batch file with LF-only endings mis-parses its own `goto` labels.
    try expectContains(command, "\r\n");
    try expect(std.mem.indexOf(u8, command, "\n\n") == null);
    try expectContains(command, "where /q \"%ISCC%\"");
    try expectContains(command, "%ProgramFiles(x86)%\\Inno Setup 6\\ISCC.exe");
    try expectContains(command, "%ProgramFiles%\\Inno Setup 6\\ISCC.exe");
    try expectContains(command, "winget install JRSoftware.InnoSetup");
    try expectContains(command, "\"%ISCC%\" \"My Game.iss\"");
    try expectContains(command, "cd /d \"%~dp0\"");
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// A fresh temp directory plus its absolute path (the pattern from
/// `package_tests.zig`).
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return joinPath(&.{ self.path(), relative });
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

/// What `zigame build` leaves behind, which is what every platform packager
/// reads: a launcher, a launch file and the project under `game/`. The launcher
/// carries no extension, so the same fixture behaves the same on every host.
const Bundle = struct {
    sandbox: Sandbox,
    root_path: []u8,
    out_path: []u8,

    const launcher_contents = "MZ this stands in for the zigame binary";
    const scene_contents = "{\"entities\":[]}\n";
    const manifest_contents = "{\"name\":\"My Game\",\"engine\":\"0.1.0\"}\n";
    const script_contents = "function on_start() end\n";

    fn init() !Bundle {
        var sandbox = try Sandbox.init();
        errdefer sandbox.deinit();
        const out_path = try sandbox.sub("dist");
        errdefer allocator.free(out_path);
        const root_path = try joinPath(&.{ out_path, "My Game" });
        errdefer allocator.free(root_path);

        try std.Io.Dir.cwd().createDirPath(io, root_path);
        try writeInto(root_path, &.{"My Game"}, launcher_contents);
        const launch_json = try launch.render(allocator, .{ .title = "My Game" });
        defer allocator.free(launch_json);
        try writeInto(root_path, &.{launch.file_name}, launch_json);
        try writeInto(root_path, &.{ "game", "project.json" }, manifest_contents);
        try writeInto(root_path, &.{ "game", "scenes", "main.json" }, scene_contents);
        try writeInto(root_path, &.{ "game", "scripts", "hello.lua" }, script_contents);
        return .{ .sandbox = sandbox, .root_path = root_path, .out_path = out_path };
    }

    /// The folder bundle a packager reads.
    fn root(self: *const Bundle) []const u8 {
        return self.root_path;
    }

    /// Where the artefacts go (the bundle's parent, as the CLI will pass it).
    fn out(self: *const Bundle) []const u8 {
        return self.out_path;
    }

    fn deinit(self: *Bundle) void {
        allocator.free(self.root_path);
        allocator.free(self.out_path);
        self.sandbox.deinit();
    }
};

fn joinPath(parts: []const []const u8) ![]u8 {
    return std.fs.path.join(allocator, parts);
}

/// Write `contents` at `root/parts…`, creating parent directories.
fn writeInto(root: []const u8, parts: []const []const u8, contents: []const u8) !void {
    var joined: std.ArrayList([]const u8) = .empty;
    defer joined.deinit(allocator);
    try joined.append(allocator, root);
    try joined.appendSlice(allocator, parts);
    const path = try std.fs.path.join(allocator, joined.items);
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
}

/// Whether `root/parts…` exists.
fn has(parts: []const []const u8) bool {
    const path = std.fs.path.join(allocator, parts) catch return false;
    defer allocator.free(path);
    return tree.exists(io, path);
}

/// Read `parts…` joined. Caller frees.
fn readFile(parts: []const []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, parts);
    defer allocator.free(path);
    return readWhole(path);
}

/// Read one file. Caller frees.
fn readWhole(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 22));
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("missing from the emitted text:\n{s}\n", .{needle});
    return error.TestExpectedContains;
}

/// `<key>NAME</key> … <string>VALUE</string>`: the plist pair, whatever the
/// alignment between them.
fn expectPlist(plist: []const u8, key: []const u8, value: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const marker = try std.fmt.bufPrint(&buffer, "<key>{s}</key>", .{key});
    const at = std.mem.indexOf(u8, plist, marker) orelse {
        std.debug.print("no <key>{s}</key> in Info.plist\n", .{key});
        return error.TestExpectedContains;
    };
    const rest = plist[at + marker.len ..];
    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    var value_buffer: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&value_buffer, "<string>{s}</string>", .{value});
    try expectContains(line, expected);
}

fn expectBundleId(expected: []const u8, name: []const u8) !void {
    const id = try mac_app.defaultBundleId(allocator, name);
    defer allocator.free(id);
    try expectEqualStrings(expected, id);
}

/// One entry read back out of an archive.
const ArchiveEntry = struct {
    path: []u8,
    content: []u8,
    executable: bool,
};

/// Every entry of a `.tar` / `.tar.gz`, in the order it was written. The gzip
/// half goes through `std.compress.flate.Decompress`, so the round trip proves
/// the container as well as the tar.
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

fn readArchive(path: []const u8, compression: targz.Compression) !ArchiveContents {
    const window_len = @max(64 * 1024, std.compress.flate.max_window_len);
    const file_buffer = try allocator.alloc(u8, window_len);
    defer allocator.free(file_buffer);
    const window = try allocator.alloc(u8, window_len);
    defer allocator.free(window);

    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var file_reader = file.reader(io, file_buffer);
    var decompress: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    var entries = archive.Reader{
        .in = if (compression == .gzip) &decompress.reader else &file_reader.interface,
    };

    var contents = ArchiveContents{ .list = .empty };
    errdefer contents.deinit();
    while (try entries.next()) |entry| {
        if (entry.kind != .file) continue;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try entries.streamEntry(&out.writer);
        const owned_path = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(owned_path);
        try contents.list.append(allocator, .{
            .path = owned_path,
            .content = try out.toOwnedSlice(),
            .executable = entry.executable,
        });
    }
    return contents;
}

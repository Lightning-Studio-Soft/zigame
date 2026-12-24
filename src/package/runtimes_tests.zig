//! Tests for the runtimes (`runtimes.zig`): the pinned manifest,
//! the per-user cache, the verified download, and a bundle packaged for an OS
//! this machine is not. Core-only; the network is `update.Fetcher`, faked here,
//! so nothing opens a socket (docs/PACKAGING.md → "Cross-packaging").
const std = @import("std");
const runtimes = @import("runtimes.zig");
const update = @import("update.zig");
const bundle = @import("bundle.zig");
const launch = @import("launch.zig");
const linux = @import("linux.zig");
const mac_app = @import("mac_app.zig");
const tree = @import("tree.zig");
const project_mod = @import("../project/project.zig");
const engine_version = @import("../project/manifest.zig").engine_version;
const folder_walk = @import("../util/folder_walk.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const Target = runtimes.Target;

/// What each OS's runtime looks like to the format check: the right magic and
/// nothing else a test needs.
pub const linux_runtime = "\x7fELF this stands in for the Linux zigame";
pub const macos_runtime = "\xcf\xfa\xed\xfe this stands in for the macOS zigame";
pub const windows_runtime = "MZ this stands in for the Windows zigame";
/// The browser module as the format check sees it: WebAssembly's magic and
/// version 1, then anything.
pub const web_module = "\x00asm\x01\x00\x00\x00 this stands in for zigame.wasm";
/// The engine archive as the format check sees it: an ar archive's magic, then
/// anything.
pub const web_archive = "!<arch>\n this stands in for libzigame-web.a";

// ─── Targets and formats ─────────────────────────────────────────────────────

test "every packaging target has one key, one extension and one executable format" {
    for (std.enums.values(Target)) |target| {
        try expectEqual(target, Target.parse(target.key()).?);
    }
    try expectEqualStrings("windows-x86_64", Target.windows_x86_64.key());
    try expectEqualStrings("linux-x86_64", Target.linux_x86_64.key());
    try expectEqualStrings("macos-aarch64", Target.macos_aarch64.key());
    // The updater spells a platform the same way, so a runtime and an update
    // can never disagree about which machine they are for.
    try expectEqualStrings(comptime update.targetKey(.linux, .x86_64), Target.linux_x86_64.key());
    try expectEqualStrings(comptime update.targetKey(.macos, .aarch64), Target.macos_aarch64.key());
    try expectEqualStrings(".exe", Target.windows_x86_64.extension());
    try expectEqualStrings("", Target.linux_x86_64.extension());
    try expectEqualStrings("", Target.macos_aarch64.extension());
    try expectEqual(runtimes.Format.pe, Target.windows_x86_64.format());
    try expectEqual(runtimes.Format.elf, Target.linux_x86_64.format());
    try expectEqual(runtimes.Format.mach_o, Target.macos_aarch64.format());
    try expect(Target.parse("linux-x64") == null);
    try expect(Target.parse("") == null);
    if (Target.host()) |host| try expectEqualStrings(update.hostTargetKey(), host.key());
}

test "an executable's format is read from its first bytes" {
    try expectEqual(runtimes.Format.pe, runtimes.formatOfBytes(windows_runtime));
    try expectEqual(runtimes.Format.elf, runtimes.formatOfBytes(linux_runtime));
    try expectEqual(runtimes.Format.mach_o, runtimes.formatOfBytes(macos_runtime));
    try expectEqual(runtimes.Format.mach_o, runtimes.formatOfBytes("\xca\xfe\xba\xbe universal"));
    try expectEqual(runtimes.Format.mach_o, runtimes.formatOfBytes("\xfe\xed\xfa\xcf big-endian"));
    try expectEqual(runtimes.Format.unknown, runtimes.formatOfBytes("#!/bin/sh\n"));
    try expectEqual(runtimes.Format.unknown, runtimes.formatOfBytes("\x7fEL"));
    try expectEqual(runtimes.Format.unknown, runtimes.formatOfBytes(""));
}

// ─── The manifest ────────────────────────────────────────────────────────────

test "the pinned manifest for this engine version parses and pins only https bytes by size and digest" {
    var manifest = try runtimes.pinned(allocator);
    defer manifest.deinit();
    try expectEqualStrings(engine_version, manifest.engine());
    try expect(std.mem.startsWith(u8, manifest.release(), "https://"));
    for (std.enums.values(Target)) |target| {
        const entry = manifest.entry(target) orelse continue;
        try expect(update.isSecureUrl(entry.url));
        try expectEqual(@as(usize, runtimes.digest_hex_len), entry.sha256.len);
        try expect(entry.size > 0 and entry.size <= runtimes.max_runtime_bytes);
    }
}

test "a manifest names this format, known targets, and https bytes pinned by size and a lower-case digest" {
    const good = try manifestJson(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer allocator.free(good);
    var manifest = try runtimes.parse(allocator, good);
    try expectEqual(@as(usize, 1), manifest.pinnedCount());
    const entry = manifest.entry(.linux_x86_64).?;
    try expectEqual(@as(u64, linux_runtime.len), entry.size);
    try expectEqualStrings(&sha256Hex(linux_runtime), entry.sha256);
    try expect(manifest.entry(.windows_x86_64) == null);
    manifest.deinit();

    const digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const upper_digest = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    const refused = [_][]const u8{
        "not json",
        "[]",
        "{\"engine\":\"0.1.0\",\"targets\":{}}",
        "{\"zigame_runtimes\":2,\"engine\":\"0.1.0\",\"targets\":{}}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{},\"extra\":true}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{\"linux-x64\":{\"url\":\"https://x.test/a\",\"size\":5,\"sha256\":\"" ++ digest ++ "\"}}}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{\"linux-x86_64\":{\"url\":\"http://x.test/a\",\"size\":5,\"sha256\":\"" ++ digest ++ "\"}}}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{\"linux-x86_64\":{\"url\":\"https://x.test/a\",\"size\":0,\"sha256\":\"" ++ digest ++ "\"}}}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{\"linux-x86_64\":{\"url\":\"https://x.test/a\",\"size\":5,\"sha256\":\"abc\"}}}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{\"linux-x86_64\":{\"url\":\"https://x.test/a\",\"size\":5,\"sha256\":\"" ++ upper_digest ++ "\"}}}",
        "{\"zigame_runtimes\":1,\"engine\":\"0.1.0\",\"targets\":{\"linux-x86_64\":{\"url\":\"https://x.test/a\",\"size\":2147483648,\"sha256\":\"" ++ digest ++ "\"}}}",
    };
    for (refused) |text| {
        if (runtimes.parse(allocator, text)) |parsed| {
            var copy = parsed;
            copy.deinit();
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |err| try expectEqual(error.NotARuntimeManifest, err);
    }
}

// ─── Resolving a launcher ────────────────────────────────────────────────────

test "the target this machine is ships the running executable and never touches the network" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const own = try sandbox.write("zigame.exe", windows_runtime);
    defer allocator.free(own);
    var world = try Network.init(&.{.{ .target = .windows_x86_64, .bytes = "MZ a different published build" }});
    defer world.deinit();

    var resolved = try runtimes.ensure(.{
        .allocator = allocator,
        .io = io,
        .manifest = &world.manifest,
        .target = .windows_x86_64,
        .cache_dir = sandbox.path(),
        .fetcher = world.fake.fetcher(),
        .host = .windows_x86_64,
        .host_executable = own,
    });
    defer resolved.deinit();
    try expectEqual(runtimes.Source.host, resolved.source);
    try expectEqualStrings(own, resolved.path);
    try expectEqual(@as(usize, 0), world.fake.calls);
}

test "a missing runtime is fetched once, verified and cached, and the next use is the cache" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer world.deinit();

    var first = try world.ensure(sandbox.path(), .linux_x86_64);
    defer first.deinit();
    try expectEqual(runtimes.Source.downloaded, first.source);
    try expectEqual(@as(u64, linux_runtime.len), first.bytes);
    try expect(std.mem.startsWith(u8, first.path, sandbox.path()));
    try expect(std.mem.indexOf(u8, first.path, "linux-x86_64-") != null);
    try expectEqualStrings("zigame", std.fs.path.basename(first.path));
    const cached = try readWhole(first.path);
    defer allocator.free(cached);
    try expectEqualStrings(linux_runtime, cached);
    try expectEqual(@as(usize, 1), world.fake.calls);

    var second = try world.ensure(sandbox.path(), .linux_x86_64);
    defer second.deinit();
    try expectEqual(runtimes.Source.cached, second.source);
    try expectEqualStrings(first.path, second.path);
    try expectEqual(@as(usize, 1), world.fake.calls);
}

test "a download that is not the pinned bytes is refused and leaves nothing in the cache" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer world.deinit();

    // Same size, other bytes: the digest catches it.
    var swapped: [linux_runtime.len]u8 = linux_runtime.*;
    swapped[swapped.len - 1] ^= 1;
    world.fake.override = &swapped;
    try expectError(error.RuntimeDigestMismatch, world.ensure(sandbox.path(), .linux_x86_64));
    try expect(try isEmptyTree(sandbox.path()));

    // Shorter: the size catches it.
    world.fake.override = linux_runtime[0 .. linux_runtime.len - 3];
    try expectError(error.RuntimeSizeMismatch, world.ensure(sandbox.path(), .linux_x86_64));
    try expect(try isEmptyTree(sandbox.path()));

    // Longer: stopped at the pinned size, never written past it.
    world.fake.override = linux_runtime ++ "and then some";
    try expectError(error.RuntimeFetchFailed, world.ensure(sandbox.path(), .linux_x86_64));
    try expect(try isEmptyTree(sandbox.path()));

    // No network at all.
    world.fake.override = null;
    world.fake.offline = true;
    try expectError(error.RuntimeFetchFailed, world.ensure(sandbox.path(), .linux_x86_64));
    try expect(try isEmptyTree(sandbox.path()));
}

test "a cached runtime that no longer matches is fetched again, never used" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer world.deinit();

    const path = try runtimes.cachedPath(allocator, sandbox.path(), .linux_x86_64, world.manifest.entry(.linux_x86_64).?);
    defer allocator.free(path);
    var tampered: [linux_runtime.len]u8 = linux_runtime.*;
    tampered[8] = '!';
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &tampered });
    try expectEqual(runtimes.Status.cached, runtimes.status(io, allocator, &world.manifest, .linux_x86_64, sandbox.path(), .windows_x86_64));

    var resolved = try world.ensure(sandbox.path(), .linux_x86_64);
    defer resolved.deinit();
    try expectEqual(runtimes.Source.downloaded, resolved.source);
    try expectEqual(@as(usize, 1), world.fake.calls);
    const bytes = try readWhole(path);
    defer allocator.free(bytes);
    try expectEqualStrings(linux_runtime, bytes);
}

test "a pinned runtime that is not that OS's executable is refused even though its digest matches" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // A release that attached the Windows build under the Linux name.
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = windows_runtime }});
    defer world.deinit();
    try expectError(error.RuntimeWrongFormat, world.ensure(sandbox.path(), .linux_x86_64));
    try expect(try isEmptyTree(sandbox.path()));
}

test "offline, a cached runtime still resolves and a missing one is RuntimeNotCached" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{
        .{ .target = .linux_x86_64, .bytes = linux_runtime },
        .{ .target = .macos_aarch64, .bytes = macos_runtime },
    });
    defer world.deinit();
    var fetched = try world.ensure(sandbox.path(), .linux_x86_64);
    fetched.deinit();

    var cached = try runtimes.ensure(.{ .allocator = allocator, .io = io, .manifest = &world.manifest, .target = .linux_x86_64, .cache_dir = sandbox.path(), .host = .windows_x86_64 });
    defer cached.deinit();
    try expectEqual(runtimes.Source.cached, cached.source);
    try expectError(error.RuntimeNotCached, runtimes.ensure(.{ .allocator = allocator, .io = io, .manifest = &world.manifest, .target = .macos_aarch64, .cache_dir = sandbox.path(), .host = .windows_x86_64 }));
}

test "a target the manifest does not pin is RuntimeNotPinned before any request" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer world.deinit();
    try expectError(error.RuntimeNotPinned, world.ensure(sandbox.path(), .macos_aarch64));
    try expectEqual(@as(usize, 0), world.fake.calls);
}

test "status tells host, cached, missing and not pinned apart without a hash or a request" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{
        .{ .target = .linux_x86_64, .bytes = linux_runtime },
        .{ .target = .macos_aarch64, .bytes = macos_runtime },
    });
    defer world.deinit();
    var fetched = try world.ensure(sandbox.path(), .linux_x86_64);
    fetched.deinit();
    const calls = world.fake.calls;

    try expectEqual(runtimes.Status.host, runtimes.status(io, allocator, &world.manifest, .windows_x86_64, sandbox.path(), .windows_x86_64));
    try expectEqual(runtimes.Status.cached, runtimes.status(io, allocator, &world.manifest, .linux_x86_64, sandbox.path(), .windows_x86_64));
    try expectEqual(runtimes.Status.missing, runtimes.status(io, allocator, &world.manifest, .macos_aarch64, sandbox.path(), .windows_x86_64));
    try expectEqual(runtimes.Status.not_pinned, runtimes.status(io, allocator, &world.manifest, .windows_x86_64, sandbox.path(), .linux_x86_64));
    try expectEqual(calls, world.fake.calls);
}

test "the runtime cache is per user, and each runtime's folder is named by its digest" {
    const home = if (@import("builtin").os.tag == .windows) "C:\\Users\\player" else "/home/player";
    const from_home = runtimes.cacheDirWith(allocator, .{ .home = home }).?;
    defer allocator.free(from_home);
    try expect(std.mem.startsWith(u8, from_home, home));
    try expect(std.mem.endsWith(u8, from_home, "runtimes"));
    try expect(std.mem.indexOf(u8, from_home, "zigame") != null);
    try expect(runtimes.cacheDirWith(allocator, .{}) == null);
    if (@import("builtin").os.tag == .windows) {
        const local = runtimes.cacheDirWith(allocator, .{ .local_app_data = "D:\\Local", .home = home }).?;
        defer allocator.free(local);
        try expectEqualStrings("D:\\Local\\zigame\\runtimes", local);
    }
    // A Mac keeps what can be downloaded again in ~/Library/Caches.
    if (@import("builtin").os.tag == .macos) try expectEqualStrings("/home/player/Library/Caches/zigame/runtimes", from_home);

    const entry = runtimes.Entry{ .url = "https://x.test/zigame-linux-x86_64", .size = 5, .sha256 = &sha256Hex(linux_runtime) };
    const path = try runtimes.cachedPath(allocator, "cache", .linux_x86_64, entry);
    defer allocator.free(path);
    const expected_folder = "linux-x86_64-" ++ sha256Hex(linux_runtime)[0..runtimes.cache_id_len];
    try expectEqualStrings(expected_folder, std.fs.path.basename(std.fs.path.dirname(path).?));
    const windows_path = try runtimes.cachedPath(allocator, "cache", .windows_x86_64, entry);
    defer allocator.free(windows_path);
    try expectEqualStrings("zigame.exe", std.fs.path.basename(windows_path));
}

// ─── A bundle for an OS this machine is not ──────────────────────────────────

test "a bundle for another OS ships that OS's runtime under that OS's name, in its own folder" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Moon Game");
    defer allocator.free(project_dir);
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer world.deinit();
    const cache = try sandbox.sub("cache");
    defer allocator.free(cache);
    var runtime = try world.ensure(cache, .linux_x86_64);
    defer runtime.deinit();

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = runtime.path,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
    }, null);
    defer result.deinit();

    // <project>/dist/linux-x86_64/Moon Game/Moon Game — no `.exe`, whatever
    // machine built it, and never on top of this machine's own bundle.
    try expectEqualStrings("Moon Game", result.executable_name);
    try expectEqualStrings("Moon Game", std.fs.path.basename(result.root));
    try expectEqualStrings("linux-x86_64", std.fs.path.basename(std.fs.path.dirname(result.root).?));
    const launcher = try readFile(&.{ result.root, "Moon Game" });
    defer allocator.free(launcher);
    try expectEqualStrings(linux_runtime, launcher);
    try expect(has(&.{ result.root, launch.file_name }));
    try expect(has(&.{ result.root, "game", "project.json" }));
    try expect(!has(&.{ project_dir, "dist", "Moon Game" }));
}

test "a zigame with its version in its file name calls the launcher after the game, and nothing more" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Star Game");
    defer allocator.free(project_dir);
    const Case = struct { zigame: []const u8, bytes: []const u8, launcher: []const u8 };
    for ([_]Case{
        .{ .zigame = "zigame-1.0.0", .bytes = linux_runtime, .launcher = "Star Game" },
        .{ .zigame = "zigame-1.0.0.exe", .bytes = windows_runtime, .launcher = "Star Game.exe" },
    }) |case| {
        const zigame = try sandbox.write(case.zigame, case.bytes);
        defer allocator.free(zigame);
        var result = try bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .executable = zigame,
            .customize_windows_executable = false,
        }, null);
        defer result.deinit();
        try expectEqualStrings(case.launcher, result.executable_name);
        try expect(has(&.{ result.root, case.launcher }));
    }
}

test "a launcher that is not the target's executable is refused before anything is written" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Moon Game");
    defer allocator.free(project_dir);
    const windows_exe = try sandbox.write("zigame.exe", windows_runtime);
    defer allocator.free(windows_exe);

    try expectError(error.LauncherNotForTarget, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = windows_exe,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
    }, null));
    try expect(!has(&.{ project_dir, "dist", "linux-x86_64" }));
}

test "an update for another OS is refused: it is published from that OS or the workflow" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Moon Game");
    defer allocator.free(project_dir);
    const linux_exe = try sandbox.write("zigame", linux_runtime);
    defer allocator.free(linux_exe);

    try expectError(error.CrossTargetUpdate, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = linux_exe,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
        .update_url = "https://x.test/game/",
    }, null));
    try expect(!has(&.{ project_dir, "dist", "linux-x86_64" }));
}

test "a Linux tarball that knows its target refuses a Windows launcher and names its arch" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const windows_bundle = try sandbox.bundleWith("win", "My Game", windows_runtime);
    defer allocator.free(windows_bundle);
    const out = try sandbox.sub("out");
    defer allocator.free(out);
    try std.Io.Dir.cwd().createDirPath(io, out);

    try expectError(error.LauncherNotForTarget, linux.write(allocator, io, windows_bundle, out, .{ .name = "My Game", .executable_name = "My Game", .target = .linux_x86_64 }));
    try expectError(error.NotALinuxTarget, linux.write(allocator, io, windows_bundle, out, .{ .name = "My Game", .executable_name = "My Game", .target = .macos_aarch64 }));

    const linux_bundle = try sandbox.bundleWith("lin", "My Game", linux_runtime);
    defer allocator.free(linux_bundle);
    var result = try linux.write(allocator, io, linux_bundle, out, .{ .name = "My Game", .target = .linux_x86_64 });
    defer result.deinit();
    try expectEqualStrings("My Game-linux-x86_64.tar.gz", std.fs.path.basename(result.archive_path));
}

test "an .app that knows its target refuses a launcher that is not Mach-O" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const windows_bundle = try sandbox.bundleWith("win", "My Game", windows_runtime);
    defer allocator.free(windows_bundle);
    const out = try sandbox.sub("out");
    defer allocator.free(out);
    try std.Io.Dir.cwd().createDirPath(io, out);
    try expectError(error.LauncherNotForTarget, mac_app.write(allocator, io, windows_bundle, out, .{ .name = "My Game", .executable_name = "My Game", .target = .macos_aarch64 }));
    try expect(!has(&.{ out, "My Game.app" }));

    const mac_bundle = try sandbox.bundleWith("mac", "My Game", macos_runtime);
    defer allocator.free(mac_bundle);
    var app = try mac_app.write(allocator, io, mac_bundle, out, .{ .name = "My Game", .target = .macos_aarch64 });
    defer app.deinit();
    const launcher = try readFile(&.{ app.path, "Contents", "MacOS", "My Game" });
    defer allocator.free(launcher);
    try expectEqualStrings(macos_runtime, launcher);
}

// ─── Pinning a release ───────────────────────────────────────────────────────

test "a pin renders sorted and indented, and parses back to the same entries" {
    var world = try Network.init(&.{
        .{ .target = .macos_aarch64, .bytes = macos_runtime },
        .{ .target = .linux_x86_64, .bytes = linux_runtime },
    });
    defer world.deinit();
    const text = try runtimes.render(allocator, &world.manifest);
    defer allocator.free(text);
    // Sorted by key, whatever order the release listed them in.
    try expect(std.mem.indexOf(u8, text, "linux-x86_64").? < std.mem.indexOf(u8, text, "macos-aarch64").?);
    try expect(std.mem.indexOf(u8, text, "\n  \"targets\": {") != null);
    try expect(std.mem.endsWith(u8, text, "}\n"));
    var again = try runtimes.parse(allocator, text);
    defer again.deinit();
    try expectEqualStrings(world.manifest.engine(), again.engine());
    try expectEqualStrings(world.manifest.release(), again.release());
    for (std.enums.values(Target)) |target| {
        const before = world.manifest.entry(target) orelse {
            try expect(again.entry(target) == null);
            continue;
        };
        const after = again.entry(target).?;
        try expectEqualStrings(before.url, after.url);
        try expectEqual(before.size, after.size);
        try expectEqualStrings(before.sha256, after.sha256);
    }
    // The pin this engine carries is written the same way.
    var pinned = try runtimes.pinned(allocator);
    defer pinned.deinit();
    const rendered = try runtimes.render(allocator, &pinned);
    defer allocator.free(rendered);
    try expectEqualStrings(runtimes.pinned_json, rendered);
}

test "pinning a release downloads every runtime it names and re-checks each one before writing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const published = [_]Published{
        .{ .target = .linux_x86_64, .bytes = linux_runtime },
        .{ .target = .macos_aarch64, .bytes = macos_runtime },
        .{ .target = .windows_x86_64, .bytes = windows_runtime },
    };
    var release = try Release.init(&published);
    defer release.deinit();

    const text = try runtimes.pinFromRelease(.{
        .allocator = allocator,
        .io = io,
        .fetcher = release.fetcher(),
        .url = Release.manifest_url,
        .work_dir = sandbox.path(),
    });
    defer allocator.free(text);
    var pin = try runtimes.parse(allocator, text);
    defer pin.deinit();
    try expectEqual(@as(usize, 3), pin.pinnedCount());
    // Every runtime was fetched, the host's included: a pin is for every machine.
    try expectEqual(@as(usize, 1 + published.len), release.network.fake.calls);
    try expectEqualStrings(&sha256Hex(windows_runtime), pin.entry(.windows_x86_64).?.sha256);
}

test "a release whose runtime does not match what it claims is never pinned" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var release = try Release.init(&.{
        .{ .target = .linux_x86_64, .bytes = linux_runtime },
        .{ .target = .macos_aarch64, .bytes = macos_runtime },
    });
    defer release.deinit();
    var tampered: [macos_runtime.len]u8 = macos_runtime.*;
    tampered[10] ^= 1;
    release.network.fake.override = &tampered;
    try expectError(error.RuntimeDigestMismatch, runtimes.pinFromRelease(.{
        .allocator = allocator,
        .io = io,
        .fetcher = release.fetcher(),
        .url = Release.manifest_url,
        .work_dir = sandbox.path(),
    }));

    // …nor one that is not a release manifest at all.
    release.body_override = "<html>not found</html>";
    try expectError(error.NotARuntimeManifest, runtimes.pinFromRelease(.{
        .allocator = allocator,
        .io = io,
        .fetcher = release.fetcher(),
        .url = Release.manifest_url,
        .work_dir = sandbox.path(),
    }));
}

test "a tag names the release's runtimes.json on the engine's repository" {
    var buffer: [256]u8 = undefined;
    const url = try runtimes.releaseManifestUrl(&buffer, "v0.1.0");
    try expectEqualStrings("https://github.com/Lightning-Studio-Soft/zigame/releases/download/v0.1.0/runtimes.json", url);
    try expectEqualStrings("https://x.test/r.json", try runtimes.releaseManifestUrl(&buffer, "https://x.test/r.json"));
}

// ─── The browser module ──────────────────────────────────────────────────────

test "the browser module is pinned beside the runtimes: fetched once, checked to be WebAssembly, cached by its digest" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.initWithWeb(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }}, web_module);
    defer world.deinit();
    try expectEqual(@as(u64, web_module.len), world.manifest.web().?.size);
    try expectEqual(runtimes.Status.missing, runtimes.webStatus(io, allocator, &world.manifest, sandbox.path()));

    var first = try world.ensureWeb(sandbox.path());
    defer first.deinit();
    try expectEqual(runtimes.Source.downloaded, first.source);
    try expectEqualStrings("zigame.wasm", std.fs.path.basename(first.path));
    const folder = std.fs.path.basename(std.fs.path.dirname(first.path).?);
    try expect(std.mem.startsWith(u8, folder, "web-"));
    try expectEqualStrings(sha256Hex(web_module)[0..runtimes.cache_id_len], folder["web-".len..]);
    const cached = try readWhole(first.path);
    defer allocator.free(cached);
    try expectEqualStrings(web_module, cached);
    try expectEqual(@as(usize, 1), world.fake.calls);
    try expectEqual(runtimes.Status.cached, runtimes.webStatus(io, allocator, &world.manifest, sandbox.path()));

    var second = try world.ensureWeb(sandbox.path());
    defer second.deinit();
    try expectEqual(runtimes.Source.cached, second.source);
    try expectEqualStrings(first.path, second.path);
    try expectEqual(@as(usize, 1), world.fake.calls);

    // Offline, the cache still answers.
    world.fake.offline = true;
    var offline = try runtimes.ensureWeb(.{ .allocator = allocator, .io = io, .manifest = &world.manifest, .cache_dir = sandbox.path() });
    defer offline.deinit();
    try expectEqual(runtimes.Source.cached, offline.source);
}

test "a browser module that is not the pinned bytes, or not WebAssembly, is refused and leaves nothing in the cache" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.initWithWeb(&.{}, web_module);
    defer world.deinit();

    var swapped: [web_module.len]u8 = web_module.*;
    swapped[swapped.len - 1] ^= 1;
    world.fake.web_override = &swapped;
    try expectError(error.RuntimeDigestMismatch, world.ensureWeb(sandbox.path()));
    try expect(try isEmptyTree(sandbox.path()));

    world.fake.web_override = web_module[0 .. web_module.len - 2];
    try expectError(error.RuntimeSizeMismatch, world.ensureWeb(sandbox.path()));
    try expect(try isEmptyTree(sandbox.path()));

    // A pin whose digest matches a file that is not WebAssembly (a release that
    // attached the wrong file): refused on its first bytes.
    const not_wasm = "\x7fELF the Linux runtime attached as the browser module";
    var wrong = try Network.initWithWeb(&.{}, not_wasm);
    defer wrong.deinit();
    try expectError(error.WebModuleWrongFormat, wrong.ensureWeb(sandbox.path()));
    try expect(try isEmptyTree(sandbox.path()));

    // Offline with nothing cached.
    world.fake.web_override = null;
    try expectError(error.RuntimeNotCached, runtimes.ensureWeb(.{ .allocator = allocator, .io = io, .manifest = &world.manifest, .cache_dir = sandbox.path() }));
}

test "a pin with no browser module still parses and asks for none; a bad one is not a pin" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.init(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }});
    defer world.deinit();
    try expect(world.manifest.web() == null);
    try expectError(error.WebModuleNotPinned, world.ensureWeb(sandbox.path()));
    try expectEqual(@as(usize, 0), world.fake.calls);
    try expectEqual(runtimes.Status.not_pinned, runtimes.webStatus(io, allocator, &world.manifest, sandbox.path()));

    // The browser module is held to the runtimes' rules: https, a size, a digest.
    const digest = sha256Hex(web_module);
    var buffer: [512]u8 = undefined;
    const plain_http = try std.fmt.bufPrint(&buffer, "{{\"zigame_runtimes\":1,\"engine\":\"1\",\"targets\":{{}},\"web\":{{\"url\":\"http://x.test/zigame.wasm\",\"size\":9,\"sha256\":\"{s}\"}}}}", .{&digest});
    try expectError(error.NotARuntimeManifest, runtimes.parse(allocator, plain_http));
}

test "a pin renders the browser module after the targets and parses back to it" {
    var world = try Network.initWithWeb(&.{.{ .target = .linux_x86_64, .bytes = linux_runtime }}, web_module);
    defer world.deinit();
    const text = try runtimes.render(allocator, &world.manifest);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"targets\"").? < std.mem.indexOf(u8, text, "\n  \"web\": {").?);
    var again = try runtimes.parse(allocator, text);
    defer again.deinit();
    try expectEqualStrings(world.manifest.web().?.sha256, again.web().?.sha256);
    try expectEqualStrings(world.manifest.web().?.url, again.web().?.url);
    const twice = try runtimes.render(allocator, &again);
    defer allocator.free(twice);
    try expectEqualStrings(text, twice);
}

test "a release's runtimes.json in the shape release.yml writes, web_archive included, parses and renders back the same" {
    // The pin job's jq output (.github/workflows/release.yml -> "Assemble
    // runtimes.json"): the targets, then the browser module, then the engine
    // archive a project's own Zig is linked with for the browser (D30 (9)).
    const text =
        \\{
        \\  "zigame_runtimes": 1,
        \\  "engine": "1.0.0",
        \\  "release": "https://github.com/o/r/releases/tag/v1.0.0",
        \\  "targets": {
        \\    "linux-x86_64": {
        \\      "url": "https://github.com/o/r/releases/download/v1.0.0/zigame-linux-x86_64",
        \\      "size": 33,
        \\      "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
        \\    }
        \\  },
        \\  "web": {
        \\    "url": "https://github.com/o/r/releases/download/v1.0.0/zigame.wasm",
        \\    "size": 11,
        \\    "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        \\  },
        \\  "web_archive": {
        \\    "url": "https://github.com/o/r/releases/download/v1.0.0/libzigame-web.a",
        \\    "size": 22,
        \\    "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        \\  }
        \\}
        \\
    ;
    var pin = try runtimes.parse(allocator, text);
    defer pin.deinit();
    const rendered = try runtimes.render(allocator, &pin);
    defer allocator.free(rendered);
    try expectEqualStrings(text, rendered);
}

test "pinning a release downloads and checks its browser module too" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const published = [_]Published{.{ .target = .linux_x86_64, .bytes = linux_runtime }};
    var release = try Release.initWithWeb(&published, web_module);
    defer release.deinit();
    const text = try runtimes.pinFromRelease(.{ .allocator = allocator, .io = io, .fetcher = release.fetcher(), .url = Release.manifest_url, .work_dir = sandbox.path() });
    defer allocator.free(text);
    var pin = try runtimes.parse(allocator, text);
    defer pin.deinit();
    try expectEqualStrings(&sha256Hex(web_module), pin.web().?.sha256);
    // The manifest, the runtime and the browser module.
    try expectEqual(@as(usize, 3), release.network.fake.calls);

    var tampered: [web_module.len]u8 = web_module.*;
    tampered[12] ^= 1;
    release.network.fake.web_override = &tampered;
    var fresh = try Sandbox.init();
    defer fresh.deinit();
    try expectError(error.RuntimeDigestMismatch, runtimes.pinFromRelease(.{ .allocator = allocator, .io = io, .fetcher = release.fetcher(), .url = Release.manifest_url, .work_dir = fresh.path() }));
}

test "the engine archive a release pins is downloaded once, checked and cached beside the module's own; a file that is not an ar archive is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var world = try Network.initWithWebFiles(&.{}, web_module, web_archive);
    defer world.deinit();
    const options: runtimes.WebOptions = .{ .allocator = allocator, .io = io, .manifest = &world.manifest, .cache_dir = sandbox.path(), .fetcher = world.fake.fetcher() };

    try expectEqual(runtimes.Status.missing, runtimes.webFileStatus(io, allocator, &world.manifest, sandbox.path(), .archive));
    var first = try runtimes.ensureWebFile(options, .archive);
    defer first.deinit();
    try expectEqual(runtimes.Source.downloaded, first.source);
    try expect(std.mem.endsWith(u8, first.path, "libzigame-web.a"));
    try expectEqual(@as(usize, 1), world.fake.calls);
    try expectEqual(runtimes.Status.cached, runtimes.webFileStatus(io, allocator, &world.manifest, sandbox.path(), .archive));
    // The module is a file of its own: still not downloaded.
    try expectEqual(runtimes.Status.missing, runtimes.webFileStatus(io, allocator, &world.manifest, sandbox.path(), .module));

    var second = try runtimes.ensureWebFile(options, .archive);
    defer second.deinit();
    try expectEqual(runtimes.Source.cached, second.source);
    try expectEqualStrings(first.path, second.path);
    try expectEqual(@as(usize, 1), world.fake.calls);

    var module = try runtimes.ensureWebFile(options, .module);
    defer module.deinit();
    try expect(!std.mem.eql(u8, module.path, first.path));

    // A pin whose digest matches a file that is not an ar archive (the module
    // attached in its place): refused on its first bytes.
    var fresh = try Sandbox.init();
    defer fresh.deinit();
    var wrong = try Network.initWithWebFiles(&.{}, null, web_module);
    defer wrong.deinit();
    try expectError(error.WebArchiveWrongFormat, runtimes.ensureWebFile(.{ .allocator = allocator, .io = io, .manifest = &wrong.manifest, .cache_dir = fresh.path(), .fetcher = wrong.fake.fetcher() }, .archive));
    try expect(try isEmptyTree(fresh.path()));

    // A tampered mirror.
    var tampered: [web_archive.len]u8 = web_archive.*;
    tampered[tampered.len - 1] ^= 1;
    var mirror = try Network.initWithWebFiles(&.{}, null, web_archive);
    defer mirror.deinit();
    mirror.fake.archive_override = &tampered;
    try expectError(error.RuntimeDigestMismatch, runtimes.ensureWebFile(.{ .allocator = allocator, .io = io, .manifest = &mirror.manifest, .cache_dir = fresh.path(), .fetcher = mirror.fake.fetcher() }, .archive));
    try expect(try isEmptyTree(fresh.path()));

    // A release made before it carried one.
    var older = try Network.initWithWeb(&.{}, web_module);
    defer older.deinit();
    try expectEqual(runtimes.Status.not_pinned, runtimes.webFileStatus(io, allocator, &older.manifest, fresh.path(), .archive));
    try expectError(error.WebArchiveNotPinned, runtimes.ensureWebFile(.{ .allocator = allocator, .io = io, .manifest = &older.manifest, .cache_dir = fresh.path(), .fetcher = older.fake.fetcher() }, .archive));
    try expect(std.mem.indexOf(u8, runtimes.describe(error.WebArchiveNotPinned), "zig build web") != null);
}

test "pinning a release downloads and checks its engine archive too" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const published = [_]Published{.{ .target = .linux_x86_64, .bytes = linux_runtime }};
    var release = try Release.initWithWebFiles(&published, web_module, web_archive);
    defer release.deinit();
    const text = try runtimes.pinFromRelease(.{ .allocator = allocator, .io = io, .fetcher = release.fetcher(), .url = Release.manifest_url, .work_dir = sandbox.path() });
    defer allocator.free(text);
    var pin = try runtimes.parse(allocator, text);
    defer pin.deinit();
    try expectEqualStrings(&sha256Hex(web_archive), pin.webFile(.archive).?.sha256);
    // The manifest, the runtime, the browser module and the engine archive.
    try expectEqual(@as(usize, 4), release.network.fake.calls);

    var tampered: [web_archive.len]u8 = web_archive.*;
    tampered[10] ^= 1;
    release.network.fake.archive_override = &tampered;
    var fresh = try Sandbox.init();
    defer fresh.deinit();
    try expectError(error.RuntimeDigestMismatch, runtimes.pinFromRelease(.{ .allocator = allocator, .io = io, .fetcher = release.fetcher(), .url = Release.manifest_url, .work_dir = fresh.path() }));
}

/// A release: its `runtimes.json` at `manifest_url`, and the runtimes it names.
const Release = struct {
    const manifest_url = "https://releases.test/v0.1.0/runtimes.json";

    network: Network,
    manifest_body: []u8,
    /// Served for `manifest_url` instead of the real manifest.
    body_override: ?[]const u8 = null,

    fn init(published: []const Published) !Release {
        return initWithWeb(published, null);
    }

    fn initWithWeb(published: []const Published, web: ?[]const u8) !Release {
        return initWithWebFiles(published, web, null);
    }

    fn initWithWebFiles(published: []const Published, web: ?[]const u8, archive: ?[]const u8) !Release {
        var network = try Network.initWithWebFiles(published, web, archive);
        errdefer network.deinit();
        return .{ .network = network, .manifest_body = try manifestJsonWithWebFiles(published, web, archive) };
    }

    fn fetcher(self: *Release) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *Release = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, url, manifest_url)) {
            self.network.fake.calls += 1;
            sink.writeAll(self.body_override orelse self.manifest_body) catch return update.FetchError.WriteFailed;
            return;
        }
        return self.network.fake.fetcher().fetch(url, sink);
    }

    fn deinit(self: *Release) void {
        allocator.free(self.manifest_body);
        self.network.deinit();
    }
};

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// One runtime a fake release publishes.
pub const Published = struct {
    target: Target,
    bytes: []const u8,
};

/// SHA-256 of `bytes`, lower-case hex.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{digest}) catch unreachable;
    return hex;
}

/// The URL a fake release serves `target`'s runtime from.
pub fn runtimeUrl(buffer: []u8, target: Target) []const u8 {
    return std.fmt.bufPrint(buffer, "https://releases.test/v{s}/zigame-{s}{s}", .{ engine_version, target.key(), target.extension() }) catch unreachable;
}

/// The URL a fake release serves the browser module from.
pub fn webUrl(buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "https://releases.test/v{s}/zigame.wasm", .{engine_version}) catch unreachable;
}

/// The URL a fake release serves the engine archive from.
pub fn archiveUrl(buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "https://releases.test/v{s}/libzigame-web.a", .{engine_version}) catch unreachable;
}

/// A runtime manifest pinning exactly `published`. Caller frees.
pub fn manifestJson(published: []const Published) ![]u8 {
    return manifestJsonWithWeb(published, null);
}

/// A runtime manifest pinning `published` and, when given, the browser module
/// `web`. Caller frees.
pub fn manifestJsonWithWeb(published: []const Published, web: ?[]const u8) ![]u8 {
    return manifestJsonWithWebFiles(published, web, null);
}

/// `manifestJsonWithWeb` that also pins, when given, the engine archive
/// `archive` (as release.yml does, under "web_archive"). Caller frees.
pub fn manifestJsonWithWebFiles(published: []const Published, web: ?[]const u8, archive: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.print("{{\"zigame_runtimes\":1,\"engine\":\"{s}\",\"release\":\"https://releases.test/v{s}\",\"targets\":{{", .{ engine_version, engine_version });
    for (published, 0..) |item, index| {
        var url_buffer: [128]u8 = undefined;
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("\"{s}\":{{\"url\":\"{s}\",\"size\":{d},\"sha256\":\"{s}\"}}", .{ item.target.key(), runtimeUrl(&url_buffer, item.target), item.bytes.len, &sha256Hex(item.bytes) });
    }
    try out.writer.writeByte('}');
    if (web) |bytes| {
        var url_buffer: [128]u8 = undefined;
        try out.writer.print(",\"web\":{{\"url\":\"{s}\",\"size\":{d},\"sha256\":\"{s}\"}}", .{ webUrl(&url_buffer), bytes.len, &sha256Hex(bytes) });
    }
    if (archive) |bytes| {
        var url_buffer: [128]u8 = undefined;
        try out.writer.print(",\"web_archive\":{{\"url\":\"{s}\",\"size\":{d},\"sha256\":\"{s}\"}}", .{ archiveUrl(&url_buffer), bytes.len, &sha256Hex(bytes) });
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

/// A fetcher that serves each runtime at its URL and counts the requests.
pub const FakeFetcher = struct {
    published: []const Published,
    calls: usize = 0,
    /// Served instead of the real bytes (a corrupted mirror).
    override: ?[]const u8 = null,
    offline: bool = false,
    /// The browser module served at `webUrl`, or none.
    web: ?[]const u8 = null,
    /// Served instead of the browser module's bytes.
    web_override: ?[]const u8 = null,
    /// The engine archive served at `archiveUrl`, or none.
    archive: ?[]const u8 = null,
    /// Served instead of the engine archive's bytes.
    archive_override: ?[]const u8 = null,

    pub fn fetcher(self: *FakeFetcher) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeFetcher = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.offline) return update.FetchError.FetchFailed;
        if (self.web) |bytes| {
            var web_buffer: [128]u8 = undefined;
            if (std.mem.eql(u8, url, webUrl(&web_buffer))) {
                sink.writeAll(self.web_override orelse bytes) catch return update.FetchError.WriteFailed;
                return;
            }
        }
        if (self.archive) |bytes| {
            var archive_buffer: [128]u8 = undefined;
            if (std.mem.eql(u8, url, archiveUrl(&archive_buffer))) {
                sink.writeAll(self.archive_override orelse bytes) catch return update.FetchError.WriteFailed;
                return;
            }
        }
        for (self.published) |item| {
            var url_buffer: [128]u8 = undefined;
            if (!std.mem.eql(u8, url, runtimeUrl(&url_buffer, item.target))) continue;
            sink.writeAll(self.override orelse item.bytes) catch return update.FetchError.WriteFailed;
            return;
        }
        return update.FetchError.FetchFailed;
    }
};

/// A release and the fake network in front of it.
pub const Network = struct {
    manifest: runtimes.Manifest,
    fake: FakeFetcher,

    pub fn init(published: []const Published) !Network {
        return initWithWeb(published, null);
    }

    /// A release that also publishes the browser module `web`.
    pub fn initWithWeb(published: []const Published, web: ?[]const u8) !Network {
        return initWithWebFiles(published, web, null);
    }

    /// A release that also publishes the engine archive `archive`.
    pub fn initWithWebFiles(published: []const Published, web: ?[]const u8, archive: ?[]const u8) !Network {
        const json = try manifestJsonWithWebFiles(published, web, archive);
        defer allocator.free(json);
        return .{ .manifest = try runtimes.parse(allocator, json), .fake = .{ .published = published, .web = web, .archive = archive } };
    }

    /// `ensure` as a Windows machine that can download.
    pub fn ensure(self: *Network, cache_dir: []const u8, target: Target) !runtimes.Resolved {
        return runtimes.ensure(.{
            .allocator = allocator,
            .io = io,
            .manifest = &self.manifest,
            .target = target,
            .cache_dir = cache_dir,
            .fetcher = self.fake.fetcher(),
            .host = .windows_x86_64,
            .host_executable = "unused-host-executable",
        });
    }

    /// `ensureWeb` as a machine that can download.
    pub fn ensureWeb(self: *Network, cache_dir: []const u8) !runtimes.Resolved {
        return runtimes.ensureWeb(.{
            .allocator = allocator,
            .io = io,
            .manifest = &self.manifest,
            .cache_dir = cache_dir,
            .fetcher = self.fake.fetcher(),
        });
    }

    pub fn deinit(self: *Network) void {
        self.manifest.deinit();
    }
};

/// A fresh temp directory plus its absolute path.
pub const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    pub fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    pub fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    pub fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }

    /// Write a file under the sandbox; returns its absolute path (caller frees).
    pub fn write(self: *const Sandbox, relative: []const u8, contents: []const u8) ![]u8 {
        const full = try self.sub(relative);
        errdefer allocator.free(full);
        if (std.fs.path.dirname(full)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = contents });
        return full;
    }

    /// A sandbox3d project under `<sandbox>/project`. Caller frees.
    pub fn project(self: *const Sandbox, name: []const u8) ![]u8 {
        const dir = try self.sub("project");
        errdefer allocator.free(dir);
        var created = try project_mod.Project.createWithOptions(allocator, dir, "sandbox3d", name, .{ .git = false });
        created.deinit();
        return dir;
    }

    /// A folder bundle as `zigame build` leaves it, whose launcher (`<name>`,
    /// no extension) holds `launcher`. Returns its root (caller frees).
    pub fn bundleWith(self: *const Sandbox, folder: []const u8, name: []const u8, launcher: []const u8) ![]u8 {
        const root = try std.fs.path.join(allocator, &.{ self.path(), folder, name });
        errdefer allocator.free(root);
        try std.Io.Dir.cwd().createDirPath(io, root);
        try writeAt(&.{ root, name }, launcher);
        const launch_json = try launch.render(allocator, .{ .title = name });
        defer allocator.free(launch_json);
        try writeAt(&.{ root, launch.file_name }, launch_json);
        try writeAt(&.{ root, "game", "project.json" }, "{\"name\":\"My Game\",\"engine\":\"0.1.0\"}\n");
        try writeAt(&.{ root, "game", "scenes", "main.json" }, "{\"entities\":[]}\n");
        return root;
    }

    pub fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

fn writeAt(parts: []const []const u8, contents: []const u8) !void {
    const full = try std.fs.path.join(allocator, parts);
    defer allocator.free(full);
    if (std.fs.path.dirname(full)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = contents });
}

pub fn has(parts: []const []const u8) bool {
    const full = std.fs.path.join(allocator, parts) catch return false;
    defer allocator.free(full);
    return tree.exists(io, full);
}

pub fn readFile(parts: []const []const u8) ![]u8 {
    const full = try std.fs.path.join(allocator, parts);
    defer allocator.free(full);
    return readWhole(full);
}

pub fn readWhole(full: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(1 << 24));
}

/// True when no FILE is left anywhere under `root` (empty folders are fine:
/// a refused download may leave the folder it was going to land in).
fn isEmptyTree(root: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) {
            std.debug.print("left behind: {s}\n", .{entry.path});
            return false;
        }
    }
    return true;
}

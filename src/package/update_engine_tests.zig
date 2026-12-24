//! Tests for zigame's own update (`update_engine.zig`): which installs update
//! themselves, and what staging refuses. Fake network, a key made in the test,
//! everything in a temp folder.
const std = @import("std");
const engine = @import("update_engine.zig");
const sign = @import("manifest_sign.zig");
const testing_support = @import("update_engine_testing.zig");

const Kind = engine.Kind;
const Sandbox = testing_support.Sandbox;
const FakeNet = testing_support.FakeNet;
const Watch = @import("update.zig").Watch;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const hex_a: [64]u8 = @splat('a');
const hex_zero: [64]u8 = @splat('0');

fn stageWith(net: *FakeNet, install: *const engine.Install, overrides: struct {
    key_seed: u8 = 7,
    current: []const u8 = "1.1.0",
    skip: []const u8 = "",
    app_check: ?engine.AppCheck = null,
    watch: ?*Watch = null,
    io: std.Io = io,
}) !engine.Staged {
    const public = try testing_support.testPublic(overrides.key_seed);
    return engine.stage(.{
        .allocator = allocator,
        .io = overrides.io,
        .fetcher = net.fetcher(),
        .install = install,
        .public_key = &public,
        .current_version = overrides.current,
        .manifest_url = testing_support.list_url,
        .skip = overrides.skip,
        .app_check = overrides.app_check,
        .watch = overrides.watch,
    });
}

/// Nothing staged: no marker, no staged folder.
fn expectNothingStaged(install: *const engine.Install) !void {
    const pending = try install.workPath(allocator, engine.pending_name);
    defer allocator.free(pending);
    try expect(!testing_support.exists(pending));
    const staged = try install.workPath(allocator, engine.staged_dir_name);
    defer allocator.free(staged);
    try expect(!testing_support.exists(staged));
}

// ─── Which installs update themselves ────────────────────────────────────────

test "the zip's folder, the tarball's folder, the MSI's folder, the app and the AppImage are each recognised" {
    for (Kind.all) |kind| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var install = try testing_support.installed(&sandbox, kind, "1.1.0");
        defer install.deinit(allocator);
        try expectEqual(kind, install.kind);
        try expect(std.fs.path.isAbsolute(install.work));
    }
}

test "every kind keeps its work folder in the person's own data folder, and only a swap's side folder is beside the install" {
    for (Kind.all) |kind| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var install = try testing_support.installed(&sandbox, kind, "1.1.0");
        defer install.deinit(allocator);
        const data = switch (kind.target().os()) {
            .windows => try sandbox.join(&.{ "local", "zigame", "update" }),
            .macos => try sandbox.join(&.{ "home", "Library", "Application Support", "zigame", "update" }),
            .linux => try sandbox.join(&.{ "home", ".local", "state", "zigame", "update" }),
        };
        defer allocator.free(data);
        try expect(std.mem.startsWith(u8, install.work, data));
        if (kind == .windows_msi) {
            try expectEqualStrings(install.work, install.side);
        } else {
            const beside = try std.fs.path.join(allocator, &.{ install.parent, engine.work_dir_name });
            defer allocator.free(beside);
            try expectEqualStrings(beside, install.side);
        }
        if (kind == .windows_folder) {
            try expectEqual(@as(usize, 3), install.names().len);
            try expectEqualStrings("zigame.exe", install.names()[2]);
        }
    }
}

test "the app is swapped whole, under whatever name the person gave it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const apps = try sandbox.join(&.{"Applications"});
    defer allocator.free(apps);
    try testing_support.writeEntries(apps, .macos_app, "zigame 2.app", "1.1.0");
    const exe = try sandbox.join(&.{ "Applications", "zigame 2.app", "Contents", "MacOS", "zigame" });
    defer allocator.free(exe);
    const home = try sandbox.join(&.{"home"});
    defer allocator.free(home);
    var found = try engine.detect(allocator, io, .macos, exe, .{ .home = home });
    defer found.deinit(allocator);
    const install = found.install;
    try expectEqualStrings(apps, install.parent);
    try expectEqual(@as(usize, 1), install.names().len);
    try expectEqualStrings("zigame 2.app", install.names()[0]);
}

test "a build from source, a bare program and a copy without its licences never update themselves" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // A build from source: zig-out/bin/zigame, nothing beside it.
    const bare = try sandbox.join(&.{ "zig-out", "bin", "zigame" });
    defer allocator.free(bare);
    try testing_support.writeFile(bare, "\x7fELF");
    var found = try engine.detect(allocator, io, .linux, bare, .{});
    defer found.deinit(allocator);
    try expectEqual(engine.NotHere.other_layout, found.none);
    // An app path on Linux is not an app.
    const app_like = try sandbox.join(&.{ "x.app", "Contents", "MacOS", "zigame" });
    defer allocator.free(app_like);
    try testing_support.writeFile(app_like, "\x7fELF");
    var other = try engine.detect(allocator, io, .linux, app_like, .{});
    defer other.deinit(allocator);
    try expectEqual(engine.NotHere.other_layout, other.none);
    // A relative path is never trusted.
    var relative = try engine.detect(allocator, io, .linux, "zigame/zigame", .{});
    defer relative.deinit(allocator);
    try expectEqual(engine.NotHere.other_layout, relative.none);
}

test "an AppImage is recognised only when this program runs from its mount" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const apps = try sandbox.join(&.{"apps"});
    defer allocator.free(apps);
    try testing_support.writeEntries(apps, .linux_appimage, "zigame.AppImage", "1.1.0");
    const image = try sandbox.join(&.{ "apps", "zigame.AppImage" });
    defer allocator.free(image);
    const mount = try sandbox.join(&.{"mount"});
    defer allocator.free(mount);
    const elsewhere = try sandbox.join(&.{ "elsewhere", "zigame" });
    defer allocator.free(elsewhere);
    var found = try engine.detect(allocator, io, .linux, elsewhere, .{ .appimage = image, .appdir = mount });
    defer found.deinit(allocator);
    try expectEqual(engine.NotHere.other_layout, found.none);
}

test "codesign's team is read from its words, and an unsigned app has none" {
    try expectEqualStrings("ABCDE12345", engine.teamIdentifier("Executable=/x\nTeamIdentifier=ABCDE12345\nSealed Resources version=2"));
    try expectEqualStrings("", engine.teamIdentifier("Signature=adhoc\nTeamIdentifier=not set\n"));
    try expectEqualStrings("", engine.teamIdentifier("code object is not signed at all"));
}

test "on a Mac, the real check refuses a staged app that is not signed at all, at codesign, before Gatekeeper is asked" {
    // Mac-only: `/usr/bin/codesign` exists nowhere else. It only reads the
    // folder here (`--verify`): nothing is signed, and with the signature
    // refused `spctl`, which may ask Apple's servers, is never run.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "zigame.app/Contents/MacOS");
    try tmp.dir.writeFile(io, .{ .sub_path = "zigame.app/Contents/MacOS/zigame", .data = "#!/bin/sh\nexit 0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zigame.app/Contents/Info.plist", .data = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict><key>CFBundleExecutable</key><string>zigame</string></dict></plist>\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const app = try std.fs.path.join(allocator, &.{ buffer[0..length], "zigame.app" });
    defer allocator.free(app);
    try std.testing.expectError(error.SignatureInvalid, engine.AppCheck.system.run(null, allocator, io, app, app));
}

// ─── Staging: what it accepts ────────────────────────────────────────────────

test "every kind stages a newer release, checks it, and keeps it with its signed list" {
    for (Kind.all) |kind| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var install = try testing_support.installed(&sandbox, kind, "1.1.0");
        defer install.deinit(allocator);
        var net: FakeNet = .{};
        defer net.deinit();
        try testing_support.serveRelease(&net, &sandbox, kind, "1.2.0", .{});
        var app_check: testing_support.FakeAppCheck = .{};
        const staged = try stageWith(&net, &install, .{ .app_check = app_check.check() });
        try expectEqual(engine.Outcome.staged, staged.outcome);
        try expectEqualStrings("1.2.0", staged.version.slice());
        try expectEqual(@as(usize, if (kind == .macos_app) 1 else 0), app_check.calls);

        var pending = engine.readMarker(engine.Pending, allocator, io, &install, engine.pending_name).?;
        defer pending.deinit();
        try expectEqualStrings("1.2.0", pending.value.version);
        try expectEqualStrings(@tagName(kind), pending.value.kind);
        try expect(!pending.value.back);
        // The download and the list it was signed in; the copy unpacked to
        // check it is gone, and nothing was written beside the install.
        for ([_][]const u8{ kind.assetName(), engine.kept_list_name }) |name| {
            const path = try install.stagedPath(allocator, "1.2.0", name);
            defer allocator.free(path);
            try expect(testing_support.exists(path));
        }
        const check = try install.stagedPath(allocator, "1.2.0", "check");
        defer allocator.free(check);
        try expect(!testing_support.exists(check));
        if (kind != .windows_msi) try expect(!testing_support.exists(install.side));
        try engine.verifyStaged(allocator, io, &install, "1.2.0", &(try testing_support.testPublic(7)));
        // The installed copy is untouched.
        const live = try testing_support.labelOf(&install, install.parent);
        defer allocator.free(live);
        try expectEqualStrings("1.1.0", live);
    }
}

test "the newest release being this version stages nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.2.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{});
    const staged = try stageWith(&net, &install, .{ .current = "1.2.0" });
    try expectEqual(engine.Outcome.up_to_date, staged.outcome);
    try expect(!net.askedFor(net.download_url));
    try expectNothingStaged(&install);
}

test "the version that went back by itself is not downloaded again" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{});
    const staged = try stageWith(&net, &install, .{ .skip = "1.2.0" });
    try expectEqual(engine.Outcome.skipped, staged.outcome);
    try expect(!net.askedFor(net.download_url));
    try expectNothingStaged(&install);
}

// ─── Staging: what it refuses ────────────────────────────────────────────────

test "the built-in release key is a whole Ed25519 public key, so a release build updates itself" {
    try expectEqual(sign.public_text_len, engine.public_key.len);
    _ = try sign.parsePublic(engine.public_key);
}

test "a build without a key never fetches anything" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    const staged = engine.stage(.{
        .allocator = allocator,
        .io = io,
        .fetcher = net.fetcher(),
        .install = &install,
        .public_key = "",
        .manifest_url = testing_support.list_url,
    });
    try expectEqual(engine.Outcome.no_key, staged.outcome);
    try expectEqual(@as(usize, 0), net.asked.items.len);
}

test "a list signed with another key is refused before any download" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{ .key_seed = 9 });
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.bad_signature, staged.outcome);
    // Nothing in an unverified list is believed, not even its version.
    try expectEqualStrings("", staged.version.slice());
    try expect(!net.askedFor(net.download_url));
    try expectNothingStaged(&install);
}

test "an unsigned list is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{});
    // Drop the signature line.
    const at = std.mem.indexOf(u8, net.list, ",\n  \"signature\"").?;
    const unsigned = try std.fmt.allocPrint(allocator, "{s}\n}}\n", .{net.list[0..at]});
    allocator.free(net.list);
    net.list = unsigned;
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.unsigned, staged.outcome);
    try expect(!net.askedFor(net.download_url));
}

test "a game's update list signed with the right key is still not zigame's" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    const update = @import("update.zig");
    net.list = try update.renderManifest(allocator, .{
        .version = "1.2.0",
        .target_key = Kind.linux_folder.targetKey(),
        .url = testing_support.base_url ++ "/zigame-linux-x86_64.tar.gz",
        .size = 10,
        .sha256 = &hex_zero,
        .key = try testing_support.testKey(7),
    });
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.malformed, staged.outcome);
    try expectNothingStaged(&install);
}

test "a download whose digest is not the list's is deleted" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{ .sha256 = &hex_a });
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.digest_mismatch, staged.outcome);
    try expect(net.askedFor(net.download_url));
    try expectNothingStaged(&install);
}

test "a download cut short is deleted" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_appimage, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_appimage, "1.2.0", .{});
    // The server stops a few bytes early.
    const cut = try allocator.dupe(u8, net.download[0 .. net.download.len - 3]);
    allocator.free(net.download);
    net.download = cut;
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.size_mismatch, staged.outcome);
    try expectNothingStaged(&install);
}

test "a download longer than the list says stops at the list's size" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_appimage, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_appimage, "1.2.0", .{});
    const longer = try std.mem.concat(allocator, u8, &.{ net.download, "more bytes" });
    allocator.free(net.download);
    net.download = longer;
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.size_mismatch, staged.outcome);
    try expectNothingStaged(&install);
}

test "a download tells how much of it has arrived, and ends at the signed list's size" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_appimage, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_appimage, "1.2.0", .{});
    var watch: Watch = .{};
    const staged = try stageWith(&net, &install, .{ .watch = &watch });
    try expectEqual(engine.Outcome.staged, staged.outcome);
    const progress = watch.progress();
    try expectEqual(@as(u64, net.download.len), progress.total);
    try expectEqual(progress.total, progress.received);
}

test "a download cancelled half way stops there, says so, and leaves nothing behind" {
    for ([_]Kind{ .linux_appimage, .windows_folder }) |kind| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var install = try testing_support.installed(&sandbox, kind, "1.1.0");
        defer install.deinit(allocator);
        var watch: Watch = .{};
        var net: FakeNet = .{ .watch = &watch };
        defer net.deinit();
        try testing_support.serveRelease(&net, &sandbox, kind, "1.2.0", .{});
        net.cancel_after = net.download.len / 2;
        const staged = try stageWith(&net, &install, .{ .watch = &watch });
        try expectEqual(engine.Outcome.cancelled, staged.outcome);
        try expectEqualStrings("1.2.0", staged.version.slice());
        try expect(watch.progress().received < net.download.len);
        try expectNothingStaged(&install);
    }
}

test "a disk that fills during the download leaves nothing behind" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .windows_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{ .fail_write_after = 20 };
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .windows_folder, "1.2.0", .{});
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.write_failed, staged.outcome);
    try expectNothingStaged(&install);
}

test "a disk that is full at any write of an update is what is said, and nothing stays" {
    for (Kind.all) |kind| {
        var fits: usize = 0;
        while (true) : (fits += 1) {
            errdefer std.debug.print("{s}, full after {d} writes\n", .{ @tagName(kind), fits });
            var sandbox = try Sandbox.init();
            defer sandbox.deinit();
            var install = try testing_support.installed(&sandbox, kind, "1.1.0");
            defer install.deinit(allocator);
            var net: FakeNet = .{};
            defer net.deinit();
            try testing_support.serveRelease(&net, &sandbox, kind, "1.2.0", .{});
            var app_check: testing_support.FakeAppCheck = .{};
            var disk: testing_support.FullDisk = .{};
            const staged = try stageWith(&net, &install, .{ .app_check = app_check.check(), .io = disk.set(fits) });
            if (!testing_support.FullDisk.was_full) {
                try expectEqual(engine.Outcome.staged, staged.outcome);
                break;
            }
            // Not "the download does not hold zigame": it does.
            try expectEqual(engine.Outcome.write_failed, staged.outcome);
            try expectNothingStaged(&install);
        }
        // The download itself, the list beside it and the marker at least.
        try expect(fits >= 3);
    }
}

test "no network is reported and stages nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .windows_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{ .offline = true };
    defer net.deinit();
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.unreachable_list, staged.outcome);
    try expectNothingStaged(&install);
}

test "a download for another machine under this install's key is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .windows_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    // The Linux tarball's bytes, listed (and signed) as the Windows zip.
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{});
    const list = try @import("update_engine_publish.zig").renderList(allocator, "1.2.0", "", &.{.{
        .kind = .windows_folder,
        .url = net.download_url,
        .size = net.download.len,
        .sha256 = &hexOf(net.download),
    }}, try testing_support.testKey(7), testing_support.far_future);
    allocator.free(net.list);
    net.list = list;
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.not_a_program, staged.outcome);
    try expectNothingStaged(&install);
}

test "a program for another system, signed as this install's download, is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_appimage, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_appimage, "1.2.0", .{});
    // A Windows program where the AppImage should be, listed (and signed) as
    // the AppImage: the size and the digest match, the format does not.
    var buffer: [128]u8 = undefined;
    const foreign = try allocator.dupe(u8, testing_support.programBytes(&buffer, .windows_folder, "1.2.0"));
    allocator.free(net.download);
    net.download = foreign;
    const list = try @import("update_engine_publish.zig").renderList(allocator, "1.2.0", "", &.{.{
        .kind = .linux_appimage,
        .url = net.download_url,
        .size = net.download.len,
        .sha256 = &hexOf(net.download),
    }}, try testing_support.testKey(7), testing_support.far_future);
    allocator.free(net.list);
    net.list = list;
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.not_a_program, staged.outcome);
    try expectNothingStaged(&install);
}

test "an app codesign or Gatekeeper refuses is deleted" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .macos_app, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .macos_app, "1.2.0", .{});
    var app_check: testing_support.FakeAppCheck = .{ .refuse = error.GatekeeperRefused };
    const staged = try stageWith(&net, &install, .{ .app_check = app_check.check() });
    try expectEqual(engine.Outcome.app_refused, staged.outcome);
    try expectEqual(@as(usize, 1), app_check.calls);
    try expectNothingStaged(&install);
}

test "a second zigame staging into the same folder is told it is busy" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{});
    var held = (try engine.takeLock(allocator, io, install.work, engine.stage_lock_name, .exclusive)).?;
    defer held.close(io);
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.busy, staged.outcome);
    try expect(!net.askedFor(net.download_url));
}

test "an http download in a signed list is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{ .url = "http://example.invalid/zigame.tar.gz" });
    const staged = try stageWith(&net, &install, .{});
    try expectEqual(engine.Outcome.insecure_url, staged.outcome);
    try expectNothingStaged(&install);
}

fn hexOf(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

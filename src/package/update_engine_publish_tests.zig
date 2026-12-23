//! Tests for the release side of zigame's own updates
//! (`update_engine_publish.zig`): the signed list and the key. Keys are made
//! in the test; nothing is published.
const std = @import("std");
const update = @import("update.zig");
const sign = @import("manifest_sign.zig");
const engine = @import("update_engine.zig");
const publish = @import("update_engine_publish.zig");
const testing_support = @import("update_engine_testing.zig");

const Kind = engine.Kind;
const Sandbox = testing_support.Sandbox;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const hex_a: [64]u8 = @splat('a');
const hex_b: [64]u8 = @splat('b');
const expectError = std.testing.expectError;

test "the list verifies with the key's public half, names zigame and every download" {
    const key = try testing_support.testKey(3);
    const public = sign.publicText(key);
    const bytes = try publish.renderList(allocator, "1.2.0", "Fixes.", &.{
        .{ .kind = .windows_folder, .url = "https://example.invalid/a.zip", .size = 10, .sha256 = &hex_a },
        .{ .kind = .macos_app, .url = "https://example.invalid/b.app.tar.gz", .size = 20, .sha256 = &hex_b },
    }, key, testing_support.far_future);
    defer allocator.free(bytes);
    var manifest = try update.parseManifest(allocator, bytes);
    defer manifest.deinit();
    try expectEqual(update.Signature.verified, update.checkSignature(&manifest, &public));
    try expectEqualStrings("1.2.0", manifest.version);
    try expectEqualStrings("zigame", manifest.parsed.value.object.get("product").?.string);
    try manifest.readTargets();
    const zip = manifest.target(Kind.windows_folder.targetKey()).?;
    try expectEqual(@as(u64, 10), zip.size);
    const app = manifest.target(Kind.macos_app.targetKey()).?;
    try expectEqualStrings("https://example.invalid/b.app.tar.gz", app.url);
    try expect(manifest.target(Kind.linux_folder.targetKey()) == null);
    // Another key does not verify it.
    const other = try testing_support.testPublic(4);
    try expectEqual(update.Signature.bad, update.checkSignature(&manifest, &other));
}

test "a list is refused for a version zigame would not keep, or with no download" {
    const key = try testing_support.testKey(3);
    try expectError(error.InvalidVersion, publish.renderList(allocator, "v1.2", "", &.{
        .{ .kind = .windows_folder, .url = "https://example.invalid/a.zip", .size = 1, .sha256 = &hex_a },
    }, key, testing_support.far_future));
    try expectError(error.NoAssets, publish.renderList(allocator, "1.2.0", "", &.{}, key, testing_support.far_future));
}

test "signing a release's folder lists the downloads it holds, with their sizes and digests" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const folder = try sandbox.join(&.{"out"});
    defer allocator.free(folder);
    const zip = try std.fs.path.join(allocator, &.{ folder, Kind.windows_folder.assetName() });
    defer allocator.free(zip);
    try testing_support.writeFile(zip, "zip bytes");
    const image = try std.fs.path.join(allocator, &.{ folder, Kind.linux_appimage.assetName() });
    defer allocator.free(image);
    try testing_support.writeFile(image, "appimage bytes");
    const key_path = try sandbox.join(&.{ "keys", "zigame-update.secret" });
    defer allocator.free(key_path);
    const public = try publish.newKey(allocator, io, key_path);

    var signed = try publish.signDownloads(.{
        .allocator = allocator,
        .io = io,
        .folder = folder,
        .version = "1.2.0",
        .key_path = key_path,
        .public_key = &public,
    });
    defer allocator.free(signed.path);
    try expect(signed.checked);
    try expectEqual(@as(usize, 2), signed.kinds.count());
    try expect(signed.kinds.contains(.windows_folder) and signed.kinds.contains(.linux_appimage));

    const bytes = testing_support.readFile(signed.path).?;
    defer allocator.free(bytes);
    var manifest = try update.parseManifest(allocator, bytes);
    defer manifest.deinit();
    try expectEqual(update.Signature.verified, update.checkSignature(&manifest, &public));
    try manifest.readTargets();
    const listed = manifest.target(Kind.windows_folder.targetKey()).?;
    try expectEqual(@as(u64, "zip bytes".len), listed.size);
    const digest = try update.hashFile(allocator, io, zip);
    try expectEqualStrings(&digest, listed.sha256);
    try expectEqualStrings("https://github.com/Lightning-Studio-Soft/zigame/releases/download/v1.2.0/zigame-windows-x86_64.zip", listed.url);
}

test "a new key never replaces an existing one, and its secret reads back to the same public half" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const key_path = try sandbox.join(&.{"zigame-update.secret"});
    defer allocator.free(key_path);
    const public = try publish.newKey(allocator, io, key_path);
    try expectError(error.PathAlreadyExists, publish.newKey(allocator, io, key_path));
    const secret = testing_support.readFile(key_path).?;
    defer allocator.free(secret);
    const pair = try sign.parseSecret(allocator, secret);
    try expectEqualStrings(&public, &sign.publicText(pair));
}

test "a list that no copy of this zigame would take is not written" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const folder = try sandbox.join(&.{"out"});
    defer allocator.free(folder);
    const zip = try std.fs.path.join(allocator, &.{ folder, Kind.windows_folder.assetName() });
    defer allocator.free(zip);
    try testing_support.writeFile(zip, "zip bytes");
    const list = try std.fs.path.join(allocator, &.{ folder, engine.manifest_name });
    defer allocator.free(list);
    const key_path = try sandbox.join(&.{ "keys", "zigame-update.secret" });
    defer allocator.free(key_path);
    // A key of its own: the public half built into this zigame is another's.
    _ = try publish.newKey(allocator, io, key_path);
    try expectError(error.NotTheReleaseKey, publish.signDownloads(.{
        .allocator = allocator,
        .io = io,
        .folder = folder,
        .version = "1.2.0",
        .key_path = key_path,
    }));
    try expect(!testing_support.exists(list));
    // A build without a public key has nothing to check it with, and says so.
    const unchecked = try publish.signDownloads(.{
        .allocator = allocator,
        .io = io,
        .folder = folder,
        .version = "1.2.0",
        .key_path = key_path,
        .public_key = "",
    });
    defer allocator.free(unchecked.path);
    try expect(!unchecked.checked and testing_support.exists(list));
}

/// Sign a release's folder, then read the list as a copy built with `public` does.
fn signedAndRead(options: publish.SignOptions, public: []const u8) !update.Signature {
    const signed = try publish.signDownloads(options);
    defer allocator.free(signed.path);
    const bytes = testing_support.readFile(signed.path).?;
    defer allocator.free(bytes);
    var manifest = try update.parseManifest(allocator, bytes);
    defer manifest.deinit();
    return update.checkSignature(&manifest, public);
}

test "the first release with a new key is signed with the old one, by the zigame before it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const folder = try sandbox.join(&.{"out"});
    defer allocator.free(folder);
    const zip = try std.fs.path.join(allocator, &.{ folder, Kind.windows_folder.assetName() });
    defer allocator.free(zip);
    try testing_support.writeFile(zip, "zip bytes");
    const old_path = try sandbox.join(&.{ "keys", "old.secret" });
    defer allocator.free(old_path);
    const new_path = try sandbox.join(&.{ "keys", "new.secret" });
    defer allocator.free(new_path);
    const old_public = try publish.newKey(allocator, io, old_path);
    const new_public = try publish.newKey(allocator, io, new_path);
    var options: publish.SignOptions = .{
        .allocator = allocator,
        .io = io,
        .folder = folder,
        .version = "1.2.0",
        .key_path = new_path,
        .public_key = &new_public,
    };
    // Installed copies know the old public half: what the new release's own
    // zigame signs with the new key, they refuse.
    try expectEqual(update.Signature.bad, try signedAndRead(options, &old_public));
    // The old key it refuses itself, and says who has to sign.
    options.key_path = old_path;
    try expectError(error.NotTheReleaseKey, publish.signDownloads(options));
    for ([_][]const u8{ "with the old key", "by the zigame of the release before" }) |words| {
        try expect(std.mem.indexOf(u8, publish.not_the_release_key, words) != null);
    }
    // The zigame of the release before does, and they take that list.
    options.public_key = &old_public;
    try expectEqual(update.Signature.verified, try signedAndRead(options, &old_public));
}

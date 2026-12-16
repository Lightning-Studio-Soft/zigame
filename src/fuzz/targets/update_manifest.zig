//! Fuzz target: `latest.json`, the signed update manifest
//! (`package/update.zig`) — fetched from the network by a shipped game and
//! parsed BEFORE its signature can be checked.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const update = @import("../../package/update.zig");
const manifest_sign = @import("../../package/manifest_sign.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// The key the update-manifest seeds are signed with (a fixed seed: the
/// corpus has to verify the same way on every machine).
pub const update_key_seed: [32]u8 = @splat(0x5e);

/// `latest.json`, the signed update manifest (`package/update.zig`): fetched
/// from the network by a shipped game, BEFORE the signature is checked.
pub const target = Target{
    .name = "update_manifest",
    .format = .json,
    .run = runUpdateManifest,
    .dictionary = &.{ "zigame_update", "version", "notes", "targets", "signature", "url", "sha256", "size", "windows-x86_64", "linux-x86_64", "macos-aarch64" },
};

fn runUpdateManifest(allocator: Allocator, input: []const u8) anyerror!void {
    const pair = try manifest_sign.fromSeed(update_key_seed);
    const public_text = manifest_sign.publicText(pair);
    var parsed = try update.parseManifest(allocator, input);
    defer parsed.deinit();
    // The order `update.check` keeps: the signature, THEN the targets.
    _ = update.checkSignature(&parsed, &public_text);
    try parsed.readTargets();
    _ = parsed.target(update.hostTargetKey());
    _ = update.isNewer(parsed.version, "1.0.0");
    _ = update.isNewer("1.0.0", parsed.version);
}

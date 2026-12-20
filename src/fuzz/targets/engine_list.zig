//! Fuzz target: `zigame-engines.json`, the signed list of releases
//! (`package/engine_store_list.zig`) — fetched from GitHub, and read again
//! from the store and from beside an engine kept in a project somebody else
//! made.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const list_mod = @import("../../package/engine_store_list.zig");
const runtimes = @import("../../package/runtimes.zig");
const engine_release = @import("../../package/engine_release.zig");
const update = @import("../../package/update.zig");
const manifest_sign = @import("../../package/manifest_sign.zig");

const Allocator = std.mem.Allocator;

/// The target's own key: fixed, so a case fails the same way everywhere.
const key_seed: [32]u8 = @splat(0x5f);

pub const target = fuzz.Target{
    .name = "engine_list",
    .format = .json,
    .run = runEngineList,
    .dictionary = &.{ list_mod.marker_member, "product", "zigame", "expires", "releases", "targets", "signature", "url", "size", "sha256", "windows-x86_64", "linux-x86_64", "macos-aarch64", "https://", "1.0.1" },
};

fn runEngineList(allocator: Allocator, input: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pair = try manifest_sign.fromSeed(key_seed);
    const public = manifest_sign.publicText(pair);
    // As it arrives: no input carries this key's signature.
    if (list_mod.open(arena, input, &public)) |_| return error.BelievedAnUnsignedList else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    // The same document signed, or nothing behind the signature is read.
    var value = try std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{ .allocate = .alloc_always });
    if (value != .object) return;
    _ = value.object.swapRemove("signature");
    const canonical = try update.canonicalize(arena, value);
    const signature = try manifest_sign.sign(pair, canonical);
    try value.object.put(arena, "signature", .{ .string = &signature });
    const list = list_mod.open(arena, try std.json.Stringify.valueAlloc(arena, value, .{}), &public) catch |err| switch (err) {
        error.BadSignature, error.Unsigned => return error.RefusedItsOwnKey,
        else => return err,
    };
    for (list.releases) |release| {
        if (!engine_release.validVersion(release.version)) return error.ListedABadVersion;
        for (std.enums.values(runtimes.Target)) |platform| {
            const entry = list.entry(release.version, platform) orelse continue;
            if (!update.isSecureUrl(entry.url)) return error.ListedAnOpenUrl;
            if (entry.sha256.len != 64) return error.ListedABadDigest;
        }
    }
}

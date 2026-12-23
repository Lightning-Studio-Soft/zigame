//! **Which game a peer is playing** (docs/NETWORKING.md → "Playing over the
//! network"): the u64 every packet's header carries, so a peer running
//! another game is refused before anything it sends is read.
//!
//! It is the GAME, never the copy. Everyone who plays an example made their
//! own copy of it (`zigame new mine --example afterimage`, a friend's
//! `zigame new fight-night --example afterimage`), and each copy's
//! `project.json` carries the name its maker gave it — so the manifest is
//! parsed, its `name` left out and the rest written back compactly (the
//! whitespace is nobody's game either), then the open scene's bytes follow.
//! Every other key counts: a rebound action or another scene is another game.
//! Until 2026-09-29 the manifest's bytes were hashed as they were, and a join
//! from another copy of the same example never connected.
const std = @import("std");
const harness = @import("../harness/harness.zig");
const json_depth = @import("../util/json_depth.zig");

/// The seed, so an identity is never mistaken for a replay's project hash.
const seed: u64 = 0x6A3E_1D00_0000_0001;
/// A manifest past this is hashed as it is, unread.
const max_manifest_bytes = 1 << 20;

/// The identity of the game at `root` with `scene` (project-relative; empty
/// for none) open. A manifest that is missing, too large or not a JSON object
/// is hashed as bytes, so two copies still agree when both are the same.
pub fn compute(allocator: std.mem.Allocator, io: std.Io, root: []const u8, scene: []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(seed);
    if (!hashManifest(allocator, io, &hasher, root)) harness.replay.hashFile(io, &hasher, root, "project.json");
    // Between the two, so no manifest's tail can pose as a scene's head.
    hasher.update(&.{0});
    if (scene.len != 0) harness.replay.hashFile(io, &hasher, root, scene);
    return hasher.final();
}

/// The manifest without its `name`, compact; false when it could not be read
/// as a JSON object nested no deeper than a manifest may be (the caller hashes
/// the bytes instead).
fn hashManifest(allocator: std.mem.Allocator, io: std.Io, hasher: *std.hash.Wyhash, root: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ root, "project.json" }) catch return false;
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_manifest_bytes)) catch return false;
    defer allocator.free(bytes);
    if (json_depth.exceeds(bytes, json_depth.max_depth)) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    _ = parsed.value.object.orderedRemove("name");
    var compact: std.Io.Writer.Allocating = .init(allocator);
    defer compact.deinit();
    std.json.Stringify.value(parsed.value, .{}, &compact.writer) catch return false;
    hasher.update(compact.written());
    return true;
}

test {
    _ = @import("game_id_tests.zig");
}

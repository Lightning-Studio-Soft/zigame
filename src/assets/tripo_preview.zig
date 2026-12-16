//! **A Tripo job's own model, drawn before it is imported** (D44 → 3: each
//! result is shown before the next step; docs/ASSETS.md → "Tripo"). Every
//! other reference the renderer reads is under `assets/` (`asset_path.normalize`
//! adds the prefix); a model Tripo made lives under `art/tripo/<job>/` until
//! `tripo_import` brings it in, credited. So that the person sees it the
//! engine's way first, `render_asset` may name `art/tripo/<job>/….glb|.gltf`
//! and the renderer's asset cache reads it where it is — that and nothing
//! else. The project checks still go through `normalize`, so a scene that
//! names such a file is reported missing (a packaged game has no `art/`).
//!
//! Core tier: no GPU, no I/O — read by `assets/cache.zig` and
//! `ops/asset_render_ops.zig` alike, so the two cannot disagree.
const std = @import("std");
const asset_path = @import("asset_path.zig");

/// Where a Tripo job's files live (`tripo/job.zig`'s `root_dir`, slash added).
pub const dir = "art/tripo/";

/// `path` (forward or back slashes) as the project-relative key the cache
/// reads it under, written into `buffer` — when it names a model inside a
/// job's folder: `art/tripo/<job>/…` with a `.glb` or `.gltf` file at the
/// end, a job folder of its own, and nothing that leaves the project
/// (`asset_path.escapesProject`). Null for everything else, which keeps
/// today's `assets/` rule.
pub fn key(buffer: []u8, path: []const u8) ?[]const u8 {
    if (path.len > buffer.len or path.len > asset_path.max_path_len) return null;
    const out = buffer[0..path.len];
    @memcpy(out, path);
    std.mem.replaceScalar(u8, out, '\\', '/');
    if (!std.mem.startsWith(u8, out, dir)) return null;
    if (asset_path.escapesProject(out)) return null;
    if (asset_path.kindOf(out) != .gltf) return null;
    // `<job>/<file>` at least, with no empty part: `art/tripo/x.glb` is not
    // in a job's folder, and `art/tripo//x.glb` names no job.
    const rest = out[dir.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or slash + 1 >= rest.len) return null;
    if (std.mem.indexOf(u8, rest, "//") != null) return null;
    return out;
}

/// True when `path` is such a model (`key` without the copy).
pub fn isModel(path: []const u8) bool {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    return key(&buffer, path) != null;
}

test "tripo_preview: a job's own GLB is read where it is, and nothing else leaves the assets/ rule" {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const kept = [_][]const u8{
        "art/tripo/hero/clean/hero.glb",
        "art/tripo/hero/hero.glb",
        "art/tripo/hero/hero.GLTF",
    };
    for (kept) |path| try std.testing.expectEqualStrings(path, key(&buffer, path).?);
    // Back slashes are read as forward ones, as `normalize` reads them.
    try std.testing.expectEqualStrings("art/tripo/hero/clean/hero.glb", key(&buffer, "art\\tripo\\hero\\clean\\hero.glb").?);

    const refused = [_][]const u8{
        // Out of the project, by `..`, from the root, by a drive, by a NUL.
        "art/tripo/../../x.glb",
        "art/tripo/hero/../../../x.glb",
        "/art/tripo/hero/x.glb",
        "/home/me/game/art/tripo/hero/x.glb",
        "C:\\game\\art\\tripo\\hero\\x.glb",
        "art/tripo/hero/x.glb\x00.png",
        // A sibling folder that only starts alike, and the rest of art/.
        "art/tripox/hero/x.glb",
        "art/tripo.glb",
        "art/hero.glb",
        "assets/art/tripo/hero/x.glb",
        // Not a model; not in a job's folder; no job named.
        "art/tripo/hero/front.png",
        "art/tripo/hero/job.json",
        "art/tripo/x.glb",
        "art/tripo//x.glb",
        "art/tripo/hero/",
        "",
    };
    for (refused) |path| {
        if (key(&buffer, path)) |wrong| {
            std.debug.print("\"{s}\" was kept as \"{s}\"\n", .{ path, wrong });
            return error.TestUnexpectedResult;
        }
    }
    // Too long for a key: refused, never cut short.
    var long: [asset_path.max_path_len + 1]u8 = undefined;
    @memset(&long, 'a');
    @memcpy(long[0..dir.len], dir);
    long[dir.len + 4] = '/';
    @memcpy(long[long.len - 4 ..], ".glb");
    try std.testing.expect(key(&buffer, &long) == null);
    // One byte shorter, it fits.
    @memcpy(long[long.len - 5 .. long.len - 1], ".glb");
    try std.testing.expect(key(&buffer, long[0 .. long.len - 1]) != null);
}

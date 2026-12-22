//! Where a checkpoint's picture lives, how big it is and how many are kept
//! (docs/HISTORY.md → "Pictures"). Pure: `ops/checkpoint_pictures.zig` makes
//! them, `editor/history_thumbs.zig` reads them.
const std = @import("std");

/// The folder, under the git-ignored `.zigame/`. One PNG per checkpoint, named
/// by its short sha.
pub const folder = ".zigame/thumbs";
pub const extension = ".png";
/// The characters of a sha a picture is named by (git's own short form).
pub const short_length: usize = 7;
/// Small on purpose: it is a reminder of what the project looked like, not a
/// screenshot, and `max_kept` of them have to stay cheap — but never smaller
/// than the biggest place it is shown at the biggest scale: 176 x 99 logical
/// is 352 x 198 physical at 200 %, and a picture the sampler blows up is soft
/// (`editor/thumbnail.zig`).
pub const width: u32 = 352;
pub const height: u32 = 198;
pub const aspect: f32 = @as(f32, width) / @as(f32, height);
/// Pictures kept on disk; past this the oldest go, except a named version's
/// (`checkpoint_pictures.prune`).
pub const max_kept: usize = 200;

/// Room for any `path`.
pub const path_capacity = folder.len + 1 + short_length + extension.len;

/// `.zigame/thumbs/<short>.png` into `buffer` (`path_capacity` bytes or more).
/// `sha` is a full or a short id; anything past `short_length` characters is
/// cut, so both name the same file.
pub fn path(buffer: []u8, sha: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, folder ++ "/{s}" ++ extension, .{sha[0..@min(short_length, sha.len)]}) catch folder;
}

/// How many of the oldest to remove when `count` are on disk.
pub fn extra(count: usize) usize {
    return count -| max_kept;
}

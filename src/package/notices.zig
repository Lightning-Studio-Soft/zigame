//! **The notices a game carries** (docs/PACKAGING.md → "Licences and notices").
//!
//! zigame has a licence of its own (`LICENSE`), and the executable a game ships is zigame's
//! binary, so every artefact `zigame build` writes — the folder, the single
//! file's folder, the `.app`, the browser build, and through the folder the
//! tarball, the `.deb` and the Inno Setup installer — carries two files beside
//! the game: the third-party notices (`THIRD_PARTY_NOTICES.md`) and zigame's
//! licence, renamed `zigame-LICENSE.txt` so it is never mistaken for the
//! game's own. Both are the repository's root files, embedded at build time
//! (the `third_party_notices` and `engine_license` imports, build.zig's
//! `CoreDeps`), so a packaged game's are always the ones of the binary inside it.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The third-party notices' file name, the same as in the repository.
pub const notices_name = "THIRD_PARTY_NOTICES.md";
/// zigame's licence, beside a game that may have a licence of its own.
pub const license_name = "zigame-LICENSE.txt";

/// `THIRD_PARTY_NOTICES.md` at the repository's root. Not in a browser build's
/// module, which packages nothing: the web folder has the file beside it.
pub const third_party: []const u8 = if (@import("builtin").cpu.arch.isWasm()) "" else @embedFile("third_party_notices");
/// `LICENSE` at the repository's root.
pub const license: []const u8 = @embedFile("engine_license");

pub const File = struct { name: []const u8, bytes: []const u8 };

/// Both files, in the order they are written.
pub const files = [_]File{
    .{ .name = notices_name, .bytes = third_party },
    .{ .name = license_name, .bytes = license },
};

/// What `writeInto` wrote.
pub const Written = struct { files: u32, bytes: u64 };

/// Write both files into `directory`, which exists, replacing any there.
pub fn writeInto(allocator: Allocator, io: std.Io, directory: []const u8) !Written {
    var written = Written{ .files = 0, .bytes = 0 };
    for (files) |file| {
        const path = try std.fs.path.join(allocator, &.{ directory, file.name });
        defer allocator.free(path);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = file.bytes });
        written.files += 1;
        written.bytes += file.bytes.len;
    }
    return written;
}

test "the embedded licence is zigame's own and the notices name what the engine links" {
    try std.testing.expect(std.mem.startsWith(u8, license, "zigame License 1.0\n\nCopyright (c) 2026 Lightning Studio LLC\n"));
    try std.testing.expect(std.mem.startsWith(u8, third_party, "# Third-party notices\n"));
    // One per library the executable or the browser build links: a new one
    // without its notice is a release that breaks somebody's licence.
    const pieces = [_][]const u8{
        "## Lua",      "## Jolt Physics", "## Box2D",    "## zmath",       "## miniaudio",          "## ufbx",
        "## SDL",      "## dvui",         "## FreeType", "## wgpu-native", "## Geist",              "## Lucide",
        "## zig-sdl3", "## zwgpu",        "## dvui-ds",  "## wasi-libc",   "## Apache License 2.0",
    };
    for (pieces) |piece| {
        if (std.mem.indexOf(u8, third_party, piece) == null) {
            std.debug.print("THIRD_PARTY_NOTICES.md has no \"{s}\"\n", .{piece});
            return error.TestExpectedEqual;
        }
    }
}

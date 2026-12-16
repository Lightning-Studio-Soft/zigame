//! **The display fonts zigame ships**, as the engine sees them (docs/ASSETS.md
//! → "Bundled fonts"): the table in `assets/fonts/bundled.zig` (embedded, the
//! `bundled_fonts` import) and where a project's copy of one goes.
//!
//! A theme, a style, a `Text` or a `Label` names a bundled face by its family
//! name ("Monoton"), exactly as it names a font the project imported. The
//! engine never draws a bundled face out of the executable: the door that
//! names one (`set_theme`, a hand edit of the theme, `zigame theme <dir> fonts
//! add`) copies the file, its `OFL.txt` and a credit into the project
//! (`ops/bundled_font_ops.zig`), and from then on it is the project's own font,
//! so the project stays plain files and a packaged or browser game carries
//! exactly the faces it uses.
//!
//! Core layer: names, bytes and paths; no writes.
const std = @import("std");
const table = @import("bundled_fonts");

pub const Font = table.Font;

/// Every face zigame ships.
pub const all: []const Font = &table.all;

/// Whether this build carries the bytes (the browser build does not).
pub const carried = table.carried;

/// The licence every bundled face is under, as `credits.json` spells it.
pub const license_id = "OFL-1.1";

/// Where a project keeps every copy: `assets/fonts/<folder>/`.
pub const project_dir = "assets/fonts/";

/// "Monoton, Press Start 2P, …": every name, for a message.
pub const name_list: []const u8 = blk: {
    var text: []const u8 = "";
    for (table.all, 0..) |font, index| text = text ++ (if (index == 0) "" else ", ") ++ font.name;
    break :blk text;
};

/// The face called exactly `name`, or null.
pub fn find(name: []const u8) ?*const Font {
    for (all) |*font| {
        if (std.mem.eql(u8, font.name, name)) return font;
    }
    return null;
}

/// The face whose name matches `name` once case, spaces, `-` and `_` are set
/// aside ("press start 2p", "PressStart2P"): what `check` suggests when a
/// name is a near miss. Exact names are what a project registers, so this is
/// never used to resolve one.
pub fn findLoose(name: []const u8) ?*const Font {
    for (all) |*font| {
        if (looseEql(font.name, name)) return font;
    }
    return null;
}

fn looseEql(left: []const u8, right: []const u8) bool {
    var a: usize = 0;
    var b: usize = 0;
    while (true) {
        while (a < left.len and isSeparator(left[a])) a += 1;
        while (b < right.len and isSeparator(right[b])) b += 1;
        if (a == left.len or b == right.len) return a == left.len and b == right.len;
        if (std.ascii.toLower(left[a]) != std.ascii.toLower(right[b])) return false;
        a += 1;
        b += 1;
    }
}

fn isSeparator(byte: u8) bool {
    return byte == ' ' or byte == '-' or byte == '_';
}

/// Longest project-relative path a copy takes.
pub const max_path_len: usize = 96;

/// `assets/fonts/<folder>/` — the folder a project's copy lives in, and the
/// path of its credit record.
pub fn folderPath(buffer: *[max_path_len]u8, font: *const Font) []const u8 {
    return std.fmt.bufPrint(buffer, project_dir ++ "{s}/", .{font.folder}) catch unreachable;
}

/// `assets/fonts/<folder>/<file>` — what `project.json`'s `fonts` names.
pub fn filePath(buffer: *[max_path_len]u8, font: *const Font) []const u8 {
    return std.fmt.bufPrint(buffer, project_dir ++ "{s}/{s}", .{ font.folder, font.file }) catch unreachable;
}

/// `assets/fonts/<folder>/OFL.txt` — the licence that travels with the file.
pub fn licensePath(buffer: *[max_path_len]u8, font: *const Font) []const u8 {
    return std.fmt.bufPrint(buffer, project_dir ++ "{s}/OFL.txt", .{font.folder}) catch unreachable;
}

test {
    _ = @import("bundled_fonts_tests.zig");
}

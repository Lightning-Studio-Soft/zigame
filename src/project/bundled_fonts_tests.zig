//! The bundled fonts' table (docs/ASSETS.md → "Bundled fonts"): each file is
//! the one its source published, carries its own licence, and is named in the
//! third-party notices; the names are ones a project can register.
const std = @import("std");
const bundled = @import("bundled_fonts.zig");
const project_mod = @import("project.zig");

const notices: []const u8 = @embedFile("third_party_notices");

test "every bundled font is the file its source published, byte for byte" {
    // Unmodified is the licence's condition for keeping a Reserved Font Name
    // (Monoton, Creepster, Orbitron, Press Start 2P, Lilita), and the one
    // thing a re-save or a subset would silently break.
    try std.testing.expect(bundled.carried);
    for (bundled.all) |font| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(font.ttf, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        std.testing.expectEqualStrings(font.sha256, &hex) catch |err| {
            std.debug.print("{s}: {s} is not the file the table pins\n", .{ font.name, font.file });
            return err;
        };
        // A TrueType file: version 1.0 or `true`.
        try std.testing.expect(std.mem.startsWith(u8, font.ttf, "\x00\x01\x00\x00") or std.mem.startsWith(u8, font.ttf, "true"));
    }
}

/// Every run of white space as one space, the ends trimmed.
fn collapse(buffer: []u8, text: []const u8) []const u8 {
    var length: usize = 0;
    var space = false;
    for (text) |byte| {
        if (byte == ' ' or byte == '\n' or byte == '\r' or byte == '\t') {
            space = length > 0;
            continue;
        }
        if (space) {
            buffer[length] = ' ';
            length += 1;
            space = false;
        }
        buffer[length] = byte;
        length += 1;
    }
    return buffer[0..length];
}

test "every bundled font carries its SIL OFL 1.1 text, which opens with the copyright the table states" {
    for (bundled.all) |font| {
        try std.testing.expect(std.mem.indexOf(u8, font.license, "SIL OPEN FONT LICENSE Version 1.1") != null);
        // The notice is the licence's first paragraph (one or two lines).
        const end = std.mem.indexOf(u8, font.license, "\n\n") orelse font.license.len;
        var buffer: [512]u8 = undefined;
        std.testing.expectEqualStrings(font.copyright, collapse(&buffer, font.license[0..end])) catch |err| {
            std.debug.print("{s}: OFL.txt opens otherwise\n", .{font.name});
            return err;
        };
        try std.testing.expect(std.mem.indexOf(u8, font.license, "\r") == null);
    }
}

test "THIRD_PARTY_NOTICES.md names every bundled font with its copyright line and source" {
    for (bundled.all) |font| {
        inline for (.{ "copyright", "source" }) |field| {
            const needle = @field(font, field);
            if (std.mem.indexOf(u8, notices, needle) == null) {
                std.debug.print("THIRD_PARTY_NOTICES.md has no {s} line for {s}: \"{s}\"\n", .{ field, font.name, needle });
                return error.TestExpectedEqual;
            }
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, notices, "## Bundled display fonts") != null);
}

test "bundled names are unique, never the engine's own, and fit a project font name" {
    try std.testing.expect(bundled.all.len >= 6 and bundled.all.len <= 10);
    for (bundled.all, 0..) |font, index| {
        try std.testing.expect(font.name.len > 0 and font.name.len <= project_mod.Project.max_font_name_len);
        try std.testing.expect(!project_mod.Project.isReservedFontName(font.name));
        try std.testing.expect(font.look.len > 0 and font.look.len <= 100);
        for (bundled.all[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, font.name, other.name));
            try std.testing.expect(!std.ascii.eqlIgnoreCase(font.folder, other.folder));
        }
    }
}

test "find answers the exact name only; findLoose finds a near miss for check to suggest" {
    try std.testing.expectEqualStrings("Press Start 2P", bundled.find("Press Start 2P").?.name);
    try std.testing.expect(bundled.find("press start 2p") == null);
    try std.testing.expectEqualStrings("Press Start 2P", bundled.findLoose("press start 2p").?.name);
    try std.testing.expectEqualStrings("Press Start 2P", bundled.findLoose("PressStart2P").?.name);
    try std.testing.expectEqualStrings("Black Ops One", bundled.findLoose("black_ops-one").?.name);
    try std.testing.expect(bundled.findLoose("Press Start") == null);
    try std.testing.expect(bundled.findLoose("") == null);
    try std.testing.expect(std.mem.startsWith(u8, bundled.name_list, "Monoton, Press Start 2P, "));
}

test "a copy's paths are under assets/fonts/<folder>/" {
    const font = bundled.find("Press Start 2P").?;
    var buffer: [bundled.max_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("assets/fonts/PressStart2P/", bundled.folderPath(&buffer, font));
    try std.testing.expectEqualStrings("assets/fonts/PressStart2P/PressStart2P-Regular.ttf", bundled.filePath(&buffer, font));
    try std.testing.expectEqualStrings("assets/fonts/PressStart2P/OFL.txt", bundled.licensePath(&buffer, font));
    for (bundled.all) |*each| _ = bundled.filePath(&buffer, each);
}

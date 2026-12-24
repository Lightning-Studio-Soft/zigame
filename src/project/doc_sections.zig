//! The engine's own docs, as this build has them, for the tests that hold a
//! citation of one: `docs/EDITOR.md`, "The chat". Used by tests only.
const std = @import("std");

/// The bytes of `docs/<name>` (`EDITOR.md`), or null.
pub fn find(name: []const u8) ?[]const u8 {
    const bundle = @import("docs_bundle");
    for (bundle.files) |file| {
        if (!std.mem.startsWith(u8, file.path, "docs/")) continue;
        if (std.mem.eql(u8, file.path["docs/".len..], name)) return file.bytes;
    }
    return null;
}

/// Whether a doc has a section with exactly this heading. A `# comment` in a
/// block of code is no heading.
pub fn hasHeading(bytes: []const u8, heading: []const u8) bool {
    var fenced = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) fenced = !fenced;
        if (fenced or line.len == 0 or line[0] != '#') continue;
        const level = std.mem.indexOfNone(u8, line, "#") orelse continue;
        if (line[level] != ' ') continue;
        if (std.mem.eql(u8, line[level + 1 ..], heading)) return true;
    }
    return false;
}

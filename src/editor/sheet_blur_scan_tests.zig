//! What the editor's source must keep to for the blur behind a sheet
//! (docs/EDITOR.md → "Sheets"): every sheet the pane draws has a scrim, and
//! every glass scene is opened by `glass_capture`. The pictures are
//! `sheet_blur_tests.zig`'s. The scans are apart from them because they read
//! every file of the folder: `tools/graph plan` puts a test that does near any
//! change to it, and those pictures take minutes on a software GPU.
const std = @import("std");
const preview_sheets = @import("preview_sheets.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Sheet = preview_sheets.Sheet;

test "sheet_blur: every sheet the pane draws is one the scrim is under" {
    const source = @embedFile("preview_pane.zig");
    var drawn: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "motion.present(\"") orelse continue;
        if (std.mem.indexOf(u8, line, ", .sheet)") == null) continue;
        const rest = line[at + "motion.present(\"".len ..];
        const name = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        // Over the lane grid, on a scrim of its own.
        if (std.mem.eql(u8, name, "merge")) continue;
        if (std.meta.stringToEnum(Sheet, name) == null) {
            std.debug.print("\"{s}\" is not in preview_sheets.Sheet, so it has no scrim\n", .{name});
            return error.SheetWithoutScrim;
        }
        drawn += 1;
    }
    try std.testing.expectEqual(std.enums.values(Sheet).len, drawn);
}

test "sheet_blur: every glass scene of the editor is opened by glass_capture" {
    var folder = try std.Io.Dir.cwd().openDir(io, "src/editor", .{ .iterate = true });
    defer folder.close(io);
    var entries = folder.iterate();
    var scenes: usize = 0;
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.name, "_tests.zig")) continue;
        const source = try folder.readFileAlloc(io, entry.name, allocator, .limited(4 << 20));
        defer allocator.free(source);
        scenes += std.mem.count(u8, source, "glass_capture.begin(");
        // `ds.glassScene(…)` is a plan; only the helper begins one.
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, source, from, "ds.glassScene(")) |at| {
            from = at + 1;
            const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |found| found + 1 else 0;
            const statement_end = std.mem.indexOfScalarPos(u8, source, at, ';') orelse source.len;
            const line = std.mem.trim(u8, source[line_start..statement_end], " ");
            if (std.mem.startsWith(u8, line, "//")) continue;
            if (std.mem.indexOf(u8, line, ".begin()") == null and !try begunLater(source, line)) continue;
            std.debug.print("{s}: open this glass scene with glass_capture.begin: {s}\n", .{ entry.name, line });
            return error.GlassOutsideTheHelper;
        }
    }
    try std.testing.expect(scenes >= 5);
}

/// Whether the plan `statement` keeps in a variable is begun by itself somewhere
/// in its file.
fn begunLater(source: []const u8, statement: []const u8) !bool {
    var words = std.mem.tokenizeScalar(u8, statement, ' ');
    const keyword = words.next() orelse return false;
    if (!std.mem.eql(u8, keyword, "var") and !std.mem.eql(u8, keyword, "const")) return false;
    const name = std.mem.trimEnd(u8, words.next() orelse return false, ":");
    const opening = try std.fmt.allocPrint(allocator, "{s}.begin()", .{name});
    defer allocator.free(opening);
    return std.mem.indexOf(u8, source, opening) != null;
}

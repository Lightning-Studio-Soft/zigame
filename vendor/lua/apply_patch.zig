//! Applies `zigame.patch` to Lua's sources at build time (PORTING.md beside
//! this file). build.zig runs it on the host:
//!
//!     lua-patch <patch> <lua root> <out dir> <file>...
//!
//! It reads each `<lua root>/src/<file>`, applies the patch's hunks for it and
//! writes the result to `<out dir>/<file>`. Strict, so a Lua or zlua bump can
//! never drop the patch quietly:
//!
//! - a hunk's old lines (context and removed) must appear in the file exactly
//!   once, starting at a line; line numbers are not trusted, the text is;
//! - the files the patch changes must be exactly the `<file>`s named, because
//!   those are the ones the build swaps out of Lua's source list (a file it did
//!   not name would be patched and never compiled).
//!
//! Anything else stops the build with a sentence naming the hunk.

const std = @import("std");

pub const Hunk = struct {
    /// The lines the file has now (context and removed), each ending in '\n'.
    old: []const u8,
    /// What they become (context and added).
    new: []const u8,
};

pub const FilePatch = struct {
    /// The changed file's name inside Lua's `src/` (`lvm.c`).
    name: []const u8,
    hunks: []const Hunk,
};

pub const Error = error{
    /// `---`/`+++` or `@@` lines that do not read as a unified diff.
    BadPatch,
    /// A file outside Lua's `src/` folder, or in a subfolder of it.
    BadPath,
    /// A hunk's old lines are not in the file.
    HunkNotFound,
    /// A hunk's old lines are in the file more than once.
    HunkAmbiguous,
    /// The patch changes other files than the ones the build swaps.
    WrongFiles,
} || std.mem.Allocator.Error;

/// The patch's files and hunks. Text before the first `---` line is a comment.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Error![]const FilePatch {
    var files: std.ArrayList(FilePatch) = .empty;
    var hunks: std.ArrayList(Hunk) = .empty;
    var name: ?[]const u8 = null;
    // The empty string after the last newline is not a line.
    const all = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var lines = std.mem.splitScalar(u8, all, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "--- ")) {
            if (name) |done| try files.append(arena, .{ .name = done, .hunks = try hunks.toOwnedSlice(arena) });
            const plus = lines.next() orelse return error.BadPatch;
            if (!std.mem.startsWith(u8, plus, "+++ ")) return error.BadPatch;
            name = try sourceName(plus[4..]);
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            if (name == null) return error.BadPatch;
            const counts = try hunkCounts(line);
            var old: std.ArrayList(u8) = .empty;
            var new: std.ArrayList(u8) = .empty;
            var old_left = counts.old;
            var new_left = counts.new;
            // Counted, not read until the next header: a removed line that
            // starts "-- " would otherwise look like a file header.
            while (old_left > 0 or new_left > 0) {
                const body = lines.next() orelse return error.BadPatch;
                if (std.mem.startsWith(u8, body, "\\")) continue; // "\ No newline at end of file"
                const kind: u8 = if (body.len == 0) ' ' else body[0];
                const rest = if (body.len == 0) "" else body[1..];
                if (kind == ' ' or kind == '-') {
                    if (old_left == 0) return error.BadPatch;
                    old_left -= 1;
                    try old.appendSlice(arena, rest);
                    try old.append(arena, '\n');
                }
                if (kind == ' ' or kind == '+') {
                    if (new_left == 0) return error.BadPatch;
                    new_left -= 1;
                    try new.appendSlice(arena, rest);
                    try new.append(arena, '\n');
                }
                if (kind != ' ' and kind != '-' and kind != '+') return error.BadPatch;
            }
            if (old.items.len == 0) return error.BadPatch; // nothing to find it by
            try hunks.append(arena, .{ .old = old.items, .new = new.items });
        }
    }
    if (name) |done| try files.append(arena, .{ .name = done, .hunks = try hunks.toOwnedSlice(arena) });
    if (files.items.len == 0) return error.BadPatch;
    return files.items;
}

/// `b/src/lvm.c` (or `b/src/lvm.c<TAB>date`) to `lvm.c`.
fn sourceName(path_field: []const u8) Error![]const u8 {
    const path = path_field[0 .. std.mem.indexOfScalar(u8, path_field, '\t') orelse path_field.len];
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return error.BadPath;
    const inside = path[slash + 1 ..];
    if (!std.mem.startsWith(u8, inside, "src/")) return error.BadPath;
    const name = inside["src/".len..];
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null) return error.BadPath;
    return name;
}

/// The old and new line counts of `@@ -12,7 +12,8 @@`.
fn hunkCounts(line: []const u8) Error!struct { old: usize, new: usize } {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    _ = fields.next(); // "@@"
    const old = fields.next() orelse return error.BadPatch;
    const new = fields.next() orelse return error.BadPatch;
    if (old[0] != '-' or new[0] != '+') return error.BadPatch;
    return .{ .old = try rangeCount(old[1..]), .new = try rangeCount(new[1..]) };
}

fn rangeCount(range: []const u8) Error!usize {
    const comma = std.mem.indexOfScalar(u8, range, ',') orelse return 1;
    return std.fmt.parseInt(usize, range[comma + 1 ..], 10) catch error.BadPatch;
}

/// `original` with every hunk applied in order. `failed` is set to the
/// 0-based index of the hunk that did not apply.
pub fn apply(arena: std.mem.Allocator, original: []const u8, hunks: []const Hunk, failed: *usize) Error![]const u8 {
    var text = original;
    for (hunks, 0..) |hunk, index| {
        failed.* = index;
        const at = try findOnce(text, hunk.old);
        text = try std.mem.concat(arena, u8, &.{ text[0..at], hunk.new, text[at + hunk.old.len ..] });
    }
    return text;
}

/// Where `needle` starts in `haystack`, at the start of a line, provided it
/// does so exactly once.
fn findOnce(haystack: []const u8, needle: []const u8) Error!usize {
    var found: ?usize = null;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, from, needle)) |at| : (from = at + 1) {
        if (at != 0 and haystack[at - 1] != '\n') continue;
        if (found != null) return error.HunkAmbiguous;
        found = at;
    }
    return found orelse error.HunkNotFound;
}

/// The patch changes exactly `names` (any order, each once).
pub fn checkFiles(files: []const FilePatch, names: []const []const u8) Error!void {
    if (files.len != names.len) return error.WrongFiles;
    for (names) |name| {
        var seen: usize = 0;
        for (files) |file| {
            if (std.mem.eql(u8, file.name, name)) seen += 1;
        }
        if (seen != 1) return error.WrongFiles;
    }
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var err_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    const err = &stderr.interface;
    defer err.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 5) {
        try err.writeAll("usage: lua-patch <patch> <lua root> <out dir> <file>...\n");
        return 2;
    }
    const patch_path = args[1];
    const lua_root = args[2];
    const out_dir = args[3];
    const names = args[4..];

    const cwd = std.Io.Dir.cwd();
    const patch_text = cwd.readFileAlloc(io, patch_path, arena, .limited(1024 * 1024)) catch |e| {
        try err.print("lua-patch: cannot read {s} ({s})\n", .{ patch_path, @errorName(e) });
        return 1;
    };
    const files = parse(arena, patch_text) catch |e| {
        try err.print("lua-patch: {s} is not a unified diff of files in Lua's src/ ({s})\n", .{ patch_path, @errorName(e) });
        return 1;
    };
    checkFiles(files, names) catch {
        try err.print("lua-patch: {s} must change exactly the files build.zig swaps (lua_patched_files); see vendor/lua/PORTING.md\n", .{patch_path});
        return 1;
    };
    try cwd.createDirPath(io, out_dir);
    for (files) |file| {
        const source_path = try std.fs.path.join(arena, &.{ lua_root, "src", file.name });
        const original = cwd.readFileAlloc(io, source_path, arena, .limited(4 * 1024 * 1024)) catch |e| {
            try err.print("lua-patch: cannot read {s} ({s})\n", .{ source_path, @errorName(e) });
            return 1;
        };
        var failed: usize = 0;
        const patched = apply(arena, original, file.hunks, &failed) catch |e| {
            const why = switch (e) {
                error.HunkAmbiguous => "its old lines are in the file more than once",
                else => "its old lines are not in the file",
            };
            try err.print(
                "lua-patch: hunk {d} of {d} for src/{s} does not apply ({s}): Lua changed under the patch; redo it as vendor/lua/PORTING.md says\n",
                .{ failed + 1, file.hunks.len, file.name, why },
            );
            return 1;
        };
        const out_path = try std.fs.path.join(arena, &.{ out_dir, file.name });
        try cwd.writeFile(io, .{ .sub_path = out_path, .data = patched });
    }
    return 0;
}

// ─── Tests (`zig build test`, `test:tools`) ──────────────────────────────────

const testing = std.testing;

const two_files =
    \\A comment before the first file is ignored.
    \\
    \\--- a/src/one.c
    \\+++ b/src/one.c
    \\@@ -1,3 +1,3 @@
    \\ int a;
    \\-int b;
    \\+long b;
    \\ int c;
    \\@@ -9,2 +9,3 @@
    \\ void f (void) {
    \\+  g();
    \\ }
    \\
++ "--- a/src/two.c\t2026-12-09 15:20:35.496 -0500\n" ++
    "+++ b/src/two.c\t2026-12-09 15:20:35.584 -0500\n" ++
    \\@@ -4,2 +4,2 @@
    \\---x;
    \\+--y;
    \\ end
    \\
;

test "a two-file patch applies hunk by hunk, by text, not by line number" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try parse(arena, two_files);
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("one.c", files[0].name);
    try testing.expectEqual(@as(usize, 2), files[0].hunks.len);
    // A removed line that itself starts "--" is a hunk line, not a header.
    try testing.expectEqualStrings("two.c", files[1].name);
    try testing.expectEqualStrings("--x;\nend\n", files[1].hunks[0].old);
    try checkFiles(files, &.{ "two.c", "one.c" });

    var failed: usize = 0;
    const one = try apply(arena, "// moved down\nint a;\nint b;\nint c;\n\nvoid f (void) {\n}\n", files[0].hunks, &failed);
    try testing.expectEqualStrings("// moved down\nint a;\nlong b;\nint c;\n\nvoid f (void) {\n  g();\n}\n", one);
    const two = try apply(arena, "--x;\nend\n", files[1].hunks, &failed);
    try testing.expectEqualStrings("--y;\nend\n", two);
}

test "a hunk whose lines changed, or are there twice, stops the build" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try parse(arena, two_files);
    var failed: usize = 0;
    // Lua moved on: the second hunk's context is gone.
    try testing.expectError(error.HunkNotFound, apply(arena, "int a;\nint b;\nint c;\nvoid f (int x) {\n}\n", files[0].hunks, &failed));
    try testing.expectEqual(@as(usize, 1), failed);
    try testing.expectError(error.HunkAmbiguous, apply(arena, "--x;\nend\n--x;\nend\n", files[1].hunks, &failed));
    // Text in the middle of a line is not a match.
    try testing.expectError(error.HunkNotFound, apply(arena, "a--x;\nend\n", files[1].hunks, &failed));
}

test "the patch must change exactly the files the build swaps" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const files = try parse(arena_state.allocator(), two_files);
    try testing.expectError(error.WrongFiles, checkFiles(files, &.{"one.c"}));
    try testing.expectError(error.WrongFiles, checkFiles(files, &.{ "one.c", "three.c" }));
    try testing.expectError(error.WrongFiles, checkFiles(files, &.{ "one.c", "two.c", "three.c" }));
}

test "paths outside Lua's src/ and broken headers are refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.BadPath, parse(arena, "--- a/lvm.c\n+++ b/lvm.c\n@@ -1 +1 @@\n-x\n+y\n"));
    try testing.expectError(error.BadPath, parse(arena, "--- a/src/x/lvm.c\n+++ b/src/x/lvm.c\n@@ -1 +1 @@\n-x\n+y\n"));
    try testing.expectError(error.BadPatch, parse(arena, "--- a/src/lvm.c\n@@ -1 +1 @@\n-x\n+y\n"));
    try testing.expectError(error.BadPatch, parse(arena, "--- a/src/lvm.c\n+++ b/src/lvm.c\n@@ -1,2 +1,2 @@\n-x\n+y\n"));
    try testing.expectError(error.BadPatch, parse(arena, "just words\n"));
}

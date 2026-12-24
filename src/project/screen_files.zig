//! **The screen files of a project** (docs/UI.md -> "Screens"): every
//! `ui/<name>.json`, by the name that shows it. A `Screens` row is for what a
//! name cannot say (another file, up on start); a file with no row is a screen
//! all the same.
const std = @import("std");
const project_mod = @import("project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const screen_mod = @import("../components/screen.zig");

/// The folder they are in, inside the project.
pub const folder = "ui";
const extension = ".json";
/// The most of one file that is read to look for a word.
const max_read_bytes: usize = 1 << 20;

/// Names, sorted, so two machines list a project alike.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    names: []const []const u8 = &.{},

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }
};

/// The name `file` (a base name in `ui/`) is shown by, or null when it is no
/// screen's: not JSON, or a name longer than a screen can have.
pub fn nameOf(file: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, file, extension)) return null;
    const name = file[0 .. file.len - extension.len];
    if (name.len == 0 or name.len > screen_mod.max_name_len) return null;
    return name;
}

/// Every screen file of `project`. No `ui/` folder is an empty list.
pub fn list(allocator: std.mem.Allocator, project: *const project_mod.Project) error{OutOfMemory}!List {
    var out: List = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    errdefer out.arena.deinit();
    const arena = out.arena.allocator();
    const io = blocking_io.io();
    const path = project.resolve(arena, folder) catch return out;
    var directory = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return out;
    defer directory.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var walker = directory.iterate();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = nameOf(entry.name) orelse continue;
        try names.append(arena, try arena.dupe(u8, name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    out.names = names.items;
    return out;
}

/// Whether any of them says `word`: what a host asks before it makes ready for something
/// that few games have on their screens.
pub fn doesAnySay(allocator: std.mem.Allocator, project: *const project_mod.Project, word: []const u8) bool {
    var files = list(allocator, project) catch return false;
    defer files.deinit();
    const arena = files.arena.allocator();
    for (files.names) |name| {
        const path = std.fmt.allocPrint(arena, folder ++ "/{s}" ++ extension, .{name}) catch return false;
        const text = project.readFile(arena, path, max_read_bytes) catch continue;
        if (std.mem.indexOf(u8, text, word) != null) return true;
    }
    return false;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

test "a screen file is shown by its base name, and nothing else in the folder is one" {
    try std.testing.expectEqualStrings("bag", nameOf("bag.json").?);
    try std.testing.expect(nameOf("notes.txt") == null);
    try std.testing.expect(nameOf(".json") == null);
    try std.testing.expect(nameOf("a_name_that_is_too_long_for_a_screen_to_have.json") == null);
}

test "a word is found in the screens of a project, and only there" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], "game" });
    defer std.testing.allocator.free(root);
    var project = try project_mod.Project.createWithOptions(std.testing.allocator, root, "empty", "Screens", .{ .git = false });
    defer project.deinit();
    try project.writeFile("scripts/doll.lua", "-- shows a \"ModelView\"\n");
    try std.testing.expect(!doesAnySay(std.testing.allocator, &project, "\"ModelView\""));
    try project.writeFile("ui/sheet.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Doll\",\"components\":{\"ModelView\":{\"model\":\"cube\"}}}]}");
    try std.testing.expect(doesAnySay(std.testing.allocator, &project, "\"ModelView\""));
}

//! **Every behaviour a `Script` can name** — the project's own `scripts/*.lua`
//! first, then each package's `packages/<name>/scripts/*.lua`. What the
//! drawer's Add-component list offers beside the components, so a package's
//! behaviours sit next to the project's.
//! Reads only; no hashing — whether a package still matches its pin is
//! `verify.zig`'s question, not this list's.
const std = @import("std");
const install = @import("install.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Most behaviours listed.
pub const max_behaviours: usize = 128;

/// One behaviour.
pub const Behaviour = struct {
    /// Project-relative, forward slashes: what a `Script.path` holds.
    path: []const u8,
    /// The package it comes from; "" for the project's own.
    package: []const u8,
    /// The file name without `.lua`: what a person calls it.
    name: []const u8,
};

/// The list, with every string in its arena.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []Behaviour,

    /// Free the list and every path in it.
    pub fn deinit(self: *List) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// List the behaviours of the project at `root` (absolute): `scripts/` sorted
/// by name, then each package folder (sorted) with its `scripts/` sorted.
pub fn list(allocator: Allocator, io: std.Io, root: []const u8) error{OutOfMemory}!List {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    var items: std.ArrayList(Behaviour) = .empty;
    try appendScripts(scratch, io, root, "scripts", "", &items);
    const packages_dir = try std.fs.path.join(scratch, &.{ root, install.folder });
    if (Dir.cwd().openDir(io, packages_dir, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            try names.append(scratch, try scratch.dupe(u8, entry.name));
        }
        sortNames(names.items);
        for (names.items) |name| {
            const folder = try std.fmt.allocPrint(scratch, "{s}/{s}/scripts", .{ install.folder, name });
            try appendScripts(scratch, io, root, folder, name, &items);
        }
    } else |_| {}
    return .{ .arena = arena, .items = try items.toOwnedSlice(scratch) };
}

fn appendScripts(scratch: Allocator, io: std.Io, root: []const u8, folder: []const u8, package: []const u8, items: *std.ArrayList(Behaviour)) error{OutOfMemory}!void {
    const absolute = try std.fs.path.join(scratch, &.{ root, folder });
    var dir = Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".lua")) continue;
        try names.append(scratch, try scratch.dupe(u8, entry.name));
    }
    sortNames(names.items);
    for (names.items) |file_name| {
        if (items.items.len == max_behaviours) return;
        try items.append(scratch, .{
            .path = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ folder, file_name }),
            .package = package,
            .name = file_name[0 .. file_name.len - ".lua".len],
        });
    }
}

fn sortNames(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
}

test {
    _ = @import("behaviours_tests.zig");
}

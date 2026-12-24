//! A folder a test needs, made once per test binary and laid down again for
//! every later test that asks for the same one: most often a git repository.
//!
//! Starting `git` costs about 30 ms on Windows before it does anything, and a
//! test repository's `init`, `config` and first commit are three to five of
//! them. The first test that asks makes its folder the slow way, and the
//! template keeps every file of it in memory; every later test gets the same
//! bytes written into its own scratch folder: the same commits, index, config
//! and work tree, with no `git` started. Nothing is kept on disk between tests
//! and nothing outside the test's own folder is written. The memory lives as
//! long as the test binary and is never freed, so `std.testing.allocator`'s
//! leak check never sees it.
//!
//! The index laid down still holds the first folder's file times, so git takes
//! every tracked file as possibly changed and compares its bytes (porcelain
//! commands such as `status` and `diff` refresh the index first): the same
//! answer a project gets after a copy or another tool's checkout. Git's sample
//! hooks (`.git/hooks/*.sample`, which never run) are left out; their folder
//! stays. Tests run one at a time: a template is not for a test's own threads.
const std = @import("std");
const folder_walk = @import("folder_walk.zig");

/// A folder's entries in memory: empty until the first `layOrMake`.
pub const Template = struct {
    entries: ?[]const Entry = null,

    /// One folder or regular file, in the order a walk met them (a folder
    /// before what it holds).
    pub const Entry = struct {
        /// Relative to the template's root, with the platform's separator.
        path: []const u8,
        /// Null for a folder.
        bytes: ?[]const u8,
    };

    /// Give `root` the template's folder. The first call runs `make(context)`,
    /// which builds it at `root` the slow way, then keeps what it made; every
    /// later call writes those entries under `root` (created if missing). A
    /// `make` that fails (a machine without git skips) keeps nothing, and the
    /// next call tries again.
    pub fn layOrMake(
        self: *Template,
        io: std.Io,
        root: []const u8,
        context: anytype,
        comptime make: fn (@TypeOf(context)) anyerror!void,
    ) anyerror!void {
        if (self.entries) |entries| return lay(io, root, entries);
        try make(context);
        self.entries = try capture(io, root);
    }

    /// Whether the next `layOrMake` lays down a kept folder (no `make`).
    pub fn made(self: *const Template) bool {
        return self.entries != null;
    }
};

/// Every template `keyed` has handed out, for the rest of the test binary.
var kept: std.StringHashMapUnmanaged(*Template) = .empty;

/// The template kept under `key` (empty the first time a key is asked for),
/// shared by every test file that asks for the same key: a key names what its
/// `make` builds (`"project:empty/proj"`), so two makers never share one.
pub fn keyed(key: []const u8) error{OutOfMemory}!*Template {
    const allocator = std.heap.page_allocator;
    const slot = try kept.getOrPut(allocator, key);
    if (!slot.found_existing) {
        errdefer _ = kept.remove(key);
        slot.key_ptr.* = try allocator.dupe(u8, key);
        slot.value_ptr.* = try allocator.create(Template);
        slot.value_ptr.*.* = .{};
    }
    return slot.value_ptr.*;
}

/// Every folder and regular file under `root`, read into memory that is never
/// freed. A link (or anything else that is not a plain file) is refused: a
/// copy of it would not be the same folder. A git that is still running when
/// `make` returns (the `git maintenance run --auto` a commit starts in the
/// background) can hold a lock file for a moment: no `.lock` file is kept,
/// since a copy of one stops the next git, and a file gone before it is read
/// is left out.
fn capture(io: std.Io, root: []const u8) ![]const Template.Entry {
    // Owned by the template for the rest of the test binary: never freed.
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(std.heap.page_allocator);
    defer folder_walk.end(&walker, io);
    var entries: std.ArrayList(Template.Entry) = .empty;
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try entries.append(arena, .{ .path = try arena.dupe(u8, entry.path), .bytes = null }),
            .file => {
                if (isSampleHook(entry.path) or std.mem.endsWith(u8, entry.basename, ".lock")) continue;
                const bytes = entry.dir.readFileAlloc(io, entry.basename, arena, .unlimited) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => |other| return other,
                };
                try entries.append(arena, .{ .path = try arena.dupe(u8, entry.path), .bytes = bytes });
            },
            else => return error.NotAPlainFile,
        }
    }
    return entries.items;
}

/// Write `entries` under `root`, made if missing.
fn lay(io: std.Io, root: []const u8, entries: []const Template.Entry) !void {
    try std.Io.Dir.cwd().createDirPath(io, root);
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    for (entries) |entry| {
        if (entry.bytes) |bytes| {
            try dir.writeFile(io, .{ .sub_path = entry.path, .data = bytes });
        } else {
            try dir.createDirPath(io, entry.path);
        }
    }
}

/// `.git/hooks/<name>.sample`: git ships them in every new repository and
/// never runs them.
fn isSampleHook(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".sample")) return false;
    const parent = std.fs.path.dirname(path) orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(parent), "hooks");
}

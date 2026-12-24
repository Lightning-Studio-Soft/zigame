//! **The names a project's scripts, scenes and prefabs have in quotes**: a variable or an
//! event that only those speak of is no mistake of the screen that names it. Read once for
//! a whole check, and only when somebody asks.
const std = @import("std");
const project_mod = @import("project.zig");
const scene_files = @import("scene_files.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;

/// The largest file looked through.
const max_file_bytes: usize = 8 << 20;
/// Longer than any name a screen has room for.
const max_name_len: usize = 127;

pub const SpokenNames = struct {
    allocator: Allocator,
    project: *const Project,
    /// The names themselves.
    kept: std.heap.ArenaAllocator,
    names: std.StringHashMapUnmanaged(void) = .empty,
    is_read: bool = false,

    pub fn init(allocator: Allocator, project: *const Project) SpokenNames {
        return .{ .allocator = allocator, .project = project, .kept = .init(allocator) };
    }

    pub fn deinit(self: *SpokenNames) void {
        self.names.deinit(self.allocator);
        self.kept.deinit();
        self.* = undefined;
    }

    /// Whether `name` stands somewhere as `"name"` or `'name'`.
    pub fn has(self: *SpokenNames, name: []const u8) error{OutOfMemory}!bool {
        if (!self.is_read) try self.read();
        return self.names.contains(name);
    }

    fn read(self: *SpokenNames) error{OutOfMemory}!void {
        for ([_][2][]const u8{ .{ "scripts", ".lua" }, .{ "scenes", ".json" }, .{ "prefabs", ".json" } }) |place| {
            const files = try scene_files.listFiles(self.allocator, self.project, place[0], place[1]);
            defer scene_files.freeList(self.allocator, files);
            for (files) |file| {
                const bytes = self.project.readFile(self.allocator, file, max_file_bytes) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    continue;
                };
                defer self.allocator.free(bytes);
                for ("\"'") |quote| try self.note(bytes, quote);
            }
        }
        self.is_read = true;
    }

    /// Whatever stands between one quote and the next: no name has a quote in it, so what is
    /// not between two that follow each other is in no quotes.
    fn note(self: *SpokenNames, bytes: []const u8, quote: u8) error{OutOfMemory}!void {
        var from = (std.mem.indexOfScalar(u8, bytes, quote) orelse return) + 1;
        while (std.mem.indexOfScalarPos(u8, bytes, from, quote)) |at| : (from = at + 1) {
            const name = bytes[from..at];
            if (name.len == 0 or name.len > max_name_len) continue;
            if (self.names.contains(name)) continue;
            try self.names.put(self.allocator, try self.kept.allocator().dupe(u8, name), {});
        }
    }
};

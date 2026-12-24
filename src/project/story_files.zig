//! **The story files of a project, each read once** (docs/STORY.md → "Checking"):
//! what `zigame check` and the lists of time lines, conversations and quests are
//! made from. A file that will not read is kept with the reason, so whoever asks
//! first can say it and nobody says it twice.
//!
//! It reads the disk and nothing else: a running game's own copies are in the
//! session's caches (`story/story_cache.zig`).
const std = @import("std");
const project_mod = @import("project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const timeline_file = @import("../story/timeline_file.zig");
const timeline_plan = @import("../story/timeline_plan.zig");
const talk_file = @import("../story/talk_file.zig");
const quest_file = @import("../story/quest_file.zig");
const quest_control = @import("../story/quest_control.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;
const Diag = timeline_file.Diag;

/// The kinds of story file.
pub const Kind = enum {
    timeline,
    talk,
    quest,

    /// The folder they are in.
    pub fn folder(self: Kind) []const u8 {
        return switch (self) {
            .timeline => timeline_file.folder,
            .talk => talk_file.folder,
            .quest => quest_file.folder,
        };
    }

    /// What their file names end with.
    pub fn extension(self: Kind) []const u8 {
        return switch (self) {
            .timeline => timeline_file.extension,
            .talk => talk_file.extension,
            .quest => quest_file.extension,
        };
    }
};

/// What became of reading a file.
pub fn Held(comptime File: type) type {
    return struct {
        file: ?*const File = null,
        /// There is no such file.
        missing: bool = false,
        /// Why it will not read; empty when it did, or is not there.
        why: []const u8 = "",
    };
}

fn Known(comptime File: type) type {
    return std.StringHashMapUnmanaged(Held(File));
}

pub const Files = struct {
    arena_state: std.heap.ArenaAllocator,
    project: *const Project,
    timelines: Known(timeline_file.File) = .empty,
    plans: Known(timeline_plan.Plan) = .empty,
    talks: Known(talk_file.Script) = .empty,
    quests: Known(quest_file.Plan) = .empty,
    lists: std.EnumArray(Kind, ?[]const []const u8) = .initFill(null),

    pub fn init(allocator: Allocator, project: *const Project) Files {
        return .{ .arena_state = .init(allocator), .project = project };
    }

    pub fn deinit(self: *Files) void {
        self.arena_state.deinit();
    }

    /// The time line at `path` as it is written.
    pub fn timeline(self: *Files, path: []const u8) error{OutOfMemory}!Held(timeline_file.File) {
        return self.read(timeline_file, timeline_file.File, &self.timelines, path);
    }

    /// The time line at `path` with the ones inside it in their place.
    pub fn plan(self: *Files, path: []const u8) error{OutOfMemory}!Held(timeline_plan.Plan) {
        if (self.plans.get(path)) |held| return held;
        const arena = self.arena_state.allocator();
        const read_file = try self.timeline(path);
        const file = read_file.file orelse return .{ .missing = read_file.missing, .why = read_file.why };
        var diag: Diag = .{};
        const loader: timeline_plan.Loader = .{ .ctx = self, .load = loadInner };
        const held: Held(timeline_plan.Plan) = if (timeline_plan.build(arena, loader, path, file, &diag)) |built|
            .{ .file = built }
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .why = try arena.dupe(u8, diag.message()) },
        };
        try self.plans.put(arena, try arena.dupe(u8, path), held);
        return held;
    }

    fn loadInner(ctx: *anyopaque, path: []const u8, diag: *Diag) timeline_plan.Error!*const timeline_file.File {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const held = try self.timeline(path);
        if (held.file) |file| return file;
        if (held.missing) diag.set("there is no such file", .{}) else diag.set("{s}", .{held.why});
        return error.InvalidField;
    }

    /// The conversation at `path`.
    pub fn talk(self: *Files, path: []const u8) error{OutOfMemory}!Held(talk_file.Script) {
        return self.read(talk_file, talk_file.Script, &self.talks, path);
    }

    /// The quest called `name`; one too long for a row is not there.
    pub fn quest(self: *Files, name: []const u8) error{OutOfMemory}!Held(quest_file.Plan) {
        var buffer: [quest_control.path_capacity]u8 = undefined;
        const path = quest_control.pathOf(&buffer, name) orelse return .{ .missing = true };
        return self.questAt(path);
    }

    /// The quest at `path`.
    pub fn questAt(self: *Files, path: []const u8) error{OutOfMemory}!Held(quest_file.Plan) {
        return self.read(quest_file, quest_file.Plan, &self.quests, path);
    }

    /// Every file of a kind in its folder, by path, in the order of their names.
    pub fn list(self: *Files, kind: Kind) error{OutOfMemory}![]const []const u8 {
        if (self.lists.get(kind)) |known| return known;
        const arena = self.arena_state.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        try self.walk(kind, &paths);
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn before(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.before);
        const found = try paths.toOwnedSlice(arena);
        self.lists.set(kind, found);
        return found;
    }

    fn walk(self: *Files, kind: Kind, paths: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const arena = self.arena_state.allocator();
        const io = blocking_io.io();
        const absolute = self.project.resolve(arena, kind.folder()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A constant relative name never leaves the project.
            error.PathEscapesProject => unreachable,
        };
        var dir = std.Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, kind.extension())) continue;
            try paths.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ kind.folder(), entry.name }));
        }
    }

    fn read(self: *Files, comptime format: type, comptime File: type, known: *Known(File), path: []const u8) error{OutOfMemory}!Held(File) {
        if (known.get(path)) |held| return held;
        const arena = self.arena_state.allocator();
        const held = try self.readNew(format, File, path);
        try known.put(arena, try arena.dupe(u8, path), held);
        return held;
    }

    fn readNew(self: *Files, comptime format: type, comptime File: type, path: []const u8) error{OutOfMemory}!Held(File) {
        const arena = self.arena_state.allocator();
        if (!self.project.exists(path)) return .{ .missing = true };
        const text = self.project.readFile(arena, path, format.max_bytes + 1) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .why = try std.fmt.allocPrint(arena, "it can't be read ({s}); at most {d} bytes are", .{ @errorName(err), format.max_bytes }) },
        };
        var diag: Diag = .{};
        const file = try arena.create(File);
        file.* = format.parse(arena, text, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .why = try arena.dupe(u8, diag.message()) },
        };
        return .{ .file = file };
    }
};

test {
    _ = @import("story_files_tests.zig");
}

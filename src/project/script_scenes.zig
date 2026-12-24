//! **The scenes a project's scripts load** (docs/SCRIPTING.md → `zigame.scene.load`).
//! What a scene loads by itself stands in its file; what a script loads stands in no
//! scene. So whoever says that a scene is alone asks here first. Read once for a whole
//! check, and only when somebody asks.
const std = @import("std");
const project_mod = @import("project.zig");
const usage = @import("../assets/usage.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;

/// The largest script looked through.
const max_file_bytes: usize = 8 << 20;

pub const ScriptScenes = struct {
    project: *const Project,
    /// The scenes named by their path.
    names: std.BufSet,
    /// A script loads one beside the others, or one whose name it puts together: any two
    /// of them may be there at once.
    is_any: bool = false,
    is_read: bool = false,

    pub fn init(allocator: Allocator, project: *const Project) ScriptScenes {
        return .{ .project = project, .names = .init(allocator) };
    }

    pub fn deinit(self: *ScriptScenes) void {
        self.names.deinit();
        self.* = undefined;
    }

    /// Whether a script may bring the scene at `rel` in, or another one beside it.
    pub fn mayJoin(self: *ScriptScenes, rel: []const u8) error{OutOfMemory}!bool {
        if (!self.is_read) try self.read();
        return self.is_any or self.names.contains(rel);
    }

    fn read(self: *ScriptScenes) error{OutOfMemory}!void {
        self.is_read = true;
        var arena_state = std.heap.ArenaAllocator.init(self.names.allocator());
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var paths: std.ArrayList([]u8) = .empty;
        try usage.listFiles(arena, self.project, ".", ".lua", &paths);
        for (paths.items) |path| {
            // A play test opens scenes too, and is no part of the game.
            if (std.mem.startsWith(u8, path, "./tests/")) continue;
            const source = self.project.readFile(arena, path, max_file_bytes) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            try self.note(source);
        }
    }

    fn note(self: *ScriptScenes, source: []const u8) error{OutOfMemory}!void {
        const folder = "scenes/";
        const ending = ".json";
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, source, from, folder)) |at| {
            from = at + folder.len;
            const length = std.mem.indexOfAny(u8, source[at..], "\"'\n") orelse continue;
            const name = source[at..][0..length];
            if (std.mem.endsWith(u8, name, ending) and !isComment(source, at)) try self.names.insert(name);
        }
        const call = "scene.load";
        from = 0;
        while (std.mem.indexOfPos(u8, source, from, call)) |at| {
            from = at + call.len;
            const rest = source[from..];
            // `zigame.scene.loaded` is another one.
            if (rest.len > 0 and (std.ascii.isAlphanumeric(rest[0]) or rest[0] == '_')) continue;
            if (!isComment(source, at) and !takesPlace(rest)) self.is_any = true;
        }
    }
};

/// Whether the line has a comment that begins before `at`.
fn isComment(source: []const u8, at: usize) bool {
    const line = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |end| end + 1 else 0;
    return std.mem.indexOf(u8, source[line..at], "--") != null;
}

/// Whether a call of `zigame.scene.load`, from behind its name on, names the scene whole
/// and has it take the place of all that is there.
fn takesPlace(call: []const u8) bool {
    var rest = std.mem.trimStart(u8, call, " \t\r\n");
    const is_open = rest.len > 0 and rest[0] == '(';
    if (is_open) rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    rest = pastWord(rest, null) orelse return false;
    if (!is_open) return true;
    if (rest.len > 0 and rest[0] == ')') return true;
    if (rest.len == 0 or rest[0] != ',') return false;
    return pastWord(std.mem.trimStart(u8, rest[1..], " \t\r\n"), "replace") != null;
}

/// What stands behind a word in quotes, `wanted` or any; null when there is no such word.
fn pastWord(text: []const u8, wanted: ?[]const u8) ?[]const u8 {
    if (text.len == 0 or (text[0] != '"' and text[0] != '\'')) return null;
    const end = std.mem.indexOfScalarPos(u8, text, 1, text[0]) orelse return null;
    if (wanted) |word| if (!std.mem.eql(u8, text[1..end], word)) return null;
    return std.mem.trimStart(u8, text[end + 1 ..], " \t\r\n");
}

//! **Paths in the chat that open**:
//! which project file a tool card or a reply names.
//!
//! A tool's input names a file the way the CLI saw it — absolute, with the
//! platform's separators (`D:\Games\fox\DESIGN.md`), or relative. A reply
//! names it the way a person would (`DESIGN.md`, `scripts/fox.lua`), or links
//! its address, as Antigravity CLI does with every file it names
//! (`file:///home/me/fox/DESIGN.md#L3-L9`). All of them
//! become ONE form here, project-relative with `/` separators, or nothing:
//! a path outside the project is never a link, and the sheet that opens one
//! goes through `Project.resolve` again (the rule lives there, not here).
const std = @import("std");
const builtin = @import("builtin");
const ds = @import("dvui_ds");
const Project = @import("../project/project.zig").Project;
const blocking_io = @import("../util/blocking_io.zig");

/// Longest project-relative path a link carries.
pub const max_path_bytes: usize = 512;
/// How a file's address begins, and the longest one that is read.
const address_start = "file://";
const max_address_bytes: usize = 4096;

/// `path` as a path under `root` with `/` separators, written into `buffer`;
/// null when it names nothing inside the project — outside the root, a `..`
/// anywhere, a drive or stream colon in a part, or the root itself.
/// Absolute paths compare with either separator, and without case on
/// Windows (a CLI may spell the drive or a folder differently). A file's
/// address counts as the path it leads to.
///
/// `projectRelative(&buffer, "D:\\fox", "D:\\fox\\scripts\\a.lua")` → `scripts/a.lua`.
pub fn projectRelative(buffer: []u8, root: []const u8, path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    if (trimmed.len == 0) return null;
    var decoded: [max_address_bytes]u8 = undefined;
    const is_address = std.ascii.startsWithIgnoreCase(trimmed, address_start);
    const named = if (is_address) addressPath(&decoded, trimmed) orelse return null else trimmed;
    const inside = if (isAbsolute(named)) underRoot(root, named) orelse return null else named;
    var length: usize = 0;
    var parts = std.mem.tokenizeAny(u8, inside, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return null;
        if (std.mem.findScalar(u8, part, ':') != null) return null;
        const separator: usize = if (length > 0) 1 else 0;
        if (length + separator + part.len > buffer.len) return null;
        if (separator == 1) buffer[length] = '/';
        length += separator;
        @memcpy(buffer[length..][0..part.len], part);
        length += part.len;
    }
    if (length == 0) return null;
    return buffer[0..length];
}

/// The path a file's address leads to, decoded into `buffer`, without the
/// lines it points at; null for a file on another computer.
fn addressPath(buffer: []u8, address: []const u8) ?[]const u8 {
    var rest = address[address_start.len..];
    if (std.ascii.startsWithIgnoreCase(rest, "localhost/")) rest = rest["localhost".len..];
    rest = rest[0 .. std.mem.findScalar(u8, rest, '#') orelse rest.len];
    if (!std.mem.startsWith(u8, rest, "/") or rest.len > buffer.len) return null;
    const path = std.Uri.percentDecodeBackwards(buffer, rest);
    // `/D:/Games/fox` is on a drive.
    return if (path.len > 2 and path[2] == ':') path[1..] else path;
}

/// Absolute on any platform a CLI could have written it on.
fn isAbsolute(path: []const u8) bool {
    if (path[0] == '/' or path[0] == '\\') return true;
    return path.len >= 2 and path[1] == ':';
}

/// What follows `root` and one separator in `path`, or null.
fn underRoot(root_path: []const u8, path: []const u8) ?[]const u8 {
    const root = std.mem.trimEnd(u8, root_path, "/\\");
    if (root.len == 0 or path.len <= root.len + 1) return null;
    for (root, path[0..root.len]) |want, have| {
        if (!sameChar(want, have)) return null;
    }
    if (path[root.len] != '/' and path[root.len] != '\\') return null;
    return path[root.len + 1 ..];
}

fn sameChar(want: u8, have: u8) bool {
    if (isSeparator(want) and isSeparator(have)) return true;
    if (builtin.os.tag == .windows) return std.ascii.toLower(want) == std.ascii.toLower(have);
    return want == have;
}

fn isSeparator(char: u8) bool {
    return char == '/' or char == '\\';
}

/// `rel` names a regular file of the project (through `Project.resolve`).
pub fn isProjectFile(project: *const Project, rel: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const path = project.resolve(fixed.allocator(), rel) catch return false;
    const stat = std.Io.Dir.cwd().statFile(blocking_io.io(), path, .{}) catch return false;
    return stat.kind == .file;
}

/// Answers remembered between frames, so a reply's words do not cost a file
/// system call each on every frame it is drawn.
pub const Cache = struct {
    /// What the answers were for: the caller's revision (the conversation's
    /// length), forgotten when it moves — a file the agent just wrote is
    /// asked about again.
    revision: u64 = std.math.maxInt(u64),
    count: usize = 0,
    next: usize = 0,
    keys: [capacity]u64 = undefined,
    answers: [capacity]bool = undefined,

    /// How many words one revision remembers before evicting oldest in a ring.
    pub const capacity = 512;

    /// Forget everything when `revision` differs from the last one seen.
    pub fn follow(self: *Cache, revision: u64) void {
        if (self.revision == revision) return;
        self.revision = revision;
        self.count = 0;
        self.next = 0;
    }

    fn lookup(self: *const Cache, key: u64) ?bool {
        for (self.keys[0..self.count], self.answers[0..self.count]) |have, answer| {
            if (have == key) return answer;
        }
        return null;
    }

    fn store(self: *Cache, key: u64, answer: bool) void {
        const slot = self.next;
        self.keys[slot] = key;
        self.answers[slot] = answer;
        self.next = (slot + 1) % capacity;
        if (self.count < capacity) self.count += 1;
    }
};

/// The path filter a Markdown body is drawn with (`ds.chat.PathFilter`): a
/// word is a link when it names one of the project's files — from the root,
/// or from `folder` (a document's own folder) first.
pub const Links = struct {
    project: *const Project,
    cache: *Cache,
    /// The folder relative links of a document start from ("" for a reply).
    folder: []const u8 = "",

    /// The filter, borrowing `self` for the draw it is passed to.
    pub fn filter(self: *const Links) ds.chat.PathFilter {
        return .{ .context = self, .accepts = accepts };
    }

    /// The project-relative file `word` opens, written into `buffer`: from
    /// `folder` when that file exists there, else from the root; null when
    /// neither is a file of the project.
    pub fn target(self: *const Links, buffer: []u8, word: []const u8) ?[]const u8 {
        if (self.folder.len > 0) {
            var joined: [max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&joined, "{s}/{s}", .{ self.folder, word })) |nearby| {
                if (projectRelative(buffer, self.project.root, nearby)) |rel| {
                    if (isProjectFile(self.project, rel)) return rel;
                }
            } else |_| {}
        }
        const rel = projectRelative(buffer, self.project.root, word) orelse return null;
        return if (isProjectFile(self.project, rel)) rel else null;
    }

    fn accepts(context: *const anyopaque, word: []const u8) bool {
        const self: *const Links = @ptrCast(@alignCast(context));
        const key = std.hash.Wyhash.hash(0, word);
        if (self.cache.lookup(key)) |answer| return answer;
        var buffer: [max_path_bytes]u8 = undefined;
        const answer = self.target(&buffer, word) != null;
        self.cache.store(key, answer);
        return answer;
    }
};

/// The folder of a project-relative path ("" at the root).
pub fn folderOf(rel: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, rel, '/') orelse return "";
    return rel[0..slash];
}

test {
    _ = @import("chat_links_tests.zig");
}

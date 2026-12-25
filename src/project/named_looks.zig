//! **Which looks the files of a project name** (docs/RENDERING.md → "Spikes"):
//! toon, see-through, seen from both sides, moved by bones, with
//! post-processing or without. On a card whose driver takes seconds for one
//! pipeline (`gpu/lit_ahead.zig`) it says which of those that no frame has asked
//! for yet are made first: what the project's other scenes, prefabs, scripts and
//! materials can bring, before what nobody has.
//!
//! Read by their words, on a worker thread beside a game that runs already, and
//! no further than `most_bytes`. A word that means something else in its place,
//! and a file that was not reached, cost a pipeline its place in the queue and
//! nothing else, so nothing here is an error.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

/// What was read of all files together, at the most.
pub const most_bytes: usize = 16 << 20;
/// Of one text file, and of the head of one model: a `.glb` has its materials
/// there, before its numbers.
const most_text: usize = 1 << 20;
const most_model: usize = 256 << 10;
/// How many files and folders are looked at.
const most_entries: usize = 4096;

/// Where a project keeps what is drawn: what says it in few words, then the
/// models, of which a few dozen are all that is read.
const folders = [_][]const []const u8{ &.{ "scenes", "prefabs", "materials", "scripts" }, &.{"assets"} };

/// What was read so far.
const Spent = struct { entries: usize = 0, bytes: usize = 0 };

pub const Looks = struct {
    toon: bool = false,
    translucent: bool = false,
    double_sided: bool = false,
    skinned: bool = false,
    /// A picture with post-processing.
    graded: bool = false,
    /// A picture without.
    plain: bool = false,

    /// What `text`, a file of the project, names.
    pub fn add(self: *Looks, text: []const u8) void {
        for (words) |word| {
            const known = switch (word.look) {
                inline else => |look| &@field(self, @tagName(look)),
            };
            if (!known.* and std.mem.indexOf(u8, text, word.text) != null) known.* = true;
        }
    }

    /// `add` for a scene: one that asks for no post-processing is a picture without.
    pub fn addScene(self: *Looks, text: []const u8) void {
        self.add(text);
        if (std.mem.indexOf(u8, text, graded_word) == null) self.plain = true;
    }
};

const graded_word = "PostProcess";

const words = [_]struct { text: []const u8, look: std.meta.FieldEnum(Looks) }{
    .{ .text = "\"toon\"", .look = .toon },
    .{ .text = "FaceShading", .look = .toon },
    .{ .text = "alpha\"", .look = .translucent },
    .{ .text = "alpha =", .look = .translucent },
    .{ .text = "\"BLEND\"", .look = .translucent },
    .{ .text = "double_sided", .look = .double_sided },
    .{ .text = "\"doubleSided\"", .look = .double_sided },
    .{ .text = "\"Cloth\"", .look = .double_sided },
    .{ .text = "Animator", .look = .skinned },
    .{ .text = "AnimationLayers", .look = .skinned },
    .{ .text = graded_word, .look = .graded },
    .{ .text = "post_process", .look = .graded },
    // Whose shots may blur what is not in focus.
    .{ .text = "\"Timeline\"", .look = .graded },
    .{ .text = "\"Talk\"", .look = .graded },
};

/// What the project at `root` names. `io` is the calling thread's own.
pub fn read(gpa: std.mem.Allocator, io: std.Io, root: []const u8) Looks {
    var looks = Looks{};
    if (root.len == 0) return looks;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return looks;
    defer dir.close(io);
    const buffer = gpa.alloc(u8, most_text) catch return looks;
    defer gpa.free(buffer);
    looks.add(head(dir, io, "project.json", buffer));
    var spent = Spent{};
    for (folders) |some| readFolders(gpa, io, dir, some, buffer, &looks, &spent) catch {};
    return looks;
}

fn readFolders(gpa: std.mem.Allocator, io: std.Io, root: std.Io.Dir, some: []const []const u8, buffer: []u8, looks: *Looks, spent: *Spent) !void {
    var walker = try root.walkSelectively(gpa);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        spent.entries += 1;
        if (spent.entries > most_entries or spent.bytes >= most_bytes) return;
        if (entry.kind == .directory) {
            const is_top = std.mem.indexOfAny(u8, entry.path, "/\\") == null;
            if (!is_top or isOneOf(entry.basename, some)) walker.enter(io, entry) catch continue;
            continue;
        }
        if (entry.kind != .file) continue;
        const is_model = isOneOf(std.fs.path.extension(entry.basename), &.{ ".glb", ".gltf" });
        if (!is_model and !isOneOf(std.fs.path.extension(entry.basename), &.{ ".json", ".lua" })) continue;
        const text = head(entry.dir, io, entry.basename, if (is_model) buffer[0..most_model] else buffer);
        spent.bytes += text.len;
        if (std.mem.startsWith(u8, entry.path, "scenes")) looks.addScene(text) else looks.add(text);
    }
}

/// As much of the file as `buffer` holds; nothing of one that cannot be read.
fn head(dir: std.Io.Dir, io: std.Io, name: []const u8, buffer: []u8) []const u8 {
    const file = dir.openFile(io, name, .{}) catch return "";
    defer file.close(io);
    return buffer[0 .. file.readPositionalAll(io, buffer, 0) catch return ""];
}

fn isOneOf(name: []const u8, known: []const []const u8) bool {
    for (known) |one| if (std.mem.eql(u8, name, one)) return true;
    return false;
}

test {
    _ = @import("named_looks_tests.zig");
}

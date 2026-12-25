//! **The engine's docs, inside every project**: `.zigame/docs/<NAME>.md`,
//! one per doc a project's agent needs (`shipped`), written with the guide
//! (`Project.writeAgentFilesReport`) from bytes embedded in the executable
//! (build.zig's `docsBundle`, `CoreDeps.docs_bundle`).
//!
//! Only the docs an agent needs to make a game and to answer the person about
//! zigame: the others are `left_out`, and a shipped copy names one in words
//! instead of a path (`writeShipped`), so no citation leads nowhere.
//!
//! Why: the files the engine writes for the agent
//! cite engine docs — `.zigame/SCRIPTING.md` alone names
//! `docs/PROJECT_FORMAT.md` 18 times, a recipe `docs/RENDERING.md`, a tool's
//! description `docs/ASSETS.md` — and an agent went looking for
//! one all over the disk. Now every doc a file or a tool cites is a file of the
//! project, and the guide says so before its first section: a cited
//! `docs/<NAME>.md` is `.zigame/docs/<NAME>.md`.
//!
//! Copies, not a path into the install or a `docs` tool: the agent reads and
//! greps them with its own tools, offline, in a packaged editor on any
//! desktop (the executable carries them, as it carries the Lua reference),
//! and never leaves the project. `.zigame/` is git-ignored, so they never
//! reach the project's history. They are not in the guide's digest
//! (`agent_files.descriptionsDigest`), like `.zigame/SCRIPTING.md`: a doc's
//! typo fix must not restamp every project's committed guide; they are
//! rewritten on every editor start and `zigame mcp` anyway.
//! `engine_docs_tests.zig` follows every citation from what the agent is
//! handed and fails on one the project does not hold.
const std = @import("std");
const builtin = @import("builtin");

/// The folder, project-relative.
pub const dir_path = ".zigame/docs";

/// The docs a project's agent needs, by file name: each is in
/// every project, and the executable carries it. A new
/// `docs/*.md` goes in this list or in `left_out`, or `engine_docs_tests`
/// fails; a name here that is no doc is a compile error.
pub const shipped = [_][]const u8{
    "PROJECT_FORMAT.md", // the project's files: scenes, prefabs, saves, packages, the guide
    "SCRIPTING.md", // the Lua API
    "TESTING.md", // play tests, replays, digests, `check`, `bench`
    "COMMANDS.md", // every `zigame` command, which the agent may run in a terminal
    "GAME_QUALITY.md", // the bar its game is judged by; a recipe and a tool cite it
    "UI.md", // a game's screens, theme, strings
    "HUD.md",
    "CONTROLS.md", // the player's own keys, prompts, controllers, options for everybody
    "ASSETS.md", // import, kits, the Blender pipeline
    "RENDERING.md",
    "EFFECTS.md", // fire, smoke, magic, hits: an effect is one file
    "PHYSICS.md",
    "CLOTH.md",
    "STORY.md", // scenes on a time line
    "AUDIO.md",
    "FIGHTING.md",
    "NETWORKING.md",
    "PROCGEN.md",
    "SCALE.md", // crowds, jobs
    "NAVIGATION.md", // agents that find their own way
    "TEMPLATES.md", // the templates and example games a project starts from
    "PACKAGING.md", // publishing the game
    "WEB.md", // the game's browser build
    "PRIVACY.md", // what a game may send, and when a project's code runs
    "EDITOR.md", // the editor a person uses: where to click, for their questions
    "FEATURES.md", // all of what zigame can do, on one page
    "HISTORY.md", // the checkpoints, rollbacks and versions the engine makes in the project's git
};

/// A doc no project needs, and the words a shipped copy says in
/// place of a citation of it (`writeShipped`), so the agent never looks for a
/// file it does not have.
pub const LeftOut = struct { name: []const u8, says: []const u8 };

/// The docs that stay out of a project.
pub const left_out = [_]LeftOut{
    // How the engine is built: nobody who makes a game asks.
    .{ .name = "ARCHITECTURE.md", .says = "the engine's architecture notes" },
};

/// The left-out doc named `name`, or null.
pub fn leftOut(name: []const u8) ?*const LeftOut {
    for (&left_out) |*doc| {
        if (std.mem.eql(u8, doc.name, name)) return doc;
    }
    return null;
}

/// Whether `name` (`PHYSICS.md`) is a doc every project holds.
pub fn isShipped(name: []const u8) bool {
    for (shipped) |doc| {
        if (std.mem.eql(u8, doc, name)) return true;
    }
    return false;
}

/// Where a shipped copy lives, for its relative links: in `dir_path` itself,
/// or in the folder above it (`.zigame/SCRIPTING.md`, `.zigame/TESTING.md`).
pub const Folder = enum { docs, parent };

/// `bytes`, an engine doc, as a project holds it: a citation of a doc left
/// out (a link to it) says its name in words
/// (`left_out`), and a relative link to a file the project lacks
/// (`../src/x.zig`) becomes its text, so the agent never looks for a file it
/// does not have. A link to a shipped doc stays, through `docs/` in a copy
/// one folder up. Everything else is the engine's bytes.
pub fn writeShipped(writer: *std.Io.Writer, bytes: []const u8, folder: Folder) std.Io.Writer.Error!void {
    try writeRun(writer, bytes, folder, true);
}

/// `writeShipped` over `bytes`; `capital_at_start` says whether a citation
/// right at its start opens a sentence (`bytes` may be a link's text).
fn writeRun(writer: *std.Io.Writer, bytes: []const u8, folder: Folder, capital_at_start: bool) std.Io.Writer.Error!void {
    var copied: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        switch (bytes[at]) {
            '[' => if (deadLink(bytes, at, folder)) |link| {
                // `![alt](media/x.png)`, a picture, goes as a whole.
                const start = if (at > copied and bytes[at - 1] == '!') at - 1 else at;
                try writer.writeAll(bytes[copied..start]);
                const capital = opensSentence(bytes, start, capital_at_start);
                if (link.says) |says| {
                    try writeSays(writer, says, capital);
                } else {
                    try writeRun(writer, link.text, folder, capital);
                }
                at = link.end;
                copied = at;
                continue;
            },
            ']' => if (folder == .parent and at + 1 < bytes.len and bytes[at + 1] == '(') {
                if (linkTarget(bytes, at + 2)) |target| {
                    if (isShipped(withoutAnchor(target))) {
                        try writer.writeAll(bytes[copied .. at + 2]);
                        try writer.writeAll("docs/");
                        copied = at + 2;
                    }
                }
            },
            'A'...'Z' => if (citation(bytes, at, copied)) |cited| {
                try writer.writeAll(bytes[copied..cited.start]);
                try writeSays(writer, cited.doc.says, opensSentence(bytes, cited.start, capital_at_start));
                at = cited.end;
                copied = at;
                continue;
            },
            else => {},
        }
        at += 1;
    }
    try writer.writeAll(bytes[copied..]);
}

fn writeSays(writer: *std.Io.Writer, says: []const u8, capital: bool) std.Io.Writer.Error!void {
    if (capital and says.len != 0) {
        try writer.writeByte(std.ascii.toUpper(says[0]));
        try writer.writeAll(says[1..]);
    } else try writer.writeAll(says);
}

/// Whether words written at `start` open a sentence: the text's start, a new
/// paragraph, or after `.`, `!` or `?`. A docs line wraps mid-sentence, so a
/// line's start alone is not one.
fn opensSentence(bytes: []const u8, start: usize, at_text_start: bool) bool {
    var index = start;
    var newlines: usize = 0;
    while (index > 0) : (index -= 1) {
        switch (bytes[index - 1]) {
            ' ', '\t', '\r' => {},
            '\n' => newlines += 1,
            '.', '!', '?' => return true,
            else => return newlines >= 2,
        }
    }
    return at_text_start;
}

fn isPathByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.' or byte == '/' or byte == '-';
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// A citation of a left-out doc whose name starts at `at`: `docs/EDITOR.md`,
/// `../docs/EDITOR.md#anchor`, in backticks or not. It starts no
/// earlier than `floor`, the bytes already written.
const Citation = struct { start: usize, end: usize, doc: *const LeftOut };

fn citation(bytes: []const u8, at: usize, floor: usize) ?Citation {
    var end = at;
    while (end < bytes.len and (std.ascii.isUpper(bytes[end]) or std.ascii.isDigit(bytes[end]) or bytes[end] == '_')) end += 1;
    if (!std.mem.startsWith(u8, bytes[end..], ".md")) return null;
    end += ".md".len;
    if (end < bytes.len and isWordByte(bytes[end])) return null;
    const doc = leftOut(bytes[at..end]) orelse return null;
    // The path before the name: only a docs folder's (`docs/`, `../docs/`,
    // `.zigame/docs/`); `NOTEDITOR.md` or `src/EDITOR.md` is no citation, and
    // a web address (`https://…/docs/EDITOR.md`) is a page, which stays.
    var start = at;
    while (start > floor and isPathByte(bytes[start - 1])) start -= 1;
    if (start != at and !std.mem.endsWith(u8, bytes[start..at], "docs/")) return null;
    if (start > 0 and bytes[start - 1] == ':') return null;
    if (end < bytes.len and bytes[end] == '#') {
        end += 1;
        while (end < bytes.len and (isWordByte(bytes[end]) or bytes[end] == '-')) end += 1;
    }
    if (start > floor and bytes[start - 1] == '`' and end < bytes.len and bytes[end] == '`') {
        start -= 1;
        end += 1;
    }
    return .{ .start = start, .end = end, .doc = doc };
}

/// A Markdown link's target that starts at `at` (just past `](`): up to its
/// `)`, with no space in it, or null.
fn linkTarget(bytes: []const u8, at: usize) ?[]const u8 {
    var end = at;
    while (end < bytes.len and bytes[end] != ')') : (end += 1) {
        if (std.ascii.isWhitespace(bytes[end])) return null;
    }
    if (end >= bytes.len or end == at) return null;
    return bytes[at..end];
}

fn withoutAnchor(target: []const u8) []const u8 {
    return target[0 .. std.mem.indexOfScalar(u8, target, '#') orelse target.len];
}

/// A link the project cannot follow, `[text](target)` from `start` to `end`;
/// `says` when its text is only the left-out doc's name (`[VISION]`).
const DeadLink = struct { text: []const u8, end: usize, says: ?[]const u8 };

fn deadLink(bytes: []const u8, open: usize, folder: Folder) ?DeadLink {
    var close = open + 1;
    while (close < bytes.len and bytes[close] != ']') : (close += 1) {
        if (bytes[close] == '[' or bytes[close] == '\n') return null;
    }
    if (close + 1 >= bytes.len or bytes[close + 1] != '(') return null;
    const target = linkTarget(bytes, close + 2) orelse return null;
    const path = withoutAnchor(target);
    // A path, not code that reads like a link (`handlers[i](self)`), a page
    // or an anchor.
    if (path.len == 0 or std.mem.indexOf(u8, target, "://") != null or std.mem.startsWith(u8, target, "mailto:")) return null;
    if (std.mem.indexOfScalar(u8, path, '/') == null and !std.mem.endsWith(u8, path, ".md")) return null;
    if (isShipped(path)) return null;
    if (folder == .parent and std.mem.startsWith(u8, path, "docs/") and isShipped(path["docs/".len..])) return null;
    const text = bytes[open + 1 .. close];
    var says: ?[]const u8 = null;
    if (leftOut(path)) |doc| {
        const bare = doc.name[0 .. doc.name.len - ".md".len];
        if (std.mem.eql(u8, text, bare) or std.mem.eql(u8, text, doc.name)) says = doc.says;
    }
    return .{ .text = text, .end = close + 2 + target.len + 1, .says = says };
}

/// One doc: its file name (`PROJECT_FORMAT.md`), where it goes in a project
/// and its bytes.
pub const Doc = struct {
    name: []const u8,
    path: []const u8,
    bytes: []const u8,
};

/// Every doc a project holds, in `shipped`'s order: each embedded when the
/// engine was built, as the engine has it (`writeShipped` makes the copy). A
/// doc left out is never referenced, so its bytes are not in the executable.
/// None in a browser build: a web game writes no project files, and its
/// download stays small.
pub const all: []const Doc = if (builtin.cpu.arch.isWasm()) &.{} else blk: {
    @setEvalBranchQuota(100_000);
    const bundle = @import("docs_bundle");
    var list: []const Doc = &.{};
    for (shipped) |name| {
        const file = for (bundle.files) |file| {
            if (std.mem.eql(u8, file.path, "docs/" ++ name)) break file;
        } else @compileError("engine_docs.shipped names docs/" ++ name ++ ", which the engine does not have");
        list = list ++ &[_]Doc{.{ .name = name, .path = dir_path ++ "/" ++ name, .bytes = file.bytes }};
    }
    break :blk list;
};

/// The doc named `name` (`PROJECT_FORMAT.md`), or null.
pub fn find(name: []const u8) ?*const Doc {
    for (all) |*doc| {
        if (std.mem.eql(u8, doc.name, name)) return doc;
    }
    return null;
}

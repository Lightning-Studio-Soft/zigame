//! **The engine's docs are inside the project** (round fixes11, 2026-12-10).
//! Three paid runs in a row (Run 7, 8 and 9) had the editor's agent run
//! `find / -name "PROJECT_FORMAT.md"` in its first 20 seconds: the files the
//! engine writes into a project cite engine docs (`docs/RENDERING.md`, and
//! `.zigame/SCRIPTING.md` alone cites `docs/PROJECT_FORMAT.md` 18 times) that
//! were not in the project, so the agent searched the whole computer for them.
//!
//! These tests read what a created project holds and follow every citation
//! from what the agent is handed — the guide, the recipes, the component and
//! fighting files, the Lua and testing references, every MCP tool's
//! description — through every doc it reaches: each `docs/<NAME>.md` must be
//! a file of the project, `.zigame/docs/<NAME>.md` (docs/PROJECT_FORMAT.md →
//! "The agent guide").
//!
//! Only the docs a project's agent needs are there:
//! nothing it reads names
//! one left out, and no link in them leads to a file the project lacks.
const std = @import("std");
const project_mod = @import("project.zig");
const agent_files = @import("agent_files.zig");
const engine_docs = @import("engine_docs.zig");
const agent_recipes = @import("agent_recipes.zig");
const moves_format = @import("../fighting/moves_format.zig");
const ops_api = @import("../ops/api.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Where a cited `docs/<NAME>.md` is in a project.
const docs_dir = ".zigame/docs";

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}) };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn project(self: *const Sandbox, name: []const u8) !Project {
        const dir = try std.fs.path.join(allocator, &.{ self.buffer[0..self.len], name });
        defer allocator.free(dir);
        return Project.createWithOptions(allocator, dir, "empty", name, .{ .git = false });
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

/// Every `docs/<NAME>.md` in `text` (the form the engine's docs cite each
/// other in; `.zigame/docs/<NAME>.md` matches too), as `<NAME>.md`.
const Citations = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Citations) ?[]const u8 {
        while (std.mem.indexOfPos(u8, self.text, self.at, "docs/")) |found| {
            const start = found + "docs/".len;
            self.at = start;
            var end = start;
            if (end >= self.text.len or !std.ascii.isUpper(self.text[end])) continue;
            while (end < self.text.len and (std.ascii.isUpper(self.text[end]) or std.ascii.isDigit(self.text[end]) or self.text[end] == '_')) end += 1;
            if (!std.mem.startsWith(u8, self.text[end..], ".md")) continue;
            self.at = end + ".md".len;
            return self.text[start..self.at];
        }
        self.at = self.text.len;
        return null;
    }
};

/// A text the agent is handed and the citations still to follow.
const Reach = struct {
    project: *const Project,
    /// Every doc name met, so each is followed once.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Doc names to read and scan next.
    queue: std.ArrayList([]const u8) = .empty,
    /// "<NAME>.md, cited by <where>" for each doc the project lacks.
    missing: std.ArrayList(u8) = .empty,

    fn deinit(self: *Reach) void {
        self.seen.deinit(allocator);
        self.queue.deinit(allocator);
        self.missing.deinit(allocator);
    }

    /// Note every doc `text` cites; `where` names it in a failure. The names
    /// are slices of `text`, which must outlive the walk.
    fn scan(self: *Reach, where: []const u8, text: []const u8) !void {
        var citations: Citations = .{ .text = text };
        while (citations.next()) |name| {
            const entry = try self.seen.getOrPut(allocator, name);
            if (entry.found_existing) continue;
            var path_buffer: [256]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ docs_dir, name });
            if (self.project.exists(path)) {
                try self.queue.append(allocator, name);
            } else {
                try self.missing.print(allocator, "  docs/{s}, cited by {s}: not at {s}\n", .{ name, where, path });
            }
        }
    }
};

test "every engine doc the agent is pointed at is a file inside the project: the guide, recipes, references, tool descriptions and the docs themselves" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Docs");
    defer project.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reach: Reach = .{ .project = &project };
    defer reach.deinit();

    // What the engine writes for the agent to read.
    var handed: std.ArrayList([]const u8) = .empty;
    try handed.appendSlice(arena, &agent_files.guide_files);
    try handed.appendSlice(arena, &agent_recipes.paths);
    try handed.appendSlice(arena, &agent_files.component_paths);
    try handed.append(arena, moves_format.format_path);
    for (moves_format.examples) |example| try handed.append(arena, example.path);
    try handed.appendSlice(arena, &.{ ".zigame/SCRIPTING.md", ".zigame/TESTING.md" });
    for (handed.items) |rel| try reach.scan(rel, try project.readFile(arena, rel, 4 << 20));
    // What the MCP server tells it of every tool.
    for (ops_api.tools) |tool| try reach.scan(tool.name, tool.description);
    // And every doc those reach, until none is new.
    while (reach.queue.pop()) |name| {
        const rel = try std.fmt.allocPrint(arena, "{s}/{s}", .{ docs_dir, name });
        try reach.scan(rel, try project.readFile(arena, rel, 4 << 20));
    }

    if (reach.missing.items.len != 0) {
        std.debug.print("an engine doc the agent is pointed at is not inside the project, so it searches the computer for it:\n{s}", .{reach.missing.items});
        return error.DocOutsideTheProject;
    }
    // The walk reached the docs the references are full of.
    try expect(reach.seen.contains("PROJECT_FORMAT.md"));
    try expect(reach.seen.contains("FIGHTING.md"));
}

test "the guide says where the engine's docs are, before its first section, and that nothing needs a search outside the project" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Early");
    defer project.deinit();
    for (agent_files.guide_files) |rel| {
        const guide = try project.readFile(allocator, rel, 1 << 20);
        defer allocator.free(guide);
        const first_section = std.mem.indexOf(u8, guide, "\n## ") orelse guide.len;
        const intro = guide[0..first_section];
        if (std.mem.indexOf(u8, intro, "`" ++ docs_dir ++ "/<NAME>.md`") == null or
            std.mem.indexOf(u8, intro, "never search outside this folder") == null)
        {
            std.debug.print("{s} does not say, before its first section, where docs/<NAME>.md is and that nothing is searched outside the project:\n{s}\n", .{ rel, intro });
            return error.GuideHidesTheDocs;
        }
    }
}

test "the docs a project holds are this engine's own, a doc the engine no longer has or leaves out is taken away, and a person's other file stays" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Copies");
    defer project.deinit();
    try project.writeFile(docs_dir ++ "/RETIRED.md", "# A doc an older engine had\n");
    // An engine of round fixes11 wrote every doc, the roadmap too.
    try project.writeFile(docs_dir ++ "/ROADMAP.md", "# The roadmap an older engine copied\n");
    try project.writeFile(docs_dir ++ "/notes.txt", "ours\n");
    try project.writeAgentFiles(4141);

    try expect(!project.exists(docs_dir ++ "/RETIRED.md"));
    try expect(!project.exists(docs_dir ++ "/ROADMAP.md"));
    try expect(project.exists(docs_dir ++ "/notes.txt"));
    // The two references the guide names by their own paths are the same
    // docs under docs/, so `docs/<NAME>.md` has no exception.
    for ([_][]const u8{ docs_dir ++ "/SCRIPTING.md", docs_dir ++ "/TESTING.md" }, [_][]const u8{ agent_files.scripting_reference, agent_files.testing_reference }) |rel, engine_bytes| {
        const held = try project.readFile(allocator, rel, 4 << 20);
        defer allocator.free(held);
        var as_shipped: std.Io.Writer.Allocating = .init(allocator);
        defer as_shipped.deinit();
        try engine_docs.writeShipped(&as_shipped.writer, engine_bytes, .docs);
        try std.testing.expectEqualStrings(as_shipped.written(), held);
    }
    // `zigame agent-files --json` and `write_agent_files` name the folder.
    const named = for (agent_files.written_files) |written| {
        if (std.mem.eql(u8, written, docs_dir ++ "/")) break true;
    } else false;
    try expect(named);
}

test "every engine doc is one a project's agent needs or one left out, by name, and never both" {
    const bundle = @import("docs_bundle");
    var problems: std.ArrayList(u8) = .empty;
    defer problems.deinit(allocator);
    var docs: usize = 0;
    for (bundle.files) |file| {
        if (!std.mem.startsWith(u8, file.path, "docs/")) continue;
        docs += 1;
        const name = file.path["docs/".len..];
        const in = engine_docs.isShipped(name);
        const out = engine_docs.leftOut(name) != null;
        if (in and out) try problems.print(allocator, "  {s}: both shipped and left out\n", .{file.path});
        if (!in and !out) try problems.print(allocator, "  {s}: neither; say in engine_docs.zig whether a project's agent needs it\n", .{file.path});
    }
    for (engine_docs.left_out) |doc| {
        const known = for (bundle.files) |file| {
            if (std.mem.endsWith(u8, file.path, doc.name) and file.path.len == "docs/".len + doc.name.len) break true;
        } else false;
        if (!known) try problems.print(allocator, "  engine_docs.left_out names {s}, which is no doc\n", .{doc.name});
    }
    if (problems.items.len != 0) {
        std.debug.print("the engine's docs are not each shipped or left out:\n{s}", .{problems.items});
        return error.DocUnsorted;
    }
    try std.testing.expectEqual(docs, engine_docs.shipped.len + engine_docs.left_out.len);
    try std.testing.expectEqual(engine_docs.shipped.len, engine_docs.all.len);
}

/// Where `target`, a relative link in the file `from`, leads, project-
/// relative; null when it climbs out of the project.
fn linkPath(arena: std.mem.Allocator, from: []const u8, target: []const u8) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var folders = std.mem.splitScalar(u8, std.fs.path.dirnamePosix(from) orelse "", '/');
    while (folders.next()) |part| if (part.len != 0) try parts.append(arena, part);
    var steps = std.mem.splitScalar(u8, target, '/');
    while (steps.next()) |step| {
        if (step.len == 0 or std.mem.eql(u8, step, ".")) continue;
        if (std.mem.eql(u8, step, "..")) {
            if (parts.pop() == null) return null;
            continue;
        }
        try parts.append(arena, step);
    }
    return try std.mem.join(arena, "/", parts.items);
}

/// Each relative Markdown link in `text`, the file `where`, that leads to no
/// file of the project, and each name of a doc the project leaves out.
fn deadEnds(project: *const Project, arena: std.mem.Allocator, where: []const u8, text: []const u8, problems: *std.ArrayList(u8)) !void {
    for (engine_docs.left_out) |doc| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, doc.name)) |found| : (at = found + doc.name.len) {
            const before_ok = found == 0 or !(std.ascii.isAlphanumeric(text[found - 1]) or text[found - 1] == '_');
            const end = found + doc.name.len;
            const after_ok = end == text.len or !(std.ascii.isAlphanumeric(text[end]) or text[end] == '_');
            if (!before_ok or !after_ok) continue;
            try problems.print(allocator, "  {s}: names {s}, a doc the project does not hold\n", .{ where, doc.name });
            break;
        }
    }
    if (!std.mem.endsWith(u8, where, ".md")) return;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "](")) |found| {
        at = found + 2;
        const close = std.mem.indexOfScalarPos(u8, text, at, ')') orelse break;
        const raw = text[at..close];
        if (raw.len == 0 or std.mem.indexOfAny(u8, raw, " \t\n") != null) continue;
        if (raw[0] == '#' or std.mem.indexOf(u8, raw, "://") != null or std.mem.startsWith(u8, raw, "mailto:")) continue;
        const target = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        // A path, not code that reads like a link (`handlers[i](self)`).
        if (std.mem.indexOfScalar(u8, target, '/') == null and !std.mem.endsWith(u8, target, ".md")) continue;
        const path = try linkPath(arena, where, target) orelse {
            try problems.print(allocator, "  {s}: links to {s}, outside the project\n", .{ where, raw });
            continue;
        };
        if (!project.exists(path)) try problems.print(allocator, "  {s}: links to {s}, and the project has no {s}\n", .{ where, raw, path });
    }
}

test "a project holds only the docs its agent needs; nothing it reads names a doc left out, and no link in them leads to a file it lacks" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Slim");
    defer project.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems: std.ArrayList(u8) = .empty;
    defer problems.deinit(allocator);

    for (engine_docs.shipped) |name| {
        const rel = try std.fmt.allocPrint(arena, "{s}/{s}", .{ docs_dir, name });
        if (!project.exists(rel)) try problems.print(allocator, "  {s}: missing, and a project's agent needs it\n", .{rel});
    }
    for (engine_docs.left_out) |doc| {
        const rel = try std.fmt.allocPrint(arena, "{s}/{s}", .{ docs_dir, doc.name });
        if (project.exists(rel)) try problems.print(allocator, "  {s}: in the project, but it is the engine team's own\n", .{rel});
    }

    var read: std.ArrayList([]const u8) = .empty;
    try read.appendSlice(arena, &agent_files.guide_files);
    try read.appendSlice(arena, &agent_recipes.paths);
    try read.appendSlice(arena, &agent_files.component_paths);
    try read.append(arena, moves_format.format_path);
    for (moves_format.examples) |example| try read.append(arena, example.path);
    try read.appendSlice(arena, &.{ ".zigame/SCRIPTING.md", ".zigame/TESTING.md" });
    for (engine_docs.shipped) |name| try read.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ docs_dir, name }));
    for (read.items) |rel| {
        const text = project.readFile(arena, rel, 4 << 20) catch continue;
        try deadEnds(&project, arena, rel, text, &problems);
    }
    for (ops_api.tools) |tool| try deadEnds(&project, arena, tool.name, tool.description, &problems);

    if (problems.items.len != 0) {
        std.debug.print("a project holds a doc its agent does not need, or something it reads leads to a file it lacks:\n{s}", .{problems.items});
        return error.DocDeadEnd;
    }
}

test "a shipped copy says a left-out doc's name in words and drops a link the project cannot follow" {
    const engine =
        \\See docs/ARCHITECTURE.md → "The tick order" and docs/PHYSICS.md.
        \\It is drawn there (docs/ARCHITECTURE.md). The notes ([ARCHITECTURE](ARCHITECTURE.md)) and [ARCHITECTURE.md](ARCHITECTURE.md).
        \\`docs/ARCHITECTURE.md` → "The six repos"; [ARCHITECTURE.md → "Threads"](ARCHITECTURE.md#threads).
        \\docs/ARCHITECTURE.md → "Layout today" holds. [PHYSICS](PHYSICS.md#joints), [code](../src/x.zig), [web](https://example.com/a.md), [up](#top).
        \\NOTARCHITECTURE.md stays, and so do ARCHITECTURE.mdx and t[1](self.x).
        \\A page stays: https://github.com/o/zigame/blob/master/docs/ARCHITECTURE.md.
        \\
    ;
    const in_docs =
        \\See the engine's architecture notes → "The tick order" and docs/PHYSICS.md.
        \\It is drawn there (the engine's architecture notes). The notes (the engine's architecture notes) and the engine's architecture notes.
        \\The engine's architecture notes → "The six repos"; the engine's architecture notes → "Threads".
        \\The engine's architecture notes → "Layout today" holds. [PHYSICS](PHYSICS.md#joints), code, [web](https://example.com/a.md), [up](#top).
        \\NOTARCHITECTURE.md stays, and so do ARCHITECTURE.mdx and t[1](self.x).
        \\A page stays: https://github.com/o/zigame/blob/master/docs/ARCHITECTURE.md.
        \\
    ;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try engine_docs.writeShipped(&out.writer, engine, .docs);
    try std.testing.expectEqualStrings(in_docs, out.written());

    // One folder up (`.zigame/SCRIPTING.md`), a link to a shipped doc goes
    // through `docs/`.
    out.clearRetainingCapacity();
    try engine_docs.writeShipped(&out.writer, "[PHYSICS](PHYSICS.md#joints) and [the format](PROJECT_FORMAT.md).\n", .parent);
    try std.testing.expectEqualStrings("[PHYSICS](docs/PHYSICS.md#joints) and [the format](docs/PROJECT_FORMAT.md).\n", out.written());
}

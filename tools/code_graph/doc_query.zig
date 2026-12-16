//! `doc <path|word>`: the doc that covers a source folder or file (the
//! "Where to read" table in src/CLAUDE.md, the folder's own CLAUDE.md, the
//! file's `//!` comment), and where the docs mention a word, by section.
const std = @import("std");
const cli = @import("cli.zig");
const names = @import("names.zig");
const index_mod = @import("index.zig");

pub fn doc(ctx: cli.Context, raw_query: []const u8) !void {
    var query = std.mem.trim(u8, raw_query, " \"");
    if (std.mem.startsWith(u8, query, "./")) query = query[2..];
    const is_path = std.mem.indexOfScalar(u8, query, '/') != null or std.mem.endsWith(u8, query, ".zig");
    const docs = try docFiles(ctx);
    if (!is_path) {
        const hits = try search(ctx, docs, query);
        if (ctx.options.json) return writeJson(ctx, query, null, hits);
        if (hits.len == 0) {
            try ctx.out.print("doc {s}: no doc mentions it\n", .{query});
        } else {
            try ctx.out.print("doc {s}: {d} doc{s} mention it\n", .{ query, hits.len, names.plural(hits.len) });
            try printHits(ctx, hits, "  ", query);
        }
        try inCode(ctx, query);
        return;
    }

    var path = std.mem.trimEnd(u8, query, "/");
    // A unique tail names a file (`wire.zig`).
    if (std.mem.endsWith(u8, path, ".zig") and ctx.index.find(path) == null) {
        if (try cli.resolveFile(ctx, path)) |found| path = ctx.index.all[found].path else return;
    }
    const row = try tableRow(ctx, path);
    const own = try ownComment(ctx, path);
    // A file by its name (`wire.zig`); a folder by its path (`src/net/`), as
    // its bare name (`net`) is a common word.
    const base = if (std.mem.endsWith(u8, path, ".zig"))
        std.fs.path.basenamePosix(path)
    else
        try std.fmt.allocPrint(ctx.arena, "{s}/", .{path});
    const hits = try search(ctx, docs, base);
    if (ctx.options.json) return writeJson(ctx, path, row, hits);

    try ctx.out.print("doc {s}\n", .{path});
    if (row) |r| {
        try ctx.out.print("  read: {s}  (src/CLAUDE.md:{d}, {s})\n", .{ r.read, r.line, r.subsystem });
    } else {
        try ctx.out.writeAll("  read: no row of src/CLAUDE.md's \"Where to read\" table covers it\n");
    }
    // The nearest CLAUDE.md of its own folders.
    var dir: []const u8 = if (std.mem.endsWith(u8, path, ".zig")) std.fs.path.dirnamePosix(path) orelse "" else path;
    while (dir.len > 0) {
        const notes = try std.fmt.allocPrint(ctx.arena, "{s}/CLAUDE.md", .{dir});
        if (ctx.root.access(ctx.io, notes, .{})) {
            try ctx.out.print("  folder notes: {s}\n", .{notes});
            break;
        } else |_| {}
        dir = std.fs.path.dirnamePosix(dir) orelse "";
    }
    if (own.len > 0) try ctx.out.print("  its own comment names: {s}\n", .{own});
    if (hits.len > 0) {
        try ctx.out.print("  docs naming {s}:\n", .{base});
        try printHits(ctx, hits, "    ", base);
    }
}

const Row = struct { line: u32, subsystem: []const u8, read: []const u8 };

/// The row of src/CLAUDE.md's table whose source cell names the longest
/// prefix of `path`.
fn tableRow(ctx: cli.Context, path: []const u8) !?Row {
    const text = ctx.readText("src/CLAUDE.md") orelse return null;
    var best: ?Row = null;
    var best_len: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: u32 = 0;
    while (lines.next()) |line| {
        line_no += 1;
        if (!std.mem.startsWith(u8, line, "|")) continue;
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, line, " |"), '|');
        const subsystem = std.mem.trim(u8, cells.next() orelse continue, " ");
        const read = std.mem.trim(u8, cells.next() orelse continue, " ");
        const source = cells.next() orelse continue;
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, source, at, '`')) |open| {
            const close = std.mem.indexOfScalarPos(u8, source, open + 1, '`') orelse break;
            at = close + 1;
            const named = std.mem.trimEnd(u8, source[open + 1 .. close], "/");
            if (named.len == 0) continue;
            const covers = std.mem.eql(u8, path, named) or
                (std.mem.startsWith(u8, path, named) and path.len > named.len and path[named.len] == '/');
            if (covers and named.len > best_len) {
                best_len = named.len;
                best = .{ .line = line_no, .subsystem = try cli.oneLine(ctx.arena, subsystem, 80), .read = read };
            }
        }
    }
    return best;
}

/// `docs/X.md → "Section"` named in a file's leading `//!` lines.
fn ownComment(ctx: cli.Context, path: []const u8) ![]const u8 {
    if (!std.mem.endsWith(u8, path, ".zig")) return "";
    const source = ctx.source(path) orelse return "";
    var found: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (!std.mem.startsWith(u8, trimmed, "//!")) break;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, trimmed, at, "docs/")) |start| {
            const end_md = std.mem.indexOfPos(u8, trimmed, start, ".md") orelse break;
            var end = end_md + 3;
            at = end;
            // `→ "Section"` or `-> "Section"` right after it.
            const rest = trimmed[end..];
            for ([_][]const u8{ " → \"", " -> \"" }) |arrow| {
                if (std.mem.startsWith(u8, rest, arrow)) {
                    if (std.mem.indexOfScalarPos(u8, rest, arrow.len, '"')) |close| end += close + 1;
                }
            }
            at = end;
            const reference = trimmed[start..end];
            if (std.mem.indexOf(u8, found.items, reference) != null) continue;
            if (count > 0) try found.appendSlice(ctx.arena, "; ");
            try found.appendSlice(ctx.arena, reference);
            count += 1;
        }
    }
    return found.items;
}

/// The docs a question can be answered from: docs/*.md, the entry files,
/// every CLAUDE.md beside the source, the skills.
fn docFiles(ctx: cli.Context) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "AGENTS.md", "CLAUDE.md", "README.md" }) |top| {
        if (ctx.root.access(ctx.io, top, .{})) try list.append(ctx.arena, top) else |_| {}
    }
    try listDir(ctx, &list, "docs", ".md");
    // A CLAUDE.md in any folder that holds indexed source.
    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    for (ctx.index.files) |file| {
        var dir = std.fs.path.dirnamePosix(file.path) orelse continue;
        while (true) {
            if (dirs.contains(dir)) break;
            try dirs.put(ctx.arena, dir, {});
            const notes = try std.fmt.allocPrint(ctx.arena, "{s}/CLAUDE.md", .{dir});
            if (ctx.root.access(ctx.io, notes, .{})) try list.append(ctx.arena, notes) else |_| {}
            dir = std.fs.path.dirnamePosix(dir) orelse break;
        }
    }
    var skills = ctx.root.openDir(ctx.io, ".claude/skills", .{ .iterate = true }) catch return list.items;
    defer skills.close(ctx.io);
    var it = skills.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const skill = try std.fmt.allocPrint(ctx.arena, ".claude/skills/{s}/SKILL.md", .{entry.name});
        if (ctx.root.access(ctx.io, skill, .{})) try list.append(ctx.arena, skill) else |_| {}
    }
    return list.items;
}

fn listDir(ctx: cli.Context, list: *std.ArrayList([]const u8), dir_path: []const u8, suffix: []const u8) !void {
    var dir = ctx.root.openDir(ctx.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(ctx.io);
    var names_found: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, suffix)) continue;
        try names_found.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ dir_path, entry.name }));
    }
    std.mem.sort([]const u8, names_found.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try list.appendSlice(ctx.arena, names_found.items);
}

const Section = struct { line: u32, heading: []const u8, count: u32 };
const DocHits = struct { path: []const u8, count: u32, sections: []Section };

/// Each doc that mentions `word` (case as written; any case when nothing
/// matched), with the sections it is in.
fn search(ctx: cli.Context, docs: []const []const u8, word: []const u8) ![]DocHits {
    var result = try searchCase(ctx, docs, word, false);
    if (result.len == 0) result = try searchCase(ctx, docs, word, true);
    std.mem.sort(DocHits, result, {}, struct {
        fn less(_: void, a: DocHits, b: DocHits) bool {
            return a.count > b.count or (a.count == b.count and std.mem.lessThan(u8, a.path, b.path));
        }
    }.less);
    return result;
}

fn searchCase(ctx: cli.Context, docs: []const []const u8, word: []const u8, ignore_case: bool) ![]DocHits {
    var result: std.ArrayList(DocHits) = .empty;
    for (docs) |path| {
        const text = ctx.readText(path) orelse continue;
        if (!ignore_case and std.mem.indexOf(u8, text, word) == null) continue;
        var sections: std.ArrayList(Section) = .empty;
        var heading: []const u8 = "(top)";
        var heading_counted = false;
        var count: u32 = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line_no: u32 = 0;
        var in_code = false;
        while (lines.next()) |line| {
            line_no += 1;
            if (std.mem.startsWith(u8, line, "```")) in_code = !in_code;
            if (!in_code and std.mem.startsWith(u8, line, "#")) {
                heading = std.mem.trim(u8, std.mem.trimStart(u8, line, "#"), " ");
                heading_counted = false;
            }
            const found = if (ignore_case) std.ascii.findIgnoreCase(line, word) != null else std.mem.indexOf(u8, line, word) != null;
            if (!found) continue;
            count += 1;
            if (heading_counted) {
                sections.items[sections.items.len - 1].count += 1;
            } else {
                try sections.append(ctx.arena, .{ .line = line_no, .heading = try cli.oneLine(ctx.arena, heading, 60), .count = 1 });
                heading_counted = true;
            }
        }
        if (count > 0) try result.append(ctx.arena, .{ .path = path, .count = count, .sections = sections.items });
    }
    return result.items;
}

/// One line a section: `path:line "Heading" (n): the first line that says it`,
/// at most five a doc and `cli.hit_lines` in all unless asked.
fn printHits(ctx: cli.Context, hits: []const DocHits, indent: []const u8, word: []const u8) !void {
    const per_doc: usize = if (ctx.options.all) std.math.maxInt(usize) else 5;
    var budget = ctx.options.budget(cli.hit_lines);
    var held_sections: usize = 0;
    var held_docs: usize = 0;
    for (hits) |hit| {
        var printed: usize = 0;
        for (hit.sections) |section| {
            if (printed == per_doc or budget == 0) break;
            budget -= 1;
            printed += 1;
            try ctx.out.print("{s}{s}:{d} ", .{ indent, hit.path, section.line });
            if (std.mem.eql(u8, section.heading, "(top)")) try ctx.out.writeAll("(top)") else try ctx.out.print("\"{s}\"", .{section.heading});
            if (section.count > 1) try ctx.out.print(" ({d})", .{section.count});
            try ctx.out.print(": {s}\n", .{try ctx.code(hit.path, section.line, word)});
        }
        held_sections += hit.sections.len - printed;
        held_docs += @intFromBool(printed == 0);
    }
    if (held_sections > 0) {
        try ctx.out.print("{s}… {d} more section{s}", .{ indent, held_sections, names.plural(held_sections) });
        if (held_docs > 0) try ctx.out.print(", {d} doc{s} not shown", .{ held_docs, names.plural(held_docs) });
        try ctx.out.writeAll(" (--all)\n");
    }
}

/// `in code: …`: where the code declares the word, else where a string
/// names it (a binding's name, a tool's), so a doc query also finds the code.
fn inCode(ctx: cli.Context, query: []const u8) !void {
    const word = if (std.mem.lastIndexOfScalar(u8, query, '.')) |dot| query[dot + 1 ..] else query;
    if (word.len == 0 or !(std.ascii.isAlphabetic(word[0]) or word[0] == '_')) return;
    for (word) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return;
    var hits: std.ArrayList(names.Hit) = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.decls, 0..) |decl, di| {
            if (decl.kind.isTest() or !std.mem.eql(u8, decl.name, word)) continue;
            try hits.append(ctx.arena, .{ .file = @intCast(fi), .decl = @intCast(di), .score = names.score(file, decl) });
        }
    }
    if (hits.items.len > 0) {
        std.mem.sort(names.Hit, hits.items, ctx, names.hitLess);
        for (hits.items[0..@min(2, hits.items.len)]) |hit| {
            const file = ctx.index.files[hit.file];
            const decl = file.outline.decls[hit.decl];
            try ctx.out.print("in code: {s}:{d}  {s}\n", .{ file.path, decl.line, try names.signature(ctx, file, decl) });
        }
        if (hits.items.len > 2) try ctx.out.print("  … {d} more declared with that name (def {s})\n", .{ hits.items.len - 2, word });
        return;
    }
    var strings: std.ArrayList(names.Mention) = .empty;
    for (try names.mentions(ctx, word)) |m| {
        if (m.form == .string and !m.in_test) try strings.append(ctx.arena, m);
    }
    for (strings.items[0..@min(2, strings.items.len)]) |m| {
        const file = ctx.index.files[m.file];
        const label = if (m.within) |w| try cli.oneLine(ctx.arena, try names.qualifiedName(ctx.arena, file, w), 56) else "(file)";
        try ctx.out.print("in code: {s}:{d} {s}: {s}\n", .{ file.path, m.line, label, try ctx.code(file.path, m.line, word) });
    }
    if (strings.items.len > 2) try ctx.out.print("  … {d} more strings name it (refs {s})\n", .{ strings.items.len - 2, word });
}

fn writeJson(ctx: cli.Context, query: []const u8, row: ?Row, hits: []const DocHits) !void {
    var json: std.json.Stringify = .{ .writer = ctx.out };
    try json.beginObject();
    try json.objectField("query");
    try json.write(query);
    if (row) |r| {
        try json.objectField("read");
        try json.write(.{ .doc = r.read, .table_line = r.line, .subsystem = r.subsystem });
    }
    try json.objectField("mentions");
    try json.beginArray();
    for (hits[0..ctx.options.take(hits.len)]) |hit| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(hit.path);
        try json.objectField("count");
        try json.write(hit.count);
        try json.objectField("sections");
        try json.beginArray();
        for (hit.sections) |section| try json.write(.{ .line = section.line, .heading = section.heading, .count = section.count });
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try ctx.out.writeByte('\n');
}

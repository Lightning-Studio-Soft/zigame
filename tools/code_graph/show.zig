//! `show <name>…`: the source itself, so a search and a read are one step.
//! A name gives its declaration with its doc comment, exactly as the file
//! has it; `file:line` gives the declaration that line is in; `file:A-B`
//! gives those lines. A long fn is cut at about 60 lines and the answer says
//! how to see the rest; a long type is its fields and signatures. A name
//! declared in several places shows the likeliest and lists the others.
const std = @import("std");
const cli = @import("cli.zig");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const lookup = @import("lookup.zig");
const names = @import("names.zig");
const outline = @import("outline.zig");
const none = extract.none;

/// Lines of one item unless `--limit`, `--full` or `--all` says otherwise.
pub const line_budget = 60;
/// A cut that would hold back less than this shows everything instead.
const slack = 15;

pub fn show(ctx: cli.Context, items: []const []const u8) !void {
    for (items, 0..) |item, i| {
        if (i > 0) try ctx.out.writeByte('\n');
        if (ctx.room() < 300) {
            try ctx.out.print("no room left in this answer for:", .{});
            for (items[i..]) |left| try ctx.out.print(" {s}", .{left});
            try ctx.out.writeByte('\n');
            return;
        }
        if (lookup.parsePlace(item)) |span| try place(ctx, span) else try named(ctx, item);
    }
}

// ─── A name ──────────────────────────────────────────────────────────────────

fn named(ctx: cli.Context, raw: []const u8) !void {
    const query = std.mem.trim(u8, raw, " \"`()");
    if (std.mem.endsWith(u8, query, ".zig") or std.mem.endsWith(u8, query, ".h")) {
        const file = try cli.resolveFile(ctx, query) orelse return;
        return outline.ofFile(ctx, file, ctx.room());
    }
    const found = try lookup.find(ctx, query);
    const hits = if (found.own.len > 0) found.own else found.library;
    if (hits.len == 0) {
        if (found.file) |file| return outline.ofFile(ctx, file, ctx.room());
        try ctx.out.print("show {s}: nothing declared with that name", .{query});
        return names.nearest(ctx, query[if (std.mem.lastIndexOfScalar(u8, query, '.')) |dot| dot + 1 else 0..]);
    }
    const hit = hits[0];
    var at: names.Ref = .{ .file = hit.file, .decl = hit.decl };
    // `pub const advance = tick_ops.advance;`: what it names is the answer.
    var note: []const u8 = "";
    const decl = ctx.index.all[hit.file].outline.decls[hit.decl];
    if (decl.kind != .function) {
        if (names.resolveAlias(ctx, at)) |target| {
            note = try std.fmt.allocPrint(ctx.arena, " (= {s}, {s}:{d})", .{ try names.qualifiedName(ctx.arena, ctx.index.all[hit.file], hit.decl), ctx.index.all[hit.file].path, decl.line });
            at = target;
        } else if (decl.whole_file) {
            if (names.importTarget(ctx, hit.file, hit.decl)) |file| return outline.ofFile(ctx, file, ctx.room());
        }
    }
    // Keep room for the list of the others.
    try declaration(ctx, at, note, if (hits.len > 1) 700 else 0);
    if (hits.len > 1) try names.alsoNamed(ctx, found.name, hits);
    if (found.own.len > 0 and found.library.len > 0 and found.library.len <= 3) try names.alsoInLibraries(ctx, found.library);
}

/// The whole declaration, its doc comment first: whole lines of the file.
fn declaration(ctx: cli.Context, at: names.Ref, note: []const u8, keep: usize) !void {
    const file = ctx.index.all[at.file];
    const decl = file.outline.decls[at.decl];
    const first = decl.firstLine();
    const name = try names.qualifiedName(ctx.arena, file, at.decl);
    const lines = decl.end_line - first + 1;
    const budget = ctx.options.budget(line_budget);
    try ctx.out.print("{s}:{d}-{d} {s}{s}\n", .{ file.path, first, decl.end_line, name, note });
    if (decl.has_members and !ctx.options.full and lines > budget) {
        // The doc and the opening line, then what it holds.
        const opening = if (decl.kind == .function) decl.line else lineOfOpening(ctx, file, decl);
        _ = try print(ctx, file, first, opening, keep);
        try outline.members(ctx, at.file, at.decl, ctx.room() -| (keep + 200));
        try ctx.out.print("its fields and signatures; the whole source: show {s} --full\n", .{try shortest(ctx, at)});
        return;
    }
    var last = decl.end_line;
    if (!ctx.options.full and lines > budget +| slack) last = first + @as(u32, @intCast(budget)) - 1;
    const printed = try print(ctx, file, first, last, keep);
    if (printed < decl.end_line) try rest(ctx, file, printed + 1, decl.end_line);
}

fn rest(ctx: cli.Context, file: index_mod.File, from: u32, to: u32) !void {
    try ctx.out.print("… {d} more line{s}: show {s}:{d}-{d}\n", .{ to - from + 1, names.plural(to - from + 1), file.path, from, to });
}

/// The name that asks for this declaration again.
fn shortest(ctx: cli.Context, at: names.Ref) ![]const u8 {
    const file = ctx.index.all[at.file];
    return std.fmt.allocPrint(ctx.arena, "{s}:{d}", .{ file.path, file.outline.decls[at.decl].line });
}

/// The line a type's `{` is on: `pub const X = struct {`.
fn lineOfOpening(ctx: cli.Context, file: index_mod.File, decl: extract.Decl) u32 {
    const source = ctx.source(file.path) orelse return decl.line;
    if (decl.sig_end > source.len or decl.sig_start > decl.sig_end) return decl.line;
    return decl.line + @as(u32, @intCast(std.mem.count(u8, source[decl.sig_start..decl.sig_end], "\n")));
}

/// Lines `first` to `last` as they are, while the room lasts; the last line
/// printed.
fn print(ctx: cli.Context, file: index_mod.File, first: u32, last: u32, keep: usize) !u32 {
    var line = first;
    while (line <= last) : (line += 1) {
        const text = ctx.lineText(file.path, line) orelse return last;
        if (text.len + 1 + keep + 200 > ctx.room() and line > first) return line - 1;
        try ctx.out.print("{s}\n", .{text});
    }
    return last;
}

// ─── A place ─────────────────────────────────────────────────────────────────

fn place(ctx: cli.Context, span: lookup.Span) !void {
    const file_index = try cli.resolveFile(ctx, span.path) orelse return;
    const file = ctx.index.all[file_index];
    const source = ctx.source(file.path) orelse return ctx.out.print("{s}: cannot be read\n", .{file.path});
    const total: u32 = @intCast(std.mem.count(u8, source, "\n") + @intFromBool(source.len > 0 and source[source.len - 1] != '\n'));
    if (span.first == 0 or span.first > total) return ctx.out.print("{s}:{d}: the file has {d} lines\n", .{ file.path, span.first, total });
    if (span.last > span.first) {
        // Asked for by number: those lines, whatever they hold.
        const last = @min(span.last, total);
        const within = names.enclosing(file, span.first);
        try ctx.out.print("{s}:{d}-{d}{s}{s}\n", .{ file.path, span.first, last, if (within != null) " in " else "", if (within) |w| try names.qualifiedName(ctx.arena, file, w) else "" });
        const printed = try print(ctx, file, span.first, last, 0);
        if (printed < last) try rest(ctx, file, printed + 1, last);
        return;
    }
    const budget: u32 = @intCast(@min(ctx.options.budget(line_budget), total));
    if (holding(file, span.first)) |found| {
        const decl = file.outline.decls[found];
        const first = decl.firstLine();
        if (ctx.options.full or decl.end_line - first + 1 <= budget +| slack) return declaration(ctx, .{ .file = file_index, .decl = found }, "", 0);
        // Too long to show whole: its opening line, then the part around the
        // line asked for.
        const from = @max(first, @min(span.first -| budget / 2, (decl.end_line + 1) -| budget));
        const to = @min(decl.end_line, from + budget - 1);
        try ctx.out.print("{s}:{d}-{d} of {s} ({d}-{d}; --full for all of it)\n", .{ file.path, from, to, try names.qualifiedName(ctx.arena, file, found), first, decl.end_line });
        if (from > decl.line) try ctx.out.print("{s}\n…\n", .{ctx.lineText(file.path, decl.line) orelse ""});
        const printed = try print(ctx, file, from, to, 0);
        if (printed < to) try rest(ctx, file, printed + 1, to);
        return;
    }
    const from = @max(1, span.first -| 8);
    const to = @min(total, span.first + 12);
    try ctx.out.print("{s}:{d}-{d} (line {d} is in no declaration)\n", .{ file.path, from, to, span.first });
    _ = try print(ctx, file, from, to, 0);
}

/// The innermost declaration holding `line`, its doc comment included; a
/// field only when the type around it is too long to show whole.
fn holding(file: index_mod.File, line: u32) ?u32 {
    var best: ?u32 = null;
    for (file.outline.decls, 0..) |decl, i| {
        if (line < decl.firstLine() or line > decl.end_line) continue;
        if (decl.kind == .field and decl.parent != none) {
            const parent = file.outline.decls[decl.parent];
            if (parent.end_line - parent.line < line_budget) continue;
        }
        if (best) |b| {
            const other = file.outline.decls[b];
            if (decl.end_line - decl.line > other.end_line - other.line) continue;
        }
        best = @intCast(i);
    }
    return best;
}

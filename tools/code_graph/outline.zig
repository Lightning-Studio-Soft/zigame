//! `outline <file>`: what a file declares, one line each: its lines, its
//! signature, the first line of its doc. A file too long for the line budget
//! folds what a reader needs least, a step at a time: fields, private
//! constants, tests, private fns, then what its types hold. A fold still
//! gives every name with its line, so the list is complete either way. Last
//! of all the imports become their number, and `imports <file>` lists them.
//! `show` uses the same lines for a long type.
const std = @import("std");
const cli = @import("cli.zig");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const lookup = @import("lookup.zig");
const names = @import("names.zig");
const none = extract.none;

/// Lines an outline prints unless `--limit` or `--all` says otherwise.
pub const line_budget = 60;
const signature_width = 130;
const doc_width = 90;

/// How much is folded.
const Level = enum(u8) {
    all,
    fields,
    private_constants,
    tests,
    private_fns,
    nested,
    constants,
    imports,

    const last: Level = .imports;

    fn folds(level: Level, what: Level) bool {
        return @backingInt(level) >= @backingInt(what);
    }
};

pub fn outline(ctx: cli.Context, files: []const []const u8) !void {
    for (files, 0..) |written, i| {
        if (i > 0) try ctx.out.writeByte('\n');
        const file = try cli.resolveFile(ctx, written) orelse continue;
        // Each file gets its share of the room that is left.
        try ofFile(ctx, file, ctx.room() / (files.len - i));
    }
}

pub fn ofFile(ctx: cli.Context, file_index: u32, room: usize) !void {
    const file = ctx.index.all[file_index];
    const source = ctx.source(file.path) orelse return ctx.out.print("{s}: cannot be read\n", .{file.path});
    var tests: usize = 0;
    for (file.outline.decls) |decl| tests += @intFromBool(decl.kind.isTest());
    const declared = file.outline.decls.len - tests;
    try ctx.out.print("{s}: {s} lines, {d} declaration{s}, {d} test{s}", .{
        file.path, try cli.thousands(ctx.arena, std.mem.count(u8, source, "\n")),
        declared,  names.plural(declared),
        tests,     names.plural(tests),
    });
    if (std.mem.startsWith(u8, source, "//! ")) {
        const end = std.mem.indexOfScalar(u8, source, '\n') orelse source.len;
        try ctx.out.print(" — {s}", .{try cli.oneLine(ctx.arena, source[4..end], 110)});
    }
    try ctx.out.writeByte('\n');
    try members(ctx, file_index, none, room -| 400);
}

/// The members of a type (or of the file), folded to fit.
pub fn members(ctx: cli.Context, file_index: u32, parent: u32, room: usize) !void {
    const budget = ctx.options.budget(line_budget);
    var rows: std.ArrayList([]const u8) = .empty;
    var level: Level = .all;
    var docs = true;
    while (true) {
        rows.clearRetainingCapacity();
        var b: Rows = .{ .ctx = ctx, .file = ctx.index.all[file_index], .level = level, .docs = docs, .out = &rows };
        try b.container(parent, 0);
        if (rows.items.len <= budget and size(rows.items) <= room) break;
        if (ctx.options.all) break;
        // The docs go before a list does, when the room is what is short.
        if (docs and rows.items.len <= budget) {
            docs = false;
        } else if (level != Level.last) {
            level = @fromBackingInt(@backingInt(level) + 1);
            docs = true;
        } else break;
    }
    var left = room;
    var shown: usize = 0;
    for (rows.items) |row| {
        if (!ctx.options.all and (shown == budget or row.len + 1 > left)) break;
        try ctx.out.print("{s}\n", .{row});
        left -|= row.len + 1;
        shown += 1;
    }
    if (shown < rows.items.len) {
        try ctx.out.print("… {d} more lines of this outline (--all)\n", .{rows.items.len - shown});
    } else if (level != .all) {
        try ctx.out.print("complete: every declaration is above{s}; the lists `name line` are folded (--all opens them)\n", .{
            if (level.folds(.imports)) ", the imports by their number" else "",
        });
    }
}

fn size(rows: []const []const u8) usize {
    var total: usize = 0;
    for (rows) |row| total += row.len + 1;
    return total;
}

const Rows = struct {
    ctx: cli.Context,
    file: index_mod.File,
    level: Level,
    docs: bool,
    out: *std.ArrayList([]const u8),

    const Fold = std.ArrayList(u32);

    fn container(b: *Rows, parent: u32, depth: usize) !void {
        const arena = b.ctx.arena;
        var imports: Fold = .empty;
        var aliases: Fold = .empty;
        var fields: Fold = .empty;
        var constants: Fold = .empty;
        var private_fns: Fold = .empty;
        var fns: Fold = .empty;
        var tests: Fold = .empty;
        const inner = depth > 0 and b.level.folds(.nested);
        for (b.file.outline.decls, 0..) |decl, i| {
            if (decl.parent != parent) continue;
            const at: u32 = @intCast(i);
            switch (decl.kind) {
                .import => {
                    try imports.append(arena, at);
                    continue;
                },
                .field => if (b.level.folds(.fields)) {
                    try fields.append(arena, at);
                    continue;
                },
                .test_named, .test_unnamed, .decltest => if (decl.kind == .test_unnamed or b.level.folds(.tests)) {
                    if (decl.kind != .test_unnamed) try tests.append(arena, at);
                    continue;
                },
                .function => if (!decl.has_members) {
                    if (inner) {
                        try fns.append(arena, at);
                        continue;
                    }
                    if (!decl.is_pub and b.level.folds(.private_fns)) {
                        try private_fns.append(arena, at);
                        continue;
                    }
                },
                .constant, .variable, .type => if (!decl.has_members) {
                    if (!decl.is_pub and decl.alias_end > decl.alias_start) {
                        try aliases.append(arena, at);
                        continue;
                    }
                    if (b.level.folds(.constants) or inner or (!decl.is_pub and b.level.folds(.private_constants))) {
                        try constants.append(arena, at);
                        continue;
                    }
                },
            }
            try b.row(decl, depth);
            if (decl.has_members) try b.container(at, depth + 1);
        }
        if (depth == 0 and b.level.folds(.imports) and imports.items.len > 0) {
            try b.out.append(arena, try std.fmt.allocPrint(arena, "imports: {d} names (`imports {s} --all` lists them)", .{ imports.items.len, b.file.path }));
        } else try b.fold("imports", imports.items, depth, false);
        try b.fold("other names", aliases.items, depth, false);
        try b.fold("fields", fields.items, depth, false);
        try b.fold("constants", constants.items, depth, true);
        try b.fold("fns", fns.items, depth, true);
        try b.fold("private fns", private_fns.items, depth, true);
        try b.fold("tests", tests.items, depth, true);
    }

    fn row(b: *Rows, decl: extract.Decl, depth: usize) !void {
        const arena = b.ctx.arena;
        var line: std.ArrayList(u8) = .empty;
        try line.appendNTimes(arena, ' ', depth * 2);
        try line.print(arena, "{d}", .{decl.line});
        if (decl.end_line != decl.line) try line.print(arena, "-{d}", .{decl.end_line});
        const signature = std.mem.trimEnd(u8, try names.signature(b.ctx, b.file, decl), ",; ");
        try line.print(arena, " {s}", .{try cli.oneLine(arena, signature, signature_width)});
        if (b.docs) {
            if (try names.docLine(b.ctx, b.file, decl)) |doc| try line.print(arena, " — {s}", .{try cli.oneLine(arena, doc, doc_width)});
        }
        try b.out.append(arena, line.items);
    }

    /// `private fns: gather 120, sort 164`.
    fn fold(b: *Rows, label: []const u8, list: []const u32, depth: usize, with_lines: bool) !void {
        if (list.len == 0) return;
        const arena = b.ctx.arena;
        var line: std.ArrayList(u8) = .empty;
        try line.appendNTimes(arena, ' ', depth * 2);
        try line.print(arena, "{s}:", .{label});
        for (list, 0..) |i, n| {
            const decl = b.file.outline.decls[i];
            try line.appendSlice(arena, if (n == 0) " " else ", ");
            if (decl.kind.isTest()) try line.print(arena, "\"{s}\"", .{try cli.oneLine(arena, decl.name, 60)}) else try line.appendSlice(arena, decl.name);
            if (with_lines) try line.print(arena, " {d}", .{decl.line});
        }
        try b.out.append(arena, line.items);
    }
};

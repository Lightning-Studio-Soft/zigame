//! `examples <name>`: how our code uses a fn or a type, three times unless
//! `--limit` says otherwise. Each is the statement that uses it with the one
//! before and after, or the whole fn when it is small; the smallest come
//! first, tests last.
const std = @import("std");
const Ast = std.zig.Ast;
const calls = @import("calls.zig");
const cli = @import("cli.zig");
const extract = @import("extract.zig");
const lookup = @import("lookup.zig");
const names = @import("names.zig");
const types = @import("types.zig");
const FileAst = types.FileAst;
const Resolver = types.Resolver;
const Node = Ast.Node;

const default_count = 3;
/// A fn of at most this many lines is shown whole.
const small_fn = 8;
/// A longer snippet is cut.
const snippet_lines = 14;

const Example = struct {
    file: u32,
    first: u32,
    last: u32,
    line: u32,
    within: ?u32,
    in_test: bool,
    /// Lower is better: how plainly it shows the use.
    rank: u32,
};

pub fn examples(ctx: cli.Context, query: []const u8) !void {
    const found = try lookup.find(ctx, query);
    const hits = if (found.own.len > 0) found.own else found.library;
    if (hits.len == 0) {
        try ctx.out.print("examples {s}: nothing declared with that name", .{query});
        return names.nearest(ctx, query[if (std.mem.lastIndexOfScalar(u8, query, '.')) |dot| dot + 1 else 0..]);
    }
    var r: Resolver = .{ .ctx = ctx };
    var list: std.ArrayList(Example) = .empty;
    const at: names.Ref = .{ .file = hits[0].file, .decl = hits[0].decl };
    const end = names.resolveAlias(ctx, at) orelse at;
    const file = ctx.index.all[end.file];
    const decl = file.outline.decls[end.decl];
    switch (decl.kind) {
        .function => {
            const t = try calls.target(ctx, &r, "examples", query) orelse return;
            const used = try calls.collect(ctx, &r, t);
            const sure = for (used.list) |use| {
                if (use.sure and use.form == .call) break true;
            } else false;
            for (used.list) |use| {
                if (use.form != .call or use.sure != sure) continue;
                const fa = r.ast(use.file) orelse continue;
                try list.append(ctx.arena, try snippet(ctx, fa, use.token, 0));
            }
        },
        .type => try typeUses(ctx, &r, at, end, &list),
        else => return ctx.out.print("examples {s}: {s}:{d} is {s}; `refs {s}` lists its uses\n", .{ query, file.path, decl.line, if (decl.kind == .field) "a field" else if (decl.kind.isTest()) "a test" else "a value", query }),
    }

    // The smallest of each file first, tests last, then the others.
    std.mem.sort(Example, list.items, ctx, less);
    var order: std.ArrayList(Example) = .empty;
    var later: std.ArrayList(Example) = .empty;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (list.items) |example| {
        const entry = try seen.getOrPut(ctx.arena, example.file);
        try (if (entry.found_existing) &later else &order).append(ctx.arena, example);
    }
    std.mem.sort(Example, order.items, ctx, less);
    try order.appendSlice(ctx.arena, later.items);

    const signature = try cli.oneLine(ctx.arena, try names.signature(ctx, file, decl), 160);
    if (list.items.len == 0) {
        try ctx.out.print("examples {s}: nothing of ours uses {s}:{d}  {s}\n", .{ query, file.path, decl.line, signature });
        if (decl.kind == .type) try returning(ctx, end);
        return;
    }
    const n = @min(order.items.len, ctx.options.budget(default_count));
    try ctx.out.print("examples {s}: {d} of {d} use{s} of {s}:{d}  {s}\n", .{ query, n, list.items.len, names.plural(list.items.len), file.path, decl.line, signature });
    if (hits.len > 1) try names.alsoNamed(ctx, found.name, hits);
    for (order.items[0..n]) |example| {
        if (ctx.room() < 600) return ctx.out.writeAll("\nthe rest: --limit with a smaller number, or callers\n");
        try print(ctx, example);
    }
}

fn less(ctx: cli.Context, a: Example, b: Example) bool {
    if (a.in_test != b.in_test) return !a.in_test;
    if (a.rank != b.rank) return a.rank < b.rank;
    const la = a.last - a.first;
    const lb = b.last - b.first;
    if (la != lb) return la < lb;
    if (a.file != b.file) return std.mem.lessThan(u8, ctx.index.all[a.file].path, ctx.index.all[b.file].path);
    return a.line < b.line;
}

/// The lines that show the use at `token`.
fn snippet(ctx: cli.Context, fa: *FileAst, token: Ast.TokenIndex, rank: u32) !Example {
    const tree = &fa.tree;
    const file = ctx.index.all[fa.file];
    const line = fa.lineOf(token);
    const within = names.enclosing(file, line);
    var example: Example = .{ .file = fa.file, .first = line, .last = line, .line = line, .within = within, .in_test = names.isTestFile(fa.path) or names.inTest(file, within), .rank = rank };
    const body = fa.bodyAt(token) orelse {
        // A constant of a container: the declaration.
        if (within) |w| {
            example.first = file.outline.decls[w].line;
            example.last = @min(file.outline.decls[w].end_line, example.first + snippet_lines - 1);
            if (line > example.last) {
                example.first = line;
                example.last = line;
            }
        }
        return example;
    };
    const fn_first = fa.lineOf(body.first);
    const fn_last = fa.lineOf(body.last);
    if (fn_last - fn_first < small_fn) {
        example.first = fn_first;
        example.last = fn_last;
        return example;
    }
    // The innermost block's statement that holds it.
    var block: ?types.Range = null;
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        if (tree.blockStatements(&buffer, node) == null) continue;
        const range: types.Range = .{ .node = node, .first = tree.firstToken(node), .last = tree.lastToken(node) };
        if (token <= range.first or token >= range.last) continue;
        if (block == null or range.last - range.first < block.?.last - block.?.first) block = range;
    }
    // In the signature: the signature.
    const inner = block orelse {
        example.first = fn_first;
        example.last = line;
        return example;
    };
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, inner.node).?;
    for (statements, 0..) |statement, i| {
        const first = tree.firstToken(statement);
        const last = tree.lastToken(statement);
        if (token < first or token > last) continue;
        example.first = fa.lineOf(first);
        example.last = fa.lineOf(last);
        // A loop or an `if` around it: its opening lines.
        if (example.last - example.first >= snippet_lines) {
            example.first = @max(example.first, line -| 2);
            example.last = @min(example.last, line + 3);
            break;
        }
        if (i > 0) {
            const before = fa.lineOf(tree.firstToken(statements[i - 1]));
            if (example.first - before <= 3) example.first = before;
        }
        if (i + 1 < statements.len) {
            const after = fa.lineOf(tree.lastToken(statements[i + 1]));
            if (after - example.last <= 3) example.last = after;
        }
        break;
    }
    return example;
}

/// A type nobody names is had from a fn: those of its file that return one.
fn returning(ctx: cli.Context, ref: names.Ref) !void {
    const file = ctx.index.all[ref.file];
    const name = file.outline.decls[ref.decl].name;
    var n: usize = 0;
    for (file.outline.decls, 0..) |decl, i| {
        if (decl.kind != .function or !decl.is_pub or decl.parent == ref.decl) continue;
        const signature = try names.signature(ctx, file, decl);
        if (!std.mem.endsWith(u8, signature, name) or signature.len == name.len) continue;
        if (std.mem.indexOfScalar(u8, " !*?.", signature[signature.len - name.len - 1]) == null) continue;
        n += 1;
        if (n <= 6) try ctx.out.print("{s} {s} {s}:{d}", .{ if (n == 1) "fns that return one:" else ",", try names.qualifiedName(ctx.arena, file, @intCast(i)), file.path, decl.line });
    }
    if (n > 0) try ctx.out.writeByte('\n');
}

/// Where a type of ours or a library's is named, the places that make or call
/// one first. `named` is what the query found, `ref` the type it stands for.
fn typeUses(ctx: cli.Context, r: *Resolver, named: names.Ref, ref: names.Ref, list: *std.ArrayList(Example)) !void {
    const name = ctx.index.all[named.file].outline.decls[named.decl].name;
    const target = r.typeOfDecl(ref.file, ctx.index.all[ref.file].outline.decls[ref.decl]);
    const modules = try calls.modulesOf(ctx, named);
    for (ctx.index.files, 0..) |file, fi| {
        const source = ctx.source(file.path) orelse continue;
        if (std.mem.indexOf(u8, source, name) == null) continue;
        const fa = r.ast(@intCast(fi)) orelse continue;
        const tree = &fa.tree;
        for (1..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const token = switch (tree.nodeTag(node)) {
                .identifier => tree.nodeMainToken(node),
                .field_access => tree.nodeData(node).node_and_token[1],
                else => continue,
            };
            if (!std.mem.eql(u8, tree.tokenSlice(token), name)) continue;
            // `const Tip = tips.Tip;` uses nothing.
            if (fa.bodyAt(token) == null and tree.tokenTag(token + 1) == .semicolon) continue;
            const is_it = blk: {
                if (tree.nodeTag(node) == .field_access) if (r.moduleName(fa, tree.nodeData(node).node_and_token[0])) |module| {
                    for (modules) |m| if (std.mem.eql(u8, m, module)) break :blk true;
                };
                const want = target orelse break :blk false;
                const ty = r.typeExpr(fa, node) orelse break :blk false;
                break :blk ty.file == want.file and ty.node == want.node;
            };
            if (!is_it) continue;
            const first = tree.firstToken(node);
            const before = if (first > 0) tree.tokenTag(first - 1) else .eof;
            const after = tree.tokenTag(token + 1);
            const rank: u32 = if (inSignature(fa, token))
                3
            else if (after == .l_brace and before != .r_paren)
                0
            else if (after == .period and token + 3 < tree.tokens.len and tree.tokenTag(token + 3) == .l_paren)
                0
            else if (before == .colon and after == .equal)
                0
            else
                2;
            try list.append(ctx.arena, try snippet(ctx, fa, token, rank));
        }
    }
}

/// A parameter's or a return type: it shows the least.
fn inSignature(fa: *FileAst, token: Ast.TokenIndex) bool {
    const body = fa.bodyAt(token) orelse return false;
    if (fa.tree.nodeTag(body.node) != .fn_decl) return false;
    return token < fa.tree.firstToken(fa.tree.nodeData(body.node).node_and_node[1]);
}

fn print(ctx: cli.Context, example: Example) !void {
    const file = ctx.index.all[example.file];
    try ctx.out.print("\n{s}:{d}-{d}", .{ file.path, example.first, example.last });
    if (example.within) |w| try ctx.out.print(" {s}", .{try cli.oneLine(ctx.arena, try names.qualifiedName(ctx.arena, file, w), 80)});
    try ctx.out.writeAll(if (example.in_test) " (a test)\n" else "\n");
    var indent: usize = std.math.maxInt(usize);
    for (example.first..example.last + 1) |line| {
        const text = ctx.lineText(file.path, @intCast(line)) orelse continue;
        if (std.mem.indexOfNone(u8, text, " ")) |n| indent = @min(indent, n);
    }
    for (example.first..example.last + 1) |line| {
        const text = ctx.lineText(file.path, @intCast(line)) orelse continue;
        try ctx.out.print("{s}\n", .{text[@min(indent, text.len)..]});
    }
}

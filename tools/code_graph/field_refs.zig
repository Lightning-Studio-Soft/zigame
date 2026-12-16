//! `refs Type.field`: every use of one container's field, through any
//! variable. Each `x.field` (and each `.field = …` in a struct literal) in
//! the files that can see the type is sorted by the type of `x`, worked out
//! from the parse the way a reader would: a parameter's or a local's
//! declared type, `self` and `@This()`, a field's type, what a called fn
//! returns, a capture's operand, a literal's type or the slot it fills (a
//! parameter, a field, a `return`). Where that chain ends at something the
//! parser cannot see (`anytype`, a generic's argument, a package outside
//! the checkout) the use is listed as "maybe", never dropped.
const std = @import("std");
const Ast = std.zig.Ast;
const cli = @import("cli.zig");
const names = @import("names.zig");
const index_mod = @import("index.zig");
const extract = @import("extract.zig");
const types = @import("types.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const none = extract.none;
const FileAst = types.FileAst;
const Resolver = types.Resolver;
const TypeId = types.TypeId;

pub const Target = struct {
    file: u32,
    decl: u32,
    /// Other fields the query's name also matched (the first is used).
    others: usize,
};

/// The field `query` names (`Session.trusted`, `ops.Session.trusted`), or
/// null when it names none: a method, a const, or an enum's member (used as
/// `.member`, so `refs` by name answers it).
pub fn find(ctx: cli.Context, query: []const u8) !?Target {
    var parts: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, query, '.');
    while (split.next()) |part| try parts.append(ctx.arena, part);
    if (parts.items.len < 2) return null;
    const name = parts.items[parts.items.len - 1];
    const quals = parts.items[0 .. parts.items.len - 1];
    var hits: std.ArrayList(names.Hit) = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.decls, 0..) |decl, di| {
            if (decl.kind != .field or !std.mem.eql(u8, decl.name, name)) continue;
            if (!names.qualifiersMatch(file, decl, quals)) continue;
            try hits.append(ctx.arena, .{ .file = @intCast(fi), .decl = @intCast(di), .score = names.score(file, decl) });
        }
    }
    if (hits.items.len == 0) return null;
    std.mem.sort(names.Hit, hits.items, ctx, names.hitLess);
    const best = hits.items[0];
    var r: Resolver = .{ .ctx = ctx };
    const fa = r.ast(best.file) orelse return null;
    const container = fieldContainer(fa, ctx.index.files[best.file].outline.decls[best.decl]) orelse return null;
    if (container != .root and fa.tree.tokenTag(fa.tree.nodeMainToken(container)) == .keyword_enum) return null;
    return .{ .file = best.file, .decl = best.decl, .others = hits.items.len - 1 };
}

/// `decl`: a fn, const or enum value of that name (reached through a type,
/// or called), never the field.
const Kind = enum { sure, maybe, other, decl };
/// A use's kind, and the type it belongs to when that is another one.
const Sorted = struct { Kind, ?TypeId };

const Use = struct {
    file: u32,
    token: TokenIndex,
    line: u32,
    kind: Kind,
    other: ?TypeId = null,
};

pub fn refs(ctx: cli.Context, query: []const u8, target: Target) !void {
    var r: Resolver = .{ .ctx = ctx };
    const target_file = ctx.index.files[target.file];
    const target_decl = target_file.outline.decls[target.decl];
    const target_ast = r.ast(target.file) orelse return;
    const field_node = fieldNode(target_ast, target_decl) orelse return;
    const ty: TypeId = .{ .file = target.file, .node = target_ast.containerAt(target_ast.tree.nodeMainToken(field_node)) };
    // A field that is not a fn pointer is never the callee of `x.f()`.
    const callable = mayBeCalled(&r, target_ast, field_node);
    const type_name = r.typeName(ty);
    const field = target_decl.name;

    const seeing = try canSee(ctx, target.file);
    var searched: usize = 0;
    var uses: std.ArrayList(Use) = .empty;
    var enum_literals: usize = 0;
    for (ctx.index.files, 0..) |file, fi| {
        if (!seeing[fi]) continue;
        searched += 1;
        const source = ctx.source(file.path) orelse continue;
        if (std.mem.indexOf(u8, source, field) == null) continue;
        const fa = r.ast(@intCast(fi)) orelse continue;
        try collect(&r, fa, field, ty, callable, &uses, &enum_literals);
    }
    std.mem.sort(Use, uses.items, {}, struct {
        fn less(_: void, a: Use, b: Use) bool {
            return a.file < b.file or (a.file == b.file and a.token < b.token);
        }
    }.less);

    // Sure and maybe, code and tests; the other types by name.
    var groups: [2][2]std.ArrayList(names.Mention) = .{ .{ .empty, .empty }, .{ .empty, .empty } };
    const OtherCount = struct { name: []const u8, count: usize };
    var others: std.ArrayList(OtherCount) = .empty;
    var other_total: usize = 0;
    var decls: usize = 0;
    for (uses.items) |use| {
        if (use.kind == .decl) {
            decls += 1;
            continue;
        }
        if (use.kind == .other) {
            other_total += 1;
            const other_name = r.typeName(use.other.?);
            for (others.items) |*o| {
                if (std.mem.eql(u8, o.name, other_name)) {
                    o.count += 1;
                    break;
                }
            } else try others.append(ctx.arena, .{ .name = other_name, .count = 1 });
            continue;
        }
        const file = ctx.index.files[use.file];
        const within = names.enclosing(file, use.line);
        const in_test = names.isTestFile(file.path) or names.inTest(file, within);
        try groups[@intFromBool(in_test)][@intFromBool(use.kind == .maybe)].append(ctx.arena, .{ .file = use.file, .line = use.line, .within = within, .in_test = in_test });
    }
    std.mem.sort(OtherCount, others.items, {}, struct {
        fn less(_: void, a: OtherCount, b: OtherCount) bool {
            return a.count > b.count or (a.count == b.count and std.mem.lessThan(u8, a.name, b.name));
        }
    }.less);

    const out = ctx.out;
    const sure_label = try std.fmt.allocPrint(ctx.arena, "{s}'s (the receiver's type is {s})", .{ type_name, type_name });
    const maybe_label = "maybe (the parser cannot tell the receiver's type)";
    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.beginObject();
        try json.objectField("field");
        try json.write(.{ .path = target_file.path, .line = target_decl.line, .type = type_name, .name = field });
        try json.objectField("files_searched");
        try json.write(searched);
        try json.objectField("files_total");
        try json.write(ctx.index.files.len);
        for ([_][]const u8{ "code_sure", "code_maybe", "tests_sure", "tests_maybe" }, 0..) |key, g| {
            const in_test = g >= 2;
            if (in_test and ctx.options.scope == .code) continue;
            if (!in_test and ctx.options.scope == .tests) continue;
            const list = groups[g / 2][g % 2].items;
            try json.objectField(key);
            try json.beginArray();
            for (list[0..@min(list.len, ctx.options.budget(names.hit_budget))]) |m| {
                const file = ctx.index.files[m.file];
                try json.write(.{ .path = file.path, .line = m.line, .within = if (m.within) |w| try names.qualifiedName(ctx.arena, file, w) else null, .code = try ctx.code(file.path, m.line, field) });
            }
            try json.endArray();
        }
        try json.objectField("other_types");
        try json.beginObject();
        for (others.items) |o| {
            try json.objectField(o.name);
            try json.write(o.count);
        }
        try json.endObject();
        try json.objectField("enum_literals");
        try json.write(enum_literals);
        try json.objectField("fns_and_declarations");
        try json.write(decls);
        try json.endObject();
        try out.writeByte('\n');
        return;
    }

    try out.print("refs {s}: the field {s}:{d}  {s}\n", .{ query, target_file.path, target_decl.line, try names.signature(ctx, target_file, target_decl) });
    if (target.others > 0) try out.print("  ({d} more field{s} match {s}; `def {s}` lists them)\n", .{ target.others, names.plural(target.others), query, query });
    const sure_n = groups[0][0].items.len + groups[1][0].items.len;
    const maybe_n = groups[0][1].items.len + groups[1][1].items.len;
    try out.print("  how sure: {s}'s {d} (code {d}, tests {d}), by the receiver's type; maybe {d}; left out: another type's {d}, enum literals {d}, fns and declarations {d}\n", .{ type_name, sure_n, groups[0][0].items.len, groups[1][0].items.len, maybe_n, other_total, enum_literals, decls });

    const order = [_]struct { usize, usize, []const u8, []const u8 }{
        .{ 0, 0, "code", sure_label },
        .{ 0, 1, "code", maybe_label },
        .{ 1, 0, "tests", sure_label },
        .{ 1, 1, "tests", maybe_label },
    };
    const inScope = struct {
        fn f(scope: @TypeOf(ctx.options.scope), in_test: usize) bool {
            return !((in_test == 1 and scope == .code) or (in_test == 0 and scope == .tests));
        }
    }.f;
    // The maybes are the ones to check by hand, so a cut keeps lines for
    // them: up to half the lines stay free for the maybe groups below.
    var maybe_left: usize = 0;
    for (order) |g| {
        if (g[1] == 1 and inScope(ctx.options.scope, g[0])) maybe_left += groups[g[0]][1].items.len;
    }
    var budget = ctx.options.budget(names.hit_budget);
    var shown: usize = 0;
    var listed: usize = 0;
    for (order) |g| {
        const list = groups[g[0]][g[1]].items;
        if (list.len == 0 or !inScope(ctx.options.scope, g[0])) continue;
        listed += list.len;
        if (g[1] == 1) maybe_left -= list.len;
        const reserve = @min(maybe_left, budget / 2);
        var group_budget = budget - reserve;
        if (group_budget == 0) continue;
        try out.print("{s}, {s}:\n", .{ g[2], g[3] });
        shown += try names.printHits(ctx, list, field, &group_budget);
        budget = group_budget + reserve;
    }
    try out.writeAll("left out, another type's: ");
    if (others.items.len == 0) try out.writeAll("none");
    const others_shown = @min(others.items.len, if (ctx.options.all) others.items.len else 6);
    for (others.items[0..others_shown], 0..) |o, i| try out.print("{s}{s}.{s} {d}", .{ if (i == 0) "" else ", ", o.name, field, o.count });
    if (others.items.len > others_shown) try out.print(", +{d} types", .{others.items.len - others_shown});
    if (enum_literals > 0) try out.print("; enum literals `.{s}` {d}", .{ field, enum_literals });
    if (decls > 0) try out.print("; fns and declarations named `{s}` {d}", .{ field, decls });
    try out.writeByte('\n');

    const scope: []const u8 = switch (ctx.options.scope) {
        .both => "",
        .code => " outside tests",
        .tests => " in tests",
    };
    try out.print("complete: every `.{s}`{s} in the {s} .zig files that can see {s} (of {s}) is counted above", .{
        field,                                             scope, try cli.thousands(ctx.arena, searched), target_file.path,
        try cli.thousands(ctx.arena, ctx.index.files.len),
    });
    if (shown < listed) try out.print("; {d} above, {d} held back (--all)", .{ shown, listed - shown });
    try out.writeByte('\n');
    try out.print("cannot include: `@field(x, \"{s}\")` and other strings, a field made at comptime, and `anytype` code in a file that cannot see {s}\n", .{ field, type_name });
}

/// Per file: can it reach `target` through `@import` (a relative path, or a
/// module build.zig makes from a file of this checkout)?
pub fn canSee(ctx: cli.Context, target: u32) ![]bool {
    const n = ctx.index.files.len;
    const importers = try ctx.arena.alloc(std.ArrayList(u32), n);
    for (importers) |*list| list.* = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        for (file.targets, file.outline.imports) |t, import| {
            if (t != none) {
                try importers[t].append(ctx.arena, @intCast(fi));
                continue;
            }
            for (ctx.mods) |m| {
                if (!std.mem.eql(u8, m.name, import.path)) continue;
                const root = ctx.index.find(m.path) orelse continue;
                try importers[root].append(ctx.arena, @intCast(fi));
            }
        }
    }
    const seen = try ctx.arena.alloc(bool, n);
    @memset(seen, false);
    var queue: std.ArrayList(u32) = .empty;
    try queue.append(ctx.arena, target);
    seen[target] = true;
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        for (importers[queue.items[head]].items) |from| {
            if (seen[from]) continue;
            seen[from] = true;
            try queue.append(ctx.arena, from);
        }
    }
    return seen;
}

/// The container a field decl sits in: its node, or `.root` for a file's
/// own fields.
fn fieldContainer(fa: *FileAst, decl: extract.Decl) ?Node.Index {
    const node = fieldNode(fa, decl) orelse return null;
    return fa.containerAt(fa.tree.nodeMainToken(node));
}

/// Could a field's type be a fn or a pointer to one, so `x.f()` calls it?
/// No when it is a container (a struct cannot be called) or made only of
/// primitives (`bool`, `?u32`, `[]const u8`); yes when unsure.
fn mayBeCalled(r: *Resolver, fa: *FileAst, field_node: Node.Index) bool {
    const tree = &fa.tree;
    const field = tree.fullContainerField(field_node) orelse return true;
    const type_expr = field.ast.type_expr.unwrap() orelse return true;
    const first = tree.firstToken(type_expr);
    const last = tree.lastToken(type_expr);
    for (first..last + 1) |token| {
        if (tree.tokenTag(@intCast(token)) == .keyword_fn) return true;
    }
    if (r.typeExpr(fa, type_expr) != null) return false;
    for (first..last + 1) |token| {
        if (tree.tokenTag(@intCast(token)) == .identifier and !std.zig.isPrimitive(tree.tokenSlice(@intCast(token)))) return true;
    }
    return false;
}

/// A field decl's node.
fn fieldNode(fa: *FileAst, decl: extract.Decl) ?Node.Index {
    const tree = &fa.tree;
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var field = tree.fullContainerField(node) orelse continue;
        field.convertToNonTupleLike(tree);
        if (field.ast.tuple_like) continue;
        const token = field.ast.main_token;
        if (!std.mem.eql(u8, tree.tokenSlice(token), decl.name)) continue;
        if (fa.lineOf(token) != decl.line) continue;
        return node;
    }
    return null;
}

/// Every `x.field` and `.field = …` in one file, sorted.
fn collect(r: *Resolver, fa: *FileAst, field: []const u8, target: TypeId, callable: bool, uses: *std.ArrayList(Use), enum_literals: *usize) !void {
    const tree = &fa.tree;
    // `x.field(…)`: a call, so a fn when the field cannot be called.
    var callees: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
    if (!callable) for (1..tree.nodes.len) |i| {
        var call_buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&call_buffer, @fromBackingInt(@intCast(i))) orelse continue;
        if (tree.nodeTag(call.ast.fn_expr) == .field_access) try callees.put(r.ctx.arena, call.ast.fn_expr, {});
    };
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .field_access => {
                const lhs, const name_token = tree.nodeData(node).node_and_token;
                if (!std.mem.eql(u8, tree.tokenSlice(name_token), field)) continue;
                var result: Sorted = .{ .maybe, null };
                if (callees.contains(node)) {
                    result = .{ .decl, null };
                } else if (r.typeOf(fa, lhs)) |v| {
                    // Through a type: a declaration or an enum value, never a field.
                    result = if (v.is_type) .{ .decl, null } else sort(r, v.ty, target, field);
                }
                const kind, const other = result;
                try uses.append(r.ctx.arena, .{ .file = fa.file, .token = name_token, .line = fa.lineOf(name_token), .kind = kind, .other = other });
            },
            .enum_literal => {
                if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), field)) enum_literals.* += 1;
            },
            else => {
                var buffer: [2]Node.Index = undefined;
                const init = tree.fullStructInit(&buffer, node) orelse continue;
                for (init.ast.fields) |value| {
                    const first = tree.firstToken(value);
                    if (first < 3 or tree.tokenTag(first - 1) != .equal or tree.tokenTag(first - 3) != .period) continue;
                    const name_token = first - 2;
                    if (!std.mem.eql(u8, tree.tokenSlice(name_token), field)) continue;
                    const result: Sorted = if (r.initType(fa, node)) |t| sort(r, t, target, field) else .{ .maybe, null };
                    const kind, const other = result;
                    try uses.append(r.ctx.arena, .{ .file = fa.file, .token = name_token, .line = fa.lineOf(name_token), .kind = kind, .other = other });
                }
            },
        }
    }
}

/// Sure when it is the target; another type's when that type has a
/// field of the name, a declaration when its member of that name is a fn
/// or a const; else the parser took a wrong turn: maybe.
fn sort(r: *Resolver, found: TypeId, target: TypeId, field: []const u8) Sorted {
    if (found.file == target.file and found.node == target.node) return .{ .sure, null };
    const fa = r.ast(found.file) orelse return .{ .maybe, null };
    const member_node = r.memberDecl(fa, found.node, field) orelse return .{ .maybe, null };
    if (fa.tree.fullContainerField(member_node) == null) return .{ .decl, null };
    return .{ .other, found };
}

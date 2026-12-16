//! `callers <fn>`, `calls <fn>` and `refs Type.method`: a fn's uses by what
//! each names, not by its spelling. A use is followed the way the compiler
//! would: the receiver's type, an alias (`pub const advance =
//! tick_ops.advance`), another name for it, a decl literal (`.init(gpa)`).
//! Where the parse cannot tell the receiver's type the use is "maybe", never
//! dropped; another fn of that name is counted and left out.
const std = @import("std");
const Ast = std.zig.Ast;
const cli = @import("cli.zig");
const extract = @import("extract.zig");
const field_refs = @import("field_refs.zig");
const lookup = @import("lookup.zig");
const names = @import("names.zig");
const types = @import("types.zig");
const FileAst = types.FileAst;
const FnRef = types.FnRef;
const Resolver = types.Resolver;
const Node = Ast.Node;
const none = extract.none;

const Query = enum { callers, refs };

pub const Use = struct {
    file: u32,
    token: Ast.TokenIndex,
    line: u32,
    within: ?u32,
    in_test: bool,
    sure: bool,
    form: enum { call, value, alias },
    count: u32 = 1,
};

/// The fn a query names, its aliases followed.
pub const Target = struct {
    found: lookup.Found,
    hits: []names.Hit,
    ref: names.Ref,
    /// Null for a C header's: it is known by its library and name.
    node: ?FnRef,
};

/// Is `query` a fn of a type or a file (`Session.advance`)? `refs` then goes
/// by type; a bare name it looks up by name.
pub fn namesFn(ctx: cli.Context, query: []const u8) !bool {
    const found = try lookup.find(ctx, query);
    const hits = if (found.own.len > 0) found.own else found.library;
    if (hits.len == 0 or std.mem.indexOfScalar(u8, found.name, '.') == null) return false;
    return follow(ctx, hits[0]) != null;
}

pub fn callers(ctx: cli.Context, query: []const u8) !void {
    return uses(ctx, query, .callers);
}

pub fn refs(ctx: cli.Context, query: []const u8) !void {
    return uses(ctx, query, .refs);
}

fn follow(ctx: cli.Context, hit: names.Hit) ?names.Ref {
    const at: names.Ref = .{ .file = hit.file, .decl = hit.decl };
    const decl = ctx.index.all[hit.file].outline.decls[hit.decl];
    const end = if (decl.kind == .function) at else names.resolveAlias(ctx, at) orelse return null;
    return if (ctx.index.all[end.file].outline.decls[end.decl].kind == .function) end else null;
}

/// Finds it, or says why not.
pub fn target(ctx: cli.Context, r: *Resolver, verb: []const u8, query: []const u8) !?Target {
    const found = try lookup.find(ctx, query);
    const hits = if (found.own.len > 0) found.own else found.library;
    if (hits.len == 0) {
        try ctx.out.print("{s} {s}: nothing declared with that name", .{ verb, query });
        try names.nearest(ctx, query[if (std.mem.lastIndexOfScalar(u8, query, '.')) |dot| dot + 1 else 0..]);
        return null;
    }
    // The likeliest one that is a fn.
    for (hits) |hit| {
        const ref = follow(ctx, hit) orelse continue;
        if (!std.mem.endsWith(u8, ctx.index.all[ref.file].path, ".zig")) return .{ .found = found, .hits = hits, .ref = ref, .node = null };
        const fa = r.ast(ref.file) orelse continue;
        const node = fnNode(r, fa, ctx.index.all[ref.file].outline.decls[ref.decl]) orelse continue;
        return .{ .found = found, .hits = hits, .ref = ref, .node = .{ .fa = fa, .node = node } };
    }
    const file = ctx.index.all[hits[0].file];
    const decl = file.outline.decls[hits[0].decl];
    const what = switch (decl.kind) {
        .field => "a field",
        .type => "a type",
        .test_named, .test_unnamed, .decltest => "a test",
        else => "a value",
    };
    try ctx.out.print("{s} {s}: {s}:{d} is {s}, not a fn", .{ verb, query, file.path, decl.line, what });
    if (!decl.kind.isTest()) try ctx.out.print("; `refs {s}` lists its uses", .{query});
    try ctx.out.writeByte('\n');
    return null;
}

/// A declared fn's node, as `Resolver` names it.
fn fnNode(r: *Resolver, fa: *FileAst, decl: extract.Decl) ?Node.Index {
    const tree = &fa.tree;
    for (0..tree.tokens.len) |i| {
        const token: Ast.TokenIndex = @intCast(i);
        if (tree.tokenStart(token) < decl.sig_start or tree.tokenTag(token) != .keyword_fn) continue;
        if (tree.tokenStart(token) > decl.sig_end) return null;
        return r.memberDecl(fa, fa.containerAt(token), decl.name);
    }
    return null;
}

/// What a mention of the name means.
const Meaning = union(enum) {
    it,
    /// Another fn, or a field: `Drawer.advance`.
    other: []const u8,
    /// A local of that name, an enum's value.
    local,
    unknown,
};

const Collector = struct {
    ctx: cli.Context,
    r: *Resolver,
    target: ?FnRef,
    /// What `@import` calls the file the fn is declared at the top of, when
    /// it is a module's root (the browser build's own `wgpu`) or a C header.
    modules: []const []const u8,
    uses: std.ArrayList(Use) = .empty,
    others: std.StringArrayHashMapUnmanaged(usize) = .empty,

    fn file(c: *Collector, index: u32, wanted: []const []const u8) !void {
        const ctx = c.ctx;
        const fa = c.r.ast(index) orelse return;
        const tree = &fa.tree;
        // The callee of each call, and the call.
        var callees: std.AutoHashMapUnmanaged(Node.Index, Node.Index) = .empty;
        for (1..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            try callees.put(ctx.arena, call.ast.fn_expr, node);
        }
        for (1..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const token = switch (tree.nodeTag(node)) {
                .identifier, .enum_literal => tree.nodeMainToken(node),
                .field_access => tree.nodeData(node).node_and_token[1],
                else => continue,
            };
            const name = tree.tokenSlice(token);
            for (wanted) |w| {
                if (std.mem.eql(u8, name, w)) break;
            } else continue;
            const call = callees.get(node);
            const means = try c.meaning(fa, node, name, call);
            switch (means) {
                .it, .unknown => {},
                .local => continue,
                .other => |other| {
                    const entry = try c.others.getOrPutValue(ctx.arena, other, 0);
                    entry.value_ptr.* += 1;
                    continue;
                },
            }
            const line = fa.lineOf(token);
            const within = names.enclosing(ctx.index.all[index], line);
            const in_test = names.isTestFile(fa.path) or names.inTest(ctx.index.all[index], within);
            const form: @FieldType(Use, "form") = if (call != null) .call else if (c.isAlias(fa, node)) .alias else .value;
            try c.uses.append(ctx.arena, .{ .file = index, .token = token, .line = line, .within = within, .in_test = in_test, .sure = means == .it, .form = form });
        }
    }

    fn meaning(c: *Collector, fa: *FileAst, node: Node.Index, name: []const u8, call: ?Node.Index) !Meaning {
        const r = c.r;
        const tree = &fa.tree;
        switch (tree.nodeTag(node)) {
            .identifier => {
                const token = tree.nodeMainToken(node);
                if (local(fa, name, token)) |found| {
                    // `const advance = tick_ops.advance;` in a fn.
                    const decl = found.decl orelse return .local;
                    const init = (tree.fullVarDecl(decl) orelse return .local).ast.init_node.unwrap() orelse return .local;
                    return c.compare(r.resolveFn(fa, init) orelse return .local);
                }
                const decl = r.scopeDecl(fa, name, token) orelse return .local;
                if (r.fnOfDecl(fa, decl)) |f| return c.compare(f);
                return if (call != null) .unknown else .local;
            },
            .field_access => {
                if (r.moduleName(fa, tree.nodeData(node).node_and_token[0])) |module| {
                    for (c.modules) |m| if (std.mem.eql(u8, m, module)) return .it;
                }
                if (r.resolveFn(fa, node)) |f| return c.compare(f);
                const base = r.typeOf(fa, tree.nodeData(node).node_and_token[0]) orelse return .unknown;
                const base_fa = r.ast(base.ty.file) orelse return .unknown;
                const member = r.memberDecl(base_fa, base.ty.node, name) orelse return .unknown;
                // A fn pointer by that name, or a value.
                if (base_fa.tree.fullContainerField(member) == null and call != null) return .unknown;
                return .{ .other = try std.fmt.allocPrint(c.ctx.arena, "{s}.{s}", .{ r.typeName(base.ty), name }) };
            },
            else => {
                // `const s: Session = .init(gpa);`
                const literal_call = call orelse return .local;
                const ty = r.slotType(fa, literal_call) orelse return .unknown;
                const base_fa = r.ast(ty.file) orelse return .unknown;
                const member = r.memberDecl(base_fa, ty.node, name) orelse return .unknown;
                return c.compare(r.fnOfDecl(base_fa, member) orelse return .unknown);
            },
        }
    }

    fn compare(c: *Collector, f: FnRef) !Meaning {
        if (c.target) |t| if (f.fa.file == t.fa.file and f.node == t.node) return .it;
        return .{ .other = try fnName(c.ctx, f) };
    }

    /// `const step = tick_ops.advance;`: another name for it, searched too.
    fn isAlias(c: *Collector, fa: *FileAst, node: Node.Index) bool {
        const parents = c.r.parentsOf(fa) orelse return false;
        switch (parents.get(node) orelse return false) {
            .var_decl => |decl_node| {
                const decl = fa.tree.fullVarDecl(decl_node) orelse return false;
                return decl.ast.type_node == .none and fa.bodyAt(fa.tree.nodeMainToken(decl_node)) == null;
            },
            else => return false,
        }
    }
};

/// A parameter, a local or a capture called `name` where `token` is.
fn local(fa: *FileAst, name: []const u8, token: Ast.TokenIndex) ?struct { decl: ?Node.Index = null } {
    const tree = &fa.tree;
    const body = fa.bodyAt(token) orelse return null;
    if (tree.nodeTag(body.node) == .fn_decl) {
        var buffer: [1]Node.Index = undefined;
        if (tree.fullFnProto(&buffer, body.node)) |proto| {
            var it = proto.iterate(tree);
            while (it.next()) |param| if (param.name_token) |t| if (std.mem.eql(u8, tree.tokenSlice(t), name)) return .{};
        }
    }
    for (fa.captures) |capture| {
        if (capture.token > body.first and capture.token < token and std.mem.eql(u8, tree.tokenSlice(capture.token), name)) return .{};
    }
    var decl: ?Node.Index = null;
    for (fa.var_decls) |entry| {
        if (entry[1] <= body.first or entry[1] >= token or !std.mem.eql(u8, tree.tokenSlice(entry[1]), name)) continue;
        // A container inside the fn declares its own names.
        if (fa.containerAt(entry[1]) == fa.containerAt(body.first + 1)) decl = @fromBackingInt(@intCast(entry[0]));
    }
    return if (decl) |d| .{ .decl = d } else null;
}

/// `Drawer.advance`, `host.run` for a file's own fn, a library's name first.
fn fnName(ctx: cli.Context, f: FnRef) ![]const u8 {
    const tree = &f.fa.tree;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, f.node) orelse return "?";
    const token = proto.name_token orelse return "?";
    const file = ctx.index.all[f.fa.file];
    const decl = names.enclosing(file, f.fa.lineOf(token)) orelse return tree.tokenSlice(token);
    const name = try names.qualifiedName(ctx.arena, file, decl);
    if (ctx.index.libraryOf(f.fa.file)) |library| return std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ library.names[0], name });
    if (std.mem.indexOfScalar(u8, name, '.') != null) return name;
    return std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ std.fs.path.stem(file.path), name });
}

pub fn modulesOf(ctx: cli.Context, ref: names.Ref) ![]const []const u8 {
    const file = ctx.index.all[ref.file];
    if (file.outline.decls[ref.decl].parent != none) return &.{};
    if (ctx.index.libraryOf(ref.file)) |library| {
        return if (std.mem.endsWith(u8, file.path, ".zig")) &.{} else library.names;
    }
    var list: std.ArrayList([]const u8) = .empty;
    for (ctx.mods) |m| if (std.mem.eql(u8, m.path, file.path)) try list.append(ctx.arena, m.name);
    return list.items;
}

/// The fn's own name, then every other one a file of ours gives it.
fn otherNames(ctx: cli.Context, ref: names.Ref) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(ctx.arena, ctx.index.all[ref.file].outline.decls[ref.decl].name);
    var at: usize = 0;
    while (at < list.items.len) : (at += 1) {
        const name = list.items[at];
        for (ctx.index.files, 0..) |file, fi| {
            for (file.outline.decls, 0..) |decl, di| {
                if (decl.kind == .function or decl.kind == .import or decl.alias_end <= decl.alias_start) continue;
                const source = ctx.source(file.path) orelse break;
                if (decl.alias_end > source.len) break;
                const alias = source[decl.alias_start..decl.alias_end];
                if (!std.mem.endsWith(u8, alias, name)) continue;
                if (alias.len > name.len and alias[alias.len - name.len - 1] != '.') continue;
                const known = for (list.items) |n| {
                    if (std.mem.eql(u8, n, decl.name)) break true;
                } else false;
                if (known) continue;
                const end = names.resolveAlias(ctx, .{ .file = @intCast(fi), .decl = @intCast(di) }) orelse continue;
                if (end.file == ref.file and end.decl == ref.decl) try list.append(ctx.arena, decl.name);
            }
        }
    }
    return list.items;
}

pub const Used = struct {
    list: []const Use,
    /// Another fn or field of that name, and how often.
    others: std.StringArrayHashMapUnmanaged(usize),
    /// The names searched: its own first.
    names: []const []const u8,
    searched: usize,
};

/// Every use of the fn in our files, in order.
pub fn collect(ctx: cli.Context, r: *Resolver, t: Target) !Used {
    const seeing = if (t.ref.file >= ctx.index.files.len) null else try field_refs.canSee(ctx, t.ref.file);
    const wanted = try otherNames(ctx, t.ref);
    var c: Collector = .{ .ctx = ctx, .r = r, .target = t.node, .modules = try modulesOf(ctx, t.ref) };
    var searched: usize = 0;
    for (ctx.index.files, 0..) |f, fi| {
        if (seeing) |s| if (!s[fi]) continue;
        searched += 1;
        const source = ctx.source(f.path) orelse continue;
        for (wanted) |name| {
            if (std.mem.indexOf(u8, source, name) != null) break;
        } else continue;
        try c.file(@intCast(fi), wanted);
    }
    return .{ .list = c.uses.items, .others = c.others, .names = wanted, .searched = searched };
}

fn uses(ctx: cli.Context, query: []const u8, kind: Query) !void {
    const verb = @tagName(kind);
    var r: Resolver = .{ .ctx = ctx };
    const t = try target(ctx, &r, verb, query) orelse return;
    const file = ctx.index.all[t.ref.file];
    const decl = file.outline.decls[t.ref.decl];
    const in_library = t.ref.file >= ctx.index.files.len;
    var used = try collect(ctx, &r, t);
    const wanted = used.names;
    const searched = used.searched;

    // Code then tests, sure then maybe; for `callers` one line a calling fn,
    // and what is not a call apart.
    var groups: [2][2]std.ArrayList(Use) = .{ .{ .empty, .empty }, .{ .empty, .empty } };
    var passed: std.ArrayList(Use) = .empty;
    for (used.list) |use| {
        if (kind == .callers and use.form != .call) {
            // A member of that name nobody calls is no caller.
            if (use.sure and use.form == .value) try passed.append(ctx.arena, use);
            continue;
        }
        const group = &groups[@intFromBool(use.in_test)][@intFromBool(!use.sure)];
        if (kind == .callers) for (group.items) |*seen| {
            if (seen.file == use.file and seen.within == use.within) {
                seen.count += 1;
                break;
            }
        } else try group.append(ctx.arena, use) else try group.append(ctx.arena, use);
    }
    if (ctx.options.json) return json(ctx, verb, query, t, groups, searched);

    const out = ctx.out;
    const code_sure = groups[0][0].items;
    const code_maybe = groups[0][1].items;
    const test_lines = groups[1][0].items.len + groups[1][1].items.len;
    const what = try std.fmt.allocPrint(ctx.arena, "{s}:{d} {s}", .{ file.path, decl.line, try names.qualifiedName(ctx.arena, file, t.ref.decl) });
    switch (kind) {
        .callers => {
            try out.print("callers {s}: ", .{query});
            if (code_sure.len == 0) try out.print("nothing calls {s}{s}", .{ what, if (test_lines > 0) " outside tests" else "" }) else {
                try out.print("{d} fn{s} call{s} {s}", .{ code_sure.len, names.plural(code_sure.len), if (code_sure.len == 1) "s" else "", what });
            }
            if (code_maybe.len > 0) try out.print(", {d} may", .{code_maybe.len});
        },
        .refs => {
            const sure = code_sure.len + groups[1][0].items.len;
            const maybe = code_maybe.len + groups[1][1].items.len;
            try out.print("refs {s}: the fn {s}, {d} mention{s}", .{ query, what, sure, names.plural(sure) });
            if (maybe > 0) try out.print(", {d} maybe", .{maybe});
        },
    }
    try out.writeByte('\n');
    if (t.hits.len > 1) try names.alsoNamed(ctx, t.found.name, t.hits);

    var budget = ctx.options.budget(names.hit_budget);
    var shown: usize = 0;
    var listed: usize = 0;
    const show_tests = ctx.options.scope == .tests or (kind == .refs and ctx.options.scope == .both);
    if (ctx.options.scope != .tests) {
        listed += code_sure.len + code_maybe.len;
        // The maybes are the ones to check by hand: they keep some lines.
        const reserve = @min(code_maybe.len, budget / 2);
        var sure_budget = budget - reserve;
        shown += try rows(ctx, code_sure, &sure_budget);
        budget = sure_budget + reserve;
        if (code_maybe.len > 0 and budget > 0) {
            try out.writeAll("maybe (the parser cannot tell the receiver's type):\n");
            shown += try rows(ctx, code_maybe, &budget);
        }
    }
    if (show_tests) {
        for ([_][]const Use{ groups[1][0].items, groups[1][1].items }, [_][]const u8{ "tests", "tests, maybe" }) |list, label| {
            listed += list.len;
            if (list.len == 0 or budget == 0) continue;
            try out.print("{s}:\n", .{label});
            shown += try rows(ctx, list, &budget);
        }
    } else if (test_lines > 0) {
        try inTests(ctx, groups[1]);
    }
    for (passed.items, 0..) |use, i| {
        if (use.in_test and !show_tests) continue;
        if (i >= 6 and !ctx.options.all) {
            try out.print("passed on, not called: {d} more (`refs {s}`)\n", .{ passed.items.len - i, query });
            break;
        }
        try out.writeAll("passed on, not called: ");
        try row(ctx, use);
    }
    if (used.others.count() > 0) {
        const Sort = struct {
            values: []const usize,
            pub fn lessThan(s: @This(), a: usize, b: usize) bool {
                return s.values[a] > s.values[b];
            }
        };
        used.others.sort(Sort{ .values = used.others.values() });
        const n = if (ctx.options.all) used.others.count() else @min(used.others.count(), 6);
        try out.writeAll("left out, another of that name: ");
        for (used.others.keys()[0..n], used.others.values()[0..n], 0..) |name, count, i| try out.print("{s}{s} {d}", .{ if (i == 0) "" else ", ", name, count });
        if (n < used.others.count()) try out.print(", +{d} more", .{used.others.count() - n});
        try out.writeByte('\n');
    }
    try out.print("complete: every {s} by that name", .{if (kind == .callers) "call" else "use"});
    for (wanted[1..], 1..) |name, i| try out.print("{s}{s}", .{ if (i == 1) ", and by " else ", ", name });
    if (wanted.len > 1) try out.writeByte(',');
    if (in_library) {
        try out.print(" in our {s} files", .{try cli.thousands(ctx.arena, searched)});
    } else {
        try out.print(" in the {s} files that can see {s} (of {s})", .{ try cli.thousands(ctx.arena, searched), file.path, try cli.thousands(ctx.arena, ctx.index.files.len) });
    }
    if (shown < listed) try out.print("; {d} above, {d} held back (--all)", .{ shown, listed - shown });
    try out.writeByte('\n');
}

fn rows(ctx: cli.Context, list: []const Use, budget: *usize) !usize {
    const n = @min(list.len, budget.*);
    for (list[0..n]) |use| {
        try ctx.out.writeAll("  ");
        try row(ctx, use);
    }
    budget.* -= n;
    return n;
}

fn row(ctx: cli.Context, use: Use) !void {
    const file = ctx.index.all[use.file];
    try ctx.out.print("{s}:{d} ", .{ file.path, use.line });
    if (use.within) |w| try ctx.out.writeAll(try cli.oneLine(ctx.arena, try names.qualifiedName(ctx.arena, file, w), 80));
    if (use.count > 1) try ctx.out.print(" x{d}", .{use.count});
    try ctx.out.print(": {s}\n", .{try ctx.code(file.path, use.line, null)});
}

/// `tests: 120 calls in 33 files: src/a_tests.zig 12, …`
fn inTests(ctx: cli.Context, groups: [2]std.ArrayList(Use)) !void {
    var files: std.AutoArrayHashMapUnmanaged(u32, usize) = .empty;
    var total: usize = 0;
    for (groups) |group| for (group.items) |use| {
        const entry = try files.getOrPutValue(ctx.arena, use.file, 0);
        entry.value_ptr.* += use.count;
        total += use.count;
    };
    const Sort = struct {
        values: []const usize,
        pub fn lessThan(s: @This(), a: usize, b: usize) bool {
            return s.values[a] > s.values[b];
        }
    };
    files.sort(Sort{ .values = files.values() });
    try ctx.out.print("tests: {d} call{s} in {d} file{s}: ", .{ total, names.plural(total), files.count(), names.plural(files.count()) });
    const n = @min(files.count(), 3);
    for (files.keys()[0..n], files.values()[0..n], 0..) |fi, count, i| try ctx.out.print("{s}{s} {d}", .{ if (i == 0) "" else ", ", ctx.index.all[fi].path, count });
    if (n < files.count()) try ctx.out.writeAll(", …");
    try ctx.out.writeAll(" (--tests lists them)\n");
}

fn json(ctx: cli.Context, verb: []const u8, query: []const u8, t: Target, groups: [2][2]std.ArrayList(Use), searched: usize) !void {
    var w: std.json.Stringify = .{ .writer = ctx.out };
    const file = ctx.index.all[t.ref.file];
    try w.beginObject();
    try w.objectField(verb);
    try w.write(query);
    try w.objectField("fn");
    try w.write(.{ .path = file.path, .line = file.outline.decls[t.ref.decl].line, .name = try names.qualifiedName(ctx.arena, file, t.ref.decl) });
    try w.objectField("files_searched");
    try w.write(searched);
    for ([_][]const u8{ "code_sure", "code_maybe", "tests_sure", "tests_maybe" }, 0..) |key, g| {
        if (g >= 2 and ctx.options.scope == .code) continue;
        if (g < 2 and ctx.options.scope == .tests) continue;
        const list = groups[g / 2][g % 2].items;
        try w.objectField(key);
        try w.beginArray();
        for (list[0..@min(list.len, ctx.options.budget(names.hit_budget))]) |use| {
            const from = ctx.index.all[use.file];
            try w.write(.{ .path = from.path, .line = use.line, .within = if (use.within) |i| try names.qualifiedName(ctx.arena, from, i) else null, .count = use.count, .code = try ctx.code(from.path, use.line, null) });
        }
        try w.endArray();
    }
    try w.endObject();
    try ctx.out.writeByte('\n');
}

/// One level: each fn the body calls, in the order it first does.
pub fn calls(ctx: cli.Context, query: []const u8) !void {
    var r: Resolver = .{ .ctx = ctx };
    const t = try target(ctx, &r, "calls", query) orelse return;
    const file = ctx.index.all[t.ref.file];
    const decl = file.outline.decls[t.ref.decl];
    const node_ref = t.node orelse return ctx.out.print("calls {s}: {s}:{d} is a C header's; its body is not here\n", .{ query, file.path, decl.line });
    const fa = node_ref.fa;
    const tree = &fa.tree;
    const Callee = struct {
        f: ?FnRef,
        text: []const u8,
        /// `wgpu.wgpuDeviceCreateBuffer`: a C library's, known by its name.
        header: bool,
        lines: std.ArrayList(u32) = .empty,

        fn known(callee: @This()) bool {
            return callee.f != null or callee.header;
        }
    };
    var callees: std.ArrayList(Callee) = .empty;
    const first = tree.firstToken(node_ref.node);
    const last = tree.lastToken(node_ref.node);

    const Call = struct { token: Ast.TokenIndex, node: Node.Index, fn_expr: Node.Index };
    var found: std.ArrayList(Call) = .empty;
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const token = tree.lastToken(call.ast.fn_expr);
        if (token < first or token > last) continue;
        try found.append(ctx.arena, .{ .token = token, .node = node, .fn_expr = call.ast.fn_expr });
    }
    std.mem.sort(Call, found.items, {}, struct {
        fn less(_: void, a: Call, b: Call) bool {
            return a.token < b.token;
        }
    }.less);
    for (found.items) |call| {
        const f: ?FnRef = if (tree.nodeTag(call.fn_expr) == .enum_literal) blk: {
            const ty = r.slotType(fa, call.node) orelse break :blk null;
            const base = r.ast(ty.file) orelse break :blk null;
            const member = r.memberDecl(base, ty.node, tree.tokenSlice(call.token)) orelse break :blk null;
            break :blk r.fnOfDecl(base, member);
        } else r.resolveFn(fa, call.fn_expr);
        const text = try cli.oneLine(ctx.arena, tree.getNodeSource(call.fn_expr), 60);
        const line = fa.lineOf(call.token);
        const callee = for (callees.items) |*seen| {
            if (f) |x| {
                if (seen.f) |y| if (x.fa.file == y.fa.file and x.node == y.node) break seen;
            } else if (seen.f == null and std.mem.eql(u8, seen.text, text)) break seen;
        } else blk: {
            const header = f == null and tree.nodeTag(call.fn_expr) == .field_access and isHeader(ctx, r.moduleName(fa, tree.nodeData(call.fn_expr).node_and_token[0]));
            try callees.append(ctx.arena, .{ .f = f, .text = text, .header = header });
            break :blk &callees.items[callees.items.len - 1];
        };
        if (callee.lines.items.len == 0 or callee.lines.getLast() != line) try callee.lines.append(ctx.arena, line);
    }

    const out = ctx.out;
    var fns: usize = 0;
    for (callees.items) |callee| fns += @intFromBool(callee.known());
    try out.print("calls {s}: {s}:{d}-{d} {s} ", .{ query, file.path, decl.line, decl.end_line, try names.qualifiedName(ctx.arena, file, t.ref.decl) });
    if (callees.items.len == 0) {
        return out.print("calls nothing{s}\n", .{if (tree.nodeTag(node_ref.node) == .fn_decl) "" else " here: it has no body"});
    }
    try out.print("calls {d} fn{s}\n", .{ fns, names.plural(fns) });
    if (t.hits.len > 1) try names.alsoNamed(ctx, t.found.name, t.hits);
    var left = ctx.options.budget(names.hit_budget);
    var held: usize = 0;
    for (callees.items) |callee| {
        const f = callee.f orelse continue;
        if (f.fa.file >= ctx.index.files.len) continue;
        if (left == 0) {
            held += 1;
            continue;
        }
        left -= 1;
        const from = ctx.index.all[f.fa.file];
        const line = f.fa.lineOf(f.fa.tree.nodeMainToken(f.node));
        try out.print("  {s}:{d} ", .{ from.path, line });
        if (names.enclosing(from, line)) |i| {
            const callee_decl = from.outline.decls[i];
            if (callee_decl.parent != none) try out.print("{s}: ", .{try names.qualifiedName(ctx.arena, from, callee_decl.parent)});
            try out.writeAll(try cli.oneLine(ctx.arena, try names.signature(ctx, from, callee_decl), 160));
        } else try out.writeAll(callee.text);
        try out.writeAll(" — line ");
        try lineList(out, callee.lines.items);
        try out.writeByte('\n');
    }
    for ([_]bool{ true, false }, [_][]const u8{ "libraries: ", "cannot follow (a fn pointer, `anytype` or a generic): " }) |library, label| {
        var any = false;
        for (callees.items) |callee| {
            if (callee.known() != library) continue;
            if (callee.f) |f| if (f.fa.file < ctx.index.files.len) continue;
            try out.writeAll(if (any) "; " else label);
            any = true;
            try out.print("{s} ", .{if (callee.f) |f| try fnName(ctx, f) else callee.text});
            try lineList(out, callee.lines.items);
        }
        if (any) try out.writeByte('\n');
    }
    if (held > 0) return out.print("complete: {d} more of our fns held back (--all); builtins are left out\n", .{held});
    try out.writeAll("complete: every call in its body is above; builtins are left out\n");
}

fn isHeader(ctx: cli.Context, module: ?[]const u8) bool {
    const name = module orelse return false;
    for (ctx.index.libraries) |library| {
        if (library.isCalled(name)) return !std.mem.endsWith(u8, ctx.index.all[library.root_file].path, ".zig");
    }
    return false;
}

fn lineList(out: *std.Io.Writer, lines: []const u32) !void {
    for (lines[0..@min(lines.len, 6)], 0..) |line, i| try out.print("{s}{d}", .{ if (i == 0) "" else ", ", line });
    if (lines.len > 6) try out.writeAll(", …");
}

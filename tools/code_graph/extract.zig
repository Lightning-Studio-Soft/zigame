//! One Zig file's outline, read with the pinned compiler's own parser
//! (`std.zig.Ast`): its declarations and the container each sits in, its
//! tests, and every `@import` with the place it is written in.
//!
//! **Which imports hold under a test filter.** Measured with the pinned Zig
//! (docs/TESTING.md -> "Finding code: tools/graph"): an unnamed `test {}`
//! block and a `comptime {}` block are analysed under any `-Dtest-filter`, a
//! named test only when the filter matches its name. So an import is *strong*
//! when it is analysed whenever this file's namespace is: written inside an
//! unnamed test or a comptime block, a file-level import those blocks name,
//! or a pub one that `refAllDecls(@This())` reaches. Everything else is
//! *weak*: it is analysed only when some code that uses it is.
const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

pub const none: u32 = std.math.maxInt(u32);

pub const Kind = enum(u8) {
    function,
    type,
    constant,
    variable,
    import,
    field,
    test_named,
    test_unnamed,
    decltest,

    pub fn label(kind: Kind) []const u8 {
        return switch (kind) {
            .function => "fn",
            .type => "type",
            .constant => "const",
            .variable => "var",
            .import => "import",
            .field => "field",
            .test_named, .test_unnamed, .decltest => "test",
        };
    }

    pub fn isTest(kind: Kind) bool {
        return kind == .test_named or kind == .test_unnamed or kind == .decltest;
    }
};

/// One declaration. Byte ranges point into the file's source; the index keeps
/// them so an answer reads only the few files it prints.
pub const Decl = struct {
    /// The declared name; a named test's text without quotes; "" for `test {}`.
    name: []const u8,
    /// The enclosing declaration (a container, or a function returning one).
    parent: u32 = none,
    kind: Kind,
    is_pub: bool = false,
    /// A container (struct, enum, union, opaque) with members of its own.
    has_members: bool = false,
    line: u32,
    end_line: u32,
    /// The signature: `pub fn f(a: u32) void`, `pub const X = struct`, `test "name"`.
    sig_start: u32,
    sig_end: u32,
    /// The first line of its `///` doc comment, empty when it has none.
    doc_start: u32 = 0,
    doc_end: u32 = 0,
    /// The line that comment starts on, 0 when there is none.
    doc_line: u32 = 0,
    /// A const whose value is a name or a field chain (`tick_ops.advance`):
    /// that chain, so `def` can follow the alias. Empty otherwise.
    alias_start: u32 = 0,
    alias_end: u32 = 0,
    /// `@import("x.zig")` with nothing after it: the name is the file.
    whole_file: bool = false,

    /// Where it starts with its doc comment.
    pub fn firstLine(decl: Decl) u32 {
        return if (decl.doc_line != 0) decl.doc_line else decl.line;
    }
};

pub const Context = enum(u8) {
    /// A declaration's value: `const x = @import("x.zig");`.
    decl,
    unnamed_test,
    named_test,
    comptime_block,
    /// Inside a function body.
    body,

    pub fn label(context: Context) []const u8 {
        return switch (context) {
            .decl => "decl",
            .unnamed_test => "test {}",
            .named_test => "named test",
            .comptime_block => "comptime {}",
            .body => "fn body",
        };
    }
};

pub const Import = struct {
    /// As written: `../ops/api.zig`, `std`, `zigame`.
    path: []const u8,
    line: u32,
    context: Context,
    /// The decl it is written in: the const it names, the test or fn it sits in.
    owner: u32 = none,
    /// Analysed whenever this file's namespace is, under any test filter.
    strong: bool = false,
    /// Every pub decl of the imported file is referenced as well
    /// (`refAllDecls(x)`, an `inline for` over `decl_names`).
    all_pub: bool = false,
    /// Evaluated by code outside a named test: a block that imports it, or a
    /// decl that is pub or named outside the named tests. A filtered run
    /// analyses such an import when it analyses the file (measured: the
    /// unnamed blocks it runs are those of the files these edges reach).
    used: bool = false,
};

pub const Outline = struct {
    decls: []Decl,
    imports: []Import,
    parse_errors: u32,
};

/// Line starts of a source, so a byte offset maps to its 1-based line.
pub const Lines = struct {
    starts: []u32,

    pub fn init(gpa: Allocator, source: []const u8) Allocator.Error!Lines {
        var starts: std.ArrayList(u32) = .empty;
        errdefer starts.deinit(gpa);
        try starts.append(gpa, 0);
        for (source, 0..) |c, i| {
            if (c == '\n') try starts.append(gpa, @intCast(i + 1));
        }
        return .{ .starts = try starts.toOwnedSlice(gpa) };
    }

    pub fn deinit(lines: Lines, gpa: Allocator) void {
        gpa.free(lines.starts);
    }

    pub fn lineOf(lines: Lines, offset: usize) u32 {
        var lo: usize = 0;
        var hi: usize = lines.starts.len;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (lines.starts[mid] <= offset) lo = mid else hi = mid;
        }
        return @intCast(lo + 1);
    }
};

/// A token range one import may sit in, so its context is the innermost one.
const Region = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    context: Context,
    owner: u32,
};

/// Strings in the outline are copied into `arena`; `gpa` holds the tree only
/// while this runs.
pub fn outline(arena: Allocator, gpa: Allocator, source: [:0]const u8) Allocator.Error!Outline {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    const lines = try Lines.init(gpa, source);
    defer lines.deinit(gpa);

    var b: Builder = .{ .arena = arena, .gpa = gpa, .tree = &tree, .lines = lines };
    defer b.regions.deinit(gpa);
    try b.container(tree.rootDecls(), none);
    try b.scanImports();
    try b.markStrong();
    b.markUsed();
    return .{
        .decls = try b.decls.toOwnedSlice(arena),
        .imports = try b.imports.toOwnedSlice(arena),
        .parse_errors = @intCast(tree.errors.len),
    };
}

const Builder = struct {
    arena: Allocator,
    gpa: Allocator,
    tree: *const Ast,
    lines: Lines,
    decls: std.ArrayList(Decl) = .empty,
    imports: std.ArrayList(Import) = .empty,
    regions: std.ArrayList(Region) = .empty,

    fn lineOfToken(b: *Builder, token: Ast.TokenIndex) u32 {
        return b.lines.lineOf(b.tree.tokenStart(token));
    }

    fn tokenEnd(b: *Builder, token: Ast.TokenIndex) u32 {
        return @intCast(b.tree.tokenStart(token) + b.tree.tokenSlice(token).len);
    }

    fn add(b: *Builder, decl: Decl) Allocator.Error!u32 {
        const index: u32 = @intCast(b.decls.items.len);
        try b.decls.append(b.arena, decl);
        return index;
    }

    fn container(b: *Builder, members: []const Ast.Node.Index, parent: u32) Allocator.Error!void {
        for (members) |node| try b.member(node, parent);
    }

    /// The `///` comment right above `first`, its first line.
    fn docBefore(b: *Builder, first: Ast.TokenIndex) [3]u32 {
        const tree = b.tree;
        var token = first;
        while (token > 0 and tree.tokenTag(token - 1) == .doc_comment) token -= 1;
        if (token == first) return .{ 0, 0, 0 };
        const start = tree.tokenStart(token);
        var text = tree.tokenSlice(token);
        // `///` then the text.
        var skip: usize = 3;
        while (skip < text.len and text[skip] == ' ') skip += 1;
        text = text[skip..];
        return .{ @intCast(start + skip), @intCast(start + skip + text.len), b.lineOfToken(token) };
    }

    /// The first token of a declaration, before `pub`/`extern`/`inline`.
    fn firstToken(b: *Builder, node: Ast.Node.Index) Ast.TokenIndex {
        return b.tree.firstToken(node);
    }

    fn member(b: *Builder, node: Ast.Node.Index, parent: u32) Allocator.Error!void {
        const tree = b.tree;
        switch (tree.nodeTag(node)) {
            .fn_decl, .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, node) orelse return;
                const name_token = proto.name_token orelse return;
                const first = b.firstToken(node);
                const doc = b.docBefore(first);
                const proto_last = tree.lastToken(proto.ast.proto_node);
                const index = try b.add(.{
                    .name = try b.arena.dupe(u8, tree.tokenSlice(name_token)),
                    .parent = parent,
                    .kind = .function,
                    .is_pub = proto.visib_token != null,
                    .line = b.lineOfToken(first),
                    .end_line = b.lineOfToken(tree.lastToken(node)),
                    .sig_start = tree.tokenStart(first),
                    .sig_end = b.tokenEnd(proto_last),
                    .doc_start = doc[0],
                    .doc_end = doc[1],
                    .doc_line = doc[2],
                });
                if (tree.nodeTag(node) == .fn_decl) {
                    const body = tree.nodeData(node).node_and_node[1];
                    try b.regions.append(b.gpa, .{ .first = tree.firstToken(body), .last = tree.lastToken(body), .context = .body, .owner = index });
                    try b.returnedContainers(body, index);
                }
            },
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                const var_decl = tree.fullVarDecl(node) orelse return;
                const mut_token = var_decl.ast.mut_token;
                const name_token = mut_token + 1;
                if (tree.tokenTag(name_token) != .identifier) return;
                const first = b.firstToken(node);
                const doc = b.docBefore(first);
                var kind: Kind = if (tree.tokenTag(mut_token) == .keyword_var) .variable else .constant;
                var members: ?[]const Ast.Node.Index = null;
                var members_buffer: [2]Ast.Node.Index = undefined;
                var alias: [2]u32 = .{ 0, 0 };
                var whole_file = false;
                // The signature runs to the end of the line the decl starts on.
                const sig_start = tree.tokenStart(first);
                var sig_end: u32 = b.tokenEnd(tree.lastToken(node));
                if (var_decl.ast.init_node.unwrap()) |init_node| {
                    if (tree.fullContainerDecl(&members_buffer, init_node)) |decl| {
                        kind = .type;
                        members = decl.ast.members;
                        // `pub const X = struct` / `= union(enum)`: up to the brace.
                        var brace = decl.ast.main_token;
                        while (brace < tree.tokens.len and tree.tokenTag(brace) != .l_brace) brace += 1;
                        sig_end = if (brace > 0) b.tokenEnd(brace - 1) else sig_end;
                    } else if (importPath(tree, init_node) != null) {
                        kind = .import;
                    } else if (isTypeExpression(tree, init_node)) {
                        kind = .type;
                    }
                    if (kind == .import) {
                        // `@import("ops.zig").Session`: the whole chain.
                        const last = tree.lastToken(init_node);
                        whole_file = tree.nodeTag(init_node) != .field_access;
                        alias = .{ tree.tokenStart(tree.firstToken(init_node)), b.tokenEnd(last) };
                    } else if (members == null) {
                        if (chainRange(tree, init_node)) |range| alias = range;
                    }
                    if (kind != .type or members == null) {
                        // Keep it to one line: a long initialiser is cut where its
                        // first line ends.
                        const nl = std.mem.indexOfScalarPos(u8, tree.source, sig_start, '\n') orelse tree.source.len;
                        sig_end = @intCast(@min(sig_end, nl));
                    }
                    try b.regions.append(b.gpa, .{ .first = tree.firstToken(init_node), .last = tree.lastToken(init_node), .context = .decl, .owner = @intCast(b.decls.items.len) });
                }
                const index = try b.add(.{
                    .name = try b.arena.dupe(u8, tree.tokenSlice(name_token)),
                    .parent = parent,
                    .kind = kind,
                    .is_pub = var_decl.visib_token != null,
                    .has_members = members != null,
                    .line = b.lineOfToken(first),
                    .end_line = b.lineOfToken(tree.lastToken(node)),
                    .sig_start = sig_start,
                    .sig_end = sig_end,
                    .doc_start = doc[0],
                    .doc_end = doc[1],
                    .doc_line = doc[2],
                    .alias_start = alias[0],
                    .alias_end = alias[1],
                    .whole_file = whole_file,
                });
                if (members) |list| try b.container(list, index);
            },
            .test_decl => {
                const data = tree.nodeData(node).opt_token_and_node;
                const first = tree.nodeMainToken(node);
                const body = data[1];
                var kind: Kind = .test_unnamed;
                var name: []const u8 = "";
                if (data[0].unwrap()) |name_token| {
                    if (tree.tokenTag(name_token) == .string_literal) {
                        kind = .test_named;
                        const literal = tree.tokenSlice(name_token);
                        name = try b.arena.dupe(u8, literal[1 .. literal.len - 1]);
                    } else {
                        kind = .decltest;
                        name = try b.arena.dupe(u8, tree.tokenSlice(name_token));
                    }
                }
                const doc = b.docBefore(first);
                const index = try b.add(.{
                    .name = name,
                    .parent = parent,
                    .kind = kind,
                    .line = b.lineOfToken(first),
                    .end_line = b.lineOfToken(tree.lastToken(node)),
                    .sig_start = tree.tokenStart(first),
                    .sig_end = b.tokenEnd(tree.firstToken(body) - 1),
                    .doc_start = doc[0],
                    .doc_end = doc[1],
                    .doc_line = doc[2],
                });
                try b.regions.append(b.gpa, .{
                    .first = tree.firstToken(body),
                    .last = tree.lastToken(body),
                    .context = if (kind == .test_unnamed) .unnamed_test else .named_test,
                    .owner = index,
                });
            },
            .@"comptime" => {
                try b.regions.append(b.gpa, .{ .first = tree.firstToken(node), .last = tree.lastToken(node), .context = .comptime_block, .owner = parent });
            },
            .container_field_init, .container_field_align, .container_field => {
                var field = tree.fullContainerField(node) orelse return;
                field.convertToNonTupleLike(tree);
                if (field.ast.tuple_like) return;
                const name_token = field.ast.main_token;
                if (tree.tokenTag(name_token) != .identifier) return;
                const first = field.firstToken();
                const doc = b.docBefore(first);
                const last = tree.lastToken(node);
                const sig_start = tree.tokenStart(first);
                const nl = std.mem.indexOfScalarPos(u8, tree.source, sig_start, '\n') orelse tree.source.len;
                _ = try b.add(.{
                    .name = try b.arena.dupe(u8, tree.tokenSlice(name_token)),
                    .parent = parent,
                    .kind = .field,
                    .line = b.lineOfToken(first),
                    .end_line = b.lineOfToken(last),
                    .sig_start = sig_start,
                    .sig_end = @intCast(@min(b.tokenEnd(last), nl)),
                    .doc_start = doc[0],
                    .doc_end = doc[1],
                    .doc_line = doc[2],
                });
            },
            else => {},
        }
    }

    /// `fn Foo(comptime T: type) type { return struct { ... }; }`: the
    /// members of the container it returns belong to `Foo`.
    fn returnedContainers(b: *Builder, body: Ast.Node.Index, owner: u32) Allocator.Error!void {
        const tree = b.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, body) orelse return;
        for (statements) |statement| {
            if (tree.nodeTag(statement) != .@"return") continue;
            const operand = tree.nodeData(statement).opt_node.unwrap() orelse continue;
            var members_buffer: [2]Ast.Node.Index = undefined;
            if (tree.fullContainerDecl(&members_buffer, operand)) |decl| {
                b.decls.items[owner].has_members = true;
                try b.container(decl.ast.members, owner);
            } else if (b.returnsType(owner)) {
                // `fn ArrayList(T: type) type { return Aligned(T, null); }`:
                // another name for what it calls.
                var call_buffer: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&call_buffer, operand) orelse continue;
                const range = chainRange(tree, call.ast.fn_expr) orelse continue;
                b.decls.items[owner].alias_start = range[0];
                b.decls.items[owner].alias_end = range[1];
            }
        }
    }

    fn returnsType(b: *Builder, owner: u32) bool {
        const decl = b.decls.items[owner];
        return std.mem.endsWith(u8, b.tree.source[decl.sig_start..decl.sig_end], " type");
    }

    /// The innermost region a token sits in.
    fn regionOf(b: *Builder, token: Ast.TokenIndex) ?Region {
        var best: ?Region = null;
        for (b.regions.items) |region| {
            if (token < region.first or token > region.last) continue;
            if (best == null or region.last - region.first < best.?.last - best.?.first) best = region;
        }
        return best;
    }

    fn scanImports(b: *Builder) Allocator.Error!void {
        const tree = b.tree;
        const count: u32 = @intCast(tree.tokens.len);
        var token: u32 = 0;
        while (token + 3 < count) : (token += 1) {
            if (tree.tokenTag(token) != .builtin) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(token), "@import")) continue;
            if (tree.tokenTag(token + 1) != .l_paren or tree.tokenTag(token + 2) != .string_literal) continue;
            const literal = tree.tokenSlice(token + 2);
            const region = b.regionOf(token);
            var context: Context = .decl;
            var owner: u32 = none;
            if (region) |r| {
                context = r.context;
                owner = r.owner;
            }
            // `x: Foo = @import(...)`, a struct field's default: not a body.
            try b.imports.append(b.arena, .{
                .path = try b.arena.dupe(u8, literal[1 .. literal.len - 1]),
                .line = b.lineOfToken(token),
                .context = context,
                .owner = owner,
                .strong = context == .unnamed_test or context == .comptime_block,
            });
        }
    }

    /// `Import.used`: one pass over the tokens for the names of the decl imports.
    fn markUsed(b: *Builder) void {
        const tree = b.tree;
        var pending = false;
        for (b.imports.items) |*import| {
            switch (import.context) {
                .named_test => {},
                .decl => {
                    if (import.owner == none or b.decls.items[import.owner].is_pub) {
                        import.used = true;
                    } else pending = true;
                },
                else => import.used = true,
            }
        }
        if (!pending) return;
        const count: u32 = @intCast(tree.tokens.len);
        var token: u32 = 1;
        while (token < count) : (token += 1) {
            if (tree.tokenTag(token) != .identifier) continue;
            switch (tree.tokenTag(token - 1)) {
                .period, .keyword_const, .keyword_var => continue,
                else => {},
            }
            const text = tree.tokenSlice(token);
            var wanted = false;
            for (b.imports.items) |import| {
                if (!import.used and import.context == .decl and import.owner != none and std.mem.eql(u8, b.decls.items[import.owner].name, text)) wanted = true;
            }
            if (!wanted) continue;
            if (b.regionOf(token)) |region| if (region.context == .named_test) continue;
            for (b.imports.items) |*import| {
                if (import.context == .decl and import.owner != none and std.mem.eql(u8, b.decls.items[import.owner].name, text)) import.used = true;
            }
        }
    }

    /// File-level decl named `name`, when there is one.
    fn topLevel(b: *Builder, name: []const u8) ?u32 {
        for (b.decls.items, 0..) |decl, i| {
            if (decl.parent == none and !decl.kind.isTest() and std.mem.eql(u8, decl.name, name)) return @intCast(i);
        }
        return null;
    }

    fn markDeclImports(b: *Builder, decl_index: u32, all_pub: bool) void {
        for (b.imports.items) |*import| {
            if (import.context != .decl or import.owner != decl_index) continue;
            import.strong = true;
            if (all_pub) import.all_pub = true;
        }
    }

    /// Every pub import decl directly inside the container `parent`.
    fn markPubMembers(b: *Builder, parent: u32) void {
        for (b.decls.items, 0..) |decl, i| {
            if (decl.parent != parent or !decl.is_pub or decl.kind != .import) continue;
            b.markDeclImports(@intCast(i), false);
        }
    }

    /// The rules in the file comment: what an always-analysed block names.
    fn markStrong(b: *Builder) Allocator.Error!void {
        const tree = b.tree;
        for (b.regions.items) |region| {
            if (region.context != .unnamed_test and region.context != .comptime_block) continue;
            // Does this block walk whole namespaces (`refAllDecls`, `decl_names`)?
            var walks_all = false;
            var token = region.first;
            while (token <= region.last) : (token += 1) {
                if (tree.tokenTag(token) != .identifier) continue;
                const text = tree.tokenSlice(token);
                if (std.mem.eql(u8, text, "refAllDecls") or std.mem.eql(u8, text, "refAllDeclsRecursive") or std.mem.eql(u8, text, "decl_names")) walks_all = true;
            }
            token = region.first;
            while (token <= region.last) : (token += 1) {
                switch (tree.tokenTag(token)) {
                    .builtin => {
                        // `refAllDecls(@This())`: every pub decl of this file.
                        if (walks_all and std.mem.eql(u8, tree.tokenSlice(token), "@This")) {
                            for (b.decls.items, 0..) |decl, i| {
                                if (decl.parent == none and decl.is_pub and decl.kind == .import) b.markDeclImports(@intCast(i), false);
                            }
                        }
                    },
                    .identifier => {
                        // A field access (`x.name`) is not a reference to a file-level `name`.
                        if (token > 0 and tree.tokenTag(token - 1) == .period) continue;
                        const decl_index = b.topLevel(tree.tokenSlice(token)) orelse continue;
                        const decl = b.decls.items[decl_index];
                        switch (decl.kind) {
                            .import => b.markDeclImports(decl_index, walks_all),
                            .type => if (walks_all and decl.has_members) b.markPubMembers(decl_index),
                            else => {},
                        }
                    },
                    else => {},
                }
            }
        }
    }
};

/// `@import("x")`, or `@import("x").A.b`: the path.
pub fn importPath(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    var current = node;
    while (true) {
        switch (tree.nodeTag(current)) {
            .field_access => current = tree.nodeData(current).node_and_token[0],
            .builtin_call_two, .builtin_call_two_comma => {
                const main = tree.nodeMainToken(current);
                if (!std.mem.eql(u8, tree.tokenSlice(main), "@import")) return null;
                const argument = tree.nodeData(current).opt_node_and_opt_node[0].unwrap() orelse return null;
                if (tree.nodeTag(argument) != .string_literal) return null;
                const literal = tree.tokenSlice(tree.nodeMainToken(argument));
                return literal[1 .. literal.len - 1];
            },
            else => return null,
        }
    }
}

/// `@This()`, an error set, `enum(u8) {}` written through a function: a type.
fn isTypeExpression(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .error_set_decl, .merge_error_sets => true,
        .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@This"),
        else => false,
    };
}

/// A name or a field chain (`a`, `a.b.c`): its byte range.
fn chainRange(tree: *const Ast, node: Ast.Node.Index) ?[2]u32 {
    var current = node;
    while (tree.nodeTag(current) == .field_access) current = tree.nodeData(current).node_and_token[0];
    if (tree.nodeTag(current) != .identifier) return null;
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    return .{ tree.tokenStart(first), @intCast(tree.tokenStart(last) + tree.tokenSlice(last).len) };
}

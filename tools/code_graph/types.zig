//! What an expression's type is, worked out from the parse the way a reader
//! would: a parameter's or a local's declared type, `self` and `@This()`, a
//! field's type, what a called fn returns, a capture's operand, a literal's
//! slot. `Resolver` answers across files and into the libraries, and null
//! where the parse cannot tell. `refs Type.field` and the call queries use it.
const std = @import("std");
const Ast = std.zig.Ast;
const cli = @import("cli.zig");
const index_mod = @import("index.zig");
const extract = @import("extract.zig");
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

// ─── One file's parse, with what the lookups need ────────────────────────────

pub const Range = struct { node: Node.Index, first: TokenIndex, last: TokenIndex };

pub const Capture = struct {
    token: TokenIndex,
    node: Node.Index,
    /// Which of a `for`'s inputs it takes.
    index: u32,
    kind: enum { condition, for_input, unknown },
};

pub const Parent = union(enum) {
    var_decl: Node.Index,
    call_arg: struct { call: Node.Index, index: u32 },
    init_field: struct { init: Node.Index, name: TokenIndex },
    ret: TokenIndex,
    assign: Node.Index,
    array_elem: Node.Index,
    field_default: Node.Index,
    wrap: Node.Index,
};

pub const FileAst = struct {
    file: u32,
    path: []const u8,
    tree: Ast,
    lines: extract.Lines,
    /// Every container but the file's own, with its tokens.
    containers: []const Range,
    /// Every fn with a body, and every test.
    bodies: []const Range,
    /// Every `const`/`var`, its node and its name's token.
    var_decls: []const [2]u32,
    captures: []const Capture,
    /// What slot each expression fills, made when a literal first needs it.
    parents: ?std.AutoHashMapUnmanaged(Node.Index, Parent) = null,

    pub fn lineOf(fa: *const FileAst, token: TokenIndex) u32 {
        return fa.lines.lineOf(fa.tree.tokenStart(token));
    }

    /// The innermost container holding `token`, or `.root`.
    pub fn containerAt(fa: *const FileAst, token: TokenIndex) Node.Index {
        var best: ?Range = null;
        for (fa.containers) |c| {
            if (token < c.first or token > c.last) continue;
            if (best == null or c.last - c.first < best.?.last - best.?.first) best = c;
        }
        return if (best) |b| b.node else .root;
    }

    /// The container around `container`, or `.root`.
    pub fn parentContainer(fa: *const FileAst, container: Node.Index) Node.Index {
        if (container == .root) return .root;
        const first = fa.tree.firstToken(container);
        const last = fa.tree.lastToken(container);
        var best: ?Range = null;
        for (fa.containers) |c| {
            if (c.node == container or c.first > first or c.last < last) continue;
            if (best == null or c.last - c.first < best.?.last - best.?.first) best = c;
        }
        return if (best) |b| b.node else .root;
    }

    /// The innermost fn or test whose tokens hold `token`.
    pub fn bodyAt(fa: *const FileAst, token: TokenIndex) ?Range {
        var best: ?Range = null;
        for (fa.bodies) |b| {
            if (token < b.first or token > b.last) continue;
            if (best == null or b.last - b.first < best.?.last - best.?.first) best = b;
        }
        return best;
    }
};

fn buildFileAst(arena: std.mem.Allocator, file: u32, path: []const u8, source: [:0]const u8) !*FileAst {
    const tree = try Ast.parse(arena, source, .{});
    var containers: std.ArrayList(Range) = .empty;
    var bodies: std.ArrayList(Range) = .empty;
    var var_decls: std.ArrayList([2]u32) = .empty;
    var captures: std.ArrayList(Capture) = .empty;
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const range: Range = .{ .node = node, .first = tree.firstToken(node), .last = tree.lastToken(node) };
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node) != null) {
            try containers.append(arena, range);
            continue;
        }
        switch (tree.nodeTag(node)) {
            .fn_decl, .test_decl => {
                try bodies.append(arena, range);
                continue;
            },
            .@"catch" => {
                // `x catch |err| …`: the error, not a value of a type.
                const after = tree.nodeMainToken(node) + 1;
                if (after + 1 < tree.tokens.len and tree.tokenTag(after) == .pipe) try captures.append(arena, .{ .token = after + 1, .node = node, .index = 0, .kind = .unknown });
                continue;
            },
            else => {},
        }
        if (tree.fullVarDecl(node)) |decl| {
            try var_decls.append(arena, .{ @backingInt(node), decl.ast.mut_token + 1 });
        } else if (tree.fullIf(node)) |if_node| {
            if (if_node.payload_token) |t| try captures.append(arena, .{ .token = skipStar(&tree, t), .node = node, .index = 0, .kind = .condition });
            if (if_node.error_token) |t| try captures.append(arena, .{ .token = t, .node = node, .index = 0, .kind = .unknown });
        } else if (tree.fullWhile(node)) |while_node| {
            if (while_node.payload_token) |t| try captures.append(arena, .{ .token = skipStar(&tree, t), .node = node, .index = 0, .kind = .condition });
            if (while_node.error_token) |t| try captures.append(arena, .{ .token = t, .node = node, .index = 0, .kind = .unknown });
        } else if (tree.fullFor(node)) |for_node| {
            try captureList(arena, &tree, &captures, for_node.payload_token, node, .for_input);
        } else if (tree.fullSwitchCase(node)) |case| {
            if (case.payload_token) |t| try captureList(arena, &tree, &captures, t, node, .unknown);
        }
    }
    const fa = try arena.create(FileAst);
    fa.* = .{
        .file = file,
        .path = path,
        .tree = tree,
        .lines = try extract.Lines.init(arena, source),
        .containers = containers.items,
        .bodies = bodies.items,
        .var_decls = var_decls.items,
        .captures = captures.items,
    };
    return fa;
}

fn skipStar(tree: *const Ast, token: TokenIndex) TokenIndex {
    return if (tree.tokenTag(token) == .asterisk) token + 1 else token;
}

/// `|a, *b, c|`: each name, with the input it takes.
fn captureList(arena: std.mem.Allocator, tree: *const Ast, list: *std.ArrayList(Capture), first: TokenIndex, node: Node.Index, kind: @FieldType(Capture, "kind")) !void {
    var token = first;
    var index: u32 = 0;
    while (token < tree.tokens.len) {
        token = skipStar(tree, token);
        if (tree.tokenTag(token) == .identifier) try list.append(arena, .{ .token = token, .node = node, .index = index, .kind = kind });
        token += 1;
        if (token >= tree.tokens.len or tree.tokenTag(token) != .comma) break;
        token += 1;
        index += 1;
    }
}

// ─── Types, worked out from the parse ────────────────────────────────────────

/// A container: its file and node (`.root` for the file itself).
pub const TypeId = struct { file: u32, node: Node.Index };

/// What an expression is: a value of a container type, or (`is_type`) the
/// type itself, a namespace.
pub const Val = struct { ty: TypeId, is_type: bool };

pub const FnRef = struct { fa: *FileAst, node: Node.Index };

pub const Resolver = struct {
    ctx: cli.Context,
    asts: std.AutoHashMapUnmanaged(u32, *FileAst) = .empty,
    depth: u32 = 0,

    const max_depth = 40;

    pub fn ast(r: *Resolver, file: u32) ?*FileAst {
        if (r.asts.get(file)) |fa| return fa;
        const path = r.ctx.index.all[file].path;
        // A C header has no Zig parse.
        if (!std.mem.endsWith(u8, path, ".zig")) return null;
        const source = r.ctx.source(path) orelse return null;
        const fa = buildFileAst(r.ctx.arena, file, path, source) catch return null;
        r.asts.put(r.ctx.arena, file, fa) catch return null;
        return fa;
    }

    /// `Session`, a file's stem for its own fields, `Pool(…)` for a
    /// generic's returned struct.
    pub fn typeName(r: *Resolver, ty: TypeId) []const u8 {
        const fa = r.ast(ty.file) orelse return "?";
        if (ty.node == .root) {
            const base = std.fs.path.basenamePosix(fa.path);
            return base[0 .. base.len - ".zig".len];
        }
        const tree = &fa.tree;
        for (fa.var_decls) |entry| {
            const decl = tree.fullVarDecl(@fromBackingInt(@intCast(entry[0]))) orelse continue;
            const init = decl.ast.init_node.unwrap() orelse continue;
            if (init == ty.node) return tree.tokenSlice(entry[1]);
        }
        const first = tree.firstToken(ty.node);
        if (fa.bodyAt(first)) |body| {
            var buffer: [1]Node.Index = undefined;
            if (tree.fullFnProto(&buffer, body.node)) |proto| {
                if (proto.name_token) |t| return std.fmt.allocPrint(r.ctx.arena, "{s}(…)", .{tree.tokenSlice(t)}) catch "?";
            }
        }
        return "(a struct literal)";
    }

    /// What `node` is: a value of a container type, or the type itself.
    pub fn typeOf(r: *Resolver, fa: *FileAst, node: Node.Index) ?Val {
        if (r.depth >= max_depth) return null;
        r.depth += 1;
        defer r.depth -= 1;
        const tree = &fa.tree;
        switch (tree.nodeTag(node)) {
            .identifier => {
                const token = tree.nodeMainToken(node);
                return r.lookup(fa, tree.tokenSlice(token), token);
            },
            .field_access => {
                const lhs, const name_token = tree.nodeData(node).node_and_token;
                const base = r.typeOf(fa, lhs) orelse return null;
                return r.member(base, tree.tokenSlice(name_token));
            },
            .@"try", .address_of, .deref, .optional_type => return r.typeOf(fa, tree.nodeData(node).node),
            .unwrap_optional, .grouped_expression => return r.typeOf(fa, tree.nodeData(node).node_and_token[0]),
            .@"orelse", .@"catch", .array_access => return r.typeOf(fa, tree.nodeData(node).node_and_node[0]),
            .error_union => return r.typeOf(fa, tree.nodeData(node).node_and_node[1]),
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => return r.builtin(fa, node),
            else => {},
        }
        var call_buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&call_buffer, node)) |call| {
            if (r.callResult(fa, call.ast.fn_expr)) |v| return v;
            return r.allocation(fa, call);
        }
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, node)) |init| {
            const type_expr = init.ast.type_expr.unwrap() orelse return null;
            return .{ .ty = r.typeExpr(fa, type_expr) orelse return null, .is_type = false };
        }
        if (tree.fullPtrType(node)) |ptr| return r.typeOf(fa, ptr.ast.child_type);
        if (tree.fullArrayType(node)) |array| return r.typeOf(fa, array.ast.elem_type);
        if (tree.fullContainerDecl(&buffer, node) != null) return .{ .ty = .{ .file = fa.file, .node = node }, .is_type = true };
        return null;
    }

    /// The container a type expression names.
    pub fn typeExpr(r: *Resolver, fa: *FileAst, node: Node.Index) ?TypeId {
        const v = r.typeOf(fa, node) orelse return null;
        return if (v.is_type) v.ty else null;
    }

    fn builtin(r: *Resolver, fa: *FileAst, node: Node.Index) ?Val {
        const tree = &fa.tree;
        const token = tree.nodeMainToken(node);
        const name = tree.tokenSlice(token);
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node) orelse return null;
        if (std.mem.eql(u8, name, "@This")) return .{ .ty = .{ .file = fa.file, .node = fa.containerAt(token) }, .is_type = true };
        if (std.mem.eql(u8, name, "@import")) {
            const path = extract.importPath(tree, node) orelse return null;
            const target = r.importTarget(fa, path) orelse return null;
            return .{ .ty = .{ .file = target, .node = .root }, .is_type = true };
        }
        if (std.mem.eql(u8, name, "@as") and params.len == 2) return .{ .ty = r.typeExpr(fa, params[0]) orelse return null, .is_type = false };
        return null;
    }

    /// The file an `@import` names: a path from this file, or a module
    /// build.zig makes from a file of this checkout.
    fn importTarget(r: *Resolver, fa: *FileAst, path: []const u8) ?u32 {
        const index = r.ctx.index;
        if (std.mem.endsWith(u8, path, ".zig")) {
            const resolved = (index_mod.resolveImport(r.ctx.arena, fa.path, path) catch return null) orelse return null;
            return index.find(resolved);
        }
        for (index.libraries) |library| {
            if (library.isCalled(path)) return library.root_file;
        }
        for (r.ctx.mods) |m| {
            if (std.mem.eql(u8, m.name, path)) return index.find(m.path);
        }
        return null;
    }

    /// The container a type's declaration is.
    pub fn typeOfDecl(r: *Resolver, file: u32, decl: extract.Decl) ?TypeId {
        const fa = r.ast(file) orelse return null;
        const tree = &fa.tree;
        for (0..tree.tokens.len) |i| {
            const token: TokenIndex = @intCast(i);
            if (tree.tokenStart(token) < decl.sig_start) continue;
            if (tree.tokenStart(token) > decl.sig_end) return null;
            if (tree.tokenTag(token) != .identifier or !std.mem.eql(u8, tree.tokenSlice(token), decl.name)) continue;
            const m = r.memberDecl(fa, fa.containerAt(token), decl.name) orelse return null;
            const v = r.varDeclVal(fa, m) orelse return null;
            return if (v.is_type) v.ty else null;
        }
        return null;
    }

    /// The module `node` is, when it is one by name: `wgpu` after
    /// `const wgpu = @import("wgpu");`.
    pub fn moduleName(r: *Resolver, fa: *FileAst, node: Node.Index) ?[]const u8 {
        const tree = &fa.tree;
        if (extract.importPath(tree, node)) |path| return if (std.mem.endsWith(u8, path, ".zig")) null else path;
        if (tree.nodeTag(node) != .identifier) return null;
        const token = tree.nodeMainToken(node);
        const decl = tree.fullVarDecl(r.scopeDecl(fa, tree.tokenSlice(token), token) orelse return null) orelse return null;
        const path = extract.importPath(tree, decl.ast.init_node.unwrap() orelse return null) orelse return null;
        return if (std.mem.endsWith(u8, path, ".zig")) null else path;
    }

    /// A name seen from `token`: a parameter, the nearest local or capture
    /// before it, then the containers' declarations outward.
    pub fn lookup(r: *Resolver, fa: *FileAst, name: []const u8, token: TokenIndex) ?Val {
        const tree = &fa.tree;
        if (fa.bodyAt(token)) |body| {
            if (tree.nodeTag(body.node) == .fn_decl) {
                var buffer: [1]Node.Index = undefined;
                if (tree.fullFnProto(&buffer, body.node)) |proto| {
                    var it = proto.iterate(tree);
                    while (it.next()) |param| {
                        const param_name = param.name_token orelse continue;
                        if (!std.mem.eql(u8, tree.tokenSlice(param_name), name)) continue;
                        // `anytype`, or `comptime T: type`: nothing the parser can tell.
                        const type_expr = param.type_expr orelse return null;
                        return .{ .ty = r.typeExpr(fa, type_expr) orelse return null, .is_type = false };
                    }
                }
            }
            // Zig shadows nothing, so the nearest declaration before is the one.
            var best: TokenIndex = 0;
            var best_decl: ?Node.Index = null;
            var best_capture: ?Capture = null;
            for (fa.var_decls) |entry| {
                const name_token: TokenIndex = entry[1];
                if (name_token <= body.first or name_token >= token or name_token <= best) continue;
                if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
                best = name_token;
                best_decl = @fromBackingInt(@intCast(entry[0]));
                best_capture = null;
            }
            for (fa.captures) |capture| {
                if (capture.token <= body.first or capture.token >= token or capture.token <= best) continue;
                if (!std.mem.eql(u8, tree.tokenSlice(capture.token), name)) continue;
                best = capture.token;
                best_capture = capture;
                best_decl = null;
            }
            if (best_capture) |capture| return r.captureVal(fa, capture);
            if (best_decl) |decl| return r.varDeclVal(fa, decl);
        }
        const m = r.scopeDecl(fa, name, token) orelse return null;
        return if (tree.fullVarDecl(m) != null) r.varDeclVal(fa, m) else null;
    }

    /// A container-level declaration seen from `token`, innermost first; a
    /// field is not a name in scope, so it is passed over.
    pub fn scopeDecl(r: *Resolver, fa: *FileAst, name: []const u8, token: TokenIndex) ?Node.Index {
        var container = fa.containerAt(token);
        while (true) {
            if (r.memberDecl(fa, container, name)) |m| {
                if (fa.tree.fullContainerField(m) == null) return m;
            }
            if (container == .root) return null;
            container = fa.parentContainer(container);
        }
    }

    fn varDeclVal(r: *Resolver, fa: *FileAst, node: Node.Index) ?Val {
        const tree = &fa.tree;
        const decl = tree.fullVarDecl(node) orelse return null;
        if (decl.ast.type_node.unwrap()) |type_node| {
            if (r.typeExpr(fa, type_node)) |ty| return .{ .ty = ty, .is_type = false };
            // `const T: type = …` is its value.
            if (!isName(tree, type_node, "type")) return null;
        }
        const init = decl.ast.init_node.unwrap() orelse return null;
        return r.typeOf(fa, init);
    }

    fn captureVal(r: *Resolver, fa: *FileAst, capture: Capture) ?Val {
        const tree = &fa.tree;
        switch (capture.kind) {
            .unknown => return null,
            .condition => {
                const cond = if (tree.fullIf(capture.node)) |n| n.ast.cond_expr else if (tree.fullWhile(capture.node)) |n| n.ast.cond_expr else return null;
                return r.typeOf(fa, cond);
            },
            .for_input => {
                const for_node = tree.fullFor(capture.node) orelse return null;
                if (capture.index >= for_node.ast.inputs.len) return null;
                return r.typeOf(fa, for_node.ast.inputs[capture.index]);
            },
        }
    }

    /// The member `name` of a container: a field's type for a value, a
    /// declaration's for a type or a value.
    fn member(r: *Resolver, base: Val, name: []const u8) ?Val {
        const fa = r.ast(base.ty.file) orelse return null;
        const m = r.memberDecl(fa, base.ty.node, name) orelse return null;
        const tree = &fa.tree;
        if (tree.fullContainerField(m)) |field| {
            if (base.is_type) return null;
            const type_expr = field.ast.type_expr.unwrap() orelse return null;
            return .{ .ty = r.typeExpr(fa, type_expr) orelse return null, .is_type = false };
        }
        if (tree.fullVarDecl(m) != null) return r.varDeclVal(fa, m);
        return null;
    }

    /// The member of `container` named `name`: a field, a const or var, a fn.
    pub fn memberDecl(r: *Resolver, fa: *FileAst, container: Node.Index, name: []const u8) ?Node.Index {
        _ = r;
        const tree = &fa.tree;
        var buffer: [2]Node.Index = undefined;
        const members = if (container == .root) tree.rootDecls() else if (tree.fullContainerDecl(&buffer, container)) |c| c.ast.members else return null;
        for (members) |m| {
            const member_name = memberName(tree, m) orelse continue;
            if (std.mem.eql(u8, member_name, name)) return m;
        }
        return null;
    }

    pub fn callResult(r: *Resolver, fa: *FileAst, fn_expr: Node.Index) ?Val {
        const f = r.resolveFn(fa, fn_expr) orelse return null;
        const tree = &f.fa.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, f.node) orelse return null;
        const ret = proto.ast.return_type.unwrap() orelse return null;
        if (isName(tree, ret, "type")) {
            // A generic: the struct its body returns.
            if (tree.nodeTag(f.node) != .fn_decl) return null;
            const body = tree.nodeData(f.node).node_and_node[1];
            const first = tree.firstToken(body);
            const last = tree.lastToken(body);
            var best: ?Range = null;
            for (f.fa.containers) |c| {
                if (c.first < first or c.last > last) continue;
                if (best == null or c.first < best.?.first) best = c;
            }
            const container = best orelse return r.returned(f.fa, first, last);
            return .{ .ty = .{ .file = f.fa.file, .node = container.node }, .is_type = true };
        }
        return .{ .ty = r.typeExpr(f.fa, ret) orelse return null, .is_type = false };
    }

    /// What a generic with no struct of its own returns: `ArrayList(T)` is
    /// `Aligned(T, null)`.
    fn returned(r: *Resolver, fa: *FileAst, first: TokenIndex, last: TokenIndex) ?Val {
        if (r.depth >= max_depth) return null;
        r.depth += 1;
        defer r.depth -= 1;
        const tree = &fa.tree;
        for (1..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .@"return") continue;
            const token = tree.nodeMainToken(node);
            if (token < first or token > last) continue;
            return r.typeOf(fa, tree.nodeData(node).opt_node.unwrap() orelse return null);
        }
        return null;
    }

    /// `allocator.create(T)`, `alloc(T, n)`, `dupe(T, s)`: a `T` (or a slice
    /// of them), when the callee is outside the checkout (std's Allocator).
    fn allocation(r: *Resolver, fa: *FileAst, call: Ast.full.Call) ?Val {
        const tree = &fa.tree;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access or call.ast.params.len == 0) return null;
        if (r.resolveFn(fa, call.ast.fn_expr) != null) return null;
        const name = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
        for ([_][]const u8{ "create", "alloc", "dupe" }) |known| {
            if (std.mem.eql(u8, name, known)) return .{ .ty = r.typeExpr(fa, call.ast.params[0]) orelse return null, .is_type = false };
        }
        return null;
    }

    /// The fn a call's callee names: `f`, `x.f`, `T.f`, through aliases.
    pub fn resolveFn(r: *Resolver, fa: *FileAst, fn_expr: Node.Index) ?FnRef {
        if (r.depth >= max_depth) return null;
        r.depth += 1;
        defer r.depth -= 1;
        const tree = &fa.tree;
        switch (tree.nodeTag(fn_expr)) {
            .identifier => {
                const token = tree.nodeMainToken(fn_expr);
                const name = tree.tokenSlice(token);
                return r.fnOfDecl(fa, r.scopeDecl(fa, name, token) orelse return null);
            },
            .field_access => {
                const lhs, const name_token = tree.nodeData(fn_expr).node_and_token;
                const base = r.typeOf(fa, lhs) orelse return null;
                const base_fa = r.ast(base.ty.file) orelse return null;
                const m = r.memberDecl(base_fa, base.ty.node, tree.tokenSlice(name_token)) orelse return null;
                return r.fnOfDecl(base_fa, m);
            },
            else => return null,
        }
    }

    pub fn fnOfDecl(r: *Resolver, fa: *FileAst, m: Node.Index) ?FnRef {
        const tree = &fa.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullFnProto(&buffer, m) != null) return .{ .fa = fa, .node = m };
        // `pub const advance = tick_ops.advance;`
        const decl = tree.fullVarDecl(m) orelse return null;
        const init = decl.ast.init_node.unwrap() orelse return null;
        return r.resolveFn(fa, init);
    }

    /// A struct literal's type: written (`T{ … }`), or the slot it fills.
    pub fn initType(r: *Resolver, fa: *FileAst, node: Node.Index) ?TypeId {
        var buffer: [2]Node.Index = undefined;
        const init = fa.tree.fullStructInit(&buffer, node) orelse return null;
        if (init.ast.type_expr.unwrap()) |type_expr| return r.typeExpr(fa, type_expr);
        return r.slotType(fa, node);
    }

    /// The type of the slot an untyped expression fills: a typed const, a
    /// parameter, a field of an outer literal, a `return`, an assignment.
    pub fn slotType(r: *Resolver, fa: *FileAst, node: Node.Index) ?TypeId {
        if (r.depth >= max_depth) return null;
        r.depth += 1;
        defer r.depth -= 1;
        const tree = &fa.tree;
        const parents = r.parentsOf(fa) orelse return null;
        const parent = parents.get(node) orelse return null;
        switch (parent) {
            .var_decl => |decl_node| {
                const decl = tree.fullVarDecl(decl_node) orelse return null;
                return r.typeExpr(fa, decl.ast.type_node.unwrap() orelse return null);
            },
            .field_default => |field_node| {
                const field = tree.fullContainerField(field_node) orelse return null;
                return r.typeExpr(fa, field.ast.type_expr.unwrap() orelse return null);
            },
            .assign => |lhs| {
                const v = r.typeOf(fa, lhs) orelse return null;
                return if (v.is_type) null else v.ty;
            },
            .wrap => |outer| return r.slotType(fa, outer),
            .array_elem => |array_node| {
                var buffer: [2]Node.Index = undefined;
                const array = tree.fullArrayInit(&buffer, array_node) orelse return null;
                if (array.ast.type_expr.unwrap()) |type_expr| return r.typeExpr(fa, type_expr);
                return r.slotType(fa, array_node);
            },
            .init_field => |slot| {
                const outer = r.initType(fa, slot.init) orelse return null;
                const outer_fa = r.ast(outer.file) orelse return null;
                const m = r.memberDecl(outer_fa, outer.node, tree.tokenSlice(slot.name)) orelse return null;
                const field = outer_fa.tree.fullContainerField(m) orelse return null;
                return r.typeExpr(outer_fa, field.ast.type_expr.unwrap() orelse return null);
            },
            .ret => |return_token| {
                const body = fa.bodyAt(return_token) orelse return null;
                var buffer: [1]Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, body.node) orelse return null;
                return r.typeExpr(fa, proto.ast.return_type.unwrap() orelse return null);
            },
            .call_arg => |slot| {
                var call_buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&call_buffer, slot.call) orelse return null;
                const f = r.resolveFn(fa, call.ast.fn_expr) orelse return null;
                // `x.f(a)` passes `x` first.
                var shift: u32 = 0;
                if (tree.nodeTag(call.ast.fn_expr) == .field_access) {
                    const receiver = r.typeOf(fa, tree.nodeData(call.ast.fn_expr).node_and_token[0]) orelse return null;
                    if (!receiver.is_type) shift = 1;
                }
                var buffer: [1]Node.Index = undefined;
                const proto = f.fa.tree.fullFnProto(&buffer, f.node) orelse return null;
                var it = proto.iterate(&f.fa.tree);
                var i: u32 = 0;
                while (it.next()) |param| : (i += 1) {
                    if (i != slot.index + shift) continue;
                    return r.typeExpr(f.fa, param.type_expr orelse return null);
                }
                return null;
            },
        }
    }

    pub fn parentsOf(r: *Resolver, fa: *FileAst) ?*std.AutoHashMapUnmanaged(Node.Index, Parent) {
        if (fa.parents == null) fa.parents = buildParents(r.ctx.arena, &fa.tree) catch return null;
        return &fa.parents.?;
    }
};

fn buildParents(arena: std.mem.Allocator, tree: *const Ast) !std.AutoHashMapUnmanaged(Node.Index, Parent) {
    var map: std.AutoHashMapUnmanaged(Node.Index, Parent) = .empty;
    for (1..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .@"return" => if (tree.nodeData(node).opt_node.unwrap()) |value| try map.put(arena, value, .{ .ret = tree.nodeMainToken(node) }),
            .assign => try map.put(arena, tree.nodeData(node).node_and_node[1], .{ .assign = tree.nodeData(node).node_and_node[0] }),
            .address_of, .@"try" => try map.put(arena, tree.nodeData(node).node, .{ .wrap = node }),
            .grouped_expression => try map.put(arena, tree.nodeData(node).node_and_token[0], .{ .wrap = node }),
            else => {},
        }
        if (tree.fullVarDecl(node)) |decl| {
            if (decl.ast.init_node.unwrap()) |value| try map.put(arena, value, .{ .var_decl = node });
            continue;
        }
        if (tree.fullContainerField(node)) |field| {
            if (field.ast.value_expr.unwrap()) |value| try map.put(arena, value, .{ .field_default = node });
            continue;
        }
        var call_buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&call_buffer, node)) |call| {
            for (call.ast.params, 0..) |param, index| try map.put(arena, param, .{ .call_arg = .{ .call = node, .index = @intCast(index) } });
            continue;
        }
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, node)) |init| {
            for (init.ast.fields) |value| {
                const first = tree.firstToken(value);
                if (first < 2) continue;
                try map.put(arena, value, .{ .init_field = .{ .init = node, .name = first - 2 } });
            }
            continue;
        }
        if (tree.fullArrayInit(&buffer, node)) |array| {
            for (array.ast.elements) |element| try map.put(arena, element, .{ .array_elem = node });
        }
    }
    return map;
}

/// A container member's name: a field's, a const's or var's, a fn's.
pub fn memberName(tree: *const Ast, node: Node.Index) ?[]const u8 {
    if (tree.fullVarDecl(node)) |decl| return tree.tokenSlice(decl.ast.mut_token + 1);
    var buffer: [1]Node.Index = undefined;
    if (tree.fullFnProto(&buffer, node)) |proto| return if (proto.name_token) |t| tree.tokenSlice(t) else null;
    if (tree.nodeTag(node) == .fn_decl) {
        const proto_node = tree.nodeData(node).node_and_node[0];
        if (tree.fullFnProto(&buffer, proto_node)) |proto| return if (proto.name_token) |t| tree.tokenSlice(t) else null;
    }
    if (tree.fullContainerField(node)) |field_const| {
        var field = field_const;
        field.convertToNonTupleLike(tree);
        if (field.ast.tuple_like) return null;
        return tree.tokenSlice(field.ast.main_token);
    }
    return null;
}

pub fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

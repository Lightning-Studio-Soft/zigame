//! `def` (where a name is declared) and `refs` (who mentions it), and the
//! helpers the other queries share: a decl's qualified name, its signature
//! and doc line, the declaration a line sits in, an alias followed.
const std = @import("std");
const cli = @import("cli.zig");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const calls = @import("calls.zig");
const field_refs = @import("field_refs.zig");
const libs = @import("libs.zig");
const lookup = @import("lookup.zig");
const Allocator = std.mem.Allocator;
const none = extract.none;

pub const Ref = struct { file: u32, decl: u32 };

/// `Session.advance`: the containers a decl sits in, then its name.
pub fn qualifiedName(arena: Allocator, file: index_mod.File, decl_index: u32) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var at = decl_index;
    while (at != none) {
        const decl = file.outline.decls[at];
        try parts.insert(arena, 0, if (decl.kind.isTest()) try testLabel(arena, decl) else decl.name);
        at = decl.parent;
    }
    return std.mem.join(arena, ".", parts.items);
}

/// `test "name"`, `test Name`, `test {}`.
pub fn testLabel(arena: Allocator, decl: extract.Decl) ![]const u8 {
    return switch (decl.kind) {
        .test_named => std.fmt.allocPrint(arena, "test \"{s}\"", .{decl.name}),
        .decltest => std.fmt.allocPrint(arena, "test {s}", .{decl.name}),
        else => "test {}",
    };
}

pub fn signature(ctx: cli.Context, file: index_mod.File, decl: extract.Decl) ![]const u8 {
    const source = ctx.source(file.path) orelse return decl.name;
    if (decl.sig_end > source.len or decl.sig_start > decl.sig_end) return decl.name;
    return cli.oneLine(ctx.arena, source[decl.sig_start..decl.sig_end], 160);
}

pub fn docLine(ctx: cli.Context, file: index_mod.File, decl: extract.Decl) !?[]const u8 {
    if (decl.doc_end <= decl.doc_start) return null;
    const source = ctx.source(file.path) orelse return null;
    if (decl.doc_end > source.len) return null;
    return try cli.oneLine(ctx.arena, source[decl.doc_start..decl.doc_end], 160);
}

/// The innermost declaration (not a field) whose lines hold `line`.
pub fn enclosing(file: index_mod.File, line: u32) ?u32 {
    var best: ?u32 = null;
    for (file.outline.decls, 0..) |decl, i| {
        if (decl.kind == .field) continue;
        if (line < decl.line or line > decl.end_line) continue;
        if (best == null or decl.end_line - decl.line <= file.outline.decls[best.?].end_line - file.outline.decls[best.?].line) best = @intCast(i);
    }
    return best;
}

/// Is `decl_index` a test, or inside one?
pub fn inTest(file: index_mod.File, decl_index: ?u32) bool {
    var at = decl_index orelse return false;
    while (at != none) {
        if (file.outline.decls[at].kind.isTest()) return true;
        at = file.outline.decls[at].parent;
    }
    return false;
}

pub fn isTestFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "_tests.zig") or std.mem.endsWith(u8, path, "_test.zig");
}

/// A name as seen from inside `scope`: that container's decls, then each
/// enclosing one's, then the file's.
pub fn lookupScoped(file: index_mod.File, scope: u32, name: []const u8) ?u32 {
    var at = scope;
    while (true) {
        for (file.outline.decls, 0..) |decl, i| {
            if (decl.parent == at and !decl.kind.isTest() and decl.kind != .field and std.mem.eql(u8, decl.name, name)) return @intCast(i);
        }
        if (at == none) return null;
        at = file.outline.decls[at].parent;
    }
}

/// The file an import decl names: a path, one of our modules, a library
/// when the libraries are loaded.
pub fn importTarget(ctx: cli.Context, file_index: u32, decl_index: u32) ?u32 {
    for (ctx.index.all[file_index].outline.imports, 0..) |import, j| {
        if (import.context == .decl and import.owner == decl_index) return libs.importPlace(ctx.index, ctx.mods, file_index, @intCast(j));
    }
    return null;
}

/// Follow `pub const advance = tick_ops.advance;` (or `@import("x.zig").Y`)
/// to what it names, through up to four aliases.
pub fn resolveAlias(ctx: cli.Context, start: Ref) ?Ref {
    var current = start;
    var hops: u32 = 0;
    while (hops < 4) : (hops += 1) {
        const file = ctx.index.all[current.file];
        const decl = file.outline.decls[current.decl];
        if (decl.alias_end <= decl.alias_start) return if (hops == 0) null else current;
        const source = ctx.source(file.path) orelse return null;
        if (decl.alias_end > source.len) return null;
        var chain = source[decl.alias_start..decl.alias_end];
        var at: Ref = undefined;
        if (decl.kind == .import) {
            const target = importTarget(ctx, current.file, current.decl) orelse return null;
            const close = std.mem.indexOfScalar(u8, chain, ')') orelse return null;
            chain = std.mem.trimStart(u8, chain[close + 1 ..], ". \n");
            if (chain.len == 0) return if (hops == 0) null else current;
            const first_end = std.mem.indexOfScalar(u8, chain, '.') orelse chain.len;
            const top = lookupScoped(ctx.index.all[target], none, std.mem.trim(u8, chain[0..first_end], " \n")) orelse return null;
            at = .{ .file = target, .decl = top };
            chain = if (first_end < chain.len) chain[first_end + 1 ..] else "";
        } else {
            const first_end = std.mem.indexOfScalar(u8, chain, '.') orelse chain.len;
            const first = lookupScoped(file, decl.parent, std.mem.trim(u8, chain[0..first_end], " \n")) orelse return null;
            if (first == current.decl) return null;
            at = .{ .file = current.file, .decl = first };
            chain = if (first_end < chain.len) chain[first_end + 1 ..] else "";
        }
        var parts = std.mem.tokenizeAny(u8, chain, ". \n");
        while (parts.next()) |part| {
            const here = ctx.index.all[at.file];
            const here_decl = here.outline.decls[at.decl];
            if (here_decl.kind == .import) {
                const target = importTarget(ctx, at.file, at.decl) orelse return null;
                // `const x = @import("x.zig").Inner;` then `x.y`: resolve `x` first.
                if (resolveAlias(ctx, at)) |inner| {
                    const child = childNamed(ctx.index.all[inner.file], inner.decl, part) orelse return null;
                    at = .{ .file = inner.file, .decl = child };
                    continue;
                }
                const top = lookupScoped(ctx.index.all[target], none, part) orelse return null;
                at = .{ .file = target, .decl = top };
            } else {
                const child = childNamed(here, at.decl, part) orelse return null;
                at.decl = child;
            }
        }
        current = at;
        const next = ctx.index.all[current.file].outline.decls[current.decl];
        if (next.alias_end <= next.alias_start) return current;
    }
    return current;
}

pub fn childNamed(file: index_mod.File, parent: u32, name: []const u8) ?u32 {
    for (file.outline.decls, 0..) |decl, i| {
        if (decl.parent == parent and !decl.kind.isTest() and std.mem.eql(u8, decl.name, name)) return @intCast(i);
    }
    return null;
}

// ─── def ─────────────────────────────────────────────────────────────────────

pub const Hit = struct {
    file: u32,
    decl: u32,
    score: u32,
    /// How many files give it this name of their own (`const Session =
    /// @import("ops.zig").Session;`): what the code means by the name.
    users: u32 = 0,
};

fn looksLikePhrase(query: []const u8) bool {
    return std.mem.indexOfAny(u8, query, " :-'\"") != null;
}

pub fn def(ctx: cli.Context, raw_query: []const u8) !void {
    const query = std.mem.trim(u8, raw_query, " \"");
    const found = try lookup.find(ctx, query);
    if (ctx.options.json) return defJson(ctx, query, found);
    // Our own code first; the libraries' hits are the answer when we have none.
    const own = found.own.len > 0;
    const hits = if (own) found.own else found.library;
    if (hits.len == 0) {
        if (found.file) |file| {
            try ctx.out.print("def {s}: the file {s} (`outline {s}` lists it)\n", .{ query, ctx.index.all[file].path, query });
            return where(ctx, &.{file});
        }
        try ctx.out.print("def {s}: nothing declared with that name", .{query});
        return nearest(ctx, query[if (std.mem.lastIndexOfScalar(u8, query, '.')) |dot| dot + 1 else 0..]);
    }
    try ctx.out.print("def {s}: {d} hit{s}{s}", .{ found.name, hits.len, plural(hits.len), if (own) "" else " in the libraries, none in our code" });
    if (own and found.folded > 0) try ctx.out.print(", and {d} file{s} whose own `{s}` is one of these", .{ found.folded, plural(found.folded), found.name });
    try ctx.out.writeByte('\n');
    const shown = ctx.options.take(hits.len);
    for (hits[0..shown]) |hit| {
        const file = ctx.index.all[hit.file];
        const decl = file.outline.decls[hit.decl];
        try ctx.out.print("{s}:{d}  {s}\n", .{ file.path, decl.line, try signature(ctx, file, decl) });
        const doc = try docLine(ctx, file, decl);
        if (doc) |text| try ctx.out.print("    /// {s}\n", .{text});
        if (resolveAlias(ctx, .{ .file = hit.file, .decl = hit.decl })) |target| {
            const target_file = ctx.index.all[target.file];
            const target_decl = target_file.outline.decls[target.decl];
            try ctx.out.print("    = {s}:{d}  {s}\n", .{ target_file.path, target_decl.line, try signature(ctx, target_file, target_decl) });
            if (doc == null) {
                if (try docLine(ctx, target_file, target_decl)) |text| try ctx.out.print("      /// {s}\n", .{text});
            }
        }
    }
    try cli.more(ctx, shown, hits.len, "");
    if (own) return alsoInLibraries(ctx, found.library);
    var files: std.ArrayList(u32) = .empty;
    for (hits[0..shown]) |hit| try files.append(ctx.arena, hit.file);
    try where(ctx, files.items);
}

/// One line for the libraries' declarations of a name our code declares too.
pub fn alsoInLibraries(ctx: cli.Context, hits: []const Hit) !void {
    if (hits.len == 0) return;
    try ctx.out.writeAll("also in the libraries:");
    if (hits.len <= 3) {
        for (hits, 0..) |hit, i| {
            const file = ctx.index.all[hit.file];
            try ctx.out.print("{s} {s}:{d}", .{ if (i == 0) "" else ",", file.path, file.outline.decls[hit.decl].line });
        }
    } else for (ctx.index.libraries) |library| {
        var n: usize = 0;
        for (hits) |hit| n += @intFromBool(hit.file >= library.first and hit.file < library.end);
        if (n > 0) try ctx.out.print(" {s} {d}", .{ library.names[0], n });
    }
    try ctx.out.writeByte('\n');
}

/// `also named X: a.X src/a.zig:1, …`: the hits after the first, on a line.
pub fn alsoNamed(ctx: cli.Context, name: []const u8, hits: []const Hit) !void {
    try ctx.out.print("also named {s}:", .{name});
    const listed = @min(hits.len - 1, 6);
    for (hits[1..][0..listed], 0..) |other, i| {
        const file = ctx.index.all[other.file];
        try ctx.out.print("{s} {s} {s}:{d}", .{ if (i == 0) "" else ",", try cli.oneLine(ctx.arena, try qualifiedName(ctx.arena, file, other.decl), 50), file.path, file.outline.decls[other.decl].line });
    }
    if (hits.len - 1 > listed) try ctx.out.print(", {d} more (`def {s} --all`)", .{ hits.len - 1 - listed, name });
    try ctx.out.writeByte('\n');
}

/// `dvui/ is zig-pkg/dvui-0.5.0-…/`, for each library the files are in.
pub fn where(ctx: cli.Context, files: []const u32) !void {
    for (ctx.index.libraries) |library| {
        if (library.dir == null) continue;
        for (files) |file| {
            if (file < library.first or file >= library.end) continue;
            try ctx.out.print("{s}/ is {s}/\n", .{ library.name, library.where });
            break;
        }
    }
}

fn defJson(ctx: cli.Context, query: []const u8, found: lookup.Found) !void {
    var json: std.json.Stringify = .{ .writer = ctx.out };
    try json.beginObject();
    try json.objectField("query");
    try json.write(query);
    for ([_][]const u8{ "hits", "libraries" }, [_][]const Hit{ found.own, found.library }) |key, hits| {
        try json.objectField(key);
        try json.beginArray();
        for (hits[0..ctx.options.take(hits.len)]) |hit| {
            const file = ctx.index.all[hit.file];
            const decl = file.outline.decls[hit.decl];
            try json.beginObject();
            try json.objectField("path");
            try json.write(file.path);
            try json.objectField("line");
            try json.write(decl.line);
            try json.objectField("kind");
            try json.write(decl.kind.label());
            try json.objectField("name");
            try json.write(try qualifiedName(ctx.arena, file, hit.decl));
            try json.objectField("signature");
            try json.write(try signature(ctx, file, decl));
            try json.objectField("doc");
            try json.write(try docLine(ctx, file, decl));
            if (resolveAlias(ctx, .{ .file = hit.file, .decl = hit.decl })) |target| {
                const target_file = ctx.index.all[target.file];
                const target_decl = target_file.outline.decls[target.decl];
                try json.objectField("alias_of");
                try json.write(.{ .path = target_file.path, .line = target_decl.line, .signature = try signature(ctx, target_file, target_decl) });
            }
            try json.endObject();
        }
        try json.endArray();
    }
    try json.objectField("total");
    try json.write(found.own.len);
    try json.objectField("libraries_total");
    try json.write(found.library.len);
    try json.endObject();
    try ctx.out.writeByte('\n');
}

/// The qualifiers (`Session` in `Session.advance`, or `ops.Session`) are the
/// tail of the file's stem and the decl's containers.
pub fn qualifiersMatch(file: index_mod.File, decl: extract.Decl, quals: []const []const u8) bool {
    if (quals.len == 0) return true;
    var chain: [16][]const u8 = undefined;
    var len: usize = 0;
    var at = decl.parent;
    while (at != none and len < chain.len - 1) {
        chain[len] = file.outline.decls[at].name;
        len += 1;
        at = file.outline.decls[at].parent;
    }
    // chain[0] is the innermost container; then the file's stem.
    chain[len] = std.fs.path.stem(file.path);
    len += 1;
    if (quals.len > len) return false;
    for (quals, 0..) |qual, i| {
        // quals run outer to inner; chain inner to outer.
        if (!std.mem.eql(u8, qual, chain[quals.len - 1 - i])) return false;
    }
    return true;
}

pub fn score(file: index_mod.File, decl: extract.Decl) u32 {
    var s: u32 = switch (decl.kind) {
        .function, .type => 0,
        .constant, .variable => 1,
        .import => 2,
        .field => 3,
        else => 4,
    };
    if (!decl.is_pub and decl.kind != .field) s += 1;
    if (isTestFile(file.path)) s += 3;
    if (!std.mem.startsWith(u8, file.path, "src/")) s += 1;
    return s;
}

pub fn hitLess(ctx: cli.Context, a: Hit, b: Hit) bool {
    if (a.score != b.score) return a.score < b.score;
    if (a.users != b.users) return a.users > b.users;
    const pa = ctx.index.all[a.file].path;
    const pb = ctx.index.all[b.file].path;
    if (!std.mem.eql(u8, pa, pb)) return std.mem.lessThan(u8, pa, pb);
    return a.decl < b.decl;
}

pub fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// After "nothing declared": where that very name is declared, when the
/// query's first part was wrong, or ". Nearest: a, b, c"; then a newline.
pub fn nearest(ctx: cli.Context, name: []const u8) !void {
    var same: std.ArrayList(Hit) = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.decls, 0..) |decl, di| {
            if (decl.kind.isTest() or decl.kind == .import or !std.mem.eql(u8, decl.name, name)) continue;
            try same.append(ctx.arena, .{ .file = @intCast(fi), .decl = @intCast(di), .score = score(file, decl) });
        }
    }
    if (same.items.len > 0) {
        std.mem.sort(Hit, same.items, ctx, hitLess);
        const n = @min(same.items.len, 6);
        for (same.items[0..n], 0..) |hit, i| {
            const file = ctx.index.files[hit.file];
            try ctx.out.print("{s} {s} {s}:{d}", .{ if (i == 0) "; there is" else ",", try qualifiedName(ctx.arena, file, hit.decl), file.path, file.outline.decls[hit.decl].line });
        }
        if (same.items.len > n) try ctx.out.print(", {d} more (`def {s}`)", .{ same.items.len - n, name });
        return ctx.out.writeByte('\n');
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const Candidate = struct { name: []const u8, distance: usize };
    var candidates: std.ArrayList(Candidate) = .empty;
    for (ctx.index.files) |file| {
        for (file.outline.decls) |decl| {
            if (decl.kind.isTest() or decl.name.len == 0) continue;
            if (seen.contains(decl.name)) continue;
            const d = distance(decl.name, name);
            const close = d <= @max(2, name.len / 4) or (name.len >= 4 and std.ascii.findIgnoreCase(decl.name, name) != null);
            if (!close) continue;
            try seen.put(ctx.arena, decl.name, {});
            try candidates.append(ctx.arena, .{ .name = decl.name, .distance = d });
        }
    }
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn less(_: void, a: Candidate, b: Candidate) bool {
            if (a.distance != b.distance) return a.distance < b.distance;
            return a.name.len < b.name.len;
        }
    }.less);
    if (candidates.items.len > 0) {
        try ctx.out.writeAll(". Nearest:");
        for (candidates.items[0..@min(6, candidates.items.len)], 0..) |c, i| {
            try ctx.out.print("{s} {s}", .{ if (i == 0) "" else ",", c.name });
        }
    }
    try ctx.out.writeByte('\n');
}

/// Edit distance, case-insensitive, over the first 64 bytes of each.
pub fn distance(a_full: []const u8, b_full: []const u8) usize {
    const a = a_full[0..@min(a_full.len, 64)];
    const b = b_full[0..@min(b_full.len, 64)];
    var previous: [65]usize = undefined;
    var current: [65]usize = undefined;
    for (0..b.len + 1) |j| previous[j] = j;
    for (a, 0..) |ca, i| {
        current[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            current[j + 1] = @min(@min(previous[j + 1] + 1, current[j] + 1), previous[j] + cost);
        }
        @memcpy(previous[0 .. b.len + 1], current[0 .. b.len + 1]);
    }
    return previous[b.len];
}

// ─── refs ────────────────────────────────────────────────────────────────────

pub const Mention = struct {
    file: u32,
    line: u32,
    /// The declaration it sits in, if any.
    within: ?u32,
    in_test: bool,
    form: Form = .name,

    pub const Form = enum {
        /// `name`
        name,
        /// `x.name`
        member,
        /// `x.name(`
        method_call,
        /// `"name"`
        string,
    };
};

/// Every mention of `name` in the tree: an identifier, or a string that is
/// exactly the name (a tool's name in a table). Declarations are not mentions.
pub fn mentions(ctx: cli.Context, name: []const u8) ![]Mention {
    var list: std.ArrayList(Mention) = .empty;
    for (ctx.searched(), ctx.searchedFrom()..) |file, fi| {
        const source = ctx.source(file.path) orelse continue;
        if (std.mem.indexOf(u8, source, name) == null) continue;
        var tokenizer = std.zig.Tokenizer.init(source);
        var line: u32 = 1;
        var scanned: usize = 0;
        var previous: std.zig.Token.Tag = .invalid;
        while (true) {
            const token = tokenizer.next();
            if (token.tag == .eof) break;
            defer previous = token.tag;
            const text = source[token.loc.start..token.loc.end];
            const hit = switch (token.tag) {
                // `name`, or `@"name"`.
                .identifier => std.mem.eql(u8, text, name) or
                    (text.len == name.len + 3 and text[0] == '@' and std.mem.eql(u8, text[2 .. text.len - 1], name)),
                .string_literal => text.len == name.len + 2 and std.mem.eql(u8, text[1 .. text.len - 1], name),
                else => false,
            };
            if (!hit) continue;
            line += @intCast(std.mem.count(u8, source[scanned..token.loc.start], "\n"));
            scanned = token.loc.start;
            if (token.tag == .identifier) {
                // `fn name`, `const name`, `var name`: the declaration itself.
                if (previous == .keyword_fn or previous == .keyword_const or previous == .keyword_var) continue;
                // A field or enum member declared on this line.
                if (previous != .period and isFieldDecl(file, name, line)) continue;
            }
            const within = enclosing(file, line);
            try list.append(ctx.arena, .{
                .file = @intCast(fi),
                .line = line,
                .within = within,
                .in_test = isTestFile(file.path) or inTest(file, within),
                .form = if (token.tag == .string_literal)
                    .string
                else if (previous != .period)
                    .name
                else if (token.loc.end < source.len and source[token.loc.end] == '(')
                    .method_call
                else
                    .member,
            });
        }
    }
    return list.toOwnedSlice(ctx.arena);
}

fn isFieldDecl(file: index_mod.File, name: []const u8, line: u32) bool {
    for (file.outline.decls) |decl| {
        if (decl.kind == .field and decl.line == line and std.mem.eql(u8, decl.name, name)) return true;
    }
    return false;
}

pub fn refs(ctx: cli.Context, raw_query: []const u8) !void {
    const query = std.mem.trim(u8, raw_query, " \"");
    // `Type.field`: the field's uses, by the receiver's type.
    if (std.mem.indexOfScalar(u8, query, '.') != null) {
        if (try field_refs.find(ctx, query)) |target| return field_refs.refs(ctx, query, target);
        // `Type.method`: its uses, by what each names.
        if (ctx.options.in == null and try calls.namesFn(ctx, query)) return calls.refs(ctx, query);
    }
    // A bare name, or a const: by name (no types are checked).
    const name = if (std.mem.lastIndexOfScalar(u8, query, '.')) |dot| query[dot + 1 ..] else query;
    const all = try mentions(ctx, name);
    var code: std.ArrayList(Mention) = .empty;
    var tests: std.ArrayList(Mention) = .empty;
    for (all) |m| try (if (m.in_test) &tests else &code).append(ctx.arena, m);

    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("name");
        try json.write(name);
        try json.objectField("files_searched");
        try json.write(ctx.searched().len);
        for ([_]struct { []const u8, []const Mention, bool }{ .{ "code", code.items, ctx.options.scope != .tests }, .{ "tests", tests.items, ctx.options.scope != .code } }) |group| {
            if (!group[2]) continue;
            try json.objectField(group[0]);
            try json.beginArray();
            for (group[1][0..@min(group[1].len, ctx.options.budget(hit_budget))]) |m| {
                const file = ctx.index.all[m.file];
                try json.write(.{ .path = file.path, .line = m.line, .within = if (m.within) |w| try qualifiedName(ctx.arena, file, w) else null, .code = try ctx.code(file.path, m.line, name) });
            }
            try json.endArray();
            try json.objectField(if (group[1].ptr == code.items.ptr) "code_total" else "tests_total");
            try json.write(group[1].len);
        }
        try json.endObject();
        try ctx.out.writeByte('\n');
        return;
    }
    if (all.len == 0) {
        try ctx.out.print("refs {s}: no mentions in the {s} .zig files", .{ name, try cli.thousands(ctx.arena, ctx.searched().len) });
        try nearest(ctx, name);
        return;
    }
    const code_files = countFiles(code.items);
    const test_files = countFiles(tests.items);
    try ctx.out.print("refs {s}: {d} mention{s} — code {d} in {d} file{s}, tests {d} in {d} file{s}\n", .{
        name,            all.len,    plural(all.len),
        code.items.len,  code_files, plural(code_files),
        tests.items.len, test_files, plural(test_files),
    });
    var budget = ctx.options.budget(hit_budget);
    var shown: usize = 0;
    var listed: usize = 0;
    if (ctx.options.scope != .tests and code.items.len > 0) {
        try ctx.out.writeAll("code:\n");
        shown += try printHits(ctx, code.items, name, &budget);
        listed += code.items.len;
    }
    if (ctx.options.scope != .code and tests.items.len > 0) {
        try ctx.out.writeAll("tests:\n");
        shown += try printHits(ctx, tests.items, name, &budget);
        listed += tests.items.len;
    }
    const scope: []const u8 = switch (ctx.options.scope) {
        .both => "",
        .code => " outside tests",
        .tests => " in tests",
    };
    const files = try cli.thousands(ctx.arena, ctx.searched().len);
    if (shown == listed) {
        try ctx.out.print("complete: every mention of {s}{s} in the {s} .zig files is above", .{ name, scope, files });
    } else {
        try ctx.out.print("complete: {d} mentions of {s}{s} in the {s} .zig files; {d} above, {d} held back (--all)", .{ listed, name, scope, files, shown, listed - shown });
    }
    switch (ctx.options.scope) {
        .both => {},
        .code => if (tests.items.len > 0) try ctx.out.print(" ({d} more in tests)", .{tests.items.len}),
        .tests => if (code.items.len > 0) try ctx.out.print(" ({d} more outside tests)", .{code.items.len}),
    }
    try ctx.out.writeAll("\ncannot include: a name made at comptime (`@field` with a built string), text outside .zig files\n");
}

/// Hit lines a list prints unless `--limit` or `--all` says otherwise.
pub const hit_budget = cli.hit_lines;

fn countFiles(list: []const Mention) usize {
    var count: usize = 0;
    var last: u32 = none;
    for (list) |m| {
        if (m.file != last) count += 1;
        last = m.file;
    }
    return count;
}

/// One line a hit: `path:line within: code`, files with the most mentions
/// first, a line once however many mentions it holds. Prints while `budget`
/// lasts; returns how many mentions it printed.
pub fn printHits(ctx: cli.Context, list: []const Mention, focus: []const u8, budget: *usize) !usize {
    const Group = struct { start: usize, len: usize };
    var groups: std.ArrayList(Group) = .empty;
    var i: usize = 0;
    while (i < list.len) {
        var j = i;
        while (j < list.len and list[j].file == list[i].file) j += 1;
        try groups.append(ctx.arena, .{ .start = i, .len = j - i });
        i = j;
    }
    std.mem.sort(Group, groups.items, {}, struct {
        fn less(_: void, a: Group, b: Group) bool {
            return a.len > b.len or (a.len == b.len and a.start < b.start);
        }
    }.less);
    var shown: usize = 0;
    for (groups.items) |group| {
        const file = ctx.index.all[list[group.start].file];
        var k: usize = 0;
        while (k < group.len) {
            const m = list[group.start + k];
            var same_line: usize = 1;
            while (k + same_line < group.len and list[group.start + k + same_line].line == m.line) same_line += 1;
            if (budget.* == 0) return shown;
            budget.* -= 1;
            try printHit(ctx, file, m.line, m.within, focus);
            shown += same_line;
            k += same_line;
        }
    }
    return shown;
}

/// `  path:line within: code`.
pub fn printHit(ctx: cli.Context, file: index_mod.File, line: u32, within: ?u32, focus: []const u8) !void {
    const label = if (within) |w| try cli.oneLine(ctx.arena, try qualifiedName(ctx.arena, file, w), 56) else "(file)";
    try ctx.out.print("  {s}:{d} {s}: {s}\n", .{ file.path, line, label, try ctx.code(file.path, line, focus) });
}

//! What a query's words name: a declaration of ours, a library's
//! (`ds.tooltip`, read from the library's root file the way the code reads
//! it), a file, or a place in one (`src/a.zig:120`, a pasted compiler error).
const std = @import("std");
const cli = @import("cli.zig");
const extract = @import("extract.zig");
const libs = @import("libs.zig");
const names = @import("names.zig");
const none = extract.none;

pub const Found = struct {
    /// The name that matched: the query, or its tail when its first parts
    /// name nothing (`self.gpu.Renderer.draw` finds `Renderer.draw`).
    name: []const u8,
    own: []names.Hit = &.{},
    library: []names.Hit = &.{},
    /// Files' own names for one of `own`, left out (`--all` keeps them).
    folded: usize = 0,
    /// The query names a whole file: `std.Io.Dir`.
    file: ?u32 = null,
};

pub fn find(ctx: cli.Context, query: []const u8) !Found {
    var found: Found = .{ .name = query };
    const phrase = std.mem.indexOfAny(u8, query, " :-'\"") != null;
    if (!phrase) {
        var parts: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, query, '.');
        while (split.next()) |part| try parts.append(ctx.arena, part);
        // Drop what comes first until something matches: a variable's name.
        var from: usize = 0;
        while (from < parts.items.len) : (from += 1) {
            const rest = parts.items[from..];
            if (from > 0) found.name = try std.mem.join(ctx.arena, ".", rest);
            found.own = try declared(ctx, rest, 0, null);
            if (found.own.len > 1) try foldAliases(ctx, &found);
            try inLibraries(ctx, rest, &found);
            if (found.own.len > 0 or found.library.len > 0 or found.file != null) return found;
            if (rest.len <= 2) break;
        }
        found.name = query;
    }
    // A test by its name, or part of it.
    var hits: std.ArrayList(names.Hit) = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.decls, 0..) |decl, di| {
            if (decl.kind != .test_named and decl.kind != .decltest) continue;
            if (std.ascii.findIgnoreCase(decl.name, query) == null) continue;
            try hits.append(ctx.arena, .{ .file = @intCast(fi), .decl = @intCast(di), .score = 10 + names.score(file, decl) });
        }
    }
    std.mem.sort(names.Hit, hits.items, ctx, names.hitLess);
    found.own = hits.items;
    return found;
}

/// `const Session = @import("ops.zig").Session;` in 300 files is one type:
/// count each for what it names and leave it out, so the type the code means
/// comes first.
fn foldAliases(ctx: cli.Context, found: *Found) !void {
    var at: std.AutoHashMapUnmanaged([2]u32, usize) = .empty;
    for (found.own, 0..) |hit, i| try at.put(ctx.arena, .{ hit.file, hit.decl }, i);
    var kept: std.ArrayList(names.Hit) = .empty;
    var folded: std.DynamicBitSetUnmanaged = try .initEmpty(ctx.arena, found.own.len);
    for (found.own, 0..) |hit, i| {
        const decl = ctx.index.all[hit.file].outline.decls[hit.decl];
        if (decl.kind == .function or decl.alias_end <= decl.alias_start) continue;
        const target = names.resolveAlias(ctx, .{ .file = hit.file, .decl = hit.decl }) orelse continue;
        const real = at.get(.{ target.file, target.decl }) orelse continue;
        if (real == i) continue;
        found.own[real].users += 1;
        if (!decl.is_pub) folded.set(i);
    }
    for (found.own, 0..) |hit, i| {
        if (ctx.options.all or !folded.isSet(i)) try kept.append(ctx.arena, hit) else found.folded += 1;
    }
    std.mem.sort(names.Hit, kept.items, ctx, names.hitLess);
    found.own = kept.items;
}

/// The declarations named by `parts` in our code, or in one library, sorted;
/// `vendor/` counts as a library.
fn declared(ctx: cli.Context, parts: []const []const u8, rank: u32, library: ?*const libs.Library) ![]names.Hit {
    const name = parts[parts.len - 1];
    var hits: std.ArrayList(names.Hit) = .empty;
    const files = if (library) |l| ctx.index.all[l.first..l.end] else ctx.index.files;
    for (files, if (library) |l| l.first else 0..) |file, fi| {
        if (library == null and ctx.index.libraryOf(@intCast(fi)) != null) continue;
        for (file.outline.decls, 0..) |decl, di| {
            if (decl.kind.isTest() or !std.mem.eql(u8, decl.name, name)) continue;
            // A library's private names are no use to its callers.
            if (library != null and !decl.is_pub and decl.kind != .field) continue;
            if (!names.qualifiersMatch(file, decl, parts[0 .. parts.len - 1])) continue;
            try hits.append(ctx.arena, .{ .file = @intCast(fi), .decl = @intCast(di), .score = rank * 100 + names.score(file, decl) });
        }
    }
    std.mem.sort(names.Hit, hits.items, ctx, names.hitLess);
    return hits.items;
}

fn inLibraries(ctx: cli.Context, parts: []const []const u8, found: *Found) !void {
    for (ctx.index.libraries, 1..) |*library, rank| {
        if (!library.isCalled(parts[0])) continue;
        if (parts.len == 1) {
            if (found.own.len == 0) found.file = library.root_file;
            return;
        }
        if (walk(ctx, library.root_file, parts[1..])) |place| {
            if (place.decl == none) {
                found.file = place.file;
            } else {
                found.library = try ctx.arena.dupe(names.Hit, &.{.{ .file = place.file, .decl = place.decl, .score = 0 }});
            }
            return;
        }
        // Not reached from the root: a name somewhere inside it.
        found.library = try declared(ctx, parts[1..], @intCast(rank), library);
        if (found.library.len > 0) return;
    }
    var hits: std.ArrayList(names.Hit) = .empty;
    for (ctx.index.libraries, 1..) |*library, rank| try hits.appendSlice(ctx.arena, try declared(ctx, parts, @intCast(rank), library));
    found.library = hits.items;
}

/// `Io.Dir.openFile` from a root file: each part a member of what came
/// before, through imports and aliases. Ends at the last part's own
/// declaration (an alias is not followed), or at the file it names.
pub fn walk(ctx: cli.Context, root_file: u32, parts: []const []const u8) ?libs.Place {
    var at: libs.Place = .{ .file = root_file };
    for (parts, 0..) |part, i| {
        const file = ctx.index.all[at.file];
        const child = names.childNamed(file, at.decl, part) orelse return null;
        at.decl = child;
        const last = i + 1 == parts.len;
        const decl = file.outline.decls[child];
        if (last and !isWholeFile(decl)) return at;
        at = container(ctx, at, 0) orelse (if (last) at else return null);
    }
    return at;
}

/// `@import("x.zig")` and nothing after it.
fn isWholeFile(decl: extract.Decl) bool {
    return decl.kind == .import and decl.whole_file;
}

/// What a declaration's members are looked up in: itself, or what it is
/// another name for.
pub fn container(ctx: cli.Context, at: libs.Place, depth: u32) ?libs.Place {
    if (depth > 8 or at.decl == none) return at;
    const decl = ctx.index.all[at.file].outline.decls[at.decl];
    if (decl.has_members) return at;
    if (isWholeFile(decl)) return .{ .file = names.importTarget(ctx, at.file, at.decl) orelse return null };
    if (names.resolveAlias(ctx, .{ .file = at.file, .decl = at.decl })) |target| {
        if (target.file == at.file and target.decl == at.decl) return null;
        return container(ctx, .{ .file = target.file, .decl = target.decl }, depth + 1);
    }
    return null;
}

// ─── A place in a file ───────────────────────────────────────────────────────

pub const Span = struct { path: []const u8, first: u32, last: u32 };

/// `src/a.zig:120`, `src/a.zig:120-180`, `src/a.zig:120:13: error: …`.
pub fn parsePlace(text: []const u8) ?Span {
    const extension, const at = for ([_][]const u8{ ".zig", ".h" }) |e| {
        var buffer: [8]u8 = undefined;
        const with_colon = std.fmt.bufPrint(&buffer, "{s}:", .{e}) catch unreachable;
        if (std.mem.indexOf(u8, text, with_colon)) |i| break .{ e, i };
    } else return null;
    const path = text[0 .. at + extension.len];
    if (std.mem.indexOfScalar(u8, path, ' ') != null) return null;
    const rest = text[path.len + 1 ..];
    const first_len = digits(rest);
    if (first_len == 0) return null;
    const first = std.fmt.parseInt(u32, rest[0..first_len], 10) catch return null;
    var last = first;
    if (first_len < rest.len and (rest[first_len] == '-' or rest[first_len] == ',')) {
        const tail = rest[first_len + 1 ..];
        last = std.fmt.parseInt(u32, tail[0..digits(tail)], 10) catch first;
    }
    return .{ .path = path, .first = first, .last = @max(first, last) };
}

fn digits(text: []const u8) usize {
    var n: usize = 0;
    while (n < text.len and std.ascii.isDigit(text[n])) n += 1;
    return n;
}

/// A path as a person, a compiler error or another answer writes it: from
/// the root, absolute, `zig-pkg/dvui-…/src/x.zig`, `dvui/src/x.zig`.
pub fn indexedPath(ctx: cli.Context, written: []const u8) ![]const u8 {
    const path = try ctx.arena.dupe(u8, written);
    std.mem.replaceScalar(u8, path, '\\', '/');
    var rest: []const u8 = path;
    for (ctx.index.libraries) |library| {
        if (library.dir == null or library.where.len == 0) continue;
        const at = std.mem.indexOf(u8, rest, library.where) orelse continue;
        const after = rest[at + library.where.len ..];
        if (after.len > 1 and after[0] == '/') return std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ library.name, after });
    }
    if (ctx.root_path.len > 0 and std.mem.startsWith(u8, rest, ctx.root_path)) rest = std.mem.trimStart(u8, rest[ctx.root_path.len..], "/");
    while (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
    return rest;
}

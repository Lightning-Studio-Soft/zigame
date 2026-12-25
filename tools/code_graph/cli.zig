//! `tools/graph <query> …`: parse the arguments, open the index, run one
//! query, print a short answer. `run` is what the tests call, on a fixture
//! tree or the real one.
const std = @import("std");
const index_mod = @import("index.zig");
const names = @import("names.zig");
const calls = @import("calls.zig");
const examples = @import("examples.zig");
const files_query = @import("files_query.zig");
const tests_query = @import("tests_query.zig");
const plan_query = @import("plan_query.zig");
const doc_query = @import("doc_query.zig");
const cap_query = @import("cap_query.zig");
const libs = @import("libs.zig");
const lookup = @import("lookup.zig");
const modules = @import("modules.zig");
const outline = @import("outline.zig");
const show = @import("show.zig");
const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const usage =
    \\usage: tools/graph <query> [args] [--limit N] [--all] [--json] [-- <query> …]
    \\  show <name|file:line|file:A-B>…
    \\                        the source itself with its doc comment; a long type as its
    \\                        fields and signatures, a long fn cut at 60 lines (--full)
    \\  outline <file>…       what a file declares: lines, signature, doc line, tests by name
    \\  def <name>            where a fn, type, const, field or test is declared:
    \\                        file:line, signature, doc line (Type.method or a bare name)
    \\  refs <name>           every mention: file:line, the enclosing fn, the line's code;
    \\                        tests apart [--tests | --no-tests]; ends saying it is all of them
    \\  refs <Type.field>     the field's uses through any variable, by the receiver's type;
    \\                        another type's field of that name is counted and left out
    \\                        `refs Type.method` goes by the receiver's type too
    \\  callers <fn>          the fns that call it, by type: one line each, aliases followed
    \\  calls <fn>            what it calls, one level: each with file:line and signature
    \\  examples <name>       a fn or type in use: the three smallest real uses, with the
    \\                        statements around them (--limit N)
    \\  cap <name>            a capability's doors: op, CLI, MCP tool, / row, COMMANDS.md row,
    \\                        tests, and which is missing (set_theme, "zigame theme", /theme)
    \\  tests <file|name>     the tests that cover it, their tier (test, test:all, test:tools)
    \\                        and a -Dtest-filter word with the number of tests it matches
    \\  imports <file>        what a file imports, and its layer (can the core tier reach it?)
    \\  importers <file>      who imports a file
    \\  doc <path|word>       the doc that covers a folder or file; where the docs mention a word
    \\  plan [--tier core|engine] [--shards N] [file…]  a test tier as -Dtest-filter words in shards:
    \\                        every test file, or those importing a changed file at any depth (CI);
    \\                        --weights <file> --budget <s>: the nearest ones that fit the time;
    \\                        --also <test file>: one that runs whatever the change is
    \\  stats                 the index: files, declarations, libraries, timings
    \\
    \\`--` puts several queries in one command: show a b -- refs c --no-tests.
    \\A file may be a path from the repo root or a unique tail (`settings_ops.zig`).
    \\show, outline and def also answer for the libraries, at the pinned versions:
    \\`ds.tooltip`, `dvui.button`, `std.Io.Dir.openFile`, dvui/src/dvui.zig:120. `--in dvui`
    \\makes refs search that library instead of our code.
    \\The index lives in .zig-cache/graph/ and refreshes changed files on every query.
    \\
;

/// The whole answer to one command is held to this many bytes, so it is
/// never cut by whoever runs it: an agent's shell shows the first 2 KB of an
/// output over 10,000 characters and puts the rest in a file.
pub const answer_bytes = 9_500;

pub const Options = struct {
    /// `--limit N`; each query has its own default.
    limit: ?usize = null,
    all: bool = false,
    json: bool = false,
    /// `show`: a long declaration whole.
    full: bool = false,
    /// `refs --in dvui`: the library to search.
    in: ?[]const u8 = null,
    /// `refs`: which mentions to show.
    scope: enum { both, tests, code } = .both,

    /// How many of `n` items to print (ten unless `--limit` or `--all`).
    pub fn take(options: Options, n: usize) usize {
        return @min(n, options.budget(10));
    }

    /// How many lines a list may print: `default`, `--limit N`, or all.
    pub fn budget(options: Options, default: usize) usize {
        return if (options.all) std.math.maxInt(usize) else options.limit orelse default;
    }
};

/// A list's hits print at most this many lines unless asked (`refs`,
/// `importers`, `doc`), so an answer stays under about 60 lines.
pub const hit_lines = 40;
/// A hit's line of code is cut to about this many characters.
pub const code_width = 120;

pub const Context = struct {
    gpa: Allocator,
    /// Freed when the query ends.
    arena: Allocator,
    io: Io,
    root: Dir,
    /// The checkout's absolute path, or "".
    root_path: []const u8 = "",
    /// The writer of `answer`, which holds every query's answer until the end.
    out: *Io.Writer,
    answer: *Io.Writer.Allocating,
    index: *const index_mod.Index,
    /// The modules build.zig makes from our own files.
    mods: []const modules.Module,
    options: Options,
    sources: *std.StringHashMapUnmanaged([:0]const u8),
    /// Per file read this query: where each line starts.
    line_starts: *std.StringHashMapUnmanaged([]const u32),

    /// Bytes the answer may still grow by.
    pub fn room(ctx: Context) usize {
        if (ctx.options.all) return std.math.maxInt(usize) / 2;
        return answer_bytes -| ctx.answer.written().len;
    }

    /// The files a search reads: ours, or the library `--in` names.
    pub fn searched(ctx: Context) []const index_mod.File {
        const library = ctx.searchedLibrary() orelse return ctx.index.files;
        return ctx.index.all[library.first..library.end];
    }

    pub fn searchedFrom(ctx: Context) usize {
        return if (ctx.searchedLibrary()) |library| library.first else 0;
    }

    fn searchedLibrary(ctx: Context) ?libs.Library {
        const name = ctx.options.in orelse return null;
        for (ctx.index.libraries) |library| {
            if (library.isCalled(name)) return library;
        }
        return null;
    }

    /// The source of an indexed file, read once per query.
    pub fn source(ctx: Context, path: []const u8) ?[:0]const u8 {
        if (ctx.sources.get(path)) |cached| return cached;
        var dir = ctx.root;
        var sub_path = path;
        if (ctx.index.find(path)) |file| {
            if (ctx.index.libraryOf(file)) |library| if (library.dir) |d| {
                dir = d;
                sub_path = path[library.name.len + 1 ..];
            };
        }
        const bytes = dir.readFileAllocOptions(ctx.io, sub_path, ctx.arena, .limited(64 * 1024 * 1024), .of(u8), 0) catch return null;
        ctx.sources.put(ctx.arena, path, bytes) catch return null;
        return bytes;
    }

    /// Line `line` (1-based) of a file, without its newline.
    pub fn lineText(ctx: Context, path: []const u8, line: u32) ?[]const u8 {
        const text = ctx.source(path) orelse return null;
        const starts = ctx.line_starts.get(path) orelse blk: {
            var list: std.ArrayList(u32) = .empty;
            list.append(ctx.arena, 0) catch return null;
            for (text, 0..) |c, i| {
                if (c == '\n') list.append(ctx.arena, @intCast(i + 1)) catch return null;
            }
            ctx.line_starts.put(ctx.arena, path, list.items) catch return null;
            break :blk list.items;
        };
        if (line == 0 or line > starts.len) return null;
        const start = starts[line - 1];
        const end = if (line < starts.len) starts[line] - 1 else text.len;
        return std.mem.trimEnd(u8, text[start..end], "\r");
    }

    /// A hit's line of code on one line, cut to about `code_width`
    /// characters; when `focus` sits past the cut, the part around it.
    pub fn code(ctx: Context, path: []const u8, line: u32, focus: ?[]const u8) ![]const u8 {
        const text = ctx.lineText(path, line) orelse return "";
        const flat = try oneLine(ctx.arena, text, std.math.maxInt(usize));
        if (flat.len <= code_width) return flat;
        const at = if (focus) |f| std.mem.indexOf(u8, flat, f) orelse 0 else 0;
        if (at + (if (focus) |f| f.len else 0) + 8 < code_width) return oneLine(ctx.arena, flat, code_width);
        // `…` then the window that ends a little past the focus.
        var start = @min(at -| 40, flat.len - (code_width - 1));
        while (start < flat.len and flat[start] & 0xC0 == 0x80) start += 1;
        return std.fmt.allocPrint(ctx.arena, "…{s}", .{try oneLine(ctx.arena, flat[start..], code_width - 1)});
    }

    /// A text file that is not Zig (a doc), read once per query.
    pub fn readText(ctx: Context, path: []const u8) ?[]const u8 {
        return ctx.source(path);
    }
};

const Query = enum { show, outline, def, refs, callers, calls, examples, cap, tests, imports, importers, doc, plan, stats, help };

/// Answer every query of one command, `--` between them, then write it all.
/// Exit 0 when they answered (a "nothing found" is an answer), 2 on a usage
/// error.
pub fn run(gpa: Allocator, io: Io, places: index_mod.Places, args: []const []const u8, out: *Io.Writer) !u8 {
    var answer: Io.Writer.Allocating = .init(gpa);
    defer answer.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var session: Session = .{ .gpa = gpa, .arena = arena_state.allocator(), .io = io, .places = places, .answer = &answer };
    defer if (session.index) |*index| index.deinit();
    const code = try session.command(args);
    try out.writeAll(answer.written());
    return code;
}

/// One command's queries: they share the index and the sources read.
const Session = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    places: index_mod.Places,
    answer: *Io.Writer.Allocating,
    index: ?index_mod.Index = null,
    has_libraries: bool = false,
    mods: []const modules.Module = &.{},
    sources: std.StringHashMapUnmanaged([:0]const u8) = .empty,
    line_starts: std.StringHashMapUnmanaged([]const u32) = .empty,

    fn command(session: *Session, args: []const []const u8) !u8 {
        var code: u8 = 0;
        var start: usize = 0;
        while (start <= args.len) {
            const end = for (args[start..], start..) |arg, i| {
                if (std.mem.eql(u8, arg, "--")) break i;
            } else args.len;
            if (start > 0) try session.answer.writer.writeByte('\n');
            code = @max(code, try session.one(args[start..end]));
            start = end + 1;
        }
        return code;
    }

    fn open(session: *Session, libraries: bool) !void {
        if (session.index != null and (session.has_libraries or !libraries)) return;
        if (session.index) |*index| index.deinit();
        session.index = null;
        session.index = try index_mod.open(session.gpa, session.io, session.places, .{ .libraries = libraries });
        session.has_libraries = libraries;
        // The sources are keyed by the index's paths.
        session.sources = .empty;
        session.line_starts = .empty;
        if (session.places.root.readFileAlloc(session.io, "build.zig", session.arena, .limited(4 * 1024 * 1024))) |text| {
            session.mods = try modules.parse(session.arena, text);
        } else |_| {}
    }

    /// `tools/graph "refs advance --no-tests"`: the query quoted as one word.
    fn unquoted(session: *Session, args: []const []const u8) ![]const []const u8 {
        if (args.len == 0) return args;
        const space = std.mem.indexOfScalar(u8, args[0], ' ') orelse return args;
        if (std.meta.stringToEnum(Query, args[0][0..space]) == null) return args;
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, args[0], ' ');
        while (it.next()) |word| try words.append(session.arena, word);
        try words.appendSlice(session.arena, args[1..]);
        return words.items;
    }

    fn one(session: *Session, written: []const []const u8) !u8 {
        const args = try session.unquoted(written);
        const out = &session.answer.writer;
        var options: Options = .{};
        var words: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--all")) {
                options.all = true;
            } else if (std.mem.eql(u8, arg, "--full")) {
                options.full = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                options.json = true;
            } else if (std.mem.eql(u8, arg, "--tests")) {
                options.scope = .tests;
            } else if (std.mem.eql(u8, arg, "--no-tests")) {
                options.scope = .code;
            } else if (std.mem.eql(u8, arg, "--in")) {
                i += 1;
                if (i >= args.len) return usageError(out, "--in needs a library (dvui, ds, std)");
                options.in = args[i];
            } else if (std.mem.eql(u8, arg, "--limit")) {
                i += 1;
                if (i >= args.len) return usageError(out, "--limit needs a number");
                options.limit = std.fmt.parseInt(usize, args[i], 10) catch return usageError(out, "--limit needs a number");
                if (options.limit == 0) return usageError(out, "--limit needs a number above 0");
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try out.writeAll(usage);
                return 0;
            } else {
                try words.append(session.arena, arg);
            }
        }
        if (words.items.len == 0) {
            try out.writeAll(usage);
            return 2;
        }
        const query = std.meta.stringToEnum(Query, words.items[0]) orelse {
            try out.print("graph: unknown query `{s}`: show, outline, def, refs, callers, calls, examples, cap, tests, imports, importers, doc, plan or stats (--help)\n", .{words.items[0]});
            return 2;
        };
        if (query == .help) {
            try out.writeAll(usage);
            return 0;
        }
        if (options.json) switch (query) {
            .show, .outline, .calls, .examples => {
                try out.print("graph: {s} has no --json: its answer is text\n", .{@tagName(query)});
                return 2;
            },
            else => {},
        };
        const rest = words.items[1..];
        if (query != .stats and query != .plan and rest.len == 0) return usageError(out, "this query needs a name or a path");

        try session.open(switch (query) {
            .show, .outline, .def, .callers, .calls, .examples, .stats => true,
            // `refs Type.method` follows types, into the libraries too.
            .refs => options.in != null or for (rest) |word| {
                if (std.mem.indexOfScalar(u8, word, '.') != null) break true;
            } else false,
            else => options.in != null,
        });
        const ctx: Context = .{
            .gpa = session.gpa,
            .arena = session.arena,
            .io = session.io,
            .root = session.places.root,
            .root_path = session.places.root_path,
            .out = out,
            .answer = session.answer,
            .index = &session.index.?,
            .mods = session.mods,
            .options = options,
            .sources = &session.sources,
            .line_starts = &session.line_starts,
        };
        if (options.in) |name| if (ctx.searchedLibrary() == null) {
            try out.print("graph: no library `{s}`:", .{name});
            for (ctx.index.libraries) |library| try out.print(" {s}", .{library.names[0]});
            try out.writeByte('\n');
            return 2;
        };
        // `cap zigame theme` takes the rest as one phrase.
        const phrase = try std.mem.join(ctx.arena, " ", rest);
        switch (query) {
            .show => try show.show(ctx, rest),
            .outline => try outline.outline(ctx, rest),
            .def => for (try separate(ctx, rest)) |name| try names.def(ctx, name),
            .refs => for (try separate(ctx, rest)) |name| try names.refs(ctx, name),
            .callers => for (rest) |name| try calls.callers(ctx, name),
            .calls => for (rest) |name| try calls.calls(ctx, name),
            .examples => for (rest) |name| try examples.examples(ctx, name),
            .cap => try cap_query.cap(ctx, phrase),
            .tests => try tests_query.tests(ctx, phrase),
            .imports => try files_query.imports(ctx, phrase),
            .importers => try files_query.importers(ctx, phrase),
            .doc => try doc_query.doc(ctx, phrase),
            .plan => return plan_query.plan(ctx, rest),
            .stats => try stats(ctx),
            .help => unreachable,
        }
        return 0;
    }
};

/// `def a b.c` is two names; `def advance runs one frame`, with a word no
/// declaration is called, is a test's.
fn separate(ctx: Context, words: []const []const u8) ![]const []const u8 {
    const all_names = for (words) |word| {
        const last = if (std.mem.lastIndexOfScalar(u8, word, '.')) |dot| word[dot + 1 ..] else word;
        if (!std.zig.isValidId(last) or !isDeclared(ctx, last)) break false;
    } else true;
    if (words.len == 1 or all_names) return words;
    return ctx.arena.dupe([]const u8, &.{try std.mem.join(ctx.arena, " ", words)});
}

fn isDeclared(ctx: Context, name: []const u8) bool {
    for (ctx.index.all) |file| {
        for (file.outline.decls) |decl| {
            if (!decl.kind.isTest() and std.mem.eql(u8, decl.name, name)) return true;
        }
    }
    return false;
}

fn usageError(out: *Io.Writer, message: []const u8) !u8 {
    try out.print("graph: {s}\n", .{message});
    try out.writeAll(usage);
    return 2;
}

fn stats(ctx: Context) !void {
    const index = ctx.index;
    var decls: usize = 0;
    var tests: usize = 0;
    var imports: usize = 0;
    var errors: usize = 0;
    for (index.files) |file| {
        decls += file.outline.decls.len;
        imports += file.outline.imports.len;
        errors += @intFromBool(file.outline.parse_errors > 0);
        for (file.outline.decls) |decl| tests += @intFromBool(decl.kind == .test_named or decl.kind == .decltest);
    }
    const s = index.stats;
    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.write(.{ .files = s.files, .parsed = s.parsed, .decls = decls, .named_tests = tests, .imports = imports, .files_with_parse_errors = errors, .load_ms = ms(s.load_ns), .walk_ms = ms(s.walk_ns), .parse_ms = ms(s.parse_ns), .save_ms = ms(s.save_ns), .libraries_ms = ms(s.libs_ns) });
        try ctx.out.writeByte('\n');
        return;
    }
    try ctx.out.print("{d} files ({d} parsed now), {d} declarations, {d} named tests, {d} imports, {d} files with parse errors\n", .{ s.files, s.parsed, decls, tests, imports, errors });
    try ctx.out.print("cache load {d} ms, walk {d} ms, parse {d} ms, save {d} ms, libraries {d} ms\n", .{ ms(s.load_ns), ms(s.walk_ns), ms(s.parse_ns), ms(s.save_ns), ms(s.libs_ns) });
    for (index.libraries) |library| {
        try ctx.out.print("{s}/ is {s}/: {d} files, called", .{ library.name, library.where, library.end - library.first });
        for (library.names) |name| try ctx.out.print(" {s}", .{name});
        try ctx.out.writeByte('\n');
    }
}

fn ms(ns: u64) u64 {
    return ns / std.time.ns_per_ms;
}

// ─── Shared by the queries ───────────────────────────────────────────────────

/// A file named by the person: a path from the root, a pasted absolute one,
/// a library's (`dvui/src/dvui.zig`), or a unique tail (`settings_ops.zig`,
/// `ops/settings_ops.zig`), ours before a library's. Prints the candidates
/// and returns null when it names none or several.
pub fn resolveFile(ctx: Context, query: []const u8) !?u32 {
    return resolveAmong(ctx, query, ctx.index.all);
}

/// The same among our own files: what imports, importers and tests answer
/// for, also after a query that brought the libraries in.
pub fn resolveOwnFile(ctx: Context, query: []const u8) !?u32 {
    return resolveAmong(ctx, query, ctx.index.files);
}

fn resolveAmong(ctx: Context, query: []const u8, files: []const index_mod.File) !?u32 {
    const path = try lookup.indexedPath(ctx, query);
    if (ctx.index.find(path)) |found| if (found < files.len) return found;
    var matches: std.ArrayList(u32) = .empty;
    for (files, 0..) |file, i| {
        if (i == ctx.index.files.len and matches.items.len > 0) break;
        if (std.mem.endsWith(u8, file.path, path) and (file.path.len == path.len or file.path[file.path.len - path.len - 1] == '/')) {
            try matches.append(ctx.arena, @intCast(i));
        }
    }
    if (matches.items.len == 1) return matches.items[0];
    if (matches.items.len > 1) {
        try ctx.out.print("{s}: {d} files end with that; name one:\n", .{ query, matches.items.len });
        for (matches.items[0..ctx.options.take(matches.items.len)]) |m| try ctx.out.print("  {s}\n", .{ctx.index.all[m].path});
        return null;
    }
    // Nearest by base name.
    const base = std.fs.path.basenamePosix(path);
    const stem = if (std.mem.endsWith(u8, base, ".zig")) base[0 .. base.len - ".zig".len] else base;
    var near: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        const file_base = std.fs.path.basenamePosix(file.path);
        if (std.mem.indexOf(u8, file_base, stem) != null or names.distance(file_base, base) <= 2) {
            try near.append(ctx.arena, file.path);
            if (near.items.len == 5) break;
        }
    }
    try ctx.out.print("{s}: no such file in {s}", .{ query, if (files.len > ctx.index.files.len) "the index" else "our own code" });
    if (near.items.len > 0) {
        try ctx.out.writeAll(". Nearest:");
        for (near.items) |n| try ctx.out.print(" {s}", .{n});
    }
    try ctx.out.writeByte('\n');
    return null;
}

/// `text` on one line: runs of whitespace become one space, cut at `max`.
pub fn oneLine(arena: Allocator, text: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    for (text) |c| {
        if (c == ' ' or c == '\n' or c == '\t' or c == '\r') {
            space = out.items.len > 0;
            continue;
        }
        if (space) try out.append(arena, ' ');
        space = false;
        try out.append(arena, c);
    }
    if (out.items.len > max) {
        // Cut on a character, not inside one.
        var keep = max - 1;
        while (keep > 0 and out.items[keep] & 0xC0 == 0x80) keep -= 1;
        out.shrinkRetainingCapacity(keep);
        try out.appendSlice(arena, "…");
    }
    return out.items;
}

/// `1786` as `1,786`.
pub fn thousands(arena: Allocator, n: usize) ![]const u8 {
    const digits = try std.fmt.allocPrint(arena, "{d}", .{n});
    var out: std.ArrayList(u8) = .empty;
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(arena, ',');
        try out.append(arena, c);
    }
    return out.items;
}

/// The more-than-shown note: "… 12 more (--all)".
pub fn more(ctx: Context, shown: usize, total: usize, indent: []const u8) !void {
    if (total > shown) try ctx.out.print("{s}… {d} more (--all)\n", .{ indent, total - shown });
}

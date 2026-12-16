//! `tests <file|name>`: the tests that cover a file or mention a name, the
//! tier that runs them, how each test file is reached, and a
//! `-Dtest-filter` word with the number of tests it matches in the tree.
const std = @import("std");
const cli = @import("cli.zig");
const names = @import("names.zig");
const reach_mod = @import("reach.zig");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const none = extract.none;

pub fn tests(ctx: cli.Context, raw_query: []const u8) !void {
    const query = std.mem.trim(u8, raw_query, " \"");
    if (std.mem.endsWith(u8, query, ".zig") or std.mem.indexOfScalar(u8, query, '/') != null) {
        const target = try cli.resolveOwnFile(ctx, query) orelse return;
        return forFile(ctx, target);
    }
    return forName(ctx, query);
}

fn namedTests(file: index_mod.File) usize {
    var count: usize = 0;
    for (file.outline.decls) |decl| count += @intFromBool(decl.kind == .test_named or decl.kind == .decltest);
    return count;
}

fn forFile(ctx: cli.Context, target: u32) !void {
    const file = ctx.index.files[target];
    var covering: std.ArrayList(u32) = .empty;
    if (names.isTestFile(file.path)) {
        try covering.append(ctx.arena, target);
    } else {
        // The test files it pulls in from its own test blocks.
        for (file.outline.imports, 0..) |import, j| {
            const t = file.targets[j];
            if (t == none or t == target) continue;
            if (import.context != .unnamed_test and import.context != .named_test) continue;
            if (names.isTestFile(ctx.index.files[t].path)) try addUnique(ctx, &covering, t);
        }
        // Test files that import it.
        const pairs = try ctx.index.importers(ctx.arena, target);
        for (pairs) |pair| {
            if (names.isTestFile(ctx.index.files[pair[0]].path)) try addUnique(ctx, &covering, pair[0]);
        }
        // Its `<stem>_tests.zig` beside it, which may import something else
        // (`settings_ops_tests.zig` drives `ops.zig`'s Session).
        const sibling = try std.fmt.allocPrint(ctx.arena, "{s}_tests.zig", .{file.path[0 .. file.path.len - ".zig".len]});
        if (ctx.index.find(sibling)) |s| try addUnique(ctx, &covering, s);
        if (namedTests(file) > 0) try addUnique(ctx, &covering, target);
    }
    var total: usize = 0;
    for (covering.items) |c| total += namedTests(ctx.index.files[c]);
    const all_tiers = try reach_mod.tiers(ctx);

    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("files");
        try json.beginArray();
        for (covering.items[0..ctx.options.take(covering.items.len)]) |c| {
            const info = try describe(ctx, all_tiers, c);
            try json.write(.{ .path = ctx.index.files[c].path, .tests = namedTests(ctx.index.files[c]), .tier = info.tier, .filter = info.filter, .filter_matches = info.matches, .reached = info.reached, .names = info.names });
        }
        try json.endArray();
        try json.endObject();
        try ctx.out.writeByte('\n');
        return;
    }
    if (covering.items.len == 0) return callersInTests(ctx, all_tiers, target);
    try ctx.out.print("tests {s}: {d} file{s}, {d} named test{s}\n", .{ file.path, covering.items.len, names.plural(covering.items.len), total, names.plural(total) });
    const shown = ctx.options.take(covering.items.len);
    for (covering.items[0..shown]) |c| {
        const info = try describe(ctx, all_tiers, c);
        const n = namedTests(ctx.index.files[c]);
        try ctx.out.print("  {s}  {d} test{s}  {s}\n", .{ ctx.index.files[c].path, n, names.plural(n), info.tier });
        try printFilter(ctx, info);
        try ctx.out.print("    {s}\n", .{info.reached});
        if (info.names.len > 0) try ctx.out.print("    {s}\n", .{info.names});
    }
    try cli.more(ctx, shown, covering.items.len, "  ");
}

/// A file with no test file of its own (an ops file is tested through
/// `Session`): the test files that call its pub fns, or the `api.Ops` method
/// an `opX` fn implements (`opSetTheme` → `.setTheme(`). Names declared in
/// many files (`init`, `draw`) are left out: they would match everything.
fn callersInTests(ctx: cli.Context, all_tiers: []const reach_mod.Tier, target: u32) !void {
    const file = ctx.index.files[target];
    var declared_in: std.StringHashMapUnmanaged(u32) = .empty;
    for (ctx.index.files) |other| {
        for (other.outline.decls) |decl| {
            if (decl.kind != .function) continue;
            const entry = try declared_in.getOrPut(ctx.arena, decl.name);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    var wanted: std.StringHashMapUnmanaged(void) = .empty;
    for (file.outline.decls) |decl| {
        if (decl.kind != .function or !decl.is_pub) continue;
        if (decl.name.len > 2 and std.mem.startsWith(u8, decl.name, "op") and std.ascii.isUpper(decl.name[2])) {
            const camel = try ctx.arena.dupe(u8, decl.name[2..]);
            camel[0] = std.ascii.toLower(camel[0]);
            try wanted.put(ctx.arena, camel, {});
        }
        if ((declared_in.get(decl.name) orelse 0) <= 3) try wanted.put(ctx.arena, decl.name, {});
    }
    const Caller = struct { file: u32, calls: u32, names: std.ArrayList([]const u8) };
    var callers: std.ArrayList(Caller) = .empty;
    if (wanted.count() > 0) {
        for (ctx.index.files, 0..) |other, fi| {
            if (!names.isTestFile(other.path) or fi == target) continue;
            const source = ctx.source(other.path) orelse continue;
            var tokenizer = std.zig.Tokenizer.init(source);
            var caller: Caller = .{ .file = @intCast(fi), .calls = 0, .names = .empty };
            while (true) {
                const token = tokenizer.next();
                if (token.tag == .eof) break;
                if (token.tag != .identifier or token.loc.end >= source.len or source[token.loc.end] != '(') continue;
                const text = source[token.loc.start..token.loc.end];
                const key = wanted.getKey(text) orelse continue;
                caller.calls += 1;
                var seen = false;
                for (caller.names.items) |n| seen = seen or std.mem.eql(u8, n, key);
                if (!seen) try caller.names.append(ctx.arena, key);
            }
            if (caller.calls > 0) try callers.append(ctx.arena, caller);
        }
    }
    std.mem.sort(Caller, callers.items, {}, struct {
        fn less(_: void, a: Caller, b: Caller) bool {
            return a.calls > b.calls or (a.calls == b.calls and a.file < b.file);
        }
    }.less);
    if (callers.items.len == 0) {
        try ctx.out.print("tests {s}: no test file imports it, it has no tests of its own, and no test calls its pub fns\n", .{file.path});
        return;
    }
    try ctx.out.print("tests {s}: no test file imports it; {d} test file{s} call its pub fns\n", .{ file.path, callers.items.len, names.plural(callers.items.len) });
    const shown = ctx.options.take(callers.items.len);
    for (callers.items[0..shown]) |caller| {
        const info = try describe(ctx, all_tiers, caller.file);
        try ctx.out.print("  {s}  {d} call{s}: ", .{ ctx.index.files[caller.file].path, caller.calls, names.plural(caller.calls) });
        const name_count = @min(caller.names.items.len, if (ctx.options.all) caller.names.items.len else 4);
        for (caller.names.items[0..name_count], 0..) |n, i| try ctx.out.print("{s}{s}", .{ if (i == 0) "" else ", ", n });
        if (caller.names.items.len > name_count) try ctx.out.print(" (+{d})", .{caller.names.items.len - name_count});
        try ctx.out.print("  {s}\n", .{info.tier});
        try printFilter(ctx, info);
    }
    try cli.more(ctx, shown, callers.items.len, "  ");
}

fn addUnique(ctx: cli.Context, list: *std.ArrayList(u32), item: u32) !void {
    for (list.items) |existing| if (existing == item) return;
    try list.append(ctx.arena, item);
}

const Info = struct {
    tier: []const u8,
    filter: ?[]const u8 = null,
    matches: usize = 0,
    filter_note: []const u8 = "",
    /// The unnamed `test {}` blocks the filtered run also runs.
    unnamed_low: usize = 0,
    unnamed_high: usize = 0,
    reached: []const u8,
    names: []const u8 = "",
};

/// One test file: its tier, a filter word, how it is reached, its first names.
fn describe(ctx: cli.Context, all_tiers: []const reach_mod.Tier, c: u32) !Info {
    const file = ctx.index.files[c];
    const found = try reach_mod.tierOf(ctx, all_tiers, c) orelse return .{
        .tier = "no tier",
        .reached = "no test root reaches it: its tests never run (docs/TESTING.md → \"A test file nobody imports\")",
        .names = try testNames(ctx, file, 3),
    };
    var info: Info = .{ .tier = found.tier.label, .reached = "", .names = try testNames(ctx, file, 3) };
    // The filter word: the file's stem when it selects exactly this file's
    // tests, else its dotted path with `.test` (which can only match here).
    const n = namedTests(file);
    if (n > 0) {
        const base = std.fs.path.basenamePosix(file.path);
        const stem = base[0 .. base.len - ".zig".len];
        const by_stem = try reach_mod.filterCount(ctx, found.tier.dir, stem, c);
        if (by_stem.here == n and by_stem.total == n) {
            info.filter = stem;
            info.matches = by_stem.total;
            const unnamed = try reach_mod.unnamedUnderFilter(ctx, found.tier.root);
            info.unnamed_low = unnamed.low;
            info.unnamed_high = unnamed.high;
        } else {
            var rel = file.path;
            const dir = found.tier.dir;
            if (dir.len > 0 and std.mem.startsWith(u8, rel, dir) and rel.len > dir.len) rel = rel[dir.len + 1 ..];
            const dotted = try ctx.arena.dupe(u8, rel[0 .. rel.len - ".zig".len]);
            std.mem.replaceScalar(u8, dotted, '/', '.');
            const word = try std.fmt.allocPrint(ctx.arena, "{s}.test", .{dotted});
            const by_path = try reach_mod.filterCount(ctx, dir, word, c);
            info.filter = word;
            info.matches = by_path.total;
            const unnamed = try reach_mod.unnamedUnderFilter(ctx, found.tier.root);
            info.unnamed_low = unnamed.low;
            info.unnamed_high = unnamed.high;
            if (by_stem.total > 0) info.filter_note = try std.fmt.allocPrint(ctx.arena, " (`{s}` alone matches {d})", .{ stem, by_stem.total });
        }
    }
    info.reached = try howReached(ctx, found.tier, found.reach, c);
    return info;
}

/// `"a", "b" (+3)`.
fn testNames(ctx: cli.Context, file: index_mod.File, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    const limit = if (ctx.options.all) std.math.maxInt(usize) else max;
    for (file.outline.decls) |decl| {
        if (decl.kind != .test_named and decl.kind != .decltest) continue;
        if (count < limit) {
            if (count > 0) try out.appendSlice(ctx.arena, ", ");
            try out.print(ctx.arena, "\"{s}\"", .{if (ctx.options.all) decl.name else try cli.oneLine(ctx.arena, decl.name, 72)});
        }
        count += 1;
    }
    if (count > limit) try out.print(ctx.arena, " (+{d})", .{count - limit});
    return out.items;
}

/// Through whose block the file is reached, and whether every filtered run
/// compiles it.
fn howReached(ctx: cli.Context, tier: reach_mod.Tier, reach: reach_mod.Reach, c: u32) ![]const u8 {
    if (c == tier.root) return std.fmt.allocPrint(ctx.arena, "its own test binary (build.zig names it)", .{});
    var text: std.ArrayList(u8) = .empty;
    const pairs = try ctx.index.importers(ctx.arena, c);
    var reaching: std.ArrayList([2]u32) = .empty;
    for (pairs) |pair| if (reach.has(pair[0])) try reaching.append(ctx.arena, pair);
    var all_unnamed = reaching.items.len > 0;
    var all_named = reaching.items.len > 0;
    for (reaching.items) |pair| {
        const context = ctx.index.files[pair[0]].outline.imports[pair[1]].context;
        all_unnamed = all_unnamed and context == .unnamed_test;
        all_named = all_named and context == .named_test;
    }
    if (reaching.items.len == 1 and all_unnamed) {
        const from = ctx.index.files[reaching.items[0][0]];
        try text.print(ctx.arena, "reached only through {s}'s `test {{}}` block (line {d})", .{ from.path, from.outline.imports[reaching.items[0][1]].line });
    } else if (all_named) {
        const from = ctx.index.files[reaching.items[0][0]];
        const import = from.outline.imports[reaching.items[0][1]];
        const owner = from.outline.decls[import.owner];
        try text.print(ctx.arena, "reached only through {s}'s named test \"{s}\" (line {d})", .{ from.path, owner.name, import.line });
        if (reaching.items.len > 1) try text.print(ctx.arena, " and {d} more named test{s}", .{ reaching.items.len - 1, names.plural(reaching.items.len - 1) });
    } else {
        try text.appendSlice(ctx.arena, "reached through ");
        for (reaching.items[0..@min(3, reaching.items.len)], 0..) |pair, i| {
            const from = ctx.index.files[pair[0]];
            const import = from.outline.imports[pair[1]];
            try text.print(ctx.arena, "{s}{s}:{d}", .{ if (i == 0) "" else ", ", from.path, import.line });
            if (import.context != .decl) try text.print(ctx.arena, " [{s}]", .{import.context.label()});
        }
        if (reaching.items.len > 3) try text.print(ctx.arena, " (+{d})", .{reaching.items.len - 3});
    }
    const strong = try reach_mod.from(ctx.arena, ctx.index, tier.root, .strong);
    if (strong.has(c)) {
        try text.appendSlice(ctx.arena, ": a filtered run compiles it");
    } else {
        // The first link on the way in that only a matching test analyses.
        var at = c;
        var weak: ?[2]u32 = null;
        while (reach.from[at] != none) : (at = reach.from[at]) {
            if (!strong.has(reach.from[at])) continue;
            weak = .{ reach.from[at], reach.via[at] };
            break;
        }
        try text.appendSlice(ctx.arena, ": a filtered run compiles it only when a test the filter matches reaches it");
        if (weak) |link| {
            const from = ctx.index.files[link[0]];
            const import = from.outline.imports[link[1]];
            try text.print(ctx.arena, " (weak link: {s}:{d}, {s})", .{ from.path, import.line, weakReason(import) });
        }
        try text.appendSlice(ctx.arena, "; check the test count");
    }
    return text.items;
}

fn weakReason(import: extract.Import) []const u8 {
    return switch (import.context) {
        .named_test => "inside a named test",
        .body => "inside a function body",
        .decl => "a declaration no `test {}` block names",
        else => "",
    };
}

/// The tests that mention `name`, by file, and a filter word for them.
fn forName(ctx: cli.Context, name_query: []const u8) !void {
    const name = if (std.mem.indexOfScalar(u8, name_query, ' ') == null)
        if (std.mem.lastIndexOfScalar(u8, name_query, '.')) |dot| name_query[dot + 1 ..] else name_query
    else
        name_query;
    // Per file: the tests (by decl index) whose body mentions it or whose name holds it.
    var per_file: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
    for (try names.mentions(ctx, name)) |m| {
        if (!m.in_test) continue;
        const file = ctx.index.files[m.file];
        var at = m.within orelse none;
        while (at != none) : (at = file.outline.decls[at].parent) {
            if (file.outline.decls[at].kind.isTest()) break;
        }
        if (at == none) continue;
        try addTest(ctx, &per_file, m.file, at);
    }
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.decls, 0..) |decl, di| {
            if (decl.kind != .test_named and decl.kind != .decltest) continue;
            if (std.mem.indexOf(u8, decl.name, name_query) != null) try addTest(ctx, &per_file, @intCast(fi), @intCast(di));
        }
    }
    var total: usize = 0;
    for (per_file.values()) |list| total += list.items.len;
    if (total == 0) {
        try ctx.out.print("tests {s}: no test mentions it or has it in its name\n", .{name_query});
        return;
    }
    const Entry = struct { file: u32, tests: []const u32 };
    var entries: std.ArrayList(Entry) = .empty;
    for (per_file.keys(), per_file.values()) |file, list| {
        std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
        try entries.append(ctx.arena, .{ .file = file, .tests = list.items });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return a.tests.len > b.tests.len or (a.tests.len == b.tests.len and a.file < b.file);
        }
    }.less);
    const all_tiers = try reach_mod.tiers(ctx);
    try ctx.out.print("tests {s}: {d} test{s} in {d} file{s}", .{ name_query, total, names.plural(total), entries.items.len, names.plural(entries.items.len) });
    if (std.mem.indexOfScalar(u8, name_query, ' ') != null) {
        try ctx.out.writeAll("; a -Dtest-filter with a space matches nothing: use one word of it\n");
    } else {
        const by_name = try reach_mod.filterCount(ctx, "src", name_query, null);
        try ctx.out.print("; -Dtest-filter={s} matches {d} test{s} in src/\n", .{ name_query, by_name.total, names.plural(by_name.total) });
    }
    const shown = ctx.options.take(entries.items.len);
    for (entries.items[0..shown]) |entry| {
        const file = ctx.index.files[entry.file];
        try ctx.out.print("  {s}:", .{file.path});
        const per_entry: usize = if (ctx.options.all) std.math.maxInt(usize) else 3;
        for (entry.tests[0..@min(per_entry, entry.tests.len)], 0..) |t, i| {
            const decl = file.outline.decls[t];
            if (decl.kind == .test_unnamed) {
                try ctx.out.print("{s} test {{}} (line {d})", .{ if (i == 0) "" else ",", decl.line });
            } else {
                try ctx.out.print("{s} \"{s}\"", .{ if (i == 0) "" else ",", if (ctx.options.all) decl.name else try cli.oneLine(ctx.arena, decl.name, 72) });
            }
        }
        if (entry.tests.len > per_entry) try ctx.out.print(" (+{d})", .{entry.tests.len - per_entry});
        const tier = try reach_mod.tierOf(ctx, all_tiers, entry.file);
        try ctx.out.print("  [{s}]\n", .{if (tier) |t| t.tier.label else "no tier"});
    }
    try cli.more(ctx, shown, entries.items.len, "  ");
}

fn addTest(ctx: cli.Context, per_file: *std.AutoArrayHashMapUnmanaged(u32, std.ArrayList(u32)), file: u32, decl: u32) !void {
    const entry = try per_file.getOrPut(ctx.arena, file);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    for (entry.value_ptr.items) |existing| if (existing == decl) return;
    try entry.value_ptr.append(ctx.arena, decl);
}

/// `-Dtest-filter=W matches K tests in the tree; the run says K+U passed`.
fn printFilter(ctx: cli.Context, info: Info) !void {
    const word = info.filter orelse return;
    try ctx.out.print("    -Dtest-filter={s} matches {d} test{s} in the tree{s}", .{ word, info.matches, names.plural(info.matches), info.filter_note });
    if (info.unnamed_high > 0) {
        // Its "N passed" also counts the unnamed `test {}` blocks every filtered run runs.
        if (info.unnamed_low == info.unnamed_high) {
            try ctx.out.print("; the run says {d} passed ({d} unnamed `test {{}}` blocks always run)", .{ info.matches + info.unnamed_high, info.unnamed_high });
        } else {
            try ctx.out.print("; the run says {d}–{d} passed ({d}–{d} unnamed `test {{}}` blocks always run)", .{ info.matches + info.unnamed_low, info.matches + info.unnamed_high, info.unnamed_low, info.unnamed_high });
        }
    }
    try ctx.out.writeByte('\n');
}
